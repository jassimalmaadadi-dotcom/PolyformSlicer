import AppKit
import Foundation
import CryptoKit
import XCTest
@testable import StudioPrinterLinkCore

/// The automatic Mac setup (§3.4) with fakes only: no Keychain, installer, printer, relay or network.
final class FakeFlowServer: CompanionPairingServing, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: StudioPairingServerV3.Handler?
    private var events: (@Sendable (StudioPairingServerV3.Event) -> Void)?
    private(set) var state: StudioPairingAdvert.State?
    private(set) var offer: StudioPairingServerV3.Offer?
    private(set) var cancelled = false
    let code: String
    init(code: String) { self.code = code }
    func start(displayName: String, offer: StudioPairingServerV3.Offer, state: StudioPairingAdvert.State, advertise: Bool,
               handler: @escaping StudioPairingServerV3.Handler,
               events: @escaping @Sendable (StudioPairingServerV3.Event) -> Void) async throws -> StudioPairingSession {
        remember(handler, events, state, offer)
        return .init(sessionID: String(repeating: "a", count: 32), sixDigitCode: code, expiresAt: 0, port: 1)
    }
    private func remember(_ handler: @escaping StudioPairingServerV3.Handler, _ events: @escaping @Sendable (StudioPairingServerV3.Event) -> Void,
                          _ state: StudioPairingAdvert.State, _ offer: StudioPairingServerV3.Offer) {
        lock.lock(); self.handler = handler; self.events = events; self.state = state; self.offer = offer; lock.unlock()
    }
    private func currentHandler() -> StudioPairingServerV3.Handler? { lock.lock(); defer { lock.unlock() }; return handler }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func send(_ event: StudioPairingServerV3.Event) { lock.lock(); let events = self.events; lock.unlock(); events?(event) }
    /// The iPad's handoff reaches the Mac's handler; returns the reply sent as P7/P7'.
    func handoff(_ message: StudioPairingHandoffMessage) async -> StudioPairingServerV3.Reply {
        let handler = currentHandler()
        send(.settingUp)
        return await handler!(message) { _ in }
    }
}

/// Holds an installer call until the test lets it finish.
final class FlowGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if open { lock.unlock(); continuation.resume() } else { waiting.append(continuation); lock.unlock() }
        }
    }
    func release() { lock.lock(); open = true; let all = waiting; waiting.removeAll(); lock.unlock(); all.forEach { $0.resume() } }
}

@MainActor final class FakeFlowEnvironment: CompanionSetupEnvironment {
    final class Installer: CompanionInstalling, @unchecked Sendable {
        var calls: [String] = []
        var failRetarget = false
        var failReroute = false
        var retargetGate: FlowGate?
        /// What a committed retarget leaves on disk (the setup context names the new printer).
        var committed: (@MainActor (CompanionPrinter) -> Void)?
        var pin = String(repeating: "d4", count: 32)
        func prepareIdentity(hostname: String, activation: Data?) async throws -> String { calls.append("prepare-identity" + (activation == nil ? "" : "+activation")); return pin }
        func resetActivation(_ activation: Data) async throws { calls.append("reset-activation") }
        func preparePrinter(_ printer: CompanionPrinter) async throws { calls.append("prepare-printer " + printer.serial) }
        func activate() async throws -> Bool { calls.append("activate"); return true }
        func retarget(_ printer: CompanionPrinter, rotate: Bool) async throws {
            calls.append("retarget \(printer.serial) \(printer.host) rotate=\(rotate)")
            if let retargetGate { await retargetGate.wait() }
            if failRetarget { throw CompanionInstallerFailure(code: "retarget_failed_previous_restored") }
            if let committed { await committed(printer) }
        }
        func reroute(_ activation: Data) async throws {
            calls.append("reroute")
            if failReroute { throw CompanionInstallerFailure(code: "reroute_failed_previous_restored") }
        }
        func recoverUpdate() async throws { calls.append("recover") }
    }
    var verdict = CompanionAppLocation.Verdict.ok
    var legacy = false
    var state = CompanionInstallState.fresh
    var stateAfterRecover = CompanionInstallState.fresh
    var recoverAfter = 1
    var customerUpdate: CompanionCustomerUpdate?
    var matches = true
    func installedPayloadMatches() async -> Bool { matches }
    let fakeInstaller = Installer()
    var installer: any CompanionInstalling { fakeInstaller }
    var events: [String] = []
    var enrollFailures: [CompanionRelayEnrollment.Failure] = []
    var route = CompanionRelayEnrollment.RouteStatus.ok
    var routeGoneInHealth = false
    var readable = true
    var savedCodes: [String: Data] = [:]
    var additionalPrinter: CompanionAdditionalPrinter?
    var promotionAllowed = true
    var checkedItems: [CompanionLocalRecovery.Item] = []
    func permitsPromotion(_ printer: CompanionPrinter) async -> Bool { promotionAllowed }
    func acknowledgeDetached(_ item: CompanionLocalRecovery.Item) async -> Bool {
        checkedItems.append(item)
        return true
    }
    var saveResult: SaveOutcome?
    var check = CompanionPrinterCheck.Result.accepted
    var healthy = true
    /// Answers for the next health checks, in order; then `healthy`.
    var healthAnswers: [Bool] = []
    var staleDiscards = 0
    var away = true
    var status = CompanionServiceStatus(printer: .receivingUpdates, relay: .connected)
    var servers: [FakeFlowServer] = []
    var sleeps: [TimeInterval] = []
    var sleepGate: FlowGate?
    var statusGate: FlowGate?
    var statusChecks = 0
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var keepAwake = true
    var codes = ["381042", "507219", "614830", "092557", "112233", "445566", "778899", "135791", "246802", "975310"]

    func placeVerdict() -> CompanionAppLocation.Verdict { verdict }
    func legacyCompanionPresent() -> Bool { legacy }
    func installState() -> CompanionInstallState {
        if state == .updatePending, fakeInstaller.calls.filter({ $0 == "recover" }).count >= recoverAfter { return stateAfterRecover }
        return state
    }
    func computerName() -> String { "Synthetic Mac" }
    func hostname() -> String? { "synthetic-mac.local" }
    func enroll() async throws -> Data {
        events.append("enroll")
        if !enrollFailures.isEmpty { throw enrollFailures.removeFirst() }
        return Data("{\"synthetic\":true}".utf8)
    }
    func enrollFinished() { events.append("enroll-finished") }
    func discardStaleEnrollment() { staleDiscards += 1 }
    func routeStatus() async -> CompanionRelayEnrollment.RouteStatus { events.append("route"); return route }
    func connectorReportsRouteGone() -> Bool { routeGoneInHealth }
    func saveCode(serial: String, code: Data) -> SaveOutcome {
        events.append("save " + serial)
        if let saveResult { return saveResult }
        let outcome: SaveOutcome = savedCodes[serial] == nil ? .created : savedCodes[serial] == code ? .unchanged : .replaced
        savedCodes[serial] = code; return outcome
    }
    func codeReadable(serial: String) -> Bool { readable }
    func codeEquals(serial: String, code: Data) -> Bool { readable && savedCodes[serial] == code }
    func deleteCode(serial: String) { events.append("delete " + serial); savedCodes[serial] = nil }
    func checkPrinter(host: String, serial: String, code: Data) async -> CompanionPrinterCheck.Result { events.append("check \(serial) \(host)"); return check }
    func kickstartController() async { events.append("kickstart") }
    func controllerHealthy(within seconds: TimeInterval) async -> Bool {
        events.append("health")
        return healthAnswers.isEmpty ? healthy : healthAnswers.removeFirst()
    }
    func connectorReady(within seconds: TimeInterval) async -> Bool { away }
    func serviceStatus() async -> CompanionServiceStatus {
        statusChecks += 1
        if let statusGate { await statusGate.wait() }
        return status
    }
    func exportSetup() async throws -> Data { events.append("export"); return Data("{\"kind\":\"studio_setup\"}".utf8) }
    func makeServer() -> any CompanionPairingServing {
        let server = FakeFlowServer(code: codes[servers.count % codes.count]); servers.append(server); return server
    }
    func now() -> Date { clock }
    func sleep(_ seconds: TimeInterval) async {
        sleeps.append(seconds)
        if let sleepGate { await sleepGate.wait() }
    }
}

@MainActor final class CompanionSetupFlowTests: XCTestCase {
    let printer = CompanionPrinter(name: "Synthetic H2C", host: "192.168.1.22", serial: "SYNTHETIC12345")
    var installed: CompanionInstallState { .installed(.init(printer: printer, certificateSHA256: String(repeating: "e5", count: 32), app: "/Applications/Studio Companion.app")) }
    nonisolated static let secret = "SYN-CODE-8"

