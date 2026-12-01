import Foundation
import simd

// Bambu Studio's placement tools for one selected object, as pure math:
// the object manipulation panel (GizmoObjectManipulation.cpp), the rotate /
// scale gizmo rules (Selection.cpp, GLCanvas3D::do_rotate / do_scale /
// do_move), "Center" and "Scale to print volume" (Selection::center,
// Selection::scale_to_fit_print_volume) and Lay on face (GLGizmoFlatten).
//
// Everything here is nonisolated and Sendable so the heavy parts (the convex
// hull) can run off the main actor. The UI turns a plan into exactly one
// engine `transform` command, i.e. one undo step.

// MARK: - Constants (libslic3r / GUI values)

enum StudioPlacementLimits {
    /// `MAX_NUM` (Gizmos/GLGizmoBase.hpp): largest position / size the panel accepts, mm.
    static let maximumValue = 9999.99
    /// The engine's `transform` command accepts scale factors in (0, 1000].
    static let maximumScaleFactor = 1000.0
    /// `SINKING_Z_THRESHOLD` (libslic3r/Model.hpp).
    static let sinkingThreshold = -0.001
    /// `SINKING_MIN_Z_THRESHOLD`: an object never sinks completely below the plate.
    static let minimumAboveBed = 0.05
    /// libslic3r `EPSILON`: sub-micron residuals are not re-dropped (GLCanvas3D::do_move).
    static let epsilon = 1e-4
    /// `BuildVolume::BedEpsilon`.
    static let bedEpsilon = 3e-4
    /// Selection::scale_to_fit_print_volume pads X/Y by 1/100 mm on both sides.
    static let fitMargin = 0.02
}

/// Bambu's coordinate combo ("World coordinates" / "Object coordinates").
enum StudioPlacementFrame: String, CaseIterable, Identifiable, Sendable {
    case world = "World coordinates"
    case object = "Object coordinates"
    var id: String { rawValue }
    var shortTitle: String { self == .world ? "World" : "Object" }
}

// MARK: - Pose

/// One instance transform in the engine's own terms (`DocumentSession::transform`):
/// offset in mm, rotation as Euler XYZ degrees composed R = Rz · Ry · Rx
/// (`Geometry::rotation_transform`), per-axis scale factors and mirror signs
/// applied in the object's own frame, so a point v of the object lands at
/// T + R · S · M · v. The engine keeps an instance's mirror across `transform`
/// (it is not one of the command's inputs).
struct StudioPlacementPose: Equatable, Sendable {
    var offset: SIMD3<Double>
    var rotation: SIMD3<Double>
    var scale: SIMD3<Double>
    /// ±1 per object axis. Only set from the instance's full matrix (see
    /// `init(offset:linear:mirror:)`): for a mirrored instance the engine's
    /// reported rotation and scale don't describe the transform.
    var mirror = SIMD3<Double>(1, 1, 1)
    /// Built from the instance's full matrix, so it is exact even when mirrored.
    var fromMatrix = false

    static let identity = StudioPlacementPose(offset: .zero, rotation: .zero, scale: SIMD3(1, 1, 1))

    init(offset: SIMD3<Double>, rotation: SIMD3<Double>, scale: SIMD3<Double>, mirror: SIMD3<Double> = SIMD3(1, 1, 1)) {
        self.offset = offset; self.rotation = rotation; self.scale = scale; self.mirror = mirror
    }

    /// Exact pose from the instance's 3 × 3 linear matrix (row-major) and its
    /// mirror signs: L = R · S · M, so the columns of L · M are R's columns
    /// times the scale factors. Nil for a skewed or inconsistent matrix.
    init?(offset: SIMD3<Double>, linear values: [Double], mirror: SIMD3<Double>) {
        guard values.count == 9, values.allSatisfy(\.isFinite),
              (0..<3).allSatisfy({ abs(abs(mirror[$0]) - 1) < 1e-9 }) else { return nil }
        var columns: [SIMD3<Double>] = []
        var factors = SIMD3<Double>.zero
        for column in 0..<3 {
            let unmirrored = SIMD3(values[column], values[3 + column], values[6 + column]) * mirror[column]
            let length = simd_length(unmirrored)
            guard length > 0 else { return nil }
            factors[column] = length
            columns.append(unmirrored / length)
        }
        let rotation = simd_double3x3(columns: (columns[0], columns[1], columns[2]))
        guard abs(simd_dot(columns[0], columns[1])) < 1e-6, abs(simd_dot(columns[0], columns[2])) < 1e-6,
              abs(simd_dot(columns[1], columns[2])) < 1e-6, rotation.determinant > 0.5 else { return nil }
        self.init(offset: offset, rotation: StudioPlacementMath.eulerDegrees(rotation), scale: factors, mirror: mirror)
        fromMatrix = true
    }

    init(instance: StudioInstance?) {
        func vector(_ values: [Double]?, _ fallback: Double) -> SIMD3<Double> {
            let padded = (values ?? []) + [fallback, fallback, fallback]
            return SIMD3(padded[0], padded[1], padded[2])
        }
        // The engine's exact matrix (with mirror) when it sends one.
        if let instance, let linear = instance.linear,
           let exact = StudioPlacementPose(offset: vector(instance.offset, 0), linear: linear, mirror: vector(instance.mirror, 1)) {
            self = exact; return
        }
        offset = vector(instance?.offset, 0)
        rotation = vector(instance?.rotation, 0)
        let factors = vector(instance?.scale, 1)
        // The engine never reports a non-positive factor; stay defensive.
        scale = SIMD3<Double>((0..<3).map { factors[$0] > 0 && factors[$0].isFinite ? factors[$0] : 1 })
    }

    var rotationMatrix: simd_double3x3 { StudioPlacementMath.rotationMatrix(degrees: rotation) }
    var linear: simd_double3x3 { rotationMatrix * simd_double3x3(diagonal: scale * mirror) }
    var isMirrored: Bool { mirror.x < 0 || mirror.y < 0 || mirror.z < 0 }

    /// Object frame (unscaled, unmirrored) → world.
    func world(_ local: SIMD3<Double>) -> SIMD3<Double> { offset + linear * local }
    /// World → object frame: v = M · S⁻¹ · Rᵀ · (p − T).
    func local(_ world: SIMD3<Double>) -> SIMD3<Double> {
        (rotationMatrix.transpose * (world - offset)) / (scale * mirror)
    }

    var offsetArray: [Double] { [offset.x, offset.y, offset.z] }
    var rotationArray: [Double] { [rotation.x, rotation.y, rotation.z] }
    var scaleArray: [Double] { [scale.x, scale.y, scale.z] }

    /// Same orientation regardless of which Euler triplet describes it.
    func hasSameRotation(as other: StudioPlacementPose, tolerance: Double = 1e-9) -> Bool {
        StudioPlacementMath.isApproximatelyEqual(rotationMatrix, other.rotationMatrix, tolerance: tolerance)
    }
    /// Imported 3MF matrices are rounded to finite decimal precision. Keep
    /// that round-off from turning an evenly scaled part into a disabled
    /// "Mixed" field; this classifies the display without altering its pose.
    var isUniformScale: Bool {
        guard scale.x.isFinite, scale.y.isFinite, scale.z.isFinite else { return false }
        let magnitude = max(abs(scale.x), abs(scale.y), abs(scale.z))
        let tolerance = magnitude * 1e-8
        return abs(scale.x - scale.y) <= tolerance && abs(scale.x - scale.z) <= tolerance
    }
}

// MARK: - Rotation math

enum StudioPlacementMath {
    /// Exact values for quarter turns, so ±90° steps compose without drift.
    static func sinCos(degrees: Double) -> (sin: Double, cos: Double) {
        var reduced = degrees.truncatingRemainder(dividingBy: 360)
        if reduced < 0 { reduced += 360 }
        switch reduced {
        case 0: return (0, 1)
        case 90: return (1, 0)
        case 180: return (0, -1)
        case 270: return (-1, 0)
        default:
            let radians = reduced * .pi / 180
            return (sin(radians), cos(radians))
        }
    }

    /// Right-handed rotation about world axis 0 (X), 1 (Y) or 2 (Z).
    static func axisRotation(axis: Int, degrees: Double) -> simd_double3x3 {
        let (s, c) = sinCos(degrees: degrees)
        switch axis {
        case 0: return simd_double3x3(columns: (SIMD3(1, 0, 0), SIMD3(0, c, s), SIMD3(0, -s, c)))
        case 1: return simd_double3x3(columns: (SIMD3(c, 0, -s), SIMD3(0, 1, 0), SIMD3(s, 0, c)))
        default: return simd_double3x3(columns: (SIMD3(c, s, 0), SIMD3(-s, c, 0), SIMD3(0, 0, 1)))
        }
    }

    /// `Geometry::rotation_transform`: Rz(z) · Ry(y) · Rx(x).
    static func rotationMatrix(degrees: SIMD3<Double>) -> simd_double3x3 {
        axisRotation(axis: 2, degrees: degrees.z) * axisRotation(axis: 1, degrees: degrees.y) * axisRotation(axis: 0, degrees: degrees.x)
    }

    /// Row-major element r(row, column) of a column-major simd matrix.
    @inline(__always) static func element(_ m: simd_double3x3, _ row: Int, _ column: Int) -> Double { m[column][row] }

