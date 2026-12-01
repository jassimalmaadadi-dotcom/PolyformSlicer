import SwiftUI
import simd

/// Desktop's "After cut" choice for each side (GLGizmoAdvancedCut).
enum StudioCutOrientation: String, CaseIterable, Identifiable, Sendable {
    case keep
    case placeOnCut = "place_on_cut"
    case flip

    var id: String { rawValue }
    /// Desktop's words.
    var title: String {
        switch self {
        case .keep: return "Keep orientation"
        case .placeOnCut: return "Place on cut"
        case .flip: return "Flip"
        }
    }
}

/// Desktop's cut connectors (GLGizmoAdvancedCut): they join the two parts
/// again after the cut.
enum StudioCutConnectorType: String, CaseIterable, Identifiable, Sendable {
    case plug, dowel, snap, thread
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var help: String {
        switch self {
        case .plug: return "A peg on the lower part fits a hole in the upper"
        case .dowel: return "Holes in both parts and a separate pin to print"
        case .snap: return "A split peg on the lower part snaps into the upper"
        case .thread: return "A threaded peg on the lower part screws into the upper"
        }
    }
    /// Desktop: only a plug can be a frustum; a dowel is always a prism.
    var hasStyle: Bool { self == .plug }
    /// Desktop: snaps and threads are always round.
    var hasShape: Bool { self == .plug || self == .dowel }
}

/// Desktop's connector styles ("Prizm" there): straight sides or tapered.
enum StudioCutConnectorStyle: String, CaseIterable, Identifiable, Sendable {
    case prism, frustum
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

enum StudioCutConnectorShape: String, CaseIterable, Identifiable, Sendable {
    // Desktop's order.
    case triangle, square, hexagon, circle
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    /// Corners of its outline (a circle as 60, desktop's conflict check).
    var sides: Int {
        switch self {
        case .triangle: return 3
        case .square: return 4
        case .hexagon: return 6
        case .circle: return 60
        }
    }
}

/// One connector as placed: where on the cut plane (mm from the plane's
/// centre along its own X and Y, so it moves with the plane) and what it is,
/// with desktop's defaults (GLGizmoAdvancedCut).
struct StudioCutJoint: Equatable, Sendable {
    var spot: SIMD2<Double>
    var type = StudioCutConnectorType.plug
    var style = StudioCutConnectorStyle.prism
    var shape = StudioCutConnectorShape.circle
    /// Across, mm.
    var size = 2.5
    /// Added to the hole, mm (desktop's 0-2 mm slider).
    var sizeTolerance = 0.0
    /// Along the plane's normal, mm (desktop's "Depth ratio").
    var depth = 3.0
    var depthTolerance = 0.1
    /// Desktop's snap shape, as fractions of the size: Gap 10-50 %, Bulge 5 % up to the gap.
    var snapGap = 0.3
    var snapBulge = 0.15

    /// Its outline on the plane, corners where the engine's mesh has them
    /// (its_make_cylinder starts on the plane's +Y).
    var outline: [SIMD2<Double>] {
        let sides = shape.sides, radius = size / 2
        return (0..<sides).map { index in
            let angle = Double.pi / 2 + Double(index) / Double(sides) * 2 * .pi
            return spot + SIMD2(cos(angle), sin(angle)) * radius
        }
    }
}

/// Three doubles stored without SIMD3<Double>'s 32-byte alignment. Values
/// that cross async code must not be over-aligned: Swift's task allocator
/// traps ("freed pointer was not the last allocation").
struct StudioVector3: Equatable, Hashable, Sendable {
    var x: Double, y: Double, z: Double
    init(_ value: SIMD3<Double>) { x = value.x; y = value.y; z = value.z }
    var simd: SIMD3<Double> { SIMD3(x, y, z) }
}

/// One connector for the engine: where (world mm, on the plane) and what.
struct StudioCutConnector: Equatable, Sendable {
    private var stored: StudioVector3
    var position: SIMD3<Double> { get { stored.simd } set { stored = StudioVector3(newValue) } }
    var joint: StudioCutJoint
    init(position: SIMD3<Double>, joint: StudioCutJoint) { stored = StudioVector3(position); self.joint = joint }
}

/// The cut plane in world millimetres: through `center`, its normal the Z
/// axis turned by `rotation` (degrees about X, Y, Z, applied as the engine's
/// rotation_transform: Rz · Ry · Rx).
struct StudioCutPlane: Equatable, Sendable {
    private var storedCenter: StudioVector3
    private var storedRotation: StudioVector3
    var center: SIMD3<Double> { get { storedCenter.simd } set { storedCenter = StudioVector3(newValue) } }
    var rotation: SIMD3<Double> { get { storedRotation.simd } set { storedRotation = StudioVector3(newValue) } }
    init(center: SIMD3<Double>, rotation: SIMD3<Double> = .zero) {
        storedCenter = StudioVector3(center); storedRotation = StudioVector3(rotation)
    }

    var matrix: simd_double3x3 {
        let r = rotation * .pi / 180
        let x = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, cos(r.x), -sin(r.x)), SIMD3(0, sin(r.x), cos(r.x))])
        let y = simd_double3x3(rows: [SIMD3(cos(r.y), 0, sin(r.y)), SIMD3(0, 1, 0), SIMD3(-sin(r.y), 0, cos(r.y))])
        let z = simd_double3x3(rows: [SIMD3(cos(r.z), -sin(r.z), 0), SIMD3(sin(r.z), cos(r.z), 0), SIMD3(0, 0, 1)])
        return z * y * x
    }
    var normal: SIMD3<Double> { simd_normalize(matrix * SIMD3(0, 0, 1)) }
    var isHorizontal: Bool { abs(normal.x) < 1e-6 && abs(normal.y) < 1e-6 }

    /// Which side of the plane a point is on: > 0 above (the upper part).
    func side(_ point: SIMD3<Double>) -> Double { simd_dot(normal, point - center) }

    /// A point given in the plane's own mm, in the world.
    func world(_ local: SIMD2<Double>) -> SIMD3<Double> { center + matrix * SIMD3(local.x, local.y, 0) }

    /// Where a ray meets the plane, in the plane's own mm (nil when it runs
    /// along the plane or away from it).
    func local(origin: SIMD3<Double>, direction: SIMD3<Double>) -> SIMD2<Double>? {
        let facing = simd_dot(normal, direction)
        guard abs(facing) > 1e-9 else { return nil }
        let t = simd_dot(normal, center - origin) / facing
        guard t > 0, t.isFinite else { return nil }
        let local = matrix.transpose * (origin + direction * t - center)
        return SIMD2(local.x, local.y)
    }

    /// The plane's outline as a square `size` mm across, for the canvas.
    func outline(size: Double) -> [(SIMD3<Double>, SIMD3<Double>)] {
        let u = matrix * SIMD3(1, 0, 0) * (size / 2), v = matrix * SIMD3(0, 1, 0) * (size / 2)
        let corners = [center - u - v, center + u - v, center + u + v, center - u + v]
        return corners.indices.map { (corners[$0], corners[($0 + 1) % corners.count]) }
    }

    /// The rotation (degrees, Rz · Ry · Rx) that turns Z the way `matrix` does.
    static func angles(of matrix: simd_double3x3) -> SIMD3<Double> {
        // matrix[column][row]
        let sy = -matrix[0][2]
        var angles: SIMD3<Double>
        if abs(sy) < 0.999_999 {
            angles = SIMD3(atan2(matrix[1][2], matrix[2][2]), asin(sy), atan2(matrix[0][1], matrix[0][0]))
        } else {
            // Gimbal lock: X and Z turn about the same axis; keep X at 0.
            angles = SIMD3(0, sy > 0 ? .pi / 2 : -.pi / 2, atan2(-matrix[1][0], matrix[1][1]))
        }
        angles *= 180 / .pi
        // Tidy the rounding (−0, 179.999999…) so the fields read cleanly.
        return angles.replacing(with: 0, where: simd_abs(angles) .< 1e-9).rounded(toPlaces: 9)
    }
}

private extension SIMD3 where Scalar == Double {
    func rounded(toPlaces places: Int) -> SIMD3<Double> {
        let scale = pow(10, Double(places))
        return (self * scale).rounded(.toNearestOrEven) / scale
    }
}

/// The cut face for one plane (engine `cut_section`, desktop's clipper
/// islands): each island's outline and holes in the plane's own mm.
struct StudioCutSection: Equatable, Sendable {
    struct Island: Equatable, Sendable {
        var outline: [SIMD2<Double>]
        var holes: [[SIMD2<Double>]] = []
    }
    var islands: [Island]
    /// What it was read for: the object, its bounds and the plane.
    var key: StudioCutSessionKey

    init(islands: [Island], key: StudioCutSessionKey) {
        self.islands = islands; self.key = key
    }

    init?(json: [String: Any], key: StudioCutSessionKey) {
        guard let polygons = json["polygons"] as? [[String: Any]] else { return nil }
        func points(_ value: Any?) -> [SIMD2<Double>] {
            (value as? [[Any]] ?? []).compactMap { pair in
                guard pair.count == 2, let x = (pair[0] as? NSNumber)?.doubleValue, let y = (pair[1] as? NSNumber)?.doubleValue else { return nil }
                return SIMD2(x, y)
            }
        }
        islands = polygons.map { polygon in
            Island(outline: points(polygon["outline"]), holes: (polygon["holes"] as? [Any] ?? []).map { points($0) })
        }
            .filter { $0.outline.count >= 3 }
        self.key = key
    }

