import SwiftUI
import simd

/// What paint mode paints (docs/specs/painting.md): desktop's Support
/// painting (L), Color painting (N) and Seam painting (P).
enum StudioPaintKind: String, CaseIterable, Identifiable, Sendable {
    case supports, colour, seam, fuzzy
    var id: String { rawValue }
    var title: String {
        switch self {
        case .supports: return "Supports"
        case .colour: return "Color"
        case .seam: return "Seam"
        case .fuzzy: return "Fuzzy skin"
        }
    }
    /// The undo step's name after Done.
    var undoName: String {
        switch self {
        case .supports: return "Paint Supports"
        case .colour: return "Paint Color"
        case .seam: return "Paint Seam"
        case .fuzzy: return "Paint Fuzzy Skin"
        }
    }
    var symbol: String {
        switch self {
        case .supports: return "square.stack.3d.down.forward"
        case .colour: return "paintpalette"
        case .seam: return "scribble"
        case .fuzzy: return "waveform"
        }
    }
}

/// Desktop's painting tools. Fill is smart fill for supports (stops at
/// folds) and bucket fill for colour (the touched colour, folds optional).
enum StudioPaintTool: String, CaseIterable, Identifiable, Sendable {
    case circle, sphere, triangle, height, fill
    var id: String { rawValue }
    var title: String {
        switch self {
        case .circle: return "Circle"
        case .sphere: return "Sphere"
        case .triangle: return "Triangle"
        case .height: return "Height range"
        case .fill: return "Fill"
        }
    }
    var symbol: String {
        switch self {
        case .circle: return "circle"
        case .sphere: return "circle.circle"
        case .triangle: return "triangle"
        case .height: return "arrow.up.and.down"
        case .fill: return "drop.fill"
        }
    }
    /// What the tool does, for its help text.
    var help: String {
        switch self {
        case .circle: return "Paints a circle, straight through what's under it"
        case .sphere: return "Paints inside a ball around the tip"
        case .triangle: return "Paints one triangle of the model"
        case .height: return "Paints a band around the object, from where you touch up"
        case .fill: return "Fills the area you touch, up to sharp edges"
        }
    }
    /// The tools desktop offers for each kind.
    static func tools(for kind: StudioPaintKind) -> [StudioPaintTool] {
        switch kind {
        case .supports: return [.circle, .sphere, .fill]
        case .colour: return [.circle, .sphere, .triangle, .height, .fill]
        case .seam: return [.circle, .sphere]
        case .fuzzy: return [.circle, .sphere, .triangle, .fill]
        }
    }
}

/// One colour of painted triangles in world millimetres (9 floats each).
struct StudioPaintGroup: Equatable, Sendable {
    var state: Int
    var vertices: [Float]
}

/// The painted triangles the canvas draws while painting.
struct StudioPaintOverlay: Equatable, Sendable {
    var groups: [StudioPaintGroup] = []
    var kind: StudioPaintKind = .supports
    var isEmpty: Bool { groups.allSatisfy { $0.vertices.isEmpty } }

    init() {}
    init(json: [Any], kind: StudioPaintKind) {
        self.kind = kind
        groups = json.compactMap { item in
            guard let group = item as? [String: Any], let state = (group["state"] as? NSNumber)?.intValue,
                  let values = group["vertices"] as? [Any] else { return nil }
            let floats = values.compactMap { ($0 as? NSNumber)?.floatValue }
            return floats.count % 9 == 0 ? StudioPaintGroup(state: state, vertices: floats) : nil
        }
    }
}

/// Full-resolution native cut, independent of display mesh sampling.
struct StudioPaintSectionGeometry: Equatable, Sendable {
    var triangles: [Float] = []
    var bedContour: [Float] = []
    init() {}
    init?(json: [String: Any]) {
        func values(_ key: String, multiple: Int) -> [Float]? {
            guard let raw = json[key] as? [Any], raw.count <= 3_000_000, raw.count % multiple == 0 else { return nil }
            var result: [Float] = []; result.reserveCapacity(raw.count)
            for value in raw {
                guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      n.doubleValue.isFinite, abs(n.doubleValue) <= 1_000_000 else { return nil }
                result.append(n.floatValue)
            }
            return result
        }
        guard let triangles = values("triangles", multiple: 9), let lines = values("bed_contour", multiple: 6) else { return nil }
        self.triangles = triangles; bedContour = lines
    }
}

