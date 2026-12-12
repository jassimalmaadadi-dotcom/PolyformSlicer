import Foundation

extension StudioUsageSharing {
    typealias ActivityRecorder = @MainActor (Event, Date) -> Void
    static let recordActivityEvent: ActivityRecorder = { StudioUsageSharing.shared.record($0, startedAt: $1) }
}

/// Companion setup ends when validated setup has been accepted locally.
/// Its automatic connection check and the peer's final receipt are separate.
@MainActor final class StudioPairingUsage {
    private let startedAt: Date
    private let record: StudioUsageSharing.ActivityRecorder
    private var finished = false

    init(startedAt: Date = Date(), record: @escaping StudioUsageSharing.ActivityRecorder = StudioUsageSharing.recordActivityEvent) {
        self.startedAt = startedAt
        self.record = record
        record(.pairAttempt, startedAt)
    }

    func finish(_ accepted: Bool) {
        guard !finished else { return }
        finished = true
        record(accepted ? .pairSuccess : .pairFailure, startedAt)
    }
}

/// One explicit reconnect may try both the printer and Companion. First fresh
/// printer status wins. A failing leg alone cannot fail an outstanding sibling.
/// No identifiers, timeout, polling or transport authority are needed here.
@MainActor final class StudioReconnectUsage {
    enum Leg { case printer, companion }
    private let startedAt: Date
    private let record: StudioUsageSharing.ActivityRecorder
    private var pending = Set<Leg>()

    init?(printer: Bool, companion: Bool, startedAt: Date = Date(),
          record: StudioUsageSharing.ActivityRecorder? = StudioUsageSharing.recordActivityEvent) {
        guard let record, printer || companion else { return nil }
        self.startedAt = startedAt
        self.record = record
        if printer { pending.insert(.printer) }
        if companion { pending.insert(.companion) }
        record(.reconnectAttempt, startedAt)
    }

    func finish(_ leg: Leg, fresh: Bool) {
        guard pending.remove(leg) != nil, fresh || pending.isEmpty else { return }
        pending.removeAll()
        record(fresh ? .reconnectSuccess : .reconnectFailure, startedAt)
    }
}

/// One user action over the existing paired transports. Their independent
/// identity/freshness and command gates remain owned by their stores.
@MainActor enum StudioPrinterConnectionAction {
    /// `needsPrinterSetup` opens the home-network connection form. The Mac
    /// pairing form is never the answer to this button; it lives only in
    /// Printer details as the optional away-from-home route.
    enum Outcome: Equatable { case started, needsPrinterSetup, needsAttention }

    /// What the owner sees, and nothing more (12 Nov 2026: "if its connected it should shwo green
    /// dot and connected, if not connected for whatever reason then red dot, not connected. if
    /// somehting is iffy, then yellow dot and when yoiu press it goes to an error page").
    enum Level: Equatable { case connected, connecting, attention, disconnected }
    enum Detail: String {
        case direct = "Direct to printer"
        case companion = "Printer via Companion"
        case companionOnly = "Companion reachable"

        var explanation: String {
            self == .companionOnly ? "Companion is reachable. Waiting for a printer report." : rawValue
        }
    }
    struct Presentation {
        let connected: Bool
        let recovering: Bool
        let mismatched: Bool
        let summary: String
        let detail: Detail?
        let level: Level
    }
    /// Presentation inputs only: none of these labels grant access to an operation.
    struct State {
        var devicePhase: StudioDeviceStore.Phase = .disconnected
        var monitoringFresh = false
        var monitoringRoute: StudioActiveRoute?
        var deviceBusy = false
        var macTransportFresh = false
        var macStatusFresh = false
        var macConnecting = false
        var macReconnecting = false
        var macConfigured = false
        var mismatched = false
        /// The Mac needs this iPad to pair again (relay 410 or a refused token): yellow, never red.
        var pairAgain = false
    }

    static func presentation(device: StudioDeviceStore, controller: StudioControllerStore) -> Presentation {
        presentation(.init(devicePhase: device.phase, monitoringFresh: device.statusIsFresh,
                           monitoringRoute: device.activeRoute, deviceBusy: device.isBusy,
                           macTransportFresh: controller.transportIsFresh, macStatusFresh: controller.statusIsFresh,
                           macConnecting: controller.phase == .connecting,
                           macReconnecting: controller.connectionRecovery == .reconnecting,
                           macConfigured: controller.configuration != nil,
                           mismatched: controller.printerIdentityMatchesMonitoring == false,
                           pairAgain: StudioPairAgain.shared.reason != nil))
    }