    /// The island a point is on (inside its outline, not in a hole).
    func island(containing point: SIMD2<Double>) -> Int? {
        islands.firstIndex { island in
            Self.inside(point, island.outline) && !island.holes.contains { Self.inside(point, $0) }
        }
    }

    /// The island with the most area.
    var largestIsland: Int? {
        islands.indices.max { Self.area(islands[$0].outline) < Self.area(islands[$1].outline) }
    }

    /// An island's middle: its area centroid, holes taken out (desktop's
    /// "Middle of geometry").
    func middle(of index: Int) -> SIMD2<Double>? {
        guard islands.indices.contains(index) else { return nil }
        var weighted = SIMD2<Double>(0, 0), total = 0.0
        for (polygon, sign) in [(islands[index].outline, 1.0)] + islands[index].holes.map({ ($0, -1.0) }) {
            guard let centroid = Self.centroid(polygon) else { continue }
            let area = Self.area(polygon) * sign
            weighted += centroid * area; total += area
        }
        guard total > 1e-9 else { return nil }
        return weighted / total
    }

    /// Even-odd point in polygon.
    static func inside(_ point: SIMD2<Double>, _ polygon: [SIMD2<Double>]) -> Bool {
        var inside = false
        var j = polygon.count - 1
        for i in polygon.indices {
            let a = polygon[i], b = polygon[j]
            if (a.y > point.y) != (b.y > point.y), point.x < (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }

    static func area(_ polygon: [SIMD2<Double>]) -> Double { abs(signedArea(polygon)) }

    private static func signedArea(_ polygon: [SIMD2<Double>]) -> Double {
        polygon.indices.reduce(0) { sum, i in
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            return sum + (a.x * b.y - b.x * a.y) / 2
        }
    }

    private static func centroid(_ polygon: [SIMD2<Double>]) -> SIMD2<Double>? {
        let area = signedArea(polygon)
        guard abs(area) > 1e-12 else { return nil }
        var sum = SIMD2<Double>(0, 0)
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            sum += (a + b) * (a.x * b.y - b.x * a.y)
        }
        return sum / (6 * area)
    }
}

/// What a cut face is read for: the object where it is now, and the plane.
struct StudioCutSessionKey: Equatable, Hashable, Sendable {
    var objectID: String
    var instanceID: String
    private var storedLow: StudioVector3
    private var storedHigh: StudioVector3
    private var storedCenter: StudioVector3
    private var storedRotation: StudioVector3
    var low: SIMD3<Double> { get { storedLow.simd } set { storedLow = StudioVector3(newValue) } }
    var high: SIMD3<Double> { get { storedHigh.simd } set { storedHigh = StudioVector3(newValue) } }
    var center: SIMD3<Double> { get { storedCenter.simd } set { storedCenter = StudioVector3(newValue) } }
    var rotation: SIMD3<Double> { get { storedRotation.simd } set { storedRotation = StudioVector3(newValue) } }
    init(objectID: String, instanceID: String, low: SIMD3<Double>, high: SIMD3<Double>, center: SIMD3<Double>, rotation: SIMD3<Double>) {
        self.objectID = objectID; self.instanceID = instanceID
        storedLow = StudioVector3(low); storedHigh = StudioVector3(high)
        storedCenter = StudioVector3(center); storedRotation = StudioVector3(rotation)
    }
}

/// Desktop's part selection ("Assign the part to the other side"): the
/// pieces a plane cuts the object into (engine `cut_pieces`), where the plane
/// puts each, and where the owner put it.
struct StudioCutPieces: Equatable, Sendable {
    struct Piece: Equatable, Sendable {
        /// Above the plane, as the plane puts it.
        var upper: Bool
        var modifier: Bool
        var triangles: Int
        var volume: Double
        private var storedLow: StudioVector3
        private var storedHigh: StudioVector3
        var low: SIMD3<Double> { get { storedLow.simd } set { storedLow = StudioVector3(newValue) } }
        var high: SIMD3<Double> { get { storedHigh.simd } set { storedHigh = StudioVector3(newValue) } }
        /// World triangles, 9 numbers each; empty for a piece too large to send.
        var vertices: [Float]
        init(upper: Bool, modifier: Bool, triangles: Int, volume: Double, low: SIMD3<Double>, high: SIMD3<Double>, vertices: [Float]) {
            self.upper = upper; self.modifier = modifier; self.triangles = triangles; self.volume = volume
            storedLow = StudioVector3(low); storedHigh = StudioVector3(high); self.vertices = vertices
        }
    }
    var pieces: [Piece]
    /// Each piece's side now: true above.
    var sides: [Bool]
    /// The plane they were found for.
    var key: StudioCutSessionKey

    init(pieces: [Piece], key: StudioCutSessionKey) {
        self.pieces = pieces; sides = pieces.map(\.upper); self.key = key
    }

    init?(json: [String: Any], key: StudioCutSessionKey) {
        guard let list = json["pieces"] as? [[String: Any]] else { return nil }
        func point(_ value: Any?) -> SIMD3<Double>? {
            guard let numbers = value as? [NSNumber], numbers.count == 3 else { return nil }
            return SIMD3(numbers[0].doubleValue, numbers[1].doubleValue, numbers[2].doubleValue)
        }
        var pieces: [Piece] = []
        for item in list {
            guard let upper = item["upper"] as? Bool, let low = point(item["min"]), let high = point(item["max"]) else { return nil }
            let vertices = (item["vertices"] as? [NSNumber] ?? []).map(\.floatValue)
            pieces.append(Piece(upper: upper, modifier: item["modifier"] as? Bool ?? false,
                                triangles: (item["triangles"] as? NSNumber)?.intValue ?? 0,
                                volume: (item["volume_mm3"] as? NSNumber)?.doubleValue ?? 0, low: low, high: high,
                                vertices: vertices.count % 9 == 0 ? vertices : []))
        }
        self.init(pieces: pieces, key: key)
    }

    /// The solid pieces (modifiers go with the parts they touch).
    var solid: [Int] { pieces.indices.filter { !pieces[$0].modifier } }

    /// Something to choose: more than one piece on a side.
    var assignable: Bool { solid.count > 2 }

    /// A piece is on the other side from where the plane puts it.
    var moved: Bool { solid.contains { sides[$0] != pieces[$0].upper } }

    /// Every solid piece on one side: desktop won't cut.
    var oneSided: Bool {
        let chosen = Set(solid.map { sides[$0] })
        return chosen.count < 2
    }

    mutating func flip(_ index: Int) {
        guard pieces.indices.contains(index), !pieces[index].modifier else { return }
        sides[index].toggle()
    }

    mutating func restore() { sides = pieces.map(\.upper) }

    /// The piece a tap picks: the nearest piece triangle the ray hits when it
    /// is at the surface the finger touched (`surface`, from the object's own
    /// mesh); otherwise the smallest unsent piece whose box holds that point.
    func piece(origin: SIMD3<Double>, direction: SIMD3<Double>, surface: SIMD3<Double>?) -> Int? {
        var nearest: (index: Int, distance: Double)?
        for index in solid {
            let v = pieces[index].vertices
            guard !v.isEmpty, Self.rayHitsBox(origin, direction, pieces[index].low, pieces[index].high) else { continue }
            for offset in stride(from: 0, to: v.count, by: 9) {
                let a = SIMD3(Double(v[offset]), Double(v[offset + 1]), Double(v[offset + 2]))
                let b = SIMD3(Double(v[offset + 3]), Double(v[offset + 4]), Double(v[offset + 5]))
                let c = SIMD3(Double(v[offset + 6]), Double(v[offset + 7]), Double(v[offset + 8]))
                if let distance = Self.rayTriangle(origin, direction, a, b, c), distance < (nearest?.distance ?? .infinity) {
                    nearest = (index, distance)
                }
            }
        }
        guard let surface else { return nearest?.index }
        let touched = simd_dot(surface - origin, simd_normalize(direction))
        if let nearest, abs(nearest.distance - touched) < 1 { return nearest.index }
        let margin = 0.5
        let holding = solid.filter { index in
            pieces[index].vertices.isEmpty && all(surface .>= pieces[index].low - margin) && all(surface .<= pieces[index].high + margin)
        }
        return holding.min { pieces[$0].volume < pieces[$1].volume } ?? nearest?.index
    }

    /// Möller–Trumbore, either face; the distance along the (unit) ray.
    static func rayTriangle(_ origin: SIMD3<Double>, _ direction: SIMD3<Double>, _ a: SIMD3<Double>, _ b: SIMD3<Double>,
                            _ c: SIMD3<Double>) -> Double? {
        let d = simd_normalize(direction), e1 = b - a, e2 = c - a
        let p = simd_cross(d, e2), det = simd_dot(e1, p)
        guard abs(det) > 1e-12 else { return nil }
        let inverse = 1 / det, s = origin - a
        let u = simd_dot(s, p) * inverse
        guard u >= 0, u <= 1 else { return nil }
        let q = simd_cross(s, e1), w = simd_dot(d, q) * inverse
        guard w >= 0, u + w <= 1 else { return nil }
        let t = simd_dot(e2, q) * inverse
        return t > 1e-9 ? t : nil
    }