    func handoff(_ serial: String = "SYNTHETIC12345", host: String = "192.168.1.22", code: String = secret, confirms: Bool = false) throws -> StudioPairingHandoffMessage {
        .init(printer: try StudioPrinterHandoff(name: "Synthetic H2C", host: host, serial: serial, accessCode: Data(code.utf8)), confirmsSwitch: confirms)
    }
    func settle(_ flow: CompanionSetupFlow, until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 { if condition() { return }; await Task.yield(); try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTFail("Flow did not settle; screen \(flow.screen)", file: file, line: line)
    }
    func make(_ env: FakeFlowEnvironment) async -> CompanionSetupFlow {
        let flow = CompanionSetupFlow(environment: env)
        await flow.evaluate()
        await settle(flow) { if case .code = flow.screen { return true }; if case .ready = flow.screen { return true }; return [.wrongPlace, .anotherCopy, .olderCompanion].contains(flow.screen) }
        return flow
    }
    func digits(_ flow: CompanionSetupFlow) -> String? { if case let .code(model) = flow.screen { return model.digits }; return nil }

    func testWrongPlaceAnotherCopyAndOlderCompanionStopEverything() async {
        for (verdict, legacy, screen) in [(CompanionAppLocation.Verdict.wrongPlace, false, CompanionScreen.wrongPlace),
                                          (.anotherCopy, false, .anotherCopy), (.ok, true, .olderCompanion)] {
            let env = FakeFlowEnvironment(); env.verdict = verdict; env.legacy = legacy
            let flow = await make(env)
            XCTAssertEqual(flow.screen, screen); XCTAssertTrue(env.events.isEmpty); XCTAssertTrue(env.servers.isEmpty)
        }
    }

    func testFirstOpenGetsReadyByItselfAndShowsACode() async {
        let env = FakeFlowEnvironment()
        let flow = await make(env)
        XCTAssertEqual(env.events, ["enroll", "enroll-finished"])
        XCTAssertEqual(env.fakeInstaller.calls, ["prepare-identity+activation"])
        XCTAssertEqual(flow.screen, .code(.init(line: .pair, digits: "381 042", firstSetup: true, computerName: "Synthetic Mac")))
        XCTAssertEqual(env.servers.first?.state, .new); XCTAssertNil(env.servers.first?.offer?.printerSerialSHA256)
        XCTAssertEqual(env.servers.first?.offer?.certificateSHA256, env.fakeInstaller.pin)
    }

    func testPairingWindowShowsSixDigitsWithoutAScanCode() throws {
        let screen = CompanionScreen.code(.init(line: .pair, digits: "381 042", firstSetup: true))
        let view = CompanionScreenView.make(screen, actions: CompanionScreenActions())
        defer { CompanionScreenView.release(view) }
        func descendants(_ node: NSView) -> [NSView] { [node] + node.subviews.flatMap(descendants) }
        let views = descendants(view)
        let code = try XCTUnwrap(views.compactMap { $0 as? NSTextField }
            .first { $0.accessibilityIdentifier() == "companion.pairingCode" })
        XCTAssertEqual(code.stringValue, "381 042")
        XCTAssertFalse(views.contains { $0.accessibilityIdentifier() == "companion.scanCode" })
    }

    func testFinishSetupClosesTheWindowAndReopeningShowsConnectionStatus() async throws {
        _ = NSApplication.shared
        for awayReady in [true, false] {
            let env = FakeFlowEnvironment()
            env.state = installed
            env.away = awayReady
            env.status = .init(printer: .receivingUpdates, relay: awayReady ? .connected : .disconnected)
            let flow = await make(env)
            let owner = CompanionSetupWindow(flow: flow)
            let window = try XCTUnwrap(owner.window)
            defer { if window.isVisible { window.close() } }
            flow.pairADevice()
            await settle(flow) { digits(flow) != nil }
            let server = try XCTUnwrap(env.servers.first)
            guard case .setup = await server.handoff(.init(printer: nil, confirmsSwitch: false)) else {
                return XCTFail("Expected a successful pairing")
            }
            server.send(.finished(.received))
            await settle(flow) { flow.screen == .done(awayReady: awayReady) }
            let view = try XCTUnwrap(window.contentView)
            func text(_ id: String) -> String? { (view.descendant(id) as? NSTextField)?.stringValue }
            XCTAssertEqual(text("companion.message"), "Device paired")
            XCTAssertEqual(text("companion.backgroundService"), "You can close this window. Companion will keep running in the background.")
            XCTAssertEqual(text("companion.reopenStatus"), "To check later, reopen Companion from Applications.")
            XCTAssertEqual((view.descendant("companion.viewConnections") as? NSButton)?.title, "View connections")
            XCTAssertEqual(text("companion.detail"), awayReady ? CompanionWords.worksEverywhere : CompanionWords.worksAtHome)
            XCTAssertEqual(text("companion.awayLater"), awayReady ? nil : CompanionWords.awayLater)
            let finish = try XCTUnwrap(view.descendant("companion.done") as? NSButton)
            XCTAssertEqual(finish.title, "Finish setup")
            view.layoutSubtreeIfNeeded()
            let header = try XCTUnwrap(view.subviews.first as? NSStackView)
            let column = try XCTUnwrap(finish.superview)
            let footer = try XCTUnwrap(view.descendant("companion.pairAnIPad"))
            let bodyFrame = column.convert(column.bounds, to: view)
            XCTAssertTrue(view.bounds.contains(bodyFrame))
            XCTAssertFalse(bodyFrame.intersects(header.convert(header.bounds, to: view)))
            XCTAssertFalse(bodyFrame.intersects(footer.convert(footer.bounds, to: view)))
            XCTAssertTrue(window.isVisible)
            finish.performClick(nil)
            XCTAssertFalse(window.isVisible)
            let reopened = await make(env)
            XCTAssertEqual(reopened.screen, .ready(.init(status: env.status, printerName: "Synthetic H2C", serialSuffix: "2345", keepAwake: true)))
            XCTAssertEqual(env.servers.count, 1)
            XCTAssertTrue(env.fakeInstaller.calls.isEmpty)
        }
    }

    func testClaimClearsTheDigitsWithoutCancellingAuthenticatedSetup() async {
        let env = FakeFlowEnvironment()
        let candidate = await make(env)
        guard case let .code(before) = candidate.screen else { return XCTFail("Expected pairing display") }
        XCTAssertEqual(before.digits, "381 042")
        env.servers[0].send(.claimed)
        await settle(candidate) { if case let .code(model) = candidate.screen { return model.line == .claimed }; return false }
        guard case let .code(claimed) = candidate.screen else { return XCTFail("Expected claimed display") }
        XCTAssertNil(claimed.digits)
        XCTAssertFalse(env.servers[0].cancelled, "Claimed PAKE/setup must continue; clearing display is not cancellation")
        env.servers[0].send(.settingUp)
        await settle(candidate) { candidate.screen == .settingUp }
        XCTAssertFalse(env.servers[0].cancelled)
        candidate.close()
    }

    func testClosingTheWindowDropsTheOwnedCode() async {
        let env = FakeFlowEnvironment()
        let candidate = await make(env)
        candidate.close()
        if case let .code(model) = candidate.screen { XCTAssertNil(model.digits) }
        XCTAssertTrue(env.servers[0].cancelled)
    }

    func testExpiredCodeDisappearsBeforeTheWaitAndCloseRejectsItsHandoff() async throws {
        let env = FakeFlowEnvironment()
        let gate = FlowGate(); env.sleepGate = gate
        let flow = await make(env)
        let expired = try XCTUnwrap(env.servers.first)
        expired.send(.finished(.expired(tried: true)))
        await settle(flow) { env.sleeps == [5] }
        XCTAssertEqual(flow.screen, .code(.init(line: .waiting, digits: nil, firstSetup: true)))
        guard case .failed = await expired.handoff(try handoff()) else { return XCTFail("An expired session cannot configure the Mac") }
        flow.close()
        gate.release()
        guard case .failed = await expired.handoff(try handoff()) else { return XCTFail("A closed window cannot admit a session") }
        XCTAssertEqual(env.servers.count, 1)
        XCTAssertEqual(env.fakeInstaller.calls, ["prepare-identity+activation"])
    }

    func testStatusRefreshDoesNotReplaceAnOpenPairingCode() async {
        let env = FakeFlowEnvironment(); env.state = installed
        let flow = await make(env)
        let gate = FlowGate(); env.statusGate = gate
        let refresh = Task { await flow.refreshStatus() }
        await settle(flow) { env.statusChecks == 2 }
        flow.pairADevice()
        flow.pairADevice()
        await settle(flow) { digits(flow) != nil }
        gate.release()
        await refresh.value
        XCTAssertEqual(env.servers.count, 1)
        XCTAssertNotNil(digits(flow))
    }

    func testExistingMacChecksNonLocalReadinessAfterPairingAnotherDevice() async throws {
        let env = FakeFlowEnvironment(); env.state = installed; env.away = false
        let flow = await make(env)
        flow.pairADevice()
        await settle(flow) { digits(flow) != nil }
        let server = try XCTUnwrap(env.servers.first)
        guard case .setup = await server.handoff(.init(printer: nil, confirmsSwitch: false)) else {
            return XCTFail("Local pairing succeeded")
        }
        server.send(.finished(.received))
        await settle(flow) { flow.screen == .done(awayReady: false) }
    }

    func testUnfinishedUpdateCanBeRetried() async {
        let env = FakeFlowEnvironment(); env.state = .updatePending; env.stateAfterRecover = installed; env.recoverAfter = 2
        let flow = CompanionSetupFlow(environment: env)
        await flow.evaluate()
        XCTAssertEqual(flow.screen, .updateNeedsAttention)
        flow.retrySetup()
        await settle(flow) { if case .ready = flow.screen { return true }; return false }
        XCTAssertEqual(env.fakeInstaller.calls, ["recover", "recover"])
    }

    func testWrongLocationAndFailedUpdateOfferSafeActions() async throws {
        _ = NSApplication.shared
        var opened = false
        let view = CompanionScreenView.make(.wrongPlace, actions: .init(showApplications: { opened = true }))
        defer { CompanionScreenView.release(view) }
        XCTAssertFalse(opened)
        let open = try XCTUnwrap(view.descendant("companion.openApplications") as? NSButton)
        XCTAssertEqual(open.keyEquivalent, "\r")
        open.performClick(nil)
        XCTAssertTrue(opened)

        let env = FakeFlowEnvironment()
        env.state = .updatePending
        env.stateAfterRecover = installed
        env.recoverAfter = 2
        let flow = CompanionSetupFlow(environment: env)
        await flow.evaluate()
        let owner = CompanionSetupWindow(flow: flow)
        let window = try XCTUnwrap(owner.window)
        defer { window.close() }
        let retry = try XCTUnwrap(window.contentView?.descendant("companion.retrySetup") as? NSButton)
        XCTAssertEqual(retry.keyEquivalent, "\r")
        retry.performClick(nil)
        await settle(flow) { if case .ready = flow.screen { return true }; return false }
        XCTAssertEqual(env.fakeInstaller.calls, ["recover", "recover"])
        XCTAssertTrue(env.servers.isEmpty)
        XCTAssertEqual((window.contentView?.descendant("companion.printerOverview") as? NSTextField)?.stringValue, printer.name)
    }

    func testSignOutAllRequiresExplicitDestructiveAction() {
        _ = NSApplication.shared
        let alert = CompanionSetupWindow.signOutConfirmation()
        XCTAssertEqual(alert.buttons.map(\.title), ["Cancel", "Sign Out"])
        XCTAssertTrue(alert.buttons[1].hasDestructiveAction)
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "")
    }

    func testViewConnectionsAfterSetupUsesSavedConnectionWithoutReopeningOrPairing() async throws {
        for confirmed in [false, true] {
            let env = FakeFlowEnvironment()
            env.state = installed
            env.away = false
            env.status = .init(printer: .receivingUpdates, relay: .disconnected, ipad: .unreported,
                               iphone: .unreported, pairedDevices: [.ipad])
            let flow = await make(env)
            let owner = CompanionSetupWindow(flow: flow)
            let window = try XCTUnwrap(owner.window)
            defer { window.close() }
            try XCTUnwrap(window.contentView?.descendant("companion.pairAnother") as? NSButton).performClick(nil)
            await settle(flow) { digits(flow) != nil }
            let server = try XCTUnwrap(env.servers.first)
            guard case .setup = await server.handoff(.init(printer: nil, confirmsSwitch: false)) else {
                return XCTFail("Expected setup")
            }
            server.send(.finished(confirmed ? .received : .sentWithoutReceipt))
            await settle(flow) { flow.screen == .done(awayReady: false, receiptConfirmed: confirmed) }
            let title = try XCTUnwrap(window.contentView?.descendant("companion.message") as? NSTextField)
            XCTAssertEqual(title.stringValue, confirmed ? "Device paired" : "Setup sent")
            XCTAssertEqual((window.contentView?.descendant("companion.done") as? NSButton)?.title,
                           confirmed ? "Finish setup" : "Close")
            let previous = env.statusChecks
            try XCTUnwrap(window.contentView?.descendant("companion.viewConnections") as? NSButton).performClick(nil)
            await settle(flow) { if case .ready = flow.screen { return true }; return false }
            XCTAssertTrue(window.isVisible)
            XCTAssertEqual(env.statusChecks, previous + 1)
            XCTAssertEqual(env.servers.count, 1)
            XCTAssertTrue(env.fakeInstaller.calls.isEmpty)
            XCTAssertEqual((window.contentView?.descendant("companion.connection.iPad") as? NSTextField)?.stringValue, "Paired · Offline")
            XCTAssertEqual((window.contentView?.descendant("companion.nonLocalAccess") as? NSTextField)?.stringValue, "Not ready")
        }
    }

    func testCompactStatusSeparatesDevicesPrintersAndAwayAccess() throws {
        _ = NSApplication.shared
        for (printerStatus, printerTitle) in [(CompanionServiceStatus.Printer.receivingUpdates, "Receiving updates"),
                                               (.waitingForUpdate, "Waiting for update"), (.unknown, "Not confirmed")] {
            for (relay, availability) in [(CompanionServiceStatus.Relay.connected, "Ready"),
                                          (.disconnected, "Not ready"), (.unknown, "Not confirmed")] {
                let status = CompanionServiceStatus(printer: printerStatus, relay: relay, ipad: .disconnected, iphone: .connected)
                let screen = CompanionReadyScreen(status: status, printerName: "A1 mini", serialSuffix: "1234", keepAwake: false)
                let view = CompanionScreenView.make(.ready(screen), actions: .init())
                defer { CompanionScreenView.release(view) }
                func text(_ id: String) -> String? { (view.descendant("companion." + id) as? NSTextField)?.stringValue }
                XCTAssertEqual(text("printerOverview"), "A1 mini")
                XCTAssertEqual(text("printerOverviewState"), printerTitle)
                XCTAssertEqual(text("nonLocalAccess"), availability)
                XCTAssertEqual(text("connection.iPad"), "Paired · Offline")
                XCTAssertEqual(text("connection.iPhone"), "Connected")
                XCTAssertNotNil(text("connectionAdvice"))
                XCTAssertNil(view.descendant("companion.fleetScroll"))
            }
        }
    }

    func testFleetSummaryNeverCarriesPrintingIntoStaleOrEmptyState() throws {
        var model = CompanionReadyScreen(status: CompanionSetupSnapshots.fleetStatus, printerName: "Unknown",
                                         serialSuffix: "1234", keepAwake: false)
        XCTAssertEqual(model.printerOverview.name, "2 printers")
        XCTAssertEqual(model.printerOverview.state, "1 printing")
        model.status.fleet?.printers[1].state = .offline
        XCTAssertEqual(model.printerOverview.state, "1 printing · 1 to check")
        XCTAssertEqual(model.connectionAdvice, CompanionWords.directConnection)
        model.status.fleet = try XCTUnwrap(model.status.fleet).withoutLiveStatus
        XCTAssertEqual(model.printerOverview.state, "Status unavailable")
        XCTAssertEqual(model.connectionAdvice, CompanionWords.checkService)
        model.status.fleet = .init(printers: [], devices: [])
        XCTAssertEqual(model.printerOverview.state, "None linked")
        for state in [CompanionServiceStatus.Fleet.Member.State.idle, .preparing, .paused, .failed, .offline, .unknown, .connected, .finished] {
            model.status.fleet = .init(printers: [.init(id: "a", name: "Printer A", host: "192.0.2.1", state: state)], devices: [])
            XCTAssertEqual(model.printerOverview.state, state.title)
            XCTAssertNotEqual(model.printerOverview.state, "Printing")
        }
    }

