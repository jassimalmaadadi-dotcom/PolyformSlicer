import Darwin
import Foundation

/// Development-only receipt trace. No raw transport payload or authority classifier.
public final class StudioPrinterJobTrace: @unchecked Sendable {
    public enum Field: String, CaseIterable, Hashable, Sendable {
        case jobID = "job_id", taskID = "task_id", gcodeFile = "gcode_file"
        case projectID = "project_id", profileID = "profile_id", subtaskID = "subtask_id"
        case jobName = "subtask_name", state = "gcode_state"
    }
    public enum MessageKind: String, Sendable { case full, delta }
    public enum State: String, Sendable {
        case idle = "IDLE", prepare = "PREPARE", running = "RUNNING", pause = "PAUSE", finish = "FINISH", failed = "FAILED"
    }
    public enum Marker: String, Sendable {
        case nonJob = "non_job", malformed, missingFullStatus = "missing_full_status"
        case unsupportedStatus = "unsupported_status", messageTooLarge = "message_too_large"
        case tooDeep = "too_deep", invalidEnvelope = "invalid_envelope", queueLimit = "queue_limit"
    }
    public enum RetirementReason: String, Sendable {
        case transportFailed = "transport_failed", transportInterrupted = "transport_interrupted"
        case transportDisconnected = "transport_disconnected", localInvalidation = "local_invalidation", userStopped = "user_stopped"
    }
    public enum StopReason: Equatable, Sendable {
        case retired(RetirementReason), clockRollback, durationLimit, recordLimit, byteLimit
        case invalidBinding, bindingChanged, invalidFacts, unsafeFile, ioFailure, queueLimit
        case initializationFailed(StartError)
    }
    public enum StartError: Error, Equatable, Sendable { case invalidClock, invalidLimits, unsafeDirectory, fileExists, ioFailure }
    public struct Report: Sendable {
        public let messageKind: MessageKind
        public let presentFields, invalidFields: Set<Field>
        public let identitySHA256: [Field: String]
        public let state: State?
        public init(messageKind: MessageKind, presentFields: Set<Field>, invalidFields: Set<Field>,
                    identitySHA256: [Field: String], state: State?) {
            self.messageKind = messageKind; self.presentFields = presentFields; self.invalidFields = invalidFields
            self.identitySHA256 = identitySHA256; self.state = state
        }
    }
    struct Limits {
        let maximumDuration: TimeInterval, maximumRecords: Int, maximumBytes: Int
        static let production = Limits(maximumDuration: 600, maximumRecords: 2_000, maximumBytes: 1_048_576)
    }
    private struct Binding { let session: UUID; let serialSHA256: String }
    // Synchronous callers serialize operations here. Session producers never
    // access this recorder or this lock; diagnostic reads use statusLock only.
    private let operationLock = NSLock(), statusLock = NSLock()
    public struct Snapshot: Sendable {
        public let stopReason: StopReason?
        public let recordCount, byteCount: Int
    }
    private var published = Snapshot(stopReason: nil, recordCount: 0, byteCount: 0)
    private let traceID: UUID, name: String, startedAt: Date, startedUptime: TimeInterval, limits: Limits
    private let writer: (Int32, UnsafeRawPointer, Int) -> Int
    private let reservesTerminal: Bool
    private var directoryFD: Int32, fileFD: Int32
    private var binding: Binding?, stopped: StopReason?
    private var lastAt: Date, lastUptime: TimeInterval, records = 0, bytes = 0