    /// The canonical Euler XYZ triplet of a rotation: Y in [−90°, 90°], X and Z
    /// in (−180°, 180°]. The engine reports Eigen's `eulerAngles(2, 1, 0)` form,
    /// which for a negative yaw reads e.g. (180, 180, 150) instead of (0, 0, −30);
    /// both build the same matrix, and the panel shows this readable one.
    static func eulerDegrees(_ m: simd_double3x3) -> SIMD3<Double> {
        let r00 = element(m, 0, 0), r10 = element(m, 1, 0), r20 = element(m, 2, 0)
        let r21 = element(m, 2, 1), r22 = element(m, 2, 2)
        let r01 = element(m, 0, 1), r11 = element(m, 1, 1)
        let cosY = (r00 * r00 + r10 * r10).squareRoot()
        let y = atan2(-r20, cosY)
        let x: Double, z: Double
        if cosY > 1e-9 {
            x = atan2(r21, r22)
            z = atan2(r10, r00)
        } else {
            // Gimbal lock: fold everything into Z.
            x = 0
            z = atan2(-r01, r11)
        }
        return SIMD3(cleanDegrees(x * 180 / .pi), cleanDegrees(y * 180 / .pi), cleanDegrees(z * 180 / .pi))
    }

    /// Round away float noise (1e-9°), fold −180 to 180 and −0 to 0.
    static func cleanDegrees(_ value: Double) -> Double {
        var degrees = (value * 1e9).rounded() / 1e9
        if degrees <= -180 { degrees += 360 }
        if degrees > 180 { degrees -= 360 }
        return degrees == 0 ? 0 : degrees
    }

    /// Heading about world Z of the object's X axis, (−180°, 180°].
    static func yawDegrees(_ m: simd_double3x3) -> Double {
        cleanDegrees(atan2(element(m, 1, 0), element(m, 0, 0)) * 180 / .pi)
    }

    /// Shortest-arc rotation taking unit vector `from` onto unit vector `to`
    /// (Eigen `Quaterniond::setFromTwoVectors`, as Selection::flattening_rotate uses).
    static func alignment(from: SIMD3<Double>, to: SIMD3<Double>) -> simd_double3x3 {
        let a = simd_normalize(from), b = simd_normalize(to)
        let c = simd_dot(a, b)
        if c > 1 - 1e-12 { return matrix_identity_double3x3 }
        if c < -1 + 1e-12 {
            // Opposite: half turn about any axis perpendicular to `from`.
            let helper: SIMD3<Double> = abs(a.x) < 0.9 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)
            let axis = simd_normalize(simd_cross(a, helper))
            let outer = simd_double3x3(columns: (axis * axis.x, axis * axis.y, axis * axis.z))
            return 2 * outer - matrix_identity_double3x3
        }
        let v = simd_cross(a, b)
        let k = simd_double3x3(columns: (SIMD3(0, v.z, -v.y), SIMD3(-v.z, 0, v.x), SIMD3(v.y, -v.x, 0)))
        return matrix_identity_double3x3 + k + (k * k) * (1 / (1 + c))
    }

    static func isApproximatelyEqual(_ a: simd_double3x3, _ b: simd_double3x3, tolerance: Double) -> Bool {
        (0..<3).allSatisfy { column in (0..<3).allSatisfy { row in abs(a[column][row] - b[column][row]) <= tolerance } }
    }

    /// When the rotation only permutes / flips axes (every angle a multiple of
    /// 90°), world axis i measures object axis `result[i]`; otherwise nil.
    static func axisPermutation(_ m: simd_double3x3, tolerance: Double = 1e-6) -> [Int]? {
        var permutation: [Int] = []
        for row in 0..<3 {
            guard let column = (0..<3).first(where: { abs(abs(element(m, row, $0)) - 1) <= tolerance }) else { return nil }
            permutation.append(column)
        }
        return Set(permutation).count == 3 ? permutation : nil
    }

    // MARK: Scale ↔ size (the panel's "Scale" % and "Size" mm rows)

    /// Size in mm of an axis whose unscaled extent is `unscaled` at `percent`.
    static func size(unscaled: Double, percent: Double) -> Double { unscaled * percent / 100 }

    /// Percent that gives `size` mm to an axis whose unscaled extent is `unscaled`.
    static func percent(size: Double, unscaled: Double) -> Double? {
        guard unscaled > 0, size.isFinite else { return nil }
        return size / unscaled * 100
    }

    /// Largest percent for an axis: the engine's 1000× limit and Bambu's
    /// `limit_scaling_ratio` (size ≤ MAX_NUM).
    static func maximumPercent(unscaled: Double) -> Double {
        let engine = StudioPlacementLimits.maximumScaleFactor * 100
        guard unscaled > 0 else { return engine }
        return min(engine, StudioPlacementLimits.maximumValue / unscaled * 100)
    }

    /// The uniform-scale lock: one axis typed, the others keep their ratio.
    static func proportional(ratios: SIMD3<Double>, axis: Int, value: Double) -> SIMD3<Double>? {
        guard (0..<3).contains(axis), ratios[axis] > 0, value > 0, value.isFinite else { return nil }
        return ratios * (value / ratios[axis])
    }

    /// Percent values are valid per Bambu (> 0) and the engine (≤ 1000×),
    /// and the resulting size stays within MAX_NUM when the size is known.
    static func isValidScale(percent: SIMD3<Double>, unscaledSize: SIMD3<Double>?) -> Bool {
        (0..<3).allSatisfy { axis in
            let value = percent[axis]
            guard value.isFinite, value > 0, value <= StudioPlacementLimits.maximumScaleFactor * 100 else { return false }
            guard let unscaledSize else { return true }
            return size(unscaled: unscaledSize[axis], percent: value) <= StudioPlacementLimits.maximumValue + 1e-9
        }
    }
}

// MARK: - Boxes and the plate

struct StudioPlacementBox: Equatable, Sendable {
    var min: SIMD3<Double>
    var max: SIMD3<Double>
    var size: SIMD3<Double> { max - min }
    var center: SIMD3<Double> { (min + max) / 2 }

    static func enclosing<S: Sequence>(_ points: S) -> StudioPlacementBox? where S.Element == SIMD3<Double> {
        var iterator = points.makeIterator()
        guard let first = iterator.next() else { return nil }
        var low = first, high = first
        while let point = iterator.next() { low = pointwiseMin(low, point); high = pointwiseMax(high, point) }
        return StudioPlacementBox(min: low, max: high)
    }
}

struct StudioPlacementRect: Equatable, Sendable {
    var min: SIMD2<Double>
    var max: SIMD2<Double>
    var center: SIMD2<Double> { (min + max) / 2 }
    var size: SIMD2<Double> { max - min }

    func contains(_ box: StudioPlacementBox, tolerance: Double) -> Bool {
        box.min.x >= min.x - tolerance && box.min.y >= min.y - tolerance &&
            box.max.x <= max.x + tolerance && box.max.y <= max.y + tolerance
    }
    func intersects(_ box: StudioPlacementBox) -> Bool {
        box.max.x > min.x && box.min.x < max.x && box.max.y > min.y && box.min.y < max.y
    }
    func intersection(_ other: StudioPlacementRect) -> StudioPlacementRect? {
        let low = pointwiseMax(min, other.min), high = pointwiseMin(max, other.max)
        return high.x > low.x && high.y > low.y ? StudioPlacementRect(min: low, max: high) : nil
    }
}

/// A placement problem Bambu Studio reports for an object.
enum StudioPlacementIssue: String, CaseIterable, Sendable {
    case offPlate, clash, nozzleArea

    var message: String {
        switch self {
        case .clash:
            // GLCanvas3D.cpp get_object_clashed_text()
            return "An object is over the plate edge or too tall.\nMove it fully onto or off the plate, and keep it within the build height."
        case .nozzleArea:
            // GLCanvas3D.cpp get_object_limited_text()
            return "An object is in a one-nozzle area or above the left nozzle's height limit.\nGive it only that nozzle's filaments."
        case .offPlate:
            // Not "won't be printed": the slicer refuses or skips it, never prints it safely.
            return "This object is outside the plate. Slicing will refuse or skip it."
        }
    }
}

/// One plate's printable volume from the effective printer settings. The
/// profile's areas are plate-local; plate N's bed starts at `origin` in the
/// shared world (core PlateLayout.hpp: world rect = origin + printable_area).
struct StudioPlacementBed: Equatable, Sendable {
    /// World position of this plate's bed origin, mm.
    var origin: SIMD2<Double>
    /// `printable_area` in plate-local coordinates.
    var localArea: StudioPlacementRect
    /// `printable_height`; infinity when the profile doesn't say.
    var height: Double
    /// H2C: `extruder_printable_area` per extruder (0 = left, 1 = right), plate-local.
    var localExtruderAreas: [StudioPlacementRect]
    /// H2C: `extruder_printable_height` per extruder.
    var extruderHeights: [Double]
    /// The other plates' origins: an object placed wholly on one of them is on
    /// that plate, not off the plate.
    var otherOrigins: [SIMD2<Double>]

    init(area: StudioPlacementRect, height: Double, extruderAreas: [StudioPlacementRect] = [], extruderHeights: [Double] = [],
         origin: SIMD2<Double> = .zero, otherOrigins: [SIMD2<Double>] = []) {
        self.origin = origin; localArea = area; self.height = height
        localExtruderAreas = extruderAreas; self.extruderHeights = extruderHeights; self.otherOrigins = otherOrigins
    }