    func testPrinterAndNonLocalServiceAreReportedIndependently() {
        let now = Date(timeIntervalSince1970: 1_795_824_000)
        let recent = now.timeIntervalSince1970
        let missingReport: [String: Any] = ["ok": true, "worker": ["connected": true], "printer": NSNull()]
        let reporting: [String: Any] = ["ok": true, "worker": ["connected": true], "printer": ["observed_at": "2026-11-28T00:00:00Z"]]
        let online: [String: Any] = ["ready": true, "updated": recent]
        let offline: [String: Any] = ["ready": false, "updated": recent]
        let stale: [String: Any] = ["ready": true, "updated": recent - 46]
        let printers: [([String: Any]?, CompanionServiceStatus.Printer)] = [
            (reporting, .receivingUpdates), (missingReport, .waitingForUpdate), (nil, .unknown)
        ]
        let relays: [([String: Any]?, CompanionServiceStatus.Relay)] = [
            (online, .connected), (offline, .disconnected), (stale, .unknown), (nil, .unknown)
        ]
        for (report, printer) in printers {
            for (heartbeat, relay) in relays {
                XCTAssertEqual(CompanionLiveEnvironment.serviceStatus(controller: report, connector: heartbeat, now: now),
                               CompanionServiceStatus(printer: printer, relay: relay))
            }
        }
    }

    func testWaitingForPrinterUpdatesStillShowsTheConnectedNonLocalService() throws {
        _ = NSApplication.shared
        let status = CompanionServiceStatus(printer: .waitingForUpdate, relay: .connected)
        let screen = CompanionReadyScreen(status: status, printerName: "Workshop printer", serialSuffix: "1234", keepAwake: true)
        let view = CompanionScreenView.make(.ready(screen), actions: CompanionScreenActions(detailsExpanded: true))
        defer { CompanionScreenView.release(view) }
        let printer = try XCTUnwrap(view.descendant("companion.localAccess") as? NSTextField)
        let relay = try XCTUnwrap(view.descendant("companion.nonLocalAccess") as? NSTextField)
        XCTAssertEqual(printer.stringValue, CompanionWords.waitingForUpdate)
        XCTAssertEqual(relay.stringValue, "Ready")
        XCTAssertEqual(relay.accessibilityLabel(), CompanionWords.nonLocalService)
        XCTAssertEqual((view.descendant("companion.detail") as? NSTextField)?.stringValue, CompanionWords.directConnection)
    }

    func testMobilePresenceUsesEachDeviceReportAndRequiresASupportedControllerResponse() {
        let now = Date()
        let states: [CompanionServiceStatus.Mobile] = [.connected, .disconnected, .unreported]
        for ipad in states {
            for iphone in states {
                let value: [String: Any] = ["ok": true, "mobile_connections": [
                    "schema_version": 1, "expires_after_seconds": 30,
                    "ipad": ["state": ipad.rawValue], "iphone": ["state": iphone.rawValue]
                ]]
                let status = CompanionLiveEnvironment.serviceStatus(controller: value, connector: nil, now: now)
                XCTAssertEqual(status.ipad, ipad)
                XCTAssertEqual(status.iphone, iphone)
            }
        }
        let oldHost: [String: Any] = ["ok": true, "worker": ["connected": true]]
        let unsupported: [String: Any] = ["ok": true, "mobile_connections": ["schema_version": 2, "ipad": ["state": "connected"]]]
        let failed: [String: Any] = ["ok": false, "mobile_connections": ["schema_version": 1, "iphone": ["state": "connected"]]]
        for controller in [oldHost, unsupported, failed, nil] {
            let result = CompanionLiveEnvironment.serviceStatus(controller: controller, connector: ["ready": true, "updated": now.timeIntervalSince1970], now: now)
            XCTAssertEqual(result.ipad, .unavailable)
            XCTAssertEqual(result.iphone, .unavailable)
        }
    }

