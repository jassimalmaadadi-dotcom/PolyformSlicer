import os
import Combine
import Foundation

/// "Pair your Mac" (design 14 Nov 2026, I-3, I-4 and I-6): the words, the pure decisions the
/// page takes, and the two dialogs that come after the Mac has proved its code.

/// Every line pairing can show. One line each, in the page's thin bottom bar (I-4).
enum StudioMacPairingWords {
    static let scanExpired = "Your computer has a new code. Scan again."
    static let scanWrong = "That didn’t work. Scan the code again."
    static let wrongCode = "That code didn’t work. Check the code on your computer and try again."
    static let newCode = "Your computer has a new code. Type the code it shows now."
    static let paused = "Your computer paused pairing. Click Show a code on your computer, then type the new code."
    static let gone = "Your computer is no longer visible. Keep it on and on the same network."
    static let noAnswer = "Your computer stopped answering. Check that it’s on, then try again."
    static let dialogClosed = "Pairing stopped. Type the new code on your computer to try again."
    static let notFinished = "Your computer couldn’t finish setting up. Try again."
    static let printerRefused = "Your printer didn’t accept that code. Check the code on the printer, then try again."
    static let printerUnreachable = "Your computer can’t reach your printer. Keep both on the same network, then try again."
    static let codeNotSaved = "Your computer couldn’t save the printer’s code. Unlock your computer, then try again."
    static var busy: String {
        "Your computer is busy with another " + (StudioDeviceWord.name == "iPhone" ? "device" : "iPad") + ". Try again in a minute."
    }
    static let needsPrinter = "Set up your printer first, then pair your computer."
    static let oldMacOtherPrinter = "Your computer is set up for a different printer. Update PolyformSlicer Companion on your computer, then pair again."
    static let printerFirst = "Connect to your printer first."
    static let noWiFi = "Connect to the same network as your computer."
    static let localNetworkPermission = "Studio needs to see your network."
    static let searchFailed = "Your computer couldn’t be found. Tap Search again."
    static var pairAgain: String {
        StudioDeviceWord.name == "iPhone" ? "Pair with your computer again." : "Pair this iPad with your computer again."
    }
    static let otherPrinter = "Your computer is set up for a different printer. Pair your computer again to switch it."

    // Step words (I-3).
    static let title = "Pair a computer"
    static let firstDetail = "Open PolyformSlicer Companion on your Mac or Windows PC."
    static let againDetail = "On your computer, open PolyformSlicer Companion. If it doesn’t show a code, click Pair a device."
    static let searching = "Looking for your computer…"
    static let searchingDetail = "Keep both devices on the same network."
    static let searchingSlowDetail = "Open PolyformSlicer Companion on your computer. If it doesn’t show a code, click Pair a device."
    static let found = "Found on this network"
    static let choose = "Choose your computer"
    static let codeTitle = "Type the code your computer is showing"
    static let finishTitle = "Your computer sets itself up"
    static let finishDetail = "Nothing else to do. This takes about a minute."
    static let finishing = "Setting up your computer…"
    static let shortcut = "Already set up a Mac?"
    static let shortcutAction = "Pair it instead"

    /// The line for a v3 failure, or nil when nothing needs saying (the person said Cancel).
    static func line(for failure: StudioPairingV3Failure, scanned: Bool = false) -> String? {
        switch failure {
        case .wrongCode: return scanned ? scanWrong : wrongCode
        case .unavailable, .timedOut: return noAnswer
        case .macFailed(let reason): return line(for: reason)
        case .invalidResponse, .setupRefused: return notFinished
        case .declined(let timedOut): return timedOut ? (scanned ? scanWrong : dialogClosed) : nil
        case .cancelled: return nil
        }
    }

    static func line(for reason: StudioPairingFailedReason) -> String {
        switch reason {
        case .setupFailed, .needsSwitch: return notFinished
        case .printerRefused: return printerRefused
        case .printerUnreachable: return printerUnreachable
        case .codeNotSaved: return codeNotSaved
        case .busy: return busy
        case .needsPrinter: return needsPrinter
        }
    }

    /// The line for a Mac that still speaks v2 (the owner's 1.0.5).
    static func line(for error: StudioPairingError) -> String? {
        switch error {
        case .refused, .invalidResponse, .invalidInvitation: return wrongCode
        case .expired: return newCode
        case .unavailable, .timedOut: return noAnswer
        case .cancelled: return nil
        }
    }
}

/// The two questions after the Mac has proved its code and before anything is sent (I-3).
enum StudioPairingDialog: Equatable, Identifiable, Sendable {
    case switchPrinter
    case newMac(name: String)
    var id: String { if case .newMac = self { return "newMac" }; return "switchPrinter" }
    var title: String { self == .switchPrinter ? "Use this printer on your computer?" : "Use this computer instead?" }
    var message: String {
        switch self {
        case .switchPrinter: return "Your computer now passes along a different printer. Other iPads that use this computer will need to pair again."
        case .newMac(let name): return "Your computer, \(name), will handle the non-local connection."
        }
    }
    var confirm: String { self == .switchPrinter ? "Use this printer" : "Use this computer" }
}

