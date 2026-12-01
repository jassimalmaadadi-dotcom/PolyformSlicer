import Darwin
import Foundation
import XCTest
@testable import Studio

final class StudioPrinterJobTraceTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_800_000_000), uptime: TimeInterval = 500
    private let sha = String(repeating: "a", count: 64), session = UUID()
    func testSessionDefaultOffNeverCreatesWorkerDirectoryOrFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("missing-" + UUID().uuidString)
        XCTAssertNil(StudioPrinterJobTrace.Session.startIfEnabled(traceID: UUID(), directory: root,
            startedAt: Date(timeIntervalSince1970: .nan), startedUptime: -.infinity, createPrivateDirectory: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
    func testSessionDirectoryResolutionAndConstructionRunOnlyOnWorker() async throws {
        try await withDirectoryAsync { root in
            let probe = TraceSessionProbe(), date = self.date, uptime = self.uptime
            let resolve: @Sendable () throws -> URL = { probe.noteLookup(); return root }
            XCTAssertNil(StudioPrinterJobTrace.Session.startIfEnabled(traceID: UUID(), directory: resolve,
                startedAt: date, startedUptime: uptime, createPrivateDirectory: true))
            XCTAssertEqual(probe.lookupCount, 0)
            let trace = try XCTUnwrap(StudioPrinterJobTrace.Session.startIfEnabled(enabled: true, traceID: UUID(),
                directory: resolve, startedAt: date, startedUptime: uptime, createPrivateDirectory: true))
            XCTAssertTrue(bind(trace)); trace.retire(reason: .userStopped, receivedAt: date, receivedUptime: uptime)
            await trace.drainForTesting()
            XCTAssertEqual(probe.lookupCount, 1); XCTAssertFalse(probe.lookupOnMain)
            XCTAssertTrue(trace.status.terminalPersisted)
            XCTAssertEqual(try lines(root).compactMap { $0["record_kind"] as? String }, ["bound", "retired"])
        }
    }
    func testSessionByteBudgetIncludesInFlightAndTerminalWithinFileCaps() async throws {
        try await withDirectoryAsync { root in
            let blocked = TraceSessionProbe(), date = self.date, uptime = self.uptime
            let trace = StudioPrinterJobTrace.Session(startedAt: date, startedUptime: uptime,
                limits: .init(maximumCommands: 64, maximumBytes: 4_096)) {
                try StudioPrinterJobTrace(traceID: UUID(), directory: root, startedAt: date, startedUptime: uptime,
                    reservesTerminal: true, writer: blocked.write)
            }
            defer { blocked.release() }
            XCTAssertTrue(bind(trace)); await waitForBlocked(blocked)
            for _ in 0..<3 { XCTAssertTrue(trace.record(report: nil, marker: .nonJob, receivedAt: date, receivedUptime: uptime)) }
            XCTAssertFalse(trace.record(report: nil, marker: .malformed, receivedAt: date, receivedUptime: uptime))
            let status = trace.status
            XCTAssertEqual(status.outstandingCommands, 4); XCTAssertEqual(status.outstandingBytes, 4_096)
            XCTAssertEqual(status.peakBytes, 4_096); XCTAssertEqual(status.stopReason, .queueLimit)
            XCTAssertFalse(status.terminalPersisted)
            blocked.release(); await trace.drainForTesting()
            XCTAssertEqual(try lines(root).compactMap { $0["record_kind"] as? String }, ["bound", "non_job", "non_job", "non_job", "queue_limit"])
            XCTAssertEqual(trace.status.recorderStopReason, .queueLimit); XCTAssertTrue(trace.status.terminalPersisted)
            XCTAssertEqual(trace.status.outstandingBytes, 0); XCTAssertLessThanOrEqual(trace.byteCount, 1_048_576)
        }
    }
    func testSessionOverflowTerminalUsesReservedLastRecordWithoutExceedingCaps() async throws {
        try await withDirectoryAsync { root in
            let blocked = TraceSessionProbe(), date = self.date, uptime = self.uptime
            let trace = StudioPrinterJobTrace.Session(startedAt: date, startedUptime: uptime,
                limits: .init(maximumCommands: 1, maximumBytes: 4_096)) {
                try StudioPrinterJobTrace(traceID: UUID(), directory: root, startedAt: date, startedUptime: uptime,
                    limits: .init(maximumDuration: 600, maximumRecords: 2, maximumBytes: 4_096), reservesTerminal: true, writer: blocked.write)
            }
            defer { blocked.release() }
            XCTAssertTrue(bind(trace)); await waitForBlocked(blocked)
            XCTAssertFalse(trace.record(report: nil, marker: .nonJob, receivedAt: date, receivedUptime: uptime))
            blocked.release(); await trace.drainForTesting()
            XCTAssertEqual(trace.recordCount, 2); XCTAssertLessThanOrEqual(trace.byteCount, 4_096)
            XCTAssertTrue(trace.status.terminalPersisted)
            XCTAssertEqual(try lines(root).compactMap { $0["record_kind"] as? String }, ["bound", "queue_limit"])
        }
    }
    func testSessionRejectsSensitiveFactsBeforeQueueAdmissionAndNeverRebinds() async throws {
        try await withDirectoryAsync { root in
            let date = self.date, uptime = self.uptime
            let trace = StudioPrinterJobTrace.Session(startedAt: date, startedUptime: uptime) {
                try StudioPrinterJobTrace(traceID: UUID(), directory: root, startedAt: date, startedUptime: uptime, reservesTerminal: true)
            }
            XCTAssertTrue(bind(trace))
            let report = StudioPrinterJobTrace.Report(messageKind: .full, presentFields: [.jobName], invalidFields: [],
                identitySHA256: [.jobName: "SYNTHETIC-RAW-SECRET"], state: nil)
            XCTAssertFalse(trace.record(report: report, marker: nil, receivedAt: date, receivedUptime: uptime))
            XCTAssertEqual(trace.stopReason, .invalidFacts)
            XCTAssertFalse(bind(trace)); await trace.drainForTesting()
            XCTAssertEqual(trace.status.recorderStopReason, .invalidFacts); XCTAssertEqual(trace.recordCount, 1)
            let row = try XCTUnwrap(lines(root).first)
            XCTAssertEqual(row["record_kind"] as? String, "bound")
            let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("SYNTHETIC-RAW-SECRET"))
        }
    }
    func testSessionDelayedFactoryFailureDoesNotPretendRetirementWasPersisted() async throws {
        let blocked = TraceSessionProbe(), date = self.date, uptime = self.uptime
        let trace = StudioPrinterJobTrace.Session(startedAt: date, startedUptime: uptime) {
            blocked.park(); throw StudioPrinterJobTrace.StartError.fileExists
        }
        defer { blocked.release() }
        await waitForBlocked(blocked)
        XCTAssertTrue(bind(trace)); trace.retire(reason: .userStopped, receivedAt: date, receivedUptime: uptime)
        XCTAssertEqual(trace.stopReason, .retired(.userStopped)); XCTAssertFalse(trace.status.terminalPersisted)
        blocked.release(); await trace.drainForTesting()
        XCTAssertEqual(trace.status.recorderStopReason, .initializationFailed(.fileExists))
        XCTAssertEqual(trace.stopReason, .initializationFailed(.fileExists)); XCTAssertFalse(trace.status.terminalPersisted)
        XCTAssertEqual(trace.status.outstandingCommands, 0); XCTAssertEqual(trace.recordCount, 0)
    }
    private func withDirectoryAsync(_ body: (URL) async throws -> Void) async throws {
        let path = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil)); defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent("job-trace-async-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }; try await body(root)
    }
    private func bind(_ trace: StudioPrinterJobTrace.Session) -> Bool {
        trace.bind(transportSessionID: session, printerSerialSHA256: sha, receivedAt: date, receivedUptime: uptime)
    }
    private func waitForBlocked(_ probe: TraceSessionProbe) async {
        for _ in 0..<2_000 {
            if probe.isBlocked { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Synthetic trace worker did not enter the deliberate barrier.")
    }
    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let path = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil)); defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent("job-trace-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }; try body(root)
    }
    private func make(_ root: URL, id: UUID = UUID(), limits: StudioPrinterJobTrace.Limits = .production) throws -> StudioPrinterJobTrace {
        try StudioPrinterJobTrace(traceID: id, directory: root, startedAt: date, startedUptime: uptime, limits: limits)
    }
    private func bind(_ trace: StudioPrinterJobTrace) -> Bool {
        trace.bind(transportSessionID: session, printerSerialSHA256: sha, receivedAt: date, receivedUptime: uptime)
    }
    private func report() -> StudioPrinterJobTrace.Report {
        .init(messageKind: .delta, presentFields: [.jobID, .taskID, .jobName, .gcodeFile, .state], invalidFields: [.gcodeFile],
            identitySHA256: [.jobID: sha, .taskID: String(repeating: "b", count: 64), .jobName: String(repeating: "c", count: 64)], state: .running)
    }
    private func lines(_ root: URL) throws -> [[String: Any]] {
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        return try XCTUnwrap(files.first).readData().split(separator: 10).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
    }
    func testDefaultOffDoesNoIOEvenForInvalidDirectoryAndClock() throws {
        let missing = URL(fileURLWithPath: "/nonexistent/job-trace-" + UUID().uuidString)
        XCTAssertNil(try StudioPrinterJobTrace.startIfEnabled(traceID: UUID(), directory: missing,
            startedAt: Date(timeIntervalSince1970: .nan), startedUptime: -.infinity))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        try withDirectory { root in
            XCTAssertNil(try StudioPrinterJobTrace.startIfEnabled(traceID: UUID(), directory: root, startedAt: date, startedUptime: uptime))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        }
    }
    func testExclusiveUUIDFileIsOwnedPrivateAndNeverOverwrittenOrResumed() throws {
        try withDirectory { root in
            let id = UUID(), trace = try make(root, id: id)
            XCTAssertTrue(bind(trace))
            let file = root.appendingPathComponent("job-trace-\(id.uuidString.lowercased()).jsonl"), before = try Data(contentsOf: file)
            var info = stat(); XCTAssertEqual(lstat(file.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o7777, 0o600); XCTAssertEqual(info.st_uid, geteuid()); XCTAssertEqual(info.st_nlink, 1)
            XCTAssertThrowsError(try make(root, id: id)) { XCTAssertEqual($0 as? StudioPrinterJobTrace.StartError, .fileExists) }
            XCTAssertEqual(try Data(contentsOf: file), before)
            trace.retire(reason: .userStopped, receivedAt: date, receivedUptime: uptime)
            XCTAssertThrowsError(try make(root, id: id)); XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
        }
    }
    func testExactAllowlistedJSONPreservesMessagePresenceInvalidityAndHashes() throws {
        try withDirectory { root in
            let trace = try make(root); XCTAssertTrue(bind(trace))
            XCTAssertTrue(trace.record(report: report(), marker: nil, receivedAt: date.addingTimeInterval(1.25), receivedUptime: uptime + 1.25))
            let rows = try lines(root), row = rows[1]
            XCTAssertEqual(Set(row.keys), ["schema_version", "trace_id", "transport_session_id", "printer_serial_sha256", "received_at", "received_uptime", "trace_started_at", "trace_started_uptime",
                "elapsed_seconds", "record_kind", "message_kind", "present_fields", "invalid_fields", "identity_sha256", "state", "state_allowed", "retirement_reason"])
            XCTAssertEqual(row["transport_session_id"] as? String, session.uuidString.lowercased()); XCTAssertEqual(row["printer_serial_sha256"] as? String, sha)
            XCTAssertEqual(row["record_kind"] as? String, "report"); XCTAssertEqual(row["message_kind"] as? String, "delta")
            XCTAssertEqual(row["present_fields"] as? [String], ["gcode_file", "gcode_state", "job_id", "subtask_name", "task_id"])
            XCTAssertEqual(row["invalid_fields"] as? [String], ["gcode_file"])
            XCTAssertEqual(row["identity_sha256"] as? [String: String], ["job_id": sha, "task_id": String(repeating: "b", count: 64), "subtask_name": String(repeating: "c", count: 64)])
            XCTAssertEqual(row["state"] as? String, "RUNNING"); XCTAssertEqual(row["state_allowed"] as? Bool, true)
            XCTAssertEqual(row["elapsed_seconds"] as? Double, 1.25); XCTAssertEqual(row["received_at"] as? String, "2027-01-15T08:00:01.250Z")
            XCTAssertEqual(row["received_uptime"] as? Double, 501.25); XCTAssertEqual(row["trace_started_uptime"] as? Double, 500)
            XCTAssertEqual(row["trace_started_at"] as? String, "2027-01-15T08:00:00.000Z")
            XCTAssertTrue(row["retirement_reason"] is NSNull); XCTAssertEqual(trace.recordCount, 2)
        }
    }
    func testUsableUnknownStateIsDistinctFromInvalidAndAbsentState() throws {
        try withDirectory { root in
            let trace = try make(root); XCTAssertTrue(bind(trace))
            for (present, invalid) in [(Set<StudioPrinterJobTrace.Field>([.state]), Set<StudioPrinterJobTrace.Field>()),
                                       (Set([.state]), Set([.state])), (Set(), Set())] {
                let report = StudioPrinterJobTrace.Report(messageKind: .full, presentFields: present, invalidFields: invalid, identitySHA256: [:], state: nil)
                XCTAssertTrue(trace.record(report: report, marker: nil, receivedAt: date, receivedUptime: uptime))
            }
            let rows = try lines(root)
            XCTAssertEqual(rows[1]["present_fields"] as? [String], ["gcode_state"]); XCTAssertEqual(rows[1]["invalid_fields"] as? [String], [])
            XCTAssertEqual(rows[2]["invalid_fields"] as? [String], ["gcode_state"]); XCTAssertEqual(rows[3]["present_fields"] as? [String], [])
            for row in rows.dropFirst() { XCTAssertTrue(row["state"] is NSNull); XCTAssertEqual(row["state_allowed"] as? Bool, false) }
        }
    }
    func testEveryFixedMarkerHasNoReportOrBorrowedIdentityFields() throws {
        try withDirectory { root in
            let trace = try make(root); XCTAssertTrue(bind(trace))
            let markers: [StudioPrinterJobTrace.Marker] = [.nonJob, .malformed, .missingFullStatus, .unsupportedStatus, .messageTooLarge, .tooDeep, .invalidEnvelope]
            for marker in markers { XCTAssertTrue(trace.record(report: nil, marker: marker, receivedAt: date, receivedUptime: uptime)) }
            let rows = try lines(root)
            XCTAssertEqual(rows.dropFirst().compactMap { $0["record_kind"] as? String }, markers.map(\.rawValue))
            for row in rows.dropFirst() {
                XCTAssertTrue(row["message_kind"] is NSNull); XCTAssertTrue(row["state"] is NSNull)
                XCTAssertEqual(row["present_fields"] as? [String], []); XCTAssertEqual(row["identity_sha256"] as? [String: String], [:])
            }
        }
    }
    func testInitialUnboundRetirementIsIgnoredButBoundRetirementNeverRebinds() throws {
        try withDirectory { root in
            let trace = try make(root)
            trace.retire(reason: .localInvalidation, receivedAt: date.addingTimeInterval(-1), receivedUptime: uptime - 1)
            XCTAssertNil(trace.stopReason); XCTAssertEqual(trace.recordCount, 0)
            XCTAssertTrue(bind(trace)); trace.retire(reason: .transportDisconnected, receivedAt: date, receivedUptime: uptime)
            XCTAssertEqual(trace.stopReason, .retired(.transportDisconnected))
            XCTAssertFalse(trace.bind(transportSessionID: UUID(), printerSerialSHA256: sha, receivedAt: date, receivedUptime: uptime))
            XCTAssertFalse(trace.record(report: nil, marker: .nonJob, receivedAt: date, receivedUptime: uptime))
            XCTAssertEqual(trace.recordCount, 2); XCTAssertEqual(try lines(root)[1]["retirement_reason"] as? String, "transport_disconnected")
        }
    }
    func testBindingIsIdempotentOnlyForExactFirstSessionAndSHA() throws {
        for changeSerial in [false, true] {
            try withDirectory { root in
                let trace = try make(root); XCTAssertTrue(bind(trace)); XCTAssertTrue(bind(trace)); XCTAssertEqual(trace.recordCount, 1)
                XCTAssertFalse(trace.bind(transportSessionID: changeSerial ? session : UUID(),
                    printerSerialSHA256: changeSerial ? String(repeating: "b", count: 64) : sha, receivedAt: date, receivedUptime: uptime))
                XCTAssertEqual(trace.stopReason, .bindingChanged); XCTAssertEqual(try lines(root).count, 1)
            }
        }
    }
    func testDurationRecordAndByteCeilingsStopWithoutExceedingBounds() throws {
        try withDirectory { root in
            let trace = try make(root, limits: .init(maximumDuration: 2, maximumRecords: 2_000, maximumBytes: 1_048_576)); XCTAssertTrue(bind(trace))
            XCTAssertTrue(trace.record(report: nil, marker: .nonJob, receivedAt: date.addingTimeInterval(1), receivedUptime: uptime + 1))
            XCTAssertFalse(trace.record(report: nil, marker: .nonJob, receivedAt: date.addingTimeInterval(2), receivedUptime: uptime + 2))
            XCTAssertEqual(trace.stopReason, .durationLimit); XCTAssertEqual(try lines(root).count, 2)
        }
        try withDirectory { root in
            let trace = try make(root, limits: .init(maximumDuration: 600, maximumRecords: 2, maximumBytes: 1_048_576)); XCTAssertTrue(bind(trace))
            XCTAssertTrue(trace.record(report: nil, marker: .nonJob, receivedAt: date, receivedUptime: uptime))
            XCTAssertFalse(trace.record(report: nil, marker: .malformed, receivedAt: date, receivedUptime: uptime))
            XCTAssertEqual(trace.stopReason, .recordLimit); XCTAssertEqual(try lines(root).count, 2)
        }
        try withDirectory { root in
            let trace = try make(root, limits: .init(maximumDuration: 600, maximumRecords: 2_000, maximumBytes: 600)); XCTAssertTrue(bind(trace))
            XCTAssertFalse(trace.record(report: report(), marker: nil, receivedAt: date, receivedUptime: uptime))
            XCTAssertEqual(trace.stopReason, .byteLimit); XCTAssertLessThanOrEqual(trace.byteCount, 600)
            XCTAssertEqual(try lines(root).count, 1)
        }
    }
    func testWallRollbackUptimeRollbackAndInvalidClockFailClosed() throws {
        for change in 0...2 {
            try withDirectory { root in
                let trace = try make(root); XCTAssertTrue(bind(trace))
                let wall = change == 0 ? date.addingTimeInterval(-1) : change == 2 ? Date(timeIntervalSince1970: .nan) : date
                XCTAssertFalse(trace.record(report: nil, marker: .nonJob, receivedAt: wall, receivedUptime: change == 1 ? uptime - 1 : uptime))
                XCTAssertEqual(trace.stopReason, .clockRollback); XCTAssertEqual(try lines(root).count, 1)
            }
        }
        try withDirectory { root in
            let trace = try make(root); XCTAssertTrue(bind(trace))
            XCTAssertFalse(trace.bind(transportSessionID: session, printerSerialSHA256: sha,
                receivedAt: date.addingTimeInterval(-1), receivedUptime: uptime))
            XCTAssertEqual(trace.stopReason, .clockRollback); XCTAssertEqual(try lines(root).count, 1)
        }
    }
    func testRawSensitiveValuesCannotEnterFileAndInvalidFactsDoNotThrow() throws {
        let secret = "SYNTHETIC-RAW-SERIAL-password-token-name-code-error"
        try withDirectory { root in
            let trace = try make(root); XCTAssertTrue(bind(trace))
            let invalid = StudioPrinterJobTrace.Report(messageKind: .full, presentFields: [.jobName], invalidFields: [], identitySHA256: [.jobName: secret], state: nil)
            XCTAssertFalse(trace.record(report: invalid, marker: nil, receivedAt: date, receivedUptime: uptime))
            XCTAssertEqual(trace.stopReason, .invalidFacts)
            let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(secret))
            XCTAssertEqual(try lines(root).count, 1)
        }
        XCTAssertNil(StudioPrinterJobTrace.State(rawValue: secret)); XCTAssertNil(StudioPrinterJobTrace.State(rawValue: "running"))
    }
    func testInjectedPartialWriteFailureStopsPermanentlyWithoutThrowing() throws {
        try withDirectory { root in
            var calls = 0
            let trace = try StudioPrinterJobTrace(traceID: UUID(), directory: root, startedAt: date, startedUptime: uptime,
                writer: { fd, bytes, count in calls += 1; if calls == 1 { return Darwin.write(fd, bytes, min(8, count)) }; errno = EIO; return -1 })
            XCTAssertFalse(bind(trace)); XCTAssertEqual(trace.stopReason, .ioFailure)
            XCTAssertFalse(trace.record(report: nil, marker: .nonJob, receivedAt: date, receivedUptime: uptime))
            XCTAssertEqual(calls, 2); XCTAssertEqual(trace.recordCount, 0)
            let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
            XCTAssertEqual(try Data(contentsOf: file).count, 8)
        }
    }
    func testUnsafeDirectoryAndTamperedFileFailClosed() throws {
        try withDirectory { root in
            XCTAssertEqual(chmod(root.path, 0o777), 0); XCTAssertThrowsError(try make(root)); XCTAssertEqual(chmod(root.path, 0o700), 0)
            let trace = try make(root); XCTAssertTrue(bind(trace))
            let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
            XCTAssertEqual(chmod(file.path, 0o644), 0)
            XCTAssertFalse(trace.record(report: nil, marker: .nonJob, receivedAt: date, receivedUptime: uptime))
            XCTAssertEqual(trace.stopReason, .unsafeFile); XCTAssertEqual(try lines(root).count, 1)
        }
    }
    func testInconsistentFactsStopWithoutAppendingOrReusingOldMessage() throws {
        try withDirectory { root in
            let trace = try make(root); XCTAssertTrue(bind(trace))
            XCTAssertFalse(trace.record(report: report(), marker: .malformed, receivedAt: date, receivedUptime: uptime))
            XCTAssertEqual(trace.stopReason, .invalidFacts); XCTAssertEqual(try lines(root).count, 1)
        }
        try withDirectory { root in
            let trace = try make(root); XCTAssertTrue(bind(trace))
            let invalid = StudioPrinterJobTrace.Report(messageKind: .full, presentFields: [], invalidFields: [.jobID], identitySHA256: [:], state: nil)
            XCTAssertFalse(trace.record(report: invalid, marker: nil, receivedAt: date, receivedUptime: uptime)); XCTAssertEqual(trace.stopReason, .invalidFacts)
        }
    }
}
private extension URL { func readData() throws -> Data { try Data(contentsOf: self) } }

private final class TraceSessionProbe: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var calls = 0, blocked = false, released = false, lookups = 0, onMain = false
    var lookupCount: Int { lock.lock(); defer { lock.unlock() }; return lookups }
    var lookupOnMain: Bool { lock.lock(); defer { lock.unlock() }; return onMain }
    func noteLookup() { lock.lock(); lookups += 1; onMain = Thread.isMainThread; lock.unlock() }
    var isBlocked: Bool { lock.lock(); defer { lock.unlock() }; return blocked }
    func park() { lock.lock(); blocked = true; lock.unlock(); gate.wait() }
    func release() {
        lock.lock(); let signal = !released; released = true; lock.unlock()
        if signal { gate.signal() }
    }
    func write(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
        lock.lock(); calls += 1; let first = calls == 1; lock.unlock()
        if first { park() }
        return Darwin.write(fd, bytes, count)
    }
}