    static func rayHitsBox(_ origin: SIMD3<Double>, _ direction: SIMD3<Double>, _ low: SIMD3<Double>, _ high: SIMD3<Double>) -> Bool {
        var near = -Double.infinity, far = Double.infinity
        for axis in 0..<3 {
            if abs(direction[axis]) < 1e-12 {
                if origin[axis] < low[axis] - 1e-6 || origin[axis] > high[axis] + 1e-6 { return false }
                continue
            }
            var t0 = (low[axis] - 1e-3 - origin[axis]) / direction[axis], t1 = (high[axis] + 1e-3 - origin[axis]) / direction[axis]
            if t0 > t1 { swap(&t0, &t1) }
            near = max(near, t0); far = min(far, t1)
            if near > far { return false }
        }
        return far >= 0
    }
}

/// Desktop's warning for connectors that can't be cut
/// (GLGizmoAdvancedCut::render_input_window_warning).
struct StudioCutJointIssues: Equatable, Sendable {
    var invalid: Set<Int> = []
    var outsideFace = 0
    var outsideObject = 0
    var overlap = false

    var message: String? {
        guard !invalid.isEmpty else { return nil }
        var lines = ["Invalid connectors detected:"]
        if outsideFace > 0 {
            lines.append("\(outsideFace) " + (outsideFace == 1 ? "connector is out of cut contour" : "connectors are out of cut contour"))
        }
        if outsideObject > 0 {
            lines.append("\(outsideObject) " + (outsideObject == 1 ? "connector is out of object" : "connectors are out of object"))
        }
        if overlap { lines.append("Some connectors are overlapped") }
        return lines.joined(separator: "\n– ")
    }
}

/// What the canvas draws for Cut beyond the plane's outline: the cut face
/// and each connector, coloured as desktop does.
struct StudioCutOverlay: Equatable {
    enum Mark: Hashable { case plug, dowel, selected, invalid }
    struct Joint: Equatable {
        var outline: [SIMD3<Double>]
        var mark: Mark
    }
    /// Each island's outline and holes, in the world.
    var face: [[SIMD3<Double>]] = []
    var joints: [Joint] = []
    var isEmpty: Bool { face.isEmpty && joints.isEmpty }
}

/// The Cut tool's state for the selected object: desktop's plane (Height,
/// Rotation, Movement, Flip), "After cut" choices, connectors and dovetail,
/// with desktop's defaults.
@MainActor final class StudioCutSession: ObservableObject {
    @Published private(set) var objectID: String?
    @Published private(set) var instanceID: String?
    /// The selected copy's world bounds.
    @Published private(set) var low = SIMD3<Double>(repeating: 0)
    @Published private(set) var high = SIMD3<Double>(repeating: 0)
    /// The plane's centre (desktop's plane centre): it turns about this point.
    @Published var center = SIMD3<Double>(repeating: 0)
    @Published var rotation = SIMD3<Double>(repeating: 0)
    @Published var keepUpper = true
    @Published var keepLower = true
    @Published var upper = StudioCutOrientation.placeOnCut
    @Published var lower = StudioCutOrientation.keep
    @Published var cutToParts = false

    // MARK: Connectors

    @Published private(set) var joints: [StudioCutJoint] = []
    /// The connectors the panel edits (none: the panel edits them all).
    @Published private(set) var selected: Set<Int> = []
    /// Desktop's Add/Edit connectors: taps on the cut face add connectors
    /// until Confirm (or Cancel, which puts back what was there).
    @Published private(set) var editingConnectors = false
    private var jointsBeforeEditing: [StudioCutJoint] = []
    /// While the panel shows a connector's values, nothing is applied.
    private var loading = false
    /// The panel: what the next connector will be. A change applies to the
    /// selected connectors, or to all of them when none is selected.
    @Published var connectorType = StudioCutConnectorType.plug {
        didSet {
            guard connectorType != oldValue, !loading else { return }
            let type = connectorType
            apply { $0.type = type }
            // Desktop: a dowel is a prism; snaps and threads are round prisms.
            if !type.hasStyle { connectorStyle = .prism }
            if !type.hasShape { connectorShape = .circle }
        }
    }
    @Published var connectorStyle = StudioCutConnectorStyle.prism {
        didSet { if connectorStyle != oldValue, !loading { let style = connectorStyle; apply { $0.style = style } } }
    }
    @Published var connectorShape = StudioCutConnectorShape.circle {
        didSet { if connectorShape != oldValue, !loading { let shape = connectorShape; apply { $0.shape = shape } } }
    }
    @Published var connectorSize = 2.5 {
        didSet {
            // Assigning here runs the setter again (a @Published value), so only when out of range.
            if !(1...100).contains(connectorSize) { connectorSize = min(max(connectorSize, 1), 100) }
            if connectorSize != oldValue, !loading { let size = connectorSize; apply { $0.size = size } }
        }
    }
    @Published var sizeTolerance = 0.0 {
        didSet {
            if !(0...2).contains(sizeTolerance) { sizeTolerance = min(max(sizeTolerance, 0), 2) }
            if sizeTolerance != oldValue, !loading { let value = sizeTolerance; apply { $0.sizeTolerance = value } }
        }
    }
    @Published var connectorDepth = 3.0 {
        didSet {
            if !(1...100).contains(connectorDepth) { connectorDepth = min(max(connectorDepth, 1), 100) }
            if connectorDepth != oldValue, !loading { let depth = connectorDepth; apply { $0.depth = depth } }
        }
    }
    @Published var depthTolerance = 0.1 {
        didSet {
            if !(0...2).contains(depthTolerance) { depthTolerance = min(max(depthTolerance, 0), 2) }
            if depthTolerance != oldValue, !loading { let value = depthTolerance; apply { $0.depthTolerance = value } }
        }
    }
    /// Desktop's "Snap global parameters", as fractions.
    @Published var snapGap = 0.3 {
        didSet {
            if !(0.1...0.5).contains(snapGap) { snapGap = min(max(snapGap, 0.1), 0.5) }
            if snapBulge > snapGap { snapBulge = snapGap }
            if snapGap != oldValue, !loading { let value = snapGap; apply { $0.snapGap = value } }
        }
    }
    @Published var snapBulge = 0.15 {
        didSet {
            if !(0.05...snapGap).contains(snapBulge) { snapBulge = min(max(snapBulge, 0.05), snapGap) }
            if snapBulge != oldValue, !loading { let value = snapBulge; apply { $0.snapBulge = value } }
        }
    }
    /// Desktop's "Middle of geometry": a tap puts the connector in the middle
    /// of the piece of the cut face it lands on.
    @Published var middleOfGeometry = false

    // MARK: Dovetail

    /// Desktop's Dovetail mode: a tongue on one part, a groove in the other.
    @Published var dovetail = false {
        didSet {
            if dovetail { joints = []; selected = []; editingConnectors = false; cutToParts = false }
        }
    }
    @Published var grooveDepth = 1.0
    @Published var grooveWidth = 4.0
    @Published var flapAngle = 60.0
    @Published var grooveAngle = 0.0
    /// Desktop's groove tolerances (CUT_TOLERANCE, 0.1 mm).
    @Published var grooveDepthTolerance = 0.1
    @Published var grooveWidthTolerance = 0.1

    /// Desktop's cut by line: the next drag on the canvas draws the line.
    @Published var drawingLine = false
    /// Face: the next tap on the object lays the plane on that face (desktop
    /// has this "Pick face" mode, compiled out; on a touch screen it saves
    /// typing angles).
    @Published var pickingFace = false

    /// The cut face for the current plane, once the engine has read it.
    @Published var section: StudioCutSection?
    /// Desktop's part selection, once asked for (for one plane).
    @Published private(set) var pieces: StudioCutPieces?
    @Published private(set) var findingPieces = false
    @Published private(set) var cutting = false
    @Published var message: String?

    /// Picks up the object (and starts over when it changes).
    func begin(_ object: StudioObject, instanceID: String? = nil) {
        guard let instance = instanceID.flatMap({ id in object.instances.first { $0.id == id } }) ?? (instanceID == nil ? object.instances.first : nil), let low = instance.boundsMin, let high = instance.boundsMax,
              low.count == 3, high.count == 3 else { objectID = nil; return }
        let fresh = objectID != object.id || self.instanceID != instance.id
        objectID = object.id; self.instanceID = instance.id
        self.low = SIMD3(low[0], low[1], low[2]); self.high = SIMD3(high[0], high[1], high[2])
        if fresh { reset() } else { center = simd_clamp(center, self.low, self.high) }
    }

    /// Desktop's Reset: the plane flat through the middle, default choices.
    func reset() {
        center = (low + high) / 2
        rotation = .zero
        keepUpper = true; keepLower = true
        upper = .placeOnCut; lower = .keep
        cutToParts = false
        joints = []; selected = []; editingConnectors = false
        dovetail = false
        drawingLine = false
        pickingFace = false
        // Desktop's starting groove: depth from the object's size, width four times it.
        let size = high - low
        grooveDepth = ((max(1, 0.5 * (size.x + size.y + size.z) / 30)) * 10).rounded() / 10
        grooveWidth = grooveDepth * 4
        flapAngle = 60; grooveAngle = 0
        grooveDepthTolerance = 0.1; grooveWidthTolerance = 0.1
        pieces = nil
        message = nil
    }

    /// The plane's height (the centre's Z); desktop's Height field.
    var height: Double {
        get { center.z }
        set { center.z = newValue }
    }

