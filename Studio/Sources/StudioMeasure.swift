import SwiftUI
import UIKit
import simd

/// A feature the Measure tool picked (desktop GLGizmoMeasure SurfaceFeature),
/// in world millimetres, as the engine's `measure_pick` returns it.
enum StudioMeasureFeature: Equatable, Sendable {
    case point(SIMD3<Double>)
    case edge(start: SIMD3<Double>, end: SIMD3<Double>)
    case circle(center: SIMD3<Double>, radius: Double, normal: SIMD3<Double>)
    case plane(normal: SIMD3<Double>, point: SIMD3<Double>)

    init?(json: [String: Any]) {
        func vector(_ key: String) -> SIMD3<Double>? {
            guard let values = json[key] as? [Any], values.count == 3 else { return nil }
            let numbers = values.compactMap { ($0 as? NSNumber)?.doubleValue }
            return numbers.count == 3 && numbers.allSatisfy(\.isFinite) ? SIMD3(numbers[0], numbers[1], numbers[2]) : nil
        }
        switch json["type"] as? String {
        case "point": guard let p = vector("point") else { return nil }; self = .point(p)
        case "edge": guard let a = vector("start"), let b = vector("end") else { return nil }; self = .edge(start: a, end: b)
        case "circle":
            guard let c = vector("center"), let n = vector("normal"), let r = (json["radius"] as? NSNumber)?.doubleValue else { return nil }
            self = .circle(center: c, radius: r, normal: n)
        case "plane": guard let n = vector("normal"), let p = vector("point") else { return nil }; self = .plane(normal: n, point: p)
        default: return nil
        }
    }

    /// Desktop's chip text: "Plane", "Vertex", "Edge · Length 20.00 mm", "Circle · Diameter 10.00 mm".
    var title: String {
        switch self {
        case .point: return "Vertex"
        case .edge(let a, let b): return "Edge · Length " + StudioMeasureResult.millimetres(simd_length(b - a))
        case .circle(_, let r, _): return "Circle · Diameter " + StudioMeasureResult.millimetres(2 * r)
        case .plane: return "Plane"
        }
    }

    var isPlane: Bool { if case .plane = self { return true } else { return false } }

    /// Edges and circles can be measured from their centre (desktop "Use center").
    var hasCenter: Bool {
        switch self { case .edge, .circle: return true; default: return false }
    }
}

struct StudioMeasurePick: Equatable, Identifiable, Sendable {
    let id: Int
    let feature: StudioMeasureFeature
}

/// Desktop's result rows: Angle, (Perpendicular) distance, Direct distance, Distance XYZ.
struct StudioMeasureResult: Equatable, Sendable {
    var angleDegrees: Double?
    var distance: Double?
    var perpendicular = false
    var directDistance: Double?
    var xyz: SIMD3<Double>?
    var from: SIMD3<Double>?
    var to: SIMD3<Double>?

    init(json: [String: Any]) {
        func number(_ key: String) -> Double? {
            guard let value = (json[key] as? NSNumber)?.doubleValue, value.isFinite else { return nil }
            return value
        }
        func vector(_ key: String) -> SIMD3<Double>? {
            guard let values = (json[key] as? [Any])?.compactMap({ ($0 as? NSNumber)?.doubleValue }), values.count == 3 else { return nil }
            return SIMD3(values[0], values[1], values[2])
        }
        angleDegrees = number("angle_deg")
        distance = number("distance")
        perpendicular = json["perpendicular"] as? Bool ?? false
        directDistance = number("direct_distance")
        xyz = vector("xyz")
        from = vector("from"); to = vector("to")
    }

    static func millimetres(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(2)).grouping(.never)) + " mm"
    }

    /// The card's rows, in desktop order.
    var rows: [(title: String, value: String)] {
        var rows: [(String, String)] = []
        if let angleDegrees { rows.append(("Angle", angleDegrees.formatted(.number.precision(.fractionLength(2))) + "°")) }
        if let distance { rows.append((perpendicular ? "Perpendicular distance" : "Distance", Self.millimetres(distance))) }
        if let directDistance { rows.append(("Direct distance", Self.millimetres(directDistance))) }
        if let xyz {
            let parts = zip(["X", "Y", "Z"], [xyz.x, xyz.y, xyz.z]).map { $0 + " " + abs($1).formatted(.number.precision(.fractionLength(2))) }
            rows.append(("Distance XYZ", parts.joined(separator: "  ") + " mm"))
        }
        return rows
    }

    /// The card as text for Copy.
    var text: String { rows.map { $0.title + ": " + $0.value }.joined(separator: "\n") }
}

