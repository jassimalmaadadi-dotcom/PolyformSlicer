import Foundation

/// What the window shows (DESIGN.md §1.3-§1.4, screens M0-M8). Words live in `CompanionWords`.
enum CompanionScreen: Equatable {
    case wrongPlace, anotherCopy, olderCompanion
    case upgrade(CompanionUpgradeScreen)
    case gettingReady(CompanionReadyProblem?)
    case code(CompanionCodeScreen)
    case settingUp, signingOut
    case done(awayReady: Bool, receiptConfirmed: Bool = true)
    case ready(CompanionReadyScreen)
    case finishingUpdate, updateNeedsAttention
}
enum CompanionReadyProblem: Equatable { case offline, relayBusy }

enum CompanionMobileDevice: String, CaseIterable, Sendable {
    case ipad = "iPad"
    case iphone = "iPhone"

    var pairTitle: String { "Pair " + rawValue }

    var pairingInstructions: String {
        let path = self == .ipad ? "Settings → Connection" : "Printer → Add printer or Connection"
        return "On your " + rawValue + ", open " + path + ".\n" + CompanionWords.awayPath
    }
}

struct CompanionCodeScreen: Equatable {
    enum Line: Equatable {
        /// "Pair your iPad"
        case pair
        /// M8: "Pair your iPad again to finish."
        case pairAgain
        /// After a failure behind a correct code.
        case tryAgain
        /// Waiting for the local pairing service to advertise.
        case starting
        /// Local Network not allowed, or the listener cannot advertise.
        case needsNetwork, networkUnavailable
        /// 30 minutes of untried codes, or (guessing) too many wrong codes.
        case paused(guessing: Bool)
        /// After "Show a code", until the wait is over.
        case waiting
        /// The server consumed this code; no digits remain on screen.
        case claimed
    }
    var line: Line
    var digits: String?
    var firstSetup: Bool
    var device: CompanionMobileDevice? = nil
    var failure: StudioPairingRecord.Reason? = nil
    var computerName: String? = nil
    var needsOperationReview = false

    /// Only a typed, authenticated setup failure can supply printer-specific advice.
    /// An expired or mistyped pairing code says nothing about the printer.
    var recovery: String? {
        guard line == .tryAgain else { return nil }
        if needsOperationReview { return "Finish or check the earlier print or file transfer before changing the main printer." }
        switch failure {
        case .printerRefused: return "Printer refused access. Check its LAN access code in Polyform Slicer before pairing again."
        case .printerUnreachable: return "This Mac couldn’t reach the printer. Check printer power and the shared network."
        case .needsPrinter: return CompanionWords.firstPrinter
        case .needsSwitch: return "Check the selected printer on your device. Confirm a switch only if you want to change printers."
        case .codeNotSaved: return "This Mac couldn’t save the setup. Reopen Companion and allow access if macOS asks."
        case .busy: return "Wait for the other setup to finish, then enter the current code."
        case .setupFailed: return "Setup didn’t finish. Check this Mac’s connection to the printer and the internet."
        case nil: return "Pairing didn’t finish. Keep Polyform Slicer open and use the new code."
        }
    }
}

struct CompanionReadyScreen: Equatable {
    var status: CompanionServiceStatus
    var printerName: String
    var serialSuffix: String
    var keepAwake: Bool

    /// One printer can be named without guessing which printer a device selected.
    /// Multiple printers keep their per-device selections in Connection details.
    var printerOverview: (name: String, state: String) {
        guard let fleet = status.fleet else {
            switch status.printer {
            case .receivingUpdates: return (printerName, "Receiving updates")
            case .waitingForUpdate: return (printerName, CompanionWords.waitingForUpdate)
            case .unknown: return (printerName, CompanionWords.unconfirmed)
            }
        }
        let members = fleet.printers
        let title = members.count == 1 ? members[0].name : "\(members.count) printers"
        guard !fleet.lastKnown else { return (title, "Status unavailable") }
        if members.isEmpty { return ("Printers", "None linked") }
        if members.count == 1 { return (title, members[0].state.title) }
        let printing = members.filter { $0.state == .printing }.count
        let issues = members.filter { [.paused, .failed, .unknown, .offline].contains($0.state) }.count
        var summary: [String] = []
        if printing > 0 { summary.append("\(printing) printing") }
        if issues > 0 { summary.append("\(issues) to check") }
        return (title, summary.isEmpty ? "Receiving updates" : summary.joined(separator: " · "))
    }

    var connectionAdvice: String? {
        if status.fleet?.lastKnown == true || (status.fleet == nil && status.printer == .unknown) {
            return CompanionWords.checkService
        }
        if status.relay == .disconnected { return CompanionWords.connectMac }
        if let fleet = status.fleet {
            if fleet.printers.isEmpty { return "Open Polyform Slicer to connect a printer on the same network." }
            if fleet.printers.contains(where: { [.failed, .paused].contains($0.state) }) {
                return "Check the printer screen or open Polyform Slicer for the next step."
            }
            if fleet.printers.contains(where: { [.offline, .unknown].contains($0.state) }) {
                return CompanionWords.directConnection
            }
        } else if status.printer == .waitingForUpdate {
            return CompanionWords.directConnection
        }
        if status.relay == .unknown { return CompanionWords.waitingForService }
        if CompanionMobileDevice.allCases.contains(where: { status.row(for: $0) == .pairedOffline }) {
            return "To reconnect a paired device, open Polyform Slicer on it."
        }
        return nil
    }
}
struct CompanionServiceStatus: Equatable, Sendable {
    enum Printer: Equatable, Sendable { case receivingUpdates, waitingForUpdate, unknown }
    enum Relay: Equatable, Sendable { case connected, disconnected, unknown }