    init(settings: [String: String], origin: SIMD2<Double> = .zero, fallbackSize: SIMD2<Double> = SIMD2(256, 256),
         otherOrigins: [SIMD2<Double>] = []) {
        self.origin = origin
        self.otherOrigins = otherOrigins
        localArea = Self.rect(settings["printable_area"] ?? "")
            ?? StudioPlacementRect(min: .zero, max: pointwiseMax(fallbackSize, SIMD2(1, 1)))
        let printable = Double((settings["printable_height"] ?? "").trimmingCharacters(in: .whitespaces)) ?? 0
        height = printable > 0 ? printable : .infinity
        localExtruderAreas = (settings["extruder_printable_area"] ?? "")
            .split(whereSeparator: { $0 == "#" || $0 == ";" }).map(String.init).compactMap(Self.rect)
        extruderHeights = (settings["extruder_printable_height"] ?? "")
            .split(separator: ",").compactMap { Double($0.trimmingCharacters(in: CharacterSet(charactersIn: " \""))) }
    }

    /// "0x0,330x0,330x320,0x320" → its bounding rectangle.
    static func rect(_ text: String) -> StudioPlacementRect? {
        let points = text.replacingOccurrences(of: "\"", with: "").split(separator: ",").compactMap { item -> SIMD2<Double>? in
            let xy = item.split(separator: "x").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            return xy.count == 2 && xy.allSatisfy(\.isFinite) ? SIMD2(xy[0], xy[1]) : nil
        }
        guard let first = points.first else { return nil }
        var low = first, high = first
        for point in points { low = pointwiseMin(low, point); high = pointwiseMax(high, point) }
        return high.x > low.x && high.y > low.y ? StudioPlacementRect(min: low, max: high) : nil
    }

    private func shifted(_ rect: StudioPlacementRect) -> StudioPlacementRect {
        StudioPlacementRect(min: rect.min + origin, max: rect.max + origin)
    }
    /// World-space printable rectangle of this plate.
    var area: StudioPlacementRect { shifted(localArea) }
    /// World-space reach of each extruder on this plate.
    var extruderAreas: [StudioPlacementRect] { localExtruderAreas.map(shifted) }

    /// The same printer bed on another plate.
    func moved(to origin: SIMD2<Double>) -> StudioPlacementBed {
        var copy = self
        copy.origin = origin
        copy.otherOrigins = []
        return copy
    }

    var center: SIMD2<Double> { area.center }

    /// Selection::scale_to_fit_print_volume scales against the shorter head.
    var fitHeight: Double {
        let positive = extruderHeights.filter { $0 > 0 }
        let lowest = positive.min() ?? height
        return min(height, lowest)
    }

    /// Volume that "Scale to fit plate" fills (fit_rectangle). On a two-head
    /// printer Bambu uses the left head's reach when the plate uses the left
    /// extruder and the right head's reach otherwise. When an object uses both
    /// heads this uses the area both can reach, so the result never lands in
    /// a single-nozzle strip (a deliberate, safer deviation).
    func fitVolume(extruders: Set<Int>) -> StudioPlacementBox {
        var rect = area
        if extruderAreas.count >= 2, let shared = extruderAreas.dropFirst().reduce(Optional(extruderAreas[0]), { partial, next in
            partial.flatMap { $0.intersection(next) }
        }) {
            let usesLeft = extruders.contains(0)
            let usesRight = extruders.contains { $0 >= 1 }
            if usesLeft && usesRight { rect = shared }
            else if usesLeft { rect = StudioPlacementRect(min: area.min, max: shared.max) }
            else { rect = StudioPlacementRect(min: shared.min, max: area.max) }
        }
        let top = fitHeight.isFinite ? fitHeight : max(rect.size.x, rect.size.y)
        return StudioPlacementBox(min: SIMD3(rect.min.x, rect.min.y, 0), max: SIMD3(rect.max.x, rect.max.y, top))
    }

    /// Bambu's plate checks for an object's world box. `extruders` are the
    /// 0-based heads the object's filaments are grouped to.
    func issues(for box: StudioPlacementBox, extruders: Set<Int>) -> [StudioPlacementIssue] {
        let tolerance = StudioPlacementLimits.bedEpsilon
        guard area.intersects(box) else {
            // Moved onto another plate: judge it there.
            if let other = otherOrigins.first(where: { moved(to: $0).area.intersects(box) }) {
                return moved(to: other).issues(for: box, extruders: extruders)
            }
            return [.offPlate]
        }
        if !area.contains(box, tolerance: tolerance) || box.max.z > height + tolerance { return [.clash] }
        for extruder in extruders.sorted() {
            if extruderAreas.indices.contains(extruder), !extruderAreas[extruder].contains(box, tolerance: tolerance) {
                return [.nozzleArea]
            }
            if extruderHeights.indices.contains(extruder), extruderHeights[extruder] > 0,
               box.max.z > extruderHeights[extruder] + tolerance {
                return [.nozzleArea]
            }
        }
        return []
    }

    /// 0-based extruders for an object's filaments (1-based), via `filament_map`
    /// (1-based logical extruder per filament; on the H2C 1 = left, 2 = right).
    static func extruders(filaments: [Int], filamentMap: [Int]) -> Set<Int> {
        Set(filaments.compactMap { filament in
            filamentMap.indices.contains(filament - 1) && filamentMap[filament - 1] >= 1 ? filamentMap[filament - 1] - 1 : nil
        })
    }

    /// Heads an object may print with, including colours painted on it
    /// (multi-material painting). `paintedFilaments` nil means unknown: then
    /// any project filament may be painted on it, so all of them count. That
    /// is conservative only when the project's filaments use both heads.
    static func extruders(filaments: [Int], paintedFilaments: [Int]?, projectFilamentCount: Int,
                          filamentMap: [Int]) -> Set<Int> {
        let painted = paintedFilaments ?? Array(1...max(1, projectFilamentCount))
        return extruders(filaments: filaments + painted, filamentMap: filamentMap)
    }
}

extension StudioPlateLayout {
    /// The plate holding this exact instance. An object's instances can sit
    /// on different plates, so placement never goes by the object alone.
    func placementPlate(objectID: String, instanceID: String) -> StudioPlate? {
        plates.first { plate in plate.members.contains { $0.objectID == objectID && $0.instanceID == instanceID } }
    }
}

// MARK: - Geometry

/// The selected instance's printable parts (model parts only, as Bambu's
/// bed placement uses), kept in the object's own unscaled frame so any
/// candidate pose can be measured without asking the engine.
struct StudioPlacementGeometry: Sendable {
    /// Unscaled object-frame points: the convex hull's vertices when known.
    let localPoints: [SIMD3<Double>]
    /// The engine simplified the display mesh, so bounds are close, not exact.
    let sampled: Bool
    /// The drawn mesh is inside out, i.e. the instance (or a part) is
    /// mirrored; nil when the mesh is open and it can't be told.
    let leftHanded: Bool?
    /// Extent along the object's own axes before scaling.
    let unscaledLocalSize: SIMD3<Double>?

    init(localPoints: [SIMD3<Double>], sampled: Bool = false, leftHanded: Bool? = false) {
        self.localPoints = localPoints; self.sampled = sampled; self.leftHanded = leftHanded
        unscaledLocalSize = StudioPlacementBox.enclosing(localPoints)?.size
    }

    init(pose: StudioPlacementPose, worldPoints: [SIMD3<Double>], sampled: Bool = false, leftHanded: Bool? = false) {
        // pose.local, with the rotation matrix built once for all points.
        let unrotate = pose.rotationMatrix.transpose, offset = pose.offset, divisor = pose.scale * pose.mirror
        self.init(localPoints: worldPoints.map { (unrotate * ($0 - offset)) / divisor }, sampled: sampled, leftHanded: leftHanded)
    }

    /// Meshes are stored outward-facing (the 3MF loader flips negative-volume
    /// meshes) and the snapshot transforms them without re-winding, so the
    /// drawn surface encloses a negative volume exactly when the transform
    /// mirrors it. Nil for open or flat surfaces.
    static func handedness(_ buffers: [[Float]]) -> Bool? {
        guard let first = buffers.first(where: { $0.count >= 18 }) else { return nil }
        // Measured from one of its own vertices so a small object far from the
        // origin doesn't lose its volume to cancellation.
        let reference = SIMD3(Double(first[0]), Double(first[1]), Double(first[2]))
        var volume = 0.0, magnitude = 0.0
        for buffer in buffers {
            var index = 0
            while index + 14 < buffer.count {
                let a = SIMD3(Double(buffer[index]), Double(buffer[index + 1]), Double(buffer[index + 2])) - reference
                let b = SIMD3(Double(buffer[index + 6]), Double(buffer[index + 7]), Double(buffer[index + 8])) - reference
                let c = SIMD3(Double(buffer[index + 12]), Double(buffer[index + 13]), Double(buffer[index + 14])) - reference
                index += 18
                let term = simd_dot(a, simd_cross(b, c))
                volume += term; magnitude += abs(term)
            }
        }
        guard magnitude > 0, abs(volume) > 1e-3 * magnitude else { return nil }
        return volume < 0
    }

    /// Vertex buffers (x, y, z, nx, ny, nz per vertex, world mm) of the
    /// instance's model parts, as the snapshot delivers them.
    static func buffers(meshes: [SceneMesh], objectID: String, instanceID: String) -> [[Float]] {
        meshes.filter { $0.objectID == objectID && $0.instanceID == instanceID && $0.volumeType == 0 }.map(\.vertices)
    }