    func testFleetJoinsEachDeviceByPrinterIDAndKeepsUnknownSeparateFromOffline() throws {
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "b", count: 64)
        let printers = [["id": a, "name": "Studio", "host": "192.0.2.11", "state": "offline"],
                        ["id": b, "name": "Studio", "host": "192.0.2.12", "state": "new_printer_state"],
                        ["id": "legacy-192.0.2.13", "name": "Registered printer", "host": "192.0.2.13", "state": "unknown"]]
        func device(_ kind: String, _ selected: Any) -> [String: Any] {
            ["device_class": kind, "session_id": UUID().uuidString.lowercased(), "selected_printer_id": selected]
        }
        let devices = [device("iphone", b), device("ipad", a), device("ipad", NSNull()), device("ipad", "retired")]
        let report: [String: Any] = ["schema_version": 1, "expires_after_seconds": 30, "printers": printers, "devices": devices]
        let controller: [String: Any] = ["ok": true, "printer_fleet": report]
        let status = CompanionLiveEnvironment.serviceStatus(controller: controller, connector: nil, now: Date())
        let fleet = try XCTUnwrap(status.fleet)
        XCTAssertEqual(fleet.printers.map(\.state), [.offline, .unknown, .unknown])
        XCTAssertEqual(fleet.printers.map(\.state.title), ["Offline", "Status unknown", "Status unknown"])
        XCTAssertEqual(status.ipad, .connected)
        XCTAssertEqual(status.iphone, .connected)
        let byClass = Dictionary(grouping: fleet.devices, by: \.kind)
        XCTAssertEqual(byClass[.iphone]?.map(fleet.selectionLabel), ["Studio · 192.0.2.12"])
        XCTAssertEqual(Set(byClass[.ipad]!.map(fleet.selectionLabel)),
                       ["Studio · 192.0.2.11", "No printer selected", "Selection unavailable"])
        XCTAssertEqual(fleet.withoutLiveStatus.printers.map(\.state), [.unknown, .unknown, .unknown])
        XCTAssertTrue(fleet.withoutLiveStatus.devices.isEmpty)
        for unsupported in [["schema_version": true], ["expires_after_seconds": 31], ["devices": NSNull()]] as [[String: Any]] {
            let invalid: [String: Any] = ["ok": true, "printer_fleet": report.merging(unsupported) { _, new in new }]
            XCTAssertNil(CompanionLiveEnvironment.serviceStatus(controller: invalid, connector: nil, now: Date()).fleet)
        }
        XCTAssertNil(CompanionLiveEnvironment.serviceStatus(controller: ["ok": false, "printer_fleet": report],
                                                             connector: nil, now: Date()).fleet)
    }

    func testExpandedDetailsDistinguishExplicitSelectionFromLegacyPresence() throws {
        _ = NSApplication.shared
        let fleet = try XCTUnwrap(CompanionSetupSnapshots.fleetStatus.fleet)
        let current = CompanionSetupSnapshots.fleetStatus
        let legacy = CompanionServiceStatus(printer: .receivingUpdates, relay: .connected, ipad: .connected, iphone: .disconnected)
        for status in [current, legacy] {
            let screen = CompanionReadyScreen(status: status, printerName: "Existing setup", serialSuffix: "1234", keepAwake: true)
            let view = CompanionScreenView.make(.ready(screen), actions: .init(detailsExpanded: true))
            defer { CompanionScreenView.release(view) }
            func field(_ id: String) -> String? { (view.descendant(id) as? NSTextField)?.stringValue }
            if status.fleet == nil {
                XCTAssertEqual(field("companion.printer"), "Existing setup")
                XCTAssertEqual(field("companion.selection.iPad"), "Selection not reported")
                XCTAssertEqual(field("companion.selection.iPhone"), "Offline")
            } else {
                XCTAssertEqual(field("companion.printer.0"), fleet.printers[0].name)
                XCTAssertEqual(field("companion.printerStatus.0"), "Printing")
                XCTAssertEqual(field("companion.printerStatus.1"), "Idle")
                XCTAssertEqual(field("companion.selection.iPad.0"), "Workshop H2C")
                XCTAssertEqual(field("companion.selection.iPhone.0"), "Office X1C")
                let panel = try XCTUnwrap(view.descendant("companion.fleetScroll") as? NSScrollView)
                XCTAssertFalse(panel.hasVerticalScroller)
            }
        }
    }

    func testAggregateFleetAdmitsAllSeventyTwoPrintersAndDisambiguatesLongDuplicateNames() throws {
        _ = NSApplication.shared
        let name = String(repeating: "Studio", count: 13)
        let members = (1...72).map { index in
            ["id": String(format: "%064x", index), "name": name, "host": "192.0.2." + String(index), "state": "idle"]
        }
        let device = ["device_class": "ipad", "session_id": UUID().uuidString.lowercased(),
                      "selected_printer_id": members.last!["id"]!]
        let fleet: [String: Any] = ["schema_version": 1, "expires_after_seconds": 30, "printers": members, "devices": [device]]
        let status = CompanionLiveEnvironment.serviceStatus(controller: ["ok": true, "printer_fleet": fleet], connector: nil, now: Date())
        XCTAssertEqual(status.fleet?.printers.count, 72)
        let screen = CompanionReadyScreen(status: status, printerName: name, serialSuffix: "1234", keepAwake: true)
        let view = CompanionScreenView.make(.ready(screen), actions: .init(detailsExpanded: true), maximumHeight: 560)
        defer { CompanionScreenView.release(view) }
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        let list = try XCTUnwrap(view.descendant("companion.fleetScroll") as? NSScrollView)
        let document = try XCTUnwrap(list.documentView)
        let selected = try XCTUnwrap(view.descendant("companion.selection.iPad.0") as? NSTextField)
        let lastPrinter = try XCTUnwrap(view.descendant("companion.printer.71") as? NSTextField)
        let state = try XCTUnwrap(view.descendant("companion.printerStatus.71") as? NSTextField)
        XCTAssertTrue(list.hasVerticalScroller)
        XCTAssertEqual(lastPrinter.stringValue, name)
        XCTAssertEqual(selected.stringValue, name + " · 192.0.2.72")
        XCTAssertEqual(selected.toolTip, selected.stringValue)
        XCTAssertEqual(selected.lineBreakMode, .byTruncatingMiddle)
        XCTAssertLessThanOrEqual(lastPrinter.convert(lastPrinter.bounds, to: document).maxX,
                                 state.convert(state.bounds, to: document).minX)
        XCTAssertLessThanOrEqual(selected.convert(selected.bounds, to: document).maxX, document.bounds.maxX)
        selected.scrollToVisible(selected.bounds)
        XCTAssertGreaterThan(list.contentView.bounds.minY, 1000)
    }

    func testLargerFleetsScrollAndKeepPositionFocusAndDisclosureAfterARefresh() async throws {
        let env = FakeFlowEnvironment()
        env.state = installed
        env.status = CompanionSetupSnapshots.fleetStatus
        for index in 3...9 {
            env.status.fleet?.printers.append(.init(id: String(index), name: "Workshop " + String(index),
                                                    host: "192.0.2." + String(index), state: .unknown))
        }
        let flow = await make(env)
        let owner = CompanionSetupWindow(flow: flow)
        let window = try XCTUnwrap(owner.window)
        defer { window.close() }
        let compact = window.contentView!.bounds.height
        let visibleFrame = try XCTUnwrap(window.screen?.visibleFrame)
        window.setFrameOrigin(NSPoint(x: window.frame.minX, y: visibleFrame.minY + 2))
        let disclosure = try XCTUnwrap(window.contentView?.descendant("companion.connectionDetails") as? NSButton)
        disclosure.performClick(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        func panel() throws -> NSScrollView {
            try XCTUnwrap(window.contentView?.descendant("companion.fleetScroll") as? NSScrollView)
        }
        XCTAssertGreaterThan(window.contentView!.bounds.height, compact)
        XCTAssertGreaterThanOrEqual(window.frame.minY, visibleFrame.minY)
        let list = try panel()
        XCTAssertTrue(list.hasVerticalScroller)
        XCTAssertGreaterThan(list.documentView!.bounds.height, list.contentView.bounds.height)
        list.contentView.scroll(to: NSPoint(x: 0, y: 50))
        list.reflectScrolledClipView(list.contentView)
        let refresh = try XCTUnwrap(window.contentView?.descendant("companion.refreshStatus") as? NSButton)
        XCTAssertTrue(window.makeFirstResponder(refresh))
        env.status.fleet?.printers[0].state = .paused
        await flow.refreshStatus()
        XCTAssertTrue(window.firstResponder === window.contentView?.descendant("companion.refreshStatus"))
        XCTAssertEqual(try panel().contentView.bounds.minY, 50, accuracy: 1)
        XCTAssertEqual((window.contentView?.descendant("companion.printerStatus.0") as? NSTextField)?.stringValue, "Paused")
        XCTAssertEqual((window.contentView?.descendant("companion.printer.8") as? NSTextField)?.stringValue, "Workshop 9")
        (window.contentView?.descendant("companion.connectionDetails") as? NSButton)?.performClick(nil)
        XCTAssertEqual(window.contentView!.bounds.height, compact)
        XCTAssertNil(window.contentView?.descendant("companion.fleetScroll"))
    }

    func testTunnelPresenceAndHTTPPresenceMergeIndependentlyPerDevice() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func snapshot(_ ipad: String, _ iphone: String) -> [String: Any] {
            ["schema_version": 1, "expires_after_seconds": 30, "ipad": ["state": ipad], "iphone": ["state": iphone]]
        }
        let direct = snapshot("connected", "unreported")
        let connector: [String: Any] = ["updated": now.timeIntervalSince1970, "ready": false, "mobile_connections": direct]
        let tunnelOnly = CompanionLiveEnvironment.serviceStatus(controller: nil, connector: connector, now: now)
        XCTAssertEqual(tunnelOnly.ipad, .connected)
        XCTAssertEqual(tunnelOnly.iphone, .unreported)
        XCTAssertEqual(tunnelOnly.relay, .disconnected)
        XCTAssertEqual(tunnelOnly.printer, .unknown)
        let http: [String: Any] = ["ok": true, "mobile_connections": snapshot("not_connected", "connected")]
        let both = CompanionLiveEnvironment.serviceStatus(controller: http, connector: connector, now: now)
        XCTAssertEqual(both.ipad, .connected)
        XCTAssertEqual(both.iphone, .connected)
        let expired = CompanionLiveEnvironment.serviceStatus(controller: http, connector: connector, now: now.addingTimeInterval(11))
        XCTAssertEqual(expired.ipad, .disconnected)
        XCTAssertEqual(expired.iphone, .connected)
    }

    func testLiveMacReadsItsPrivateTunnelReceiptWithNoControllerConfiguration() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let privateDirectory = root.appendingPathComponent("private")
        try FileManager.default.createDirectory(at: privateDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let heartbeat: [String: Any] = ["ready": false, "updated": Date().timeIntervalSince1970, "mobile_connections": [
            "schema_version": 1, "expires_after_seconds": 30, "ipad": ["state": "unreported"], "iphone": ["state": "connected"]
        ]]
        try CompanionSetupFiles.writeNew(JSONSerialization.data(withJSONObject: heartbeat),
                                         to: privateDirectory.appendingPathComponent("connector-health.json"))
        let status = await CompanionLiveEnvironment(root: root, home: root).serviceStatus()
        XCTAssertEqual(status.iphone, .connected)
        XCTAssertEqual(status.ipad, .unreported)
        XCTAssertEqual(status.relay, .disconnected)
        XCTAssertEqual(status.printer, .unknown)
    }

    func testStaleMalformedAndStoppedTunnelReceiptsCannotClaimConnectivity() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let valid: [String: Any] = ["schema_version": 1, "expires_after_seconds": 30,
                                    "ipad": ["state": "connected"], "iphone": ["state": "not_connected"]]
        func parsed(_ value: [String: Any]) -> CompanionServiceStatus.Mobile {
            CompanionLiveEnvironment.serviceStatus(controller: nil, connector: value, now: now).ipad
        }
        for timestamp: Any in [now.timeIntervalSince1970 - 10.01, now.timeIntervalSince1970 + 2.01,
                               Double.infinity, Double.nan, true, "yesterday"] {
            XCTAssertEqual(parsed(["updated": timestamp, "ready": true, "mobile_connections": valid]), .unavailable)
        }
        for timestamp in [now.timeIntervalSince1970 - 10, now.timeIntervalSince1970 + 2] {
            XCTAssertEqual(parsed(["updated": timestamp, "ready": false, "mobile_connections": valid]), .connected)
        }
        for bad in [["schema_version": 2], ["schema_version": true], ["expires_after_seconds": 31],
                    ["expires_after_seconds": "30"], ["ipad": ["state": "unknown"]]] as [[String: Any]] {
            let snapshot = valid.merging(bad) { _, replacement in replacement }
            XCTAssertEqual(parsed(["updated": now.timeIntervalSince1970, "mobile_connections": snapshot]), .unavailable)
        }
        XCTAssertEqual(parsed(["updated": now.timeIntervalSince1970, "ready": false, "streams": 2]), .unavailable)
        XCTAssertEqual(parsed(["updated": now.timeIntervalSince1970, "mobile_connections": NSNull()]), .unavailable)
    }

    func testStatusRowsUseExactConnectionWordsFromTheFirstHeartbeatThroughExpiry() throws {
        let cases: [(CompanionServiceStatus.Mobile, String)] = [
            (.unreported, "Open app to check"), (.connected, "Connected"),
            (.disconnected, "Paired · Offline"), (.unavailable, "Status unavailable")
        ]
        for (ipad, ipadLabel) in cases {
            for (iphone, iphoneLabel) in cases {
                let status = CompanionServiceStatus(printer: .receivingUpdates, relay: .connected, ipad: ipad, iphone: iphone)
                let screen = CompanionReadyScreen(status: status, printerName: "Printer", serialSuffix: "2345", keepAwake: true)
                let view = CompanionScreenView.make(.ready(screen), actions: CompanionScreenActions())
                defer { CompanionScreenView.release(view) }
                for (device, expected) in [(CompanionMobileDevice.ipad, ipadLabel), (.iphone, iphoneLabel)] {
                    let field = try XCTUnwrap(view.descendant("companion.connection." + device.rawValue) as? NSTextField)
                    XCTAssertEqual(field.stringValue, expected)
                    XCTAssertEqual(field.accessibilityValue() as? String, expected)
                    let button = view.descendant("companion.pair" + device.rawValue) as? NSButton
                    XCTAssertNil(button)
                }
            }
        }
    }

    func testAuthenticatedPairingSurvivesPresenceExpiryAndReconnection() throws {
        let now = Date()
        func status(_ state: String, complete: Any, paired: Any) -> CompanionServiceStatus {
            let mobile: [String: Any] = ["schema_version": 1, "expires_after_seconds": 30,
                "ipad": ["state": state], "iphone": ["state": "unreported"]]
            let fleet: [String: Any] = ["schema_version": 1, "expires_after_seconds": 30, "printers": [], "devices": [],
                                        "paired_devices": paired, "pairing_history_complete": complete]
            return CompanionLiveEnvironment.serviceStatus(controller: ["ok": true, "mobile_connections": mobile, "printer_fleet": fleet],
                                                         connector: nil, now: now)
        }
        XCTAssertEqual(status("connected", complete: true, paired: ["ipad"]).row(for: .ipad), .connected)
        for state in ["not_connected", "unreported"] {
            let offline = status(state, complete: true, paired: ["ipad"])
            XCTAssertEqual(offline.row(for: .ipad), .pairedOffline)
            XCTAssertEqual(offline.row(for: .iphone), .notPaired)
        }
        XCTAssertEqual(status("unreported", complete: false, paired: ["ipad"]).row(for: .iphone), .checkApp)
        XCTAssertEqual(status("unreported", complete: 1, paired: ["tablet"]).row(for: .ipad), .checkApp)
        XCTAssertEqual(status("connected", complete: false, paired: []).row(for: .ipad), .connected)
    }

    func testCredentialScopedPairingHistorySurvivesRestartAndClearsWhenKeysRotate() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("private")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let secret = String(repeating: "a", count: 64)
        let scope = "d8340c6ae50dcdb1c4bc71d027c2fa2f803e500331b5b0d88f9acc5913e99931"
        func write(_ name: String, _ document: [String: Any]) throws {
            let url = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            try CompanionSetupFiles.writeNew(JSONSerialization.data(withJSONObject: document), to: url)
        }
        let history = "pairing-history-" + scope + ".json"
        try write("gateway.json", ["secret": secret])
        try CompanionLiveEnvironment.recordCredentialIssue(in: folder, scope: scope)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(history).path))
        try write(history, ["schema_version": 1, "scope": scope, "issued_count": 0])
        let mobile: [String: Any] = ["schema_version": 1, "expires_after_seconds": 30,
                                     "ipad": ["state": "unreported"], "iphone": ["state": "unreported"]]
        try write("connector-health.json", ["pairing_scope": scope, "updated": Date().timeIntervalSince1970, "mobile_connections": mobile])
        var status = await CompanionLiveEnvironment(root: root, home: root).serviceStatus()
        XCTAssertEqual(status.row(for: .ipad), .notPaired)
        try CompanionLiveEnvironment.recordCredentialIssue(in: folder, scope: scope)
        status = await CompanionLiveEnvironment(root: root, home: root).serviceStatus()
        XCTAssertEqual(status.row(for: .ipad), .checkApp)
        try write("further-printers.json", ["schema_version": 3, "scope": scope, "paired_devices": ["ipad"]])
        status = await CompanionLiveEnvironment(root: root, home: root).serviceStatus()
        XCTAssertEqual(status.row(for: .ipad), .pairedOffline)
        XCTAssertEqual(status.row(for: .iphone), .notPaired)
        try CompanionLiveEnvironment.recordCredentialIssue(in: folder, scope: scope)
        try CompanionLiveEnvironment.recordCredentialIssue(in: folder, scope: scope)
        status = await CompanionLiveEnvironment(root: root, home: root).serviceStatus()
        XCTAssertEqual(status.row(for: .iphone), .checkApp)
        let document = try JSONSerialization.jsonObject(with: CompanionSetupFiles.read(folder.appendingPathComponent(history).path)) as? [String: Any]
        XCTAssertEqual(document?["issued_count"] as? Int, 2)
        try write("paired-device-" + scope + "-iphone.json", ["schema_version": 1, "scope": scope, "device_class": "iphone"])
        status = await CompanionLiveEnvironment(root: root, home: root).serviceStatus()
        XCTAssertEqual(status.row(for: .iphone), .pairedOffline)
        try write("gateway.json", ["secret": String(repeating: "b", count: 64)])
        status = await CompanionLiveEnvironment(root: root, home: root).serviceStatus()
        XCTAssertTrue(status.pairedDevices.isEmpty)
        XCTAssertFalse(status.pairingHistoryComplete)
        XCTAssertEqual(status.ipad, .unavailable)
        XCTAssertEqual(status.iphone, .unavailable)
    }

    func testMissingPairReceiptDoesNotClaimTheDeviceSavedItsSetup() async throws {
        let env = FakeFlowEnvironment()
        env.state = installed
        let flow = await make(env)
        flow.pairADevice(.ipad)
        await settle(flow) { digits(flow) != nil }
        let server = try XCTUnwrap(env.servers.first)
        guard case .setup = await server.handoff(.init(printer: nil, confirmsSwitch: false)) else { return XCTFail("Expected setup") }
        server.send(.finished(.sentWithoutReceipt))
        await settle(flow) { flow.screen == .done(awayReady: true, receiptConfirmed: false) }
        let view = CompanionScreenView.make(flow.screen, actions: .init())
        defer { CompanionScreenView.release(view) }
        XCTAssertEqual((view.descendant("companion.message") as? NSTextField)?.stringValue, "Setup sent")
        XCTAssertTrue(env.status.pairedDevices.isEmpty)
    }

    func testPairingAReplacementIsAvailableWhileBothClassesAlreadyPaired() async throws {
        let env = FakeFlowEnvironment()
        env.state = installed
        env.status = .init(printer: .unknown, relay: .connected, ipad: .unreported, iphone: .connected, pairedDevices: [.ipad, .iphone])
        let flow = await make(env)
        let owner = CompanionSetupWindow(flow: flow)
        let window = try XCTUnwrap(owner.window)
        defer { window.close() }
        XCTAssertEqual((window.contentView?.descendant("companion.connection.iPad") as? NSTextField)?.stringValue, "Paired · Offline")
        XCTAssertNil(window.contentView?.descendant("companion.pairiPad"))
        let disclosure = try XCTUnwrap(window.contentView?.descendant("companion.connectionDetails") as? NSButton)
        XCTAssertFalse(disclosure.isAccessibilityExpanded())
        let replace = try XCTUnwrap(window.contentView?.descendant("companion.pairAnother") as? NSButton)
        XCTAssertTrue(window.contentView!.bounds.contains(replace.convert(replace.bounds, to: window.contentView)))
        replace.performClick(nil)
        await settle(flow) { digits(flow) != nil }
        try XCTUnwrap(window.contentView?.descendant("companion.cancelPairing") as? NSButton).performClick(nil)
        await settle(flow) { if case .ready = flow.screen { return true }; return false }
        XCTAssertEqual(env.status.pairedDevices, [.ipad, .iphone])
        XCTAssertTrue(env.fakeInstaller.calls.isEmpty)
    }

    func testDisclosureKeepsExpansionAndKeyboardFocusAcrossDeviceChanges() async throws {
        let env = FakeFlowEnvironment(); env.state = installed
        env.status = .init(printer: .receivingUpdates, relay: .connected, ipad: .unreported, iphone: .unreported)
        let flow = await make(env)
        let owner = CompanionSetupWindow(flow: flow)
        let window = try XCTUnwrap(owner.window)
        defer { window.close() }
        func disclosure() throws -> NSButton {
            try XCTUnwrap(window.contentView?.descendant("companion.connectionDetails") as? NSButton)
        }
        let closed = try disclosure()
        XCTAssertEqual(closed.accessibilityRole(), .disclosureTriangle)
        XCTAssertEqual(closed.accessibilityLabel(), "Connection details")
        XCTAssertFalse(closed.isAccessibilityExpanded())
        for id in ["companion.printer", "companion.localAccess", "companion.fleetScroll"] {
            XCTAssertNil(window.contentView?.descendant(id))
        }
        XCTAssertEqual((window.contentView?.descendant("companion.printerOverviewState") as? NSTextField)?.stringValue, "Receiving updates")
        XCTAssertEqual((window.contentView?.descendant("companion.nonLocalAccess") as? NSTextField)?.stringValue, "Ready")
        XCTAssertEqual((window.contentView?.descendant("companion.refreshStatus") as? NSButton)?.keyEquivalent, "r")
        XCTAssertTrue(window.makeFirstResponder(closed))
        closed.performClick(nil)
        XCTAssertTrue(try disclosure().isAccessibilityExpanded())
        XCTAssertEqual((window.contentView?.descendant("companion.localAccess") as? NSTextField)?.stringValue, "Receiving")
        XCTAssertEqual((window.contentView?.descendant("companion.nonLocalAccess") as? NSTextField)?.stringValue, "Ready")
        let ready = try XCTUnwrap(window.contentView?.descendant("companion.nonLocalAccess") as? NSTextField)
        XCTAssertEqual(ready.accessibilityLabel(), "Away service")
        env.status.ipad = .connected
        owner.refreshVisibleStatus()
        await settle(flow) { if case let .ready(model) = flow.screen { return model.status.ipad == .connected }; return false }
        let refreshed = try disclosure()
        XCTAssertTrue(refreshed.isAccessibilityExpanded())
        XCTAssertTrue(window.firstResponder === refreshed)
        XCTAssertNil(window.contentView?.descendant("companion.pairiPad"))
        XCTAssertNil(window.contentView?.descendant("companion.pairiPhone"))
        XCTAssertNotNil(window.contentView?.descendant("companion.pairAnother"))
        refreshed.performClick(nil)
        XCTAssertFalse(try disclosure().isAccessibilityExpanded())
        XCTAssertNil(window.contentView?.descendant("companion.fleetScroll"))
        XCTAssertEqual((window.contentView?.descendant("companion.nonLocalAccess") as? NSTextField)?.stringValue, "Ready")
    }

    func testEachConfirmedUnpairedDevicePairsInOneClickAndCancelKeepsTheOtherConnection() async throws {
        _ = NSApplication.shared
        for device in CompanionMobileDevice.allCases {
            let other: CompanionMobileDevice = device == .ipad ? .iphone : .ipad
            let env = FakeFlowEnvironment()
            env.state = installed
            env.status = .init(printer: .waitingForUpdate, relay: .connected,
                               ipad: device == .ipad ? .unreported : .connected,
                               iphone: device == .iphone ? .unreported : .connected, pairingHistoryComplete: true)
            let flow = await make(env)
            let owner = CompanionSetupWindow(flow: flow)
            let window = try XCTUnwrap(owner.window)
            defer { window.close() }
            let view = try XCTUnwrap(window.contentView)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                view.layoutSubtreeIfNeeded()
                let disconnected = try XCTUnwrap(view.descendant("companion.connection." + device.rawValue) as? NSTextField)
                XCTAssertEqual(disconnected.accessibilityLabel(), device.rawValue + " connection to this Mac")
                XCTAssertEqual(disconnected.stringValue, "Not paired")
                XCTAssertEqual((view.descendant("companion.connection." + other.rawValue) as? NSTextField)?.stringValue, CompanionWords.connected)
                XCTAssertNil(view.descendant("companion.pair" + other.rawValue))
                let control = try XCTUnwrap(view.descendant("companion.pair" + device.rawValue) as? NSButton)
                let frame = control.convert(control.bounds, to: view)
                let statusFrame = disconnected.convert(disconnected.bounds, to: view)
                XCTAssertTrue(view.bounds.contains(frame))
                XCTAssertFalse(frame.intersects(statusFrame))
            }
            XCTAssertNil(view.descendant("companion.pairAnother"))
            let pair = try XCTUnwrap(view.descendant("companion.pair" + device.rawValue) as? NSButton)
            XCTAssertEqual(pair.title, device.pairTitle)
            pair.performClick(nil)
            await settle(flow) { digits(flow) != nil }
            let code = try XCTUnwrap(window.contentView)
            XCTAssertEqual((code.descendant("companion.message") as? NSTextField)?.stringValue, device.pairTitle)
            XCTAssertEqual((code.descendant("companion.detail") as? NSTextField)?.stringValue, device.pairingInstructions)
            XCTAssertEqual(env.servers.count, 1)
            try XCTUnwrap(code.descendant("companion.cancelPairing") as? NSButton).performClick(nil)
            await settle(flow) { if case .ready = flow.screen { return true }; return false }
            XCTAssertTrue(env.servers[0].cancelled)
            XCTAssertTrue(env.fakeInstaller.calls.isEmpty)
            XCTAssertEqual((window.contentView?.descendant("companion.connection." + other.rawValue) as? NSTextField)?.stringValue, CompanionWords.connected)
        }
    }

    func testPairingTheOtherDeviceExportsTheExistingSetupWithoutChangingItsConnections() async throws {
        for target in CompanionMobileDevice.allCases {
            let env = FakeFlowEnvironment(); env.state = installed
            let oldStatus = CompanionServiceStatus(printer: .receivingUpdates, relay: .connected,
                                                   ipad: target == .ipad ? .disconnected : .connected,
                                                   iphone: target == .iphone ? .disconnected : .connected)
            env.status = oldStatus
            let oldCodes = [printer.serial: Data(Self.secret.utf8)]
            env.savedCodes = oldCodes
            let flow = await make(env)
            flow.pairADevice(target)
            await settle(flow) { digits(flow) != nil }
            let server = try XCTUnwrap(env.servers.first)
            guard case let .setup(bytes) = await server.handoff(.init(printer: nil, confirmsSwitch: false)) else {
                return XCTFail("The paired Mac should export its established configuration")
            }
            XCTAssertEqual(bytes, Data("{\"kind\":\"studio_setup\"}".utf8))
            server.send(.finished(.received))
            await settle(flow) { flow.screen == .done(awayReady: true) }
            XCTAssertEqual(env.state, installed)
            XCTAssertTrue(env.fakeInstaller.calls.isEmpty)
            XCTAssertEqual(env.savedCodes, oldCodes)
            XCTAssertEqual(env.status, oldStatus, "Pairing alone cannot establish a live mobile connection")
        }
    }

    func testVisibleStatusRefreshCoalescesChecksAndSkipsHiddenAndPairingScreens() async throws {
        let env = FakeFlowEnvironment(); env.state = installed
        let flow = await make(env)
        let owner = CompanionSetupWindow(flow: flow)
        let window = try XCTUnwrap(owner.window)
        defer { window.close() }
        XCTAssertEqual(CompanionSetupWindow.statusRefreshInterval, 3)
        let baseline = env.statusChecks
        let gate = FlowGate(); env.statusGate = gate
        owner.refreshVisibleStatus()
        await settle(flow) { env.statusChecks > baseline }
        owner.refreshVisibleStatus()
        await Task.yield()
        XCTAssertEqual(env.statusChecks, baseline + 1)
        env.statusGate = nil
        env.status.ipad = .connected
        gate.release()
        await settle(flow) { if case let .ready(model) = flow.screen { return model.status.ipad == .connected }; return false }
        window.orderOut(nil)
        owner.refreshVisibleStatus()
        await Task.yield()
        XCTAssertEqual(env.statusChecks, baseline + 1)
        window.orderFront(nil)
        flow.pairADevice(.iphone)
        await settle(flow) { digits(flow) != nil }
        owner.refreshVisibleStatus()
        await Task.yield()
        XCTAssertEqual(env.statusChecks, baseline + 1)
    }

    func testPairingDirectionsMatchFreshAndSavedPrinterActions() throws {
        _ = NSApplication.shared
        for device: CompanionMobileDevice? in [nil, .ipad, .iphone] {
            for firstSetup in [false, true] {
                let code = CompanionCodeScreen(line: .pair, digits: "000 123", firstSetup: firstSetup, device: device)
                let view = CompanionScreenView.make(.code(code), actions: .init())
                defer { CompanionScreenView.release(view) }
                func copy(_ id: String) throws -> String {
                    try XCTUnwrap(view.descendant("companion." + id) as? NSTextField).stringValue
                }
                let path = try copy("detail")
                XCTAssertTrue(path.contains("Away from home"))
                XCTAssertTrue(path.contains("For a saved printer, choose Set up away access"))
                XCTAssertFalse(path.contains("Pair a computer"))
                XCTAssertFalse(path.contains("Same network"))
                if device == .ipad { XCTAssertTrue(path.contains("Settings → Connection")) }
                if device == .iphone { XCTAssertTrue(path.contains("Printer → Add printer or Connection")) }
                let instructions = try copy("codeInstructions")
                XCTAssertTrue(instructions.contains("Select this Mac and enter the six digits"))
                XCTAssertEqual(instructions.contains("8-character access code"), firstSetup)
                XCTAssertFalse(instructions.contains("Same network"))
                XCTAssertTrue(try copy("sameNetwork").contains("same network during pairing"))
            }
        }
    }

    func testKeyboardBackPreservesOfferAndRefreshRetainsFocus() async throws {
        _ = NSApplication.shared
        for state in [CompanionInstallState.fresh, installed] {
            let env = FakeFlowEnvironment()
            env.state = state
            env.codes = ["000123"]
            env.status = .init(printer: .receivingUpdates, relay: .connected, ipad: .unreported, iphone: .connected,
                               pairingHistoryComplete: true)
            let flow = await make(env)
            let owner = CompanionSetupWindow(flow: flow)
            let window = try XCTUnwrap(owner.window)
            defer { window.close() }
            func press(_ key: String, code: UInt16, flags: NSEvent.ModifierFlags = []) throws {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
                    charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
                XCTAssertTrue(window.performKeyEquivalent(with: event))
            }
            let pair = try XCTUnwrap(window.contentView?.descendant("companion.pairiPad") as? NSButton)
            XCTAssertTrue(window.makeFirstResponder(pair))
            pair.performClick(nil)
            await settle(flow) { digits(flow) != nil }
            let code = try XCTUnwrap(window.contentView?.descendant("companion.pairingCode") as? NSTextField)
            let name = try XCTUnwrap(window.contentView?.descendant("companion.computerName") as? NSTextField)
            XCTAssertEqual(name.accessibilityValue(), env.computerName())
            XCTAssertEqual(code.stringValue, "000 123")
            XCTAssertEqual(code.accessibilityValue(), "0 0 0 1 2 3")
            XCTAssertTrue(window.firstResponder === window.contentView?.descendant("companion.cancelPairing"))
            try press("\u{1b}", code: 53)
            await settle(flow) { window.contentView?.descendant("companion.pairiPad") != nil }
            XCTAssertTrue(window.firstResponder === window.contentView?.descendant("companion.pairiPad"))
            XCTAssertEqual(env.servers.count, 1)
            if state == .fresh {
                XCTAssertEqual(digits(flow), "000 123")
                XCTAssertFalse(env.servers[0].cancelled)
            } else {
                XCTAssertTrue(env.servers[0].cancelled)
                let refresh = try XCTUnwrap(window.contentView?.descendant("companion.refreshStatus") as? NSButton)
                XCTAssertTrue(window.makeFirstResponder(refresh))
                let checks = env.statusChecks
                env.status = .init(printer: .waitingForUpdate, relay: .disconnected)
                try press("r", code: 15, flags: [.command])
                await settle(flow) { env.statusChecks == checks + 1 }
                XCTAssertEqual((window.contentView?.descendant("companion.nonLocalAccess") as? NSTextField)?.stringValue, "Not ready")
                XCTAssertTrue(window.firstResponder === window.contentView?.descendant("companion.refreshStatus"))
            }
        }
    }

    func testAllScreenBodiesFitBetweenHeaderAndFooter() throws {
        _ = NSApplication.shared
        var samples = CompanionSetupSnapshots.screens
        samples.append(("long-name", .code(.init(line: .pair, digits: "012 345", firstSetup: true,
                                                computerName: String(repeating: "W", count: 80)))))
        var many = CompanionSetupSnapshots.fleetStatus
        many.fleet?.printers[0] = .init(id: "workshop", name: String(repeating: "Long workshop ", count: 8),
                                       host: "192.0.2.11", state: .printing)
        many.fleet?.printers[1].state = .unknown
        many.ipad = .unreported
        many.pairingHistoryComplete = true
        let model = CompanionReadyScreen(status: many, printerName: "Lab", serialSuffix: "1234", keepAwake: true)
        samples.append(("many-details", .ready(model)))
        many.fleet?.printers.removeLast()
        samples.append(("long-single", .ready(.init(status: many, printerName: "Lab", serialSuffix: "1234", keepAwake: true))))
        for (name, screen) in samples {
            let expanded = name.hasSuffix("-details")
            let view = CompanionScreenView.make(screen, actions: .init(detailsExpanded: expanded), maximumHeight: 520)
            defer { CompanionScreenView.release(view) }
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.close() }
            view.layoutSubtreeIfNeeded()
            let frames = view.subviews.map { $0.convert($0.bounds, to: view) }
            for (index, frame) in frames.enumerated() {
                XCTAssertTrue(view.bounds.contains(frame), name + " \(frame)")
                for other in frames.dropFirst(index + 1) { XCTAssertFalse(frame.intersects(other), name + " \(frame), \(other)") }
            }
            if let title = view.descendant("companion.printerOverview"),
               let state = view.descendant("companion.printerOverviewState") {
                XCTAssertLessThanOrEqual(title.convert(title.bounds, to: view).maxX, state.convert(state.bounds, to: view).minX, name)
                XCTAssertTrue(view.bounds.contains(state.convert(state.bounds, to: view)), name)
            }
        }
    }

    func testFirstSetupOffersBothDevicesAndKeepsTheCodeWhenChoosingInstructions() async throws {
        let env = FakeFlowEnvironment()
        let flow = await make(env)
        let initial = try XCTUnwrap(digits(flow))
        let owner = CompanionSetupWindow(flow: flow)
        defer { owner.window?.close() }
        for device in CompanionMobileDevice.allCases {
            let view = try XCTUnwrap(owner.window?.contentView)
            for kind in CompanionMobileDevice.allCases {
                let value = try XCTUnwrap(view.descendant("companion.connection." + kind.rawValue) as? NSTextField)
                XCTAssertEqual(value.stringValue, "Not paired")
                XCTAssertEqual(value.accessibilityValue() as? String, "Not paired")
            }
            try XCTUnwrap(view.descendant("companion.pair" + device.rawValue) as? NSButton).performClick(nil)
            XCTAssertEqual(digits(flow), initial)
            XCTAssertEqual((owner.window?.contentView?.descendant("companion.message") as? NSTextField)?.stringValue, device.pairTitle)
            flow.cancelDevicePairing()
            XCTAssertNotNil(owner.window?.contentView?.descendant("companion.pair" + device.rawValue))
        }
        XCTAssertEqual(env.servers.count, 1)
        XCTAssertFalse(env.servers[0].cancelled)
    }

    func testPrinterStatusRequiresARecentReport() {
        let observed = "2026-11-28T00:00:00.000Z"
        let date = Date(timeIntervalSince1970: 1_795_824_000)
        let status: [String: Any] = ["worker": ["connected": true], "printer": ["observed_at": observed]]
        XCTAssertTrue(CompanionLiveEnvironment.hasCurrentPrinterReport(status, now: date))
        XCTAssertFalse(CompanionLiveEnvironment.hasCurrentPrinterReport(status, now: date.addingTimeInterval(31)))
        XCTAssertFalse(CompanionLiveEnvironment.hasCurrentPrinterReport(status, now: date.addingTimeInterval(-6)))
    }

    func testNoInternetKeepsTryingWithPlainWords() async {
        let env = FakeFlowEnvironment(); env.enrollFailures = [.offline, .retryLater(120), .offline]
        let flow = CompanionSetupFlow(environment: env)
        var seen: [CompanionScreen] = []; flow.onChange = { seen.append($0) }
        await flow.evaluate()
        XCTAssertTrue(seen.contains(.gettingReady(.offline))); XCTAssertTrue(seen.contains(.gettingReady(.relayBusy)))
        XCTAssertEqual(env.sleeps, [10, 120, 40]); XCTAssertEqual(env.events.filter { $0 == "enroll" }.count, 4)
        XCTAssertEqual(digits(flow), "381 042")
    }

    func testRouteGoneBeforeTheFirstPairingEnrollsAgain() async {
        let env = FakeFlowEnvironment(); env.state = .identityOnly; env.route = .gone
        _ = await make(env)
        XCTAssertEqual(env.events, ["route", "enroll", "enroll-finished"])
        XCTAssertEqual(env.fakeInstaller.calls, ["reset-activation", "prepare-identity"])
    }

    func testFinishingAnUpdateRecoversFirst() async {
        let env = FakeFlowEnvironment(); env.state = .updatePending; env.stateAfterRecover = installed
        let flow = await make(env)
        XCTAssertEqual(env.fakeInstaller.calls.first, "recover")
        if case .ready = flow.screen {} else { XCTFail("\(flow.screen)") }
    }

    func testASetUpMacShowsNoCodeUntilPairADevice() async {
        let env = FakeFlowEnvironment(); env.state = installed
        let flow = await make(env)
        XCTAssertEqual(flow.screen, .ready(.init(status: .init(printer: .receivingUpdates, relay: .connected), printerName: "Synthetic H2C", serialSuffix: "2345", keepAwake: true)))
        XCTAssertTrue(env.servers.isEmpty, "A set-up Mac never advertises by itself (F1)")
        flow.pairADevice()
        await settle(flow) { digits(flow) != nil }
        XCTAssertEqual(env.servers.count, 1); XCTAssertEqual(env.servers[0].state, .ready)
        XCTAssertEqual(env.servers[0].offer?.printerSerialSHA256, StudioPairingV3.sha256Hex(Data(printer.serial.utf8)))
        flow.setKeepAwake(false); XCTAssertFalse(env.keepAwake)
    }

    func testUnreadableCodeRouteGoneAndSignOutShowTheCodeByItself() async {
        for setup in [{ (env: FakeFlowEnvironment) in env.readable = false }, { (env: FakeFlowEnvironment) in env.routeGoneInHealth = true }] {
            let env = FakeFlowEnvironment(); env.state = installed; setup(env)
            let flow = await make(env)
            if case let .code(model) = flow.screen { XCTAssertEqual(model.line, .pairAgain); XCTAssertNotNil(model.digits) } else { XCTFail("\(flow.screen)") }
        }
        let env = FakeFlowEnvironment(); env.state = installed
        let flow = await make(env)
        let signedOut = await flow.signOutAll()
        XCTAssertTrue(signedOut)
        XCTAssertEqual(env.fakeInstaller.calls, ["retarget SYNTHETIC12345 192.168.1.22 rotate=true"], "Same printer: only the token and gateway secret change")
        if case let .code(model) = flow.screen { XCTAssertEqual(model.line, .pairAgain) } else { XCTFail("\(flow.screen)") }
    }

    func testNewMacSetsItselfUpOnceAfterThePrinterAcceptedTheCode() async throws {
        let env = FakeFlowEnvironment()
        let flow = await make(env)
        let reply = await env.servers[0].handoff(try handoff())
        guard case .setup = reply else { return XCTFail("\(reply)") }
        // The route check runs before the first export too (review relay #4).
        XCTAssertEqual(env.events.suffix(5), ["check SYNTHETIC12345 192.168.1.22", "save SYNTHETIC12345", "health", "route", "export"])
        XCTAssertEqual(env.fakeInstaller.calls, ["prepare-identity+activation", "prepare-printer SYNTHETIC12345", "activate"])
        env.servers[0].send(.finished(.received))
        await settle(flow) { flow.screen == .done(awayReady: true) }
        XCTAssertFalse(flow.log.joined().contains(Self.secret)); XCTAssertFalse("\(flow.screen)".contains(Self.secret))
    }

    func testRefusedOrUnreachablePrinterWritesNothing() async throws {
        for (result, reason) in [(CompanionPrinterCheck.Result.refused, StudioPairingRecord.Reason.printerRefused), (.unreachable, .printerUnreachable)] {
            for state in [CompanionInstallState.fresh, installed] {
                let env = FakeFlowEnvironment(); env.state = state; env.check = result
                let flow = await make(env)
                if case .ready = flow.screen { flow.pairADevice(); await settle(flow) { digits(flow) != nil } }
                let calls = env.fakeInstaller.calls
                let reply = await env.servers.last!.handoff(try handoff("SYNTHETIC67890", host: "192.168.1.40", confirms: true))
                guard case let .failed(got) = reply else { return XCTFail("\(reply)") }
                XCTAssertEqual(got, reason)
                XCTAssertFalse(env.events.contains { $0.hasPrefix("save") || $0.hasPrefix("delete") || $0 == "kickstart" })
                XCTAssertEqual(env.fakeInstaller.calls, calls, "No installer call after a failed check")
                env.servers.last!.send(.finished(.sentFailure(reason)))
                await settle(flow) { if case let .code(model) = flow.screen { return model.line == .tryAgain }; return false }
                let view = CompanionScreenView.make(flow.screen, actions: .init())
                defer { CompanionScreenView.release(view) }
                let advice = try XCTUnwrap(view.descendant("companion.recovery") as? NSTextField)
                XCTAssertTrue(advice.stringValue.contains(reason == .printerRefused ? "LAN access code" : "shared network"))
                XCTAssertFalse(advice.stringValue.contains(Self.secret))
                XCTAssertFalse(advice.stringValue.contains("SYNTHETIC67890"))
                XCTAssertEqual(env.servers.count, 2)
                XCTAssertEqual(digits(flow), "507 219")
            }
        }
    }

    func testNoPrinterOnANewMacAndUnconfirmedSwitchAreRefused() async throws {
        let env = FakeFlowEnvironment()
        let fresh = await make(env)
        let first = await env.servers[0].handoff(.init(printer: nil, confirmsSwitch: false))
        withExtendedLifetime(fresh) {}
        guard case .failed(.needsPrinter) = first else { return XCTFail("\(first)") }
        let ready = FakeFlowEnvironment(); ready.state = installed
        let flow = await make(ready); flow.pairADevice(); await settle(flow) { digits(flow) != nil }
        let second = await ready.servers[0].handoff(try handoff("SYNTHETIC67890", confirms: false))
        guard case .failed(.needsSwitch) = second else { return XCTFail("\(second)") }
        XCTAssertFalse(ready.events.contains { $0.hasPrefix("check") || $0.hasPrefix("save") })
        // printer: null on a set-up Mac gives its printer (second-iPad shortcut).
        let third = await ready.servers[0].handoff(.init(printer: nil, confirmsSwitch: false))
        guard case .setup = third else { return XCTFail("\(third)") }
    }

    func testPendingSecondaryBlocksPromotionBeforeSavingOrReplacingCredentials() async throws {
        let env = FakeFlowEnvironment()
        env.state = installed
        env.savedCodes[printer.serial] = Data(Self.secret.utf8)
        env.promotionAllowed = false
        let flow = await make(env)
        flow.pairADevice()
        await settle(flow) { digits(flow) != nil }
        let reply = await env.servers[0].handoff(try handoff("SYNTHETIC67890", host: "192.168.1.40", confirms: true))
        guard case .failed(.busy) = reply else { return XCTFail("An unresolved secondary may not become primary") }
        XCTAssertEqual(env.savedCodes, [printer.serial: Data(Self.secret.utf8)])
        XCTAssertTrue(env.fakeInstaller.calls.isEmpty)
        XCTAssertFalse(env.events.contains("export"))
        XCTAssertEqual(env.state, installed)
    }

    func testReadyMacSamePrinterNewCodeNewHostAndSwitch() async throws {
        let env = FakeFlowEnvironment(); env.state = installed; env.savedCodes[printer.serial] = Data(Self.secret.utf8)
        let flow = await make(env); flow.pairADevice(); await settle(flow) { digits(flow) != nil }
        let server = env.servers[0]
        env.events.removeAll()
        // Same serial, host and code: nothing to change, no printer check; the services must answer.
        _ = await server.handoff(try handoff())
        XCTAssertEqual(env.events.filter { !$0.hasPrefix("route") }, ["health", "export"])
        env.events.removeAll()
        // New code: check, replace, restart the service, and see it answer.
        _ = await server.handoff(try handoff(code: "NEW-CODE-9"))
        XCTAssertEqual(env.events.filter { !$0.hasPrefix("route") }, ["check SYNTHETIC12345 192.168.1.22", "save SYNTHETIC12345", "kickstart", "health", "export"])
        env.events.removeAll()
        // New address: host-only retarget.
        _ = await server.handoff(try handoff(host: "192.168.1.77", code: "NEW-CODE-9"))
        XCTAssertEqual(env.fakeInstaller.calls.last, "retarget SYNTHETIC12345 192.168.1.77 rotate=false")
        XCTAssertFalse(env.events.contains { $0.hasPrefix("save") }, "Same code is not saved again")
        env.events.removeAll()
        // Another printer, confirmed: save, retarget with rotate, health, then delete the old item.
        _ = await server.handoff(try handoff("SYNTHETIC67890", host: "192.168.1.40", code: "OTHER-CODE", confirms: true))
        XCTAssertEqual(env.events.filter { !$0.hasPrefix("route") },
                       ["check SYNTHETIC67890 192.168.1.40", "save SYNTHETIC67890", "health", "delete SYNTHETIC12345", "export"])
        XCTAssertEqual(env.fakeInstaller.calls.last, "retarget SYNTHETIC67890 192.168.1.40 rotate=true")
    }

    func testFailedSwitchKeepsTheOldItemAndShowsANewCode() async throws {
        let env = FakeFlowEnvironment(); env.state = installed; env.fakeInstaller.failRetarget = true
        let flow = await make(env); flow.pairADevice(); await settle(flow) { digits(flow) != nil }
        let reply = await env.servers[0].handoff(try handoff("SYNTHETIC67890", host: "192.168.1.40", confirms: true))
        guard case .failed(.setupFailed) = reply else { return XCTFail("\(reply)") }
        XCTAssertFalse(env.events.contains { $0.hasPrefix("delete") })
        env.servers[0].send(.finished(.sentFailure(.setupFailed)))
        await settle(flow) { if case let .code(model) = flow.screen { return model.line == .tryAgain }; return false }
        XCTAssertEqual(env.servers.count, 2)
    }

    func testCodeNotSavedAndUnhealthyMapToTheirReasons() async throws {
        let env = FakeFlowEnvironment(); env.saveResult = .savedButUnreadable
        let flow = await make(env)
        let first = await env.servers[0].handoff(try handoff())
        guard case .failed(.codeNotSaved) = first else { return XCTFail("\(first)") }
        XCTAssertFalse(env.fakeInstaller.calls.contains { $0.hasPrefix("prepare-printer") })
        let sick = FakeFlowEnvironment(); sick.healthy = false
        let other = await make(sick)
        let second = await sick.servers[0].handoff(try handoff())
        guard case .failed(.setupFailed) = second else { return XCTFail("\(second)") }
        withExtendedLifetime((flow, other)) {}
    }

    func testRouteGoneAfterInstallReroutesBeforeExport() async throws {
        let env = FakeFlowEnvironment(); env.state = installed; env.savedCodes[printer.serial] = Data(Self.secret.utf8); env.route = .gone
        let flow = await make(env); flow.pairADevice(); await settle(flow) { digits(flow) != nil }
        _ = await env.servers[0].handoff(try handoff())
        XCTAssertEqual(env.fakeInstaller.calls.last, "reroute")
        XCTAssertEqual(env.events.suffix(5), ["route", "enroll", "enroll-finished", "health", "export"])
    }

    // MARK: Review fixes (15 Nov)

    func testATriedCodeThatStopsBeingVisibleCountsAsAFailedCode() async {
        // Review protocol #1: a LAN device can make Bonjour drop the code after two wrong tries.
        let env = FakeFlowEnvironment()
        let flow = await make(env)
        env.servers[0].send(.finished(.unavailable(tried: true)))
        await settle(flow) { env.servers.count == 2 && digits(flow) != nil }
        XCTAssertEqual(env.sleeps, [5], "Counted like a used-up code: the short wait, then one new code")
        env.servers[1].send(.finished(.unavailable(tried: true)))
        await settle(flow) { flow.screen == .code(.init(line: .paused(guessing: true), digits: nil, firstSetup: true)) }
        flow.becameActive()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(env.servers.count, 2, "Coming back to the window does not end a pause")
        // A code nobody tried still waits for the network.
        let other = FakeFlowEnvironment()
        let second = await make(other)
        other.servers[0].send(.finished(.unavailable(tried: false)))
        await settle(second) { if case let .code(model) = second.screen { return model.line == .networkUnavailable }; return false }
        XCTAssertTrue(other.sleeps.isEmpty)
        second.retrySetup()
        await settle(second) { other.servers.count == 2 && digits(second) != nil }
    }

    func testAnInstallerStillRunningAfterTheSetupCapIsAwaitedAndReadBack() async throws {
        // Review protocol #3 (scenario A): the session ended at the 150 s cap, the switch went on.
        let env = FakeFlowEnvironment(); env.state = installed; env.savedCodes[printer.serial] = Data(Self.secret.utf8)
        let gate = FlowGate(); env.fakeInstaller.retargetGate = gate
        let other = CompanionPrinter(name: "Synthetic H2C", host: "192.168.1.40", serial: "SYNTHETIC67890")
        env.fakeInstaller.committed = { printer in env.state = .installed(.init(printer: printer, certificateSHA256: String(repeating: "e5", count: 32), app: "/Applications/Studio Companion.app")) }
        let flow = await make(env); flow.pairADevice(); await settle(flow) { digits(flow) != nil }
        let server = env.servers[0]
        let message = try handoff(other.serial, host: other.host, code: "OTHER-CODE", confirms: true)
        let reply = Task { await server.handoff(message) }
        await settle(flow) { env.fakeInstaller.calls.contains { $0.hasPrefix("retarget") } }
        server.send(.finished(.sentFailure(.setupFailed)))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(flow.screen, .settingUp, "No new code while the switch still runs")
        XCTAssertEqual(env.servers.count, 1)
        gate.release()
        guard case .setup = await reply.value else { return XCTFail("the late switch finished") }
        await settle(flow) { env.servers.count == 2 && digits(flow) != nil }
        if case let .code(model) = flow.screen { XCTAssertEqual(model.line, .tryAgain) } else { XCTFail("\(flow.screen)") }
        XCTAssertEqual(env.servers[1].offer?.printerSerialSHA256, StudioPairingV3.sha256Hex(Data(other.serial.utf8)), "The next offer names the printer on disk")
    }

    func testACommittedSwitchWithAFailedHealthCheckKnowsItsNewPrinter() async throws {
        // Review protocol #4: the switch committed, the second health check timed out.
        let env = FakeFlowEnvironment(); env.state = installed; env.savedCodes[printer.serial] = Data(Self.secret.utf8)
        let flow = await make(env); flow.pairADevice(); await settle(flow) { digits(flow) != nil }
        env.healthy = false
        let switched = await env.servers[0].handoff(try handoff("SYNTHETIC67890", host: "192.168.1.40", code: "OTHER-CODE", confirms: true))
        guard case .failed(.setupFailed) = switched else { return XCTFail("\(switched)") }
        XCTAssertFalse(env.events.contains { $0.hasPrefix("delete") }, "The old item stays until the Mac is healthy")
        // An iPad that still has the old printer is now a switch, not "unchanged" (it would get the new printer's setup).
        let old = await env.servers[0].handoff(try handoff())
        guard case .failed(.needsSwitch) = old else { return XCTFail("\(old)") }
        XCTAssertFalse(env.events.contains("export"))
    }

    func testAJournalLeftOpenByAFailedSwitchIsRecoveredBeforeTheNextCode() async throws {
        // Review relay #3: a failed installer call left private/update.json open.
        let env = FakeFlowEnvironment(); env.state = installed; env.fakeInstaller.failRetarget = true
        let flow = await make(env); flow.pairADevice(); await settle(flow) { digits(flow) != nil }
        var seen: [CompanionScreen] = []; flow.onChange = { seen.append($0) }
        env.state = .updatePending; env.stateAfterRecover = installed
        _ = await env.servers[0].handoff(try handoff("SYNTHETIC67890", host: "192.168.1.40", confirms: true))
        env.servers[0].send(.finished(.sentFailure(.setupFailed)))
        await settle(flow) { env.servers.count == 2 && digits(flow) != nil }
        XCTAssertEqual(env.fakeInstaller.calls.last, "recover")
        XCTAssertTrue(seen.contains(.finishingUpdate))
        if case let .code(model) = flow.screen { XCTAssertEqual(model.line, .tryAgain) } else { XCTFail("\(flow.screen)") }
    }

    func testServicesThatNeverStartedAreStartedBeforeTheIPadHearsAllSet() async throws {
        // Review relay #2: installed, but the first activate needed attention.
        let env = FakeFlowEnvironment(); env.state = installed; env.savedCodes[printer.serial] = Data(Self.secret.utf8)
        env.healthAnswers = [false]
        let flow = await make(env)
        XCTAssertEqual(env.fakeInstaller.calls, ["activate"], "Opening the window starts them again")
        flow.pairADevice(); await settle(flow) { digits(flow) != nil }
        env.events.removeAll(); env.healthAnswers = [false, true]
        let same = await env.servers[0].handoff(try handoff())
        guard case .setup = same else { return XCTFail("\(same)") }
        XCTAssertEqual(env.fakeInstaller.calls, ["activate", "activate"])
        XCTAssertEqual(env.events.filter { $0 != "route" }, ["health", "health", "export"])
        // Still not answering: the iPad hears it didn't work, never "All set".
        env.events.removeAll(); env.healthy = false
        for message in [try handoff(), StudioPairingHandoffMessage(printer: nil, confirmsSwitch: false)] {
            let reply = await env.servers[0].handoff(message)
            guard case .failed(.setupFailed) = reply else { return XCTFail("\(reply)") }
        }
        XCTAssertFalse(env.events.contains("export"))
    }

    func testTheFirstExportChecksTheRouteAndAFailedRerouteDropsItsSecrets() async throws {
        // Review relay #4 and #5b.
        let env = FakeFlowEnvironment()
        let flow = await make(env)
        XCTAssertEqual(env.staleDiscards, 1, "Every start drops a stale pending enrollment")
        env.route = .gone
        let first = await env.servers[0].handoff(try handoff())
        guard case .setup = first else { return XCTFail("\(first)") }
        XCTAssertEqual(env.fakeInstaller.calls.suffix(3), ["prepare-printer SYNTHETIC12345", "activate", "reroute"])
        XCTAssertEqual(env.events.suffix(4), ["route", "enroll", "enroll-finished", "export"])
        let ready = FakeFlowEnvironment(); ready.state = installed; ready.savedCodes[printer.serial] = Data(Self.secret.utf8)
        ready.route = .gone; ready.fakeInstaller.failReroute = true
        let other = await make(ready); other.pairADevice(); await settle(other) { digits(other) != nil }
        ready.events.removeAll()
        let failed = await ready.servers[0].handoff(try handoff())
        guard case .failed(.setupFailed) = failed else { return XCTFail("\(failed)") }
        XCTAssertEqual(ready.events, ["route", "enroll", "enroll-finished"], "The new route's secrets don't stay on disk")
        withExtendedLifetime(flow) {}
    }

    func testGuessingLimitsHoldAcrossCodes() async {
        let env = FakeFlowEnvironment()
        let flow = await make(env)
        // First failed code: a short wait, then one new code.
        env.servers[0].send(.finished(.usedUp))
        await settle(flow) { env.servers.count == 2 && digits(flow) == "507 219" }
        XCTAssertEqual(env.sleeps, [5])
        // Second failed code: paused.
        env.servers[1].send(.finished(.expired(tried: true)))
        await settle(flow) { flow.screen == .code(.init(line: .paused(guessing: true), digits: nil, firstSetup: true)) }
        XCTAssertEqual(env.servers.count, 2)
        // Show a code: after 30 s, then two more failed codes allowed; the next wait doubles.
        flow.showACode()
        await settle(flow) { env.servers.count == 3 && digits(flow) != nil }
        XCTAssertEqual(env.sleeps, [5, 30])
        env.servers[2].send(.finished(.usedUp))
        await settle(flow) { env.servers.count == 4 }
        env.servers[3].send(.finished(.usedUp))
        await settle(flow) { if case let .code(model) = flow.screen { return model.line == .paused(guessing: true) }; return false }
        flow.showACode()
        await settle(flow) { env.servers.count == 5 }
        XCTAssertEqual(env.sleeps, [5, 30, 5, 60])
        // A failure behind a correct code does not count.
        env.servers[4].send(.finished(.broken))
        await settle(flow) { env.servers.count == 6 }
        if case let .code(model) = flow.screen { XCTAssertEqual(model.line, .tryAgain) } else { XCTFail("\(flow.screen)") }
        XCTAssertEqual(env.sleeps.count, 4)
    }

    func testUntriedCodesRenewForThirtyMinutesThenPause() async {
        let env = FakeFlowEnvironment()
        let flow = await make(env)
        env.servers[0].send(.finished(.expired(tried: false)))
        await settle(flow) { env.servers.count == 2 }
        XCTAssertTrue(env.sleeps.isEmpty, "An untried code renews at once")
        env.clock = env.clock.addingTimeInterval(31 * 60)
        env.servers[1].send(.finished(.expired(tried: false)))
        await settle(flow) { flow.screen == .code(.init(line: .paused(guessing: false), digits: nil, firstSetup: true)) }
        flow.showACode()
        await settle(flow) { env.servers.count == 3 }
        XCTAssertTrue(env.sleeps.isEmpty, "No wait after a pause nobody caused")
    }

    func testLocalNetworkDeniedShowsTheSettingsLineAndRetriesWhenActive() async {
        let env = FakeFlowEnvironment()
        let flow = await make(env)
        env.servers[0].send(.localNetworkDenied)
        await settle(flow) { if case let .code(model) = flow.screen { return model.line == .needsNetwork }; return false }
        flow.becameActive()
        await settle(flow) { env.servers.count == 2 && digits(flow) != nil }
    }

    func testWordsArePlainAndCarryNoTechnicalTerms() {
        for word in CompanionWords.all {
            for banned in ["invitation", "Prepare", "Advanced", "file", "relay", "Keychain", "token", "Bonjour", "PAKE", "error", "Error"] {
                XCTAssertFalse(word.contains(banned), "\(word) contains \(banned)")
            }
            XCTAssertLessThanOrEqual(word.count, 110)
        }
    }

    func testAppLocationRules() {
        let home = URL(fileURLWithPath: "/tmp/synthetic-user")
        let none = CompanionAppLocation.Probe(isLink: { _ in false }, readOnly: { _ in false })
        func check(_ path: String, installed: String? = nil, probe: CompanionAppLocation.Probe? = nil) -> CompanionAppLocation.Verdict {
            CompanionAppLocation.check(bundle: URL(fileURLWithPath: path), home: home, installedApp: installed, probe: probe ?? none)
        }
        XCTAssertEqual(check("/Applications/Studio Companion.app"), .ok)
        XCTAssertEqual(check("/tmp/synthetic-user/Applications/Studio Companion.app"), .ok)
        for path in ["/tmp/synthetic-user/Downloads/Studio Companion.app", "/Volumes/Studio Companion/Studio Companion.app",
                     "/private/var/folders/ab/cd/T/AppTranslocation/1234/d/Studio Companion.app", "/Applications/Tools/Studio Companion.app",
                     "/tmp/other-user/Applications/Studio Companion.app"] {
            XCTAssertEqual(check(path), .wrongPlace, path)
        }
        XCTAssertEqual(check("/Applications/Studio Companion.app", probe: .init(isLink: { $0 == "/Applications/Studio Companion.app" }, readOnly: { _ in false })), .wrongPlace)
        XCTAssertEqual(check("/Applications/Studio Companion.app", probe: .init(isLink: { _ in false }, readOnly: { _ in true })), .wrongPlace)
        XCTAssertEqual(check("/Applications/Studio Companion.app", installed: "/tmp/synthetic-user/Applications/Studio Companion.app"), .anotherCopy)
        XCTAssertEqual(check("/Applications/Studio Companion.app", installed: "/Applications/Studio Companion.app"), .ok)
    }

    func testPowerPolicy() {
        XCTAssertTrue(CompanionPowerPolicy.enabled(stored: nil)); XCTAssertFalse(CompanionPowerPolicy.enabled(stored: false))
        XCTAssertTrue(CompanionPowerPolicy.shouldHold(onACPower: true, enabled: true))
        XCTAssertFalse(CompanionPowerPolicy.shouldHold(onACPower: false, enabled: true))
        XCTAssertFalse(CompanionPowerPolicy.shouldHold(onACPower: true, enabled: false))
        var ac = true, enabled = true, created = 0, released: [UInt32] = []
        let keepAwake = CompanionKeepAwake(system: .init(onACPower: { ac }, enabled: { enabled }, create: { created += 1; return 7 }, release: { released.append($0) }))
        keepAwake.evaluate(); keepAwake.evaluate(); XCTAssertEqual(created, 1); XCTAssertEqual(keepAwake.assertion, 7)
        ac = false; keepAwake.evaluate(); XCTAssertEqual(released, [7]); XCTAssertNil(keepAwake.assertion)
        ac = true; enabled = false; keepAwake.evaluate(); XCTAssertEqual(created, 1)
        enabled = true; keepAwake.evaluate(); XCTAssertEqual(created, 2); keepAwake.stop(); XCTAssertEqual(released, [7, 7])
    }
}

