import Combine
import Foundation
import Network
import XCTest
@testable import Studio

/// The pure decisions of "Pair a computer" (design I-3, I-4, I-6): which Mac is picked, when the
/// code can be typed, which dialogs an offer calls for, and which one line each failure shows.
@MainActor final class StudioConnectionPairingDecisionTests: XCTestCase {
    private func mac(_ id: Character, name: String = "Workshop Mac", version: Int = 3, hint: String? = "0123456789abcdef",
                     ready: Bool = false) -> StudioDiscoveredComputer {
        let session = String(repeating: id, count: 32)
        return .init(id: session, name: name, endpoint: .service(name: session, type: "_studio-pair._tcp", domain: "local.", interface: nil),
                     version: version, macHint: version >= 3 ? hint : nil, isReady: ready)
    }
    private func offer(printer: String?, pin: String = String(repeating: "a", count: 64)) throws -> StudioPairingOffer {
        // Through the strict decoder, as the iPad gets it.
        try StudioPairingOffer.decode(StudioPairingOffer(sessionID: String(repeating: "1", count: 32), certificateSHA256: pin,
                                                         printerSerialSHA256: printer, replyKey: Data(repeating: 9, count: 32)).encoded(),
                                      sessionID: String(repeating: "1", count: 32))
    }

    func testOfflineMacNoticeDoesNotReplaceSubstantivePairingOrRecoveryFailures() {
        for message in [StudioMacPairingWords.wrongCode, StudioMacPairingWords.printerRefused,
                        StudioSetupError.recoveryRequired.localizedDescription] {
            let notice = StudioMacPairingNotice.resolve(message: message, printerMessage: nil, discoveryMessage: nil,
                                                       permissionDenied: false, availability: .unavailable, macStep: true)
            XCTAssertEqual(notice.text, message)
            XCTAssertFalse(notice.opensSettings)
        }
        let waiting = StudioMacPairingNotice.resolve(message: StudioMacPairingWords.noAnswer, printerMessage: nil,
                                                    discoveryMessage: nil, permissionDenied: false,
                                                    availability: .unavailable, macStep: true)
        XCTAssertEqual(waiting.text, StudioMacPairingWords.noWiFi)
        XCTAssertFalse(waiting.opensSettings)
    }

    func testPermissionNoticePrecedesOfflineAndUnknownNeverMeansOffline() {
        for denied in [StudioComputerLocalAvailability.denied, .unavailable] {
            let notice = StudioMacPairingNotice.resolve(message: nil, printerMessage: nil, discoveryMessage: nil,
                                                       permissionDenied: true, availability: denied, macStep: true)
            XCTAssertEqual(notice.text, StudioMacPairingWords.localNetworkPermission)
            XCTAssertTrue(notice.opensSettings)
        }
        for available in [StudioComputerLocalAvailability.unknown, .available] {
            let notice = StudioMacPairingNotice.resolve(message: nil, printerMessage: nil, discoveryMessage: nil,
                                                       permissionDenied: false, availability: available, macStep: true)
            XCTAssertNil(notice.text)
            XCTAssertFalse(notice.opensSettings)
        }
    }

    func testFirstSetupUsesItsHostDismissalButShortcutAndLaterDeferralStayDistinct() {
        XCTAssertNil(StudioMacPairingRules.inlineBackTitle(pairsMac: true, shortcut: false, hasFirstSetupDismissal: true))
        XCTAssertEqual(StudioMacPairingRules.inlineBackTitle(pairsMac: false, shortcut: true, hasFirstSetupDismissal: true), "Back")
        XCTAssertEqual(StudioMacPairingRules.inlineBackTitle(pairsMac: true, shortcut: true, hasFirstSetupDismissal: true), "Back")
        XCTAssertEqual(StudioMacPairingRules.inlineBackTitle(pairsMac: true, shortcut: false, hasFirstSetupDismissal: false), "Not now")
        XCTAssertEqual(StudioMacPairingRules.inlineBackTitle(pairsMac: false, shortcut: false, hasFirstSetupDismissal: false), "Back")
    }

