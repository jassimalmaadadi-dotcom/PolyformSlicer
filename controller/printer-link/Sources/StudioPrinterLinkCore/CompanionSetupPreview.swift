import AppKit
import Darwin
import Foundation
import Security

/// Explicit QA dependency, never selected by the normal app entry point.
/// It can read/write only its new synthetic directory and has no live provider.
@MainActor final class CompanionSetupPreview {
    enum State: String { case first, found, code, away, prepared, ready, attention }
    let root: URL
    let state: State
    var prepared: Bool
    let serial = "SYNTHETIC12345"
    let host = "192.168.1.22"
    let name = "Workshop H2C"
    var values: [String: Data] = [:]
    var contextURL: URL { root.appendingPathComponent("Studio Companion Setup.json") }
    var activationURL: URL { root.appendingPathComponent("synthetic-activation.json") }
    init(root: URL, state: State) throws {
        var info = stat()
        guard root.isFileURL, root.standardizedFileURL.path == root.path, root.resolvingSymlinksInPath().path == root.path,
              lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else { throw CompanionSetupError.invalidContext }
        self.root = root; self.state = state; self.prepared = [.prepared, .ready, .attention].contains(state)
        try CompanionSetupFiles.writeNew(Data("{\"synthetic\":true}".utf8), to: activationURL)
    }
    func enroll(serial: String, bytes: Data) -> EnrollmentResult {
        CredentialEnrollment.create(serial: serial, accessCode: bytes, add: { fields in
            guard let account = fields[kSecAttrAccount as String] as? String,
                  let data = fields[kSecValueData as String] as? Data else { return errSecParam }
            guard values[account] == nil else { return errSecDuplicateItem }
            values[account] = data; return errSecSuccess
        }, read: { _, account in
            guard let value = values[account] else { throw CompanionSetupError.credentialUnavailable }; return value
        })
    }
    func prepare() -> FreshCompanionSetup.Reply {
        prepared = true
        return .init(prepared: true, activated: false, context: contextURL.path, needs_attention: false, error: nil)
    }
    func activate() -> FreshCompanionSetup.Reply {
        .init(prepared: true, activated: state != .attention, context: contextURL.path,
              needs_attention: state == .attention, error: nil)
    }
    func export() throws {
        try CompanionSetupFiles.writeNew(Data("{\"synthetic_preview\":true,\"contains_live_credentials\":false}".utf8),
                                        to: root.appendingPathComponent("Synthetic iPad Setup.json"))
    }
}

/// A synthetic Mac for the QA preview: no Keychain, network, printer, relay or installer.
@MainActor final class CompanionPreviewEnvironment: CompanionSetupEnvironment {
    let preview: CompanionSetupPreview
    var keepAwake = true
    init(preview: CompanionSetupPreview) { self.preview = preview }
    private var installedInfo: CompanionInstalled {
        .init(printer: .init(name: preview.name, host: preview.host, serial: preview.serial),
              certificateSHA256: String(repeating: "5a", count: 32), app: "/Applications/Studio Companion.app")
    }
    func placeVerdict() -> CompanionAppLocation.Verdict { .ok }
    func legacyCompanionPresent() -> Bool { false }
    func installState() -> CompanionInstallState {
        switch preview.state {
        case .first, .found, .code, .away: return .fresh
        case .prepared, .ready, .attention: return .installed(installedInfo)
        }
    }
    func computerName() -> String { "Workshop Mac" }
    func hostname() -> String? { "workshop-mac.local" }
    var installer: any CompanionInstalling { CompanionPreviewInstaller() }
    func enroll() async throws -> Data { Data("{\"synthetic\":true}".utf8) }
    func enrollFinished() {}
    func discardStaleEnrollment() {}
    func routeStatus() async -> CompanionRelayEnrollment.RouteStatus { .ok }
    func connectorReportsRouteGone() -> Bool { false }
    func saveCode(serial: String, code: Data) -> SaveOutcome { preview.enroll(serial: serial, bytes: code) == .created ? .created : .unchanged }
    func codeReadable(serial: String) -> Bool { true }
    func codeEquals(serial: String, code: Data) -> Bool { false }
    func deleteCode(serial: String) {}
    func checkPrinter(host: String, serial: String, code: Data) async -> CompanionPrinterCheck.Result { .accepted }
    func kickstartController() async {}
    func controllerHealthy(within seconds: TimeInterval) async -> Bool { true }
    func connectorReady(within seconds: TimeInterval) async -> Bool { true }
    func serviceStatus() async -> CompanionServiceStatus {
        if preview.state == .ready { return CompanionSetupSnapshots.fleetStatus }
        return .init(printer: preview.state == .attention ? .waitingForUpdate : .receivingUpdates,
                     relay: .connected, ipad: .connected, iphone: .disconnected)
    }
    func exportSetup() async throws -> Data { Data("{\"synthetic_preview\":true}".utf8) }
    func makeServer() -> any CompanionPairingServing { CompanionPreviewServer() }
    func now() -> Date { Date() }
    func sleep(_ seconds: TimeInterval) async { try? await Task.sleep(nanoseconds: UInt64(min(seconds, 2) * 1_000_000_000)) }
}

