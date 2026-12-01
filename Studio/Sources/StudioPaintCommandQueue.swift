import Foundation

/// Every input sample owns its brush settings and camera at capture time.
/// Changing controls never rewrites an already queued mark.
struct StudioPaintBatch {
    struct Settings: Equatable {
        let tool: StudioPaintTool
        let radius: Double
        let state: Int
        let height: Double
        let angle: Double
        let overhang: Double?
        let section: [Double]?
        let camera: SIMD3<Double>
        var options: [String: Any] {
            var value: [String: Any] = ["height_mm": height, "angle_deg": angle]
            if let overhang { value["overhang_deg"] = overhang }
            if let section { value["section"] = section }
            return value
        }
    }
    let rays: [(SIMD3<Double>, SIMD3<Double>)]
    let starts: Bool
    let settings: Settings
}

enum StudioPaintOperation {
    case stroke(StudioPaintBatch)
    case undo, redo, eraseAll
    case gapFill(Double)
    case finish(commit: Bool)
}

/// A single FIFO for paint mutations and paint history. Only unsent adjacent
/// samples from the same stroke/settings can coalesce. Failure retains the
/// exact head and all later operations until an explicit retry or discard.
@MainActor final class StudioPaintCommandQueue {
    private struct Entry {
        let id = UUID()
        var operation: StudioPaintOperation
        var completion: CheckedContinuation<Bool, Never>?
    }
    private var entries: [Entry] = []
    private var worker: Task<Void, Never>?
    private var inFlight = false
    private var discardFailedFlight = false
    private var epoch = UUID()
    private var idleWaiters: [CheckedContinuation<Bool, Never>] = []
    private(set) var failed = false
    var count: Int { entries.count }
    var onFailure: (() -> Void)?
    private let execute: @MainActor (UUID, StudioPaintOperation) async -> Bool
    init(execute: @escaping @MainActor (UUID, StudioPaintOperation) async -> Bool) { self.execute = execute }

    @discardableResult func append(_ batch: StudioPaintBatch) -> Bool {
        guard !failed else { return false }
        let last = entries.count - 1
        if last >= 0, !(inFlight && last == 0), !batch.starts,
           case .stroke(let previous) = entries[last].operation, previous.settings == batch.settings, previous.rays.count + batch.rays.count <= 512 {
            entries[last].operation = .stroke(.init(rays: previous.rays + batch.rays, starts: previous.starts, settings: previous.settings))
        } else { entries.append(Entry(operation: .stroke(batch))) }
        start(delay: true)
        return true
    }

    func submit(_ operation: StudioPaintOperation) async -> Bool {
        guard !failed else { return false }
        return await withCheckedContinuation { continuation in
            entries.append(Entry(operation: operation, completion: continuation))
            start(delay: false)
        }
    }

    func retry() async -> Bool {
        guard failed else { return entries.isEmpty }
        failed = false
        return await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
            start(delay: false)
        }
    }

    /// Cancel explicitly discards unsent work. An already submitted native
    /// request finishes first, then cancellation runs in this same FIFO.
    func discardAndFinish() async -> Bool {
        let keep = inFlight ? 1 : 0
        for entry in entries.dropFirst(keep) { entry.completion?.resume(returning: false) }
        entries = Array(entries.prefix(keep))
        if keep == 1 { entries[0].completion?.resume(returning: false); entries[0].completion = nil }
        failed = false; discardFailedFlight = inFlight
        return await submit(.finish(commit: false))
    }

    func reset() {
        epoch = UUID(); worker?.cancel(); worker = nil
        for entry in entries { entry.completion?.resume(returning: false) }
        entries.removeAll(); inFlight = false; failed = false; discardFailedFlight = false
        resolveIdle(false)
    }

    private func start(delay: Bool) {
        guard worker == nil, !failed else { return }
        let owner = epoch
        worker = Task { [weak self] in
            if delay { try? await Task.sleep(for: .milliseconds(24)) }
            guard let self, owner == self.epoch, !Task.isCancelled else { return }
            await self.drain(owner: owner)
        }
    }

    private func drain(owner: UUID) async {
        while let first = entries.first, owner == epoch {
            inFlight = true
            let accepted = await execute(first.id, first.operation)
            guard owner == epoch else { return }
            inFlight = false
            if !accepted && !discardFailedFlight {
                failed = true; worker = nil
                // Callers stop awaiting; retained operations have no live waiter
                // and will not be duplicated when the owner chooses Retry.
                for index in entries.indices {
                    entries[index].completion?.resume(returning: false)
                    entries[index].completion = nil
                }
                resolveIdle(false); onFailure?(); return
            }
            discardFailedFlight = false
            let completed = entries.removeFirst()
            completed.completion?.resume(returning: accepted)
        }
        worker = nil
        resolveIdle(true)
    }

    private func resolveIdle(_ success: Bool) {
        let waiting = idleWaiters; idleWaiters.removeAll()
        for continuation in waiting { continuation.resume(returning: success) }
    }
}
