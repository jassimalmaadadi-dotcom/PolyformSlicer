import Foundation
import Metal
import simd

/// Buried beads: never visible from outside the print while the layers below
/// and above them are drawn.
///
/// A bead is buried when, in plan view, other beads of its layer cover a band
/// just beyond both of its sides and both of its ends, and beads of the layers
/// below and above cover its whole footprint. Neighbouring lines overlap at
/// mid-height and stacked layers touch, so such a bead is enclosed by other
/// solid beads (only sub-pixel cavities between their octagons remain, and
/// they are walled by the same beads). Moving frames skip buried beads in the
/// occlusion test (StudioPreviewOcclusion); resting frames draw every bead.
enum StudioPreviewBuried {
    /// Plan-view margin beyond a bead's half width that its neighbours must cover.
    static let sideMargin: Float = 0.3
    /// A point counts as covered only this far inside a bead's half width (mm).
    static let inset: Float = 0.01

    /// The resident segments (shared memory, read only) and the flags to fill.
    final class Job: @unchecked Sendable {
        let segments: MTLBuffer, flags: MTLBuffer
        private let lock = NSLock()
        private var stopped = false
        init(segments: MTLBuffer, flags: MTLBuffer) { self.segments = segments; self.flags = flags }
        func cancel() { lock.lock(); stopped = true; lock.unlock() }
        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        /// False when cancelled (the flags are then incomplete).
        func run(layers: [Range<Int>]) -> Bool {
            let count = min(segments.length / 96, flags.length)
            StudioPreviewBuried.classify(job: self, count: count, layers: layers)
            return !cancelled
        }
    }
    /// Independent completion ownership survives a memory-warning cache drop.
    final class Work: @unchecked Sendable {
        let id = UUID()
        private let lock = NSLock()
        private var job: Job?
        private var ended = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        init(_ job: Job) { self.job = job }
        func cancel() { lock.lock(); let kept = job; lock.unlock(); kept?.cancel() }
        func run(layers: [Range<Int>]) -> Bool {
            lock.lock(); let kept = job; lock.unlock()
            return kept?.run(layers: layers) ?? false
        }
        var flags: MTLBuffer? { lock.lock(); defer { lock.unlock() }; return job?.flags }
        func complete() {
            lock.lock(); job = nil; ended = true; let ready = waiters; waiters = []; lock.unlock()
            ready.forEach { $0.resume() }
        }
        func wait() async {
            await withCheckedContinuation { done in
                lock.lock()
                if ended { lock.unlock(); done.resume() }
                else { waiters.append(done); lock.unlock() }
            }
        }
    }
    /// Only beads with finite ends and a positive finite width take part.
    static func usable(_ segments: UnsafePointer<Float>, _ i: Int) -> Bool {
        let w = segments[i * 24 + 16]
        return segments[i * 24 + 18] >= 0.5 && w.isFinite && w > 0 && w < 100 &&
            [0, 1, 2, 4, 5, 6].allSatisfy { segments[i * 24 + $0].isFinite && abs(segments[i * 24 + $0]) < 1_000_000 }
    }

    /// One layer's extrusions in a uniform plan-view grid.
    private struct Grid {
        let origin: SIMD2<Float>, cell: Float, columns: Int, rows: Int
        let starts: [Int32], members: [Int32]
        init?(_ segments: UnsafePointer<Float>, _ range: Range<Int>, cell: Float = 1) {
            var lo = SIMD2<Float>(repeating: .infinity), hi = -lo
            for i in range where StudioPreviewBuried.usable(segments, i) {
                let a = SIMD2(segments[i * 24], segments[i * 24 + 1]), b = SIMD2(segments[i * 24 + 4], segments[i * 24 + 5])
                lo = simd_min(lo, simd_min(a, b)); hi = simd_max(hi, simd_max(a, b))
            }
            guard lo.x <= hi.x, lo.y <= hi.y else { return nil }
            origin = lo - 2; self.cell = cell
            let spanX = Double((hi.x - origin.x + 2) / cell).rounded(.up) + 1, spanY = Double((hi.y - origin.y + 2) / cell).rounded(.up) + 1
            guard spanX.isFinite, spanY.isFinite, spanX * spanY < 20_000_000 else { return nil }
            columns = Int(spanX); rows = Int(spanY)
            // Each extrusion is listed in the cells its footprint touches: walked
            // in half-cell steps, each step adding the cells of its footprint square.
            let columns = columns, rows = rows, origin = origin, cell = cell
            func cells(_ i: Int) -> [Int] {
                let a = SIMD2(segments[i * 24], segments[i * 24 + 1]), b = SIMD2(segments[i * 24 + 4], segments[i * 24 + 5])
                let r = segments[i * 24 + 16] * 0.5, steps = max(1, Int((simd_length(b - a) / (cell * 0.5)).rounded(.up)))
                var found: [Int] = []
                for step in 0...steps {
                    let q = a + (b - a) * (Float(step) / Float(steps))
                    let l = simd_clamp((q - r - origin) / cell, SIMD2(repeating: 0), SIMD2(Float(columns - 1), Float(rows - 1)))
                    let h = simd_clamp((q + r - origin) / cell, l, SIMD2(Float(columns - 1), Float(rows - 1)))
                    for y in Int(l.y)...Int(h.y) {
                        for x in Int(l.x)...Int(h.x) where !found.contains(y * columns + x) { found.append(y * columns + x) }
                    }
                }
                return found
            }
            var counts = [Int32](repeating: 0, count: columns * rows + 1)
            for i in range where StudioPreviewBuried.usable(segments, i) { for c in cells(i) { counts[c + 1] += 1 } }
            for k in 1..<counts.count { counts[k] += counts[k - 1] }
            var fill = counts, members = [Int32](repeating: 0, count: Int(counts.last ?? 0))
            for i in range where StudioPreviewBuried.usable(segments, i) { for c in cells(i) { members[Int(fill[c])] = Int32(i); fill[c] += 1 } }
            starts = counts; self.members = members
        }
        /// Whether p lies inside the plan-view footprint of an extrusion other than `except`.
        func covers(_ p: SIMD2<Float>, except: Int, _ segments: UnsafePointer<Float>) -> Bool {
            let g = (p - origin) / cell
            guard g.x.isFinite, g.y.isFinite, g.x >= 0, g.y >= 0, g.x < Float(columns), g.y < Float(rows) else { return false }
            let x = Int(g.x), y = Int(g.y)
            guard x < columns, y < rows else { return false }
            let c = y * columns + x
            for k in Int(starts[c])..<Int(starts[c + 1]) {
                let j = Int(members[k])
                if j == except { continue }
                let a = SIMD2(segments[j * 24], segments[j * 24 + 1]), b = SIMD2(segments[j * 24 + 4], segments[j * 24 + 5])
                let r = segments[j * 24 + 16] * 0.5 - StudioPreviewBuried.inset
                guard r > 0 else { continue }
                let ab = b - a, t = simd_dot(ab, ab) > 1e-12 ? simd_clamp(simd_dot(p - a, ab) / simd_dot(ab, ab), 0, 1) : 0
                if simd_length_squared(p - (a + t * ab)) < r * r { return true }
            }
            return false
        }
    }