    enum Mobile: String, Equatable, Sendable {
        case connected
        case disconnected = "not_connected"
        case unreported
        case unavailable
    }

    struct Fleet: Equatable, Sendable {
        struct Member: Equatable, Sendable {
            enum State: String, Sendable {
                case idle, preparing, printing, paused, finished, failed, connected, offline, unknown

                var title: String {
                    self == .unknown ? "Status unknown" : rawValue.capitalized
                }
            }

            let id: String
            let name: String
            let host: String
            var state: State
            /// Missing on main, legacy, and unavailable installations.
            var printFilesEnabled: Bool? = nil
        }

        struct Device: Equatable, Sendable {
            let kind: CompanionMobileDevice
            let sessionID: UUID
            let selectedPrinterID: String?
        }

        var printers: [Member]
        var devices: [Device]
        var lastKnown = false

        /// Names stay useful when the local controller stops responding. Its live
        /// observations and selections are valid only for a successful status read.
        var withoutLiveStatus: Fleet {
            Fleet(printers: printers.map { printer in
                var member = printer
                member.state = .unknown
                member.printFilesEnabled = nil
                return member
            }, devices: [], lastKnown: true)
        }

        func selectionLabel(for device: Device) -> String {
            guard let id = device.selectedPrinterID else { return "No printer selected" }
            guard let printer = printers.first(where: { $0.id == id }) else { return "Selection unavailable" }
            let sameName = printers.filter { $0.name.localizedCaseInsensitiveCompare(printer.name) == .orderedSame }
            return sameName.count > 1 ? printer.name + " · " + printer.host : printer.name
        }
    }

    let printer: Printer
    let relay: Relay
    var ipad: Mobile = .unavailable
    var iphone: Mobile = .unavailable
    var fleet: Fleet?
    var recoveries: [CompanionLocalRecovery.Item] = []

    /// A class is known only after an authenticated device used this credential
    /// generation. The class chosen on the setup screen is an instruction choice.
    var pairedDevices: Set<CompanionMobileDevice> = []
    var pairingHistoryComplete = false

    enum DeviceRow: Equatable {
        case connected, pairedOffline, pairedUnavailable, checkApp, unavailable, notPaired

        var title: String {
            switch self {
            case .connected: return CompanionWords.connected
            case .pairedOffline: return "Paired · Offline"
            case .pairedUnavailable: return "Paired · Status unavailable"
            case .checkApp: return "Open app to check"
            case .unavailable: return "Status unavailable"
            case .notPaired: return "Not paired"
            }
        }
    }

    func row(for device: CompanionMobileDevice) -> DeviceRow {
        switch connection(to: device) {
        case .connected: return .connected
        case .disconnected: return .pairedOffline
        case .unreported:
            if pairedDevices.contains(device) { return .pairedOffline }
            return pairingHistoryComplete ? .notPaired : .checkApp
        case .unavailable:
            if pairedDevices.contains(device) { return .pairedUnavailable }
            return pairingHistoryComplete ? .notPaired : .unavailable
        }
    }

    func connection(to device: CompanionMobileDevice) -> Mobile {
        device == .ipad ? ipad : iphone
    }
}

/// What is on disk now (read only; the flow never writes it directly).
enum CompanionInstallState: Equatable, Sendable {
    case fresh
    /// prepare-identity ran (activation.json exists); no printer yet.
    case identityOnly
    case installed(CompanionInstalled)
    /// private/update.json is open (an update or a switch did not finish).
    case updatePending
}
struct CompanionInstalled: Equatable, Sendable {
    let printer: CompanionPrinter
    let certificateSHA256: String
    let app: String
}

/// Everything the flow needs from the outside, so tests run with fakes only.
@MainActor protocol CompanionSetupEnvironment: AnyObject {
    func placeVerdict() -> CompanionAppLocation.Verdict
    var customerUpdate: CompanionCustomerUpdate? { get }
    var updates: CompanionUpdates? { get }
    func installedPayloadMatches() async -> Bool
    func legacyCompanionPresent() -> Bool
    func installState() -> CompanionInstallState
    func computerName() -> String
    func hostname() -> String?
    var installer: any CompanionInstalling { get }
    var additionalPrinter: CompanionAdditionalPrinter? { get }
    func acknowledgeDetached(_ item: CompanionLocalRecovery.Item) async -> Bool
    func permitsPromotion(_ printer: CompanionPrinter) async -> Bool
    /// A new relay route (§4.3); the activation's canonical JSON.
    func enroll() async throws -> Data
    /// The pending enrollment secrets go (after they were stored, or when they are given up).
    func enrollFinished()
    /// At every start: a pending enrollment older than its challenge is useless (F8b).
    func discardStaleEnrollment()
    /// GET /studio/v3/route with this Mac's host credential.
    func routeStatus() async -> CompanionRelayEnrollment.RouteStatus
    /// The connector reported a 410 (route_gone) in its health file.
    func connectorReportsRouteGone() -> Bool
    func saveCode(serial: String, code: Data) -> SaveOutcome
    func codeReadable(serial: String) -> Bool
    func codeEquals(serial: String, code: Data) -> Bool
    func deleteCode(serial: String)
    func checkPrinter(host: String, serial: String, code: Data) async -> CompanionPrinterCheck.Result
    func kickstartController() async
    func controllerHealthy(within seconds: TimeInterval) async -> Bool
    func connectorReady(within seconds: TimeInterval) async -> Bool
    func serviceStatus() async -> CompanionServiceStatus
    /// Today's studio_setup bundle (CompanionSetupExporter), for P7.
    func exportSetup() async throws -> Data
    func makeServer() -> any CompanionPairingServing
    var keepAwake: Bool { get set }
    func now() -> Date
    func sleep(_ seconds: TimeInterval) async
}

