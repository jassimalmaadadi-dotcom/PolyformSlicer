import Foundation
import XCTest
@testable import Studio

@MainActor private final class AuthorityManualBackgroundGrace: StudioPrinterBackgroundGrace {
    private var deadline: TimeInterval?
    private var expiration: (@MainActor () -> Void)?
    private(set) var now: TimeInterval = 0
    private(set) var begins = 0
    var deny = false
    func expireEarly() { let callback = expiration; expiration = nil; deadline = nil; callback?() }
    func begin(expired: @escaping @MainActor () -> Void) -> Bool {
        begins += 1
        guard !deny else { return false }
        deadline = now + 25; expiration = expired; return true
    }
    func end() { deadline = nil; expiration = nil }
    func advance(_ seconds: TimeInterval) {
        now += seconds
        if let deadline, now >= deadline { let callback = expiration; self.deadline = nil; expiration = nil; callback?() }
    }
    func captureExpiration() -> (@MainActor () -> Void)? { expiration }
}
private final class AuthorityGraceReceiptClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 10
    func set(_ time: TimeInterval) { lock.lock(); value = time; lock.unlock() }
    func now() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return value }
    func receipt() -> StudioDeviceStore.TransportReceipt {
        lock.lock(); value += 1; let timestamp = value; lock.unlock()
        return .init(receivedAt: Date(timeIntervalSince1970: timestamp), receivedUptime: timestamp)
    }
}
final class AuthorityGraceTransport: StudioLANTransport {
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    var verifiedCertificateChain: [Data]? { [Data([1])] }
    private(set) var connections = 0
    private(set) var disconnects = 0
    private(set) var commands = 0
    var acknowledges = false
    var projectReply: ((String) -> [String: Any]?)?
    var onProjectCommand: (([String: Any]) -> Void)?
    private(set) var statusRequests = 0
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { connections += 1; callback = event }
    func disconnect() { disconnects += 1 }
    var onStatusRequest: (() -> Void)?
    func requestFullStatus() { statusRequests += 1; onStatusRequest?() }
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) {
        commands += 1
        guard acknowledges,
              let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let print = root["print"] as? [String: Any], let sequence = print["sequence_id"] as? String else {
            completion(false); return
        }
        completion(true)
        onProjectCommand?(print)
        let payload: [String: Any]?
        if let projectReply { payload = projectReply(sequence) }
        else { payload = ["command": "project_file", "sequence_id": sequence, "result": "success"] }
        guard let payload else { return }
        let reply = ["print": payload]
        if let data = try? JSONSerialization.data(withJSONObject: reply) { callback?(.message(data)) }
    }
    func h2cReport(model: String = "O1C2", diameter: Double = 0.4, subscribe: Bool = false) {
        if subscribe { callback?(.subscribed) }
        let print: [String: Any] = ["command": "push_status", "msg": 0, "printer_type": model,
            "gcode_state": "IDLE", "fun": "1000000000000000",
            "ams": ["ams_exist_bits": "1", "tray_exist_bits": "8", "ams": [
                ["id": "0", "info": "3", "tray": [["id": "3", "tray_info_idx": "GFA00", "tray_type": "PLA", "tray_color": "FF0000FF"]]]]],
            "device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                       "nozzle": ["info": [["id": 0, "diameter": diameter, "type": "HS01", "stat": 0, "wear": 0]]]]]
        if let data = try? JSONSerialization.data(withJSONObject: ["print": print]) { callback?(.message(data)) }
    }
    func deltaReport(state: String) {
        callback?(.message(Data("{\"print\":{\"command\":\"push_status\",\"msg\":1,\"gcode_state\":\"\(state)\"}}".utf8)))
    }
    func unsolicitedProjectReply(result: String) {
        callback?(.message(Data("{\"print\":{\"command\":\"project_file\",\"sequence_id\":\"1\",\"result\":\"\(result)\"}}".utf8)))
    }
    func rackReport(_ printer: StudioRackPrinter, compatible: Bool = true) {
        callback?(.subscribed)
        let station = printer == .h3c ? 32 : 33
        let body: [String: Any] = ["print": [
            "command": "push_status", "msg": 0, "printer_type": printer == .h3c ? "N10" : "N11", "gcode_state": "IDLE",
            "device": ["holder": ["stat": 0, "info2": printer == .h3c ? 131 : 133],
                "extruder": ["state": 1, "info": [["id": 0]]],
                "nozzle": ["exist": 1 << 18, "hc": 4, "state": 0, "info": [["id": 18, "addr_id": 2, "diameter": 0.4,
                    "type": "HS01", "stat": printer == .h3c ? 32 : compatible ? 128 : 0, "snow": (station << 8) | (compatible ? 2 : 3)]]]],
            "ams": ["ams_exist_bits": printer == .h3c ? "2000" : "4000",
                "tray_exist_bits": printer == .h3c ? "40000000" : "8000000000",
                "ams": [["id": String(station), "info": printer == .h3c ? "e06" : "e07",
                    "tray": [["id": "2", "tray_type": "PLA", "tray_info_idx": "GFA00", "tray_color": "EBEBEBFF"]]]]]
        ]]
        if let data = try? JSONSerialization.data(withJSONObject: body) { callback?(.message(data)) }
    }

    func fullReport(state: String = "IDLE", file: String? = nil, model: String = "C12", subtaskID: String? = nil,
                    subscribe: Bool = true, inventory: [String: Any] = [:]) {
        if subscribe { callback?(.subscribed) }
        var print: [String: Any] = ["command": "push_status", "msg": 0, "printer_type": model, "gcode_state": state]
        print.merge(inventory) { status, _ in status }
        if let file { print["gcode_file"] = file }
        if let subtaskID { print["subtask_id"] = subtaskID }
        if let data = try? JSONSerialization.data(withJSONObject: ["print": print]) { callback?(.message(data)) }
    }

    func versionOnlyMiniProjects() {
        callback?(.subscribed)
        callback?(.message(Data(StudioDeviceUIFixture.a1MiniAMS.utf8)))
        callback?(.message(Data(StudioDeviceUIFixture.a1MiniProjects.utf8)))
    }

    func versionOnlyA1Report() {
        callback?(.subscribed)
        let idle = StudioDeviceUIFixture.a1CapturedStatus.replacingOccurrences(of: #""gcode_state":"RUNNING""#,
                                                                               with: #""gcode_state":"IDLE""#)
        callback?(.message(Data(idle.utf8)))
        callback?(.message(Data(StudioDeviceUIFixture.a1CapturedVersion.utf8)))
    }
}
@MainActor final class StudioBackgroundGraceAuthorityTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out waiting for synthetic report"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    @MainActor private final class Harness {
        let first = AuthorityGraceTransport(), second = AuthorityGraceTransport()
        let grace = AuthorityManualBackgroundGrace()
        let clock = AuthorityGraceReceiptClock()
        let send = StudioPrintSendActivity()
        let device: StudioDeviceStore
        let alerts: StudioPrintAlerts
        init(alertsEnabled: Bool = false) {
            let first = self.first, second = self.second, clock = self.clock
            var attempts = 0
            device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), makeTransport: {
                defer { attempts += 1 }; return attempts == 0 ? first : second
            }, uptime: { clock.now() }, receiptClock: { clock.receipt() }, modelHistory: .fixture(session: UUID()))
            let defaults = UserDefaults(suiteName: "net012-fixture-" + UUID().uuidString)!
            defaults.set(alertsEnabled, forKey: "printAlerts.enabled")
            alerts = StudioPrintAlerts(defaults: defaults, center: nil, backgroundGrace: grace)
            alerts.bind(device)
        }
        func leave() { device.sceneEnteredBackground(); alerts.leaveScreen { self.send.closeWhenIdle { self.device.enteredBackground() } } }
        func enter() { send.returnedToScreen(); alerts.returnToScreen(); device.enteredForeground() }
    }
    private func connectedHarness(alertsEnabled: Bool = false, state: String = "IDLE") async throws -> Harness {
        let h = Harness(alertsEnabled: alertsEnabled)
        XCTAssertTrue(h.device.connect(name: "Synthetic printer", host: "192.168.1.10", serial: "31BTEST000001", accessCode: "test-only", remember: false))
        h.first.fullReport(state: state)
        try await waitUntil { h.device.phase == .connected }
        await settleDeviceIdentityFixture(h.device)
        return h
    }
    func testIdleShortReturnKeepsSessionWithoutReconnectOrCommand() async throws {
        let h = try await connectedHarness()
        h.leave(); XCTAssertEqual(h.grace.begins, 1); h.grace.advance(10); h.enter()
        XCTAssertEqual(h.device.phase, .connected); XCTAssertEqual(h.first.disconnects, 0)
        XCTAssertEqual(h.first.connections, 1); XCTAssertEqual(h.second.connections, 0)
        XCTAssertEqual(h.second.disconnects, 0); XCTAssertEqual(h.first.commands + h.second.commands, 0)
    }
    func testExpiredGraceRequiresFreshBaselineBeforeCommands() async throws {
        let h = try await connectedHarness()
        h.leave(); h.grace.advance(60)
        XCTAssertEqual(h.device.phase, .suspended); XCTAssertEqual(h.first.disconnects, 1)
        h.enter(); XCTAssertEqual(h.second.connections, 1)
        XCTAssertNil(h.device.snapshot); XCTAssertFalse(h.device.canSendControlCommands)
        h.second.fullReport(); try await waitUntil { h.device.phase == .connected }
        XCTAssertNotNil(h.device.snapshot); XCTAssertEqual(h.first.commands + h.second.commands, 0)
    }
    func testOldExpiryCannotSuspendReplacementAfterReturn() async throws {
        let h = try await connectedHarness()
        h.leave(); let staleExpiry = try XCTUnwrap(h.grace.captureExpiration()); h.enter()
        h.device.disconnect()
        XCTAssertTrue(h.device.connect(name: "Another synthetic printer", host: "192.168.1.11", serial: "31BTEST000002", accessCode: "test-only", remember: false))
        h.second.fullReport(); try await waitUntil { h.device.phase == .connected }
        h.leave(); XCTAssertEqual(h.grace.begins, 2)
        staleExpiry()
        XCTAssertEqual(h.device.endpoint?.serial, "31BTEST000002")
        XCTAssertEqual(h.device.phase, .connected); XCTAssertEqual(h.second.disconnects, 0)
        XCTAssertEqual(h.first.commands + h.second.commands, 0)
        h.grace.advance(25); XCTAssertEqual(h.device.phase, .suspended)
    }
    func testPrintAlertGraceStillExpiresOnce() async throws {
        let h = try await connectedHarness(alertsEnabled: true, state: "RUNNING")
        h.leave(); XCTAssertEqual(h.grace.begins, 1)
        h.grace.advance(24); XCTAssertEqual(h.device.phase, .connected)
        h.grace.advance(1); XCTAssertEqual(h.device.phase, .suspended)
        XCTAssertEqual(h.first.disconnects, 1); XCTAssertEqual(h.first.commands, 0)
    }
    func testPrintSendDefersCloseAndReturnCancelsPendingClose() async throws {
        let h = try await connectedHarness(), sendID = UUID()
        h.send.began(sendID); h.leave(); h.grace.advance(60)
        XCTAssertTrue(h.send.hasPendingClose); XCTAssertEqual(h.device.phase, .connected)
        h.enter(); h.send.ended(sendID)
        XCTAssertFalse(h.send.hasPendingClose); XCTAssertEqual(h.device.phase, .connected)
        XCTAssertEqual(h.first.commands + h.second.commands, 0)
    }
    func testDeniedLeaseImmediatelySuspendsAndRequiresNewBaseline() async throws {
        let h = try await connectedHarness()
        h.grace.deny = true
        h.leave()
        XCTAssertEqual(h.grace.begins, 1)
        XCTAssertEqual(h.first.disconnects, 1)
        XCTAssertEqual(h.device.phase, .suspended)
        h.enter()
        XCTAssertNil(h.device.snapshot)
        XCTAssertFalse(h.device.canSendControlCommands)
        XCTAssertEqual(h.second.connections, 1)
        XCTAssertEqual(h.first.commands + h.second.commands, 0)
    }
    func testEarlyExpiryClosesOnceAndLateCallbackIsHarmless() async throws {
        let h = try await connectedHarness()
        h.leave()
        let stale = try XCTUnwrap(h.grace.captureExpiration())
        h.grace.expireEarly()
        XCTAssertEqual(h.first.disconnects, 1)
        XCTAssertEqual(h.device.phase, .suspended)
        stale()
        XCTAssertEqual(h.first.disconnects, 1)
        h.enter()
        XCTAssertNil(h.device.snapshot)
        XCTAssertFalse(h.device.canSendControlCommands)
        XCTAssertEqual(h.first.commands + h.second.commands, 0)
    }
    func testDuplicateBackgroundDoesNotRenewLeaseOrCloseEarly() async throws {
        let h = try await connectedHarness()
        h.leave()
        h.grace.advance(10)
        h.leave()
        XCTAssertEqual(h.grace.begins, 1)
        XCTAssertEqual(h.first.disconnects, 0)
        h.grace.advance(15)
        XCTAssertEqual(h.first.disconnects, 1)
        XCTAssertEqual(h.device.phase, .suspended)
        XCTAssertEqual(h.first.commands + h.second.commands, 0)
    }
    func testPendingSendFinishesAfterExpiryAndThenCloses() async throws {
        let h = try await connectedHarness(), sendID = UUID()
        h.send.began(sendID)
        h.leave()
        h.grace.advance(25)
        XCTAssertTrue(h.send.hasPendingClose)
        XCTAssertEqual(h.first.disconnects, 0)
        h.send.ended(sendID)
        XCTAssertFalse(h.send.hasPendingClose)
        XCTAssertEqual(h.first.disconnects, 1)
        XCTAssertEqual(h.device.phase, .suspended)
        XCTAssertEqual(h.first.commands + h.second.commands, 0)
    }

    func testGraceReturnRequiresNewFullReportBeforeCommands() async throws {
        let h = try await connectedHarness()
        h.leave()
        XCTAssertFalse(h.device.statusIsFresh)
        XCTAssertFalse(h.device.canSendControlCommands)
        XCTAssertNotNil(h.device.existingLocalPrintSession())
        h.first.fullReport(state: "RUNNING")
        try await waitUntil { h.device.snapshot?.state == "RUNNING" }
        XCTAssertFalse(h.device.canSendControlCommands)
        do {
            _ = try await h.device.sendControlCommand(["command": "gcode_line", "param": "G28"], awaitReply: false)
            XCTFail("Background command was admitted")
        } catch {}
        XCTAssertEqual(h.first.commands, 0)
        h.clock.set(30)
        h.enter()
        let count = h.first.statusRequests
        XCTAssertGreaterThanOrEqual(count, 1)
        h.enter()
        XCTAssertEqual(h.first.statusRequests, count)
        XCTAssertFalse(h.device.canSendControlCommands)
        h.clock.set(40)
        h.first.fullReport()
        try await waitUntil { h.device.canSendControlCommands }
        XCTAssertEqual(h.first.connections, 1)
        XCTAssertEqual(h.first.commands + h.second.commands, 0)
    }

    func testLateOldFullReportDoesNotRestoreForegroundAuthority() async throws {
        let h = try await connectedHarness()
        h.clock.set(20); h.leave()
        h.clock.set(30); h.enter()
        // Receipt represents an earlier queued report, applied after return.
        h.clock.set(25); h.first.fullReport(state: "RUNNING")
        try await waitUntil { h.device.snapshot?.state == "RUNNING" }
        XCTAssertFalse(h.device.canSendControlCommands)
        XCTAssertFalse(h.device.statusIsFresh)
        XCTAssertEqual(h.first.commands, 0)
        h.clock.set(40); h.first.fullReport(state: "IDLE")
        try await waitUntil { h.device.canSendControlCommands }
        XCTAssertEqual(h.first.commands, 0)
    }
    func testOldSessionReportCannotUnlockReplacement() async throws {
        let h = try await connectedHarness()
        h.clock.set(20); h.leave(); h.grace.advance(25)
        h.clock.set(30); h.enter()
        XCTAssertFalse(h.device.canSendControlCommands)
        h.clock.set(40); h.first.fullReport(state: "RUNNING")
        h.second.fullReport(state: "IDLE")
        try await waitUntil { h.device.canSendControlCommands }
        XCTAssertEqual(h.device.snapshot?.state, "IDLE")
        XCTAssertEqual(h.first.commands + h.second.commands, 0)
    }

    func testDeltaAfterForegroundDoesNotRestoreAuthority() async throws {
        let h = try await connectedHarness()
        h.clock.set(20); h.leave(); h.clock.set(30); h.enter()
        h.clock.set(40); h.first.deltaReport(state: "RUNNING")
        try await waitUntil { h.device.snapshot?.state == "RUNNING" }
        XCTAssertFalse(h.device.canSendControlCommands)
        XCTAssertFalse(h.device.statusIsFresh)
        XCTAssertEqual(h.first.commands, 0)
        h.clock.set(50); h.first.fullReport(state: "IDLE")
        try await waitUntil { h.device.canSendControlCommands }
    }

    func testAuthorizedBackgroundPrintRequiresNewFullReportAndMatchingSession() async throws {
        let h = try await connectedHarness(), id = UUID()
        let session = try XCTUnwrap(h.device.existingLocalPrintSession())
        StudioPrintSendActivity.shared.began(id)
        defer { StudioPrintSendActivity.shared.ended(id) }
        h.clock.set(20); h.leave()
        XCTAssertFalse(h.device.canFinishBackgroundPrint(id, session: session))
        XCTAssertFalse(h.device.canSendControlCommands)
        do {
            _ = try await h.device.sendPrinterCommand(["command": "project_file"], timeout: 1,
                expectedSession: session, authorizedBackgroundPrint: id)
            XCTFail("Old report admitted background print")
        } catch {}
        XCTAssertEqual(h.first.commands, 0)
        h.clock.set(30); h.first.fullReport(state: "IDLE")
        try await waitUntil { h.device.canFinishBackgroundPrint(id, session: session) }
        XCTAssertFalse(h.device.canFinishBackgroundPrint(UUID(), session: session))
        XCTAssertFalse(h.device.canFinishBackgroundPrint(id, session: UUID()))
        XCTAssertFalse(h.device.canSendControlCommands)
        // Synthetic transport rejects the send; count proves the exact authorized
        // route alone reached the transport after the fresh report.
        do {
            _ = try await h.device.sendPrinterCommand(["command": "project_file"], timeout: 1,
                expectedSession: session, authorizedBackgroundPrint: id)
        } catch {}
        XCTAssertEqual(h.first.commands, 1)
    }

}
