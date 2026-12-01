import Foundation
import XCTest
@testable import Studio

private final class ReviewScopeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 100
    private var forced: TimeInterval?
    func now() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ delta: TimeInterval) { lock.lock(); value += delta; lock.unlock() }
    func forceNextReceipt(_ timestamp: TimeInterval) { lock.lock(); forced = timestamp; lock.unlock() }
    func receipt() -> StudioDeviceStore.TransportReceipt {
        lock.lock(); defer { lock.unlock() }
        if let timestamp = forced { forced = nil; return .init(receivedAt: Date(timeIntervalSince1970: timestamp), receivedUptime: timestamp) }
        value += 1
        return .init(receivedAt: Date(timeIntervalSince1970: value), receivedUptime: value)
    }
}

/// Wraps the existing offline transport; raw events exercise receipt rejection.
private final class ReviewScopeTransport: StudioLANTransport {
    let base = AuthorityGraceTransport()
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    var verifiedCertificateChain: [Data]? { base.verifiedCertificateChain }
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        callback = event; base.connect(host: host, serial: serial, accessCode: accessCode, event: event)
    }
    func disconnect() { base.disconnect() }
    func requestFullStatus() { base.requestFullStatus() }
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { base.sendPrinterCommand(json, completion: completion) }
    func full(subscribe: Bool = false) { base.h2cReport(subscribe: subscribe) }
    func malformed() { callback?(.message(Data("{".utf8))) }
}