/// The v3 server as the flow uses it (StudioPairingServerV3, or a fake).
protocol CompanionPairingServing: AnyObject, Sendable {
    func start(displayName: String, offer: StudioPairingServerV3.Offer, state: StudioPairingAdvert.State, advertise: Bool,
               handler: @escaping StudioPairingServerV3.Handler,
               events: @escaping @Sendable (StudioPairingServerV3.Event) -> Void) async throws -> StudioPairingSession
    func cancel()
}
extension StudioPairingServerV3: CompanionPairingServing {}

/// The automatic Mac setup (§3.4) and the guessing limits (§2.6), as one state machine.
@MainActor final class CompanionSetupFlow {
    // §2.6
    static let firstWait: TimeInterval = 5
    static let pauseWaits: [TimeInterval] = [30, 60, 120, 240, 480, 600]
    static let untriedLimit: TimeInterval = 30 * 60
    static let relayBackoff: [TimeInterval] = [10, 20, 40, 60]
    static let healthSeconds: TimeInterval = 60
    /// A first look before the services are started again (activate only loads what is not loaded).
    static let quickHealthSeconds: TimeInterval = 5
    static let connectorSeconds: TimeInterval = 30

    private(set) var screen: CompanionScreen = .gettingReady(nil) { didSet { if screen != oldValue { onChange?(screen) } } }
    var onChange: ((CompanionScreen) -> Void)?
    /// For tests and diagnostics only; never shown, never holds a code or secret.
    private(set) var log: [String] = []

    private let env: any CompanionSetupEnvironment
    private var server: (any CompanionPairingServing)?
    private var generation = 0
    private var certificatePin: String?
    private var installed: CompanionInstalled?
    /// M8: the screen asks for pairing (code unreadable, route gone, signed out).
    private var asksToPair = false
    private var needsOperationReview = false
    private var firstSetup = false
    private var pairingDevice: CompanionMobileDevice?
    private(set) var pairingAnotherDevice = false
    /// Failed codes since the last human action (window open, click).
    private var failedCodes = 0
    private var pauses = 0
    private var untriedSince: Date?
    private var busy = false
    private var closed = false
    private var checkingStatus = false
    private var task: Task<Void, Never>?
    private var updateOffer: (CompanionCustomerUpdate, CompanionCustomerUpdate.Review)?
    private(set) var updatedLocation: URL?
    var updates: CompanionUpdates? {
        guard case .ready = screen, !busy, !closed else { return nil }
        return env.updates
    }
    var installingUpdate: Bool { screen == .upgrade(.applying) }

    func checkUpdateAgain() {
        guard case .upgrade(.problem) = screen, !closed else { return }
        open()
    }

    /// Consume the exact review once. A second click or a status refresh must
    /// never submit the update again, even when the result is uncertain.
    func installReviewedUpdate() {
        guard !closed, case .upgrade(.review) = screen, let (updater, plan) = updateOffer else { return }
        updateOffer = nil
        screen = .upgrade(.applying)
        task = Task { [weak self] in
            guard let self else { return }
            defer { task = nil }
            do {
                let receipt = try await updater.perform(review: plan)
                updatedLocation = updater.installed
                screen = .upgrade(.installed(receipt.offered))
            } catch {
                screen = .upgrade(.problem(error as? CompanionCustomerUpdate.Problem ?? .incomplete))
            }
        }
    }

    init(environment: any CompanionSetupEnvironment) { env = environment }

    private func note(_ line: String) { log.append(line) }

    // MARK: Opening

    func open() {
        guard task == nil, !closed else { return }
        task = Task { [weak self] in await self?.evaluate(); self?.task = nil }
    }

    func evaluate() async {
        guard !closed, !installingUpdate else { return }
        updateOffer = nil
        switch env.placeVerdict() {
        case .wrongPlace: screen = .wrongPlace; return
        case .anotherCopy:
            guard let updater = env.customerUpdate else { screen = .anotherCopy; return }
            screen = .upgrade(.checking)
            do {
                let review = try await updater.perform()
                guard !closed else { return }
                updateOffer = (updater, review)
                screen = .upgrade(.review(previous: review.installed, next: review.offered))
            } catch {
                guard !closed else { return }
                screen = .upgrade(.problem(error as? CompanionCustomerUpdate.Problem ?? .incomplete))
            }
            return
        case .ok: break
        }
        if env.legacyCompanionPresent() { screen = .olderCompanion; return }
        let current = env.installState()
        // An interrupted transaction belongs to the existing recovery path.
        // A Finder overwrite has no journal. Refuse it before touching pairing.
        if case .installed = current {
            let matches = await env.installedPayloadMatches()
            guard !closed else { return }
            guard matches else { screen = .upgrade(.replaced); return }
        }
        env.discardStaleEnrollment()
        switch current {
        case .updatePending:
            if await recoverUpdate() { await evaluate() }
        case let .installed(info):
            installed = info; certificatePin = info.certificateSHA256; firstSetup = false
            if !env.codeReadable(serial: info.printer.serial) || env.connectorReportsRouteGone() { asksToPair = true }
            if asksToPair { await showCode() } else {
                // A set-up Mac whose services never started (for example a first activate
                // that needed attention) starts them again by itself (review relay #2).
                if !(await env.controllerHealthy(within: Self.quickHealthSeconds)) { note("start_services"); _ = try? await env.installer.activate() }
                await showReady()
            }
        case .fresh, .identityOnly:
            firstSetup = true
            await gettingReady()
        }
    }

