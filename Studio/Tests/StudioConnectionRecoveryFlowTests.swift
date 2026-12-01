import XCTest
@testable import Studio

@MainActor final class StudioConnectionRecoveryFlowTests: XCTestCase {
    final class FakeStore: StudioConnectionRecoveryFlowStore {
        var candidate: StudioConnectionRecoveryFlow.Candidate?
        enum Failure: Error { case injected }
        var restores = 0, clears = 0, discoveries = 0
        var failDiscover = false, failRestore = false, failClear = false
        func discover() throws -> StudioConnectionRecoveryFlow.Candidate? {
            discoveries += 1; if failDiscover { throw Failure.injected }; return candidate
        }
        func restore(_ candidate: StudioConnectionRecoveryFlow.Candidate) async throws {
            restores += 1; if failRestore { throw Failure.injected }
        }
        func clearSavedConnections() throws {
            clears += 1; if failClear { throw Failure.injected }
        }
    }
    func testNothingChangesUntilExplicitConfirmation() {
        let fake = FakeStore(); fake.candidate = .complete(printerName: "Fixture", serialSuffix: "0001")
        let flow = StudioConnectionRecoveryFlow(store: fake)
        flow.discover(); XCTAssertEqual(fake.restores, 0); XCTAssertEqual(fake.clears, 0)
        flow.confirmStartFresh(); XCTAssertEqual(fake.clears, 0)
        flow.askStartFresh(); flow.cancelStartFresh(); XCTAssertEqual(fake.clears, 0)
        flow.askStartFresh(); flow.confirmStartFresh()
        XCTAssertEqual(fake.clears, 1); XCTAssertEqual(flow.state, .startedFresh)
    }
    func testLegacyRestoreExplainsMacPairing() async {
        let fake = FakeStore(); fake.candidate = .legacy(printerName: "Fixture", serialSuffix: "0001")
        let flow = StudioConnectionRecoveryFlow(store: fake)
        flow.discover(); await flow.restore()
        XCTAssertEqual(fake.restores, 1); XCTAssertEqual(fake.clears, 0)
        XCTAssertEqual(flow.state, .pairMacAgain)
    }
    func testExplicitRestoreCallsFakeOnlyOnce() async {
        let fake = FakeStore(); fake.candidate = .complete(printerName: "Fixture", serialSuffix: "0001")
        let flow = StudioConnectionRecoveryFlow(store: fake)
        flow.discover(); XCTAssertEqual(fake.restores, 0)
        await flow.restore(); XCTAssertEqual(fake.restores, 1)
        await flow.restore(); XCTAssertEqual(fake.restores, 1)
    }
    func testManualPrinterRecoveryNeedsExplicitRestore() async {
        let fake = FakeStore(); fake.candidate = .manual(printerName: "Fixture", serialSuffix: "0001", hasMac: false)
        let flow = StudioConnectionRecoveryFlow(store: fake)
        flow.discover(); XCTAssertEqual(fake.restores, 0)
        await flow.restore(); XCTAssertEqual(fake.restores, 1)
        XCTAssertEqual(flow.state, .restored)
    }
    func testDiscoveryRetryNeverRestoresOrClears() async {
        let fake = FakeStore(); fake.failDiscover = true
        let flow = StudioConnectionRecoveryFlow(store: fake)
        flow.discover(); fake.failDiscover = false; await flow.retry()
        XCTAssertEqual(fake.discoveries, 2); XCTAssertEqual(fake.restores, 0); XCTAssertEqual(fake.clears, 0)
        XCTAssertEqual(flow.state, .none)
    }
    func testRestoreRetryRepeatsOnlyTheExplicitRequest() async {
        let fake = FakeStore(); fake.candidate = .complete(printerName: "Fixture", serialSuffix: "0001")
        fake.failRestore = true
        let flow = StudioConnectionRecoveryFlow(store: fake)
        flow.discover(); await flow.restore()
        guard case .failed = flow.state else { return XCTFail("A partially restored setup must not claim connection") }
        XCTAssertEqual(fake.restores, 1); XCTAssertEqual(fake.clears, 0)
        fake.failRestore = false; await flow.retry()
        XCTAssertEqual(fake.restores, 2); XCTAssertEqual(fake.clears, 0)
        XCTAssertEqual(flow.state, .restored)
    }
    func testCleanupRetryRequiresAnotherConfirmation() async {
        let fake = FakeStore(); fake.candidate = .legacy(printerName: "Fixture", serialSuffix: "0001")
        fake.failClear = true
        let flow = StudioConnectionRecoveryFlow(store: fake)
        flow.discover(); flow.askStartFresh(); flow.confirmStartFresh()
        guard case let .failed(message) = flow.state else { return XCTFail("Partial cleanup must report a failure") }
        XCTAssertTrue(message.contains("may already have been removed"))
        XCTAssertEqual(fake.clears, 1); fake.failClear = false
        await flow.retry(); XCTAssertEqual(fake.clears, 1)
        guard case .confirmStartFresh = flow.state else { return XCTFail("Retry must ask for confirmation") }
        flow.cancelStartFresh(); XCTAssertEqual(fake.clears, 1)
        flow.askStartFresh(); flow.confirmStartFresh(); XCTAssertEqual(fake.clears, 2)
    }
    /// Shared fake survives Store and Flow recreation; no Keychain is used.
    final class RestartStore: StudioConnectionRecoveryFlowStore {
        let backing: StudioConnectionCleanupPlanTests.Fake
        let printer = StudioConnectionCleanupPlan.Step.printer("fixture-printer")
        let computer = StudioConnectionCleanupPlan.Step.computer("fixture-computer")
        var plan: StudioConnectionCleanupPlan?
        init(_ backing: StudioConnectionCleanupPlanTests.Fake) { self.backing = backing }
        func discover() throws -> StudioConnectionRecoveryFlow.Candidate? {
            plan = nil
            let steps = [printer, computer]
            let items = steps.compactMap { step in backing.items[step].map { StudioConnectionCleanupPlan.Item(step: step, fingerprint: $0) } }
            guard !items.isEmpty else { return nil }
            plan = StudioConnectionCleanupPlan(items: items)
            return .surviving(printerName: backing.items[printer] == nil ? nil : "Fixture", serialSuffix: backing.items[printer] == nil ? nil : "0001", hasMac: backing.items[computer] != nil)
        }
        func restore(_ candidate: StudioConnectionRecoveryFlow.Candidate) async throws { throw FakeStore.Failure.injected }
        func clearSavedConnections() throws {
            guard let plan else { throw FakeStore.Failure.injected }
            try plan.execute(using: backing); self.plan = nil
        }
    }
    private func restartAfterPartialFailure(replace: Bool) throws {
        let backing = StudioConnectionCleanupPlanTests.Fake()
        let first = RestartStore(backing)
        backing.items = [first.printer: "original-printer", first.computer: "original-computer"]
        backing.failOnce = first.computer
        let oldFlow = StudioConnectionRecoveryFlow(store: first)
        oldFlow.discover(); oldFlow.askStartFresh(); oldFlow.confirmStartFresh()
        XCTAssertEqual(backing.removed, [first.printer])
        if replace { backing.items[first.computer] = "replacement-computer" }
        let restarted = RestartStore(backing)
        let flow = StudioConnectionRecoveryFlow(store: restarted)
        // A callback from the former confirmation has no effect on a new flow.
        flow.confirmStartFresh(); XCTAssertEqual(backing.removed, [first.printer])
        flow.discover(); flow.confirmStartFresh(); XCTAssertEqual(backing.removed, [first.printer])
        guard case let .offer(candidate) = flow.state,
              case .surviving(nil, nil, true) = candidate else { return XCTFail("Show currently surviving computer details") }
        flow.askStartFresh(); flow.cancelStartFresh(); XCTAssertEqual(backing.removed, [first.printer])
        flow.askStartFresh(); flow.confirmStartFresh()
        XCTAssertEqual(backing.removed, [first.printer, first.computer])
        XCTAssertEqual(flow.state, .startedFresh)
    }
    func testRestartRequiresFreshConfirmationForOriginalSurvivor() throws { try restartAfterPartialFailure(replace: false) }
    func testRestartRequiresFreshConfirmationForReplacementSurvivor() throws { try restartAfterPartialFailure(replace: true) }
    func testReplacementAfterNewDiscoveryIsPreserved() {
        let backing = StudioConnectionCleanupPlanTests.Fake()
        // Use a separate shared backing so the replacement occurs after display.
        let current = RestartStore(backing); backing.items[current.computer] = "displayed"
        let flow = StudioConnectionRecoveryFlow(store: current); flow.discover(); flow.askStartFresh()
        backing.items[current.computer] = "replaced-after-discovery"; flow.confirmStartFresh()
        XCTAssertEqual(backing.items[current.computer], "replaced-after-discovery")
        XCTAssertTrue(backing.removed.isEmpty)
    }
    func testNewUserSeesNoRecoveryOffer() {
        let fake = FakeStore()
        let flow = StudioConnectionRecoveryFlow(store: fake)
        flow.discover(); XCTAssertEqual(flow.state, .none)
        XCTAssertEqual(fake.restores, 0); XCTAssertEqual(fake.clears, 0)
    }
}