/// The paint session for the selected object: kind, brush, what it paints,
/// and the overlay. Strokes go to the engine in small batches; Done keeps the
/// paint as one undo step, Cancel keeps nothing.
@MainActor final class StudioPaintSession: ObservableObject {
    @Published private(set) var objectID: String?
    @Published var kind: StudioPaintKind = .supports
    @Published var tool: StudioPaintTool = .circle
    /// Brush radius in mm (desktop 0.4–8; colour from 0.1).
    @Published var size = 2.0 { didSet { if size != oldValue { size = min(max(size, minimumSize), 8) } } }
    /// 0 erase; supports and seam 1 enforce, 2 block; colour 1…N filament.
    @Published var state = 1
    /// Fingers paint instead of turning the view (Pencil always paints). On
    /// until an Apple Pencil is first used; then a finger moves the view.
    @Published var fingersPaint: Bool
    /// Remembers that a Pencil has painted (UserDefaults), so fingers start as view controls.
    static let pencilUsedKey = "paint.pencilUsed"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        fingersPaint = !defaults.bool(forKey: Self.pencilUsedKey)
    }

    /// The canvas saw an Apple Pencil in paint mode: the first time, fingers
    /// go back to moving the view (the switch on the bar can turn them on again).
    func pencilTouched() {
        guard !defaults.bool(forKey: Self.pencilUsedKey) else { return }
        defaults.set(true, forKey: Self.pencilUsedKey)
        fingersPaint = false
    }

    /// How to move the view with the current finger setting.
    var viewHint: String { fingersPaint ? "Two fingers turn the view, three move it" : "Drag with a finger to move the view" }
    /// Fill: the sharpest fold it crosses (desktop's smart fill angle).
    @Published var fillAngle = 30.0 { didSet { if fillAngle != oldValue { fillAngle = min(max(fillAngle, 0), 90) } } }
    /// Colour Fill: stop at sharp edges (on) or fill the whole touched colour.
    @Published var fillEdges = true
    /// Height range: the band's height from where you touch, mm.
    @Published var bandHeight = 2.0 { didSet { if bandHeight != oldValue { bandHeight = min(max(bandHeight, 0.2), 50) } } }
    /// Supports: overhangs shown in the canvas, and painting limited to them.
    @Published var showOverhangs = false
    @Published var overhangsOnly = false
    /// Faces within this angle of facing straight down count as overhangs
    /// (desktop starts at the object's support threshold, 30° by default).
    @Published var overhangAngle = 30.0
    /// Desktop's Section view (ObjectClipper): 0 shows the whole object; more
    /// cuts it away from the camera's side, so the inside can be painted.
    @Published var section = 0.0 {
        didSet {
            if section != oldValue { section = min(max(section, 0), 1) }
            if section > 0 && sectionNormal == nil { sectionNormal = towardCamera }
            if section != oldValue { refreshSectionGeometry() }
        }
    }
    /// The cut's direction: toward the camera when the section began (desktop
    /// keeps it until Reset direction).
    @Published private(set) var sectionNormal: [Double]?
    /// From the object toward the camera; the canvas keeps it current.
    var towardCamera: [Double] = [0, 0, 1]
    /// The painted copy's world bounds (min x y z, max x y z).
    private var bounds: [Double]?
    /// Desktop's wireframe in the paint tools (Ctrl+Shift+Enter): the object's triangles drawn over it.
    @Published var showWireframe = false
    /// The Section view row shows above the paint bar; hiding it shows the whole object again.
    @Published var showSection = false { didSet { if !showSection { resetSection() } } }
    @Published private(set) var overlay = StudioPaintOverlay()
    @Published private(set) var sectionGeometry = StudioPaintSectionGeometry()
    @Published private(set) var areas: [Int: Double] = [:]
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var changed = false
    @Published private(set) var message: String?
    @Published private(set) var busy = false

    var minimumSize: Double { kind == .colour ? 0.1 : 0.4 }
    var active: Bool { objectID != nil }

    private weak var model: StudioModel?
    @Published private(set) var instanceID: String?
    @Published private(set) var hasPendingFailure = false
    private var acceptingStrokes = true
    private var finishRequested: Bool?
    private var sessionGeneration: UInt = 0
    private lazy var commands: StudioPaintCommandQueue = {
        let queue = StudioPaintCommandQueue { [weak self] operationID, operation in
            guard let self, let model = self.model else { return false }
            let generation = self.sessionGeneration
            let reply: [String: Any]?
            switch operation {
            case .stroke(let batch):
                let settings = batch.settings
                reply = await model.paintStroke(rays: batch.rays, camera: settings.camera, tool: settings.tool,
                    radius: settings.radius, state: settings.state, startsStroke: batch.starts, options: settings.options, operationID: operationID)
            case .undo: reply = await model.paintStep(redo: false, operationID: operationID)
            case .redo: reply = await model.paintStep(redo: true, operationID: operationID)
            case .eraseAll: reply = await model.paintEraseAll(operationID: operationID)
            case .gapFill(let area): reply = await model.paintGapFill(area, operationID: operationID)
            case .finish(let commit): return await model.paintEnd(commit: commit, kind: self.kind, operationID: operationID)
            }
            guard generation == self.sessionGeneration, self.active, let reply else { return false }
            self.adopt(reply); return true
        }
        queue.onFailure = { [weak self] in
            self?.hasPendingFailure = true
            self?.message = "Painting paused. Your pending marks are kept. Retry or discard painting."
        }
        return queue
    }()
    private var sectionTask: Task<Void, Never>?
    private var sectionGeneration: UInt = 0

    /// Starts painting `kind` on the object (ends any other session first).
    func begin(_ object: StudioObject, kind: StudioPaintKind, model: StudioModel) async {
        guard !busy else { return }
        if active, !(await finish(commit: true)) { return }
        guard let instance = model.editingInstance(for: object) else { return }
        self.model = model
        self.kind = kind
        if !StudioPaintTool.tools(for: kind).contains(tool) { tool = .circle }
        if kind != .colour && state > 2 { state = 1 }
        if kind == .fuzzy && state > 1 { state = 1 }
        if kind == .colour && state == 0 { state = 1 }
        size = max(size, minimumSize)
        busy = true
        let generation = sessionGeneration
        defer { if generation == sessionGeneration { busy = false } }
        guard let reply = await model.paintBegin(object, instanceID: instance.id, kind: kind) else {
            if generation == sessionGeneration { message = model.error == nil ? "This object can't be painted." : nil }
            return
        }
        guard generation == sessionGeneration else { return }
        commands.reset(); acceptingStrokes = true; finishRequested = nil; hasPendingFailure = false
        objectID = object.id
        instanceID = instance.id
        if let low = instance.boundsMin, let high = instance.boundsMax, low.count == 3, high.count == 3 { bounds = low + high } else { bounds = nil }
        section = 0; sectionNormal = nil
        adopt(reply)
        message = nil
        refreshSectionGeometry()
    }

    /// A finger or Pencil touched the object (or moved): one captured brush step.
    func stroke(origin: SIMD3<Double>, direction: SIMD3<Double>, camera: SIMD3<Double>, starts: Bool) {
        guard active, acceptingStrokes, !hasPendingFailure else { return }
        let settings = StudioPaintBatch.Settings(tool: tool, radius: size, state: state, height: bandHeight,
            angle: kind == .colour && !fillEdges ? -1 : fillAngle,
            overhang: kind == .supports && overhangsOnly ? overhangAngle : nil, section: sectionPlane, camera: camera)
        commands.append(.init(rays: [(origin, direction)], starts: starts, settings: settings))
    }

    func undo() async { guard acceptingStrokes else { return }; _ = await commands.submit(.undo) }
    func redo() async { guard acceptingStrokes else { return }; _ = await commands.submit(.redo) }
    func eraseAll() async { guard acceptingStrokes else { return }; _ = await commands.submit(.eraseAll) }
    func gapFill(_ area: Double) async { guard acceptingStrokes else { return }; _ = await commands.submit(.gapFill(area)) }

    func retryPending() async {
        guard active, hasPendingFailure else { return }
        let generation = sessionGeneration
        busy = true
        let succeeded = await commands.retry()
        guard generation == sessionGeneration else { return }
        busy = false
        guard succeeded else { return }
        hasPendingFailure = false; message = nil
        if finishRequested != nil { clear() }
    }

    /// Done joins the FIFO after every captured mark and history action.
    /// A failed request keeps this session open, including when another tool
    /// requested the finish. Cancel intentionally discards unsent marks.
    @discardableResult func finish(commit: Bool) async -> Bool {
        guard active else { return true }
        guard !busy else { return false }
        if commit && hasPendingFailure { return false }
        let generation = sessionGeneration
        acceptingStrokes = false; finishRequested = commit; busy = true
        let succeeded = commit ? await commands.submit(.finish(commit: true)) : await commands.discardAndFinish()
        guard generation == sessionGeneration else { return false }
        busy = false
        if succeeded { clear() }
        return succeeded
    }

    /// World points with (x, y, z)·p > w are cut away; nil while Section view
    /// is off. The plane moves from the object's camera-side edge (0) to its
    /// far edge (1), as desktop's ObjectClipper::set_position.
    var sectionPlane: [Double]? {
        guard section > 0, let normal = sectionNormal, let bounds else { return nil }
        return Self.sectionPlane(normal: normal, bounds: bounds, section: section)
    }
    nonisolated static func sectionPlane(normal: [Double], bounds: [Double], section: Double) -> [Double]? {
        guard section > 0, normal.count == 3, bounds.count == 6 else { return nil }
        let length = sqrt(normal.reduce(0) { $0 + $1 * $1 })
        guard length > 1e-9 else { return nil }
        let n = normal.map { $0 / length }
        let center = (0..<3).map { (bounds[$0] + bounds[$0 + 3]) / 2 }
        let radius = sqrt((0..<3).reduce(0) { $0 + pow(bounds[$1 + 3] - bounds[$1], 2) }) / 2
        let distance = zip(n, center).reduce(0) { $0 + $1.0 * $1.1 } + radius - 2 * radius * section
        return n + [distance]
    }

    /// Desktop's Reset direction: the whole object again; the next cut faces the camera.
    func resetSection() { section = 0; sectionNormal = nil }

    /// Coalesce slider movement; a late result can never fill a newer plane or
    /// another paint session. Geometry calculation does not author anything.
    private func refreshSectionGeometry() {
        sectionTask?.cancel(); sectionGeneration &+= 1
        sectionGeometry = StudioPaintSectionGeometry()
        guard let model, let objectID, let instanceID else { return }
        let generation = sectionGeneration, plane = sectionPlane ?? []
        sectionTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            guard !Task.isCancelled else { return }
            let reply = await model.paintSection(objectID: objectID, instanceID: instanceID, plane: plane)
            guard !Task.isCancelled, let self, self.sectionGeneration == generation,
                  self.objectID == objectID, self.instanceID == instanceID,
                  (self.sectionPlane ?? []) == plane, let reply,
                  reply["object_id"] as? String == objectID, reply["instance_id"] as? String == instanceID,
                  let geometry = StudioPaintSectionGeometry(json: reply) else { return }
            self.sectionGeometry = geometry
        }
    }

    /// Desktop's warning while a sinking object is painted.
    var paintsAcrossThePlate: Bool { (bounds?[2] ?? 0) < StudioPlacementLimits.sinkingThreshold }

    func clear() {
        // Retire the session before property observers reset the section.
        sessionGeneration &+= 1; busy = false
        objectID = nil; instanceID = nil
        sectionTask?.cancel(); sectionTask = nil; sectionGeneration &+= 1
        sectionGeometry = StudioPaintSectionGeometry()
        bounds = nil; showSection = false
        overlay = StudioPaintOverlay(); areas = [:]
        canUndo = false; canRedo = false; changed = false
        commands.reset(); hasPendingFailure = false; acceptingStrokes = true; finishRequested = nil; message = nil
    }

    private func adopt(_ reply: [String: Any]) {
        overlay = StudioPaintOverlay(json: reply["overlay"] as? [Any] ?? [], kind: kind)
        var next: [Int: Double] = [:]
        for (key, value) in reply["areas"] as? [String: Any] ?? [:] {
            if let state = Int(key), let area = (value as? NSNumber)?.doubleValue { next[state] = area }
        }
        areas = next
        canUndo = reply["can_undo"] as? Bool ?? false
        canRedo = reply["can_redo"] as? Bool ?? false
        changed = reply["changed"] as? Bool ?? changed
    }

    /// "Enforced 3.1 cm² · Blocked 0.4 cm²" or "Filament 2: 4.8 cm² · …".
    var status: String {
        func cm2(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(1))) + " cm²" }
        if kind == .colour {
            let parts = areas.sorted { $0.value > $1.value }.prefix(3).map { "Filament \($0.key): " + cm2($0.value) }
            if parts.isEmpty { return "Paint with a filament on the object" }
            return parts.joined(separator: " · ") + (areas.count > 3 ? " · +\(areas.count - 3) more" : "")
        }
        if kind == .fuzzy {
            let area = areas[1] ?? 0
            return area == 0 ? "Paint where the surface turns fuzzy" : "Fuzzy skin " + cm2(area)
        }
        let noun = kind == .seam ? "Seam" : ""
        let enforced = areas[1] ?? 0, blocked = areas[2] ?? 0
        if enforced == 0 && blocked == 0 { return kind == .seam ? "Paint where the seam goes, or where it must not" : "Paint where supports go, or where they must not" }
        return (noun.isEmpty ? "" : noun + " ") + "Enforced " + cm2(enforced) + " · Blocked " + cm2(blocked)
    }
}

