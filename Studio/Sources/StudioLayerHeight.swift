import SwiftUI
import simd

/// One object's layer heights as the engine reports them: desktop's variable
/// layer height profile, (z, layer height) pairs from the bed up, plus the
/// limits the printer and process allow.
struct StudioLayerHeightProfile: Equatable, Sendable {
    /// (z, layer height) in mm, bed first. Slicing reads between them linearly.
    var points: [SIMD2<Double>]
    var minimum: Double
    var maximum: Double
    var base: Double
    var firstLayer: Double
    var height: Double
    var layers: Int

    init?(json: [String: Any]) {
        func number(_ key: String) -> Double? {
            guard let value = (json[key] as? NSNumber)?.doubleValue, value.isFinite else { return nil }
            return value
        }
        let flat = (json["profile"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
        guard flat.count >= 4, flat.count.isMultiple(of: 2), flat.allSatisfy(\.isFinite),
              let minimum = number("min"), let maximum = number("max"), maximum > minimum,
              let base = number("base"), let height = number("height"), height > 0 else { return nil }
        points = stride(from: 0, to: flat.count, by: 2).map { SIMD2(flat[$0], flat[$0 + 1]) }
        self.minimum = minimum; self.maximum = maximum; self.base = base; self.height = height
        firstLayer = number("first_layer") ?? base
        layers = (json["layers"] as? NSNumber)?.intValue ?? 0
    }

    /// The layer height at `z`, read between the profile's points.
    func layerHeight(at z: Double) -> Double {
        guard let first = points.first, let last = points.last else { return base }
        if z <= first.x { return first.y }
        for (a, b) in zip(points, points.dropFirst()) where z <= b.x {
            let t = b.x > a.x ? (z - a.x) / (b.x - a.x) : 1
            return a.y + (b.y - a.y) * t
        }
        return last.y
    }

    var thinnest: Double { points.map(\.y).min() ?? base }
    var thickest: Double { points.map(\.y).max() ?? base }

    static func millimetres(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(2)).grouping(.never)) + " mm"
    }

    /// "0.08–0.28 mm", or "0.20 mm" when every layer is the same.
    var rangeText: String {
        let low = thinnest, high = thickest
        guard high - low >= 0.005 else { return Self.millimetres(low) }
        return low.formatted(.number.precision(.fractionLength(2))) + "–" + Self.millimetres(high)
    }
}

/// Desktop's four brush actions (LayerHeightEditActionType; the raw values are
/// the engine's). Desktop puts them on mouse buttons; here they are a choice.
enum StudioLayerHeightBrush: Int, CaseIterable, Identifiable, Sendable {
    case addDetail = 1
    case removeDetail = 0
    case resetToBase = 2
    case smoothing = 3

    var id: Int { rawValue }
    /// Desktop's legend words.
    var title: String {
        switch self {
        case .addDetail: return "Add detail"
        case .removeDetail: return "Remove detail"
        case .resetToBase: return "Reset to base"
        case .smoothing: return "Smoothing"
        }
    }
    var help: String {
        switch self {
        case .addDetail: return "Thinner layers where you paint"
        case .removeDetail: return "Thicker layers where you paint"
        case .resetToBase: return "Back to the process layer height where you paint"
        case .smoothing: return "Evens out the layers where you paint"
        }
    }
    var key: String {
        switch self {
        case .addDetail: return "addDetail"
        case .removeDetail: return "removeDetail"
        case .resetToBase: return "resetToBase"
        case .smoothing: return "smoothing"
        }
    }
}

/// One brush step at a height (desktop applies one per mouse event and one
/// every 100 ms while the button is held).
struct StudioLayerHeightSample: Equatable, Sendable {
    /// Desktop's LayersEditing strength.
    static let strength = 0.005
    var z: Double
    var brush: StudioLayerHeightBrush
    var json: [String: Any] { ["z": z, "action": brush.rawValue, "strength": Self.strength] }
}

