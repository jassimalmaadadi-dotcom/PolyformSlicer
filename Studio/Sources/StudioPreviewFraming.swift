import UIKit
import simd

/// A keyboard move request is resolved against the renderer's exact layer
/// segment count, including when a SwiftUI toolbar currently owns focus.
struct StudioPreviewMoveCommand: Identifiable {
    let id = UUID()
    let delta: Int
}

/// Geometry rules shared by Preview fitting and its projection. Coordinates are
/// plate-local toolpath coordinates, independent of Prepare's selected mesh.
enum StudioPreviewFraming {
    struct Bounds: Equatable {
        var minimum: SIMD3<Float>
        var maximum: SIMD3<Float>
        var center: SIMD3<Float> { minimum / 2 + maximum / 2 }
        var radius: Float { simd_length(maximum - minimum) / 2 }
    }

    struct Fit {
        let target: SIMD3<Float>
        let radius: Float
        let distance: Float
    }

    /// Ignore travel and startup/custom paths when real printed geometry exists.
    /// Support and prime tower remain part of the print. Custom-only imported
    /// G-code can still be fitted. Include bead width and its downward height.
    static func printedBounds(in preview: SlicePreview?) -> Bounds? {
        guard let preview else { return nil }
        if let bounds = preview.printedBounds { return Bounds(minimum: bounds.minimum, maximum: bounds.maximum) }
        guard let segments = preview.segments else { return nil }
        var ordinary: Bounds?, all: Bounds?
        func include(_ minimum: SIMD3<Float>, _ maximum: SIMD3<Float>, in bounds: inout Bounds?) {
            if let previous = bounds {
                bounds = Bounds(minimum: simd_min(previous.minimum, minimum), maximum: simd_max(previous.maximum, maximum))
            } else { bounds = Bounds(minimum: minimum, maximum: maximum) }
        }
        for row in segments {
            guard row.count >= 12, row.prefix(12).allSatisfy(\.isFinite), row[9] == 10,
                  row[10] > 0, row[11] > 0 else { continue }
            let start = SIMD3<Float>(Float(row[0]), Float(row[1]), Float(row[2]))
            let end = SIMD3<Float>(Float(row[3]), Float(row[4]), Float(row[5]))
            let width = Float(row[10]), height = Float(row[11])
            guard [start.x, start.y, start.z, end.x, end.y, end.z, width, height].allSatisfy(\.isFinite),
                  simd_length_squared(end - start) > 0.00000001 else { continue }
            let minimum = simd_min(start, end) - SIMD3(width / 2, width / 2, height)
            let maximum = simd_max(start, end) + SIMD3(width / 2, width / 2, 0)
            guard [minimum.x, minimum.y, minimum.z, maximum.x, maximum.y, maximum.z].allSatisfy(\.isFinite) else { continue }
            include(minimum, maximum, in: &all)
            if row[8] != 19 { include(minimum, maximum, in: &ordinary) }
        }
        return ordinary ?? all
    }

    /// Invalid values cannot invert the remaining canvas. When chrome exceeds
    /// its extent, preserve its relative placement with a one-point free area.
    static func freeRect(size: CGSize, insets: UIEdgeInsets) -> CGRect {
        func extent(_ value: CGFloat) -> CGFloat { value.isFinite && value > 0 ? value : 1 }
        func pair(_ first: CGFloat, _ second: CGFloat, extent: CGFloat) -> (CGFloat, CGFloat) {
            let a = first.isFinite ? min(max(first, 0), extent) : 0
            let b = second.isFinite ? min(max(second, 0), extent) : 0
            let allowed = max(extent - 1, 0)
            let scale = a + b > allowed && a + b > 0 ? allowed / (a + b) : 1
            return (a * scale, b * scale)
        }
        let width = extent(size.width), height = extent(size.height)
        let (left, right) = pair(insets.left, insets.right, extent: width)
        let (top, bottom) = pair(insets.top, insets.bottom, extent: height)
        return CGRect(x: left, y: top, width: max(1, width - left - right), height: max(1, height - top - bottom))
    }