    static func presentation(_ state: State) -> Presentation {
        let mismatch = state.mismatched
        let viaMac = state.macTransportFresh && state.macStatusFresh && !mismatch
        // The monitoring session can itself use the Mac relay. A ready route
        // label follows that fact; command authority remains with its store.
        let monitoringConnected = !mismatch && state.devicePhase == .connected && state.monitoringFresh
        let connected = viaMac || monitoringConnected
        let recovering = !mismatch && (state.deviceBusy || state.macConnecting || state.macReconnecting)
        // The status and its colour are shared by all routes.
        let underway = !mismatch && [.connecting, .authenticating, .awaitingStatus, .reconnecting, .stale].contains(state.devicePhase)
        let level: Level
        if mismatch || state.pairAgain { level = .attention }
        else if monitoringConnected { level = .connected }
        else if recovering || underway || (state.devicePhase == .connected && !viaMac) { level = .connecting }
        // The Mac answers, but this iPad's own line to the printer has stopped: not a clean yes.
        else if viaMac { level = state.devicePhase == .failed ? .attention : .connected }
        else { level = .disconnected }
        let summary: String
        switch level {
        case .connected: summary = "Connected"
        case .connecting: summary = "Connecting…"
        case .attention: summary = "Needs attention"
        case .disconnected: summary = "Not connected"
        }
        // Name the path carrying current printer reports. A pairing or a responsive
        // Companion without a fresh printer report cannot establish that path.
        let detail: Detail?
        if monitoringConnected {
            switch state.monitoringRoute {
            case .home: detail = .direct
            case .macDirect, .macRelay: detail = state.pairAgain ? nil : .companion
            case nil: detail = nil
            }
        } else if viaMac, !state.pairAgain {
            detail = .companion
        } else if !connected, !mismatch, !state.pairAgain, state.macTransportFresh {
            detail = .companionOnly
        } else {
            detail = nil
        }
        return .init(connected: connected, recovering: recovering, mismatched: mismatch,
                     summary: summary, detail: detail, level: level)
    }

    /// Isolated screen tests count every Mac call, so they only get this when they ask for it.
    static var restoresMacLinkInThisProcess: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["STUDIO_UI_TEST_SESSION"] == nil || environment["STUDIO_UI_TEST_MAC_AUTORESTORE"] == "1"
    }

    /// One visible printer connection owns both remembered connection intents.
    /// Disconnect retires sessions, not pairing, credentials or job history.
    static func hasConnection(device: StudioDeviceStore, controller: StudioControllerStore?) -> Bool {
        device.hasSession || controller?.connectionObservationID != nil ||
            controller?.phase == .connected || controller?.phase == .connecting
    }
    static func disconnect(device: StudioDeviceStore, controller: StudioControllerStore?) {
        controller?.disconnect()
        device.disconnect()
    }

    /// Field edits may change the target; they always require whole-app idle.
    /// This gate is separate from reconnecting the same target after real loss.
    static func connectEditedPrinter(device: StudioDeviceStore, controller: StudioControllerStore?,
                                     name: String, host: String, serial: String, accessCode: String, remember: Bool) -> Bool {
        let idle = controller.map {
            StudioSetupTransaction.isIdle(device: device, controller: $0) ||
                (device.endpoint == nil && $0.configuration == nil && $0.canPairWithPendingPrintReview(device))
        }
            ?? (!device.isBusy && device.canYieldAutomaticRoute && device.automaticRouteChangeAllowed())
        guard idle else { device.refuseElectiveConnectionChange(); return false }
        let saved = accessCode.isEmpty && device.savedAccessCodeAvailable &&
            device.endpoint?.serial == serial && device.endpoint?.host == host
        return device.connect(name: name, host: host, serial: serial, accessCode: accessCode, remember: remember,
                              usage: StudioReconnectUsage(printer: saved, companion: false))
    }

    static func reconnect(device: StudioDeviceStore, controller: StudioControllerStore,
                          recordUsage: StudioUsageSharing.ActivityRecorder? = StudioUsageSharing.recordActivityEvent) async -> Outcome {
        let keepDeviceSession = device.savedReconnectWouldReplaceSession &&
            !StudioSetupTransaction.isIdle(device: device, controller: controller)
        if keepDeviceSession { device.refuseElectiveConnectionChange() }
        guard controller.configuration != nil else {
            if keepDeviceSession { return .needsAttention }
            // No Mac pairing: reconnect the saved home-network printer, or ask
            // for its details. Never send this button to the Mac form.
            guard device.endpoint != nil, device.savedAccessCodeAvailable else { return .needsPrinterSetup }
            return device.reconnectSavedConnection(recordUsage: recordUsage) ? .started : .needsPrinterSetup
        }
        controller.bindPrinterMonitoring(serial: device.endpoint?.serial)
        guard controller.printerIdentityMatchesMonitoring != false else { return .needsAttention }
        // Direct telemetry is optional. A saved controller pairing can connect
        // from another network without a local printer endpoint or access code.
        let tryPrinter = !keepDeviceSession && device.endpoint != nil && device.savedAccessCodeAvailable
        let usage = StudioReconnectUsage(printer: tryPrinter && !device.isBusy && !device.statusIsFresh,
                                         companion: !controller.isBusy && !controller.statusIsFresh,
                                         record: recordUsage)
        if tryPrinter { _ = device.reconnectSavedConnection(recordUsage: nil, usage: usage) }
        // The Mac may have genuinely lost its transport while a printer reply
        // is still pending. Restore its GET-only connection independently; do
        // not cancel that printer reply or replay an unresolved request.
        await controller.reconnectSavedConnection()
        if !Task.isCancelled {
            usage?.finish(.companion, fresh: controller.statusIsFresh && controller.printerIdentityMatchesMonitoring != false)
        }
        if keepDeviceSession { return .needsAttention }
        return controller.phase == .connected || controller.phase == .connecting || controller.connectionRecovery == .reconnecting
            ? .started : .needsAttention
    }
}