    func testCodeStepNeedsAProvedPrinterForAV3Mac() {
        XCTAssertFalse(StudioMacPairingRules.codeEnabled(selected: nil, printerProven: true, shortcut: false))
        XCTAssertFalse(StudioMacPairingRules.codeEnabled(selected: mac("a"), printerProven: false, shortcut: false))
        XCTAssertTrue(StudioMacPairingRules.codeEnabled(selected: mac("a"), printerProven: true, shortcut: false))
        XCTAssertTrue(StudioMacPairingRules.codeEnabled(selected: mac("a", ready: true), printerProven: false, shortcut: true),
                      "The shortcut takes the Mac's printer")
        XCTAssertTrue(StudioMacPairingRules.codeEnabled(selected: mac("a", version: 2), printerProven: false, shortcut: false),
                      "A v2 Mac sends its own printer, as today")
    }

    func testOneMacIsPickedButLookalikesNeverAre() {
        XCTAssertEqual(StudioMacPairingRules.automaticPick([mac("a")], pairedPin: nil)?.id, mac("a").id)
        XCTAssertNil(StudioMacPairingRules.automaticPick([mac("a"), mac("b")], pairedPin: nil), "Same name and hint: Choose your Mac")
        XCTAssertNil(StudioMacPairingRules.automaticPick([mac("a", name: "One"), mac("b", name: "Two")], pairedPin: "0123456789abcdef" + String(repeating: "0", count: 48)),
                     "Same hint, different names: still a lookalike")
        let own = mac("a", name: "Studio Mac", hint: "1111111111111111"), other = mac("b", name: "Other Mac", hint: "2222222222222222")
        XCTAssertEqual(StudioMacPairingRules.automaticPick([own, other], pairedPin: "1111111111111111" + String(repeating: "0", count: 48))?.id, own.id,
                       "The iPad's own paired Mac first, by its hint")
        XCTAssertNil(StudioMacPairingRules.automaticPick([own, other], pairedPin: nil))
        XCTAssertTrue(StudioMacPairingRules.hasLookalikes([mac("a", name: "Mac", version: 2), mac("b", name: "Mac", version: 2)]))
        XCTAssertFalse(StudioMacPairingRules.hasLookalikes([own, other]))
    }

    func testTheSameMacIsFollowedToItsNextCode() {
        let first = mac("a"), next = mac("b")
        XCTAssertEqual(StudioMacPairingRules.successor(of: first, in: [next])?.id, next.id)
        XCTAssertNil(StudioMacPairingRules.successor(of: first, in: [mac("b", hint: "ffffffffffffffff")]))
        XCTAssertNil(StudioMacPairingRules.successor(of: first, in: [next, mac("c")]), "Two candidates: nothing is picked")
        XCTAssertNil(StudioMacPairingRules.successor(of: mac("a", version: 2), in: [mac("b", version: 2)]), "v2 has no hint")
    }