struct CompanionPreviewInstaller: CompanionInstalling {
    func prepareIdentity(hostname: String, activation: Data?) async throws -> String { String(repeating: "5a", count: 32) }
    func resetActivation(_ activation: Data) async throws {}
    func preparePrinter(_ printer: CompanionPrinter) async throws {}
    func activate() async throws -> Bool { true }
    func retarget(_ printer: CompanionPrinter, rotate: Bool) async throws {}
    func reroute(_ activation: Data) async throws {}
    func recoverUpdate() async throws {}
}

/// Shows a fixed synthetic code and never listens.
final class CompanionPreviewServer: CompanionPairingServing, @unchecked Sendable {
    func start(displayName: String, offer: StudioPairingServerV3.Offer, state: StudioPairingAdvert.State, advertise: Bool,
               handler: @escaping StudioPairingServerV3.Handler,
               events: @escaping @Sendable (StudioPairingServerV3.Event) -> Void) async throws -> StudioPairingSession {
        .init(sessionID: String(repeating: "0", count: 32), sixDigitCode: "381042", expiresAt: 0, port: 1)
    }
    func cancel() {}
}

/// QA: every screen of §1.3-§1.4, drawn by the window's own renderer, as PNG files.
@MainActor enum CompanionSetupSnapshots {
    static let fleetStatus = CompanionServiceStatus(
        printer: .receivingUpdates, relay: .connected, ipad: .connected, iphone: .connected,
        fleet: .init(printers: [
            .init(id: "workshop", name: "Workshop H2C", host: "192.0.2.11", state: .printing),
            .init(id: "office", name: "Office X1C", host: "192.0.2.12", state: .idle)
        ], devices: [
            .init(kind: .ipad, sessionID: UUID(), selectedPrinterID: "workshop"),
            .init(kind: .iphone, sessionID: UUID(), selectedPrinterID: "office")
        ]))
    static let screens: [(String, CompanionScreen)] = [
        ("m0-wrong-place", .wrongPlace), ("m0b-another-copy", .anotherCopy), ("m0c-older-companion", .olderCompanion),
        ("m1-getting-ready", .gettingReady(nil)), ("m1-offline", .gettingReady(.offline)), ("m1-relay-busy", .gettingReady(.relayBusy)),
        ("m2-code-first-setup", .code(.init(line: .pair, digits: "381 042", firstSetup: true, computerName: "Workshop Mac"))),
        ("m2-first-ipad-steps", .code(.init(line: .pair, digits: "381 042", firstSetup: true, device: .ipad, computerName: "Workshop Mac"))),
        ("m2-first-iphone-steps", .code(.init(line: .pair, digits: "381 042", firstSetup: true, device: .iphone, computerName: "Workshop Mac"))),
        ("m2-printer-refused", .code(.init(line: .tryAgain, digits: "507 219", firstSetup: true, failure: .printerRefused, computerName: "Workshop Mac"))),
        ("m2-printer-unreachable", .code(.init(line: .tryAgain, digits: "507 219", firstSetup: true, failure: .printerUnreachable, computerName: "Workshop Mac"))),
        ("m2-code-try-again", .code(.init(line: .tryAgain, digits: "381 042", firstSetup: true, computerName: "Workshop Mac"))),
        ("m2-starting-code", .code(.init(line: .starting, digits: nil, firstSetup: true))),
        ("m2-code-claimed", .code(.init(line: .claimed, digits: nil, firstSetup: true))),
        ("m2-network-unavailable", .code(.init(line: .networkUnavailable, digits: nil, firstSetup: true))),
        ("m2-local-network-denied", .code(.init(line: .needsNetwork, digits: nil, firstSetup: true))),
        ("m2-paused-30-minutes", .code(.init(line: .paused(guessing: false), digits: nil, firstSetup: true))),
        ("m2-paused-wrong-codes", .code(.init(line: .paused(guessing: true), digits: nil, firstSetup: true))),
        ("m2-new-code-soon", .code(.init(line: .waiting, digits: nil, firstSetup: true))),
        ("m3-setting-up", .settingUp),
        ("m4-all-set", .done(awayReady: true)), ("m4-all-set-away-later", .done(awayReady: false)),
        ("m4-unconfirmed", .done(awayReady: false, receiptConfirmed: false)),
        ("m6-fleet-summary", .ready(.init(status: fleetStatus, printerName: "Workshop H2C", serialSuffix: "2345", keepAwake: true))),
        ("m6-paired-offline", .ready(.init(status: .init(printer: .receivingUpdates, relay: .connected, ipad: .unreported,
                                                         iphone: .unreported, pairedDevices: [.ipad]),
                                           printerName: "Workshop H2C", serialSuffix: "2345", keepAwake: true))),
        ("m6-before-first-heartbeat", .ready(.init(status: .init(printer: .receivingUpdates, relay: .connected, ipad: .unreported, iphone: .unreported), printerName: "Workshop H2C", serialSuffix: "2345", keepAwake: true))),
        ("m6-fleet-details", .ready(.init(status: fleetStatus, printerName: "Workshop H2C", serialSuffix: "2345", keepAwake: true))),
        ("m6-connection-details", .ready(.init(status: .init(printer: .receivingUpdates, relay: .connected, ipad: .unreported, iphone: .unreported), printerName: "Workshop H2C", serialSuffix: "2345", keepAwake: true))),
        ("m6-working", .ready(.init(status: .init(printer: .receivingUpdates, relay: .connected, ipad: .connected, iphone: .disconnected), printerName: "Workshop H2C", serialSuffix: "2345", keepAwake: true))),
        ("m6-printer-unreachable", .ready(.init(status: .init(printer: .waitingForUpdate, relay: .connected, ipad: .disconnected, iphone: .connected), printerName: "Workshop H2C", serialSuffix: "2345", keepAwake: true))),
        ("m6-away-off", .ready(.init(status: .init(printer: .receivingUpdates, relay: .disconnected, ipad: .disconnected, iphone: .disconnected), printerName: "Workshop H2C", serialSuffix: "2345", keepAwake: false))),
        ("m6-pair-an-ipad-code", .code(.init(line: .pair, digits: "507 219", firstSetup: false, device: .ipad, computerName: "Workshop Mac"))),
        ("m6-pair-an-iphone-code", .code(.init(line: .pair, digits: "507 219", firstSetup: false, device: .iphone, computerName: "Workshop Mac"))),
        ("m6-service-unavailable", .ready(.init(status: .init(printer: .unknown, relay: .unknown), printerName: "Workshop H2C", serialSuffix: "2345", keepAwake: true))),
        ("m6-signing-out", .signingOut),
        ("m7-review", .upgrade(.review(previous: "28", next: "29"))),
        ("m7-installing", .upgrade(.applying)), ("m7-updated", .upgrade(.installed("29"))),
        ("m7-replaced", .upgrade(.replaced)), ("m7-restored", .upgrade(.problem(.restored))),
        ("m7-busy", .upgrade(.problem(.busy))),
        ("m7-finishing-update", .finishingUpdate), ("m7-update-needs-attention", .updateNeedsAttention),
        ("m8-pair-again", .code(.init(line: .pairAgain, digits: "507 219", firstSetup: false, computerName: "Workshop Mac"))),
    ]