// MARK: - Views

/// Paint mode's bar (bottom of the canvas): one fixed-width calm panel
/// (drift B7) with, top to bottom, the plate note, Section view, what it paints
/// with (states or filament swatches) and the finger switch, then the brush,
/// its setting, Undo, Redo and ⋯. The instruction lives in the top capsule
/// (`StudioPaintModeCapsule`). Pencil paints at once; fingers paint while
/// "Paint with finger" is on (two fingers then turn the view), else they move it.
struct StudioPaintBar: View {
    @ObservedObject var session: StudioPaintSession
    @ObservedObject var model: StudioModel
    let colors: StudioMaterialColors
    let done: () -> Void
    @State private var confirmingCancel = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// The bar keeps one width while tools and kinds change (it grows only for large text).
    static let width: CGFloat = 680
    @ScaledMetric(relativeTo: .subheadline) private var scaledWidth: CGFloat = StudioPaintBar.width
    /// Never wider than a 13-inch canvas beside the sidebar.
    private var barWidth: CGFloat { min(max(scaledWidth, Self.width), 900) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let object = model.objects.first(where: { $0.id == session.objectID }), object.instances.count > 1 {
                Text("Paint applies to all \(object.instances.count) copies of this object.")
                    .studioFont(.footnote)
                    .foregroundStyle(StudioColor.textSecondary)
                    .padding(StudioSpace.x8)
                    .accessibilityIdentifier("paint.sharedCopies")
                rowDivider
            }
            // Desktop: "Painting below the build plate is not allowed."
            if session.paintsAcrossThePlate {
                Text("Nothing below the plate is painted.")
                    .studioFont(.footnote)
                    .foregroundStyle(StudioColor.textSecondary)
                    .padding(.horizontal, StudioSpace.x12)
                    .frame(minHeight: 32)
                    .accessibilityIdentifier("paint.belowPlate")
                rowDivider
            }
            if session.showSection {
                sectionRow
                rowDivider
            }
            if session.hasPendingFailure {
                Button("Retry pending paint") { Task { await session.retryPending(); if !session.active { done() } } }
                    .accessibilityIdentifier("paint.retry")
                    .padding(StudioSpace.x8)
                    .disabled(session.busy)
                rowDivider
            }
            // What it paints with, and the finger switch.
            HStack(spacing: StudioSpace.x4) {
                states
                Spacer(minLength: StudioSpace.x4)
                ViewThatFits(in: .horizontal) {
                    fingerSwitch(compact: false).fixedSize()
                    fingerSwitch(compact: true)
                }
            }
            rowDivider
            HStack(spacing: StudioSpace.x4) {
                tools
                if session.tool != .triangle {
                    divider
                    toolSetting
                }
                Spacer(minLength: StudioSpace.x8)
                iconButton("Undo stroke", symbol: "arrow.uturn.backward", id: "paint.undo", enabled: session.canUndo) {
                    Task { await session.undo() }
                }
                iconButton("Redo stroke", symbol: "arrow.uturn.forward", id: "paint.redo", enabled: session.canRedo) {
                    Task { await session.redo() }
                }
                divider
                moreMenu
            }
        }
        .padding(StudioSpace.x4)
        .frame(maxWidth: barWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .studioChrome(radius: StudioRadius.panel)
        .confirmationDialog("Discard painting from this session?", isPresented: $confirmingCancel, titleVisibility: .visible) {
            Button("Discard painting", role: .destructive) { Task { if await session.finish(commit: false) { done() } } }
            Button("Keep painting", role: .cancel) {}
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("paint.bar")
    }

    private var moreMenu: some View {
        Menu {
            // Desktop's Section view: cut the object away to paint inside it.
            Toggle("Section view", systemImage: "square.split.diagonal", isOn: $session.showSection)
            // Desktop's wireframe: see the triangles the Triangle tool paints.
            Toggle("Show wireframe", systemImage: "triangle", isOn: $session.showWireframe)
            if session.kind == .supports {
                Section("Overhangs") {
                    Toggle("Show overhangs", isOn: $session.showOverhangs)
                    Toggle("Paint overhangs only", isOn: $session.overhangsOnly)
                    Picker("Overhang angle", selection: $session.overhangAngle) {
                        ForEach([20.0, 30.0, 40.0, 50.0, 60.0], id: \.self) { Text("\(Int($0))°").tag($0) }
                    }
                }
            }
            Button("Erase all painting", systemImage: "eraser") { Task { await session.eraseAll() } }
            // Desktop's Gap fill: small leftover patches take the paint around them.
            if session.kind == .supports || session.kind == .colour {
                Menu("Gap fill", systemImage: "square.dashed.inset.filled") {
                    ForEach([0.5, 1.0, 2.0, 5.0], id: \.self) { area in
                        Button("Patches under \(area.formatted()) mm²") { Task { await session.gapFill(area) } }
                    }
                }
                .accessibilityIdentifier("paint.gapFill")
            }
            Button("Cancel painting", systemImage: "xmark", role: .destructive) {
                if session.changed { confirmingCancel = true } else { Task { if await session.finish(commit: false) { done() } } }
            }
        } label: {
            StudioSymbol("ellipsis", size: 18, relativeTo: .body, weight: .semibold, color: StudioColor.textPrimary)
                .frame(width: StudioSize.iconButton, height: StudioSize.iconButton).contentShape(Rectangle())
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), capsule: true))
        .accessibilityLabel("More paint options")
        .accessibilityIdentifier("paint.more")
    }

    /// A 0.5 pt line between the bar's rows.
    private var rowDivider: some View {
        Rectangle().fill(StudioColor.divider).frame(height: 0.5)
            .padding(.horizontal, StudioSpace.x8)
            .accessibilityHidden(true)
    }

    /// Desktop's Section view slider: 0 the whole object, 100 % all cut away,
    /// from the side facing the camera; Reset direction starts over facing it.
    private var sectionRow: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x8))
            : AnyLayout(HStackLayout(spacing: StudioSpace.x8))
        return layout {
            HStack(spacing: StudioSpace.x8) {
                Text("Section view").studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                    .fixedSize()
                Slider(value: $session.section, in: 0...1)
                    .tint(StudioColor.textPrimary)
                    .frame(width: 220)
                    .accessibilityLabel("Section view")
                    .accessibilityValue(StudioPaintBar.percent(session.section))
                    .accessibilityIdentifier("paint.section")
                Text(StudioPaintBar.percent(session.section))
                    .studioFont(.value)
                    .foregroundStyle(StudioColor.textValue)
                    .frame(minWidth: 40, alignment: .trailing)
                    .fixedSize()
            }
            HStack(spacing: StudioSpace.x8) {
                Spacer(minLength: 0)
                StudioModePill("Reset direction", identifier: "paint.section.reset") { session.resetSection() }
                    .fixedSize()
                    .disabled(session.section == 0)
                Button { session.showSection = false } label: {
                    StudioSymbol("xmark", size: 14, relativeTo: .body, weight: .semibold, color: StudioColor.textSecondary)
                        .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget).contentShape(Rectangle())
                }
                .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), capsule: true))
                .accessibilityLabel("Hide section view")
                .accessibilityIdentifier("paint.section.close")
            }
        }
        .padding(.leading, StudioSpace.x12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("paint.sectionRow")
    }

    static func percent(_ value: Double) -> String { "\(Int((value * 100).rounded())) %" }

    private var divider: some View { StudioBarDivider(height: 28).padding(.horizontal, StudioSpace.x4) }

    /// "Paint with finger": on, one finger paints and two turn the view; off,
    /// only the Pencil (and a tap) paints and a finger moves the view. A button
    /// with an On/Off value (not a toggle trait), so it is found as a button.
    private func fingerSwitch(compact: Bool) -> some View {
        let on = session.fingersPaint
        return Button { session.fingersPaint.toggle() } label: {
            HStack(spacing: StudioSpace.x8) {
                StudioSymbol("hand.draw", size: 15, relativeTo: .footnote,
                             color: on ? StudioColor.segmentSelectedText : StudioColor.textSecondary)
                if !compact {
                    Text("Paint with finger")
                        .studioFont(.rowLabel, weight: on ? .semibold : nil)
                        .foregroundStyle(on ? StudioColor.segmentSelectedText : StudioColor.textPrimary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, compact ? StudioSpace.x4 : StudioSpace.x12)
            .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
            .background(on ? StudioColor.segmentSelected : StudioColor.selectedRow, in: Capsule())
            .contentShape(Capsule())
            .animation(.easeOut(duration: 0.2), value: on)
        }
        .buttonStyle(.plain)
        .help("Paint with finger: one finger paints, two turn the view")
        .accessibilityLabel("Paint with finger")
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityIdentifier("paint.fingers")
    }

    @ViewBuilder private var states: some View {
        if session.kind == .colour {
            let count = model.selection.filaments.count
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) { swatches }
            }
            .frame(width: CGFloat(min(count, 8)) * StudioSize.minimumTarget)
            .scrollDisabled(count <= 8)
        } else if session.kind == .fuzzy {
            chip("Add", symbol: nil, on: session.state == 1, id: "paint.state.add") { session.state = 1 }
        } else {
            chip("Enforce", symbol: nil, on: session.state == 1, id: "paint.state.enforce") { session.state = 1 }
            chip("Block", symbol: nil, on: session.state == 2, id: "paint.state.block") { session.state = 2 }
        }
        chip("Erase", symbol: "eraser", on: session.state == 0, id: "paint.state.erase") { session.state = 0 }
    }

    /// One swatch per project filament (more than eight scroll): the shared
    /// `StudioFilamentChip`, the chosen one ringed in the light selection colour.
    private var swatches: some View {
        ForEach(Array(model.selection.filaments.enumerated()), id: \.offset) { index, _ in
            let on = session.state == index + 1
            Button { session.state = index + 1 } label: {
                StudioFilamentChip(number: index + 1, color: colors.value(at: index), size: StudioSize.swatchLarge)
                    .padding(3)
                    .overlay(RoundedRectangle(cornerRadius: StudioRadius.swatch + 3, style: .continuous)
                        .strokeBorder(on ? StudioColor.segmentSelected : .clear, lineWidth: 2))
                    .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Filament \(index + 1)")
            .accessibilityAddTraits(session.state == index + 1 ? .isSelected : [])
            .accessibilityIdentifier("paint.filament.\(index + 1)")
        }
    }

    /// The kind's tools: icons, the chosen one with its name.
    private var tools: some View {
        HStack(spacing: StudioSpace.x2) {
            ForEach(StudioPaintTool.tools(for: session.kind)) { tool in
                let on = session.tool == tool
                Button { session.tool = tool } label: {
                    HStack(spacing: StudioSpace.x4) {
                        StudioSymbol(tool.symbol, size: 15, relativeTo: .body,
                                     color: on ? StudioColor.segmentSelectedText : StudioColor.textSecondary)
                        if on {
                            Text(tool.title).studioFont(.rowLabel, weight: .semibold)
                                .foregroundStyle(StudioColor.segmentSelectedText)
                                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(.horizontal, on ? StudioSpace.x12 : 0)
                    .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                    // The one selected style: the light pill, as the active canvas tool.
                    .background(on ? StudioColor.segmentSelected : .clear, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(tool.title + ": " + tool.help)
                .accessibilityLabel(tool.title)
                .accessibilityHint(tool.help)
                .accessibilityAddTraits(on ? .isSelected : [])
                .accessibilityIdentifier("paint.tool.\(tool.rawValue)")
            }
        }
    }

    /// The chosen tool's one setting: brush size, band height, or fill angle.
    @ViewBuilder private var toolSetting: some View {
        switch session.tool {
        case .circle, .sphere:
            stepper(value: session.size, unit: "mm", id: "paint.size", less: "Smaller brush", more: "Larger brush",
                    canLess: session.size > session.minimumSize, canMore: session.size < 8,
                    down: { session.size = (session.size - 0.2 * (session.size > 1 ? 2.5 : 1)).rounded(toPlaces: 1) },
                    up: { session.size = (session.size + 0.2 * (session.size >= 1 ? 2.5 : 1)).rounded(toPlaces: 1) })
        case .height:
            stepper(value: session.bandHeight, unit: "mm", id: "paint.height", less: "Lower band", more: "Taller band",
                    canLess: session.bandHeight > 0.2, canMore: session.bandHeight < 50,
                    down: { session.bandHeight = (session.bandHeight - (session.bandHeight > 2 ? 1 : 0.2)).rounded(toPlaces: 1) },
                    up: { session.bandHeight = (session.bandHeight + (session.bandHeight >= 2 ? 1 : 0.2)).rounded(toPlaces: 1) })
        case .fill:
            fillMenu
        case .triangle:
            EmptyView()
        }
    }

    /// Fill's one setting as a compact menu: where the fill stops.
    private var fillMenu: some View {
        let whole = session.kind == .colour && !session.fillEdges
        return Menu {
            if session.kind == .colour {
                Button { session.fillEdges = false } label: {
                    if whole { Label("Whole color", systemImage: "checkmark") } else { Text("Whole color") }
                }
            }
            Section("Stop at edges sharper than") {
                ForEach([10.0, 20.0, 30.0, 45.0, 60.0, 90.0], id: \.self) { angle in
                    let on = !whole && session.fillAngle == angle
                    Button { session.fillEdges = true; session.fillAngle = angle } label: {
                        if on { Label("\(Int(angle))°", systemImage: "checkmark") } else { Text("\(Int(angle))°") }
                    }
                }
            }
        } label: {
            HStack(spacing: StudioSpace.x4) {
                Text(whole ? "Whole color" : "Edges \(Int(session.fillAngle))°")
                    .studioFont(.value).foregroundStyle(StudioColor.textValue)
                StudioSymbol("chevron.up.chevron.down", size: 11, relativeTo: .caption, weight: .semibold, color: StudioColor.textTertiary)
            }
            .padding(.horizontal, StudioSpace.x12)
            .frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), capsule: true))
        .help("Where the fill stops: at edges sharper than the angle, or (color) the whole color you touch")
        .accessibilityLabel("Fill stops at")
        .accessibilityValue(whole ? "Whole color" : "Edges sharper than \(Int(session.fillAngle)) degrees")
        .accessibilityIdentifier("paint.angle")
    }

    private func stepper(value: Double, unit: String, id: String, less: String, more: String, canLess: Bool, canMore: Bool,
                         digits: Int = 1, down: @escaping () -> Void, up: @escaping () -> Void) -> some View {
        HStack(spacing: 0) {
            iconButton(less, symbol: "minus", id: id + ".minus", enabled: canLess, action: down)
            Text(value.formatted(.number.precision(.fractionLength(digits))) + (unit == "°" ? "°" : " " + unit))
                .studioFont(.value).foregroundStyle(StudioColor.textValue)
                .frame(minWidth: 56)
                .accessibilityIdentifier(id)
            iconButton(more, symbol: "plus", id: id + ".plus", enabled: canMore, action: up)
        }
    }

    private func chip(_ title: String, symbol: String?, on: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: StudioSpace.x4) {
                if let symbol {
                    StudioSymbol(symbol, size: 13, relativeTo: .footnote,
                                 color: on ? StudioColor.segmentSelectedText : StudioColor.textSecondary)
                }
                Text(title).studioFont(.rowLabel, weight: on ? .semibold : nil)
            }
            .foregroundStyle(on ? StudioColor.segmentSelectedText : StudioColor.textSecondary)
            .padding(.horizontal, StudioSpace.x12)
            .frame(minHeight: StudioSize.minimumTarget)
            .background(on ? StudioColor.segmentSelected : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    private func iconButton(_ label: String, symbol: String, id: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            StudioSymbol(symbol, size: 16, relativeTo: .body, color: enabled ? StudioColor.textPrimary : StudioColor.textDisabled)
                .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget).contentShape(Capsule())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), capsule: true))
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10, Double(places))
        return (self * factor).rounded() / factor
    }
}