    private var middle: SIMD3<Double> { (low + high) / 2 }

    /// How far the plane is from the object's middle along its normal
    /// (desktop's Movement), for a plane that isn't flat.
    var offset: Double {
        get { simd_dot(plane.normal, center - middle) }
        set { center += plane.normal * (newValue - offset) }
    }

    /// The offsets that still cross the object.
    var offsetRange: ClosedRange<Double> {
        let normal = plane.normal, middle = middle
        let reach = (0..<8).map { index -> Double in
            let corner = SIMD3(index & 1 == 0 ? low.x : high.x, index & 2 == 0 ? low.y : high.y, index & 4 == 0 ? low.z : high.z)
            return simd_dot(normal, corner - middle)
        }
        let lower = reach.min() ?? 0, upper = reach.max() ?? 0
        return lower...max(upper, lower + 0.01)
    }

    /// Desktop's Flip cut plane: the plane turned over, so the upper part is
    /// below it; connectors stay where they are.
    func flip() {
        rotation = StudioCutPlane.angles(of: plane.matrix * simd_double3x3(diagonal: SIMD3(1, -1, -1)))
        joints = joints.map { joint in
            var flipped = joint
            flipped.spot.y = -joint.spot.y
            return flipped
        }
    }

    var plane: StudioCutPlane { StudioCutPlane(center: center, rotation: rotation) }

    /// Desktop's cut by line (process_cut_line): the plane holds the drawn
    /// line and the view direction, through the object's middle. `start` and
    /// `end` are the view rays at the line's ends. False when the line is too
    /// short or the plane would miss the object.
    func cut(byLineFrom start: (origin: SIMD3<Double>, direction: SIMD3<Double>),
             to end: (origin: SIMD3<Double>, direction: SIMD3<Double>)) -> Bool {
        drawingLine = false
        guard objectID != nil else { return false }
        // Points just in front of the camera, as desktop takes them.
        let a = start.origin + simd_normalize(start.direction), b = end.origin + simd_normalize(end.direction)
        let line = b - a, view = simd_normalize(end.direction)
        let cross = simd_cross(line, view)
        guard simd_length(line) > 1e-6, simd_length(cross) > 1e-9 else { return false }
        let normal = simd_normalize(cross)
        let middle = middle
        let candidate = StudioCutPlane(center: middle + normal * simd_dot(normal, b - middle), rotation: StudioCutPlane.angles(of: Self.rotation(to: normal)))
        let corners = (0..<8).map { SIMD3($0 & 1 == 0 ? low.x : high.x, $0 & 2 == 0 ? low.y : high.y, $0 & 4 == 0 ? low.z : high.z) }
        let sides = corners.map { candidate.side($0) }
        guard (sides.min() ?? 0) < -1e-3, (sides.max() ?? 0) > 1e-3 else {
            message = "The line doesn't cross the object. Draw it across the object."
            return false
        }
        center = candidate.center
        rotation = candidate.rotation
        message = nil
        return true
    }

    /// The plane flush with a tapped face (desktop's apply_picked_facet): its
    /// centre on the point, its normal the face's, pointing out of the object.
    /// Movement then takes it into the object.
    func pickFace(point: SIMD3<Double>, normal: SIMD3<Double>) -> Bool {
        pickingFace = false
        guard objectID != nil, simd_length(normal) > 1e-9, all(point .>= low - 0.5), all(point .<= high + 0.5) else { return false }
        center = point
        rotation = StudioCutPlane.angles(of: Self.rotation(to: simd_normalize(normal)))
        message = nil
        return true
    }

    /// The turn that takes Z to `normal` (Eigen's setFromTwoVectors).
    static func rotation(to normal: SIMD3<Double>) -> simd_double3x3 {
        let z = SIMD3<Double>(0, 0, 1), n = simd_normalize(normal)
        let cosine = simd_dot(z, n)
        if cosine > 1 - 1e-12 { return matrix_identity_double3x3 }
        if cosine < -1 + 1e-12 { return simd_double3x3(diagonal: SIMD3(1, -1, -1)) }
        let axis = simd_normalize(simd_cross(z, n))
        return simd_double3x3(simd_quatd(angle: acos(cosine), axis: axis))
    }

    /// The cut face to read for the plane now (nil without an object).
    var sectionKey: StudioCutSessionKey? {
        guard let objectID, let instanceID else { return nil }
        return StudioCutSessionKey(objectID: objectID, instanceID: instanceID, low: low, high: high, center: center, rotation: rotation)
    }

    /// The cut face, when it was read for the plane as it is now.
    var currentSection: StudioCutSection? {
        guard let section, section.key == sectionKey else { return nil }
        return section
    }

    /// Reads the cut face for the plane now (the engine's `cut_section`).
    func readSection(model: StudioModel) async {
        guard let key = sectionKey, !dovetail else { return }
        let read = await model.cutSection(key: key)
        // The plane may have moved on while the engine worked.
        if read?.key == sectionKey { section = read }
    }

    // MARK: Pieces

    /// The pieces, when they were found for the plane as it is now.
    var currentPieces: StudioCutPieces? {
        guard let pieces, pieces.key == sectionKey else { return nil }
        return pieces
    }