    /// Writes mac-<name>.png (light) and mac-<name>-dark.png into `directory`.
    static func write(to directory: URL) throws -> [String] {
        _ = NSApplication.shared
        var written: [String] = []
        for (name, screen) in screens {
            for (suffix, appearance) in [("", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: CompanionScreenView.size),
                                      styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
                window.title = CompanionSetupWindow.windowTitle; window.isReleasedWhenClosed = false
                defer { window.close() }
                window.appearance = NSAppearance(named: appearance)
                let view = CompanionScreenView.make(screen, actions: CompanionScreenActions(detailsExpanded: ["m6-connection-details", "m6-fleet-details"].contains(name)))
                let size = view.frame.size
                window.contentView = view
                window.setContentSize(size)
                guard let frame = view.superview else { continue }
                frame.layoutSubtreeIfNeeded(); view.layoutSubtreeIfNeeded()
                var image: Data?
                NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                    guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
                    frame.cacheDisplay(in: frame.bounds, to: rep)
                    image = rep.representation(using: .png, properties: [:])
                }
                CompanionScreenView.release(view)
                guard let image else { continue }
                let url = directory.appendingPathComponent("mac-\(name)\(suffix).png")
                try image.write(to: url, options: [.withoutOverwriting])
                written.append(url.lastPathComponent)
            }
        }
        return written
    }
}

public enum CompanionSetupPreviewRuntime {
    /// `--setup-snapshots <new folder>` (DEBUG): renders every screen; no window is shown.
    @MainActor public static func snapshots(_ arguments: [String]) -> Int32 {
        #if DEBUG
        guard arguments.count == 2, arguments[0] == "--setup-snapshots", arguments[1].hasPrefix("/") else { return 64 }
        guard CompanionHeaderMark.hasBundledArtwork else { return 65 }
        let directory = URL(fileURLWithPath: arguments[1])
        do { let names = try CompanionSetupSnapshots.write(to: directory); print(names.count); return names.isEmpty ? 65 : 0 }
        catch { return 65 }
        #else
        return 65
        #endif
    }

    @MainActor public static func run() -> Int32 {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        guard let session = environment["STUDIO_COMPANION_QA_SESSION"], UUID(uuidString: session) != nil,
              let path = environment["STUDIO_COMPANION_QA_ROOT"],
              let state = CompanionSetupPreview.State(rawValue: environment["STUDIO_COMPANION_QA_STATE"] ?? "first") else { return 65 }
        do { return CompanionSetupWindow.run(preview: try CompanionSetupPreview(root: URL(fileURLWithPath: path), state: state)) }
        catch { return 65 }
        #else
        return 65
        #endif
    }
}
