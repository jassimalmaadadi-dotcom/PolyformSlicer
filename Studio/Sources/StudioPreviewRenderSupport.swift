import Foundation
import QuartzCore

/// A tool-position row belongs to the exact displayed source and playback state.
struct StudioPreviewMoveOwner: Equatable, Sendable {
    let source: UUID?
    let layer: Int
    let lowestLayer: Int?
    let fraction: Double?
    let visible: Bool
}

/// Main-queue delivery is deferred to avoid changing SwiftUI state during a
/// representable update. A newer source/layer/move invalidates queued work.
@MainActor final class StudioPreviewMoveDelivery {
    typealias MainWork = @MainActor @Sendable () -> Void
    private let enqueue: (@escaping MainWork) -> Void
    private var generation = UUID()
    private var owner: StudioPreviewMoveOwner?
    private var reported: Int??

    init(enqueue: @escaping (@escaping MainWork) -> Void = { DispatchQueue.main.async(execute: $0) }) {
        self.enqueue = enqueue
    }
    func begin(owner next: StudioPreviewMoveOwner) {
        if owner != next { invalidate(); owner = next }
    }
    func update(owner next: StudioPreviewMoveOwner, move: Int?, deliver: @escaping (Int?) -> Void) {
        begin(owner: next)
        guard reported != .some(move) else { return }
        reported = .some(move)
        let token = generation
        enqueue { [weak self] in
            guard let self, self.generation == token, self.owner == next else { return }
            deliver(move)
        }
    }
    func invalidate() { generation = UUID(); owner = nil; reported = nil }
}

/// Completion belongs to both this result and the most recently submitted
/// command. Metal callbacks may arrive after a new source/layer/workspace.
struct StudioPreviewCommandOwner: Equatable, Sendable {
    let project: UUID
    let view: StudioPreviewMoveOwner
}
@MainActor final class StudioPreviewCommandCompletion {
    struct Token: Equatable, Sendable { fileprivate let id = UUID(); let owner: StudioPreviewCommandOwner }
    private var pending: Token?
    func begin(_ owner: StudioPreviewCommandOwner) -> Token {
        let token = Token(owner: owner); pending = token; return token
    }
    func shouldReportFailure(_ token: Token, current: StudioPreviewCommandOwner, succeeded: Bool) -> Bool {
        guard pending == token else { return false }
        pending = nil
        return token.owner == current && !succeeded
    }
}