    /// Finds the pieces for the plane now (the engine's `cut_pieces`).
    func findPieces(model: StudioModel) async {
        guard let key = sectionKey, !dovetail, !findingPieces else { return }
        findingPieces = true
        defer { findingPieces = false }
        do {
            let found = try await model.cutPieces(key: key)
            guard found.key == sectionKey else { return }
            pieces = found
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }

    /// Moves a piece to the other side. Moved pieces make two objects, so
    /// Cut to parts goes off (desktop does the same).
    func flipPiece(_ index: Int) {
        guard var current = currentPieces, current.assignable else { return }
        current.flip(index)
        pieces = current
        if current.moved { cutToParts = false }
    }

    /// Puts every piece back where the plane puts it.
    func restorePieces() {
        guard var current = currentPieces else { return }
        current.restore()
        pieces = current
    }

    /// A tap on the canvas while choosing sides: the piece under the finger
    /// moves to the other side. `surface` is where the ray met the object.
    func tapPiece(origin: SIMD3<Double>, direction: SIMD3<Double>, surface: SIMD3<Double>?) -> Bool {
        guard !editingConnectors, let current = currentPieces, current.assignable,
              let index = current.piece(origin: origin, direction: direction, surface: surface) else { return false }
        flipPiece(index)
        return true
    }

    // MARK: Editing connectors

    /// Desktop allows connectors only when both parts are kept as objects.
    var canEditConnectors: Bool { objectID != nil && !dovetail && keepUpper && keepLower && !cutToParts }

    func editConnectors() {
        guard canEditConnectors else { return }
        jointsBeforeEditing = joints
        selected = []
        editingConnectors = true
    }

    func confirmConnectors() {
        selected = []
        editingConnectors = false
    }

    func cancelConnectors() {
        joints = jointsBeforeEditing
        selected = []
        editingConnectors = false
    }

    /// A tap in Cut while editing connectors: on a connector selects it (or
    /// lets it go again); elsewhere on the cut face adds one; off the face
    /// lets the selection go. `slop` is how far (mm on the plane) a finger
    /// may miss a connector. True when the tap was used.
    func tap(origin: SIMD3<Double>, direction: SIMD3<Double>, slop: Double = 0) -> Bool {
        guard editingConnectors, objectID != nil, let local = plane.local(origin: origin, direction: direction) else { return false }
        if let index = joint(at: local, slop: slop) {
            if selected.contains(index) { selected.remove(index) } else { select(index) }
            return true
        }
        guard let spot = placement(for: local) else {
            guard !selected.isEmpty else { return false }
            selected = []
            return true
        }
        joints.append(newJoint(at: spot))
        return true
    }

    /// Adds a connector in the middle of the cut face (the largest piece's
    /// middle once the face is read; the plane's centre before).
    func addConnectorAtCentre() {
        var spot = SIMD2<Double>(0, 0)
        if let section = currentSection, let largest = section.largestIsland, let middle = section.middle(of: largest),
           section.island(containing: middle) != nil {
            spot = middle
        }
        joints.append(newJoint(at: spot))
    }

    /// The connector a drag starting on this ray grabs, while editing.
    func jointIndex(origin: SIMD3<Double>, direction: SIMD3<Double>, slop: Double = 0) -> Int? {
        guard editingConnectors, let local = plane.local(origin: origin, direction: direction) else { return nil }
        return joint(at: local, slop: slop)
    }

    /// Desktop's Move connector: it follows the finger over the plane.
    func move(_ index: Int, origin: SIMD3<Double>, direction: SIMD3<Double>) {
        guard joints.indices.contains(index), let local = plane.local(origin: origin, direction: direction) else { return }
        joints[index].spot = local
    }

    /// Shows a connector's values in the panel and makes them its to edit.
    func select(_ index: Int) {
        guard joints.indices.contains(index) else { return }
        selected = [index]
        load(joints[index])
    }

    /// Desktop's Select all connectors.
    func selectAll() { selected = Set(joints.indices) }

    func deselect() { selected = [] }

    /// Desktop's Remove connector: the selected ones.
    func removeSelected() {
        joints = joints.enumerated().filter { !selected.contains($0.offset) }.map(\.element)
        selected = []
    }

    /// Desktop's Remove connectors: all of them.
    func clearConnectors() {
        joints = []
        selected = []
    }

    private func apply(_ change: (inout StudioCutJoint) -> Void) {
        let targets = selected.isEmpty ? Array(joints.indices) : selected.sorted()
        for index in targets where joints.indices.contains(index) { change(&joints[index]) }
    }

    private func load(_ joint: StudioCutJoint) {
        loading = true
        defer { loading = false }
        connectorType = joint.type; connectorStyle = joint.style; connectorShape = joint.shape
        connectorSize = joint.size; sizeTolerance = joint.sizeTolerance
        connectorDepth = joint.depth; depthTolerance = joint.depthTolerance
        snapGap = joint.snapGap; snapBulge = joint.snapBulge
    }

    private func newJoint(at spot: SIMD2<Double>) -> StudioCutJoint {
        StudioCutJoint(spot: spot, type: connectorType, style: connectorType.hasStyle ? connectorStyle : .prism,
                       shape: connectorType.hasShape ? connectorShape : .circle, size: connectorSize, sizeTolerance: sizeTolerance,
                       depth: connectorDepth, depthTolerance: depthTolerance, snapGap: snapGap, snapBulge: snapBulge)
    }

    /// The nearest connector within its own outline plus `slop`.
    private func joint(at local: SIMD2<Double>, slop: Double) -> Int? {
        joints.indices
            .map { (index: $0, distance: simd_distance(joints[$0].spot, local)) }
            .filter { $0.distance <= joints[$0.index].size / 2 + slop }
            .min { $0.distance < $1.distance }?.index
    }

    /// Where a tap at `local` puts a connector: on the cut face (once read;
    /// before that, anywhere over the object), in the middle of its piece
    /// when Middle of geometry is on. Nil off the face.
    private func placement(for local: SIMD2<Double>) -> SIMD2<Double>? {
        if let section = currentSection {
            guard let island = section.island(containing: local) else { return nil }
            if middleOfGeometry, let middle = section.middle(of: island), section.island(containing: middle) == island { return middle }
            return local
        }
        let point = plane.world(local), margin = 0.5
        guard all(point .>= low - margin), all(point .<= high + margin) else { return nil }
        return local
    }

    /// Desktop's checks (is_conflict_for_connector): on the cut face, inside
    /// the object's box, and clear of the others. Kept until the connectors,
    /// the plane or the face change (the canvas asks every frame).
    var jointIssues: StudioCutJointIssues {
        let key = sectionKey, read = currentSection != nil
        if let memo = issuesMemo, memo.joints == joints, memo.key == key, memo.read == read { return memo.issues }
        let issues = checkJoints()
        issuesMemo = (joints, key, read, issues)
        return issues
    }
    private var issuesMemo: (joints: [StudioCutJoint], key: StudioCutSessionKey?, read: Bool, issues: StudioCutJointIssues)?

    private func checkJoints() -> StudioCutJointIssues {
        var issues = StudioCutJointIssues()
        let plane = plane, normal = plane.normal, section = currentSection
        for (index, joint) in joints.enumerated() {
            let outline = joint.outline
            if let section, section.island(containing: joint.spot) == nil || outline.contains(where: { section.island(containing: $0) == nil }) {
                issues.outsideFace += 1; issues.invalid.insert(index); continue
            }
            let base = outline.map { plane.world($0) }
            let top = base.map { $0 + normal * joint.depth }
            let margin = 1e-3
            if (base + top).contains(where: { any($0 .< low - margin) || any($0 .> high + margin) }) {
                issues.outsideObject += 1; issues.invalid.insert(index); continue
            }
            if joints.indices.contains(where: { $0 != index && simd_distance(joints[$0].spot, joint.spot) < (joints[$0].size + joint.size) / 2 }) {
                issues.overlap = true; issues.invalid.insert(index)
            }
        }
        return issues
    }

    /// The connectors in world millimetres, for the engine.
    var placedConnectors: [StudioCutConnector] {
        let plane = plane
        return joints.map { StudioCutConnector(position: plane.world($0.spot), joint: $0) }
    }

    /// Why Perform cut can't run now, or nil.
    var blockedReason: String? {
        if objectID == nil { return "Select an object to cut" }
        if !joints.isEmpty && cutToParts { return "Turn off Cut to parts to use connectors" }
        if !joints.isEmpty && (!keepUpper || !keepLower) { return "Connectors join both parts. Keep both." }
        if dovetail && cutToParts { return "A dovetail cut makes two objects. Turn off Cut to parts." }
        if !cutToParts && !keepUpper && !keepLower { return "Keep at least one part" }
        let corners = (0..<8).map { SIMD3($0 & 1 == 0 ? low.x : high.x, $0 & 2 == 0 ? low.y : high.y, $0 & 4 == 0 ? low.z : high.z) }
        let sides = corners.map { plane.side($0) }
        if (sides.min() ?? 0) >= -1e-3 || (sides.max() ?? 0) <= 1e-3 { return "Move the plane into the object" }
        if !jointIssues.invalid.isEmpty { return "Move or remove the connectors marked in red" }
        if let pieces = currentPieces, pieces.moved {
            if dovetail { return "A dovetail cut keeps the pieces where the plane puts them" }
            if cutToParts { return "Moving pieces makes two objects. Turn off Cut to parts." }
            if pieces.oneSided { return "Leave at least one piece on each side" }
        }
        return nil
    }

    /// What the canvas draws: the plane's outline round the object.
    var markers: StudioMeasureMarkers {
        var markers = StudioMeasureMarkers()
        guard objectID != nil else { return markers }
        markers.segments = plane.outline(size: max(simd_length(high - low) * 1.15, 10))
        return markers
    }

    /// The cut face and the connectors (desktop's colours: plugs yellow,
    /// dowels dark yellow, selected grey, invalid red).
    var overlay: StudioCutOverlay {
        var overlay = StudioCutOverlay()
        guard objectID != nil else { return overlay }
        let plane = plane
        if !dovetail, let section = currentSection {
            for island in section.islands {
                overlay.face.append(island.outline.map { plane.world($0) })
                overlay.face += island.holes.map { hole in hole.map { plane.world($0) } }
            }
        }
        let invalid = jointIssues.invalid
        overlay.joints = joints.enumerated().map { index, joint in
            let mark: StudioCutOverlay.Mark = invalid.contains(index) ? .invalid
                : selected.contains(index) ? .selected : joint.type == .dowel ? .dowel : .plug
            return StudioCutOverlay.Joint(outline: joint.outline.map { plane.world($0) }, mark: mark)
        }
        return overlay
    }

    /// Shader inputs for the part tint: the plane (normal, distance) and
    /// (3, upper kept, lower kept, 0).
    var tint: (plane: SIMD4<Float>, info: SIMD4<Float>) {
        guard objectID != nil else { return (.zero, .zero) }
        let plane = plane, n = SIMD3<Float>(plane.normal)
        let kept = cutToParts || !joints.isEmpty ? (true, true) : (keepUpper, keepLower)
        return (SIMD4(n, simd_dot(n, SIMD3<Float>(plane.center))), SIMD4(3, kept.0 ? 1 : 0, kept.1 ? 1 : 0, 0))
    }

    /// Desktop's Perform cut. True when the object was cut.
    func perform(model: StudioModel) async -> Bool {
        // Perform cut while placing connectors confirms them first.
        if editingConnectors { confirmConnectors() }
        guard blockedReason == nil, !cutting, let objectID, let instanceID,
              let object = model.objects.first(where: { $0.id == objectID }) else { return false }
        cutting = true
        defer { cutting = false }
        var options = StudioCutOptions(keepUpper: keepUpper, keepLower: keepLower, upper: upper, lower: lower, cutToParts: cutToParts,
                                       connectors: placedConnectors)
        if let pieces = currentPieces, pieces.moved, !dovetail { options.pieces = pieces.sides }
        if dovetail {
            options.groove = StudioCutGroove(depth: grooveDepth, width: grooveWidth, flapAngle: flapAngle, grooveAngle: grooveAngle,
                                             depthTolerance: grooveDepthTolerance, widthTolerance: grooveWidthTolerance)
        }
        guard await model.cut(object, instanceID: instanceID, plane: plane, options: options) != nil else {
            message = model.error == nil ? nil : "The cut didn't happen."
            return false
        }
        return true
    }

    func clear() {
        objectID = nil; instanceID = nil; message = nil; cutting = false
        editingConnectors = false; selected = []; section = nil; drawingLine = false; pieces = nil; pickingFace = false
    }
}

struct StudioCutOptions: Equatable, Sendable {
    var keepUpper = true
    var keepLower = true
    var upper = StudioCutOrientation.placeOnCut
    var lower = StudioCutOrientation.keep
    var cutToParts = false
    var connectors: [StudioCutConnector] = []
    /// Set for desktop's Dovetail cut.
    var groove: StudioCutGroove?
    /// Desktop's part selection: each piece's side (cut_pieces' order), when one moved.
    var pieces: [Bool]?
}

/// Desktop's tongue and groove: mm, and degrees.
struct StudioCutGroove: Equatable, Sendable {
    var depth: Double
    var width: Double
    var flapAngle: Double
    var grooveAngle: Double
    var depthTolerance = 0.1
    var widthTolerance = 0.1
}

// MARK: - Views

/// The mode capsule: Height, and Perform cut.
struct StudioCutFields: View {
    @ObservedObject var session: StudioCutSession
    @ObservedObject var model: StudioModel
    var done: () -> Void = {}
    @State private var resetToken = 0

