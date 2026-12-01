import Foundation
import QuartzCore
import Darwin

/// Diagnostic-only: during each burst of preview motion (orbit, pan, zoom or a
/// layer drag), how many new preview images reached the screen and the longest
/// wait between them while the input was still moving. One report per burst in
/// Diagnostics/build-N/preview-motion-*.json. No project, path or identity.
@MainActor enum StudioPreviewMotionDiagnostics {
    #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    private struct Report: Codable {
        let schema_version = 1
        let kind = "studio_preview_motion"
        let trigger: String
        let input_seconds: Double
        let new_frames: Int
        let frames_per_second: Double
        let first_frame_delay_seconds: Double?
        let maximum_gap_seconds: Double
        let gaps_over_34ms: Int
        let gaps_over_67ms: Int
        let gaps_over_100ms: Int
        let settle_frame_delay_seconds: Double?
        /// Pipeline steps during the input: why frames were or were not made.
        let events: [String: Int]
        let render_seconds_average: Double?
        let render_seconds_maximum: Double?
        /// Averages over frames rendered during the input (milliseconds).
        let frame_breakdown_ms: [String: Double]
        /// Main-thread and whole-process CPU during the input.
        let main_thread_cpu_seconds: Double?
        let process_cpu_seconds: Double?
        let glass_disabled: Bool
    }
    private final class Capture {
        let started: Double
        var trigger: String
        var lastMotion: Double, lastFrame: Double
        var frames = 0, over34 = 0, over67 = 0, over100 = 0
        var maximumGap = 0.0, firstFrame: Double?, settleFrame: Double?
        var events: [String: Int] = [:], renders: [Double] = []
        var breakdown: [String: Double] = [:], breakdownFrames = 0
        let mainCPU = StudioPreviewMotionDiagnostics.mainThreadCPU()
        let processCPU = StudioSliceResourceSampler.readCounters().map { $0.userCPUSeconds + $0.systemCPUSeconds }
        init(trigger: String, at time: Double) { self.trigger = trigger; started = time; lastMotion = time; lastFrame = time }
    }
    private static var active: Capture?
    /// The main thread's own CPU time so far (this is only called on it).
    nonisolated fileprivate static func mainThreadCPU() -> Double? {
        var info = thread_basic_info()
        var size = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let thread = mach_thread_self(); defer { mach_port_deallocate(mach_task_self_, thread) }
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &size) }
        }
        guard status == KERN_SUCCESS else { return nil }
        return Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1e6
            + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1e6
    }
    private static var finishing: Task<Void, Never>?

    static func motion(_ trigger: String) {
        let now = CACurrentMediaTime()
        if let active { if !active.trigger.split(separator: "+").contains(Substring(trigger)) { active.trigger += "+" + trigger } }
        else { active = Capture(trigger: trigger, at: now) }
        active?.lastMotion = now
        finishing?.cancel()
        finishing = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            finish()
        }
    }

    /// Counts one pipeline step in the burst in progress.
    static func note(_ event: String) { active?.events[event, default: 0] += 1 }
    /// One rendered frame's own breakdown (seconds and counts).
    static func frame(_ values: [String: Double]) {
        guard let capture = active else { return }
        for (key, value) in values where value.isFinite { capture.breakdown[key, default: 0] += value }
        capture.breakdownFrames += 1
    }
    /// One render from request to a published frame.
    static func rendered(seconds: Double) { if seconds.isFinite, seconds >= 0 { active?.renders.append(seconds) } }
    /// GPU time of one labelled command buffer (reported per frame as gpu_<label>).
    static func gpu(_ label: String, seconds: Double) {
        guard let capture = active, seconds.isFinite, seconds >= 0 else { return }
        capture.breakdown["gpu_" + label, default: 0] += seconds
    }

    /// A different preview image than the last one was presented.
    static func presentedNewFrame() {
        guard let capture = active else { return }
        let now = CACurrentMediaTime()
        // Frames after the input stopped are the settle (full-quality) image.
        guard now <= capture.lastMotion + 0.05 else {
            if capture.settleFrame == nil { capture.settleFrame = now - capture.lastMotion }
            return
        }
        let gap = now - capture.lastFrame
        if capture.frames == 0 { capture.firstFrame = gap } else {
            capture.maximumGap = max(capture.maximumGap, gap)
            if gap > 0.034 { capture.over34 += 1 }
            if gap > 0.067 { capture.over67 += 1 }
            if gap > 0.1 { capture.over100 += 1 }
        }
        capture.frames += 1; capture.lastFrame = now
    }

    private static func finish() {
        guard let capture = active else { return }
        active = nil
        let input = max(0, capture.lastMotion - capture.started)
        guard input > 0.05 else { return }
        let mainNow = mainThreadCPU(), processNow = StudioSliceResourceSampler.readCounters().map { $0.userCPUSeconds + $0.systemCPUSeconds }
        let report = Report(trigger: capture.trigger, input_seconds: input, new_frames: capture.frames,
            frames_per_second: Double(capture.frames) / max(input, 0.001), first_frame_delay_seconds: capture.firstFrame,
            maximum_gap_seconds: capture.maximumGap, gaps_over_34ms: capture.over34, gaps_over_67ms: capture.over67,
            gaps_over_100ms: capture.over100, settle_frame_delay_seconds: capture.settleFrame, events: capture.events,
            render_seconds_average: capture.renders.isEmpty ? nil : capture.renders.reduce(0, +) / Double(capture.renders.count),
            render_seconds_maximum: capture.renders.max(),
            frame_breakdown_ms: capture.breakdownFrames == 0 ? [:] : capture.breakdown.mapValues {
                ($0 * 1000 / Double(capture.breakdownFrames) * 10).rounded() / 10 },
            main_thread_cpu_seconds: capture.mainCPU.flatMap { start in mainNow.map { $0 - start } },
            process_cpu_seconds: capture.processCPU.flatMap { start in processNow.map { $0 - start } },
            glass_disabled: StudioGlassPanel.disabledForDiagnostics)
        outputQueue.async {
            do {
                let directory = StudioSliceResourceSampler.defaultDiagnosticDirectory
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let prefix = "preview-motion-"
                guard try FileManager.default.contentsOfDirectory(atPath: directory.path)
                    .filter({ $0.hasPrefix(prefix) && $0.hasSuffix(".json") }).count < 200 else { return }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                let file = directory.appendingPathComponent(prefix + UUID().uuidString.lowercased() + ".json")
                try encoder.encode(report).write(to: file, options: .withoutOverwriting)
            } catch { return }
        }
    }
    private static let outputQueue = DispatchQueue(label: "org.polyform.Studio.preview-motion-output", qos: .utility)
    #else
    static func motion(_ trigger: String) {}
    static func presentedNewFrame() {}
    static func note(_ event: String) {}
    static func rendered(seconds: Double) {}
    static func frame(_ values: [String: Double]) {}
    static func gpu(_ label: String, seconds: Double) {}
    #endif
}