    func testDialogsFollowTheAuthenticatedOffer() throws {
        let own = String(repeating: "e", count: 64), pin = String(repeating: "a", count: 64)
        XCTAssertEqual(StudioMacPairingRules.dialogs(for: try offer(printer: nil), ownSerialSHA256: own, pairedPin: nil, macName: "Mac"), [],
                       "A new Mac: no question")
        XCTAssertEqual(StudioMacPairingRules.dialogs(for: try offer(printer: own), ownSerialSHA256: own, pairedPin: pin, macName: "Mac"), [],
                       "The same printer and the same Mac")
        XCTAssertEqual(StudioMacPairingRules.dialogs(for: try offer(printer: String(repeating: "f", count: 64)), ownSerialSHA256: own,
                                                     pairedPin: nil, macName: "Mac"), [.switchPrinter])
        XCTAssertEqual(StudioMacPairingRules.dialogs(for: try offer(printer: nil, pin: String(repeating: "b", count: 64)), ownSerialSHA256: own,
                                                     pairedPin: pin, macName: "Workshop Mac"), [.newMac(name: "Workshop Mac")])
        XCTAssertEqual(StudioMacPairingRules.dialogs(for: try offer(printer: String(repeating: "f", count: 64), pin: String(repeating: "b", count: 64)),
                                                     ownSerialSHA256: own, pairedPin: pin, macName: "M"), [.switchPrinter, .newMac(name: "M")])
        XCTAssertEqual(StudioMacPairingRules.dialogs(for: try offer(printer: String(repeating: "f", count: 64)), ownSerialSHA256: nil,
                                                     pairedPin: nil, macName: "M"), [], "The shortcut takes the Mac's printer: no switch")
        XCTAssertTrue(StudioMacPairingRules.switchesPrinter(offer: try offer(printer: String(repeating: "f", count: 64)), ownSerialSHA256: own))
        XCTAssertFalse(StudioMacPairingRules.switchesPrinter(offer: try offer(printer: own), ownSerialSHA256: own))
        XCTAssertFalse(StudioMacPairingRules.switchesPrinter(offer: try offer(printer: nil), ownSerialSHA256: own))
        XCTAssertEqual(StudioPairingDialog.switchPrinter.title, "Use this printer on your computer?")
        XCTAssertEqual(StudioPairingDialog.switchPrinter.confirm, "Use this printer")
        XCTAssertEqual(StudioPairingDialog.newMac(name: "Workshop Mac").title, "Use this computer instead?")
        XCTAssertEqual(StudioPairingDialog.newMac(name: "Workshop Mac").message, "Your computer, Workshop Mac, will handle the non-local connection.")
    }

    func testDialogGateAsksInTurnAndClosesItselfAfterItsLimit() async {
        // The limit covers both dialogs together, so the pause between them is kept short here.
        let gate = StudioPairingDialogGate(limit: .milliseconds(200), gap: .milliseconds(10))
        let decision = Task { await gate.decide([.switchPrinter, .newMac(name: "Mac")], switchesPrinter: true) }
        await waitFor { gate.current == .switchPrinter }
        gate.answer(true)
        await waitFor { gate.current == .newMac(name: "Mac") }
        gate.answer(true)
        let result = await decision.value
        XCTAssertEqual(result, .proceed(switchPrinter: true)); XCTAssertTrue(gate.confirmedNewMac)
        // Nobody answers: it closes by itself and says so.
        let timeout = await gate.decide([.switchPrinter], switchesPrinter: true)
        XCTAssertEqual(timeout, .cancel(timedOut: true)); XCTAssertNil(gate.current)
        XCTAssertEqual(StudioMacPairingWords.line(for: StudioPairingV3Failure.declined(timedOut: true)), StudioMacPairingWords.dialogClosed)
        XCTAssertNil(StudioMacPairingWords.line(for: StudioPairingV3Failure.declined(timedOut: false)), "Cancel by the person needs no line")
        // A stage update from an older pairing is ignored.
        let old = gate.begin(); let current = gate.begin()
        gate.settingUp(run: old); XCTAssertEqual(gate.stage, .checking)
        gate.settingUp(run: current); XCTAssertEqual(gate.stage, .settingUp)
        gate.reset(); XCTAssertEqual(gate.stage, .idle)
    }