    // MARK: M1

    private func gettingReady() async {
        screen = .gettingReady(nil)
        var attempt = 0
        // One route per Mac: an enrolled activation is kept across retries of the next step.
        var activation: Data?
        while !Task.isCancelled {
            do {
                if env.installState() == .identityOnly {
                    if await env.routeStatus() == .gone {
                        note("route_gone_before_install")
                        let fresh = try await env.enroll()
                        try await env.installer.resetActivation(fresh)
                        env.enrollFinished()
                    }
                } else if activation == nil {
                    activation = try await env.enroll()
                }
                guard let hostname = env.hostname() else { throw CompanionInstallerFailure(code: "mac_name_invalid") }
                certificatePin = try await env.installer.prepareIdentity(hostname: hostname, activation: activation)
                if activation != nil { env.enrollFinished() }
                note("identity")
                await showCode()
                return
            } catch let failure as CompanionRelayEnrollment.Failure {
                screen = .gettingReady(failure == .offline ? .offline : .relayBusy)
                var wait = Self.relayBackoff[min(attempt, Self.relayBackoff.count - 1)]
                if case let .retryLater(after?) = failure { wait = after }
                attempt += 1
                await env.sleep(wait)
            } catch is CancellationError { return }
            catch {
                screen = .gettingReady(.relayBusy)
                attempt += 1
                await env.sleep(Self.relayBackoff[min(attempt, Self.relayBackoff.count - 1)])
            }
        }
    }

    // MARK: M6

    private func showReady() async {
        guard let installed else { return }
        let mine = generation
        let status = await env.serviceStatus()
        guard !closed, mine == generation else { return }
        screen = .ready(.init(status: status, printerName: Self.safeName(installed.printer.name),
                              serialSuffix: String(installed.printer.serial.suffix(4)), keepAwake: env.keepAwake))
    }

    func refreshStatus() async {
        guard case .ready = screen, !busy, !checkingStatus else { return }
        checkingStatus = true
        defer { checkingStatus = false }
        await showReady()
    }

    /// A separate, explicitly requested operation. No installer, relay,
    /// retarget, device-pairing, or primary-credential change is involved.
    func enablePrinting(member: CompanionServiceStatus.Fleet.Member, serial: String, code: Data) async throws {
        typealias Failure = CompanionAdditionalPrinter.Failure
        guard case let .ready(model) = screen, !busy, !closed, let installed,
              let storage = env.additionalPrinter, let scope = storage.pairingScope(),
              CompanionAdditionalPrinter.matches(member, fleet: model.status.fleet),
              member.host != installed.printer.host else { throw Failure.selection }
        guard StudioPairingV3.validSerial(serial), serial != installed.printer.serial,
              StudioPairingV3.sha256Hex(Data(serial.utf8)) == member.id else { throw Failure.serial }
        guard StudioPairingV3.validAccessCode(code) else { throw Failure.code }
        busy = true
        defer { busy = false }
        let mine = generation
        let target = CompanionPrinter(name: member.name, host: member.host, serial: serial)
        switch await env.checkPrinter(host: member.host, serial: serial, code: code) {
        case .refused: throw Failure.refused
        case .unreachable: throw Failure.unavailable
        case .accepted: break
        }
        let status = await env.serviceStatus()
        guard !closed, !Task.isCancelled, mine == generation, env.installState() == .installed(installed),
              CompanionAdditionalPrinter.matches(member, fleet: status.fleet) else { throw Failure.selection }
        try storage.save(target, primary: installed.printer, scope: scope) {
            guard self.env.installState() == .installed(installed) else { return false }
            switch self.env.saveCode(serial: serial, code: code) {
            case .created, .unchanged, .replaced: return self.env.codeEquals(serial: serial, code: code)
            case .invalidInput, .unavailable, .savedButUnreadable: return false
            }
        }
        await showReady()
    }

    /// Read the desktop record, not just the current mobile roster. A printer
    /// removed from the app can still be revoked while that device is offline.
    func printingGrants() throws -> [CompanionAdditionalPrinter.Grant] {
        guard case .ready = screen, !busy, !closed, let installed,
              let storage = env.additionalPrinter, let scope = storage.pairingScope(),
              env.installState() == .installed(installed) else { throw CompanionAdditionalPrinter.Failure.selection }
        return try storage.grants(primary: installed.printer, scope: scope)
    }

    func disablePrinting(_ grant: CompanionAdditionalPrinter.Grant) async throws {
        guard try printingGrants().contains(grant), let installed, let storage = env.additionalPrinter,
              let scope = storage.pairingScope(), grant.printer.serial != installed.printer.serial else {
            throw CompanionAdditionalPrinter.Failure.selection
        }
        busy = true
        defer { busy = false }
        try storage.revoke(grant, primary: installed.printer, scope: scope)
        // Revocation is committed before retiring the additional credential.
        // Never touch a printer that has become the primary during this action.
        if env.installState() == .installed(installed), storage.pairingScope() == scope {
            env.deleteCode(serial: grant.printer.serial)
        }
        await showReady()
    }

    func acknowledgeDetached(_ item: CompanionLocalRecovery.Item) async -> Bool {
        guard case .ready(let model) = screen, !busy, !closed, let installed,
              model.status.recoveries.contains(item), item.valid,
              env.installState() == .installed(installed) else { return false }
        busy = true
        defer { busy = false }
        let result = await env.acknowledgeDetached(item)
        await showReady()
        return result
    }