@MainActor final class StudioBackgroundPrintReviewScopeTests: XCTestCase {
    @MainActor private final class Fixture {
        let transport = ReviewScopeTransport(), clock = ReviewScopeClock()
        let sendID = UUID()
        let device: StudioDeviceStore
        var session: UUID!
        init() {
            let transport = self.transport, clock = self.clock
            device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                makeTransport: { transport }, uptime: { clock.now() },
                date: { Date(timeIntervalSince1970: clock.now()) }, receiptClock: { clock.receipt() }, modelHistory: .fixture(session: UUID()))
        }
        func cleanUp() { StudioPrintSendActivity.shared.ended(sendID); device.disconnect() }
    }
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(8)
        while !condition() && Date() < deadline { await Task.yield() }
        XCTAssertTrue(condition(), "Synthetic report did not reach the required state")
    }
    private func fixture() async throws -> Fixture {
        let h = Fixture()
        XCTAssertTrue(h.device.connect(name: "Offline H2C", host: "192.168.1.10", serial: "31BTEST000001", accessCode: "fixture", remember: false))
        h.transport.full(subscribe: true)
        await waitUntil { (try? h.device.printerSyncInventory(.printer)) != nil }
        h.session = try XCTUnwrap(h.device.existingLocalPrintSession())
        StudioPrintSendActivity.shared.began(h.sendID)
        h.device.sceneEnteredBackground()
        h.transport.full()
        await waitUntil { h.device.canFinishBackgroundPrint(h.sendID, session: h.session) }
        return h
    }
    private func assertReadsDenied(_ h: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        func denied(_ body: () throws -> Void) {
            XCTAssertThrowsError(try body(), file: file, line: line) { error in
                guard let value = error as? StudioPrinterSyncError, case .needsConnection = value else {
                    return XCTFail("Expected read-authority rejection, got \(error)", file: file, line: line)
                }
            }
        }
        denied { _ = try h.device.printerSyncInventory(.printer) }
        denied { _ = try h.device.printerSyncInventory(.filaments) }
        denied { _ = try h.device.reportedNozzlesForMapping() }
        denied { _ = try h.device.h2cMappingProjection(selections: [], projectRevision: 1,
            archiveSHA256: String(repeating: "a", count: 64), gcodeSHA256: String(repeating: "b", count: 64)) }
    }
    private func assertReadsAvailable(_ h: Fixture) throws {
        _ = try h.device.printerSyncInventory(.printer)
        _ = try h.device.printerSyncInventory(.filaments)
        XCTAssertFalse(try h.device.reportedNozzlesForMapping().nozzles.isEmpty)
        XCTAssertFalse(h.device.canSendControlCommands)
    }

    func testExactScopeReadsOnlyAndDeferredArbitrarySendsRemainBlocked() async throws {
        let h = try await fixture(); defer { h.cleanUp() }
        assertReadsDenied(h)
        var sends: Task<Void, Never>?
        try h.device.withExistingBackgroundPrintReview(h.sendID, session: h.session) {
            try assertReadsAvailable(h)
            sends = Task { @MainActor in
                do {
                    _ = try await h.device.sendPrinterCommand(["command":"set_bed_temp","temp":80], timeout: 0.05,
                        expectedSession: h.session, authorizedBackgroundPrint: h.sendID)
                    XCTFail("A read scope must never authorize an arbitrary background command")
                } catch { }
                do {
                    _ = try await h.device.sendControlCommand(["command":"xyz_ctrl","axis":"Y","dir":1,"len":1], timeout: 0.05)
                    XCTFail("A read scope must never authorize ordinary controls")
                } catch { }
            }
        }
        await sends?.value
        assertReadsDenied(h)
        XCTAssertEqual(h.transport.base.commands, 0)
    }

    func testNestedWrongIDAndSessionCannotBorrowOuterReadScope() async throws {
        let h = try await fixture(); defer { h.cleanUp() }
        try h.device.withExistingBackgroundPrintReview(h.sendID, session: h.session) {
            try assertReadsAvailable(h)
            h.device.withExistingBackgroundPrintReview(UUID(), session: h.session) { assertReadsDenied(h) }
            h.device.withExistingBackgroundPrintReview(h.sendID, session: UUID()) { assertReadsDenied(h) }
            h.device.withExistingBackgroundPrintReview(h.sendID, session: h.session) { assertReadsDenied(h) }
            try assertReadsAvailable(h)
        }
        assertReadsDenied(h); XCTAssertEqual(h.transport.base.commands, 0)
    }

    func testThrowRestoresNoReadScope() async throws {
        enum Expected: Error { case stop }
        let h = try await fixture(); defer { h.cleanUp() }
        XCTAssertThrowsError(try h.device.withExistingBackgroundPrintReview(h.sendID, session: h.session) {
            try assertReadsAvailable(h); throw Expected.stop
        }) { error in
            guard let expected = error as? Expected, case .stop = expected else { return XCTFail("Expected the body's deliberate error, got \(error)") }
        }
        assertReadsDenied(h)
        try h.device.withExistingBackgroundPrintReview(h.sendID, session: h.session) { try assertReadsAvailable(h) }
        assertReadsDenied(h); XCTAssertEqual(h.transport.base.commands, 0)
    }

    func testDeferredTaskCannotReadOutsideSynchronousScope() async throws {
        let h = try await fixture(); defer { h.cleanUp() }
        var delayed: Task<Void, Never>?
        try h.device.withExistingBackgroundPrintReview(h.sendID, session: h.session) {
            try assertReadsAvailable(h)
            delayed = Task { @MainActor in self.assertReadsDenied(h) }
        }
        await delayed?.value
        assertReadsDenied(h); XCTAssertEqual(h.transport.base.commands, 0)
    }

    func testEachReadRevalidatesSendStillActive() async throws {
        let h = try await fixture(); defer { h.cleanUp() }
        try h.device.withExistingBackgroundPrintReview(h.sendID, session: h.session) {
            try assertReadsAvailable(h)
            StudioPrintSendActivity.shared.ended(h.sendID)
            assertReadsDenied(h)
        }
        XCTAssertEqual(h.transport.base.commands, 0)
    }

    func testEachReadRevalidatesReceiptAgeAndConnection() async throws {
        for change in ["age", "disconnect"] {
            let h = try await fixture(); defer { h.cleanUp() }
            try h.device.withExistingBackgroundPrintReview(h.sendID, session: h.session) {
                try assertReadsAvailable(h)
                if change == "age" { h.clock.advance(31) } else { h.device.disconnect() }
                assertReadsDenied(h)
            }
            XCTAssertEqual(h.transport.base.commands, 0)
        }
    }

    func testMalformedAndRejectedReceiptsCannotGrantScope() async throws {
        for change in ["malformed", "backwardReceipt"] {
            let h = try await fixture(); defer { h.cleanUp() }
            if change == "malformed" { h.transport.malformed() }
            else { h.clock.forceNextReceipt(1); h.transport.full() }
            await waitUntil { !h.device.canFinishBackgroundPrint(h.sendID, session: h.session) }
            h.device.withExistingBackgroundPrintReview(h.sendID, session: h.session) { assertReadsDenied(h) }
            XCTAssertFalse(h.device.canSendControlCommands); XCTAssertEqual(h.transport.base.commands, 0)
        }
    }
}