/// Paint mode's capsule under the toolbar, like the other tools' (the shared
/// `StudioModeCapsule`: symmetric insets, Done as a neutral secondary): what to
/// paint (Supports, Colour, Seam, Fuzzy skin), the one-line instruction (what is
/// painted, and how to move the view), and Done.
struct StudioPaintModeCapsule: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var session: StudioPaintSession
    @ObservedObject var model: StudioModel
    let done: () -> Void

    /// The normal capsule stays compact; accessibility guidance gets a separate wrapping card.
    static let instructionWidth: CGFloat = 320

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: StudioSpace.x8) {
                capsule(labelsAll: false, showsInstruction: false)
                instruction
                    .padding(StudioSpace.x12)
                    .frame(maxWidth: 680)
                    .studioChrome(radius: StudioRadius.panel)
            }
        } else {
            // Every kind labelled when it fits; else only the chosen kind keeps its name.
            ViewThatFits(in: .horizontal) {
                capsule(labelsAll: true)
                capsule(labelsAll: false)
            }
        }
    }

    private func capsule(labelsAll: Bool, showsInstruction: Bool = true) -> some View {
        StudioModeCapsule(identifier: "paint.capsule", doneIdentifier: "paint.done",
                          done: { Task { if await session.finish(commit: true) { done() } } }) {
            ForEach(StudioPaintKind.allCases) { kind in
                kindButton(kind, labelled: labelsAll || session.kind == kind)
            }
            if showsInstruction {
                StudioBarDivider(height: 28).padding(.horizontal, StudioSpace.x4)
                instruction
            }
        }
        .disabled(session.busy)
        .fixedSize()
        .accessibilityLabel("Paint")
    }

    private func kindButton(_ kind: StudioPaintKind, labelled: Bool) -> some View {
        let on = session.kind == kind
        return Button {
            guard kind != session.kind, let object = model.selectedObject else { return }
            Task { await session.begin(object, kind: kind, model: model) }
        } label: {
            // The chosen kind is the light pill, as the active canvas tool is.
            HStack(spacing: StudioSpace.x8) {
                StudioSymbol(kind.symbol, size: 15, relativeTo: .body,
                             color: on ? StudioColor.segmentSelectedText : StudioColor.textSecondary)
                if labelled {
                    Text(kind.title)
                        .studioFont(.rowLabel, weight: on ? .semibold : nil)
                        .foregroundStyle(on ? StudioColor.segmentSelectedText : StudioColor.textSecondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, labelled ? StudioSpace.x12 : 0)
            .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
            .background(on ? StudioColor.segmentSelected : .clear, in: Capsule())
            .contentShape(Capsule())
            .animation(.easeOut(duration: 0.2), value: on)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(kind.title)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("paint.tab.\(kind.rawValue)")
    }

    /// What is painted (or what to do), and how the view moves with the finger setting.
    private var instruction: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(session.message ?? session.status)
                .studioFont(.footnote, monospacedDigits: true)
                .foregroundStyle(StudioColor.textPrimary)
                .accessibilityIdentifier("paint.status")
            Text(session.viewHint)
                .studioFont(.caption)
                .foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("paint.viewHint")
        }
        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
        .truncationMode(.tail)
        .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : Self.instructionWidth,
               alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.trailing, StudioSpace.x8)
    }
}

/// Colour paint kept in the project, for the canvas outside paint mode
/// (desktop shows it in the filament colours): per object, the painted
/// triangles in object coordinates, grouped by filament.
struct StudioColourPaint {
    struct Group { let state: Int; let vertices: [Float] }
    let objectID: String
    let groups: [Group]

    init?(json: [String: Any]) {
        guard let id = json["object_id"] as? String else { return nil }
        objectID = id
        groups = (json["groups"] as? [[String: Any]] ?? []).compactMap { group in
            guard let state = (group["state"] as? NSNumber)?.intValue, state > 0,
                  let values = group["vertices"] as? [NSNumber], !values.isEmpty, values.count % 9 == 0 else { return nil }
            return Group(state: state, vertices: values.map(\.floatValue))
        }
        if groups.isEmpty { return nil }
    }
}