    func viewConnections() async {
        guard case .done = screen, !closed, !busy, !checkingStatus else { return }
        checkingStatus = true
        defer { checkingStatus = false }
        await showReady()
    }

    func setKeepAwake(_ value: Bool) {
        env.keepAwake = value
        if case var .ready(model) = screen { model.keepAwake = value; screen = .ready(model) }
    }

    func pairADevice(_ device: CompanionMobileDevice? = nil) {
        guard !busy, !closed else { return }
        switch screen {
        case let .ready(model):
            if let device, model.status.connection(to: device) == .connected { return }
        case .done: break
        case var .code(model) where model.firstSetup && model.digits != nil:
            // A first-time Mac already has a live offer. Choosing instructions keeps that code.
            pairingDevice = device
            model.device = device
            screen = .code(model)
            return
        default: return
        }
        pairingAnotherDevice = true
        pairingDevice = device
        failedCodes = 0; untriedSince = nil
        requestCode()
    }

    func cancelDevicePairing() {
        guard !busy, !closed, case var .code(model) = screen, model.device != nil || pairingAnotherDevice, model.line != .claimed else { return }
        pairingDevice = nil
        pairingAnotherDevice = false
        if model.firstSetup {
            model.device = nil
            screen = .code(model)
        } else {
            generation += 1
            stopServer()
            screen = .gettingReady(nil)
            Task { await showReady() }
        }
    }

    func retrySetup() {
        switch screen {
        case .updateNeedsAttention: open()
        case let .code(model) where model.line == .needsNetwork || model.line == .networkUnavailable: requestCode()
        default: break
        }
    }

    private func requestCode() {
        // Invalidate in-flight status checks before deferring the listener startup.
        generation += 1
        screen = .code(.init(line: .starting, digits: nil, firstSetup: firstSetup, device: pairingDevice))
        let mine = generation
        Task { if mine == generation { await showCode() } }
    }

    /// "Show a code" after a pause: after the growing wait when wrong codes caused it.
    func showACode() {
        guard case let .code(model) = screen, case let .paused(guessing) = model.line else { return }
        failedCodes = 0; untriedSince = nil
        guard guessing else { requestCode(); return }
        let wait = Self.pauseWaits[min(pauses - 1, Self.pauseWaits.count - 1)]
        screen = .code(.init(line: .waiting, digits: nil, firstSetup: firstSetup, device: pairingDevice))
        note("wait \(Int(wait))")
        let mine = generation
        Task {
            await env.sleep(wait)
            if mine == generation { await showCode() }
        }
    }

    // MARK: Codes (M2, M8)

    private var codeLine: CompanionCodeScreen.Line { asksToPair ? .pairAgain : .pair }

    private func showCode(line: CompanionCodeScreen.Line? = nil, failure: StudioPairingRecord.Reason? = nil) async {
        guard !closed else { return }
        generation += 1
        let mine = generation
        stopServer()
        screen = .code(.init(line: .starting, digits: nil, firstSetup: firstSetup, device: pairingDevice))
        guard let pin = certificatePin else { await evaluate(); return }
        if untriedSince == nil { untriedSince = env.now() }
        let server = env.makeServer(); self.server = server
        let offer = StudioPairingServerV3.Offer(certificateSHA256: pin, printerSerialSHA256: installed.map { StudioPairingV3.sha256Hex(Data($0.printer.serial.utf8)) })
        let state: StudioPairingAdvert.State = installed == nil ? .new : .ready
        let shownLine = line ?? codeLine
        let displayName = Self.safeName(env.computerName())
        do {
            let session = try await server.start(displayName: displayName, offer: offer, state: state, advertise: true,
                handler: { [weak self] message, progress in
                    guard let self else { return .failed(.setupFailed) }
                    return await self.handle(message, progress: progress, generation: mine)
                }, events: { [weak self] event in
                    Task { @MainActor in self?.serverEvent(event, generation: mine) }
                })
            guard mine == generation else { server.cancel(); return }
            guard let digits = CompanionPairingCode.display(session.sixDigitCode),
                  StudioPairingV3.validSessionID(session.sessionID) else {
                server.cancel()
                screen = .code(.init(line: .networkUnavailable, digits: nil, firstSetup: firstSetup, device: pairingDevice))
                return
            }
            // A fast client can claim the offer as soon as Bonjour advertises it.
            if case let .code(model) = screen, model.line == .claimed { return }
            if screen == .settingUp { return }
            screen = .code(.init(line: shownLine, digits: digits, firstSetup: firstSetup, device: pairingDevice,
                                 failure: failure, computerName: displayName, needsOperationReview: needsOperationReview))
        } catch {
            guard mine == generation else { return }
            showNetworkFailure()
        }
    }

    /// The app became active again (for example after System Settings): try again.
    func becameActive() {
        if case let .code(model) = screen, model.line == .needsNetwork { retrySetup() }
    }

    private func showNetworkFailure() {
        if case let .code(model) = screen, model.line == .needsNetwork { return }
        screen = .code(.init(line: .networkUnavailable, digits: nil, firstSetup: firstSetup, device: pairingDevice))
    }

    private func stopServer() {
        server?.cancel()
        server = nil
    }

    func close() {
        guard !installingUpdate else { return }
        updateOffer = nil
        closed = true
        generation += 1
        stopServer()
        task?.cancel()
        if case .code = screen { screen = .code(.init(line: .starting, digits: nil, firstSetup: firstSetup, device: pairingDevice)) }
    }