/// Pure decisions of the pairing page, so they can be tested without a screen.
/// One existing bottom bar; availability never inserts a row or changes admission.
struct StudioMacPairingNotice: Equatable {
    let text: String?
    let opensSettings: Bool

    static func resolve(message: String?, printerMessage: String?, discoveryMessage: String?,
                        permissionDenied: Bool, availability: StudioComputerLocalAvailability,
                        macStep: Bool) -> Self {
        let connectivityFailure = message == StudioMacPairingWords.noAnswer || message == StudioMacPairingWords.gone
        if let message, !connectivityFailure { return .init(text: message, opensSettings: false) }
        if let printerMessage { return .init(text: printerMessage, opensSettings: false) }
        if permissionDenied || availability == .denied {
            return .init(text: StudioMacPairingWords.localNetworkPermission, opensSettings: true)
        }
        if macStep, availability == .unavailable {
            return .init(text: StudioMacPairingWords.noWiFi, opensSettings: false)
        }
        return .init(text: message ?? discoveryMessage, opensSettings: false)
    }
}

enum StudioMacPairingRules {
    static func inlineBackTitle(pairsMac: Bool, shortcut: Bool, hasFirstSetupDismissal: Bool) -> String? {
        if shortcut { return "Back" }
        if pairsMac && hasFirstSetupDismissal { return nil }
        return pairsMac ? "Not now" : "Back"
    }

    /// Two live adverts with the same name or the same Mac hint: nothing is picked by itself
    /// (review F7). The certificate check after the offer stays.
    static func hasLookalikes(_ computers: [StudioDiscoveredComputer]) -> Bool {
        var names = Set<String>(), hints = Set<String>()
        for computer in computers {
            if !names.insert(computer.name).inserted { return true }
            if let hint = computer.macHint, !hints.insert(hint).inserted { return true }
        }
        return false
    }

    /// The Mac picked for the person: the only one, or the iPad's own paired Mac by its hint.
    static func automaticPick(_ computers: [StudioDiscoveredComputer], pairedPin: String?) -> StudioDiscoveredComputer? {
        guard !hasLookalikes(computers) else { return nil }
        if computers.count == 1 { return computers[0] }
        guard let pairedPin, pairedPin.count >= 16 else { return nil }
        let own = computers.filter { $0.macHint == String(pairedPin.prefix(16)) }
        return own.count == 1 ? own[0] : nil
    }

    /// The same Mac with its next code: exactly one other v3 advert with the same hint.
    static func successor(of computer: StudioDiscoveredComputer, in computers: [StudioDiscoveredComputer]) -> StudioDiscoveredComputer? {
        guard computer.version >= 3, let hint = computer.macHint else { return nil }
        let next = computers.filter { $0.id != computer.id && $0.version >= 3 && $0.macHint == hint }
        return next.count == 1 && !hasLookalikes(computers) ? next[0] : nil
    }

    /// Step 2 takes digits: a Mac is picked, and for a v3 Mac this iPad has proved its printer's
    /// code (or takes the Mac's printer through the shortcut). A v2 Mac needs nothing more.
    static func codeEnabled(selected: StudioDiscoveredComputer?, printerProven: Bool, shortcut: Bool) -> Bool {
        guard let selected else { return false }
        return selected.version < 3 || shortcut || printerProven
    }

    /// Which dialogs the offer calls for, in order.
    static func dialogs(for offer: StudioPairingOffer, ownSerialSHA256: String?, pairedPin: String?, macName: String) -> [StudioPairingDialog] {
        var result: [StudioPairingDialog] = []
        if let ownSerialSHA256, let macPrinter = offer.printerSerialSHA256, macPrinter != ownSerialSHA256 { result.append(.switchPrinter) }
        if let pairedPin, pairedPin != offer.certificateSHA256 { result.append(.newMac(name: macName)) }
        return result
    }

    /// The printer switch flag the handoff carries: true only when the Mac's printer differs.
    static func switchesPrinter(offer: StudioPairingOffer, ownSerialSHA256: String?) -> Bool {
        guard let ownSerialSHA256, let macPrinter = offer.printerSerialSHA256 else { return false }
        return macPrinter != ownSerialSHA256
    }

    /// The I-2 shortcut shows only when a v3 Mac that is set up is visible.
    static func offersShortcut(_ computers: [StudioDiscoveredComputer]) -> Bool {
        computers.contains { $0.version >= 3 && $0.isReady }
    }
}