/// Variable layer height for the selected object (desktop's layer editing):
/// a finger on the strip paints the brush, the engine previews the stroke
/// without storing it, and lifting stores it as one undo step.
@MainActor final class StudioLayerHeightSession: ObservableObject {
    @Published private(set) var objectID: String?
    @Published private(set) var profile: StudioLayerHeightProfile?
    @Published var brush: StudioLayerHeightBrush = .addDetail
    /// Desktop's edit area (band width), 1.5 to 10 mm.
    @Published var band = StudioLayerHeightSession.defaultBand {
        didSet { if !Self.bands.contains(band) { band = min(max(band, Self.bands.lowerBound), Self.bands.upperBound) } }
    }
    /// Where the brush is while a finger is down (mm above the bed).
    @Published private(set) var cursor: Double?
    @Published private(set) var stroking = false
    @Published private(set) var message: String?
    /// Adaptive's Quality / Speed (0 finest, 1 fastest) and Smooth's options, as desktop.
    @Published var quality = 0.5
    @Published var radius = 5
    @Published var keepMin = false

    nonisolated static let defaultBand = 2.0
    nonisolated static let bands: ClosedRange<Double> = 1.5...10
    nonisolated static let bandStep = 0.5
    nonisolated static let maximumSamples = 4000

    private var samples: [StudioLayerHeightSample] = []
    private var lastSample = Date.distantPast
    private var previewing = false
    private var previewAgain = false
    private var ticker: Task<Void, Never>?
    private weak var model: StudioModel?

    /// Reads the object's heights (also after undo and other edits).
    func load(_ objectID: String, model: StudioModel) async {
        self.model = model
        if self.objectID != objectID { self.objectID = objectID; profile = nil; cursor = nil }
        guard !stroking else { return }
        let next = await model.layerHeightProfile(objectID)
        guard self.objectID == objectID, !stroking else { return }
        profile = next
        message = next == nil ? "Layer heights aren't available for this object." : nil
    }

    /// The height a point on the strip stands for (top is the object's top).
    func z(at y: CGFloat, height: CGFloat) -> Double? {
        guard let profile, height > 0 else { return nil }
        return min(max(Double(1 - y / height), 0), 1) * profile.height
    }

    func strokeBegan(at z: Double) {
        guard profile != nil, objectID != nil, !stroking else { return }
        stroking = true
        samples = []
        lastSample = .distantPast
        message = nil
        addSample(z, force: true)
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled, self.stroking, let z = self.cursor else { return }
                self.addSample(z, force: true)
            }
        }
    }

    func strokeMoved(to z: Double) {
        guard stroking else { return }
        addSample(z, force: false)
    }

    /// Lifting the finger stores the stroke (one undo step).
    func strokeEnded() async {
        guard stroking else { return }
        ticker?.cancel(); ticker = nil
        stroking = false
        cursor = nil
        let stroke = samples
        samples = []
        guard !stroke.isEmpty, let model, let objectID else { return }
        guard let object = model.objects.first(where: { $0.id == objectID }) else { return }
        if let next = await model.layerHeightStroke(object, samples: stroke, band: band) {
            if !stroking { profile = next }
        } else {
            message = "That change wasn't kept."
            await load(objectID, model: model)
        }
    }

    func adaptive() async {
        guard let (model, object) = target() else { return }
        await model.adaptiveLayers(object, quality: quality)
        await load(object.id, model: model)
    }

    func smooth() async {
        guard let (model, object) = target() else { return }
        if let next = await model.smoothLayerHeight(object, radius: radius, keepMin: keepMin) { profile = next }
    }

    func reset() async {
        guard let (model, object) = target() else { return }
        await model.adaptiveLayers(object, reset: true)
        await load(object.id, model: model)
    }

    func clear() {
        ticker?.cancel(); ticker = nil
        stroking = false; samples = []
        objectID = nil; profile = nil; cursor = nil; message = nil
    }

    /// The brush height drawn round the object on the canvas while painting.
    func markers(for object: StudioObject?) -> StudioMeasureMarkers {
        guard object?.id == objectID else { return StudioMeasureMarkers() }
        return Self.markers(cursor: cursor, object: object)
    }

    /// A ring round each copy of the object at `cursor` mm above its bottom.
    nonisolated static func markers(cursor: Double?, object: StudioObject?) -> StudioMeasureMarkers {
        var markers = StudioMeasureMarkers()
        guard let cursor, let object else { return markers }
        for instance in object.instances {
            guard let low = instance.boundsMin, let high = instance.boundsMax else { continue }
            let z = low[2] + cursor
            let corners = [SIMD3(low[0], low[1], z), SIMD3(high[0], low[1], z), SIMD3(high[0], high[1], z), SIMD3(low[0], high[1], z)]
            for index in corners.indices { markers.segments.append((corners[index], corners[(index + 1) % corners.count])) }
        }
        return markers
    }

    private func target() -> (StudioModel, StudioObject)? {
        guard !stroking, let model, let objectID, let object = model.objects.first(where: { $0.id == objectID }) else { return nil }
        return (model, object)
    }

    private func addSample(_ z: Double, force: Bool) {
        let clamped = min(max(z, 0), profile?.height ?? z)
        cursor = clamped
        let now = Date()
        // A drag adds at most one step per frame; holding still adds one per tick.
        guard force || now.timeIntervalSince(lastSample) >= 1.0 / 60, samples.count < Self.maximumSamples else { return }
        samples.append(StudioLayerHeightSample(z: clamped, brush: brush))
        lastSample = now
        schedulePreview()
    }

    /// One preview in flight at a time; the newest stroke follows it.
    private func schedulePreview() {
        if previewing { previewAgain = true; return }
        previewing = true
        Task { await runPreviews() }
    }

    private func runPreviews() async {
        defer { previewing = false }
        repeat {
            previewAgain = false
            guard stroking, let model, let objectID, !samples.isEmpty else { return }
            let next = await model.layerHeightPreview(objectID, samples: samples, band: band)
            if stroking, let next { profile = next }
        } while previewAgain
    }
}

