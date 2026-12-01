import UIKit
import simd

/// Explicit document actions request framing; edits never infer it from object IDs.
struct StudioPrepareFramingRequest: Equatable {
    var id = UUID()
    let objectIDs: Set<String>
    let includesPlate: Bool
    init(objectIDs: Set<String>, includesPlate: Bool = false) {
        self.objectIDs = objectIDs; self.includesPlate = includesPlate
    }
}

/// Prepare-only camera and handle geometry. Preview keeps its own framing rules.
enum StudioPrepareFraming {
    static let handleHitSize: CGFloat = 44
    static let handleVisualSize: CGFloat = 28

    struct Fit {
        let target: SIMD3<Float>
        let radius: Float
        let distance: Float
        let projectionOffset: SIMD2<Float>
    }

    /// Fit the projected corners, accounting for perspective and the current orbit.
    /// The model occupies at most 46% of free height and 72% of free width,
    /// leaving space for the handles and retaining context around small parts.
    static func fit(minimum: SIMD3<Float>, maximum: SIMD3<Float>, size: CGSize,
                    insets: UIEdgeInsets, fieldOfView: Float, yaw: Float, pitch: Float,
                    aspect: Float? = nil) -> Fit? {
        guard [minimum.x, minimum.y, minimum.z, maximum.x, maximum.y, maximum.z,
               fieldOfView, yaw, pitch].allSatisfy(\.isFinite),
              minimum.x <= maximum.x, minimum.y <= maximum.y, minimum.z <= maximum.z,
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              fieldOfView > 0, fieldOfView < .pi else { return nil }
        let ratio = aspect ?? Float(size.width / size.height)
        guard ratio.isFinite, ratio > 0 else { return nil }
        let free = StudioPreviewFraming.freeRect(size: size, insets: insets)
        let target = minimum / 2 + maximum / 2
        let radius = max(simd_length(maximum - minimum) / 2, 0.5)
        let towardEye = SIMD3<Float>(cos(yaw) * cos(pitch), sin(yaw) * cos(pitch), sin(pitch))
        let right = SIMD3<Float>(-sin(yaw), cos(yaw), 0)
        let up = simd_cross(towardEye, right)
        let vertical = tan(fieldOfView / 2) * Float(free.height / size.height) * 0.46
        let horizontal = tan(fieldOfView / 2) * ratio * Float(free.width / size.width) * 0.72
        var distance = max(radius + 0.1, 2)
        for x in [minimum.x, maximum.x] {
            for y in [minimum.y, maximum.y] {
                for z in [minimum.z, maximum.z] {
                    let corner = SIMD3(x, y, z) - target
                    let depth = simd_dot(corner, towardEye)
                    distance = max(distance, max(depth + abs(simd_dot(corner, right)) / horizontal,
                                       depth + abs(simd_dot(corner, up)) / vertical))
                }
            }
        }
        guard radius.isFinite, distance.isFinite else { return nil }
        return Fit(target: target, radius: radius, distance: distance,
                   projectionOffset: StudioPreviewFraming.projectionOffset(size: size, insets: insets))
    }

    struct Handles {
        let resize: CGPoint?
        let rotate: CGPoint?
    }

    static func hitRect(center: CGPoint) -> CGRect {
        CGRect(x: center.x - handleHitSize / 2, y: center.y - handleHitSize / 2,
               width: handleHitSize, height: handleHitSize)
    }