/// What the viewport draws for the Measure tool: points, segments and circles
/// in world millimetres, projected every frame so they follow the camera.
struct StudioMeasureMarkers: Equatable, Sendable {
    var points: [SIMD3<Double>] = []
    var segments: [(SIMD3<Double>, SIMD3<Double>)] = []
    var circles: [(center: SIMD3<Double>, radius: Double, normal: SIMD3<Double>)] = []
    /// A picked plane, tinted by the mesh shader like Lay on face's.
    var plane: (normal: SIMD3<Double>, point: SIMD3<Double>)?
    /// The measured span, drawn as a dashed line.
    var span: (SIMD3<Double>, SIMD3<Double>)?

    var isEmpty: Bool { points.isEmpty && segments.isEmpty && circles.isEmpty && plane == nil && span == nil }

    static func == (a: Self, b: Self) -> Bool {
        a.points == b.points && a.segments.map { [$0.0, $0.1] } == b.segments.map { [$0.0, $0.1] }
            && a.circles.map { [$0.center, $0.normal, SIMD3(repeating: $0.radius)] } == b.circles.map { [$0.center, $0.normal, SIMD3(repeating: $0.radius)] }
            && a.plane?.normal == b.plane?.normal && a.plane?.point == b.plane?.point
            && a.span?.0 == b.span?.0 && a.span?.1 == b.span?.1
    }
}

/// The Measure tool's state: two picks (a third tap replaces the second, as
/// desktop does), Point mode, "Use centre" per pick, and the result.
@MainActor final class StudioMeasureSession: ObservableObject {
    @Published private(set) var first: StudioMeasurePick?
    @Published private(set) var second: StudioMeasurePick?
    @Published var pointMode = false
    @Published var firstCenter = false { didSet { if firstCenter != oldValue { refreshTask() } } }
    @Published var secondCenter = false { didSet { if secondCenter != oldValue { refreshTask() } } }
    @Published private(set) var result: StudioMeasureResult?
    @Published private(set) var message: String?
    private var revision: UInt64?
    private weak var model: StudioModel?

    /// A tap on the canvas: the engine picks the feature under the ray.
    func tap(origin: SIMD3<Double>, direction: SIMD3<Double>, model: StudioModel) async {
        self.model = model
        if revision != model.documentRevision { clear() }
        guard let pick = await model.measurePick(origin: origin, direction: direction, mode: pointMode ? "point" : "feature") else {
            message = first == nil ? "Tap a part of a model to measure from." : "Nothing there. Tap a part of a model."
            return
        }
        revision = model.documentRevision
        message = nil
        if first == nil { first = pick; firstCenter = false }
        else { second = pick; secondCenter = false }
        await refresh()
    }

    /// Esc: removes the second pick, then the first (desktop order).
    func stepBack() -> Bool {
        if second != nil { second = nil; result = nil; return true }
        if first != nil { first = nil; return true }
        return false
    }

    func clear() {
        first = nil; second = nil; result = nil; message = nil; firstCenter = false; secondCenter = false; revision = nil
    }

    /// Desktop's Assemble actions for two picks: faces can be made parallel,
    /// centred or set apart; any two features can snap point to point.
    var canAssembleFaces: Bool { first?.feature.isPlane == true && second?.feature.isPlane == true }

    /// Moves what feature 2 is on (desktop's Measure assembly); the picks
    /// describe the old place afterwards, so they clear.
    func assemble(_ action: String, distance: Double = 0) async {
        guard let model, let first, let second else { return }
        if await model.measureAssemble(first.id, second.id, action: action, distance: distance) {
            clear()
            message = "Moved. Tap two features to measure again."
        } else if let error = model.error {
            message = error
        }
    }

    private func refreshTask() { Task { await refresh() } }

    private func refresh() async {
        guard let model, let first, let second else { result = nil; return }
        result = await model.measureBetween(first.id, second.id, firstCenter: firstCenter, secondCenter: secondCenter)
        if result == nil { message = "The project changed. Tap the features again."; clear() }
    }

    var markers: StudioMeasureMarkers {
        var markers = StudioMeasureMarkers()
        for (pick, center) in [(first, firstCenter), (second, secondCenter)] {
            guard let pick else { continue }
            switch pick.feature {
            case .point(let p): markers.points.append(p)
            case .edge(let a, let b):
                markers.segments.append((a, b))
                if center { markers.points.append((a + b) / 2) }
            case .circle(let c, let r, let n):
                markers.circles.append((c, r, n))
                if center { markers.points.append(c) }
            case .plane(let n, let p): if markers.plane == nil { markers.plane = (n, p) }
            }
        }
        if let from = result?.from, let to = result?.to { markers.span = (from, to) }
        return markers
    }
}

/// The Measure tool's mode bar: the two picks, the result and its actions.
struct StudioMeasureFields: View {
    @ObservedObject var session: StudioMeasureSession
    @State private var askingDistance = false
    @State private var distanceText = "0"
    @State private var askingAngle = false
    @State private var angleText = "90"