extension CompanionSetupFlowTests {
    private var previous: URL { URL(fileURLWithPath: "/Applications/Polyform Slicer Companion.app") }
    private var candidate: URL { URL(fileURLWithPath: "/Applications/Polyform Slicer Companion 29.app") }
    private var plan: String { String(repeating: "ab", count: 32) }
    private func receipt(_ status: String, to: String = "29", seal: String? = nil, actions: Int = 0) -> Data {
        try! JSONSerialization.data(withJSONObject: ["status": status, "installed_build": "28", "new_build": to,
                                                      "plan_sha256": seal ?? plan, "printer_actions": actions])
    }
    func testCustomerUpdateButtonConsumesOnlyOneReviewedPlan() async throws {
        _ = NSApplication.shared
        let env = FakeFlowEnvironment(), gate = FlowGate()
        env.verdict = .anotherCopy
        var calls: [[String]] = []
        env.customerUpdate = .init(installed: previous, candidate: candidate) { args in
            calls.append(args)
            if calls.count == 1 { return (0, self.receipt("reviewed")) }
            await gate.wait()
            return (0, self.receipt("committed"))
        }
        let flow = CompanionSetupFlow(environment: env)
        await flow.evaluate()
        XCTAssertEqual(flow.screen, .upgrade(.review(previous: "28", next: "29")))
        XCTAssertEqual(calls, [["-m", "controller.fresh_update", "inspect-install", "--candidate", candidate.path]])
        var actions = CompanionScreenActions()
        actions.installUpdate = { flow.installReviewedUpdate() }
        let view = CompanionScreenView.make(flow.screen, actions: actions)
        defer { CompanionScreenView.release(view) }
        let button = try XCTUnwrap(view.descendant("companion.installUpdate") as? NSButton)
        XCTAssertEqual(button.keyEquivalent, "")
        button.performClick(nil)
        button.performClick(nil)
        flow.close()
        await flow.evaluate()
        await settle(flow) { calls.count == 2 }
        XCTAssertTrue(flow.installingUpdate)
        XCTAssertEqual(calls.last, ["-m", "controller.fresh_update", "apply-install", "--candidate", candidate.path, "--expected-plan", plan])
        gate.release()
        await settle(flow) { flow.screen == .upgrade(.installed("29")) }
        XCTAssertEqual(flow.updatedLocation, previous)
        flow.installReviewedUpdate()
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(env.events.isEmpty && env.fakeInstaller.calls.isEmpty && env.servers.isEmpty)
        XCTAssertEqual(env.staleDiscards, 0)
    }