    private func serverEvent(_ event: StudioPairingServerV3.Event, generation mine: Int) {
        guard mine == generation else { return }
        switch event {
        case .waiting: break
        case .claimed:
            // The authenticated exchange continues; remove only the consumed display material.
            if case var .code(model) = screen {
                model.digits = nil; model.line = .claimed; screen = .code(model)
            }
        case .localNetworkDenied:
            screen = .code(.init(line: .needsNetwork, digits: nil, firstSetup: firstSetup, device: pairingDevice))
        case .settingUp:
            screen = .settingUp
        case let .finished(outcome):
            server = nil
            generation += 1
            finished(outcome)
        }
    }

    private func finished(_ outcome: StudioPairingServerV3.Outcome) {
        note("outcome \(outcome)")
        switch outcome {
        case .received, .sentWithoutReceipt:
            if lastReplySucceeded {
                failedCodes = 0; pauses = 0; untriedSince = nil; asksToPair = false
                firstSetup = false
                pairingAnotherDevice = false
                pairingDevice = nil
                screen = .done(awayReady: lastAwayReady, receiptConfirmed: outcome == .received)
            } else { Task { await afterFailure() } }
        case let .sentFailure(reason):
            // A failure behind a correct code does not count toward the guessing limits.
            Task { await afterFailure(reason) }
        case .broken:
            Task { await afterFailure() }
        case .expired(tried: false):
            if let since = untriedSince, env.now().timeIntervalSince(since) >= Self.untriedLimit {
                screen = .code(.init(line: .paused(guessing: false), digits: nil, firstSetup: firstSetup, device: pairingDevice))
            } else { requestCode() }
        case .expired(tried: true), .usedUp, .unavailable(tried: true):
            // A code that stopped being visible after wrong tries is a failed code too (review protocol #1).
            failedCode()
        case .cancelled, .unavailable(tried: false): showNetworkFailure()
        }
    }

    /// §2.6: after the first failed code a short wait and one new code; after the second, a pause.
    private func failedCode() {
        failedCodes += 1; untriedSince = nil
        if failedCodes >= 2 {
            pauses += 1
            screen = .code(.init(line: .paused(guessing: true), digits: nil, firstSetup: firstSetup, device: pairingDevice))
        } else {
            screen = .code(.init(line: .waiting, digits: nil, firstSetup: firstSetup, device: pairingDevice))
            let mine = generation
            Task {
                await env.sleep(Self.firstWait)
                guard mine == self.generation else { return }
                await showCode()
            }
        }
    }

    /// After a failed session. The setup cap can end the session while the installer still
    /// runs, so the new code waits for it; then the records on disk are the truth (an open
    /// journal is recovered first). Review protocol #3 and #4, relay #3.
    private func afterFailure(_ failure: StudioPairingRecord.Reason? = nil) async {
        let mine = generation
        if let running { screen = .settingUp; _ = await running.value }
        guard mine == generation, await reloadInstalled(), mine == generation else { return }
        await showCode(line: .tryAgain, failure: failure)
    }

    /// Reads back what the Mac is set up for. False while an update journal stays open (M7).
    private func reloadInstalled() async -> Bool {
        if env.installState() == .updatePending, !(await recoverUpdate()) { return false }
        if case let .installed(info) = env.installState() { installed = info; certificatePin = info.certificateSHA256 }
        return !closed
    }

    private func recoverUpdate() async -> Bool {
        screen = .finishingUpdate
        note("recover")
        try? await env.installer.recoverUpdate()
        guard !closed else { return false }
        if env.installState() == .updatePending {
            screen = .updateNeedsAttention
            return false
        }
        return true
    }

    // MARK: The handoff (§3.4)

    private var lastReplySucceeded = false
    private var lastAwayReady = false
    /// The handler that is setting the Mac up now; it can outlive its session (setup cap).
    private var running: Task<StudioPairingServerV3.Reply, Never>?

    private func handle(_ message: StudioPairingHandoffMessage, progress: @escaping @Sendable (StudioPairingRecord.Stage) -> Void,
                        generation mine: Int) async -> StudioPairingServerV3.Reply {
        guard !closed, mine == generation else { return .failed(.setupFailed) }
        guard !busy else { return .failed(.busy) }
        busy = true; lastReplySucceeded = false
        let work = Task { await self.setUp(message, progress: progress) }
        running = work
        let reply = await work.value
        running = nil; busy = false
        if case .setup = reply { lastReplySucceeded = true }
        return reply
    }

    /// The services must answer before an iPad is told "All set". A Mac whose services never
    /// started (or were unloaded) gets them started again; activate is idempotent (review relay #2).
    private func servicesRunning() async -> Bool {
        if await env.controllerHealthy(within: Self.quickHealthSeconds) { return true }
        note("start_services")
        _ = try? await env.installer.activate()
        guard await env.controllerHealthy(within: Self.healthSeconds) else { note("unhealthy"); return false }
        return true
    }