/// The pairing in progress, as the page shows it: its stage, and one dialog at a time. The
/// dialogs of one pairing share one limit: whatever is still open 50 s after the first one
/// appeared closes by itself. The Mac allows 60 s from its offer for the whole choice, so two
/// dialogs must never get 50 s each (review 15 Nov 2026, protocol finding 2).
@MainActor final class StudioPairingDialogGate: ObservableObject {
    @Published private(set) var current: StudioPairingDialog?
    /// Checking the code, then "Setting up your Mac…" once the printer has been handed over.
    @Published var stage = StudioMacPairingStage.idle
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timeout: Task<Void, Never>?
    private var run: UUID?
    private(set) var timedOut = false
    /// The person said yes to "Use this Mac instead?" in this pairing.
    private(set) var confirmedNewMac = false
    /// For all the dialogs of one pairing together.
    let limit: Duration
    /// The pause before a second dialog, so the first alert finishes closing.
    let gap: Duration

    init(limit: Duration = .seconds(50), gap: Duration = .milliseconds(450)) { self.limit = limit; self.gap = gap }

    /// A new pairing starts checking its code. Late news from an older one is ignored.
    func begin() -> UUID {
        answer(false); timedOut = false; confirmedNewMac = false
        let id = UUID(); run = id; stage = .checking; return id
    }
    func settingUp(run id: UUID) { if run == id, stage == .checking { stage = .settingUp } }
    func reset() { answer(false); timedOut = false; confirmedNewMac = false; run = nil; if stage != .idle { stage = .idle } }

    /// Asks each dialog in turn, all within one `limit`; any no (or the limit) cancels the
    /// pairing. A dialog whose turn comes after the limit is never shown.
    func decide(_ dialogs: [StudioPairingDialog], switchesPrinter: Bool) async -> StudioPairingV3Decision {
        timedOut = false; confirmedNewMac = false
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: limit)
        for (index, dialog) in dialogs.enumerated() {
            if index > 0 { try? await Task.sleep(for: gap) }
            guard clock.now < deadline else { timedOut = true; return .cancel(timedOut: true) }
            guard await ask(dialog, until: deadline) else { return .cancel(timedOut: timedOut) }
            if case .newMac = dialog { confirmedNewMac = true }
        }
        return .proceed(switchPrinter: switchesPrinter)
    }

    private func ask(_ dialog: StudioPairingDialog, until deadline: ContinuousClock.Instant) async -> Bool {
        answer(false)
        return await withCheckedContinuation { continuation in
            self.continuation = continuation; current = dialog
            timeout = Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: ContinuousClock())
                guard !Task.isCancelled, let self else { return }
                self.timedOut = true; self.answer(false)
            }
        }
    }

    func answer(_ yes: Bool) {
        timeout?.cancel(); timeout = nil; current = nil
        let continuation = continuation; self.continuation = nil
        continuation?.resume(returning: yes)
    }
}

/// "Pair this iPad with your Mac again." (I-6): the relay no longer has this iPad's route (410),
/// or the paired Mac refused this iPad's token (401) after a printer switch or "Sign Out All
/// iPads". Presentation only: nothing saved is changed or removed; a new pairing clears it.
@MainActor final class StudioPairAgain: ObservableObject {
    static let shared = StudioPairAgain()
    enum Reason: Equatable, Sendable { case routeGone, tokenRefused }
    @Published private(set) var reason: Reason?

    init() {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        if environment["STUDIO_UI_TEST_SESSION"] != nil, environment["STUDIO_UI_TEST_PAIR_AGAIN"] == "1" { reason = .routeGone }
        #endif
    }
    func report(_ reason: Reason) { if self.reason == nil { self.reason = reason } }
    nonisolated private static let generation = OSAllocatedUnfairLock(initialState: UUID())
    nonisolated static var currentGeneration: UUID { generation.withLock { $0 } }
    func paired() {
        if self === Self.shared { Self.generation.withLock { $0 = UUID() } }
        if reason != nil { reason = nil }
    }
    /// Unit tests answer 401 on purpose (the controller client's own tests); the app-wide signal
    /// must not carry that into other tests. A test of this hook switches it on for itself.
    nonisolated(unsafe) static var acceptsReports = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    nonisolated static func reportFromAnyThread(_ reason: Reason, generation: UUID = currentGeneration) {
        guard acceptsReports else { return }
        Task { @MainActor in
            if generation == currentGeneration { shared.report(reason) }
        }
    }
}

/// Where Studio Companion is downloaded from: one value, set at build time (Info.plist
/// `StudioCompanionDownloadAddress`). Empty until the download page exists; the line is hidden then.
enum StudioCompanionDownload {
    static var address: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "StudioCompanionDownloadAddress") as? String,
              !value.isEmpty, value.utf8.count <= 80 else { return nil }
        return value
    }
}

/// Where a v3 pairing is: nothing running, the code being checked, or the Mac setting itself up.
enum StudioMacPairingStage: Equatable, Sendable { case idle, checking, settingUp }