    /// Review 15 Nov 2026, protocol finding 2: the Mac allows 60 s from its offer for the whole
    /// choice, so the second dialog gets only what is left of the one limit, not a limit of its own.
    func testTwoDialogsShareOneLimit() async {
        let gate = StudioPairingDialogGate(limit: .seconds(2))
        let clock = ContinuousClock(), start = clock.now
        let decision = Task { await gate.decide([.switchPrinter, .newMac(name: "Mac")], switchesPrinter: true) }
        await waitFor { gate.current == .switchPrinter }
        try? await Task.sleep(for: .seconds(1))
        gate.answer(true)
        await waitFor { gate.current == .newMac(name: "Mac") }
        let result = await decision.value
        let elapsed = clock.now - start
        XCTAssertEqual(result, .cancel(timedOut: true)); XCTAssertNil(gate.current); XCTAssertFalse(gate.confirmedNewMac)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(1950), "Not before the shared limit")
        // A limit per dialog would close the second one 1 s + 0.45 s + 2 s after the start.
        XCTAssertLessThan(elapsed, .milliseconds(3000), "The second dialog closes when the shared limit ends")
    }

    func testADialogWhoseTurnComesAfterTheLimitIsNeverShown() async {
        let gate = StudioPairingDialogGate(limit: .milliseconds(300), gap: .milliseconds(450))
        var shown: [StudioPairingDialog] = []
        let watch = gate.$current.sink { if let dialog = $0 { shown.append(dialog) } }
        defer { watch.cancel() }
        let decision = Task { await gate.decide([.switchPrinter, .newMac(name: "Mac")], switchesPrinter: true) }
        await waitFor { gate.current == .switchPrinter }
        gate.answer(true)
        let result = await decision.value
        XCTAssertEqual(result, .cancel(timedOut: true), "Says Pairing stopped, as any dialog that closed by itself")
        XCTAssertEqual(shown, [.switchPrinter], "No dialog the Mac would no longer wait for")
        XCTAssertFalse(gate.confirmedNewMac); XCTAssertNil(gate.current)
    }

    private func waitFor(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<100 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    func testEveryFailureHasOnePlainLine() {
        typealias W = StudioMacPairingWords
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.wrongCode, scanned: true), W.scanWrong)
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.declined(timedOut: true), scanned: true), W.scanWrong)
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.wrongCode), "That code didn’t work. Check the code on your computer and try again.")
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.timedOut), "Your computer stopped answering. Check that it’s on, then try again.")
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.macFailed(.setupFailed)), "Your computer couldn’t finish setting up. Try again.")
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.macFailed(.needsSwitch)), "Your computer couldn’t finish setting up. Try again.")
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.macFailed(.printerRefused)), "Your printer didn’t accept that code. Check the code on the printer, then try again.")
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.macFailed(.printerUnreachable)), "Your computer couldn’t verify printer access. Check the message in Companion and make sure the computer and printer are on the same network.")
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.macFailed(.codeNotSaved)), "Your computer couldn’t save the printer’s code. Unlock your computer, then try again.")
        let otherDevice = StudioPhoneLaunch.isPhone ? "device" : "iPad"
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.macFailed(.busy)), "Your computer is busy with another " + otherDevice + ". Try again in a minute.")
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.macFailed(.needsPrinter)), "Set up your printer first, then pair your computer.")
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.invalidResponse), W.notFinished)
        XCTAssertEqual(W.line(for: StudioPairingV3Failure.setupRefused), W.notFinished)
        XCTAssertNil(W.line(for: StudioPairingV3Failure.cancelled))
        XCTAssertEqual(W.line(for: StudioPairingError.refused), W.wrongCode)
        XCTAssertEqual(W.line(for: StudioPairingError.expired), W.newCode)
        XCTAssertEqual(W.line(for: StudioPairingError.timedOut), W.noAnswer)
        // No technical words on screen.
        let banned = ["invitation", "Prepare", "Advanced", "file", "PAKE", "protocol", "relay", "token", "TLS", "Bonjour", "error", "410", "401"]
        let lines = StudioPairingFailedReason.allCases.map(W.line(for:)) +
            [W.wrongCode, W.newCode, W.paused, W.gone, W.noAnswer, W.dialogClosed, W.notFinished, W.oldMacOtherPrinter, W.printerFirst,
             W.noWiFi, W.pairAgain, W.otherPrinter, W.title, W.firstDetail, W.againDetail, W.searching, W.searchingDetail,
             W.searchingSlowDetail, W.found, W.choose, W.codeTitle, W.finishTitle, W.finishDetail, W.finishing, W.shortcut, W.shortcutAction]
        for line in lines {
            for word in banned { XCTAssertFalse(line.localizedCaseInsensitiveContains(word), "\(word) in: \(line)") }
            XCTAssertFalse(line.contains("\n"), line)
        }
    }

    func testPairAgainIsYellowAndSaysOneLine() {
        typealias A = StudioPrinterConnectionAction
        var state = A.State(devicePhase: .connected, monitoringFresh: true); state.pairAgain = true
        let shown = A.presentation(state)
        XCTAssertEqual(shown.level, .attention, "Yellow, not red, and not a clean green")
        XCTAssertEqual(StudioConnectionPresentation.reason(blocked: false, connection: shown, printerMessage: "x", macMessage: "y", pairAgain: true),
                       StudioPhoneLaunch.isPhone ? "Pair with your computer again." : "Pair this iPad with your computer again.")
        XCTAssertNil(StudioConnectionPresentation.reason(blocked: true, connection: shown, printerMessage: nil, macMessage: nil, pairAgain: true))
        var other = A.State(devicePhase: .connected, monitoringFresh: true); other.mismatched = true
        XCTAssertEqual(StudioConnectionPresentation.reason(blocked: false, connection: A.presentation(other), printerMessage: nil, macMessage: nil),
                       "Your computer is set up for a different printer. Pair your computer again to switch it.")
        let signal = StudioPairAgain()
        signal.report(.routeGone); XCTAssertEqual(signal.reason, .routeGone)
        signal.report(.tokenRefused); XCTAssertEqual(signal.reason, .routeGone, "The first reason stays until a new pairing")
        signal.paired(); XCTAssertNil(signal.reason)
    }

    func testRelayGoneAndRefusedTokenReachTheAppWideSignalOnlyWhenAllowed() async {
        let shared = StudioPairAgain.shared, before = StudioPairAgain.acceptsReports
        defer { StudioPairAgain.acceptsReports = before; shared.paired() }
        XCTAssertFalse(before, "Other unit tests' deliberate 401 answers never reach the app-wide signal")
        StudioPairAgain.reportFromAnyThread(.tokenRefused)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(shared.reason)
        StudioPairAgain.acceptsReports = true
        StudioPairAgain.reportFromAnyThread(.routeGone)
        for _ in 0..<50 where shared.reason == nil { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(shared.reason, .routeGone)
        var state = StudioPrinterConnectionAction.State(devicePhase: .connected, monitoringFresh: true); state.pairAgain = shared.reason != nil
        XCTAssertEqual(StudioPrinterConnectionAction.presentation(state).level, .attention)
        let oldGeneration = StudioPairAgain.currentGeneration
        shared.paired(); XCTAssertNil(shared.reason)
        StudioPairAgain.reportFromAnyThread(.tokenRefused, generation: oldGeneration)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(shared.reason, "An old connection cannot request pairing after setup succeeds")
    }

    func testAddressRecoveryRequiresTheExactSavedPrinterAndOneLocalResult() {
        let printer = StudioPrinterEndpoint(name: "Desk", host: "192.168.1.20", serial: "31BTEST000001")
        let other = StudioPrinterEndpoint(name: "Desk", host: printer.host, serial: "OTHERTEST0001")
        let match = StudioPrinterFinder.Found(host: "192.168.1.44", serial: printer.serial)
        let lookalike = StudioPrinterFinder.Found(host: "192.168.1.33", serial: other.serial)
        let outside = StudioPrinterFinder.Found(host: "203.0.113.99", serial: printer.serial)
        XCTAssertEqual(StudioConnectionSetup.recoveredHost(for: printer, current: printer, found: [lookalike, match]), match.host)
        XCTAssertNil(StudioConnectionSetup.recoveredHost(for: printer, current: printer, found: [lookalike]))
        XCTAssertNil(StudioConnectionSetup.recoveredHost(for: printer, current: other, found: [match]))
        XCTAssertNil(StudioConnectionSetup.recoveredHost(for: printer, current: nil, found: [match]))
        XCTAssertNil(StudioConnectionSetup.recoveredHost(for: printer, current: printer, found: [outside]))
        XCTAssertNil(StudioConnectionSetup.recoveredHost(for: printer, current: printer, found: [match, match]))
    }

    #if targetEnvironment(simulator)
    func testCheckRequestsOnlyStatusAndHonorsAnExplicitDisconnect() async throws {
        let transport = ConnectionCheckTransport()
        let history = StudioModelRestrictionHistory.fixture(session: UUID())
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, modelHistory: history)
        let controller = StudioControllerStore(credentials: StudioControllerMemoryCredentials(),
            persistence: StudioControllerMemoryPersistence(), modelHistory: history, makeClient: { _, _ in
                XCTFail("A read-only check must not initiate a Companion session")
                throw StudioControllerError.unavailable
            })
        XCTAssertTrue(device.connect(name: "Desk", host: "192.168.1.11", serial: "31BTEST000001",
                                     accessCode: "TESTONLY", remember: true))
        transport.report()
        for _ in 0..<100 where !device.statusIsFresh { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(device.statusIsFresh)
        let before = transport.requests
        await StudioConnectionSetup.refreshReports(device: device, controller: controller)
        XCTAssertEqual(transport.requests, before + 1)
        XCTAssertEqual(transport.connections, 1)
        XCTAssertEqual(transport.commands, 0)
        StudioPrinterConnectionAction.disconnect(device: device, controller: controller)
        let disconnected = transport.requests
        await StudioConnectionSetup.refreshReports(device: device, controller: controller)
        XCTAssertEqual(device.phase, .disconnected)
        XCTAssertEqual(transport.requests, disconnected)
        XCTAssertEqual(transport.connections, 1)
        XCTAssertTrue(device.savedAccessCodeAvailable)
    }
    #endif

    func testCheckNeedsFreshPrinterEvidenceForEachRoute() {
        func check(_ route: StudioActiveRoute? = nil, reachable: Bool = false, report: Bool = false,
                   remote: Bool = false, paired: Bool = true, refused: Bool = false, mismatch: Bool = false) -> StudioConnectionEvidence {
            StudioConnectionEvidence(livePrinterRoute: route, companionReachable: reachable, matchingReport: report,
                                     companionRemote: remote, paired: paired, needsPairing: refused, mismatched: mismatch)
        }
        XCTAssertEqual(check(.home, paired: false).direct, "Live printer report")
        XCTAssertEqual(check(.home, paired: false).away, "Not set up")
        XCTAssertEqual(check().companion, "Paired, no current report")
        XCTAssertEqual(check().direct, "No current report")
        XCTAssertEqual(check(reachable: true, remote: true).companion, "Reachable, waiting for printer")
        for sample in [check(.home), check(reachable: true, report: true), check(reachable: true, remote: true),
                       check(report: true, remote: true)] {
            XCTAssertEqual(sample.away, "Not verified on this connection")
        }
        XCTAssertEqual(check(.macDirect).away, "Live via Companion")
        XCTAssertEqual(check(.macRelay).away, "Live via Companion relay")
        XCTAssertEqual(check(.macRelay).direct, "No current report")
        XCTAssertEqual(check(reachable: true, report: true, remote: true).away, "Live via Companion")
        XCTAssertEqual(check(.macRelay, refused: true).away, "Not verified")
        XCTAssertEqual(check(.home, refused: true).direct, "Live printer report")
        XCTAssertEqual(check(.macDirect, reachable: true, report: true, remote: true, mismatch: true).away, "Not verified")
    }

    func testTheShortcutNeedsAMacThatIsSetUp() {
        XCTAssertFalse(StudioMacPairingRules.offersShortcut([mac("a")]))
        XCTAssertFalse(StudioMacPairingRules.offersShortcut([mac("a", version: 2)]))
        XCTAssertTrue(StudioMacPairingRules.offersShortcut([mac("a", ready: true)]))
        XCTAssertTrue(StudioConnectionWay.home.needs.contains("8-character"))
        XCTAssertTrue(StudioConnectionWay.homeAndAway.needs.contains("6-digit code from Companion"))
        XCTAssertTrue(StudioConnectionWay.homeAndAway.needs.contains("A new Companion"))
    }

    func testSetupGuidanceDoesNotInferModeOrAssumeH2C() {
        for code in ["N1", "N2S", "C11", "C12", "O1C", "unknown"] {
            let text = StudioDevicePresentation.modeHelp(code: code).map(\.text).joined(separator: " ")
            XCTAssertTrue(text.contains("cloud"))
            XCTAssertTrue(text.contains("if required"))
            XCTAssertFalse(text.contains("H2C"))
            if ["N1", "N2S"].contains(code) { XCTAssertTrue(text.contains("third page")) }
            if ["C11", "C12"].contains(code) { XCTAssertTrue(text.contains("WLAN")) }
        }
    }
}