    /// Unique world positions of the buffers' triangle-soup vertices.
    static func worldPoints(_ buffers: [[Float]]) -> [SIMD3<Double>] {
        var seen = Set<SIMD3<Float>>()
        var points: [SIMD3<Double>] = []
        for buffer in buffers {
            var index = 0
            while index + 2 < buffer.count {
                let point = SIMD3(buffer[index], buffer[index + 1], buffer[index + 2])
                index += 6
                guard point.x.isFinite, point.y.isFinite, point.z.isFinite, seen.insert(point).inserted else { continue }
                points.append(SIMD3(Double(point.x), Double(point.y), Double(point.z)))
            }
        }
        return points
    }

    static func make(meshes: [SceneMesh], objectID: String, instanceID: String,
                     pose: StudioPlacementPose, sampled: Bool) -> StudioPlacementGeometry? {
        make(buffers: buffers(meshes: meshes, objectID: objectID, instanceID: instanceID), pose: pose, sampled: sampled)
    }
    static func make(buffers source: [[Float]], pose: StudioPlacementPose, sampled: Bool) -> StudioPlacementGeometry? {
        let points = worldPoints(source)
        return points.isEmpty ? nil : StudioPlacementGeometry(pose: pose, worldPoints: points, sampled: sampled,
                                                              leftHanded: handedness(source))
    }

    func worldBox(for pose: StudioPlacementPose) -> StudioPlacementBox? {
        let linear = pose.linear, offset = pose.offset
        return StudioPlacementBox.enclosing(localPoints.lazy.map { offset + linear * $0 })
    }

}


/// One selection's immutable original display geometry. Revision and pose are
/// deliberately absent from storage identity: ordinary pose edits retain the
/// same source arrays in StudioScenePoseBase. Context/bounds remain live.
struct StudioRotationGeometryCache {
    struct Source {
        let id: String
        let volumeID: String
        let vertices: [Float]
        let pose: StudioPlacementPose

        func sharesGeometry(with other: Source) -> Bool {
            guard id == other.id, volumeID == other.volumeID, pose == other.pose,
                  vertices.count == other.vertices.count else { return false }
            return vertices.withUnsafeBufferPointer { a in
                other.vertices.withUnsafeBufferPointer { a.baseAddress == $0.baseAddress }
            }
        }
    }
    private struct Entry {
        let sources: [Source]
        let sampled: Bool
        let geometry: StudioPlacementGeometry?
    }
    private var owner: UUID?
    private var entries: [String: Entry] = [:]
    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    private(set) var buildCount = 0
    var entryCount: Int { entries.count }
    #endif

    mutating func retain(owner: UUID, keys: Set<String>) {
        if self.owner != owner { entries.removeAll(); self.owner = owner }
        else { entries = entries.filter { keys.contains($0.key) } }
    }

    mutating func geometry(key: String, sources: [Source], sampled: Bool) -> StudioPlacementGeometry? {
        if let cached = entries[key], cached.sampled == sampled, cached.sources.count == sources.count,
           zip(cached.sources, sources).allSatisfy({ a, b in a.sharesGeometry(with: b) }) { return cached.geometry }
        // Different original bases cannot be merged as if they had one world
        // transform. The caller must use current displayed geometry instead.
        guard let pose = sources.first?.pose, sources.allSatisfy({ $0.pose == pose }) else { return nil }
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        buildCount += 1
        #endif
        let geometry = StudioPlacementGeometry.make(buffers: sources.map(\.vertices), pose: pose, sampled: sampled)
        entries[key] = Entry(sources: sources, sampled: sampled, geometry: geometry)
        return geometry
    }
}

// MARK: - Convex hull (QuickHull)

/// A 3-D convex hull with outward triangles and edge adjacency, enough for
/// Bambu's Lay on face planes (TriangleMesh::convex_hull_3d + its_face_neighbors).
struct StudioPlacementHull: Sendable {
    let vertices: [SIMD3<Double>]
    /// Indices into `vertices`, counter-clockwise seen from outside.
    let triangles: [SIMD3<Int>]
    let normals: [SIMD3<Double>]
    /// Triangle across edge (v0 v1), (v1 v2), (v2 v0); −1 when missing.
    let neighbors: [SIMD3<Int>]

    /// Nil when the points are flat or too few to enclose a volume.
    static func build(_ points: [SIMD3<Double>]) -> StudioPlacementHull? {
        guard points.count >= 4, let builder = StudioQuickHull(points: points), builder.run() else { return nil }
        return builder.result()
    }
}

/// QuickHull with exact orientation tests. Points are snapped to a
/// power-of-two grid around their centre (at most 2²¹ steps from it, so well
/// under a micron for any printable object) and every "is this point above
/// that face" question is answered with exact 128-bit integer arithmetic.
/// Float-rounded, nearly coplanar mesh data therefore can't produce an
/// inconsistent or non-convex hull, and no face is ever degenerate.
private final class StudioQuickHull {
    struct Face {
        var a: Int, b: Int, c: Int
        var normal: SIMD3<Double>
        var offset: Double
        var outside: [Int] = []
        var alive = true
    }

    let count: Int
    let origin: SIMD3<Double>
    let quantum: Double
    /// Grid coordinates, exact.
    var gx: [Int64] = [], gy: [Int64] = [], gz: [Int64] = []
    /// The same coordinates as doubles (exactly representable).
    var grid: [SIMD3<Double>] = []
    var faces: [Face] = []
    var edges: [Int: Int] = [:]

    init?(points: [SIMD3<Double>]) {
        guard let box = StudioPlacementBox.enclosing(points) else { return nil }
        let extent = box.size.max() / 2
        guard extent.isFinite, extent > 0 else { return nil }
        count = points.count
        origin = box.center
        quantum = exp2((log2(extent) - 21).rounded(.up))
        gx.reserveCapacity(count); gy.reserveCapacity(count); gz.reserveCapacity(count); grid.reserveCapacity(count)
        for point in points {
            let scaled = ((point - origin) / quantum).rounded(.toNearestOrAwayFromZero)
            gx.append(Int64(scaled.x)); gy.append(Int64(scaled.y)); gz.append(Int64(scaled.z))
            grid.append(scaled)
        }
    }

    @inline(__always) func key(_ from: Int, _ to: Int) -> Int { from &* count &+ to }

    /// Sign of (b − a) × (c − a) · (p − a): > 0 when p is above face (a, b, c).
    @inline(__always) func orientation(_ a: Int, _ b: Int, _ c: Int, _ p: Int) -> Int {
        let ux = gx[b] - gx[a], uy = gy[b] - gy[a], uz = gz[b] - gz[a]
        let vx = gx[c] - gx[a], vy = gy[c] - gy[a], vz = gz[c] - gz[a]
        let wx = gx[p] - gx[a], wy = gy[p] - gy[a], wz = gz[p] - gz[a]
        // |differences| ≤ 2²², so each cross component fits in 46 bits.
        let nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx
        // 128-bit two's complement sum of the three products: high · 2⁶⁴ + low.
        var (high, low) = nx.multipliedFullWidth(by: wx)
        let second = ny.multipliedFullWidth(by: wy), third = nz.multipliedFullWidth(by: wz)
        var (sum, carry) = low.addingReportingOverflow(second.low)
        low = sum; high = high &+ second.high &+ (carry ? 1 : 0)
        (sum, carry) = low.addingReportingOverflow(third.low)
        low = sum; high = high &+ third.high &+ (carry ? 1 : 0)
        return high > 0 ? 1 : (high < 0 ? -1 : (low == 0 ? 0 : 1))
    }
    @inline(__always) func above(_ face: Int, _ point: Int) -> Bool {
        let f = faces[face]
        return orientation(f.a, f.b, f.c, point) > 0
    }
    /// Approximate height above a face, only to pick the farthest point.
    @inline(__always) func height(_ face: Int, _ point: Int) -> Double {
        simd_dot(faces[face].normal, grid[point]) - faces[face].offset
    }
    func edgesOf(_ face: Int) -> [(Int, Int)] {
        let f = faces[face]
        return [(f.a, f.b), (f.b, f.c), (f.c, f.a)]
    }

    @discardableResult
    func addFace(_ a: Int, _ b: Int, _ c: Int) -> Int {
        // Integer-valued inputs make this cross product exact in Double.
        let normal = simd_normalize(simd_cross(grid[b] - grid[a], grid[c] - grid[a]))
        let index = faces.count
        faces.append(Face(a: a, b: b, c: c, normal: normal, offset: simd_dot(normal, grid[a])))
        edges[key(a, b)] = index; edges[key(b, c)] = index; edges[key(c, a)] = index
        return index
    }

    func removeFace(_ face: Int) {
        faces[face].alive = false
        for (u, v) in edgesOf(face) where edges[key(u, v)] == face { edges[key(u, v)] = nil }
    }

    /// Assign a point to the candidate face it is (exactly) above and farthest from.
    func assign(_ point: Int, to candidates: [Int]) {
        var target = -1, best = -Double.infinity
        for face in candidates where above(face, point) {
            let h = height(face, point)
            if h > best { best = h; target = face }
        }
        if target >= 0 { faces[target].outside.append(point) }
    }