    /// Fills flags[i] = 1 for buried beads. `layers` are each layer's bead
    /// ranges in draw order. The first and last layers are never buried. Runs
    /// of layers in parallel, each keeping only three layers' grids.
    private static func classify(job: Job, count: Int, layers: [Range<Int>]) {
        job.flags.contents().assumingMemoryBound(to: UInt8.self).update(repeating: 0, count: count)
        let layers = layers.map { $0.clamped(to: 0..<count) }
        // Each worker owns disjoint flag ranges. Keep all beads visible if
        // corrupt index ranges cannot give the workers exclusive writes.
        guard layers.count >= 3,
              zip(layers, layers.dropFirst()).allSatisfy({ $0.0.upperBound <= $0.1.lowerBound }) else { return }
        let inner = layers.count - 2, runs = min(inner, 64), perRun = (inner + runs - 1) / runs
        DispatchQueue.concurrentPerform(iterations: runs) { run in
            let first = 1 + run * perRun, last = min(layers.count - 1, first + perRun)
            guard first < last else { return }
            // The retained job owns both shared buffers until this synchronous
            // worker finishes. Each pointer view stays inside its own worker.
            let segments = job.segments.contents().assumingMemoryBound(to: Float.self)
            let flags = job.flags.contents().assumingMemoryBound(to: UInt8.self)
            var below = Grid(segments, layers[first - 1]), here = Grid(segments, layers[first])
            for layer in first..<last {
                if job.cancelled { return }
                let above = Grid(segments, layers[layer + 1])
                if let here, let below, let above {
                    for i in layers[layer] where usable(segments, i) {
                        if buried(i, segments, here: here, below: below, above: above) { flags[i] = 1 }
                    }
                }
                below = here; here = above
            }
        }
    }

    private static func buried(_ i: Int, _ segments: UnsafePointer<Float>, here: Grid, below: Grid, above: Grid) -> Bool {
        let a = SIMD2(segments[i * 24], segments[i * 24 + 1]), b = SIMD2(segments[i * 24 + 4], segments[i * 24 + 5])
        let hw = segments[i * 24 + 16] * 0.5
        guard hw > 0.01 else { return false }
        let along = b - a, length = simd_length(along)
        let axis = length > 1e-6 ? along / length : SIMD2<Float>(1, 0), side = SIMD2(axis.y, -axis.x)
        let band = hw * (1 + sideMargin)
        // Beyond both ends: centre and both edges.
        for (point, outward) in [(a, -axis), (b, axis)] {
            for lateral in [Float(0), hw, -hw] where !here.covers(point + outward * band + side * lateral, except: i, segments) { return false }
        }
        // Along the bead at most hw apart: both side bands, and the footprint from below and above.
        let steps = max(1, Int((length / hw).rounded(.up)))
        for step in 0...steps {
            let p = a + along * (Float(step) / Float(steps))
            if !here.covers(p + side * band, except: i, segments) || !here.covers(p - side * band, except: i, segments) { return false }
            for lateral in [Float(0), hw, -hw] {
                let q = p + side * lateral
                if !below.covers(q, except: i, segments) || !above.covers(q, except: i, segments) { return false }
            }
        }
        return true
    }
}