/// v3 additions to the setup bundle: the Mac's bundle must carry the handed-over printer, and a
/// different Mac is taken only after "Use this computer instead?".
@MainActor final class StudioSetupBundleHandoffTests: XCTestCase {
    private func bundle() throws -> StudioSetupBundle { try StudioSetupBundle.decode(FakeMac.bundle()) }

    func testBundleMustCarryTheHandedOverPrinter() throws {
        let setup = try bundle()
        let same = try StudioPrinterHandoff(name: "Bambu printer", host: "192.168.1.11", serial: "31BTEST000001", accessCode: Data("12345678".utf8))
        XCTAssertNoThrow(try setup.validateHandoff(same))
        XCTAssertNoThrow(try setup.validateHandoff(nil), "The shortcut takes the Mac's printer")
        for (host, serial, code) in [("192.168.1.12", "31BTEST000001", "12345678"), ("192.168.1.11", "31BTEST000002", "12345678"),
                                     ("192.168.1.11", "31BTEST000001", "87654321")] {
            let other = try StudioPrinterHandoff(name: "Bambu printer", host: host, serial: serial, accessCode: Data(code.utf8))
            XCTAssertThrowsError(try setup.validateHandoff(other)) { XCTAssertEqual($0 as? StudioSetupError, .invalidFile) }
        }
    }