    func run() -> Bool {
        // Initial tetrahedron from the axis extremes.
        var extremes = [Int](repeating: 0, count: 6)
        for index in 0..<count {
            for axis in 0..<3 {
                if grid[index][axis] < grid[extremes[axis]][axis] { extremes[axis] = index }
                if grid[index][axis] > grid[extremes[axis + 3]][axis] { extremes[axis + 3] = index }
            }
        }
        var a = 0, b = 0, best = 0.0
        for i in 0..<6 { for j in (i + 1)..<6 {
            let d = simd_distance_squared(grid[extremes[i]], grid[extremes[j]])
            if d > best { best = d; a = extremes[i]; b = extremes[j] }
        } }
        guard best > 0 else { return false }
        var c = -1
        best = 0
        for index in 0..<count {
            let ux = gx[b] - gx[a], uy = gy[b] - gy[a], uz = gz[b] - gz[a]
            let wx = gx[index] - gx[a], wy = gy[index] - gy[a], wz = gz[index] - gz[a]
            let n = SIMD3(Double(uy * wz - uz * wy), Double(uz * wx - ux * wz), Double(ux * wy - uy * wx))
            let d = simd_length_squared(n)
            if d > best { best = d; c = index }
        }
        guard c >= 0 else { return false }
        let plane = simd_normalize(simd_cross(grid[b] - grid[a], grid[c] - grid[a]))
        var d = -1
        best = 0
        for index in 0..<count where orientation(a, b, c, index) != 0 {
            let h = abs(simd_dot(plane, grid[index] - grid[a]))
            if h > best { best = h; d = index }
        }
        guard d >= 0 else { return false }
        if orientation(a, b, c, d) > 0 { swap(&b, &c) }
        addFace(a, b, c); addFace(a, c, d); addFace(a, d, b); addFace(b, d, c)
        let initial = [0, 1, 2, 3]
        for index in 0..<count where index != a && index != b && index != c && index != d { assign(index, to: initial) }

        var work = initial.filter { !faces[$0].outside.isEmpty }
        while let face = work.popLast() {
            guard faces[face].alive, !faces[face].outside.isEmpty else { continue }
            var eye = faces[face].outside[0], farthest = height(face, eye)
            for candidate in faces[face].outside.dropFirst() {
                let h = height(face, candidate)
                if h > farthest { farthest = h; eye = candidate }
            }
            // Faces the eye sees (a connected cap), and the horizon around them.
            var seen: [Int: Bool] = [face: true]
            var visible = [face], pending = [face]
            var horizon: [(Int, Int)] = []
            while let current = pending.popLast() {
                for (u, v) in edgesOf(current) {
                    guard let neighbor = edges[key(v, u)], faces[neighbor].alive else { horizon.append((u, v)); continue }
                    if let known = seen[neighbor] {
                        if !known { horizon.append((u, v)) }
                        continue
                    }
                    let sees = above(neighbor, eye)
                    seen[neighbor] = sees
                    if sees { visible.append(neighbor); pending.append(neighbor) } else { horizon.append((u, v)) }
                }
            }
            var orphans: [Int] = []
            for old in visible {
                orphans.append(contentsOf: faces[old].outside)
                faces[old].outside = []
                removeFace(old)
            }
            let created = horizon.map { addFace($0.0, $0.1, eye) }
            for point in orphans where point != eye { assign(point, to: created) }
            work.append(contentsOf: created.filter { !faces[$0].outside.isEmpty })
        }
        return faces.contains { $0.alive }
    }

    func result() -> StudioPlacementHull {
        var faceIndex: [Int: Int] = [:]
        var vertexIndex: [Int: Int] = [:]
        var vertices: [SIMD3<Double>] = []
        var triangles: [SIMD3<Int>] = []
        var normals: [SIMD3<Double>] = []
        func vertex(_ index: Int) -> Int {
            if let known = vertexIndex[index] { return known }
            vertexIndex[index] = vertices.count
            vertices.append(origin + grid[index] * quantum)
            return vertices.count - 1
        }
        for (index, face) in faces.enumerated() where face.alive {
            faceIndex[index] = triangles.count
            triangles.append(SIMD3(vertex(face.a), vertex(face.b), vertex(face.c)))
            normals.append(face.normal)
        }
        func across(_ u: Int, _ v: Int) -> Int { edges[key(v, u)].flatMap { faceIndex[$0] } ?? -1 }
        var neighbors: [SIMD3<Int>] = []
        for face in faces where face.alive {
            neighbors.append(SIMD3(across(face.a, face.b), across(face.b, face.c), across(face.c, face.a)))
        }
        return StudioPlacementHull(vertices: vertices, triangles: triangles, normals: normals, neighbors: neighbors)
    }
}

// MARK: - Lay on face (GLGizmoFlatten::update_planes)

enum StudioPlacementFlatten {
    /// Constants from GLGizmoFlatten::update_planes.
    static let normalTolerance = 0.001
    static let minimalSide = 1.0      // mm
    static let minimalArea = 1.0      // mm²
    static let minimalAngle = 1.0     // degrees
    static let expectedMinimalArea = 5.0
    static let smallPlaneLimit = 30
    static let pickingLimit = 254
    /// Bambu's text when no plane survives.
    static let tooSmallWarning = "No flat face to lay on."

    struct Plane: Equatable, Sendable {
        var normal: SIMD3<Double>
        var area: Double
        var centroid: SIMD3<Double>
    }

    /// Coplanar hull facets merged into planes, filtered like Bambu (unsorted).
    static func planes(of hull: StudioPlacementHull) -> [Plane] {
        var visited = [Bool](repeating: false, count: hull.triangles.count)
        var planes: [Plane] = []
        for seed in hull.triangles.indices where !visited[seed] {
            let normal = hull.normals[seed]
            var vertices: [SIMD3<Double>] = []
            var triangleCount = 0
            var stack = [seed]
            while let facet = stack.popLast() {
                guard !visited[facet] else { continue }
                let candidate = hull.normals[facet]
                guard abs(candidate.x - normal.x) < normalTolerance, abs(candidate.y - normal.y) < normalTolerance,
                      abs(candidate.z - normal.z) < normalTolerance else { continue }
                visited[facet] = true
                triangleCount += 1
                let triangle = hull.triangles[facet]
                for corner in 0..<3 { vertices.append(hull.vertices[triangle[corner]]) }
                for side in 0..<3 {
                    let neighbor = hull.neighbors[facet][side]
                    if neighbor >= 0 && !visited[neighbor] { stack.append(neighbor) }
                }
            }
            // A lone small triangle is rejected straight away.
            if triangleCount == 1 && vertices.count == 3 &&
                (simd_distance(vertices[0], vertices[1]) < minimalSide || simd_distance(vertices[0], vertices[2]) < minimalSide ||
                 simd_distance(vertices[1], vertices[2]) < minimalSide) { continue }
            if let plane = plane(normal: normal, vertices: vertices) { planes.append(plane) }
        }
        return planes
    }

    /// The outline of one plane: area and sliver checks in its own 2-D frame.
    static func plane(normal: SIMD3<Double>, vertices: [SIMD3<Double>]) -> Plane? {
        let toPlane = StudioPlacementMath.alignment(from: normal, to: SIMD3(0, 0, 1))
        let outline = convexHull2D(vertices.map { point -> SIMD2<Double> in
            let flat = toPlane * point
            return SIMD2(flat.x, flat.y)
        })
        guard outline.count >= 3 else { return nil }
        let area = polygonArea(outline)
        guard area >= minimalArea else { return nil }
        let threshold = cos(minimalAngle * .pi / 180)
        for index in outline.indices {
            let previous = outline[(index + outline.count - 1) % outline.count]
            let current = outline[index]
            let next = outline[(index + 1) % outline.count]
            let a = previous - current, b = next - current
            let la = simd_length(a), lb = simd_length(b)
            guard la > 0, lb > 0 else { return nil }
            if simd_dot(a / la, b / lb) > threshold { return nil }
        }
        let centroid = vertices.reduce(SIMD3<Double>.zero, +) / Double(vertices.count)
        return Plane(normal: normal, area: area, centroid: centroid)
    }

    /// Andrew's monotone chain; collinear and duplicate points are dropped.
    static func convexHull2D(_ input: [SIMD2<Double>]) -> [SIMD2<Double>] {
        let points = input.sorted { $0.x != $1.x ? $0.x < $1.x : $0.y < $1.y }
        guard points.count >= 3 else { return points }
        func cross(_ o: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [SIMD2<Double>] = []
        for point in points {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], point) <= 1e-12 { lower.removeLast() }
            lower.append(point)
        }
        var upper: [SIMD2<Double>] = []
        for point in points.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], point) <= 1e-12 { upper.removeLast() }
            upper.append(point)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }

    /// Shoelace formula.
    static func polygonArea(_ polygon: [SIMD2<Double>]) -> Double {
        guard polygon.count >= 3 else { return 0 }
        var twice = 0.0
        for index in polygon.indices {
            let a = polygon[index], b = polygon[(index + 1) % polygon.count]
            twice += a.x * b.y - b.x * a.y
        }
        return abs(twice) / 2
    }

    /// How many of the area-sorted planes Bambu keeps: at most 30 once any
    /// plane is under 5 mm², and never more than 254 (picking limit).
    static func keepCount(sortedAreas areas: [Double]) -> Int {
        var keep = areas.count
        if areas.contains(where: { $0 < expectedMinimalArea }) { keep = min(keep, smallPlaneLimit) }
        return min(keep, pickingLimit)
    }
}