    /// Absent opt-in performs no directory lookup, file creation, or other IO.
    public static func startIfEnabled(enabled: Bool = false, traceID: UUID, directory: URL,
                                      startedAt: Date, startedUptime: TimeInterval) throws -> StudioPrinterJobTrace? {
        guard enabled else { return nil }
        return try Self(traceID: traceID, directory: directory, startedAt: startedAt, startedUptime: startedUptime)
    }
    init(traceID: UUID, directory: URL, startedAt: Date, startedUptime: TimeInterval,
         limits: Limits = .production, reservesTerminal: Bool = false,
         writer: @escaping (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) }) throws {
        guard Self.validDate(startedAt), startedUptime.isFinite, startedUptime >= 0 else { throw StartError.invalidClock }
        guard limits.maximumDuration > 0, limits.maximumDuration <= 600, limits.maximumRecords > 0,
              limits.maximumRecords <= 2_000, limits.maximumBytes > 0, limits.maximumBytes <= 1_048_576 else { throw StartError.invalidLimits }
        guard !reservesTerminal || (limits.maximumRecords >= 2 && limits.maximumBytes >= 4_096) else { throw StartError.invalidLimits }
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw StartError.unsafeDirectory }
        var info = stat()
        guard fstat(dir, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            close(dir); throw StartError.unsafeDirectory
        }
        let filename = "job-trace-\(traceID.uuidString.lowercased()).jsonl"
        let fd = openat(dir, filename, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { let exists = errno == EEXIST; close(dir); throw exists ? StartError.fileExists : StartError.ioFailure }
        guard fchmod(fd, 0o600) == 0, fsync(fd) == 0, fsync(dir) == 0 else {
            close(fd); close(dir); throw StartError.ioFailure
        }
        self.traceID = traceID; name = filename; self.startedAt = startedAt; self.startedUptime = startedUptime
        lastAt = startedAt; lastUptime = startedUptime; self.limits = limits; self.writer = writer
        self.reservesTerminal = reservesTerminal
        directoryFD = dir; fileFD = fd
    }
    deinit { if fileFD >= 0 { close(fileFD) }; if directoryFD >= 0 { close(directoryFD) } }
    public var snapshot: Snapshot { statusLock.lock(); defer { statusLock.unlock() }; return published }
    public var stopReason: StopReason? { snapshot.stopReason }
    public var recordCount: Int { snapshot.recordCount }
    public var byteCount: Int { snapshot.byteCount }
    private func publishStatus() {
        let value = Snapshot(stopReason: stopped, recordCount: records, byteCount: bytes)
        statusLock.lock(); published = value; statusLock.unlock()
    }

    @discardableResult public func bind(transportSessionID: UUID, printerSerialSHA256: String,
                                        receivedAt: Date, receivedUptime: TimeInterval) -> Bool {
        operationLock.lock(); defer { publishStatus(); operationLock.unlock() }
        guard stopped == nil else { return false }
        if let old = binding {
            guard old.session == transportSessionID, old.serialSHA256 == printerSerialSHA256 else { stop(.bindingChanged); return false }
            return receiptPermitted(at: receivedAt, uptime: receivedUptime)
        }
        guard Self.isSHA256(printerSerialSHA256) else { stop(.invalidBinding); return false }
        binding = Binding(session: transportSessionID, serialSHA256: printerSerialSHA256)
        return append(kind: "bound", report: nil, reason: nil, at: receivedAt, uptime: receivedUptime)
    }
    @discardableResult public func record(report: Report?, marker: Marker?, receivedAt: Date, receivedUptime: TimeInterval) -> Bool {
        operationLock.lock(); defer { publishStatus(); operationLock.unlock() }
        guard stopped == nil, binding != nil else { return false }
        guard (report != nil) != (marker != nil) else { stop(.invalidFacts); return false }
        if let report {
            let valid = report.presentFields.subtracting(report.invalidFields)
            guard report.invalidFields.isSubset(of: report.presentFields),
                  Set(report.identitySHA256.keys) == valid.subtracting([.state]),
                  report.identitySHA256.values.allSatisfy(Self.isSHA256),
                  report.state == nil || valid.contains(.state) else { stop(.invalidFacts); return false }
        }
        return append(kind: report == nil ? marker!.rawValue : "report", report: report, reason: nil, at: receivedAt, uptime: receivedUptime)
    }
    public func retire(reason: RetirementReason, receivedAt: Date, receivedUptime: TimeInterval) {
        operationLock.lock(); defer { publishStatus(); operationLock.unlock() }
        // The caller's initial transport invalidation precedes the first bind.
        guard stopped == nil, binding != nil else { return }
        if append(kind: "retired", report: nil, reason: reason, at: receivedAt, uptime: receivedUptime, terminal: true) { stop(.retired(reason)) }
    }
    fileprivate func abort(_ reason: StopReason) {
        operationLock.lock(); defer { publishStatus(); operationLock.unlock() }
        if stopped == nil { stop(reason) }
    }
    fileprivate func finishQueueLimit(at: Date, uptime: TimeInterval) -> Bool {
        operationLock.lock(); defer { publishStatus(); operationLock.unlock() }
        guard stopped == nil else { return false }
        let persisted = append(kind: Marker.queueLimit.rawValue, report: nil, reason: nil, at: at, uptime: uptime, terminal: true)
        if stopped == nil { stop(.queueLimit) }
        return persisted
    }
    private func append(kind: String, report: Report?, reason: RetirementReason?, at: Date, uptime: TimeInterval, terminal: Bool = false) -> Bool {
        guard let binding, receiptPermitted(at: at, uptime: uptime) else { return false }
        let elapsed = uptime - startedUptime
        let reserve = reservesTerminal && !terminal
        guard records < limits.maximumRecords - (reserve ? 1 : 0) else { stop(.recordLimit); return false }
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let object: [String: Any] = ["schema_version": 1, "trace_id": traceID.uuidString.lowercased(),
            "transport_session_id": binding.session.uuidString.lowercased(), "printer_serial_sha256": binding.serialSHA256,
            "trace_started_at": formatter.string(from: startedAt), "trace_started_uptime": startedUptime,
            "received_at": formatter.string(from: at), "received_uptime": uptime, "elapsed_seconds": elapsed, "record_kind": kind,
            "message_kind": report?.messageKind.rawValue as Any? ?? NSNull(),
            "present_fields": report?.presentFields.map(\.rawValue).sorted() ?? [],
            "invalid_fields": report?.invalidFields.map(\.rawValue).sorted() ?? [],
            "identity_sha256": Dictionary(uniqueKeysWithValues: (report?.identitySHA256 ?? [:]).map { ($0.key.rawValue, $0.value) }),
            "state": report?.state?.rawValue as Any? ?? NSNull(), "state_allowed": report?.state != nil,
            "retirement_reason": reason?.rawValue as Any? ?? NSNull()]
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { stop(.invalidFacts); return false }
        data.append(10)
        guard data.count <= limits.maximumBytes - bytes - (reserve ? 2_048 : 0) else { stop(.byteLimit); return false }
        var current = stat(), named = stat(), directory = stat()
        guard fstat(fileFD, &current) == 0, current.st_uid == geteuid(), current.st_nlink == 1,
              (current.st_mode & S_IFMT) == S_IFREG, current.st_mode & 0o7777 == 0o600, current.st_size == bytes,
              fstatat(directoryFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0, named.st_dev == current.st_dev, named.st_ino == current.st_ino,
              fstat(directoryFD, &directory) == 0, directory.st_uid == geteuid(), directory.st_mode & 0o022 == 0 else { stop(.unsafeFile); return false }
        let written = data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < data.count {
                let n = writer(fileFD, raw.baseAddress!.advanced(by: offset), data.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0, n <= data.count - offset else { return false }; offset += n
            }
            return fsync(fileFD) == 0
        }
        guard written else { stop(.ioFailure); return false }
        records += 1; bytes += data.count; lastAt = at; lastUptime = uptime
        return true
    }
    private func receiptPermitted(at: Date, uptime: TimeInterval) -> Bool {
        guard Self.validDate(at), uptime.isFinite, uptime >= lastUptime, at >= lastAt, uptime >= startedUptime else {
            stop(.clockRollback); return false
        }
        guard uptime - startedUptime < limits.maximumDuration, at.timeIntervalSince(startedAt) < limits.maximumDuration else {
            stop(.durationLimit); return false
        }
        return true
    }
    private func stop(_ reason: StopReason) {
        stopped = reason
        if fileFD >= 0 { close(fileFD); fileFD = -1 }
        if directoryFD >= 0 { close(directoryFD); directoryFD = -1 }
    }
    private static func isSHA256(_ text: String) -> Bool { text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    private static func validDate(_ date: Date) -> Bool { date.timeIntervalSince1970.isFinite && (0...253_402_300_799).contains(date.timeIntervalSince1970) }
}


extension StudioPrinterJobTrace {
    /// Nonblocking development handle. Only the private worker owns the recorder.
    /// Admission and status never acquire the recorder's operation lock or await IO.
    public final class Session: @unchecked Sendable {
        struct QueueLimits: Sendable {
            let maximumCommands, maximumBytes: Int
            static let production = QueueLimits(maximumCommands: 64, maximumBytes: 128 * 1_024)
        }
        public struct Status: Sendable {
            public let accepting, initialized, terminalPersisted: Bool
            /// Admission seals immediately; durable recorder failure is separate.
            public let stopReason, recorderStopReason: StopReason?
            public let outstandingCommands, outstandingBytes, peakCommands, peakBytes: Int
            public let recordCount, byteCount: Int
        }
        private struct Receipt { let date: Date; let uptime: TimeInterval }
        private struct SessionBinding { let id: UUID; let sha: String }
        private enum Terminal { case retired(RetirementReason), aborted(StopReason), queueLimit }
        private enum Facts {
            case bind(SessionBinding), report(Report), marker(Marker), terminal(Terminal)
        }
        private struct Command { let facts: Facts; let receipt: Receipt; let bytes: Int }
        private static let terminalBytes = 2_048
        private let lock = NSLock()
        private let worker = DispatchQueue(label: "studio.development-job-trace", qos: .utility)
        private let limits: QueueLimits, startedAt: Date, startedUptime: TimeInterval
        private var commands: [Command] = []
        private var firstBinding: SessionBinding?
        private var sealed: StopReason?, recorderStop: StopReason?
        private var lastAt: Date, lastUptime: TimeInterval
        private var scheduled = true, initialized = false, terminalPersisted = false
        private var outstanding = 0, pendingBytes = 0, peakCommands = 0, peakBytes = 0
        private var records = 0, bytes = 0
        // Accessed only by worker, including final release; never inspected by producer.
        private var recorder: StudioPrinterJobTrace?

        /// Default-off returns before creating a worker or touching a directory.
        public static func startIfEnabled(enabled: Bool = false, traceID: UUID, directory: URL,
                                          startedAt: Date, startedUptime: TimeInterval,
                                          createPrivateDirectory: Bool = false) -> Session? {
            startIfEnabled(enabled: enabled, traceID: traceID, directory: { directory }, startedAt: startedAt,
                startedUptime: startedUptime, createPrivateDirectory: createPrivateDirectory)
        }
        // The application resolves its support-directory URL on the worker too.
        static func startIfEnabled(enabled: Bool = false, traceID: UUID,
                                   directory: @escaping @Sendable () throws -> URL,
                                   startedAt: Date, startedUptime: TimeInterval,
                                   createPrivateDirectory: Bool = false) -> Session? {
            guard enabled else { return nil }
            return Session(startedAt: startedAt, startedUptime: startedUptime) {
                let directory = try directory()
                if createPrivateDirectory {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700])
                    let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
                    guard (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700 else { throw StartError.unsafeDirectory }
                }
                return try StudioPrinterJobTrace(traceID: traceID, directory: directory, startedAt: startedAt,
                    startedUptime: startedUptime, reservesTerminal: true)
            }
        }
        init(startedAt: Date, startedUptime: TimeInterval, limits: QueueLimits = .production,
             factory: @escaping @Sendable () throws -> StudioPrinterJobTrace) {
            precondition((1...64).contains(limits.maximumCommands) && (4_096...131_072).contains(limits.maximumBytes))
            self.startedAt = startedAt; self.startedUptime = startedUptime; self.limits = limits
            lastAt = startedAt; lastUptime = startedUptime
            worker.async { [self] in
                do { recorder = try factory() }
                catch {
                    let reason = StopReason.initializationFailed(error as? StartError ?? .ioFailure)
                    lock.lock()
                    initialized = true; recorderStop = reason; sealed = reason
                    commands.removeAll(); outstanding = 0; pendingBytes = 0; scheduled = false
                    lock.unlock()
                    return
                }
                lock.lock(); initialized = true; lock.unlock()
                drain()
            }
        }
        deinit {
            // No main-actor close or join, including an idle session's final FD release.
            if let recorder { worker.async { withExtendedLifetime(recorder) {} } }
        }
        public var status: Status {
            lock.lock(); defer { lock.unlock() }
            return Status(accepting: sealed == nil, initialized: initialized, terminalPersisted: terminalPersisted,
                stopReason: sealed, recorderStopReason: recorderStop, outstandingCommands: outstanding,
                outstandingBytes: pendingBytes, peakCommands: peakCommands, peakBytes: peakBytes,
                recordCount: records, byteCount: bytes)
        }
        public var stopReason: StopReason? { status.stopReason }
        public var recordCount: Int { status.recordCount }
        public var byteCount: Int { status.byteCount }

        /// True means admitted, not persisted. No trace result is operational authority.
        @discardableResult public func bind(transportSessionID: UUID, printerSerialSHA256: String,
                                            receivedAt: Date, receivedUptime: TimeInterval) -> Bool {
            let validSHA = StudioPrinterJobTrace.isSHA256(printerSerialSHA256)
            return admit(.bind(.init(id: transportSessionID, sha: validSHA ? printerSerialSHA256 : "")),
                receipt: .init(date: receivedAt, uptime: receivedUptime), cost: 512, invalid: validSHA ? nil : .invalidBinding)
        }
        @discardableResult public func record(report: Report?, marker: Marker?, receivedAt: Date, receivedUptime: TimeInterval) -> Bool {
            let receipt = Receipt(date: receivedAt, uptime: receivedUptime)
            guard (report != nil) != (marker != nil), report.map(StudioPrinterJobTrace.validReport) ?? true else {
                return admit(.marker(.invalidEnvelope), receipt: receipt, cost: 512, invalid: .invalidFacts)
            }
            // Conservative fixed-field storage budget, never raw or arbitrary strings.
            let cost = report == nil ? 512 : 1_536 + report!.identitySHA256.count * 128
            return admit(report.map(Facts.report) ?? .marker(marker!), receipt: receipt, cost: cost)
        }
        public func retire(reason: RetirementReason, receivedAt: Date, receivedUptime: TimeInterval) {
            let receipt = Receipt(date: receivedAt, uptime: receivedUptime)
            lock.lock()
            guard sealed == nil, firstBinding != nil else { lock.unlock(); return }
            let failure = receiptFailure(receipt)
            seal(failure.map(Terminal.aborted) ?? .retired(reason), reason: failure ?? .retired(reason), receipt: receipt)
            let kick = scheduleIfNeeded(); lock.unlock()
            if kick { worker.async { [self] in drain() } }
        }
        private func admit(_ facts: Facts, receipt: Receipt, cost: Int, invalid: StopReason? = nil) -> Bool {
            lock.lock()
            guard sealed == nil else { lock.unlock(); return false }
            // Reports before binding and the initial unbound invalidation are ignored.
            if case .bind = facts {} else if firstBinding == nil { lock.unlock(); return false }
            var failure = invalid ?? receiptFailure(receipt)
            if case let .bind(binding) = facts, let old = firstBinding,
               old.id != binding.id || old.sha != binding.sha { failure = .bindingChanged }
            if let failure {
                seal(.aborted(failure), reason: failure, receipt: receipt)
                let kick = scheduleIfNeeded(); lock.unlock()
                if kick { worker.async { [self] in drain() } }
                return false
            }
            if case .bind = facts, firstBinding != nil {
                lastAt = receipt.date; lastUptime = receipt.uptime
                lock.unlock(); return true
            }
            guard outstanding < limits.maximumCommands, cost <= limits.maximumBytes - Self.terminalBytes - pendingBytes else {
                seal(.queueLimit, reason: .queueLimit, receipt: receipt)
                let kick = scheduleIfNeeded(); lock.unlock()
                if kick { worker.async { [self] in drain() } }
                return false
            }
            if case let .bind(binding) = facts { firstBinding = binding }
            commands.append(.init(facts: facts, receipt: receipt, bytes: cost))
            outstanding += 1; pendingBytes += cost
            peakCommands = max(peakCommands, outstanding); peakBytes = max(peakBytes, pendingBytes)
            lastAt = receipt.date; lastUptime = receipt.uptime
            let kick = scheduleIfNeeded(); lock.unlock()
            if kick { worker.async { [self] in drain() } }
            return true
        }
        // All helpers below execute with admission lock, except drain itself.
        private func receiptFailure(_ receipt: Receipt) -> StopReason? {
            guard StudioPrinterJobTrace.validDate(receipt.date), receipt.uptime.isFinite,
                  receipt.uptime >= lastUptime, receipt.uptime >= startedUptime, receipt.date >= lastAt else { return .clockRollback }
            guard receipt.uptime - startedUptime < 600, receipt.date.timeIntervalSince(startedAt) < 600 else { return .durationLimit }
            return nil
        }
        private func seal(_ terminal: Terminal, reason: StopReason, receipt: Receipt) {
            sealed = reason
            commands.append(.init(facts: .terminal(terminal), receipt: receipt, bytes: Self.terminalBytes))
            pendingBytes += Self.terminalBytes; peakBytes = max(peakBytes, pendingBytes)
        }
        private func scheduleIfNeeded() -> Bool {
            guard !scheduled else { return false }; scheduled = true; return true
        }
        private func drain() {
            guard let recorder else { return }
            while true {
                lock.lock()
                guard !commands.isEmpty else { scheduled = false; lock.unlock(); return }
                let command = commands.removeFirst()
                lock.unlock()
                var persistedTerminal = false
                switch command.facts {
                case let .bind(binding):
                    recorder.bind(transportSessionID: binding.id, printerSerialSHA256: binding.sha,
                        receivedAt: command.receipt.date, receivedUptime: command.receipt.uptime)
                case let .report(report):
                    recorder.record(report: report, marker: nil, receivedAt: command.receipt.date, receivedUptime: command.receipt.uptime)
                case let .marker(marker):
                    recorder.record(report: nil, marker: marker, receivedAt: command.receipt.date, receivedUptime: command.receipt.uptime)
                case let .terminal(terminal):
                    switch terminal {
                    case let .retired(reason):
                        recorder.retire(reason: reason, receivedAt: command.receipt.date, receivedUptime: command.receipt.uptime)
                        persistedTerminal = recorder.stopReason == .retired(reason)
                    case let .aborted(reason): recorder.abort(reason)
                    case .queueLimit: persistedTerminal = recorder.finishQueueLimit(at: command.receipt.date, uptime: command.receipt.uptime)
                    }
                }
                let snapshot = recorder.snapshot
                lock.lock()
                if case .terminal = command.facts {} else { outstanding -= 1 }
                pendingBytes -= command.bytes
                records = snapshot.recordCount; bytes = snapshot.byteCount; recorderStop = snapshot.stopReason
                terminalPersisted = terminalPersisted || persistedTerminal
                if let reason = snapshot.stopReason {
                    if sealed == nil { sealed = reason }
                    commands.removeAll(); outstanding = 0; pendingBytes = 0; scheduled = false
                    lock.unlock(); return
                }
                lock.unlock()
            }
        }
        /// Internal test barrier only; DeviceStore never waits for a drain.
        func drainForTesting() async {
            await withCheckedContinuation { continuation in worker.async { continuation.resume() } }
        }
    }
    fileprivate static func validReport(_ report: Report) -> Bool {
        let valid = report.presentFields.subtracting(report.invalidFields)
        return report.invalidFields.isSubset(of: report.presentFields)
            && Set(report.identitySHA256.keys) == valid.subtracting([.state])
            && report.identitySHA256.values.allSatisfy(Self.isSHA256)
            && (report.state == nil || valid.contains(.state))
    }
}