    var body: some View {
        if session.first == nil {
            Text(session.message ?? "Tap two features to measure between them")
                .studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                .padding(.horizontal, StudioSpace.x12)
                .accessibilityIdentifier("mode.measure.hint")
        } else {
            chip(1, session.first, center: $session.firstCenter)
            chip(2, session.second, center: $session.secondCenter)
            if let result = session.result {
                ForEach(result.rows, id: \.title) { row in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(row.title).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                        Text(row.value).studioFont(.value).foregroundStyle(StudioColor.textValue)
                    }
                    .padding(.horizontal, StudioSpace.x8)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("mode.measure.result." + row.title)
                }
                Button { UIPasteboard.general.string = result.text } label: {
                    StudioSymbol("doc.on.doc", size: 16, relativeTo: .body, color: StudioColor.textPrimary)
                        .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                        .contentShape(Capsule())
                }
                .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), capsule: true))
                .accessibilityLabel("Copy measurement")
                .accessibilityIdentifier("mode.measure.copy")
            } else if let message = session.message {
                Text(message).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).lineLimit(1)
                    .padding(.horizontal, StudioSpace.x8)
            }
        }
        pill("Point", on: session.pointMode) { session.pointMode.toggle() }
            .help("Pick an exact point on the surface instead of a feature")
            .accessibilityValue(session.pointMode ? "On" : "Off")
            .accessibilityIdentifier("mode.measure.point")
        if session.first != nil && session.second != nil {
            // Desktop's Assemble: moves what feature 2 is on.
            Menu {
                if session.canAssembleFaces {
                    Button("Parallel", systemImage: "equal") { Task { await session.assemble("parallel") } }
                    Button("Center coincidence", systemImage: "scope") { Task { await session.assemble("center") } }
                    Button("Parallel distance…", systemImage: "arrow.left.and.right") { distanceText = "0"; askingDistance = true }
                }
                if session.second?.feature.isPlane == true {
                    Button("Flip by Face 2", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down") {
                        Task { await session.assemble("flip") }
                    }
                    Button("Rotate around center…", systemImage: "rotate.right") { angleText = "90"; askingAngle = true }
                }
                Button("Point to point", systemImage: "smallcircle.filled.circle") { Task { await session.assemble("point") } }
            } label: {
                Text("Assemble").studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                    .padding(.horizontal, StudioSpace.x12)
                    .frame(minHeight: StudioSize.minimumTarget)
                    .contentShape(Capsule())
            }
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(StudioPressStyle(fill: .selectedRow, capsule: true))
            .help("Move what feature 2 is on against feature 1")
            .accessibilityIdentifier("mode.measure.assemble")
            .alert("Parallel distance", isPresented: $askingDistance) {
                TextField("mm", text: $distanceText).keyboardType(.numbersAndPunctuation)
                Button("Set") {
                    if let value = StudioPlacementFormat.number(distanceText) { Task { await session.assemble("distance", distance: value) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Feature 2's face goes this far from feature 1's, along feature 1's normal.")
            }
            .alert("Rotate around center", isPresented: $askingAngle) {
                TextField("°", text: $angleText).keyboardType(.numbersAndPunctuation)
                Button("Turn") {
                    if let value = StudioPlacementFormat.number(angleText) { Task { await session.assemble("rotate", distance: value) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Feature 2's part turns this many degrees about its face's center line.")
            }
        }
        if session.first != nil {
            pill("Clear", on: false) { session.clear() }
                .accessibilityIdentifier("mode.measure.clear")
        }
    }

    /// A 44 pt capsule button: the quiet selected-row fill; `on` draws it as
    /// the light pill (Point mode), the app's one selected style.
    private func pill(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .studioFont(.rowLabel, weight: on ? .semibold : nil)
                .foregroundStyle(on ? StudioColor.segmentSelectedText : StudioColor.textPrimary)
                .padding(.horizontal, StudioSpace.x12)
                .frame(minHeight: StudioSize.minimumTarget)
                .background(on ? StudioColor.segmentSelected : StudioColor.selectedRow, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private func chip(_ number: Int, _ pick: StudioMeasurePick?, center: Binding<Bool>) -> some View {
        if let pick {
            Menu {
                if pick.feature.hasCenter { Toggle("Use center", isOn: center) }
            } label: {
                HStack(spacing: StudioSpace.x4) {
                    Text("\(number)").studioFont(.caption, weight: .semibold).foregroundStyle(StudioColor.textTertiary)
                    Text(center.wrappedValue ? "Center" : pick.feature.title).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                        .lineLimit(1)
                }
                .padding(.horizontal, StudioSpace.x12)
                .frame(minHeight: StudioSize.minimumTarget)
                .background(StudioColor.raised, in: Capsule())
                .contentShape(Capsule())
            }
            .menuStyle(.button).buttonStyle(.plain)
            .disabled(!pick.feature.hasCenter)
            .accessibilityLabel("Feature \(number): " + pick.feature.title)
            .accessibilityIdentifier("mode.measure.feature\(number)")
        }
    }
}