    var body: some View {
        StudioBarField(label: "Height", unit: "mm", showsUnit: true, value: session.height, digits: 0...2,
                       minimum: session.low.z, limit: StudioPlacementLimits.maximumValue, width: 64,
                       identifier: "mode.cut.height", resetToken: resetToken,
                       rejected: { session.message = $0 }) { value in
            session.height = min(max(value, session.low.z), session.high.z)
            resetToken += 1
        }
        // The mode's one primary; disabled, it is the neutral control fill (never a muddy green).
        Button {
            Task { if await session.perform(model: model) { done() } }
        } label: {
            Text(session.cutting ? "Cutting…" : "Perform cut")
        }
        .buttonStyle(.studioPrimary)
        .help(performReason ?? "Cut the object along the plane")
        .accessibilityIdentifier("mode.cut.perform")
        .studioDisabledReason(performReason)
    }

    private var performReason: String? {
        session.blockedReason ?? (session.cutting ? "Wait for the cut to finish."
            : model.busy ? "Wait for the project to finish opening." : nil)
    }
}

/// The card on the canvas's right edge: the plane, desktop's "After cut"
/// choices and the connectors (or the dovetail's groove).
struct StudioCutCard: View {
    @ObservedObject var session: StudioCutSession
    @ObservedObject var model: StudioModel
    let object: StudioObject
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var resetToken = 0

    static let width: CGFloat = 340
    /// Wider with larger text (up to 380 pt) so three fields still fit a row.
    @ScaledMetric(relativeTo: .subheadline) private var scaledWidth: CGFloat = 340
    private var cardWidth: CGFloat { min(max(scaledWidth, Self.width), 380) }
    /// The middle's natural height: it scrolls only when the canvas is shorter
    /// (large text, the connector editor), and never covers more than it needs.
    @State private var contentHeight: CGFloat = 400
    /// More of the middle is below the visible part: a fade at the bottom says it scrolls.
    @State private var moreBelow = false

    var body: some View {
        // Keep the connector entry and editor actions outside the scrolling
        // middle. Longer instructions and After cut choices cannot hide them.
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, StudioSpace.x16).padding(.top, StudioSpace.x8)
            ScrollView {
                content
                    .background(GeometryReader { proxy in
                        Color.clear.preference(key: StudioCardHeightKey.self, value: proxy.size.height)
                    })
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(onAppear: true)
            .frame(maxHeight: contentHeight)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - (geometry.contentOffset.y + geometry.containerSize.height) > 1
            } action: { _, more in
                moreBelow = more
            }
            .overlay(alignment: .bottom) {
                if moreBelow {
                    LinearGradient(colors: [StudioColor.panel.opacity(0), StudioColor.panel],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 36)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: moreBelow)
            if session.editingConnectors {
                cardDivider
                connectorFooter
                    .padding(.horizontal, StudioSpace.x16).padding(.vertical, StudioSpace.x8)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !session.dovetail {
                cardDivider
                connectorsSummary
                    .padding(.horizontal, StudioSpace.x16).padding(.vertical, StudioSpace.x8)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: cardWidth, alignment: .leading)
        .onPreferenceChange(StudioCardHeightKey.self) { height in
            if abs(height - contentHeight) > 0.5 { contentHeight = height }
        }
        .clipShape(RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous))
        // A floating panel: radius 26, the panel fill, 0.5 pt edge and the floating shadow.
        .studioPanel(radius: StudioRadius.panel)
        .onAppear { session.begin(object, instanceID: model.selectedInstanceID) }
        .onChange(of: model.editingInstance(for: object)?.boundsMax ?? []) { _, _ in session.begin(object, instanceID: model.selectedInstanceID) }
        .onChange(of: object.id) { _, _ in session.begin(object, instanceID: model.selectedInstanceID) }
        .onChange(of: model.selectedInstanceID) { _, _ in session.begin(object, instanceID: model.selectedInstanceID) }
        // A line drawn on the canvas or Flip turns the plane: show its new angles.
        .onChange(of: session.rotation) { _, _ in resetToken += 1 }
        // The cut face for the connector checks, read once the plane settles.
        .task(id: session.sectionKey) {
            guard session.sectionKey != nil else { return }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            await session.readSection(model: model)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Cut")
        .accessibilityIdentifier("cut.card")
    }

    /// The title, with Reset (the plane) or Remove all (connectors).
    private var header: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize && session.editingConnectors
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
        return layout {
            Text(session.editingConnectors ? "Connectors" : "Cut")
                .studioFont(.rowLabel, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
            if !stacked { Spacer() }
            if session.editingConnectors {
                if !session.joints.isEmpty {
                    Button("Remove all") { session.clearConnectors() }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .quiet, height: 32))
                        .help("Remove connectors")
                        .accessibilityIdentifier("cut.connector.clear")
                }
            } else {
                Button("Reset") { session.reset(); resetToken += 1 }
                    .buttonStyle(StudioCapsuleButtonStyle(kind: .quiet, height: 32))
                    .accessibilityIdentifier("cut.reset")
            }
        }
        .frame(minHeight: StudioSize.minimumTarget)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            if session.editingConnectors {
                connectorsEditor
            } else {
                planeSection
            }
            if let reason = session.message ?? (session.editingConnectors ? nil : session.blockedReason) {
                Text(reason).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cut.reason")
            }
        }
        .padding(.horizontal, StudioSpace.x16).padding(.top, StudioSpace.x4).padding(.bottom, StudioSpace.x16)
        .frame(width: cardWidth, alignment: .leading)
    }

    // MARK: The plane

    @ViewBuilder private var planeSection: some View {
        // The light-pill segments of the whole app (cut.mode.false / cut.mode.true).
        StudioSegmented("Mode", selection: $session.dovetail,
                        options: [(value: false, label: "Planar"), (value: true, label: "Dovetail")],
                        identifierPrefix: "cut.mode",
                        // Desktop: the mode stays while connectors are placed.
                        isEnabled: { _ in session.joints.isEmpty },
                        reason: { _ in "Remove the connectors to change the mode." })
        .help("Dovetail: a tongue on one part fits a groove in the other")
        .accessibilityIdentifier("cut.mode")
        positionSlider
        rotationFields
        if !session.dovetail { piecesSection }
        cardDivider
        Text("After cut").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
        part("Object A", detail: "Upper", keep: $session.keepUpper, orientation: $session.upper, identifier: "cut.upper")
        part("Object B", detail: "Lower", keep: $session.keepLower, orientation: $session.lower, identifier: "cut.lower")
        Toggle("Cut to parts", isOn: $session.cutToParts)
            .studioFont(.rowLabel)
            .foregroundStyle(session.joints.isEmpty && !session.dovetail ? StudioColor.textPrimary : StudioColor.textDisabled)
            .tint(StudioColor.accent)
            .help("Keep both sides as parts of one object")
            .accessibilityIdentifier("cut.toParts")
            .studioDisabledReason(session.dovetail ? "Switch to Planar to use Cut to parts."
                : session.joints.isEmpty ? nil : "Remove the connectors to use Cut to parts.")
        if session.dovetail {
            cardDivider
            grooveSection
        }
    }