// MARK: - Views

/// Desktop's layer editing bar: the object from the bed (bottom) to its top,
/// thin layers to the left and thick to the right. A finger on it paints.
struct StudioLayerHeightStrip: View {
    @ObservedObject var session: StudioLayerHeightSession

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            Canvas { context, size in
                guard let profile = session.profile else { return }
                draw(&context, size: size, profile: profile)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard let z = session.z(at: value.location.y, height: size.height) else { return }
                        if session.stroking { session.strokeMoved(to: z) } else { session.strokeBegan(at: z) }
                    }
                    .onEnded { _ in Task { await session.strokeEnded() } }
            )
        }
        .accessibilityElement()
        .accessibilityLabel("Layer heights")
        .accessibilityValue(session.profile.map { "\($0.layers) layers, " + $0.rangeText } ?? "")
        .accessibilityHint("Drag up and down to paint with " + session.brush.title)
        .accessibilityIdentifier("layerHeight.strip")
    }

    private func draw(_ context: inout GraphicsContext, size: CGSize, profile: StudioLayerHeightProfile) {
        let span = profile.maximum - profile.minimum
        func x(_ layer: Double) -> CGFloat { CGFloat(min(max((layer - profile.minimum) / span, 0), 1)) * size.width }
        func y(_ z: Double) -> CGFloat { size.height * CGFloat(1 - min(max(z / profile.height, 0), 1)) }
        // The heights as a filled curve from the left edge.
        var area = Path(), line = Path()
        area.move(to: CGPoint(x: 0, y: y(0)))
        for (index, point) in profile.points.enumerated() {
            let p = CGPoint(x: x(point.y), y: y(point.x))
            area.addLine(to: p)
            if index == 0 { line.move(to: p) } else { line.addLine(to: p) }
        }
        if let last = profile.points.last, last.x < profile.height {
            let top = CGPoint(x: x(last.y), y: y(profile.height))
            area.addLine(to: top); line.addLine(to: top)
        }
        area.addLine(to: CGPoint(x: 0, y: y(profile.height)))
        area.closeSubpath()
        // Neutral: green is kept for the primary action (calm redesign).
        context.fill(area, with: .color(StudioColor.textPrimary.opacity(0.18)))
        context.stroke(line, with: .color(StudioColor.textPrimary), lineWidth: 2)
        // The process layer height, dashed.
        var base = Path()
        base.move(to: CGPoint(x: x(profile.base), y: 0)); base.addLine(to: CGPoint(x: x(profile.base), y: size.height))
        context.stroke(base, with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        // The brush and its edit area while painting.
        if let cursor = session.cursor {
            let top = y(cursor + session.band / 2), bottom = y(cursor - session.band / 2)
            context.fill(Path(CGRect(x: 0, y: top, width: size.width, height: max(bottom - top, 1))), with: .color(.white.opacity(0.14)))
            var mid = Path()
            mid.move(to: CGPoint(x: 0, y: y(cursor))); mid.addLine(to: CGPoint(x: size.width, y: y(cursor)))
            context.stroke(mid, with: .color(.white.opacity(0.9)), lineWidth: 1.5)
        }
    }
}