    func testFailedUpdateRequiresNewReviewAndSuppressesUnknownOutcomes() async {
        let env = FakeFlowEnvironment()
        env.verdict = .anotherCopy
        var calls = 0
        env.customerUpdate = .init(installed: previous, candidate: candidate) { _ in
            calls += 1
            if calls == 2 {
                return (1, Data(#"{"status":"failed","error":"update_failed_previous_restored","printer_actions":0}"#.utf8))
            }
            return (0, self.receipt("reviewed"))
        }
        let flow = CompanionSetupFlow(environment: env)
        await flow.evaluate()
        flow.installReviewedUpdate()
        await settle(flow) { flow.screen == .upgrade(.problem(.restored)) }
        flow.installReviewedUpdate()
        XCTAssertNil(flow.updatedLocation)
        XCTAssertEqual(calls, 2)
        flow.checkUpdateAgain()
        await settle(flow) { flow.screen == .upgrade(.review(previous: "28", next: "29")) }
        XCTAssertEqual(calls, 3)
        for code in ["backup_unavailable", "rollback_incomplete", "unexpected", "newer_build_required"] {
            let screen = CompanionScreen.upgrade(.problem(.init(code: code)))
            let view = CompanionScreenView.make(screen, actions: CompanionScreenActions())
            XCTAssertNil(view.descendant("companion.installUpdate"))
            XCTAssertNil(view.descendant("companion.recheckUpdate"))
            CompanionScreenView.release(view)
        }
    }

    func testRejectsUnconfirmedDowngradeOrMismatchedCommit() async {
        for data in [Data(), receipt("reviewed", to: "28"), receipt("reviewed", to: "27"), receipt("reviewed", seal: "bad"),
                     receipt("reviewed", actions: 1), receipt("committed", seal: String(repeating: "a", count: 64)),
                     receipt("committed", to: "30"), receipt("unknown")] {
            let updater = CompanionCustomerUpdate(installed: previous, candidate: candidate) { _ in (0, data) }
            do {
                let review: CompanionCustomerUpdate.Review? = String(decoding: data, as: UTF8.self).contains("committed")
                    ? .init(installed: "28", offered: "29", seal: plan) : nil
                _ = try await updater.perform(review: review)
                XCTFail("Unexpected acceptance")
            } catch { XCTAssertEqual(error as? CompanionCustomerUpdate.Problem, .incomplete) }
        }
    }

    func testFinderReplacementStopsBeforePairingOrServiceStart() async throws {
        let env = FakeFlowEnvironment()
        env.matches = false
        env.state = installed
        let flow = CompanionSetupFlow(environment: env)
        await flow.evaluate()
        XCTAssertEqual(flow.screen, .upgrade(.replaced))
        XCTAssertTrue(env.events.isEmpty && env.fakeInstaller.calls.isEmpty && env.servers.isEmpty)
        XCTAssertEqual(env.staleDiscards, 0)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Original.app")
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = app.appendingPathComponent("Contents/Resources/FreshRuntime/manifest.json")
        let helper = app.appendingPathComponent("Contents/MacOS/studio-printer-link")
        let payload = Data("28".utf8)
        let hash = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        func matches() -> Bool {
            CompanionCustomerUpdate.matchesInstallation(app: app, runtimeSeal: hash, executableSeal: hash)
        }
        XCTAssertFalse(matches())
        for file in [runtime, helper] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: file)
        }
        XCTAssertTrue(matches())
        for file in [runtime, helper] {
            try Data("29".utf8).write(to: file)
            XCTAssertFalse(matches())
            try payload.write(to: file)
        }
        let journal: [String: Any] = ["app": app.path, "customer_install": [:] as [String: String]]
        func pending(_ phase: String) -> Bool {
            CompanionLiveEnvironment.needsRecovery(journal: journal, phase: phase, app: app)
        }
        XCTAssertFalse(pending("committed"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".studio-companion-update"), withIntermediateDirectories: true)
        XCTAssertTrue(pending("committed"))
        XCTAssertTrue(pending("switched"))
        XCTAssertFalse(pending("rolled_back"))
    }
}
