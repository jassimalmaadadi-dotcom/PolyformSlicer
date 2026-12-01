import Foundation

/// A transient moving-view approximation. Every retained record is byte-for-
/// byte native GPU data; source indices preserve layer/move selection. The
/// resting renderer always uses the complete verified source.
struct StudioPreviewMovingOverview: Sendable {
    static let segmentBudget = 20 * 1024 * 1024
    static let markerBudget = 4 * 1024 * 1024
    static let chunkBudget = 24 * 1024 * 1024
    enum Failure: Error { case invalidInput }
    struct Records: Sendable {
        let bytes: Data
        let sourceIndices: [Int]
        /// Effective source move for markers, including desktop's tool-change
        /// boundary adjustment. Empty for segment records.
        let markerOrders: [UInt64]
        let stride: Int
        var count: Int { sourceIndices.count }
        func range(_ source: Range<Int>) -> Range<Int> {
            func lower(_ target: Int) -> Int {
                var low = 0, high = sourceIndices.count
                while low < high { let mid = (low + high) / 2; if sourceIndices[mid] < target { low = mid + 1 } else { high = mid } }
                return low
            }
            return lower(source.lowerBound)..<lower(source.upperBound)
        }
        func through(_ cutoff: UInt64, in range: Range<Int>) -> Range<Int> {
            guard markerOrders.count == sourceIndices.count else { return range.lowerBound..<range.lowerBound }
            var low = range.lowerBound, high = range.upperBound
            while low < high { let mid = (low + high) / 2; if markerOrders[mid] <= cutoff { low = mid + 1 } else { high = mid } }
            return range.lowerBound..<low
        }
    }
    let segments: Records
    let markers: Records
    var bytes: Int { segments.bytes.count + markers.bytes.count }

    /// First and last records of every nonempty layer survive, then evenly
    /// spaced native records fill the remaining bounded budget. No per-frame
    /// scan or hash is necessary to choose a smaller visible range.
    struct Builder {
        let step: Int, capacity: Int, stride: Int
        private var bytes = Data(), indices: [Int] = [], orders: [UInt64] = []
        init(layers: [Range<Int>], stride: Int, budget: Int) throws {
            guard stride == 96 || stride == 32, budget >= 0 else { throw Failure.invalidInput }
            capacity = budget / stride; self.stride = stride
            let nonempty = layers.filter { !$0.isEmpty }.count
            var total = 0
            for layer in layers {
                guard layer.lowerBound >= 0, layer.count <= 6_000_000_000 - total else { throw Failure.invalidInput }
                total += layer.count
            }
            guard total <= 6_000_000_000,
                  capacity >= 2 * nonempty || total <= capacity else { throw Failure.invalidInput }
            let available = max(1, capacity - 2 * nonempty)
            step = total <= capacity ? 1 : max(1, (total + available - 1) / available)
            bytes.reserveCapacity(min(total, capacity) * stride); indices.reserveCapacity(min(total, capacity))
            if stride == 32 { orders.reserveCapacity(min(total, capacity)) }
        }
        mutating func append(gpu: Data, mapping: Data?, chunk: Range<Int>, layer: Range<Int>) throws {
            guard chunk.lowerBound >= layer.lowerBound, chunk.upperBound <= layer.upperBound,
                  gpu.count == chunk.count * stride,
                  stride != 32 || mapping?.count == chunk.count * 32 else { throw Failure.invalidInput }
            func ceiling(_ value: Int) -> Int { (value + step - 1) / step }
            var selected: [Int] = []
            var source = layer.lowerBound + ceiling(chunk.lowerBound - layer.lowerBound) * step
            while source < chunk.upperBound { selected.append(source); source += step }
            if let last = layer.last, chunk.contains(last), selected.last != last { selected.append(last) }
            guard selected.count <= capacity - indices.count else { throw Failure.invalidInput }
            for original in selected {
                guard indices.last.map({ $0 < original }) ?? true else { throw Failure.invalidInput }
                let offset = (original - chunk.lowerBound) * stride
                bytes.append(gpu[offset..<(offset + stride)]); indices.append(original)
                if stride == 32, let mapping {
                    let raw = mapping.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self)) }
                    let type = gpu.withUnsafeBytes { Float(bitPattern: UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self))) }
                    orders.append(type == 3 && raw > 0 ? raw - 1 : raw)
                }
            }
        }
        func finish() -> Records { Records(bytes: bytes, sourceIndices: indices, markerOrders: orders, stride: stride) }
    }
}