/// The card on the canvas's right edge: the strip, its scale, and desktop's
/// Adaptive, Smooth and Reset.
struct StudioLayerHeightCard: View {
    @ObservedObject var session: StudioLayerHeightSession
    @ObservedObject var model: StudioModel
    let object: StudioObject
    @State private var adaptiveOpen = false
    @State private var smoothOpen = false

    static let width: CGFloat = 188

    var body: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Layer height").studioFont(.rowLabel, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                Spacer(minLength: StudioSpace.x4)
                if let profile = session.profile {
                    Text("\(profile.layers) layers").studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("layerHeight.layers")
                }
            }
            if let profile = session.profile {
                StudioLayerHeightStrip(session: session)
                    .frame(maxHeight: .infinity)
                    .background(StudioColor.window, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                HStack {
                    Text(profile.minimum.formatted(.number.precision(.fractionLength(2))))
                    Spacer()
                    Text(StudioLayerHeightProfile.millimetres(profile.maximum))
                }
                .studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textTertiary)
                .accessibilityHidden(true)
                // The model's colours while this tool is on (viewport layer tint).
                HStack(spacing: StudioSpace.x12) {
                    legend("Thinner", Color(red: 0.28, green: 0.58, blue: 1.0))
                    legend("Thicker", Color(red: 1.0, green: 0.60, blue: 0.25))
                }
                .accessibilityHidden(true)
                Text(status(profile))
                    .studioFont(.footnote, monospacedDigits: true).foregroundStyle(StudioColor.textSecondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("layerHeight.status")
            } else {
                Text(session.message ?? "Reading layer heights…")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            buttons
        }
        .padding(StudioSpace.x16)
        .frame(width: Self.width)
        .frame(maxHeight: 560)
        // A floating panel like the Cut card: radius 26, panel fill, 0.5 pt edge, shadow.
        .studioPanel(radius: StudioRadius.panel)
        .task(id: object.id) { await session.load(object.id, model: model) }
        .onChange(of: model.documentRevision) { _, _ in Task { await session.load(object.id, model: model) } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Variable layer height")
        .accessibilityIdentifier("layerHeight.card")
    }

    private func legend(_ title: String, _ color: Color) -> some View {
        HStack(spacing: StudioSpace.x4) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
        }
    }

    private func status(_ profile: StudioLayerHeightProfile) -> String {
        if let cursor = session.cursor {
            return "At " + StudioLayerHeightProfile.millimetres(cursor) + ": "
                + profile.layerHeight(at: cursor).formatted(.number.precision(.fractionLength(3))) + " mm layers"
        }
        if let message = session.message { return message }
        return "Layers " + profile.rangeText
    }

    private var buttons: some View {
        // Why none of the buttons can be used right now (nil when idle).
        let blocked: String? = model.busy ? "Wait for the project to finish opening."
            : session.stroking ? "Finish painting first."
            : session.profile == nil ? (session.message ?? "Wait for the layer heights to load.") : nil
        let resetReason: String? = object.adaptiveLayers ? nil : "The object already uses the process layer height."
        return VStack(spacing: StudioSpace.x8) {
            VStack(spacing: StudioSpace.x8) {
                button("Adaptive", identifier: "layerHeight.adaptive") { adaptiveOpen = true }
                    .popover(isPresented: $adaptiveOpen) { adaptiveOptions }
                button("Smooth", identifier: "layerHeight.smooth") { smoothOpen = true }
                    .popover(isPresented: $smoothOpen) { smoothOptions }
            }
            button("Reset", identifier: "layerHeight.reset") { Task { await session.reset() } }
                .help(resetReason ?? "Back to the process layer height for the whole object")
                .studioDisabledReason(resetReason)
        }
        .studioDisabledReason(blocked)
    }

    /// A neutral secondary capsule across its column.
    private func button(_ title: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title) }
            .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, fullWidth: true))
            .accessibilityIdentifier(identifier)
    }

    private var adaptiveOptions: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            Text("Adaptive").studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
            Text("Thinner layers where the surface curves, thicker where it doesn't.")
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: StudioSpace.x4) {
                Slider(value: $session.quality, in: 0...1, step: 0.05)
                    .tint(StudioColor.textPrimary)
                    .accessibilityLabel("Quality / Speed")
                    .accessibilityValue(session.quality.formatted(.number.precision(.fractionLength(2))))
                    .accessibilityIdentifier("layerHeight.quality")
                HStack {
                    Text("Quality"); Spacer()
                    Text(session.quality.formatted(.number.precision(.fractionLength(2)))).monospacedDigit()
                    Spacer(); Text("Speed")
                }
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .accessibilityHidden(true)
            }
            applyButton(identifier: "layerHeight.adaptive.apply") { adaptiveOpen = false; Task { await session.adaptive() } }
        }
        .padding(StudioSpace.x16)
        .frame(width: 300)
        .presentationCompactAdaptation(.popover)
    }

    private var smoothOptions: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            Text("Smooth").studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
            Text("Evens out the whole object's layer heights.")
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
            Stepper(value: $session.radius, in: 1...10) {
                HStack {
                    Text("Radius").studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                    Spacer()
                    Text("\(session.radius)").studioFont(.value).foregroundStyle(StudioColor.textValue)
                }
            }
            .accessibilityIdentifier("layerHeight.radius")
            Toggle("Keep min", isOn: $session.keepMin)
                .studioFont(.rowLabel)
                .tint(StudioColor.accent)
                .help("Never make a layer thicker than it is")
                .accessibilityIdentifier("layerHeight.keepMin")
            applyButton(identifier: "layerHeight.smooth.apply") { smoothOpen = false; Task { await session.smooth() } }
        }
        .padding(StudioSpace.x16)
        .frame(width: 300)
        .presentationCompactAdaptation(.popover)
    }

    /// The popover's one primary: the green capsule with dark text.
    private func applyButton(identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text("Apply") }
            .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: true))
            .accessibilityIdentifier(identifier)
    }
}