/// One Lay on face candidate in the object's frame: its normal with the
/// instance rotation removed (scale kept), so any rotation of the same
/// instance maps it to world by R · normal.
struct StudioPlacementFace: Equatable, Sendable {
    var normal: SIMD3<Double>
    var area: Double
    /// Plane centre in unscaled object coordinates (for picking a face by a point).
    var centroid: SIMD3<Double>

    func worldNormal(_ pose: StudioPlacementPose) -> SIMD3<Double> { simd_normalize(pose.rotationMatrix * normal) }

    /// Area first, like Bambu; ties are broken in the object's own frame so
    /// the order is the same whatever the current orientation.
    static func ranked(_ lhs: StudioPlacementFace, _ rhs: StudioPlacementFace) -> Bool {
        let tolerance = 1e-4 * max(1, max(lhs.area, rhs.area))
        if abs(lhs.area - rhs.area) > tolerance { return lhs.area > rhs.area }
        for axis in [2, 1, 0] where abs(lhs.normal[axis] - rhs.normal[axis]) > 1e-6 {
            return lhs.normal[axis] < rhs.normal[axis]
        }
        return false
    }
}

/// Everything the panel measures about the selected instance, computed off
/// the main actor: bounds geometry and the ranked Lay on face candidates.
struct StudioPlacementAnalysis: Sendable {
    let key: String
    let geometry: StudioPlacementGeometry
    let faces: [StudioPlacementFace]
    /// The hull could be built (false for flat or degenerate meshes).
    let hullAvailable: Bool
    /// Candidates depend on scale; they're valid while the scale is unchanged.
    let scale: SIMD3<Double>

    static func compute(key: String, buffers: [[Float]], pose: StudioPlacementPose, sampled: Bool) -> StudioPlacementAnalysis? {
        let world = StudioPlacementGeometry.worldPoints(buffers)
        guard !world.isEmpty else { return nil }
        return compute(key: key, worldPoints: world, pose: pose, sampled: sampled,
                       leftHanded: StudioPlacementGeometry.handedness(buffers))
    }

    static func compute(key: String, worldPoints world: [SIMD3<Double>], pose: StudioPlacementPose, sampled: Bool,
                        leftHanded: Bool? = false) -> StudioPlacementAnalysis {
        let hull = StudioPlacementHull.build(world)
        let geometry = StudioPlacementGeometry(pose: pose, worldPoints: hull?.vertices ?? world, sampled: sampled,
                                               leftHanded: leftHanded)
        var faces: [StudioPlacementFace] = []
        if let hull {
            let unrotate = pose.rotationMatrix.transpose
            faces = StudioPlacementFlatten.planes(of: hull).map {
                StudioPlacementFace(normal: simd_normalize(unrotate * $0.normal), area: $0.area, centroid: pose.local($0.centroid))
            }
            faces.sort(by: StudioPlacementFace.ranked)
            faces = Array(faces.prefix(StudioPlacementFlatten.keepCount(sortedAreas: faces.map(\.area))))
        }
        return StudioPlacementAnalysis(key: key, geometry: geometry, faces: faces, hullAvailable: hull != nil, scale: pose.scale)
    }

    func facesAreCurrent(for pose: StudioPlacementPose) -> Bool {
        (0..<3).allSatisfy { abs(scale[$0] - pose.scale[$0]) <= 1e-9 * max(1, scale[$0]) }
    }
}

// MARK: - Plans

/// A complete target transform for the engine, with Bambu's plate checks.
struct StudioPlacementPlan: Equatable, Sendable {
    var pose: StudioPlacementPose
    var issues: [StudioPlacementIssue]
    /// Problems the current placement doesn't already have: these need consent.
    var newIssues: [StudioPlacementIssue]
    /// Measured on the engine's simplified display mesh (with a safety margin).
    var approximate = false
}

/// Values typed into the panel (already parsed; scale as factors).
struct StudioPlacementDraftValues: Equatable, Sendable {
    var offset: SIMD3<Double>
    /// Axes whose Position field was edited; others follow the pivot.
    var offsetEdited: [Bool]
    var rotation: SIMD3<Double>
    var scale: SIMD3<Double>
    /// "Translate (relative)" in Object coordinates, mm along the object's axes.
    var translate: SIMD3<Double>
}

enum StudioPlacementBedRule: Equatable, Sendable {
    /// GLCanvas3D::do_move: floating objects drop to the plate, sinking ones stay.
    case move
    /// do_rotate / do_scale: also drop when the object was on the plate before.
    case transform(wasMinZ: Double)
    /// do_flatten: always ends resting on the plate.
    case flatten
}

/// Why placement can't run for an object right now.
enum StudioPlacementBlock: Equatable, Sendable {
    /// The object's mesh hasn't been measured yet (or isn't loaded): without
    /// it the plate rules and checks can't be applied.
    case unmeasured
    /// The instance is mirrored and its exact transform isn't known: the
    /// engine's reported rotation and scale would distort it.
    case mirrored

    var message: String {
        switch self {
        case .unmeasured:
            return "Measuring the object… Placement waits for it so the plate rules can be checked."
        case .mirrored:
            return "This object is mirrored. The placement tools are off for it until the engine reports a mirrored object's exact transform, so they can't distort it. Mirror it back along the same axis to edit it here."
        }
    }
}

extension StudioInstance {
    /// The engine's exact world box of this instance (snapshot "bounds").
    var reportedPlacementBox: StudioPlacementBox? {
        guard let low = boundsMin, let high = boundsMax, low.count == 3, high.count == 3,
              (low + high).allSatisfy(\.isFinite) else { return nil }
        return StudioPlacementBox(min: SIMD3(low[0], low[1], low[2]), max: SIMD3(high[0], high[1], high[2]))
    }
}

/// Placement actions on one instance. Each returns the full target pose
/// (one engine transform = one undo step) or nil when there's nothing to do
/// or placement is blocked.
struct StudioPlacementContext: Sendable {
    var pose: StudioPlacementPose
    var geometry: StudioPlacementGeometry?
    var bed: StudioPlacementBed
    var extruders: Set<Int>
    /// The engine's exact world box of this instance at `pose`, when known
    /// (snapshot instance `bounds`). Corrects a simplified display mesh.
    var reportedBounds: StudioPlacementBox?
    /// Issues of the placement the user is looking at (set by `with(pose:)`).
    var referenceIssues: [StudioPlacementIssue]?

    init(pose: StudioPlacementPose, geometry: StudioPlacementGeometry?, bed: StudioPlacementBed, extruders: Set<Int> = [],
         reportedBounds: StudioPlacementBox? = nil) {
        self.pose = pose; self.geometry = geometry; self.bed = bed; self.extruders = extruders
        self.reportedBounds = reportedBounds
    }

    var blocked: StudioPlacementBlock? {
        guard let geometry else { return .unmeasured }
        if geometry.leftHanded == true && !pose.fromMatrix { return .mirrored }
        return nil
    }

    /// Only the offset differs, so the engine's exact bounds simply move.
    private func onlyMoves(_ target: StudioPlacementPose) -> Bool {
        target.mirror == pose.mirror && target.hasSameRotation(as: pose) &&
            (0..<3).allSatisfy { abs(target.scale[$0] - pose.scale[$0]) <= 1e-12 }
    }

    /// The target's world box: the engine's bounds moved along when only the
    /// offset changes and they're known, else measured from the mesh.
    private func measuredBox(for target: StudioPlacementPose) -> StudioPlacementBox? {
        if let reportedBounds, onlyMoves(target) {
            let shift = target.offset - pose.offset
            return StudioPlacementBox(min: reportedBounds.min + shift, max: reportedBounds.max + shift)
        }
        return geometry?.worldBox(for: target)
    }

    private func isEstimated(_ target: StudioPlacementPose) -> Bool {
        geometry?.sampled == true && !(reportedBounds != nil && onlyMoves(target))
    }

    /// Per-side safety margin as a fraction of the object's size when the
    /// display mesh is simplified: the gap to the engine's exact bounds when
    /// known, else 2 %.
    var samplingRatio: Double {
        guard let geometry, geometry.sampled else { return 0 }
        guard let reportedBounds, let measured = geometry.worldBox(for: pose), measured.size.max() > 0 else { return 0.02 }
        let gaps = [reportedBounds.min - measured.min, measured.max - reportedBounds.max].flatMap { [abs($0.x), abs($0.y), abs($0.z)] }
        return (gaps.max() ?? 0) / measured.size.max() + 0.005
    }

    /// The box the plate checks use: padded in X / Y and at the top when it
    /// is only estimated from a simplified mesh.
    func checkedBox(for target: StudioPlacementPose) -> StudioPlacementBox? {
        guard var box = measuredBox(for: target) else { return nil }
        guard isEstimated(target) else { return box }
        let pad = samplingRatio * box.size.max() + 0.1
        box.min.x -= pad; box.min.y -= pad
        box.max.x += pad; box.max.y += pad; box.max.z += pad
        return box
    }

    var box: StudioPlacementBox? { measuredBox(for: pose) }
    var issues: [StudioPlacementIssue] { checkedBox(for: pose).map { bed.issues(for: $0, extruders: extruders) } ?? [] }

    /// The same object at another pose (e.g. with typed values folded in).
    func with(pose target: StudioPlacementPose) -> StudioPlacementContext {
        var copy = self
        copy.referenceIssues = referenceIssues ?? issues
        copy.reportedBounds = onlyMoves(target) ? measuredBox(for: target) : nil
        copy.pose = target
        return copy
    }

