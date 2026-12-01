import Foundation
import simd

/// Desktop's Align/Distribute menu (GUI_Factories append_menu_item_align_distribute,
/// GLGizmoAlignment) for several objects on the plate: each object's box moves
/// in X or Y only. Z is left out: objects rest on the plate.
enum StudioAlignment: String, CaseIterable, Identifiable, Sendable {
    case distributeX, distributeY, left, centerX, right, front, centerY, back

    var id: String { rawValue }

    /// Desktop's words.
    var title: String {
        switch self {
        case .distributeX: return "Distribute left-right"
        case .distributeY: return "Distribute front-back"
        case .left: return "Align left"
        case .centerX: return "Align left-right center"
        case .right: return "Align right"
        case .front: return "Align front"
        case .centerY: return "Align front-back center"
        case .back: return "Align back"
        }
    }

    var symbol: String {
        switch self {
        case .distributeX: return "distribute.horizontal.center"
        case .distributeY: return "distribute.vertical.center"
        case .left: return "align.horizontal.left"
        case .centerX: return "align.horizontal.center"
        case .right: return "align.horizontal.right"
        // The front (−Y) is at the bottom of the default view.
        case .front: return "align.vertical.bottom"
        case .centerY: return "align.vertical.center"
        case .back: return "align.vertical.top"
        }
    }

    var isDistribute: Bool { self == .distributeX || self == .distributeY }

    /// Desktop's can_distribute: three objects at least; aligning needs two.
    func applies(toCount count: Int) -> Bool { count >= (isDistribute ? 3 : 2) }

    /// An instance's footprint on the plate (world mm).
    static func box(of instance: StudioInstance) -> (min: SIMD2<Double>, max: SIMD2<Double>)? {
        guard let low = instance.boundsMin, let high = instance.boundsMax, low.count >= 2, high.count >= 2 else { return nil }
        return (SIMD2(low[0], low[1]), SIMD2(high[0], high[1]))
    }

    /// How far each box moves, in order; nil when it doesn't apply.
    func offsets(_ boxes: [(min: SIMD2<Double>, max: SIMD2<Double>)]) -> [SIMD2<Double>]? {
        guard applies(toCount: boxes.count) else { return nil }
        let axis = self == .left || self == .centerX || self == .right || self == .distributeX ? 0 : 1
        func move(_ value: Double) -> SIMD2<Double> { axis == 0 ? SIMD2(value, 0) : SIMD2(0, value) }
        let lows = boxes.map { $0.min[axis] }, highs = boxes.map { $0.max[axis] }
        let centers = boxes.map { ($0.min[axis] + $0.max[axis]) / 2 }
        switch self {
        case .left, .front:
            let reference = lows.min()!
            return lows.map { move(reference - $0) }
        case .right, .back:
            let reference = highs.max()!
            return highs.map { move(reference - $0) }
        case .centerX, .centerY:
            // The middle of all of them together.
            let reference = (lows.min()! + highs.max()!) / 2
            return centers.map { move(reference - $0) }
        case .distributeX, .distributeY:
            // The outer two stay; the others' centres are spaced evenly between.
            let order = centers.indices.sorted { centers[$0] < centers[$1] }
            let first = centers[order.first!], last = centers[order.last!]
            var result = [SIMD2<Double>](repeating: .zero, count: boxes.count)
            for (rank, index) in order.enumerated() where rank > 0 && rank < order.count - 1 {
                result[index] = move(first + (last - first) * Double(rank) / Double(order.count - 1) - centers[index])
            }
            return result
        }
    }

    /// Desktop's Center: how far the boxes move together so their middle is `target`.
    static func centering(_ boxes: [(min: SIMD2<Double>, max: SIMD2<Double>)], on target: SIMD2<Double>) -> SIMD2<Double> {
        guard let first = boxes.first else { return .zero }
        let low = boxes.dropFirst().reduce(first.min) { simd_min($0, $1.min) }
        let high = boxes.dropFirst().reduce(first.max) { simd_max($0, $1.max) }
        return target - (low + high) / 2
    }
}