    func testANewMacOnlyWithThePersonsYes() throws {
        let setup = try bundle()
        let otherMac = try StudioControllerTestFixture.configuration()
        XCTAssertNotEqual(otherMac, setup.controller.configuration)
        XCTAssertThrowsError(try setup.validateDestination(printer: nil, controller: otherMac)) { XCTAssertEqual($0 as? StudioSetupError, .differentMac) }
        XCTAssertNoThrow(try setup.validateDestination(printer: nil, controller: otherMac, allowNewMac: true))
        // The printer rule holds either way.
        let otherPrinter = StudioPrinterEndpoint(name: "Other", host: "192.168.1.11", serial: "31BOTHER00001")
        XCTAssertThrowsError(try setup.validateDestination(printer: otherPrinter, controller: nil, allowNewMac: true)) {
            XCTAssertEqual($0 as? StudioSetupError, .differentPrinter)
        }
    }
}

#if targetEnvironment(simulator)
private final class ConnectionCheckTransport: StudioLANTransport {
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    var requests = 0, connections = 0, commands = 0

    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        connections += 1
        callback = event
    }
    func report() {
        callback?(.subscribed)
        callback?(.message(Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"C12","gcode_state":"IDLE"}}"#.utf8)))
    }
    func requestFullStatus() { requests += 1 }
    func disconnect() { callback = nil }
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { commands += 1; completion(false) }
}
#endif