    static func fit(bounds: Bounds, size: CGSize, insets: UIEdgeInsets, fieldOfView: Float,
                    aspect: Float? = nil, yaw: Float? = nil, pitch: Float? = nil) -> Fit? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              fieldOfView.isFinite, fieldOfView > 0, fieldOfView < .pi,
              [bounds.minimum.x, bounds.minimum.y, bounds.minimum.z,
               bounds.maximum.x, bounds.maximum.y, bounds.maximum.z].allSatisfy(\.isFinite),
              bounds.minimum.x <= bounds.maximum.x, bounds.minimum.y <= bounds.maximum.y,
              bounds.minimum.z <= bounds.maximum.z else { return nil }
        let free = freeRect(size: size, insets: insets)
        let ratio = aspect ?? Float(size.width / size.height)
        guard ratio.isFinite, ratio > 0 else { return nil }
        let tangent = tan(fieldOfView / 2)
        let vertical = atan(tangent * Float(free.height / size.height))
        let horizontal = atan(tangent * ratio * Float(free.width / size.width))
        let radius = max(bounds.radius, 0.5)
        var distance = radius / sin(min(vertical, horizontal)) * 1.08
        if let yaw, let pitch {
            guard yaw.isFinite, pitch.isFinite else { return nil }
            // A sphere wastes most of the canvas for a flat or long part. Fit
            // its eight projected corners at the actual orbit instead. This
            // retains every toolpath and reserves 12% for breathing room.
            let towardEye = SIMD3<Float>(cos(yaw) * cos(pitch), sin(yaw) * cos(pitch), sin(pitch))
            let right = SIMD3<Float>(-sin(yaw), cos(yaw), 0)
            let up = simd_cross(towardEye, right)
            let verticalLimit = tan(vertical) * 0.88
            let horizontalLimit = tan(horizontal) * 0.88
            var projectedDistance: Float = 2
            var nearestDepth: Float = 0
            for x in [bounds.minimum.x, bounds.maximum.x] {
                for y in [bounds.minimum.y, bounds.maximum.y] {
                    for z in [bounds.minimum.z, bounds.maximum.z] {
                        let corner = SIMD3(x, y, z) - bounds.center
                        let depth = simd_dot(corner, towardEye)
                        nearestDepth = max(nearestDepth, depth)
                        projectedDistance = max(projectedDistance, max(
                            depth + abs(simd_dot(corner, right)) / horizontalLimit,
                            depth + abs(simd_dot(corner, up)) / verticalLimit))
                    }
                }
            }
            // Match cameraMatrices' distance-dependent near plane, including
            // a very long part viewed end-on.
            distance = max(projectedDistance, (nearestDepth + 0.1) / 0.999)
        }
        guard distance.isFinite, radius.isFinite else { return nil }
        return Fit(target: bounds.center, radius: radius, distance: distance)
    }

    /// Metal's clip.w is -view.z, so column 2 carries the negative desired
    /// screen offset. The same projection is used for drawing and inverse rays.
    static func projectionOffset(size: CGSize, insets: UIEdgeInsets) -> SIMD2<Float> {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return .zero }
        let free = freeRect(size: size, insets: insets)
        return SIMD2(-Float(2 * free.midX / size.width - 1), -Float(1 - 2 * free.midY / size.height))
    }

    /// Step the count actually drawn, using the renderer's rounded fraction.
    /// The last move returns nil, the existing whole-layer representation.
    static func steppedMoveFraction(_ fraction: Double?, by delta: Int, moves: Int) -> Double? {
        guard moves > 0 else { return nil }
        let normalized = fraction.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil } ?? 1
        let current = Int((Double(moves) * normalized).rounded())
        let next: Int
        if delta > 0 { next = current + min(delta, moves - current) }
        else { next = current + max(delta, -current) }
        return next >= moves ? nil : Double(next) / Double(moves)
    }
}