    private func setUp(_ message: StudioPairingHandoffMessage, progress: @escaping @Sendable (StudioPairingRecord.Stage) -> Void) async -> StudioPairingServerV3.Reply {
        needsOperationReview = false
        guard let printer = message.printer else {
            // "I have no printer; give me yours": only a Mac that is set up and can read its code.
            guard let installed, env.codeReadable(serial: installed.printer.serial) else { note("needs_printer"); return .failed(.needsPrinter) }
            if let failure = await rerouteIfGone() { return failure }
            guard await servicesRunning() else { return .failed(.setupFailed) }
            return await export(awayCheck: false)
        }
        let target = CompanionPrinter(name: printer.name, host: printer.host, serial: printer.serial)
        guard let installed else { return await firstInstall(target, printer.accessCode, progress: progress) }
        let current = installed.printer
        if target.serial != current.serial {
            // A switch must be confirmed on the iPad; a UI bug can't switch silently.
            guard message.confirmsSwitch else { note("needs_switch"); return .failed(.needsSwitch) }
        }
        let sameCode = env.codeEquals(serial: target.serial, code: printer.accessCode)
        if target.serial == current.serial && target.host == current.host && sameCode {
            note("unchanged")
            if let failure = await rerouteIfGone() { return failure }
            guard await servicesRunning() else { return .failed(.setupFailed) }
            return await export(awayCheck: false)
        }
        // Any change: the printer itself must accept this code first (F2). Nothing is written before.
        progress(.checking)
        if let refusal = await check(target, printer.accessCode) { return refusal }
        if target.serial != current.serial, !(await env.permitsPromotion(target)) {
            needsOperationReview = true
            return .failed(.busy)
        }
        progress(.saving)
        if !sameCode, let failure = save(target.serial, printer.accessCode) { return failure }
        let moved = CompanionInstalled(printer: target, certificateSHA256: installed.certificateSHA256, app: installed.app)
        do {
            if target.serial != current.serial {
                progress(.preparing); note("retarget switch")
                try await env.installer.retarget(target, rotate: true)
                // Committed: from here the Mac passes along `target`, whatever happens next
                // (the next offer names it; review protocol #4).
                self.installed = moved
                // The old item goes only after the switch committed and the Mac is healthy.
                progress(.checking)
                guard await env.controllerHealthy(within: Self.healthSeconds) else { note("unhealthy"); return .failed(.setupFailed) }
                env.deleteCode(serial: current.serial)
            } else if target.host != current.host {
                progress(.preparing); note("retarget host")
                try await env.installer.retarget(target, rotate: false)
                self.installed = moved
            } else {
                note("kickstart"); progress(.starting)
                await env.kickstartController()
                guard await servicesRunning() else { return .failed(.setupFailed) }
            }
        } catch { note("installer_failed"); return .failed(.setupFailed) }
        self.installed = moved
        if let failure = await rerouteIfGone() { return failure }
        return await export(awayCheck: false)
    }

    private func firstInstall(_ target: CompanionPrinter, _ code: Data, progress: @escaping @Sendable (StudioPairingRecord.Stage) -> Void) async -> StudioPairingServerV3.Reply {
        progress(.checking)
        if let refusal = await check(target, code) { return refusal }
        progress(.saving)
        if let failure = save(target.serial, code) { return failure }
        do {
            progress(.preparing); note("prepare_printer")
            try await env.installer.preparePrinter(target)
            progress(.starting); note("activate")
            guard try await env.installer.activate() else { return .failed(.setupFailed) }
        } catch { note("installer_failed"); return .failed(.setupFailed) }
        progress(.checking)
        guard await env.controllerHealthy(within: Self.healthSeconds) else { note("unhealthy"); return .failed(.setupFailed) }
        if case let .installed(info) = env.installState() { installed = info } else {
            installed = CompanionInstalled(printer: target, certificateSHA256: certificatePin ?? "", app: "")
        }
        // The route check runs before every export, the first one too (review relay #4).
        if let failure = await rerouteIfGone() { return failure }
        return await export(awayCheck: true)
    }

    private func check(_ target: CompanionPrinter, _ code: Data) async -> StudioPairingServerV3.Reply? {
        switch await env.checkPrinter(host: target.host, serial: target.serial, code: code) {
        case .accepted: note("printer_accepted"); return nil
        case .refused: note("printer_refused"); return .failed(.printerRefused)
        case .unreachable: note("printer_unreachable"); return .failed(.printerUnreachable)
        }
    }

    private func save(_ serial: String, _ code: Data) -> StudioPairingServerV3.Reply? {
        let outcome = env.saveCode(serial: serial, code: code)
        note("save \(outcome)")
        switch outcome {
        case .created, .unchanged, .replaced: return nil
        case .invalidInput: return .failed(.printerRefused)
        case .unavailable, .savedButUnreadable: return .failed(.codeNotSaved)
        }
    }

    /// A route the relay no longer has (410): move to a new one inside this pairing.
    private func rerouteIfGone() async -> StudioPairingServerV3.Reply? {
        guard await env.routeStatus() == .gone else { return nil }
        note("reroute")
        do {
            let fresh = try await env.enroll()
            try await env.installer.reroute(fresh)
            env.enrollFinished()
            return nil
        } catch {
            // The new route's secrets don't stay on disk; the next pairing enrolls again (review F8b).
            env.enrollFinished()
            return .failed(.setupFailed)
        }
    }

    private func export(awayCheck: Bool) async -> StudioPairingServerV3.Reply {
        lastAwayReady = await env.connectorReady(within: awayCheck ? Self.connectorSeconds : 0)
        do {
            let data = try await env.exportSetup()
            note("export")
            return .setup(data)
        } catch { note("export_failed"); return .failed(.codeNotSaved) }
    }

    // MARK: Sign Out All Devices

    /// New controller token and gateway secret, same printer; then M8 so this iPad pairs again.
    func signOutAll() async -> Bool {
        guard case .ready = screen, let installed, !busy else { return false }
        busy = true; defer { busy = false }
        generation += 1
        stopServer()
        screen = .signingOut
        do { try await env.installer.retarget(installed.printer, rotate: true) }
        catch {
            note("sign_out_failed")
            if await reloadInstalled() { await showReady() }
            return false
        }
        note("signed_out")
        pairingAnotherDevice = false
        pairingDevice = nil
        asksToPair = true; failedCodes = 0; untriedSince = nil
        await showCode()
        return true
    }