/// The mode capsule's fields: the brush and its edit area.
struct StudioLayerHeightFields: View {
    @ObservedObject var session: StudioLayerHeightSession

    var body: some View {
        HStack(spacing: StudioSpace.x2) {
            ForEach(StudioLayerHeightBrush.allCases) { brush in
                let selected = session.brush == brush
                Button { session.brush = brush } label: {
                    Text(brush.title)
                        .studioFont(.rowLabel, weight: selected ? .semibold : nil)
                        .foregroundStyle(selected ? StudioColor.segmentSelectedText : StudioColor.textSecondary)
                        .lineLimit(1)
                        .padding(.horizontal, StudioSpace.x12)
                        .frame(minHeight: StudioSize.minimumTarget)
                        // The app's one selected style: the light pill.
                        .background(selected ? StudioColor.segmentSelected : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(brush.help)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("mode.layerHeight.brush." + brush.key)
            }
        }
        StudioBarDivider()
        bandStepper
    }

    private var bandStepper: some View {
        HStack(spacing: 0) {
            stepButton("minus", by: -1).disabled(session.band <= StudioLayerHeightSession.bands.lowerBound)
            VStack(spacing: 0) {
                Text("Edit area").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                Text(session.band.formatted(.number.precision(.fractionLength(1))) + " mm")
                    .studioFont(.value).foregroundStyle(StudioColor.textValue)
            }
            .fixedSize()
            stepButton("plus", by: 1).disabled(session.band >= StudioLayerHeightSession.bands.upperBound)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Edit area")
        .accessibilityValue(session.band.formatted(.number.precision(.fractionLength(1))) + " millimeters")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(1)
            case .decrement: step(-1)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("mode.layerHeight.band")
    }

    private func stepButton(_ symbol: String, by direction: Double) -> some View {
        Button { step(direction) } label: {
            StudioSymbol(symbol, size: 14, relativeTo: .body, color: StudioColor.textPrimary)
                .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                .contentShape(Capsule())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), capsule: true))
        .accessibilityIdentifier("mode.layerHeight.band." + (direction > 0 ? "plus" : "minus"))
    }

    private func step(_ direction: Double) {
        session.band = (session.band + direction * StudioLayerHeightSession.bandStep)
    }
}
