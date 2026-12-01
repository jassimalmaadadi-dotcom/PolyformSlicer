import Darwin
import Foundation
import os

/// Diagnostic-only process counters: 100% CPU means one fully occupied core.
/// No project, object, path, printer, account, error text or wall-clock timestamp.
final class StudioSliceResourceSampler: @unchecked Sendable {
    enum Scope: String, Codable, Sendable { case slicePlate = "slice_plate", sliceAll = "slice_all", openProject = "open_project", move, rotate, scale, arrange, settings }
    enum Outcome: String, Codable, Sendable { case succeeded, failed, cancelled }
    /// App-side steps of a slice, timed inside the capture.
    enum Step: Sendable { case coreCommand, previewLoad, gcodeVerify, previewPrepare }
    struct Counters: Sendable {
        let userCPUSeconds: Double
        let systemCPUSeconds: Double
        let physicalFootprint: UInt64
    }
    struct DeviceContext: Codable, Sendable, Equatable {
        let physical_memory_bytes: UInt64
        let active_processor_count: Int
        let logical_processor_count: Int
        let thermal_state: String
        let low_power_mode: Bool
    }
    struct Summary: Codable, Sendable {
        let schema_version: Int
        let kind: String
        let scope: Scope
        let outcome: Outcome
        let sample_interval_seconds: Double
        let wall_seconds: Double?
        let cpu_seconds: Double?
        let average_cpu_percent: Double?
        let peak_interval_cpu_percent: Double?
        let maximum_observed_sample_gap_seconds: Double?
        let phys_footprint_start_bytes: UInt64?
        let phys_footprint_end_bytes: UInt64?
        let phys_footprint_peak_observed_bytes: UInt64?
        let sample_count: UInt64
        let valid_counter_samples: UInt64
        let counter_failures: UInt64
        let invalid_intervals: UInt64
        /// Optional additions keep schema-1 readers and older reports compatible.
        let device_start: DeviceContext?
        let device_end: DeviceContext?
        /// CPU seconds during the capture by the QoS class each thread had in
        /// each 0.1 s interval (classes can change while a thread works).
        var cpu_seconds_user_interactive: Double? = nil
        var cpu_seconds_user_initiated: Double? = nil
        var cpu_seconds_default: Double? = nil
        var cpu_seconds_utility: Double? = nil
        var cpu_seconds_background: Double? = nil
        var cpu_seconds_unspecified: Double? = nil
        /// Wall seconds of the app's own steps around the native slice.
        var step_core_command_seconds: Double? = nil
        var step_preview_load_seconds: Double? = nil
        var step_gcode_verify_seconds: Double? = nil
        var step_preview_prepare_seconds: Double? = nil
        /// How busy each CPU core was during the capture, for every process on
        /// the device (space-separated percentages in core order), and how many
        /// performance and efficiency cores the device reports.
        var per_core_busy_percent: String? = nil
        var performance_cores: Int? = nil
        var efficiency_cores: Int? = nil
        /// The most memory the system lets this app use (what it used at the end
        /// of the capture plus what it could still take). The room a slice had
        /// is this minus `phys_footprint_peak_observed_bytes`. Devices only.
        var memory_limit_bytes: UInt64? = nil
    }
    struct Accumulator {
        private struct Point { let uptime: Double; let value: Counters }
        let startedAt: Double
        private var first: Point?, last: Point?
        private var peakMemory: UInt64?, peakCPU: Double?, peakGap: Double?
        private var brokenCPU = false
        private var attempts: UInt64 = 0, valid: UInt64 = 0, failures: UInt64 = 0, invalid: UInt64 = 0
        init(startedAt: Double) { self.startedAt = startedAt }
        mutating func observe(uptime: Double, counters: Counters?) {
            attempts += 1
            guard startedAt.isFinite, uptime.isFinite, uptime >= startedAt else { invalid += 1; brokenCPU = true; return }
            guard let counters, counters.userCPUSeconds.isFinite, counters.systemCPUSeconds.isFinite,
                  counters.userCPUSeconds >= 0, counters.systemCPUSeconds >= 0 else { failures += 1; return }
            let point = Point(uptime: uptime, value: counters)
            valid += 1; peakMemory = max(peakMemory ?? 0, counters.physicalFootprint)
            guard let previous = last else { first = point; last = point; return }
            let elapsed = uptime - previous.uptime
            guard elapsed > 0 else { invalid += 1; if elapsed < 0 { brokenCPU = true }; return }
            peakGap = max(peakGap ?? 0, elapsed)
            let user = counters.userCPUSeconds - previous.value.userCPUSeconds
            let system = counters.systemCPUSeconds - previous.value.systemCPUSeconds
            guard user >= 0, system >= 0 else { invalid += 1; brokenCPU = true; last = point; return }
            let percent = (user + system) / elapsed * 100
            if percent.isFinite { peakCPU = max(peakCPU ?? 0, percent) } else { brokenCPU = true; invalid += 1 }
            last = point
        }
        func summary(scope: Scope, outcome: Outcome, endedAt: Double,
                     deviceStart: DeviceContext? = nil, deviceEnd: DeviceContext? = nil) -> Summary {
            let duration = endedAt - startedAt
            let wall = duration.isFinite && duration > 0 ? duration : nil
            var cpu: Double?, average: Double?
            if !brokenCPU, let first, let last, first.uptime == startedAt, last.uptime == endedAt, let wall {
                let value = last.value.userCPUSeconds - first.value.userCPUSeconds +
                    last.value.systemCPUSeconds - first.value.systemCPUSeconds
                let percent = value / wall * 100
                if value >= 0, value.isFinite, percent.isFinite { cpu = value; average = percent }
            }
            return .init(schema_version: 1, kind: (scope == .slicePlate || scope == .sliceAll) ? "studio_slice_resource_sample" : "studio_operation_resource_sample", scope: scope, outcome: outcome,
                sample_interval_seconds: 0.1, wall_seconds: wall, cpu_seconds: cpu,
                average_cpu_percent: average, peak_interval_cpu_percent: peakCPU,
                maximum_observed_sample_gap_seconds: peakGap,
                phys_footprint_start_bytes: first?.uptime == startedAt ? first?.value.physicalFootprint : nil,
                phys_footprint_end_bytes: last?.uptime == endedAt ? last?.value.physicalFootprint : nil,
                phys_footprint_peak_observed_bytes: peakMemory, sample_count: attempts,
                valid_counter_samples: valid, counter_failures: failures, invalid_intervals: invalid,
                device_start: deviceStart, device_end: deviceEnd)
        }
    }
    static let shared = StudioSliceResourceSampler()
    private struct Capture {
        let id: UUID, scope: Scope
        var accumulator: Accumulator
        let deviceStart: DeviceContext?
        let timer: DispatchSourceTimer?
        /// Per-thread CPU so far (by thread id) and the CPU attributed by class.
        var threadCPU: [UInt64: Double]?
        var cpuByQoS: [UInt32: Double] = [:]
        var steps: [String: Double] = [:]
        var coreTicks: [[UInt32]]?
        mutating func attributeThreads() {
            guard threadCPU != nil, let now = StudioSliceResourceSampler.readThreads() else { return }
            for thread in now {
                let spent = thread.cpu - (threadCPU?[thread.id] ?? 0)
                if spent > 0 { cpuByQoS[thread.qos, default: 0] += spent }
                threadCPU?[thread.id] = thread.cpu
            }
        }
    }
    private let queue = DispatchQueue(label: "org.polyform.Studio.slice-resource", qos: .background)
    private let outputQueue = DispatchQueue(label: "org.polyform.Studio.slice-resource-output", qos: .utility)
    private let clock: @Sendable () -> Double
    private let counters: @Sendable () -> Counters?
    private let writer: @Sendable (Summary) -> Void
    private let deviceContext: @Sendable () -> DeviceContext?
    private let automaticSampling: Bool
    private var active: Capture?