    /// Anchor to a projected box corner on the silhouette, then step outward.
    /// A screen bounding-box corner can be far from an angled model's outline.
    /// Clamping only helps at a nearby canvas edge; distant anchors stay hidden.
    static func handles(objectRect: CGRect, projectedCorners: [CGPoint]? = nil,
                        size: CGSize, insets: UIEdgeInsets) -> Handles {
        let free = StudioPreviewFraming.freeRect(size: size, insets: insets)
        guard [objectRect.minX, objectRect.minY, objectRect.width, objectRect.height].allSatisfy(\.isFinite),
              objectRect.width >= 0, objectRect.height >= 0,
              objectRect.intersects(free), free.width >= handleHitSize, free.height >= handleHitSize else {
            return Handles(resize: nil, rotate: nil)
        }
        let points = projectedCorners ?? [CGPoint(x: objectRect.minX, y: objectRect.minY),
            CGPoint(x: objectRect.maxX, y: objectRect.minY), CGPoint(x: objectRect.minX, y: objectRect.maxY),
            CGPoint(x: objectRect.maxX, y: objectRect.maxY)]
        guard !points.isEmpty, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            return Handles(resize: nil, rotate: nil)
        }
        let allowed = free.insetBy(dx: handleHitSize / 2, dy: handleHitSize / 2)
        let gap = handleHitSize / 2 + 6
        let right = points.filter { abs($0.x - objectRect.maxX) < 0.5 }.sorted { $0.y < $1.y }
        let left = points.filter { abs($0.x - objectRect.minX) < 0.5 }.sorted { $0.y < $1.y }
        let top = points.filter { abs($0.y - objectRect.minY) < 0.5 }.sorted { $0.x > $1.x }
        let bottom = points.filter { abs($0.y - objectRect.maxY) < 0.5 }.sorted { $0.x > $1.x }
        typealias Candidate = (anchor: CGPoint, center: CGPoint)
        let rightCandidates: [Candidate] = right.map { ($0, CGPoint(x: $0.x + gap, y: $0.y)) }
        let leftCandidates: [Candidate] = left.map { ($0, CGPoint(x: $0.x - gap, y: $0.y)) }
        let topCandidates: [Candidate] = top.map { ($0, CGPoint(x: $0.x, y: $0.y - gap)) }
        let bottomCandidates: [Candidate] = bottom.map { ($0, CGPoint(x: $0.x, y: $0.y + gap)) }
        func choose(_ candidates: [Candidate], avoiding other: CGPoint? = nil) -> CGPoint? {
            for candidate in candidates {
                let point = candidate.center
                let center = CGPoint(x: min(max(point.x, allowed.minX), allowed.maxX),
                                     y: min(max(point.y, allowed.minY), allowed.maxY))
                let hit = hitRect(center: center)
                guard hypot(center.x - candidate.anchor.x, center.y - candidate.anchor.y) <= gap + handleHitSize / 2,
                      !hit.intersects(objectRect.insetBy(dx: -4, dy: -4)) else { continue }
                if let other, hit.intersects(hitRect(center: other).insetBy(dx: -4, dy: -4)) { continue }
                return center
            }
            return nil
        }
        let resize = choose(rightCandidates + topCandidates + leftCandidates + bottomCandidates)
        return Handles(resize: resize,
                       rotate: choose(bottomCandidates + leftCandidates + topCandidates + rightCandidates, avoiding: resize))
    }
}


/// Authoritative placement inputs captured at the start of a rotation gesture.
struct StudioViewportRotationTarget {
    let objectID: String
    let instanceID: String
    let context: StudioPlacementContext
    var key: String { objectID + "\u{1}" + instanceID }
}

struct StudioViewportRotationPlan {
    let target: StudioViewportRotationTarget
    let plan: StudioPlacementPlan
    var transform: StudioViewportTransform {
        StudioViewportTransform(objectID: target.objectID, instanceID: target.instanceID,
                                offset: plan.pose.offsetArray, rotation: plan.pose.rotationArray, scale: plan.pose.scaleArray)
    }
    var delta: simd_float4x4 { StudioPrepareRotation.delta(from: target.context.pose, to: plan.pose) }
}

/// Captured before a drag. Revision alone is insufficient when selection changes
/// without a document edit; full poses and mesh identities protect the source too.
struct StudioViewportRotationSource: Equatable {
    let revision: UInt64
    let selectedObjectIDs: Set<String>
    let primaryObjectID: String?
    let poses: [String: StudioPlacementPose]
    let meshIDs: Set<String>
}

struct StudioViewportRotationCommit {
    let source: StudioViewportRotationSource
    let transforms: [StudioViewportTransform]
}

/// One shared calculation for ring previews and committed single/group turns.
/// Euler components are presentation values, never increments about world axes.
enum StudioPrepareRotation {
    static func bounds(_ targets: [StudioViewportRotationTarget]) -> StudioPlacementBox? {
        let boxes = targets.compactMap { $0.context.box }
        guard boxes.count == targets.count, !boxes.isEmpty else { return nil }
        return StudioPlacementBox.enclosing(boxes.flatMap { [$0.min, $0.max] })
    }