    /// A 0.5 pt line between the card's groups.
    private var cardDivider: some View {
        Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true)
    }

    /// Height for a flat plane; for a tilted one, its position along its
    /// normal (desktop's Movement).
    @ViewBuilder private var positionSlider: some View {
        if session.plane.isHorizontal {
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                HStack {
                    Text("Height").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    Spacer()
                    Text(StudioMeasureResult.millimetres(session.height - session.low.z) + " from bottom")
                        .studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textValue)
                }
                Slider(value: $session.height, in: session.low.z...max(session.high.z, session.low.z + 0.01))
                    .tint(StudioColor.textPrimary)
                    .accessibilityLabel("Cut height")
                    .accessibilityValue(StudioMeasureResult.millimetres(session.height))
                    .accessibilityIdentifier("cut.heightSlider")
            }
        } else {
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                HStack {
                    Text("Movement").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    Spacer()
                    Text(StudioMeasureResult.millimetres(session.offset) + " from the middle")
                        .studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textValue)
                }
                Slider(value: $session.offset, in: session.offsetRange)
                    .tint(StudioColor.textPrimary)
                    .accessibilityLabel("Cut position along the plane's normal")
                    .accessibilityValue(StudioMeasureResult.millimetres(session.offset))
                    .accessibilityIdentifier("cut.heightSlider")
            }
        }
    }

    private var rotationFields: some View {
        let proxySurface = model.editingInstance(for: object).map { model.usesDisplayProxy(objectID: object.id, instanceID: $0.id) } ?? false
        return VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text("Rotation").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            // At accessibility sizes, give each complete tool its own row.
            // AnyLayout preserves each control and its action across layouts.
            let toolLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
                : AnyLayout(HStackLayout(spacing: StudioSpace.x4))
            toolLayout {
                // Desktop's cut by line (Shift-drag there): draw it on the canvas.
                planeTool(session.drawingLine ? "Cancel" : "By line", symbol: "line.diagonal", active: session.drawingLine,
                          spoken: session.drawingLine ? "Cancel cut by line" : "Cut by line",
                          help: "Cut by line: draw a line across the object and the plane follows it",
                          identifier: "cut.byLine") { session.drawingLine.toggle() }
                planeTool(session.pickingFace ? "Cancel" : "Face", symbol: "square.on.square.dashed", active: session.pickingFace,
                          spoken: session.pickingFace ? "Cancel lay the plane on a face" : "Lay the plane on a face",
                          help: "Lay the plane on a face: tap a face of the object",
                          identifier: "cut.pickFace") { session.pickingFace.toggle() }
                    .disabled(proxySurface)
                    .studioDisabledReason(proxySurface ? "Face picking needs the model’s visible surface." : nil)
                planeTool("Flip", symbol: "arrow.up.arrow.down", active: false, spoken: "Flip cut plane",
                          help: "Flip cut plane: the upper part becomes the lower",
                          identifier: "cut.flip") { session.flip(); resetToken += 1 }
            }
            if session.pickingFace {
                Text("Tap a face of the object. The plane lies on it; then drag the slider to move it into the object.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cut.pickFace.hint")
            }
            if session.drawingLine {
                Text("Draw a line across the object on the canvas.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cut.byLine.hint")
            }
            // At accessibility sizes, each axis gets the card width.
            let axisLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x8))
                : AnyLayout(HStackLayout(spacing: StudioSpace.x8))
            axisLayout {
                ForEach(Array(["X", "Y", "Z"].enumerated()), id: \.offset) { axis, name in
                    StudioBarField(label: name, unit: "°", showsUnit: true, value: session.rotation[axis], digits: 0...1,
                                   limit: 360, width: 44, identifier: "cut.rotation." + name.lowercased(), resetToken: resetToken,
                                   rejected: { session.message = $0 }, filled: true) { degrees in
                        session.rotation[axis] = degrees
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    /// A plane tool on the card: icon and short name; the active one is the light pill.
    private func planeTool(_ title: String, symbol: String, active: Bool, spoken: String, help: String,
                           identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .studioFont(.footnote, weight: active ? .semibold : nil)
                .foregroundStyle(active ? StudioColor.segmentSelectedText : StudioColor.textPrimary)
                .lineLimit(1).fixedSize()
                .padding(.horizontal, StudioSpace.x12)
                .frame(minHeight: StudioSize.minimumTarget)
                .background(active ? StudioColor.segmentSelected : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), capsule: true))
        .help(help)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    // MARK: Pieces

    /// Desktop's part selection: which side each piece the plane makes goes
    /// with. Found on request (it cuts the object), for the plane as it is.
    @ViewBuilder private var piecesSection: some View {
        let pieces = session.currentPieces
        let piecesHeaderLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
            : AnyLayout(HStackLayout())
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            piecesHeaderLayout {
                Text("Pieces").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                if session.findingPieces {
                    ProgressView().controlSize(.small)
                } else if pieces == nil {
                    Button("Choose sides") { Task { await session.findPieces(model: model) } }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .quiet, height: 32))
                        .help("Assign a piece to the other side")
                        .accessibilityIdentifier("cut.pieces.find")
                } else if pieces?.moved == true {
                    Button("Put back") { session.restorePieces() }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .quiet, height: 32))
                        .accessibilityIdentifier("cut.pieces.restore")
                }
            }
            if let pieces, !pieces.assignable {
                Text("This plane makes one piece on each side, so there's nothing to move.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cut.pieces.none")
            }
            if let pieces, pieces.assignable {
                Text("Tap a piece on the canvas, or its side here, to move it to the other side.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(Array(pieces.solid.enumerated()), id: \.element) { number, index in
                    pieceRow(number: number + 1, index: index, pieces: pieces)
                }
            }
        }
    }

    private func pieceRow(number: Int, index: Int, pieces: StudioCutPieces) -> some View {
        let above = pieces.sides[index], moved = above != pieces.pieces[index].upper
        return Button { session.flipPiece(index) } label: {
            HStack(spacing: StudioSpace.x8) {
                Circle().fill(StudioCutCard.sideColor(above)).frame(width: 10, height: 10)
                Text("Piece \(number)").studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                Text(Self.volume(pieces.pieces[index].volume)).studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textMuted)
                Spacer()
                Text(above ? "Above" : "Below").studioFont(.footnote, weight: moved ? .semibold : .regular)
                    .foregroundStyle(moved ? StudioColor.textPrimary : StudioColor.textSecondary)
                Image(systemName: "arrow.up.arrow.down").studioFont(.caption).foregroundStyle(StudioColor.textMuted)
            }
            .frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Piece \(number), \(above ? "above" : "below") the plane\(moved ? ", moved" : "")")
        .accessibilityHint("Moves it to the other side")
        .accessibilityIdentifier("cut.pieces.row.\(number)")
    }

    /// The canvas's side tints: upper blue, lower amber.
    static func sideColor(_ above: Bool) -> Color {
        above ? Color(red: 0.45, green: 0.72, blue: 1.0) : Color(red: 1.0, green: 0.78, blue: 0.42)
    }

    static func volume(_ cubicMillimetres: Double) -> String {
        cubicMillimetres >= 1000 ? String(format: "%.1f cm³", cubicMillimetres / 1000) : String(format: "%.0f mm³", cubicMillimetres)
    }

    private func part(_ title: String, detail: String, keep: Binding<Bool>, orientation: Binding<StudioCutOrientation>,
                      identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Toggle(isOn: session.cutToParts ? .constant(true) : keep) {
                HStack(spacing: StudioSpace.x8) {
                    Text(title).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                    Text(detail).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                }
            }
            .disabled(session.cutToParts)
            .tint(StudioColor.accent)
            .frame(minHeight: StudioSize.minimumTarget)
            .accessibilityIdentifier(identifier + ".keep")
            // Label left, value and chevron flush right, at the card's own 15 pt.
            StudioMenuValue("Orientation", selection: session.cutToParts ? .constant(.keep) : orientation,
                            options: StudioCutOrientation.allCases.map { (value: $0, label: $0.title) },
                            identifier: identifier + ".orientation")
                .disabled(session.cutToParts || !keep.wrappedValue)
        }
    }

    // MARK: Dovetail

    /// Desktop's Dovetail groove: depth and width with their tolerances, the
    /// flap angle and the groove angle.
    @ViewBuilder private var grooveSection: some View {
        Text("Groove").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
        // Two equal columns of quiet tiles: every label left, every value right.
        VStack(spacing: StudioSpace.x8) {
            fieldPair {
                StudioBarField(label: "Depth", unit: "mm", showsUnit: true, value: session.grooveDepth, digits: 0...1, minimum: 0.1, limit: 100,
                               width: 44, identifier: "cut.groove.depth", resetToken: resetToken,
                               rejected: { session.message = $0 }, filled: true) { session.grooveDepth = $0 }
            } trailing: {
                tolerance("Depth tolerance", value: session.grooveDepthTolerance, identifier: "cut.groove.depthTolerance") {
                    session.grooveDepthTolerance = $0
                }
            }
            fieldPair {
                StudioBarField(label: "Width", unit: "mm", showsUnit: true, value: session.grooveWidth, digits: 0...1, minimum: 0.1, limit: 300,
                               width: 44, identifier: "cut.groove.width", resetToken: resetToken,
                               rejected: { session.message = $0 }, filled: true) { session.grooveWidth = $0 }
            } trailing: {
                tolerance("Width tolerance", value: session.grooveWidthTolerance, identifier: "cut.groove.widthTolerance") {
                    session.grooveWidthTolerance = $0
                }
            }
            fieldPair {
                StudioBarField(label: "Flap", unit: "°", showsUnit: true, value: session.flapAngle, digits: 0...0, minimum: 30, limit: 120,
                               width: 44, identifier: "cut.groove.flap", resetToken: resetToken,
                               rejected: { session.message = $0 }, filled: true) { session.flapAngle = min(max($0, 30), 120) }
            } trailing: {
                StudioBarField(label: "Groove", unit: "°", showsUnit: true, value: session.grooveAngle, digits: 0...1, minimum: 0, limit: 15,
                               width: 44, identifier: "cut.groove.angle", resetToken: resetToken,
                               rejected: { session.message = $0 }, filled: true) { session.grooveAngle = min(max($0, 0), 15) }
            }
        }
    }

    /// Two fields side by side, each half the card wide (no ragged columns).
    private func fieldPair<Leading: View, Trailing: View>(@ViewBuilder _ leading: () -> Leading,
                                                          @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: StudioSpace.x8) {
            leading().frame(maxWidth: .infinity)
            trailing().frame(maxWidth: .infinity)
        }
    }

    /// A tolerance next to its value (desktop's second slider): 0 to 2 mm.
    private func tolerance(_ label: String, value: Double, identifier: String, commit: @escaping (Double) -> Void) -> some View {
        StudioBarField(symbol: "plusminus", label: label, unit: "mm", showsUnit: true, value: value, digits: 0...2, minimum: 0, limit: 2,
                       width: 44, identifier: identifier, resetToken: resetToken, rejected: { session.message = $0 }, filled: true,
                       commit: commit)
    }

    // MARK: Connectors

    /// What's placed, and desktop's Add connectors / Edit connectors. The
    /// pinned footer stacks at accessibility sizes instead of squeezing its label.
    private var connectorsSummary: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            if dynamicTypeSize.isAccessibilitySize {
                connectorSummaryLabel
                connectorEditButton(fullWidth: true)
            } else {
                HStack(alignment: .center, spacing: StudioSpace.x8) {
                    connectorSummaryLabel
                    Spacer(minLength: StudioSpace.x8)
                    connectorEditButton(fullWidth: false)
                }
            }
            if !session.canEditConnectors {
                Text(Self.connectorsBlockedText)
                    .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var connectorSummaryLabel: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x2) {
            Text("Connectors").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            Text(Self.summary(session.joints)).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("cut.connector.summary")
        }
    }

    private func connectorEditButton(fullWidth: Bool) -> some View {
        Group {
            if fullWidth {
                Button { session.editConnectors() } label: {
                    Text(session.joints.isEmpty ? "Add connectors" : "Edit connectors")
                        .studioFont(.body, weight: .semibold)
                        .foregroundStyle(session.canEditConnectors ? StudioColor.textPrimary : StudioColor.textDisabled)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, StudioSpace.x20).padding(.vertical, StudioSpace.x8)
                        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                }
                .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: StudioColor.control, pressed: StudioColor.selectedRow), capsule: true))
            } else {
                Button(session.joints.isEmpty ? "Add connectors" : "Edit connectors") { session.editConnectors() }
                    .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, height: 36))
            }
        }
        .help("Pegs that join the two parts again: plugs, dowels, snaps or threads")
        .accessibilityIdentifier("cut.connectors.edit")
        .studioDisabledReason(session.canEditConnectors ? nil : Self.connectorsBlockedText)
    }

    private static let connectorsBlockedText = "Connectors need both parts kept and Cut to parts off."

    /// "2 plugs, 1 dowel", or "None".
    static func summary(_ joints: [StudioCutJoint]) -> String {
        let parts = StudioCutConnectorType.allCases.compactMap { type -> String? in
            let count = joints.filter { $0.type == type }.count
            guard count > 0 else { return nil }
            return "\(count) \(type.title.lowercased())\(count == 1 ? "" : "s")"
        }
        return parts.isEmpty ? "None" : parts.joined(separator: ", ")
    }

    /// Desktop's connectors panel: type, style, shape, depth and size with
    /// their tolerances, the snap's bulge and gap, then taps on the cut face.
    @ViewBuilder private var connectorsEditor: some View {
        // The light-pill segments (cut.connector.type.plug …); the container keeps "cut.connector.type".
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: StudioSpace.x4) {
                    ForEach(StudioCutConnectorType.allCases) { type in
                        let selected = session.connectorType == type
                        Button { session.connectorType = type } label: {
                            Text(type.title)
                                .studioFont(.footnote, weight: selected ? .semibold : .regular)
                                .foregroundStyle(selected ? StudioColor.segmentSelectedText : StudioColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                                .background(selected ? StudioColor.segmentSelected : .clear,
                                            in: RoundedRectangle(cornerRadius: StudioRadius.control, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: .clear), radius: StudioRadius.control))
                        .accessibilityLabel(type.title)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("cut.connector.type." + String(describing: type))
                    }
                }
                .padding(StudioSpace.x4)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Type")
            } else {
                StudioSegmented("Type", selection: $session.connectorType,
                                options: StudioCutConnectorType.allCases.map { (value: $0, label: $0.title) },
                                identifierPrefix: "cut.connector.type")
            }
        }
        .accessibilityIdentifier("cut.connector.type")
        Text(session.connectorType.help).studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
        VStack(spacing: 0) {
            StudioMenuValue("Style", selection: $session.connectorStyle,
                            options: StudioCutConnectorStyle.allCases.map { (value: $0, label: $0.title) },
                            identifier: "cut.connector.style")
                .disabled(!session.connectorType.hasStyle)
            StudioMenuValue("Shape", selection: $session.connectorShape,
                            options: StudioCutConnectorShape.allCases.map { (value: $0, label: $0.title) },
                            identifier: "cut.connector.shape")
                .disabled(!session.connectorType.hasShape)
        }
        VStack(spacing: StudioSpace.x8) {
            fieldPair {
                StudioBarField(label: "Depth", unit: "mm", showsUnit: true, value: session.connectorDepth, digits: 0...1, minimum: 1,
                               limit: 100, width: 44, identifier: "cut.connector.depth", resetToken: resetToken,
                               rejected: { session.message = $0 }, filled: true) { session.connectorDepth = $0 }
            } trailing: {
                tolerance("Depth tolerance", value: session.depthTolerance, identifier: "cut.connector.depthTolerance") {
                    session.depthTolerance = $0
                }
            }
            fieldPair {
                StudioBarField(label: "Size", unit: "mm", showsUnit: true, value: session.connectorSize, digits: 0...1, minimum: 1,
                               limit: 100, width: 44, identifier: "cut.connector.size", resetToken: resetToken,
                               rejected: { session.message = $0 }, filled: true) { session.connectorSize = $0 }
            } trailing: {
                tolerance("Size tolerance", value: session.sizeTolerance, identifier: "cut.connector.sizeTolerance") {
                    session.sizeTolerance = $0
                }
            }
            if session.connectorType == .snap {
                fieldPair {
                    StudioBarField(label: "Bulge", unit: "%", showsUnit: true, value: session.snapBulge * 100, digits: 0...0, minimum: 5,
                                   limit: session.snapGap * 100, width: 44, identifier: "cut.connector.bulge", resetToken: resetToken,
                                   rejected: { session.message = $0 }, filled: true) { session.snapBulge = $0 / 100 }
                } trailing: {
                    StudioBarField(label: "Gap", unit: "%", showsUnit: true, value: session.snapGap * 100, digits: 0...0, minimum: 10,
                                   limit: 50, width: 44, identifier: "cut.connector.gap", resetToken: resetToken,
                                   rejected: { session.message = $0 }, filled: true) { session.snapGap = $0 / 100 }
                }
            }
        }
        Toggle("Middle of geometry", isOn: $session.middleOfGeometry)
            .studioFont(.rowLabel)
            .tint(StudioColor.accent)
            .help("A tap puts the connector in the middle of the piece it lands on")
            .accessibilityIdentifier("cut.connector.middle")
        let placementLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x8))
            : AnyLayout(HStackLayout(spacing: StudioSpace.x8))
        placementLayout {
            Button("Add at center") { session.addConnectorAtCentre() }
                .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, height: 36))
                .accessibilityIdentifier("cut.connector.addCentre")
            if !dynamicTypeSize.isAccessibilitySize { Spacer() }
            planeTool("Flip", symbol: "arrow.up.arrow.down", active: false, spoken: "Flip cut plane",
                      help: "Flip cut plane: the pegs go to the other part",
                      identifier: "cut.connector.flip") { session.flip(); resetToken += 1 }
        }
        selectionRow
        if let warning = session.jointIssues.message {
            Text(warning).studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("cut.connector.warning")
        }
        Text(session.joints.isEmpty ? "Tap the cut face to add a connector."
             : "Tap the cut face to add one. Tap a connector to change it on its own; drag it to move it.")
            .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Completion keeps the connector draft and returns to the plane. It does
    /// not validate or perform a cut, so use a neutral Done editing action.
    private var connectorFooter: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: StudioSpace.x8))
            : AnyLayout(HStackLayout(spacing: StudioSpace.x8))
        return layout {
            Button("Cancel") { session.cancelConnectors(); resetToken += 1 }
                .buttonStyle(StudioCapsuleButtonStyle(kind: .quiet, fullWidth: dynamicTypeSize.isAccessibilitySize))
                .help("Put the connectors back as they were")
                .accessibilityIdentifier("cut.connector.cancel")
            if !dynamicTypeSize.isAccessibilitySize { Spacer() }
            Button("Done editing") { session.confirmConnectors() }
                .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, fullWidth: dynamicTypeSize.isAccessibilitySize))
                .help("Keep connector settings and return to the cut options")
                .accessibilityHint(session.jointIssues.invalid.isEmpty
                    ? "Keeps connector settings and returns to cut options."
                    : "Keeps connector settings. Connectors marked in red still need correction before cutting.")
                .accessibilityIdentifier("cut.connector.confirm")
        }
    }

    /// How many are placed and, with some selected, Remove and Deselect.
    @ViewBuilder private var selectionRow: some View {
        if !session.joints.isEmpty {
            HStack(spacing: StudioSpace.x8) {
                Group {
                    if session.selected.isEmpty {
                        Text("\(session.joints.count) placed")
                    } else {
                        Text("\(session.selected.count) of \(session.joints.count) selected")
                    }
                }
                .studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textTertiary)
                .accessibilityIdentifier("cut.connector.count")
                Spacer()
                if session.selected.isEmpty {
                    if session.joints.count > 1 {
                        Button("Select all") { session.selectAll() }
                            .buttonStyle(StudioCapsuleButtonStyle(kind: .quiet, height: 32))
                            .accessibilityIdentifier("cut.connector.selectAll")
                    }
                } else {
                    Button("Deselect") { session.deselect() }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .quiet, height: 32))
                        .accessibilityIdentifier("cut.connector.deselect")
                    Button("Remove", role: .destructive) { session.removeSelected() }
                        .studioFont(.rowLabel).foregroundStyle(StudioColor.dangerText)
                        .frame(minHeight: StudioSize.minimumTarget)
                        .help("Remove connector")
                        .accessibilityIdentifier("cut.connector.remove")
                }
            }
        }
    }
}

/// A side card's natural height (for scrolling only when it doesn't fit).
struct StudioCardHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