    init(clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
         counters: @escaping @Sendable () -> Counters? = { StudioSliceResourceSampler.readCounters() },
         automaticSampling: Bool = true,
         deviceContext: @escaping @Sendable () -> DeviceContext? = { StudioSliceResourceSampler.readDeviceContext() },
         writer: @escaping @Sendable (Summary) -> Void = { _ = StudioSliceResourceSampler.write($0) }) {
        self.clock = clock; self.counters = counters; self.automaticSampling = automaticSampling
        self.deviceContext = deviceContext; self.writer = writer
    }
    deinit { active?.timer?.cancel() }
    /// Starts only an actual uncached operation. Overlapping capture is refused.
    func begin(scope: Scope) -> UUID? {
        queue.sync {
            guard active == nil else { return nil }
            let id = UUID(), start = clock()
            var accumulator = Accumulator(startedAt: start)
            accumulator.observe(uptime: start, counters: counters())
            let timer = automaticSampling ? DispatchSource.makeTimerSource(queue: queue) : nil
            active = Capture(id: id, scope: scope, accumulator: accumulator, deviceStart: deviceContext(), timer: timer,
                             threadCPU: automaticSampling ? Self.readThreads().map { Dictionary($0.map { ($0.id, $0.cpu) },
                                                                                             uniquingKeysWith: { a, _ in a }) } : nil,
                             coreTicks: automaticSampling ? Self.readCoreTicks() : nil)
            timer?.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(10))
            timer?.setEventHandler { [weak self] in self?.sampleOnQueue(id) }
            timer?.resume()
            return id
        }
    }
    /// Adds a timed app-side step to the capture in progress, if any.
    func note(_ step: Step, seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        queue.sync { active?.steps["\(step)", default: 0] += seconds }
    }
    /// Also permits deterministic offline tests without starting a real timer.
    func sample(_ id: UUID) { queue.sync { sampleOnQueue(id) } }
    private func sampleOnQueue(_ id: UUID) {
        guard active?.id == id else { return }
        active?.accumulator.observe(uptime: clock(), counters: counters())
        active?.attributeThreads()
    }
    @discardableResult func finish(_ id: UUID?, outcome: Outcome) -> Summary? {
        guard let id else { return nil }
        let summary: Summary? = queue.sync {
            guard let capture = active, capture.id == id else { return nil }
            capture.timer?.cancel()
            let end = clock()
            active?.accumulator.observe(uptime: end, counters: counters())
            var result = active?.accumulator.summary(scope: capture.scope, outcome: outcome, endedAt: end,
                                                     deviceStart: capture.deviceStart, deviceEnd: deviceContext())
            var threads = capture
            threads.attributeThreads()
            if threads.threadCPU != nil {
                func spent(_ qos: qos_class_t) -> Double? { threads.cpuByQoS[qos.rawValue] }
                result?.cpu_seconds_user_interactive = spent(QOS_CLASS_USER_INTERACTIVE)
                result?.cpu_seconds_user_initiated = spent(QOS_CLASS_USER_INITIATED)
                result?.cpu_seconds_default = spent(QOS_CLASS_DEFAULT)
                result?.cpu_seconds_utility = spent(QOS_CLASS_UTILITY)
                result?.cpu_seconds_background = spent(QOS_CLASS_BACKGROUND)
                result?.cpu_seconds_unspecified = spent(QOS_CLASS_UNSPECIFIED)
            }
            if let start = capture.coreTicks, let end = Self.readCoreTicks(), start.count == end.count {
                result?.per_core_busy_percent = zip(start, end).map { before, after -> String in
                    let delta = zip(before, after).map { Double($1 &- $0) }
                    let total = delta.reduce(0, +), idle = delta.count > Int(CPU_STATE_IDLE) ? delta[Int(CPU_STATE_IDLE)] : 0
                    return total > 0 ? String(Int(((total - idle) / total * 100).rounded())) : "-"
                }.joined(separator: " ")
                func count(_ name: String) -> Int? {
                    var value: Int32 = 0, size = MemoryLayout<Int32>.size
                    return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int(value) : nil
                }
                result?.performance_cores = count("hw.perflevel0.logicalcpu")
                result?.efficiency_cores = count("hw.perflevel1.logicalcpu")
            }
            #if !targetEnvironment(simulator)
            if let now = counters() {
                let left = os_proc_available_memory()
                if left > 0 { result?.memory_limit_bytes = now.physicalFootprint + UInt64(left) }
            }
            #endif
            result?.step_core_command_seconds = capture.steps["coreCommand"]
            result?.step_preview_load_seconds = capture.steps["previewLoad"]
            result?.step_gcode_verify_seconds = capture.steps["gcodeVerify"]
            result?.step_preview_prepare_seconds = capture.steps["previewPrepare"]
            active = nil
            return result
        }
        // CPU/memory end capture is joined before returning; filesystem I/O is
        // outside the measured operation and never holds the main actor.
        if let summary { outputQueue.async { [writer] in writer(summary) } }
        return summary
    }
    static func readDeviceContext() -> DeviceContext? {
        let info = ProcessInfo.processInfo
        guard info.physicalMemory > 0, info.activeProcessorCount > 0, info.processorCount > 0 else { return nil }
        let thermal: String
        switch info.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        return DeviceContext(physical_memory_bytes: info.physicalMemory, active_processor_count: info.activeProcessorCount,
                             logical_processor_count: info.processorCount, thermal_state: thermal,
                             low_power_mode: info.isLowPowerModeEnabled)
    }
    /// Every core's cumulative user/system/idle/nice ticks (all processes).
    static func readCoreTicks() -> [[UInt32]]? {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return nil }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride)) }
        let states = Int(CPU_STATE_MAX)
        return (0..<Int(count)).map { core in (0..<states).map { UInt32(bitPattern: info[core * states + $0]) } }
    }
    /// Each live thread's id, CPU time so far and current QoS class.
    static func readThreads() -> [(id: UInt64, cpu: Double, qos: UInt32)]? {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return nil }
        defer {
            for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[index]) }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                          vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        }
        var threads: [(id: UInt64, cpu: Double, qos: UInt32)] = []
        for index in 0..<Int(count) {
            var info = thread_basic_info()
            var size = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                    thread_info(list[index], thread_flavor_t(THREAD_BASIC_INFO), $0, &size)
                }
            }
            var identifier = thread_identifier_info()
            var identifierSize = mach_msg_type_number_t(MemoryLayout<thread_identifier_info>.size / MemoryLayout<integer_t>.size)
            let identified = withUnsafeMutablePointer(to: &identifier) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(identifierSize)) {
                    thread_info(list[index], thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &identifierSize)
                }
            }
            guard status == KERN_SUCCESS, identified == KERN_SUCCESS else { continue }
            let seconds = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
                + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
            var qos = QOS_CLASS_UNSPECIFIED, relative: Int32 = 0
            if let thread = pthread_from_mach_thread_np(list[index]) { _ = pthread_get_qos_class_np(thread, &qos, &relative) }
            threads.append((identifier.thread_id, seconds, qos.rawValue))
        }
        return threads
    }
    static func readCounters() -> Counters? {
        var usage = rusage()
        guard getrusage(Int32(RUSAGE_SELF), &usage) == 0 else { return nil }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS, let offset = MemoryLayout<task_vm_info_data_t>.offset(of: \.phys_footprint),
              Int(count) * MemoryLayout<integer_t>.size >= offset + MemoryLayout<UInt64>.size else { return nil }
        return Counters(userCPUSeconds: Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000,
                        systemCPUSeconds: Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000,
                        physicalFootprint: info.phys_footprint)
    }
    /// Scope default reports by app build without accepting paths from bundle metadata.
    static func defaultDiagnosticDirectory(documents: URL, build: String?) -> URL {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        let cleaned = String((build ?? "").unicodeScalars.prefix(64).map { allowed.contains($0) ? Character($0) : "_" })
        let component = cleaned.isEmpty ? "unknown" : cleaned
        return documents.resolvingSymlinksInPath()
            .appendingPathComponent("Studio/Diagnostics", isDirectory: true)
            .appendingPathComponent("build-" + component, isDirectory: true)
    }
    static var defaultDiagnosticDirectory: URL {
        defaultDiagnosticDirectory(documents: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0],
                                   build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
    }
    static let maximumFiles = 16, maximumJSONBytes = 8_192
    private static let outputLock = NSLock()
    @discardableResult static func write(_ summary: Summary, directory supplied: URL? = nil) -> Bool {
        let slice = summary.scope == .slicePlate || summary.scope == .sliceAll
        return writeDiagnostic(summary, prefix: slice ? "slice-resource-" : "operation-resource-",
                               maximumFiles: slice ? maximumFiles : 64, directory: supplied)
    }
    /// Shared bounded, exclusive diagnostic writer; callers supply only local
    /// aggregate counters, and invoke it from their existing utility queue.
    @discardableResult static func writeDiagnostic<Value: Encodable>(_ value: Value, prefix: String,
                                                                      maximumFiles limit: Int, directory supplied: URL? = nil) -> Bool {
        outputLock.lock(); defer { outputLock.unlock() }
        do {
            guard ["slice-resource-", "operation-resource-", "preview-render-"].contains(prefix) else { return false }
            let directory = supplied ?? defaultDiagnosticDirectory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var info = stat()
            guard directory.resolvingSymlinksInPath().standardizedFileURL == directory.standardizedFileURL,
                  lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { return false }
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            guard names.filter({ $0.hasPrefix(prefix) && $0.hasSuffix(".json") }).count < limit else { return false }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(value)
            guard data.count <= maximumJSONBytes else { return false }
            let file = directory.appendingPathComponent(prefix + UUID().uuidString.lowercased() + ".json")
            let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return false }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: data); try handle.synchronize()
            return true
        } catch { return false }
    }
}