    func plan(_ target: StudioPlacementPose) -> StudioPlacementPlan {
        let after = checkedBox(for: target).map { bed.issues(for: $0, extruders: extruders) } ?? []
        let before = Set(referenceIssues ?? issues)
        return StudioPlacementPlan(pose: target, issues: after, newIssues: after.filter { !before.contains($0) },
                                   approximate: isEstimated(target))
    }

    /// The instance with a new rotation / scale, keeping the world point
    /// `pivot` fixed (nil: rotate about the instance origin).
    func reposed(rotation: SIMD3<Double>, scale: SIMD3<Double>, pivot: SIMD3<Double>?) -> StudioPlacementPose {
        var next = pose
        next.rotation = rotation; next.scale = scale
        if let pivot { next.offset = pivot - next.linear * pose.local(pivot) }
        return next
    }

    /// Bambu's plate rules after an edit.
    func settled(_ target: StudioPlacementPose, rule: StudioPlacementBedRule) -> StudioPlacementPose {
        guard let box = measuredBox(for: target) else { return target }
        var result = target
        let minZ = box.min.z
        let drop: Bool
        switch rule {
        case .move: drop = minZ > StudioPlacementLimits.sinkingThreshold
        case .transform(let wasMinZ): drop = wasMinZ >= StudioPlacementLimits.sinkingThreshold || minZ > StudioPlacementLimits.sinkingThreshold
        case .flatten: drop = true
        }
        if drop {
            if abs(minZ) > StudioPlacementLimits.epsilon { result.offset.z -= minZ }
        } else if box.max.z < StudioPlacementLimits.minimumAboveBed {
            // Selection::ensure_not_below_bed
            result.offset.z += StudioPlacementLimits.minimumAboveBed - box.max.z
        }
        return result
    }

    private var linearRule: StudioPlacementBedRule { box.map { .transform(wasMinZ: $0.min.z) } ?? .move }

    // MARK: Move

    /// "Position" typed in World coordinates.
    func moved(to offset: SIMD3<Double>) -> StudioPlacementPlan? {
        guard blocked == nil else { return nil }
        var next = pose
        next.offset = offset
        return plan(settled(next, rule: .move))
    }

    /// "Drop to bed": the lowest point onto the plate (also lifts a sinking object).
    func droppedToBed() -> StudioPlacementPlan? {
        guard blocked == nil, let box, abs(box.min.z) > StudioPlacementLimits.epsilon else { return nil }
        var next = pose
        next.offset.z -= box.min.z
        return plan(next)
    }

    /// "Center" (Selection::center): the box centre onto the plate centre in X/Y.
    /// The bed is the object's plate, or the active plate for an object on
    /// none (Bambu greys Center out then; here it brings the object back).
    func centered() -> StudioPlacementPlan? {
        guard blocked == nil, let box else { return nil }
        let shift = bed.center - SIMD2(box.center.x, box.center.y)
        guard simd_length(shift) >= 0.005 else { return nil }
        var next = pose
        next.offset.x += shift.x; next.offset.y += shift.y
        return plan(settled(next, rule: .move))
    }

    // MARK: Rotate

    /// A quarter turn (or any step) about an axis of the chosen frame, around
    /// the object's centre, then Bambu's plate rule (GLCanvas3D::do_rotate).
    func rotated(axis: Int, degrees: Double, frame: StudioPlacementFrame) -> StudioPlacementPlan? {
        guard blocked == nil else { return nil }
        let turn = StudioPlacementMath.axisRotation(axis: axis, degrees: degrees)
        let current = pose.rotationMatrix
        let next = frame == .world ? turn * current : current * turn
        return plan(settled(reposed(rotation: StudioPlacementMath.eulerDegrees(next), scale: pose.scale,
                                    pivot: box?.center), rule: linearRule))
    }

    /// "Reset rotation" to zero (or back to the rotation when the panel opened):
    /// Transformation::reset_rotation keeps the offset, then do_rotate.
    func rotationReset(to degrees: SIMD3<Double> = .zero) -> StudioPlacementPlan? {
        guard blocked == nil else { return nil }
        let target = StudioPlacementPose(offset: pose.offset, rotation: degrees, scale: pose.scale)
        guard !pose.hasSameRotation(as: target) else { return nil }
        return plan(settled(reposed(rotation: degrees, scale: pose.scale, pivot: nil), rule: linearRule))
    }

    /// The selection bar's heading: a turn about world Z to `degrees` yaw.
    func yawed(to degrees: Double) -> StudioPlacementPlan? {
        let delta = degrees - StudioPlacementMath.yawDegrees(pose.rotationMatrix)
        guard abs(StudioPlacementMath.cleanDegrees(delta)) > 1e-6 else { return nil }
        return rotated(axis: 2, degrees: delta, frame: .world)
    }

    // MARK: Scale

    /// New scale factors around the object's centre (Selection::scale_and_translate), then do_scale.
    func scaled(to scale: SIMD3<Double>) -> StudioPlacementPlan? {
        guard blocked == nil else { return nil }
        guard (0..<3).allSatisfy({ scale[$0] > 0 && scale[$0] <= StudioPlacementLimits.maximumScaleFactor }) else { return nil }
        guard (0..<3).contains(where: { abs(scale[$0] - pose.scale[$0]) > 1e-12 }) else { return nil }
        return plan(settled(reposed(rotation: pose.rotation, scale: scale, pivot: box?.center), rule: linearRule))
    }

    func scaleReset() -> StudioPlacementPlan? { scaled(to: SIMD3(1, 1, 1)) }

    /// "Scale to print volume" (Selection::scale_to_fit_print_volume, rectangle):
    /// unscale, fit the largest uniform factor into the plate volume with a
    /// 0.01 mm margin on each X/Y side, centre on the plate and rest on it.
    /// On a simplified display mesh the object is treated as larger by the
    /// sampling margin, so its real surface still fits.
    func fittedToPlate() -> StudioPlacementPlan? {
        guard blocked == nil, let geometry, let currentBox = box else { return nil }
        let unscaled = reposed(rotation: pose.rotation, scale: SIMD3(1, 1, 1), pivot: currentBox.center)
        guard let base = geometry.worldBox(for: unscaled) else { return nil }
        let volume = bed.fitVolume(extruders: extruders)
        let ratio = samplingRatio
        let pad = ratio > 0 ? 0.1 : 0
        let size = SIMD3(base.size.x * (1 + 2 * ratio) + StudioPlacementLimits.fitMargin + 2 * pad,
                         base.size.y * (1 + 2 * ratio) + StudioPlacementLimits.fitMargin + 2 * pad,
                         base.size.z * (1 + ratio) + pad)
        guard size.x > 0, size.y > 0, size.z > 0 else { return nil }
        let room = volume.size
        let factor = min(room.x / size.x, room.y / size.y, room.z / size.z, StudioPlacementLimits.maximumScaleFactor)
        guard factor.isFinite, factor > 0 else { return nil }
        let pivot = base.center
        var next = unscaled
        next.scale = SIMD3(repeating: factor)
        next.offset = pivot - next.linear * unscaled.local(pivot)
        guard let scaledBox = geometry.worldBox(for: next) else { return nil }
        next.offset.x += volume.center.x - scaledBox.center.x
        next.offset.y += volume.center.y - scaledBox.center.y
        next.offset.z -= scaledBox.min.z
        guard simd_length(next.offset - pose.offset) > 1e-6 || simd_length(next.scale - pose.scale) > 1e-9 else { return nil }
        return plan(next)
    }

    // MARK: Lay on face

    /// Selection::flattening_rotate + do_rotate: the face's normal points down
    /// and the object rests on the plate. Turns about the object's centre so
    /// its footprint stays where it was (Bambu turns about the instance origin,
    /// which for imported models is the same centre).
    func laidOnFace(_ face: StudioPlacementFace) -> StudioPlacementPlan? {
        laidOnFace(worldNormal: face.worldNormal(pose))
    }

    /// Also the Triangular facet mode: any world normal picked on the canvas.
    func laidOnFace(worldNormal: SIMD3<Double>) -> StudioPlacementPlan? {
        guard blocked == nil else { return nil }
        let align = StudioPlacementMath.alignment(from: worldNormal, to: SIMD3(0, 0, -1))
        let rotation = StudioPlacementMath.eulerDegrees(align * pose.rotationMatrix)
        return plan(settled(reposed(rotation: rotation, scale: pose.scale, pivot: box?.center), rule: .flatten))
    }

    /// Index of the candidate the object currently rests on, if any.
    func restingFace(in faces: [StudioPlacementFace]) -> Int? {
        faces.firstIndex { simd_dot($0.worldNormal(pose), SIMD3(0, 0, -1)) > 1 - 1e-6 }
    }

    /// The candidate whose plane passes nearest a picked world point (for a
    /// future canvas pick in Convex hull mode).
    func face(nearest point: SIMD3<Double>, in faces: [StudioPlacementFace]) -> Int? {
        var best: Int?
        var bestScore = Double.infinity
        for (index, face) in faces.enumerated() {
            let normal = face.worldNormal(pose)
            let center = pose.world(face.centroid)
            let score = abs(simd_dot(normal, point - center)) + 1e-3 * simd_distance(point, center)
            if score < bestScore { bestScore = score; best = index }
        }
        return best
    }

    // MARK: Typed values (the panel's Apply)

