import AppKit
import Foundation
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
    let fakeInstaller = Installer()
    var installer: any CompanionInstalling { fakeInstaller }
    var events: [String] = []
    var enrollFailures: [CompanionRelayEnrollment.Failure] = []
    var route = CompanionRelayEnrollment.RouteStatus.ok
    var routeGoneInHealth = false
    var readable = true
    var savedCodes: [String: Data] = [:]
    var saveResult: SaveOutcome?
    var check = CompanionPrinterCheck.Result.accepted
    var healthy = true
    /// Answers for the next health checks, in order; then `healthy`.
    var healthAnswers: [Bool] = []
    var staleDiscards = 0
    var away = true
    var status = CompanionServiceStatus.working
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
        XCTAssertEqual(flow.screen, .code(.init(line: .pair, digits: "381 042", firstSetup: true)))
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
            env.status = awayReady ? .working : .awayOff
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
            XCTAssertEqual(text("companion.reopenStatus"), "To check the connection, reopen PolyformSlicer Companion from Applications.")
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
        XCTAssertEqual(flow.screen, .ready(.init(status: .working, printerName: "Synthetic H2C", serialSuffix: "2345", keepAwake: true)))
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
