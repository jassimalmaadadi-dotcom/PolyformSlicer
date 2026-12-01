import Foundation
import XCTest
@testable import Studio

@MainActor private final class ManualBackgroundGrace: StudioPrinterBackgroundGrace {
    private var deadline: TimeInterval?
    private var expiration: (@MainActor () -> Void)?
    private(set) var now: TimeInterval = 0
    private(set) var begins = 0
    func begin(expired: @escaping @MainActor () -> Void) -> Bool {
        begins += 1; deadline = now + 25; expiration = expired; return true
    }
    func end() { deadline = nil; expiration = nil }
    func advance(_ seconds: TimeInterval) {
        now += seconds
        if let deadline, now >= deadline { let callback = expiration; self.deadline = nil; expiration = nil; callback?() }
    }
    func captureExpiration() -> (@MainActor () -> Void)? { expiration }
}
private final class GraceTransport: StudioLANTransport {
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    private(set) var connections = 0
    private(set) var disconnects = 0
    private(set) var commands = 0
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { connections += 1; callback = event }
    func disconnect() { disconnects += 1 }
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { commands += 1; completion(false) }
    func fullReport(state: String = "IDLE") {
        callback?(.subscribed)
        callback?(.message(Data("{\"print\":{\"command\":\"push_status\",\"msg\":0,\"printer_type\":\"C12\",\"gcode_state\":\"\(state)\"}}".utf8)))
    }
}
@MainActor final class StudioBackgroundGraceTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out waiting for synthetic report"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    @MainActor private final class Harness {
        let first = GraceTransport(), second = GraceTransport()
        let grace = ManualBackgroundGrace()
        let send = StudioPrintSendActivity()
        let device: StudioDeviceStore
        let alerts: StudioPrintAlerts
        init(alertsEnabled: Bool = false) {
            let first = self.first, second = self.second
            var attempts = 0
            device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), makeTransport: {
                defer { attempts += 1 }; return attempts == 0 ? first : second
            }, modelHistory: .fixture(session: UUID()))
            let defaults = UserDefaults(suiteName: "net012-fixture-" + UUID().uuidString)!
            defaults.set(alertsEnabled, forKey: "printAlerts.enabled")
            alerts = StudioPrintAlerts(defaults: defaults, center: nil, backgroundGrace: grace)
            alerts.bind(device)
        }
        func leave() { alerts.leaveScreen { self.send.closeWhenIdle { self.device.enteredBackground() } } }
        func enter() { send.returnedToScreen(); alerts.returnToScreen(); device.enteredForeground() }
    }
    private func connectedHarness(alertsEnabled: Bool = false, state: String = "IDLE") async throws -> Harness {
        let h = Harness(alertsEnabled: alertsEnabled)
        XCTAssertTrue(h.device.connect(name: "Synthetic printer", host: "192.168.1.10", serial: "31BTEST000001", accessCode: "test-only", remember: false))
        h.first.fullReport(state: state)
        try await waitUntil { h.device.phase == .connected }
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
}