    static func plans(_ targets: [StudioViewportRotationTarget], axis: Int, degrees: Double) -> [StudioViewportRotationPlan]? {
        guard (0..<3).contains(axis), degrees.isFinite, !targets.isEmpty,
              targets.allSatisfy({ $0.context.blocked == nil }), let before = bounds(targets) else { return nil }
        if abs(degrees.truncatingRemainder(dividingBy: 360)) < 1e-9 {
            return targets.map { StudioViewportRotationPlan(target: $0, plan: $0.context.plan($0.context.pose)) }
        }
        if targets.count == 1 {
            guard let plan = targets[0].context.rotated(axis: axis, degrees: degrees, frame: .world) else { return nil }
            return [StudioViewportRotationPlan(target: targets[0], plan: plan)]
        }
        let turn = StudioPlacementMath.axisRotation(axis: axis, degrees: degrees)
        var poses = targets.map { target -> StudioPlacementPose in
            var pose = target.context.pose
            pose.offset = before.center + turn * (pose.offset - before.center)
            pose.rotation = StudioPlacementMath.eulerDegrees(turn * pose.rotationMatrix)
            return pose
        }
        let boxes = zip(targets, poses).compactMap { target, pose in target.context.geometry?.worldBox(for: pose) }
        guard boxes.count == poses.count, let after = StudioPlacementBox.enclosing(boxes.flatMap({ [$0.min, $0.max] })) else { return nil }
        // A group is rigid: settle its union once, preserving relative heights.
        let shift: Double
        if before.min.z >= StudioPlacementLimits.sinkingThreshold || after.min.z > StudioPlacementLimits.sinkingThreshold {
            shift = -after.min.z
        } else {
            shift = max(0, StudioPlacementLimits.minimumAboveBed - after.max.z)
        }
        for index in poses.indices { poses[index].offset.z += shift }
        return zip(targets, poses).map { target, pose in StudioViewportRotationPlan(target: target, plan: target.context.plan(pose)) }
    }

    static func affine(_ pose: StudioPlacementPose) -> simd_double4x4 {
        let m = pose.linear
        return simd_double4x4(columns: (SIMD4(m.columns.0, 0), SIMD4(m.columns.1, 0),
                                       SIMD4(m.columns.2, 0), SIMD4(pose.offset, 1)))
    }
    static func delta(from start: StudioPlacementPose, to target: StudioPlacementPose) -> simd_float4x4 {
        let m = affine(target) * simd_inverse(affine(start))
        return simd_float4x4(columns: (SIMD4<Float>(m.columns.0), SIMD4<Float>(m.columns.1),
                                      SIMD4<Float>(m.columns.2), SIMD4<Float>(m.columns.3)))
    }
    static func normalMatrix(_ delta: simd_float4x4) -> simd_float3x3 {
        let linear = simd_float3x3(columns: (SIMD3(delta.columns.0.x, delta.columns.0.y, delta.columns.0.z),
                                           SIMD3(delta.columns.1.x, delta.columns.1.y, delta.columns.1.z),
                                           SIMD3(delta.columns.2.x, delta.columns.2.y, delta.columns.2.z)))
        return simd_inverse(linear).transpose
    }
    static func ringPoint(axis: Int, angle: Float, center: SIMD3<Float>, radius: Float) -> SIMD3<Float> {
        let c = cos(angle) * radius, s = sin(angle) * radius
        switch axis {
        case 0: return center + SIMD3(0, c, s)
        case 1: return center + SIMD3(s, 0, c)
        default: return center + SIMD3(c, s, 0)
        }
    }
    static func angle(axis: Int, point: SIMD3<Float>, center: SIMD3<Float>) -> Float {
        let p = point - center
        switch axis {
        case 0: return atan2(p.z, p.y)
        case 1: return atan2(p.x, p.z)
        default: return atan2(p.y, p.x)
        }
    }
    static func angularStep(from: Float, to: Float) -> Float {
        atan2(sin(to - from), cos(to - from))
    }
}