    /// All typed values as one transform: rotation / scale change around the
    /// object's centre; edited Position axes are taken literally; then the
    /// plate rule (Z only lowers an object into the plate, as in Bambu).
    func applying(_ draft: StudioPlacementDraftValues) -> StudioPlacementPlan? {
        guard blocked == nil else { return nil }
        var target = pose
        target.rotation = draft.rotation; target.scale = draft.scale
        let linearChanged = !pose.hasSameRotation(as: target) ||
            (0..<3).contains { abs(draft.scale[$0] - pose.scale[$0]) > 1e-12 }
        var next = linearChanged ? reposed(rotation: draft.rotation, scale: draft.scale, pivot: box?.center) : target
        let shift = pose.rotationMatrix * draft.translate
        for axis in 0..<3 {
            let base = draft.offsetEdited.indices.contains(axis) && draft.offsetEdited[axis] ? draft.offset[axis] : next.offset[axis]
            next.offset[axis] = base + shift[axis]
        }
        return plan(settled(next, rule: linearChanged ? linearRule : .move))
    }
}

// MARK: - Text

enum StudioPlacementFormat {
    /// Bambu shows two decimals (`%.2f`); trailing zeros are dropped here.
    static func text(_ value: Double) -> String {
        let cleaned = abs(value) < 0.005 ? 0 : value
        return cleaned.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
    }

    static func number(_ text: String) -> Double? {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")),
              value.isFinite else { return nil }
        return value
    }
}

// MARK: - Clone placement (backlog §12 "Clone walks off the plate")

/// Where clones go: the free spots on the source's plate nearest to it, like
/// desktop's get_empty_cells, keeping Arrange's 6 mm gap. Footprints are the
/// engine's world XY bounds. When the plate is full, copies go to the right
/// of the source as before and the off-plate notice says so.
enum StudioClonePlacement {
    static let maximumCopies = 50
    static let spacing = 6.0

    struct Rect: Equatable {
        var minimum: SIMD2<Double>
        var maximum: SIMD2<Double>
        var size: SIMD2<Double> { maximum - minimum }
        func shifted(_ by: SIMD2<Double>) -> Rect { Rect(minimum: minimum + by, maximum: maximum + by) }
        // Distance between the nearest points of two XY footprints.
        func distanceSquared(to other: Rect) -> Double {
            let delta = simd_max(.zero, simd_max(other.minimum - maximum, minimum - other.maximum))
            return simd_length_squared(delta)
        }
        /// Closer than `gap` on both axes counts as touching.
        func overlaps(_ other: Rect, gap: Double) -> Bool {
            minimum.x < other.maximum.x + gap && other.minimum.x < maximum.x + gap &&
                minimum.y < other.maximum.y + gap && other.minimum.y < maximum.y + gap
        }
    }

    /// Shifts (mm, XY) for `copies` clones of `source` inside `plate`, avoiding `obstacles` and each other.
    /// `fitOnly` (desktop's Fill bed with copies) stops at the first copy
    /// that has no free spot instead of lining the rest up off the plate.
    static func translations(source: Rect, plate: Rect, obstacles: [Rect], copies: Int, spacing: Double = spacing,
                             fitOnly: Bool = false, radialClearance: Bool = false) -> [SIMD2<Double>] {
        let count = max(1, min(copies, maximumCopies))
        let size = source.size
        let fallbackStep = SIMD2(size.x + 10, 0)
        guard size.x.isFinite, size.y.isFinite, size.x >= 0, size.y >= 0 else {
            return fitOnly ? [] : (1...count).map { Double($0) * fallbackStep }
        }
        let free = plate.size - size
        var placed = obstacles + [source]
        var result: [SIMD2<Double>] = []
        var candidates: [SIMD2<Double>] = []
        if free.x >= 0, free.y >= 0 {
            // About 150 steps across the plate, never finer than 1 mm.
            let step = max(1, max(plate.size.x, plate.size.y) / 150)
            var y = plate.minimum.y
            while y <= plate.minimum.y + free.y + 1e-9 {
                var x = plate.minimum.x
                while x <= plate.minimum.x + free.x + 1e-9 { candidates.append(SIMD2(x, y) - source.minimum); x += step }
                y += step
            }
            // Nearest first; ties prefer the right, then the front, of the source.
            candidates.sort {
                let a = simd_length_squared($0), b = simd_length_squared($1)
                return a != b ? a < b : ($0.x != $1.x ? $0.x > $1.x : $0.y < $1.y)
            }
        }
        for index in 1...count {
            let spot = candidates.first { shift in
                let rect = source.shifted(shift)
                return !placed.contains {
                    radialClearance ? rect.distanceSquared(to: $0) < spacing * spacing : rect.overlaps($0, gap: spacing)
                }
            }
            if fitOnly && spot == nil { break }
            let shift = spot ?? (result.last.map { $0 + fallbackStep } ?? Double(index) * fallbackStep)
            result.append(shift)
            placed.append(source.shifted(shift))
        }
        return result
    }

    /// Desktop's Paste: a free spot on `plate` for each footprint (width,
    /// depth), nearest the plate's centre, clear of `obstacles` and of each
    /// other. A footprint with no room goes beside the plate, as Clone's do.
    /// Returns each footprint's centre.
    static func pasteCenters(sizes: [SIMD2<Double>], plate: Rect, obstacles: [Rect], spacing: Double = spacing) -> [SIMD2<Double>] {
        var placed = obstacles
        let middle = (plate.minimum + plate.maximum) / 2
        var beside = plate.maximum.x + 10
        var result: [SIMD2<Double>] = []
        for raw in sizes {
            let size = SIMD2(raw.x.isFinite ? max(raw.x, 0) : 0, raw.y.isFinite ? max(raw.y, 0) : 0)
            let half = size / 2
            var best: SIMD2<Double>?
            if size.x <= plate.size.x, size.y <= plate.size.y {
                // About 150 steps across the plate, never finer than 1 mm.
                let step = max(1, max(plate.size.x, plate.size.y) / 150)
                var candidates: [SIMD2<Double>] = []
                var y = plate.minimum.y + half.y
                while y <= plate.maximum.y - half.y + 1e-9 {
                    var x = plate.minimum.x + half.x
                    while x <= plate.maximum.x - half.x + 1e-9 { candidates.append(SIMD2(x, y)); x += step }
                    y += step
                }
                candidates.sort { simd_length_squared($0 - middle) < simd_length_squared($1 - middle) }
                best = candidates.first { center in
                    let rect = Rect(minimum: center - half, maximum: center + half)
                    return !placed.contains { rect.overlaps($0, gap: spacing) }
                }
            }
            let center = best ?? SIMD2(beside + half.x, middle.y)
            if best == nil { beside = center.x + half.x + 10 }
            result.append(center)
            placed.append(Rect(minimum: center - half, maximum: center + half))
        }
        return result
    }

    private static func rect(_ instance: StudioInstance) -> Rect? {
        guard let low = instance.boundsMin, let high = instance.boundsMax, low.count >= 2, high.count >= 2,
              low[0].isFinite, low[1].isFinite, high[0].isFinite, high[1].isFinite,
              low[0] <= high[0], low[1] <= high[1] else { return nil }
        return Rect(minimum: SIMD2(low[0], low[1]), maximum: SIMD2(high[0], high[1]))
    }

    static func sequentialTranslations(for selected: [StudioInstance], objects: [StudioObject],
                                       plate: StudioPlate, copies: Int) -> [SIMD2<Double>] {
        guard let gap = plate.sequentialCloneSpacing, gap.isFinite, gap > 0,
              plate.size.x > 0, plate.size.y > 0 else { return [] }
        let selectedBounds = selected.compactMap(rect)
        guard let first = selectedBounds.first, selectedBounds.count == selected.count else { return [] }
        let group = selectedBounds.dropFirst().reduce(first) {
            Rect(minimum: simd_min($0.minimum, $1.minimum), maximum: simd_max($0.maximum, $1.maximum))
        }
        let members = Set(plate.members.map(\.instanceID))
        let instances = objects.flatMap(\.instances).filter { members.contains($0.id) }
        let obstacles = instances.compactMap(rect)
        guard obstacles.count == members.count else { return [] }
        let bed = Rect(minimum: plate.origin, maximum: plate.origin + plate.size)
        return translations(source: group, plate: bed, obstacles: obstacles, copies: copies,
                            spacing: gap, fitOnly: true, radialClearance: true)
    }

    /// The same for a project object: its first instance, on that instance's plate.
    static func translations(for object: StudioObject, instance: StudioInstance, objects: [StudioObject],
                             plates: StudioPlateLayout, copies: Int, fitOnly: Bool = false) -> [SIMD2<Double>] {
        let plate = plates.plate(containing: object.id, instanceID: instance.id) ?? plates.activePlate
        if plate.effectivePrintSequence == "by object" {
            return sequentialTranslations(for: [instance], objects: objects, plate: plate, copies: copies)
        }
        let width = object.dimensions.first ?? 0
        guard let source = rect(instance), plate.size.x > 0, plate.size.y > 0 else {
            if fitOnly { return [] }
            let step = width.isFinite && width >= 0 ? width + 10 : 10
            return (1...max(1, min(copies, maximumCopies))).map { SIMD2(Double($0) * step, 0) }
        }
        let bed = Rect(minimum: plate.origin, maximum: plate.origin + plate.size)
        let obstacles = objects.flatMap { other in
            other.instances.compactMap { item in other.id == object.id && item.id == instance.id ? nil : rect(item) }
        }
        return translations(source: source, plate: bed, obstacles: obstacles, copies: copies, fitOnly: fitOnly)
    }
}