#if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
enum StudioPreviewRenderMetrics {
    struct Work: Sendable {
        let sourceGeneration: UInt64
        let layer: Int
        let preview: Bool
        let beadInstances: Int
        let beadTrianglesPerInstance: Int
        let travelInstances: Int
        let markerInstances: Int
        let drawableSeconds: Double
        let encodeSeconds: Double
    }
    struct Completion: Sendable {
        let completed: Bool
        let latencySeconds: Double
        let gpuStart: Double
        let gpuEnd: Double
        let errorCode: Int?
        init(completed: Bool, latencySeconds: Double, gpuStart: Double, gpuEnd: Double, errorCode: Int? = nil) {
            self.completed = completed; self.latencySeconds = latencySeconds
            self.gpuStart = gpuStart; self.gpuEnd = gpuEnd; self.errorCode = errorCode
        }
    }
    struct Report: Encodable, Sendable {
        let schema_version = 1
        let kind = "studio_preview_render"
        let finish_reason: String
        let wall_seconds: Double
        let first_source_generation: UInt64
        let last_source_generation: UInt64
        let first_layer: Int
        let last_layer: Int
        let committed_command_buffers: Int
        let completed_command_buffers: Int
        let failed_command_buffers: Int
        let command_buffer_error_codes: [Int: Int]
        let failed_commands_without_recorded_error_code: Int
        let pending_command_buffers: Int
        let maximum_pending_command_buffers: Int
        let preview_command_buffers: Int
        let bead_instances: UInt64
        let bead_triangles: UInt64
        let travel_instances: UInt64
        let marker_instances: UInt64
        let maximum_bead_instances: Int
        let maximum_travel_instances: Int
        let drawable_acquire_seconds: Double
        let drawable_acquire_maximum_seconds: Double
        let cpu_encode_seconds: Double
        let cpu_encode_maximum_seconds: Double
        let completion_latency_seconds: Double
        let completion_latency_maximum_seconds: Double
        let valid_completion_latency_samples: Int
        let gpu_seconds: Double
        let gpu_maximum_seconds: Double
        let valid_gpu_samples: Int
        let invalid_timing_samples: Int
    }
    struct Accumulator {
        let started: Double
        private(set) var lastSubmission: Double
        private(set) var pending = 0
        private var maximumPending = 0, committed = 0, completed = 0, failed = 0, previews = 0
        private var errorCodes: [Int: Int] = [:]
        private var errorsWithoutCode = 0
        private var firstSource: UInt64 = 0, lastSource: UInt64 = 0, firstLayer = 0, lastLayer = 0
        private var beads: UInt64 = 0, triangles: UInt64 = 0, travels: UInt64 = 0, markers: UInt64 = 0
        private var maximumBeads = 0, maximumTravels = 0
        private var drawable = 0.0, drawableMax = 0.0, encode = 0.0, encodeMax = 0.0
        private var latency = 0.0, latencyMax = 0.0, gpu = 0.0, gpuMax = 0.0
        private var latencySamples = 0, gpuSamples = 0, invalid = 0
        init(started: Double) { self.started = started; lastSubmission = started }
        mutating func submit(_ work: Work, at time: Double) {
            if committed == 0 { firstSource = work.sourceGeneration; firstLayer = work.layer }
            lastSource = work.sourceGeneration; lastLayer = work.layer
            committed += 1; pending += 1; maximumPending = max(maximumPending, pending)
            if work.preview { previews += 1 }
            lastSubmission = time.isFinite ? max(lastSubmission, time) : lastSubmission
            let count = max(0, work.beadInstances)
            beads += UInt64(count); triangles += UInt64(count) * UInt64(max(0, work.beadTrianglesPerInstance))
            travels += UInt64(max(0, work.travelInstances)); markers += UInt64(max(0, work.markerInstances))
            maximumBeads = max(maximumBeads, count); maximumTravels = max(maximumTravels, work.travelInstances)
            if Self.validDuration(work.drawableSeconds) { drawable += work.drawableSeconds; drawableMax = max(drawableMax, work.drawableSeconds) }
            else { invalid += 1 }
            if Self.validDuration(work.encodeSeconds) { encode += work.encodeSeconds; encodeMax = max(encodeMax, work.encodeSeconds) }
            else { invalid += 1 }
        }
        mutating func finish(_ result: Completion) {
            guard pending > 0 else { invalid += 1; return }
            pending -= 1
            if result.completed { completed += 1 } else {
                failed += 1
                if let code = result.errorCode, errorCodes[code] != nil || errorCodes.count < 16 { errorCodes[code, default: 0] += 1 }
                else { errorsWithoutCode += 1 }
            }
            if Self.validDuration(result.latencySeconds) {
                latency += result.latencySeconds; latencyMax = max(latencyMax, result.latencySeconds); latencySamples += 1
            } else { invalid += 1 }
            // Metal reports zero when GPU timestamps are unavailable. Do not
            // turn an unavailable timer or a failed command into a 0ms success.
            if result.completed, result.gpuStart.isFinite, result.gpuStart > 0,
               result.gpuEnd.isFinite, result.gpuEnd > result.gpuStart,
               Self.validDuration(result.gpuEnd - result.gpuStart) {
                let duration = result.gpuEnd - result.gpuStart
                gpu += duration; gpuMax = max(gpuMax, duration); gpuSamples += 1
            }
        }
        private static func validDuration(_ value: Double) -> Bool { value.isFinite && value >= 0 && value <= 600 }
        func report(ended: Double, reason: String) -> Report {
            Report(finish_reason: reason, wall_seconds: max(0, ended - started),
                first_source_generation: firstSource, last_source_generation: lastSource, first_layer: firstLayer, last_layer: lastLayer,
                committed_command_buffers: committed, completed_command_buffers: completed, failed_command_buffers: failed,
                command_buffer_error_codes: errorCodes, failed_commands_without_recorded_error_code: errorsWithoutCode,
                pending_command_buffers: pending, maximum_pending_command_buffers: maximumPending, preview_command_buffers: previews,
                bead_instances: beads, bead_triangles: triangles, travel_instances: travels, marker_instances: markers,
                maximum_bead_instances: maximumBeads, maximum_travel_instances: maximumTravels,
                drawable_acquire_seconds: drawable, drawable_acquire_maximum_seconds: drawableMax,
                cpu_encode_seconds: encode, cpu_encode_maximum_seconds: encodeMax,
                completion_latency_seconds: latency, completion_latency_maximum_seconds: latencyMax,
                valid_completion_latency_samples: latencySamples, gpu_seconds: gpu, gpu_maximum_seconds: gpuMax,
                valid_gpu_samples: gpuSamples, invalid_timing_samples: invalid)
        }
    }
}
#endif

#if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
/// No GPU waits, UI state, display link or per-frame file IO. The lock protects
/// just a fixed-size aggregate. Metal completion handlers may run off main.
final class StudioPreviewRenderDiagnostics: @unchecked Sendable {
    private struct Capture {
        let id = UUID()
        var metrics: StudioPreviewRenderMetrics.Accumulator
    }
    private let lock = NSLock()
    private let output = DispatchQueue(label: "org.polyform.Studio.preview-render-output", qos: .utility)
    private var active: Capture?
    func submit(_ work: StudioPreviewRenderMetrics.Work, at time: Double) -> UUID {
        lock.lock()
        let arm = active == nil
        if active == nil { active = Capture(metrics: .init(started: time)) }
        active!.metrics.submit(work, at: time)
        let token = active!.id
        lock.unlock()
        if arm { scheduleFlush() }
        return token
    }
    func complete(_ token: UUID, result: StudioPreviewRenderMetrics.Completion) {
        lock.lock(); defer { lock.unlock() }
        guard active?.id == token else { return } // A timed-out bucket explicitly reports its pending commands.
        active!.metrics.finish(result)
    }
    private func scheduleFlush() {
        output.asyncAfter(deadline: .now() + 0.5) { [self] in flushIfIdle() }
    }
    private func flushIfIdle() {
        let now = CACurrentMediaTime()
        lock.lock()
        guard let capture = active else { lock.unlock(); return }
        let limit = now - capture.metrics.started >= 10
        let idle = now - capture.metrics.lastSubmission >= 0.5 && capture.metrics.pending == 0
        guard limit || idle else { lock.unlock(); scheduleFlush(); return }
        let report = capture.metrics.report(ended: now, reason: limit ? "limit" : "idle")
        active = nil
        lock.unlock()
        _ = StudioSliceResourceSampler.writeDiagnostic(report, prefix: "preview-render-", maximumFiles: 64)
    }
}
#endif