    // MARK: Helpers

    static func safeName(_ value: String) -> String {
        var name = ""
        for character in value.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard !character.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { continue }
            guard name.utf8.count + String(character).utf8.count <= 80 else { break }
            name.append(character)
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Polyform Slicer Companion" : trimmed
    }
}

extension StudioPairingV3 {
    static func sha256Hex(_ data: Data) -> String { sha256(data).map { String(format: "%02x", $0) }.joined() }
}

/// Every word the Mac window shows (§1.3-§1.4). Plain English, no technical terms.
enum CompanionWords {
    static let appName = "Polyform Slicer Companion"
    static let wrongPlace = "Move this copy to Applications and open it there. Cancel if Finder asks to replace the original."
    static let anotherCopy = "Quit this copy, then open the Companion you already set up to keep your saved pairing."
    static let olderCompanion = "Quit this copy. Open your existing Companion to use your saved pairing."
    static let quit = "Quit"
    static let gettingReady = "Getting ready…"
    static let offline = "Connect this Mac to the internet to set up access away from home. Companion retries automatically."
    static let relayBusy = "Setup is taking longer than usual. Keep this Mac online. Companion retries automatically."
    static let pairHeading = "Set up access away from home"
    static let pairAgain = "Pair your device again"
    static let tryAgain = "Try pairing again"
    static let awayPath = "Choose Away from home or Use a printer from Companion.\nFor a saved printer, choose Set up away access."
    static let enterCode = "Select this Mac and enter the six digits."
    static let startingCode = "Getting a pairing code…"
    static let pairing = "Pairing with your device…"
    static let sameWiFi = "Keep this Mac, your printer and your mobile device on the same network during pairing."
    static let firstPrinter = "If asked, enter the printer’s 8-character access code first."
    static let localOnly = "Same network and iPad USB export work without Companion."
    static let allowPrompt = "If macOS asks for Local Network access, click Allow."
    static let needsNetwork = "In System Settings → Privacy & Security → Local Network, allow Polyform Slicer Companion."
    static let networkUnavailable = "Pairing couldn’t start. Connect this Mac to your local network, then try again."
    static let openSettings = "Open System Settings"
    static let tryAgainAction = "Try Again"
    static let paused = "Pairing is paused"
    static let tooManyWrong = "Too many incorrect codes were entered."
    static let newCodeSoon = "Wait for a new code to appear."
    static let showCode = "Show a code"
    static let settingUp = "Setting up your printer connection…"
    static let keepOpen = "Keep this window open until setup finishes."
    static let allSet = "Device paired"
    static let worksEverywhere = "This Mac is online. Check away access in Slicer on another network."
    static let worksAtHome = "You can connect on the same network now."
    static let keepOn = "Keep this Mac awake and online. Leave laptops open and plugged in."
    static let awayLater = "Away from home is unavailable. Check this Mac’s internet connection."
    static let finishSetup = "Finish setup"
    static let backgroundService = "You can close this window. Companion will keep running in the background."
    static let reopenStatus = "To check later, reopen Companion from Applications."
    static let pairADevice = "Pair a device"
    static let printerUpdates = "Printer updates"
    static let nonLocalService = "Away service"
    static let serviceReady = "Ready"
    static let serviceNotReady = "Not ready"
    static let connectionDetails = "Connection details"
    static let receiving = "Receiving"
    static let waitingForUpdate = "Waiting for update"
    static let connected = "Connected"
    static let disconnected = "Not connected"
    static let unconfirmed = "Not confirmed"
    static let directConnection = "Check printer power and the shared network."
    static let deviceConnections = "Connections to this Mac"
    static let presenceUnavailable = "Unavailable"
    static let connectMac = "Check this Mac’s internet connection, then try again."
    static let checkService = "No current status. Check again or reopen Companion."
    static let waitingForService = "Waiting for this Mac to confirm access away from home."
    static let checkStatus = "Check connection"
    static let keepAwake = "Keep this Mac awake while plugged in"
    static let finishingUpdate = "Finishing an update…"
    static let updateNeedsAttention = "The update couldn’t finish."
    static let tryUpdate = "Keep your current setup. If retrying fails, quit and reopen Companion from Applications."
    static let signOutMenu = "Sign Out All Devices…"
    static let signOutTitle = "Sign out all devices?"
    static let signOutMessage = "Every iPhone or iPad paired with this Mac will need to pair again."
    static let signOutFailure = "Couldn’t sign out all devices."
    static let signOut = "Sign Out"
    static let signingOut = "Signing out devices…"
    static let cancel = "Cancel"

    static var all: [String] {
        [appName, wrongPlace, anotherCopy, olderCompanion, quit, gettingReady, offline, relayBusy, pairHeading, pairAgain, tryAgain, awayPath, enterCode,
         startingCode, pairing, sameWiFi, firstPrinter, localOnly, allowPrompt, needsNetwork, networkUnavailable, openSettings, tryAgainAction,
         paused, tooManyWrong, newCodeSoon, showCode, settingUp, keepOpen, allSet, worksEverywhere, worksAtHome, keepOn, awayLater,
         finishSetup, backgroundService, reopenStatus, pairADevice, printerUpdates, nonLocalService, deviceConnections, presenceUnavailable, serviceReady, serviceNotReady, connectionDetails,
         receiving, waitingForUpdate, connected, disconnected, unconfirmed, directConnection,
         connectMac, checkService, waitingForService, checkStatus, keepAwake, finishingUpdate, updateNeedsAttention, tryUpdate,
         signOutMenu, signOutTitle, signOutMessage, signOutFailure, signOut, signingOut, cancel]
    }
}
