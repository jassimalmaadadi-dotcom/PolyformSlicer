import os
import Combine
import CryptoKit
import Foundation
import PrinterFileTransfer

@MainActor final class StudioDeviceStore: ObservableObject {
    struct TransportReceipt: Equatable, Sendable {
        let receivedAt: Date
        let receivedUptime: TimeInterval

        /// A delayed callback captured before transfer completion cannot renew a review.
        func arrived(after boundary: Self) -> Bool {
            receivedUptime.isFinite && boundary.receivedUptime.isFinite &&
                receivedUptime > boundary.receivedUptime && receivedAt >= boundary.receivedAt
        }

        /// Use the callback time, not the next wake of the sender's wait loop.
        func arrived(after boundary: Self, within seconds: TimeInterval) -> Bool {
            arrived(after: boundary) && receivedUptime - boundary.receivedUptime <= seconds &&
                receivedAt.timeIntervalSince(boundary.receivedAt) <= seconds
        }
    }
    /// Diagnostic facts from this message only. Neither identifiers nor a
    /// timestamp qualify task acceptance, operational freshness or completion.
    struct JobObservation: Equatable, Sendable {
        let transportSessionID: UUID
        let printerSerialSHA256: String
        let receipt: TransportReceipt
        let report: StudioPrinterJobReport
    }
    enum Phase: String {
        case disconnected, connecting, authenticating, awaitingStatus, connected, stale, reconnecting, suspended, failed
        var title: String {
            switch self {
            case .disconnected: return "Not connected"
            case .connecting: return "Connecting securely…"
            case .authenticating: return "Checking access code…"
            case .awaitingStatus: return "Waiting for printer status…"
            case .connected: return "Connected"
            case .stale: return "Status is out of date"
            case .reconnecting: return "Reconnecting…"
            case .suspended: return "Connection paused"
            case .failed: return "Connection needs attention"
            }
        }
    }

    // Read-only inventory changes also occur when display snapshots compare
    // equal. This subject does not invalidate the device's SwiftUI observers.
    let groupingInventoryChanges = PassthroughSubject<Void, Never>()
    @Published private(set) var phase: Phase = .disconnected {
        didSet { if phase != .connected { revokeIdentityDeleteLeases() } }
    }
    @Published private(set) var endpoint: StudioPrinterEndpoint?
    /// Publishes once per batch of reports (see deliver(_:leg:token:)), and only
    /// for a display change: the newest change wins, equal reports never publish.
    @Published private(set) var snapshot: StudioPrinterSnapshot?
    /// Retained solely for Device presentation, never for report authority.
    private struct RetainedDisplay {
        let endpoint: StudioPrinterEndpoint
        let snapshot: StudioPrinterSnapshot
        let date: Date
    }
    @Published private var retainedDisplay: RetainedDisplay?
    var displaySnapshot: StudioPrinterSnapshot? {
        snapshot ?? (retainedDisplay?.endpoint == endpoint ? retainedDisplay?.snapshot : nil)
    }
    var displayLastReportDate: Date? {
        snapshot != nil ? lastStatusDate : (retainedDisplay?.endpoint == endpoint ? retainedDisplay?.date : nil)
    }
    /// A display change accepted in the batch being applied, not yet published.
    private var pendingSnapshot: StudioPrinterReportPipeline.Reduction.Update?
    /// The print-control view of `snapshot`, computed off the main actor with it.
    private var snapshotControl: StudioPrintControlReport?
    /// The feature fields of `snapshot` (Reduction.Update.features), computed with it.
    private var snapshotFeatures: [PrinterJSON?]?
    /// The newest accepted snapshot. Inside a batch it may be ahead of the
    /// published `snapshot`; every read inside the store uses this one.
    private var currentSnapshot: StudioPrinterSnapshot? { pendingSnapshot?.snapshot ?? snapshot }
    /// Print authorization must see a just-received restriction even while
    /// publication of the view's next snapshot is being coalesced.
    var printReviewSnapshot: StudioPrinterSnapshot? { currentSnapshot }
    private var currentSnapshotControl: StudioPrintControlReport? {
        pendingSnapshot?.control ?? snapshotControl ?? snapshot.map(StudioPrintControlReport.init)
    }
    private var currentSnapshotFeatures: [PrinterJSON?]? {
        pendingSnapshot?.features ?? snapshotFeatures ?? snapshot.map(StudioPrinterReportPipeline.Reduction.Update.features)
    }
    /// The newest reduced report, whether or not it changed the display. A
    /// display-equal report is never published, yet its raw report can still
    /// differ, so safety gates (the firmware-update check) read this one.
    let modelHistory: StudioModelRestrictionHistory
    private var modelHistoryObserver: AnyCancellable?
    private var identityDeleteLeases: [UUID: PrinterSelectionLease] = [:]
    private func revokeIdentityDeleteLeases() {
        let leases = Array(identityDeleteLeases.values); identityDeleteLeases.removeAll()
        leases.forEach { $0.invalidate() }
    }
    func registerIdentityDeleteLease(_ lease: PrinterSelectionLease, session: UUID, host: String, serial: String) throws -> UUID {
        guard identityChangeBlock == nil, let access = localPrintAccess(), access.session == session,
              access.host == host, access.serial == serial else { throw StudioLANCommandError.identityMonitoring }
        let token = UUID(); identityDeleteLeases[token] = lease; return token
    }
    func unregisterIdentityDeleteLease(_ token: UUID) { identityDeleteLeases.removeValue(forKey: token) }
    @Published private(set) var printerIdentity: StudioPrinterIdentityPolicy.State = .monitoring {
        didSet { if printerIdentity != .supported { revokeIdentityDeleteLeases() } }
    }
    var identityChangeBlock: String? {
        guard let endpoint else { return StudioLANCommandError.identityMonitoring.errorDescription }
        let history = modelHistory.state(for: serialSHA256(endpoint.serial))
        if history == .observedH3C { return StudioLANCommandError.unsupportedTopology.errorDescription }
        guard history == .clear else { return StudioLANCommandError.identityMonitoring.errorDescription }
        switch printerIdentity {
        case .supported: return nil
        case .monitoring: return StudioLANCommandError.identityMonitoring.errorDescription
        case .unsupported: return StudioLANCommandError.unsupportedTopology.errorDescription
        }
    }
    private func observePrinterIdentity(_ value: StudioPrinterSnapshot) {
        guard let endpoint else { return }
        let identity = StudioPrinterIdentityPolicy.classify(value)
        if identity == .unsupported { modelHistory.observeH3C(serialHash: serialSHA256(endpoint.serial)) }
        else { _ = modelHistory.state(for: serialSHA256(endpoint.serial)) }
        if printerIdentity != identity { printerIdentity = identity }
    }

    private var phoneAlert: StudioPhoneAlertEvidence?
    @Published private(set) var lastPhoneAlertAttempt: UUID?
    /// Session IDs rotate on reconnect. Keep a separate, in-memory refusal
    /// to repeat an attempted response until a full report proves a change.
    /// No file names, credentials or previous command can be replayed.
    private struct AttemptedWarning {
        let job: String
        let code: Int
        let occurrence: UUID
    }
    private var attemptedWarnings: [String: AttemptedWarning] = [:]
    private var newestReduced: StudioPrinterSnapshot?
    /// Nonzero while a batch of transport events is being applied.
    private var reportBatchDepth = 0
    /// A report reached inventory consumers in this batch; they hear it once, at its end.
    private var groupingInventoryChangePending = false
    /// Set by every accepted status report. Not published: a report must not
    /// re-render every observer of the store. `statusReports` ticks instead.
    private(set) var lastStatusDate: Date? {
        didSet { if let lastStatusDate, lastStatusDate != oldValue { statusReports.send(lastStatusDate) } }
    }
    let statusReports = PassthroughSubject<Date, Never>()
    /// The latest job report with its receipt, for the printer sync review.
    /// Not published (it changes with every report); `jobObservations` carries it.
    private(set) var latestJobObservation: JobObservation? {
        get { jobObservations.value }
        set { jobObservations.send(newValue) }
    }
    let jobObservations = CurrentValueSubject<JobObservation?, Never>(nil)
    @Published private(set) var skipObjectsObservation: StudioSkipObjectsContext?
    let skipObjects: StudioSkipObjectsStore
    /// No default: an FTPS filename is not proof of the current in-memory project.
    /// A future adapter must authenticate and bind the current-project file tunnel.
    var currentProjectTransportFactory: StudioSkipObjectsStore.Factory?
    var skipObjectsContext: StudioSkipObjectsContext? {
        guard let task = currentTaskIdentity, let value = skipObjectsObservation,
              task.fingerprint == value.task.fingerprint, task.state == value.task.state,
              task.receivedAt == value.task.receivedAt, task.receivedUptime == value.task.receivedUptime else { return nil }
        return value
    }
    @Published private(set) var message: String?
    @Published private(set) var connectionUsesRemoteAccess = false
    @Published private(set) var savedAccessCodeAvailable = false
    @Published var showsConnection = false
    /// Flow-dynamics (K) profiles from the printer's extrusion_cali_get table,
    /// and the cali_version they belong to.
    @Published private(set) var flowProfiles: [StudioFlowProfile] = []
    @Published private(set) var flowProfilesVersion: Int?
    /// The control command (filament, print control, options, errors,
    /// firmware) waiting for the printer's answer, if any. One at a time.
    @Published private(set) var controlCommandInFlight: String?
    /// Display binding only: old control feedback cannot follow a replacement session.
    var activitySessionID: UUID { generation }
    private var activityStages = StudioPrinterActivity.StageTracker()
    private var activityStageSession: UUID?
    var activitySnapshotForDisplay: StudioPrinterSnapshot? {
        guard localPrinterStatusForDisplay != nil, var value = currentSnapshot else { return nil }
        value.stage = activityStageSession == generation ? activityStages.stage : nil
        return value
    }
    var filamentCommandInFlight: String? { controlCommandInFlight }

    /// Drying waits for the addressed AMS's own report after the command reply.
    /// The store owns this state across rack selection, folding and view removal.
    private struct DryingAttempt {
        let id = UUID()
        let action: StudioAMSDryingAction
        let typeCode: Int?
        let sentAt: TimeInterval
        var state: StudioAMSDryingCommandState
        var matchedReport = false
        var reportDeadline: TimeInterval?
    }
    @Published private var dryingAttempts: [Int: DryingAttempt] = [:]

    struct DryingStatusCheck {
        enum Result { case waiting, scheduled, answered, noReply, unavailable }
        let id = UUID()
        let amsID: Int
        let requestedAt: TimeInterval
        var deadline: TimeInterval
        var result: Result
        var pending: Bool { result == .waiting || result == .scheduled }
    }
    @Published private(set) var dryingStatusCheck: DryingStatusCheck?

    func checkDryingStatus(for amsID: Int) {
        if let check = dryingStatusCheck, check.amsID == amsID && check.pending { return }
        let now = uptime()
        let check = DryingStatusCheck(amsID: amsID, requestedAt: now, deadline: now + 10, result: .waiting)
        dryingStatusCheck = check
        refreshInventoryForSync { [weak self] decision in
            Task { @MainActor in
                guard let self, var current = self.dryingStatusCheck, current.id == check.id, current.pending else { return }
                switch decision {
                case .sent: return // Sending the query does not confirm the AMS status.
                case .deferred(_, let delay): current.result = .scheduled; current.deadline = self.uptime() + delay + 10
                case nil: current.result = .unavailable
                }
                self.dryingStatusCheck = current
            }
        }
    }

    func dismissDryingStatusCheck(for amsID: Int) {
        if dryingStatusCheck?.amsID == amsID { dryingStatusCheck = nil }
    }

    private func observeDryingStatusCheck(_ tree: [String: PrinterJSON]?, snapshot: StudioPrinterSnapshot, receipt: TransportReceipt) {
        guard var check = dryingStatusCheck, check.pending || check.result == .noReply,
              receipt.receivedUptime > check.requestedAt,
              let unit = dryingUnit(check.amsID, in: snapshot), unit.dryingState != nil,
              let rows = tree?["print"]?.object?["ams"]?.object?["ams"]?.array else { return }
        let matches = rows.compactMap(\.object).filter { $0["id"]?.integer == check.amsID }
        guard matches.count == 1, let row = matches.first, row["info"]?.text != nil else { return }
        // The selected unit's own phase confirms a pre-check. An idle-unit
        // availability check still needs its explicit, valid interlocks.
        if unit.dryingControlState != .checking {
            guard let reasons = row["dry_sf_reason"]?.array, reasons.allSatisfy({ $0.integer != nil }) else { return }
        }
        check.result = .answered
        dryingStatusCheck = check
    }

    func dryingCommandState(for amsID: Int) -> StudioAMSDryingCommandState? {
        dryingAttempts[amsID]?.state
    }

    /// Read model only, never merged display freshness or control authority.
    private(set) var observedH2CInventory: StudioH2CObservedInventory?
    /// Project-only raw-domain facts, independent of merged display and H2C preflight.
    private(set) var observedPrinterSyncInventory: StudioPrinterSyncObservedInventory?

    let setupRecovery: any StudioSetupRecoveryPersistence
    @Published private(set) var setupRecoveryRequired = false
    @Published private(set) var setupRecoveryNeedsSupport = false
    private var setupRecoveryError: StudioSetupError { setupRecoveryNeedsSupport ? .recoveryUnreadable : .recoveryRequired }
    private let credentials: any StudioPrinterCredentialStore
    private let endpoints: any StudioPrinterEndpointStore
    private let makeTransport: () -> any StudioLANTransport
    private let makeAutomaticTransport: ((StudioConnectionRoute) -> (any StudioLANTransport)?)?
    private var nextConnectionRoute: StudioConnectionRoute = .local
    private var peerRejectionRequiresRemote = false
    private var localRouteReevaluationPending = false
    private var lastLocalRouteReevaluation: TimeInterval?
    /// Happy eyeballs between home and the paired Mac (StudioRouteRace). nil
    /// keeps the one-route-at-a-time order (local, then remote after a failure).
    private let routeRace: StudioRouteRace?
    /// This session's undecided race. `transport` holds the home leg until a
    /// leg wins; neither leg can carry a command before then.
    private var race: RouteRace?
    /// The leg that won this session's race; the other leg's late events are dropped.
    private var wonLeg: StudioConnectionRoute?
    private struct RouteRace {
        enum Remote { case pending, running, ended }
        var localAlive = true
        var remoteState = Remote.pending
        var remote: (any StudioLANTransport)?
        var localFailure: StudioLANEvent?
        var remoteFailure: StudioLANEvent?
        var remoteCredentialUnavailable = false
    }
    /// The one route the owner sees for this printer (home, via the Mac on the
    /// direct link, via the Mac on the relay); nil until a route has
    /// subscribed. Status, controls and the camera all ride it.
    @Published private(set) var activeRoute: StudioActiveRoute?
    private var directLinkObserver: NSObjectProtocol?
    /// Composition supplies cross-store upload/watch fences. Recovery after a
    /// real transport loss is separate and never waits for this elective gate.
    var automaticRouteChangeAllowed: () -> Bool = { false }
    var connectionResetWork: () -> StudioConnectionReset.Work? = { nil }
    var canYieldAutomaticRoute: Bool {
        commandWaiters.isEmpty && controlCommandInFlight == nil && !skipObjects.loading && !skipObjects.sending
    }
    func requestLocalRouteReevaluation() {
        guard makeAutomaticTransport != nil, connectionUsesRemoteAccess,
              phase == .connected || phase == .stale else { return }
        localRouteReevaluationPending = true
    }
    /// The network changed (Wi-Fi joined, a hotspot left). A saved connection that had stopped on
    /// a failure is tried again by itself: the failure may belong to the network the iPad just
    /// left, and the owner should not have to notice (12 Nov 2026: "the apps background should
    /// decide"). Never after the owner disconnected (that choice is saved), never for a refused
    /// access code, never while a setup needs attention, and at most once every 20 seconds.
    func retryAfterNetworkChange() {
        guard makeAutomaticTransport != nil, phase == .failed, !setupRecoveryRequired, !sceneIsBackgrounded,
              let endpoint, savedAccessCodeAvailable, message?.contains("access code") != true,
              (try? endpoints.automaticReconnectPreference(serial: endpoint.serial)) != false else { return }
        let now = uptime()
        if let last = lastNetworkRetry, now - last < 20 { return }
        lastNetworkRetry = now
        _ = reconnectSavedConnection(recordUsage: nil)
    }
    private var lastNetworkRetry: TimeInterval?

    enum PhoneStatusEvent: String {
        case open, resume, wifiToCellular, cellularToWiFi, pathRestored, remoteReconnect
    }

    private static let phoneStatusLog = Logger(subsystem: "org.polyform.Studio", category: "phone-status-timing")
    private var phoneStatusTiming: (event: PhoneStatusEvent, began: TimeInterval, waitingForRemote: Bool)?

    func beginPhoneStatusTiming(_ event: PhoneStatusEvent) {
        guard endpoint != nil else { return }
        phoneStatusTiming = (event, uptime(), event == .wifiToCellular && !connectionUsesRemoteAccess
                             && makeAutomaticTransport != nil)
    }

    // Set only by the phone composition. One fast repair per stable monitored session.
    var fastPhoneRecoveryIsActive: () -> Bool = { false }
    private var usedImmediatePhoneRepair = false
    private var lastPhoneBackoffWake: TimeInterval?
    private var lastPhoneLocalLikelihood: Bool?
    private var lastQuietPhoneProbe: TimeInterval?
    private static let phoneStatusSilence: TimeInterval = 6
    private static let phoneProbeSpacing: TimeInterval = 12

    func phoneNetworkChanged(_ change: StudioPhoneNetworkPath.Change) {
        guard !sceneIsBackgrounded else { return }
        guard let endpoint, let routeRace else { networkChanged(); return }
        let localLikely = routeRace.localRouteLikely(endpoint.host)
        let subnetChanged = lastPhoneLocalLikelihood.map { $0 != localLikely } ?? false
        lastPhoneLocalLikelihood = localLikely
        if change != .updated || subnetChanged {
            networkChanged()
        } else if acceptedSubscription {
            transport?.probe()
        }
        guard let activeAccessCode, resumeRequested else { return }
        if phase == .reconnecting {
            let now = uptime()
            if change != .updated || subnetChanged, lastPhoneBackoffWake.map({ now - $0 >= 1 }) ?? true {
                lastPhoneBackoffWake = now
                reconnectAt = now
                checkFreshness()
            }
            return
        }
        if acceptedSubscription, connectionUsesRemoteAccess {
            if change != .updated { transport?.requestFullStatus() }
            return
        }
        guard !localLikely else { return }
        if race?.remoteState == .pending {
            // The original local attempt is still viable, but has lost its head start.
            startRaceRemote(token: generation)
        } else if change != .updated || subnetChanged, !connectionUsesRemoteAccess, acceptedSubscription || wonLeg == .local,
                  canYieldAutomaticRoute, automaticRouteChangeAllowed() {
            start(endpoint, accessCode: activeAccessCode, remember: rememberCode, recovering: true)
        }
    }

    private func recordPhoneFreshStatus(receipt: TransportReceipt) {
        guard statusIsFresh, let timing = phoneStatusTiming, receipt.receivedUptime >= timing.began,
              !timing.waitingForRemote || connectionUsesRemoteAccess else { return }
        phoneStatusTiming = nil
        let duration = receipt.receivedUptime - timing.began
        let route = connectionUsesRemoteAccess ? (transport?.directLinkReady == true ? "mac-direct" : "relay") : "home"
        Self.phoneStatusLog.info("Fresh printer status event=\(timing.event.rawValue, privacy: .public) route=\(route, privacy: .public) seconds=\(duration, privacy: .public)")
    }

    /// The network changed (NWPath). Three things, none of which the owner should have to wait
    /// for or tap for: a session that is up is asked whether it still answers (seconds, not the
    /// half minute its keep-alive would take); a Mac session looks at the home route again at
    /// once; a saved connection that had failed is tried again. For a short while afterwards a
    /// lost session is also reopened without the usual pause.
    func networkChanged() {
        lastNetworkChange = uptime()
        // A new path may be the one that brings the home route back: do not sit out the 10 s
        // spacing that an earlier look started.
        lastLocalRouteReevaluation = nil
        if acceptedSubscription, phase == .connected || phase == .stale { transport?.probe() }
        requestLocalRouteReevaluation()
        retryAfterNetworkChange()
        if localRouteReevaluationPending { checkFreshness() }
    }
    private var lastNetworkChange: TimeInterval?
    /// Seconds after a network change in which reconnecting starts at once and steps up slowly.
    static let networkChangeWindow: TimeInterval = 20
    /// The pause before reopening a lost session. The ordinary ladder (2, 5, 10, 30 s) guards
    /// against a flapping link; right after a network change the first try is immediate and the
    /// next ones a second apart, because the old link is simply gone.
    static func reconnectDelay(attempt: Int, sinceNetworkChange: TimeInterval?) -> TimeInterval {
        let ordinary = reconnectDelays[min(max(0, attempt), reconnectDelays.count - 1)]
        guard let sinceNetworkChange, sinceNetworkChange >= 0, sinceNetworkChange <= networkChangeWindow else { return ordinary }
        return min(ordinary, TimeInterval(min(max(0, attempt), 3)))
    }
    private let uptime: () -> TimeInterval
    private let date: () -> Date
    private let receiptClock: @Sendable () -> TransportReceipt
    private let jobTrace: StudioPrinterJobTrace.Session?
    private var transport: (any StudioLANTransport)?
    // Each transport connection decodes its reports in its own pipeline
    // (StudioPrinterReportPipeline), with its own reducer.
    private var taskTracker = StudioPrinterTaskTracker()

    /// A Stop command has no target on the wire. Its confirmation is good
    /// only for this uninterrupted occurrence on this printer and session.
    struct StopTarget: Equatable, Sendable {
        let session: UUID
        let fingerprint: String // Includes the printer serial hash, both IDs and file.
        let state: String
        let occurrence: UInt64
    }
    private var stopTracker = StudioPrinterTaskTracker()
    private var stopReceipt: TransportReceipt?
    private var stopOccurrence: UInt64 = 0
    @Published private var stopBinding: StopTarget?
    private var stopFence = StudioStopPublicationFence()
    private struct StopAttempt {
        let target: StopTarget
        let permit: StudioStopPublicationPermit
        var answered = false
        var terminal = false
    }
    @Published private var stopAttempt: StopAttempt?
    var waitingForStop: Bool { stopAttempt != nil && observedStoppedPrint == nil }
    var observedStoppedPrint: StopTarget? {
        guard let attempt = stopAttempt, attempt.answered, attempt.terminal, attempt.target.session == generation,
              statusIsFresh, let task = stopTracker.task, task.state == "FAILED",
              task.isFresh(at: date(), uptime: uptime()) else { return nil }
        return attempt.target
    }
    @Published private var stopReadUntil: TimeInterval?
    var checkingStopIdentity: Bool { stopReadUntil.map { uptime() < $0 } ?? false }
    private var generation = UUID()
    /// Display-only, session-bound evidence from one accepted extruder report.
    /// It never participates in command admission or printer identity.
    private struct LoadedFilamentEvidence {
        let session: UUID
        let uptime: TimeInterval
        let slots: [Int: StudioFilamentSlot]
    }
    private var loadedFilamentEvidence: LoadedFilamentEvidence?
    @Published private(set) var loadedFilamentSlots: [Int: StudioFilamentSlot] = [:]
    var freshLoadedFilamentSlots: [Int: StudioFilamentSlot] {
        guard statusIsFresh, acceptedSubscription, let evidence = loadedFilamentEvidence,
              evidence.session == generation, uptime() >= evidence.uptime,
              uptime() - evidence.uptime <= 30 else { return [:] }
        return loadedFilamentSlots
    }

    private func clearLoadedFilamentEvidence() {
        loadedFilamentEvidence = nil
        if !loadedFilamentSlots.isEmpty { loadedFilamentSlots = [:] }
    }
    private func expireLoadedFilamentEvidence(now: TimeInterval) {
        if let evidence = loadedFilamentEvidence,
           now < evidence.uptime || now - evidence.uptime > 30 {
            clearLoadedFilamentEvidence()
        }
    }
    private func observeLoadedFilament(_ root: [String: PrinterJSON], patch: StudioH2CReportPatch?, receipt: TransportReceipt) {
        guard let patch else { return }
        let extruder = root["print"]?.object?["device"]?.object?["extruder"]
        guard let extruder else {
            if patch.kind == .full { clearLoadedFilamentEvidence() }
            return
        }
        guard let slots = Self.parseFreshLoadedFilament(extruder) else { clearLoadedFilamentEvidence(); return }
        // Do not publish receipt renewals. Expiry is a separate visible change,
        // even if the next valid report has the same slots as the old one.
        expireLoadedFilamentEvidence(now: receipt.receivedUptime)
        loadedFilamentEvidence = .init(session: generation, uptime: receipt.receivedUptime, slots: slots)
        if loadedFilamentSlots != slots { loadedFilamentSlots = slots }
    }
    // Local printer commands (LAN-only + Developer Mode): replies by sequence ID.
    /// Requires both sensor and slot in this one message. An incomplete or
    /// duplicated extruder list is unknown, never a positive Loaded claim.
    static func parseFreshLoadedFilament(_ extruder: PrinterJSON) -> [Int: StudioFilamentSlot]? {
        guard let entries = extruder.object?["info"]?.array, !entries.isEmpty else { return nil }
        var slots: [Int: StudioFilamentSlot] = [:]
        var ids = Set<Int>()
        for value in entries {
            guard let entry = value.object, let id = entry["id"]?.nonnegativeInteger,
                  (0...1).contains(id), ids.insert(id).inserted,
                  let info = entry["info"]?.unsigned, let snow = entry["snow"]?.unsigned,
                  snow <= UInt16.max else { return nil }
            if (info & 2) != 0, snow != UInt16.max {
                let ams = Int((snow >> 8) & 255), tray = Int(snow & 255)
                guard ((0...3).contains(ams) && (0...3).contains(tray)) ||
                      ((128...135).contains(ams) && tray == 0) else { continue }
                slots[id] = StudioFilamentSlot(amsID: ams, slotID: tray)
            }
        }
        return slots
    }

    private var commandWaiters: [String: CheckedContinuation<StudioPrinterReportPipeline.CommandReply, Error>] = [:]
    // Seeded per launch so a relaunch (or another app) never reuses our recent IDs.
    private var commandSequence = UInt64.random(in: 30_000..<90_000_000)
    private var commandNames: [String: String] = [:]
    /// QoS 1 (when on): whether the broker acknowledged each waiting command.
    private var commandDeliveries: [String: Bool] = [:]
    private var lastCommandSequence: String?
    /// The latest command's PUBACK state: true acknowledged, false not, nil unknown (QoS 0).
    private var lastCommandDelivery: Bool? { lastCommandSequence.flatMap { commandDeliveries[$0] } }
    // Monotonic counters are independent of UUID identity. Counter exhaustion
    // disables this read model without changing monitoring or reconnect logic.
    private var h2cSelectionGeneration: UInt64 = 0
    private var h2cConnectionGeneration: UInt64 = 0
    private var h2cGenerationsAvailable = true
    private var h2cReceiptHighWater: TransportReceipt?
    private var timer: Timer?
    private var lastStatusUptime: TimeInterval?
    private enum StaleStatusRecovery {
        case requesting(UUID)
        case waitingForReport(until: TimeInterval)
    }
    private var staleStatusRecovery: StaleStatusRecovery?
    private var lastDisplayState: (value: String, uptime: TimeInterval, receivedAt: Date)?
    // A transport failure after this printer authenticated, timed at the transport callback.
    private var fleetDisconnect: (endpoint: StudioPrinterEndpoint, uptime: TimeInterval)?
    private var fleetConnectedReceipt: TimeInterval?
    private var subscribedUptime: TimeInterval?
    private var activeAccessCode: String?
    private var rememberCode = true
    private var resumeRequested = false
    private var attemptedSavedConnection = false
    private var acceptedSubscription = false
    @Published private(set) var foregroundAuthorityBlocked = false {
        didSet { if foregroundAuthorityBlocked { revokeIdentityDeleteLeases() } }
    }
    private var awaitingForegroundReportAfter: TimeInterval?
    private var sceneIsBackgrounded = false
    private struct SavedCredentialRecovery {
        let endpoint: StudioPrinterEndpoint
        let generation: UUID
        let route: StudioConnectionRoute
        let rejectedLocalPeer: Bool
    }
    private var savedCredentialRecovery: SavedCredentialRecovery?
    private struct BackgroundPrintReviewPermit {
        let sendID: UUID
        let session: UUID
    }
    private var backgroundPrintReviewPermit: BackgroundPrintReviewPermit?
    private var backgroundBoundary: TimeInterval?
    private var backgroundFullReceipt: (session: UUID, uptime: TimeInterval)?
    private var persistenceWarning: String?
    private var savedSerial: String?
    private var establishedMonitoring = false
    private var reconnectAttempt = 0
    private var reconnectAt: TimeInterval?
    private var connectedSince: TimeInterval?
    // Cap the retry RATE while foregrounded, rather than making the user
    // reconnect after a longer outage. Auth/trust/permission failures stop.
    // A brief status reply cannot reset this backoff to fast repeated retries.
    private static let reconnectDelays: [TimeInterval] = [2, 5, 10, 30]

    init(credentials: any StudioPrinterCredentialStore,
         endpoints: any StudioPrinterEndpointStore,
         makeTransport: @escaping () -> any StudioLANTransport = { StudioLANConnection() },
         makeAutomaticTransport: ((StudioConnectionRoute) -> (any StudioLANTransport)?)? = nil,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         date: @escaping () -> Date = Date.init,
         receiptClock: @escaping @Sendable () -> TransportReceipt = {
             .init(receivedAt: Date(), receivedUptime: ProcessInfo.processInfo.systemUptime)
         }, jobTrace: StudioPrinterJobTrace.Session? = nil, skipObjectHistoryURL: URL? = nil,
         setupRecovery: (any StudioSetupRecoveryPersistence)? = nil, routeRace: StudioRouteRace? = nil,
         modelHistory: StudioModelRestrictionHistory = .shared) {
        self.modelHistory = modelHistory
        skipObjects = StudioSkipObjectsStore(historyURL: skipObjectHistoryURL)
        self.credentials = credentials; self.endpoints = endpoints
        self.setupRecovery = setupRecovery ?? StudioSetupMemoryRecovery()
        self.makeTransport = makeTransport; self.makeAutomaticTransport = makeAutomaticTransport
        self.routeRace = routeRace
        self.uptime = uptime; self.date = date
        self.receiptClock = receiptClock; self.jobTrace = jobTrace
        do { setupRecoveryRequired = try self.setupRecovery.read() != nil }
        catch { setupRecoveryRequired = true; setupRecoveryNeedsSupport = true }
        do {
            endpoint = try endpoints.read()
            savedSerial = endpoint?.serial
            if !setupRecoveryRequired, let endpoint { savedAccessCodeAvailable = try credentials.read(serial: endpoint.serial) != nil }
        } catch { message = "Saved printer details could not be loaded. You can enter them again." }
        if setupRecoveryRequired { phase = .failed; message = setupRecoveryError.localizedDescription }
        modelHistoryObserver = modelHistory.$revision.dropFirst().sink { [weak self] _ in
            if let self, self.identityChangeBlock != nil { self.revokeIdentityDeleteLeases() }
            self?.objectWillChange.send()
        }
        // Loading saved details never initiates a network connection.
        directLinkObserver = NotificationCenter.default.addObserver(forName: StudioDirectLink.readinessDidChange,
                                                                    object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshActiveRoute() }
        }
    }

    isolated deinit {
        timer?.invalidate(); transport?.disconnect(); race?.remote?.disconnect()
        if let directLinkObserver { NotificationCenter.default.removeObserver(directLinkObserver) }
    }

    static func application(testSession: UUID?, modelHistory: StudioModelRestrictionHistory = .shared) -> StudioDeviceStore {
        #if targetEnvironment(simulator)
        if let testSession, let fixture = StudioDataUIFixture.shared.productionRecovery, fixture.session == testSession { return fixture.device(modelHistory: modelHistory) }
        if let fixture = StudioDeviceUIFixture.application(testSession: testSession, modelHistory: modelHistory) { return fixture }
        #endif
        let trace = developmentJobTrace()
        if testSession != nil {
            return StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                makeTransport: { StudioUnavailableAutomaticTransport() }, jobTrace: trace,
                modelHistory: modelHistory)
        }
        return StudioDeviceStore(credentials: StudioPrinterKeychain(), endpoints: StudioPrinterEndpointFile(),
            makeAutomaticTransport: { StudioLANConnection.production(route: diagnosticRoute($0)) }, jobTrace: trace,
            skipObjectHistoryURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("StudioSkipObjects/requests.json"), setupRecovery: StudioSetupFileRecovery.shared,
            routeRace: .production, modelHistory: modelHistory)
    }

    /// A further printer (`StudioPrinterFleet`): on the home network directly,
    /// and away from home through the paired Mac's pipe once the Mac knows its
    /// address (`StudioPrinterFleet.syncCompanion`). The Mac's own services
    /// (sending prints, printer files) stay with the first printer.
    static func additional(endpoints: any StudioPrinterEndpointStore, id: UUID, testSession: UUID?,
                           modelHistory: StudioModelRestrictionHistory = .shared) -> StudioDeviceStore {
        if testSession != nil {
            #if targetEnvironment(simulator)
            if let fixture = StudioDeviceUIFixture.additional(endpoints: endpoints, modelHistory: modelHistory) { return fixture }
            #endif
            return StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                makeTransport: { StudioUnavailableAutomaticTransport() }, modelHistory: modelHistory)
        }
        return StudioDeviceStore(credentials: StudioPrinterKeychain(), endpoints: endpoints,
            makeAutomaticTransport: { StudioLANConnection.production(route: diagnosticRoute($0)) },
            skipObjectHistoryURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("StudioSkipObjects/requests-\(id.uuidString.lowercased()).json"),
            routeRace: .production, modelHistory: modelHistory)
    }

    /// Diagnostics builds: STUDIO_FORCE_REMOTE_ROUTE=1 always takes the paired
    /// relay, so the away-from-home path can be checked from home.
    nonisolated static func diagnosticRoute(_ route: StudioConnectionRoute) -> StudioConnectionRoute {
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        if ProcessInfo.processInfo.environment["STUDIO_FORCE_REMOTE_ROUTE"] == "1" { return .remote }
        #endif
        return route
    }

    /// A development launch opt-in only. A new UUID is required for each
    /// session; reopening an existing file never arms or resumes a trace.
    static func developmentTraceID(arguments: [String]) -> UUID? {
        let flags = arguments.indices.filter { arguments[$0] == "--studio-job-trace" }
        guard flags.count == 1, let index = flags.first, index + 1 < arguments.count,
              let id = UUID(uuidString: arguments[index + 1]),
              arguments[index + 1] == id.uuidString.lowercased() else { return nil }
        return id
    }

    private static func developmentJobTrace() -> StudioPrinterJobTrace.Session? {
        #if DEBUG || targetEnvironment(simulator)
        guard let id = developmentTraceID(arguments: ProcessInfo.processInfo.arguments) else { return nil }
        return StudioPrinterJobTrace.Session.startIfEnabled(enabled: true, traceID: id, directory: {
            guard let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                throw StudioPrinterJobTrace.StartError.unsafeDirectory
            }
            return directory.appendingPathComponent("StudioJobTraces", isDirectory: true)
        }, startedAt: Date(), startedUptime: ProcessInfo.processInfo.systemUptime, createPrivateDirectory: true)

        #else
        return nil
        #endif
    }

    var isBusy: Bool { [.connecting, .authenticating, .awaitingStatus, .reconnecting].contains(phase) }
    var hasSession: Bool { [.connecting, .authenticating, .awaitingStatus, .connected, .stale, .reconnecting, .suspended].contains(phase) }
    var statusIsFresh: Bool { phase == .connected && !foregroundAuthorityBlocked }

    var currentTaskIdentity: StudioPrinterTaskIdentity? {
        guard statusIsFresh, acceptedSubscription, let endpoint, let task = taskTracker.task,
              task.transportSessionID == generation, task.printerSerialSHA256 == serialSHA256(endpoint.serial),
              task.isFresh(at: date(), uptime: uptime()) else { return nil }
        return task
    }

    /// Expire at read time as well as on the monitoring tick. Retained data
    /// after reconnect/background/selection changes must never look current.
    var localPrinterStatusForDisplay: StudioDevicePresentation.LocalPrinterStatus? {
        guard statusIsFresh, acceptedSubscription, let endpoint,
              let state = currentSnapshot?.state, let lastStatusUptime, let lastDisplayState,
              state == lastDisplayState.value,
              (0...30).contains(uptime() - lastStatusUptime),
              (0...30).contains(uptime() - lastDisplayState.uptime) else { return nil }
        return .init(serialSHA256: serialSHA256(endpoint.serial), state: state)
    }

    /// Only an explicit state in the current subscription advances this
    /// timestamp. A temperature-only delta can update displayLastReportDate.
    var displayStateReceivedAt: Date? {
        localPrinterStatusForDisplay == nil ? nil : lastDisplayState?.receivedAt
    }

    func savedFleetEndpoint() throws -> StudioPrinterEndpoint? { try endpoints.read() }

    /// An authenticated, endpoint-bound observation for the Companion dashboard. A delta
    /// about temperature or inventory cannot extend the lifetime of a printer's job state.
    func fleetObservation(for printer: StudioMobileFleetInventory.Printer) -> StudioMobileFleetInventory.Observation? {
        guard !sceneIsBackgrounded, let endpoint, printer.matches(endpoint) else { return nil }
        let now = uptime()
        func observation(_ state: String, _ receipt: TimeInterval?) -> StudioMobileFleetInventory.Observation? {
            guard let receipt, now >= receipt else { return nil }
            let age = ceil(now - receipt)
            guard (0..<30).contains(age) else { return nil }
            return .init(id: printer.id, state: state, age_seconds: Int(age))
        }
        if let status = localPrinterStatusForDisplay, status.serialSHA256 == printer.id,
           let state = StudioMobileFleetInventory.states[status.state],
           let current = observation(state, lastDisplayState?.uptime) { return current }
        if acceptedSubscription, !foregroundAuthorityBlocked, [.awaitingStatus, .connected].contains(phase) {
            return observation("connected", fleetConnectedReceipt)
        }
        if let lost = fleetDisconnect, lost.endpoint == endpoint {
            return observation("offline", lost.uptime)
        }
        return nil
    }

    /// Explicit one-button recovery uses the exact retained printer. No field
    /// edits, new printer selection or physical operation are performed here.
    var savedReconnectWouldReplaceSession: Bool { transport != nil && !statusIsFresh && !isBusy }
    func refuseElectiveConnectionChange() { setMessage(StudioSetupError.busy.localizedDescription) }

    private var reconnectUsage: StudioReconnectUsage?
    private func finishReconnectUsage(fresh: Bool) {
        reconnectUsage?.finish(.printer, fresh: fresh)
        reconnectUsage = nil
    }

    @discardableResult
    func reconnectSavedConnection(recordUsage: StudioUsageSharing.ActivityRecorder? = StudioUsageSharing.recordActivityEvent,
                                  usage: StudioReconnectUsage? = nil) -> Bool {
        guard !setupRecoveryRequired else {
            usage?.finish(.printer, fresh: false)
            message = setupRecoveryError.localizedDescription; return false
        }
        guard let endpoint else { return false }
        if statusIsFresh || isBusy { return true }
        // A stale report is not a lost transport. Keep its pending reply and
        // other app work intact. Actual transport loss retires transport first,
        // so read-only recovery is still possible with unresolved job history.
        if savedReconnectWouldReplaceSession && (!canYieldAutomaticRoute || !automaticRouteChangeAllowed()) {
            usage?.finish(.printer, fresh: false)
            refuseElectiveConnectionChange(); return false
        }
        return connect(name: endpoint.name, host: endpoint.host, serial: endpoint.serial,
            accessCode: "", remember: activeAccessCode == nil ? true : rememberCode,
            usage: usage ?? StudioReconnectUsage(printer: true, companion: false, record: recordUsage))
    }

    /// Fresh model identity for the project setup UI, independent of AMS and nozzle reports.
    var reportedSetupModel: String? {
        guard statusIsFresh, let snapshot = currentSnapshot,
              observedPrinterSyncInventory?.modelConflict != true,
              !StudioPrinterIdentityPolicy.hasConflictingProduct(model: snapshot.printerModel, product: snapshot.productName) else { return nil }
        if let code = snapshot.printerModel { return StudioDevicePresentation.exactModelName(code: code) }
        return snapshot.productName.flatMap { StudioPrinterIdentityPolicy.products.contains($0) ? $0 : nil }
    }

    /// Background reads are limited to revalidating the existing print send.
    var projectPrinterModel: String? {
        guard mayReadPrintReviewInventory else { return nil }
        if identityChangeBlock == nil { return observedProjectPrinterModel }
        return directVersionA1ProjectModel
    }

    /// Some A1-family firmware identifies itself only in its version reply.
    /// The corroborated version fields permit this session's local print only.
    var directVersionA1ProjectModel: String? {
        connectionUsesRemoteAccess ? nil : authenticatedVersionA1ProjectModel
    }

    /// The print sheet only uses this on the Companion path when its
    /// independently verified model and selected serial agree.
    var authenticatedVersionA1ProjectModel: String? {
        guard mayReadPrintReviewInventory, let binding = currentH2CBinding,
              modelHistory.state(for: binding.deviceKey) == .clear,
              let inventory = observedPrinterSyncInventory, inventory.binding == binding,
              inventory.usesVersionIdentity, !inventory.modelConflict, let code = inventory.modelCode,
              let model = StudioDevicePresentation.exactModelName(code: code),
              StudioPrinterSyncObservedInventory.a1FamilyModels.contains(model) else { return nil }
        return model
    }

    private var observedProjectPrinterModel: String? {
        guard let snapshot = currentSnapshot, observedPrinterSyncInventory?.modelConflict != true else { return nil }
        return StudioPrinterIdentityPolicy.exactSupportedModel(code: snapshot.printerModel, product: snapshot.productName)
    }

    /// The approved rack project route has its own narrower authority.
    func rackPrintFeeds(for printer: StudioRackPrinter, includeCompanionReports: Bool = false) throws -> (binding: StudioH2CObservationBinding, feeds: [StudioRackInventory.Feed]) {
        guard mayReadPrintReviewInventory, (includeCompanionReports || !connectionUsesRemoteAccess),
              let binding = currentH2CBinding, let inventory = observedPrinterSyncInventory, inventory.binding == binding,
              let snapshot = currentSnapshot, StudioRackPrinter(code: snapshot.printerModel) == printer,
              !StudioPrinterIdentityPolicy.hasConflictingProduct(model: snapshot.printerModel, product: snapshot.productName),
              modelHistory.state(for: binding.deviceKey) == .observedH3C else {
            throw StudioPrinterSyncError.needsConnection
        }
        return (binding, try inventory.rackFeeds(for: printer, now: .init(receivedAt: date(), receivedUptime: uptime())))
    }

    func matchesRackPrintReview(_ review: StudioRackPrintReview) -> Bool {
        guard let current = try? rackPrintFeeds(for: review.printer), current.binding == review.binding,
              !review.feeds.isEmpty else { return false }
        return review.feeds.allSatisfy { current.feeds.contains($0) }
    }

    private(set) var printFullReceipt: TransportReceipt?
    private var directFullInventory: StudioPrinterSyncObservedInventory?
    func printReviewBoundary() -> TransportReceipt { receiptClock() }
    var verifiedExternalHolder: StudioPrinterSyncObservedInventory.ExternalHolder? {
        guard mayReadPrintReviewInventory, let binding = currentH2CBinding,
              let inventory = observedPrinterSyncInventory, inventory.binding == binding else { return nil }
        return inventory.currentExternalHolder(now: .init(receivedAt: date(), receivedUptime: uptime()))
    }

    func printerSyncInventory(_ kind: StudioPrinterSyncKind, catalog: ProfileCatalogState? = nil) throws -> StudioPrinterSyncInventory {
        if phase == .awaitingStatus { throw StudioPrinterSyncError.waitingForStatus }
        guard let binding = currentH2CBinding else { throw StudioPrinterSyncError.needsConnection }
        guard mayReadPrintReviewInventory else { throw StudioPrinterSyncError.stale }
        guard let inventory = observedH2CInventory, inventory.binding == binding,
              let snapshot = currentSnapshot else { throw StudioPrinterSyncError.waitingForStatus }
        // Pinned resources/printers/O1C.json and O1C2.json identify H2C.
        // The OTA label is an exact, same-session preset-sync fallback only;
        // it confers no permission to print or control the printer.
        let codes = ["O1C", "O1C2", "O1C2-V2"]
        if let generic = observedPrinterSyncInventory {
            guard generic.binding == binding else { throw StudioPrinterSyncError.changed }
            if generic.blocksSnapshotFallback || generic.modelCode.map({ !codes.contains($0) }) == true {
                return try generic.syncInventory(kind: kind, catalog: catalog ?? ProfileCatalogState(),
                    now: .init(receivedAt: date(), receivedUptime: uptime()))
            }
        }
        let model: String
        if let code = snapshot.printerModel {
            guard codes.contains(code) else { throw StudioPrinterSyncError.unsupportedModel }
            model = "Bambu Lab H2C"
        } else {
            guard snapshot.productName == "Bambu Lab H2C" else { throw StudioPrinterSyncError.unsupportedModel }
            model = "Bambu Lab H2C"
        }
        return try inventory.syncInventory(kind: kind, model: model,
            now: .init(receivedAt: date(), receivedUptime: uptime()))
    }

    /// Original, read-only preview context. Reading it never renews a domain.
    func printerSyncObservation() -> StudioPrinterSyncObservation? {
        guard [.connected, .stale].contains(phase), let binding = currentH2CBinding else { return nil }
        let h2cCodes = ["O1C", "O1C2", "O1C2-V2"]
        let generic = observedPrinterSyncInventory.flatMap { $0.binding == binding ? $0 : nil }
        let isH2C = currentSnapshot.map {
            h2cCodes.contains($0.printerModel ?? "") || ($0.printerModel == nil && $0.productName == "Bambu Lab H2C")
        } == true
        if let generic, !isH2C || generic.blocksSnapshotFallback {
            return .init(binding: binding, generation: generic.generation,
                identityReceipt: generic.identityReceipt, nozzleReceipt: generic.nozzleReceipt, amsReceipt: generic.ams?.receipt,
                usesVersionIdentity: generic.usesVersionIdentity)
        }
        guard let inventory = observedH2CInventory, inventory.binding == binding else { return nil }
        return .init(binding: binding, generation: inventory.inventoryGeneration,
            identityReceipt: inventory.extruders.receipt,
            nozzleReceipt: inventory.nozzles.receipt, amsReceipt: inventory.ams.receipt)
    }

    /// Inventory for the H2C hotend query, exactly as observed on this connection.
    func h2cMappingProjection(selections: [StudioH2CObservedMaterialSelection], projectRevision: UInt64,
                              archiveSHA256: String, gcodeSHA256: String) throws -> StudioH2CInventoryProjection {
        guard mayReadPrintReviewInventory, let inventory = observedH2CInventory, let binding = currentH2CBinding,
              inventory.binding == binding else { throw StudioPrinterSyncError.needsConnection }
        let context = StudioH2CReviewContext(deviceKey: binding.deviceKey, selectionGeneration: binding.selectionGeneration,
            connectionGeneration: binding.connectionGeneration, statusGeneration: inventory.statusGeneration,
            inventoryGeneration: inventory.inventoryGeneration, projectRevision: projectRevision,
            archiveSHA256: archiveSHA256, gcodeSHA256: gcodeSHA256, sliceSHA256: gcodeSHA256)
        return try inventory.project(selections: selections, reviewed: context, current: context,
                                     now: .init(receivedAt: date(), receivedUptime: uptime()))
    }

    /// The nozzles the printer last reported (Bambu Studio's DevNozzleSystem
    /// view) for the hotend query Bambu sends before an H2C print. Read-only.
    func reportedNozzlesForMapping() throws -> (nozzles: [StudioBridgePrintPlan.ReportedNozzle], replacementTarget: Int?) {
        guard mayReadPrintReviewInventory, let inventory = observedH2CInventory, inventory.binding == currentH2CBinding,
              case .known(let domain) = inventory.nozzles.evidence, case .known(let reports) = domain.inventory
        else { throw StudioPrinterSyncError.needsConnection }
        func value<T>(_ evidence: StudioH2CEvidence<T>) -> T? { if case .known(let value) = evidence { return value }; return nil }
        let nozzles = reports.compactMap { report -> StudioBridgePrintPlan.ReportedNozzle? in
            guard let id = value(report.id) else { return nil }
            return .init(id: id, diameter: value(report.diameter) ?? 0, type: value(report.type) ?? "",
                         status: value(report.status) ?? 0, wear: value(report.wear) ?? 0,
                         filamentID: value(report.filamentID) ?? "", color: value(report.color) ?? "")
        }
        return (nozzles, value(domain.targetID))
    }

    /// A local print needs this app's own subscribed session on the home
    /// network (not the remote relay), with current status.
    var canSendLocalPrinterCommands: Bool {
        statusIsFresh && !connectionUsesRemoteAccess && transport != nil && endpoint != nil &&
            activeAccessCode != nil
    }

    /// Control commands (filament, controls, options, errors, firmware query)
    /// may also travel over the remote route: it carries this same MQTT
    /// session with its inner TLS checked end to end against the printer.
    /// Printing stays home-network only (its file upload needs the LAN).
    var canSendControlCommands: Bool {
        statusIsFresh && transport != nil && endpoint != nil && activeAccessCode != nil
    }

    /// A stored-file start uses the current MQTT transport, even if a
    /// computer was used to browse the storage or download the file.
    var storedPrintRoute: StudioUsageSharing.Route {
        guard let transport, transport.usesRemoteAccess == connectionUsesRemoteAccess else { return .unknown }
        return transport.storedPrintRoute
    }

    /// What the local file upload needs, bound to this session: the printer's
    /// address and serial, the owner's access code, the certificate chain this
    /// session verified, and the session identity (a lease generation).
    func localPrintAccess() -> (host: String, serial: String, accessCode: String, chain: [Data], session: UUID)? {
        guard canSendLocalPrinterCommands, let endpoint, let activeAccessCode,
              let chain = transport?.verifiedCertificateChain, !chain.isEmpty else { return nil }
        return (endpoint.host, endpoint.serial, activeAccessCode, chain, generation)
    }

    /// Existing upload/watch continuity only; never grants command admission.
    func existingLocalPrintSession() -> UUID? {
        guard phase == .connected, !connectionUsesRemoteAccess, transport != nil,
              endpoint != nil, activeAccessCode != nil else { return nil }
        return generation
    }

    /// Revoke new mutations without closing a transport used by a send.
    func sceneEnteredBackground() {
        guard !sceneIsBackgrounded else { return }
        retireStop()
        sceneIsBackgrounded = true
        fleetDisconnect = nil; fleetConnectedReceipt = nil
        backgroundBoundary = uptime()
        backgroundFullReceipt = nil
        foregroundAuthorityBlocked = true
        awaitingForegroundReportAfter = nil
        if StudioPrintSendActivity.shared.isSending { transport?.requestFullStatus() }
    }

    func canFinishBackgroundPrint(_ id: UUID, session: UUID) -> Bool {
        sceneIsBackgrounded && StudioPrintSendActivity.shared.sending.contains(id) &&
            existingLocalPrintSession() == session &&
            backgroundFullReceipt.map { $0.session == generation && (0...30).contains(uptime() - $0.uptime) } == true
    }

    /// Synchronous, operation-bound revalidation only. This never grants
    /// general command admission or exposes inventory to other UI work.
    private var mayReadPrintReviewInventory: Bool {
        if statusIsFresh { return true }
        guard let permit = backgroundPrintReviewPermit else { return false }
        // The exact send must still exist on this same session at every read.
        return canFinishBackgroundPrint(permit.sendID, session: permit.session)
    }

    func withExistingBackgroundPrintReview<T>(_ id: UUID, session: UUID, _ body: () throws -> T) rethrows -> T {
        let outerPermit = backgroundPrintReviewPermit
        // A rejected/reentrant invocation must not borrow its caller's scope.
        backgroundPrintReviewPermit = nil
        defer { backgroundPrintReviewPermit = outerPermit }
        if case .none = outerPermit, canFinishBackgroundPrint(id, session: session) {
            backgroundPrintReviewPermit = .init(sendID: id, session: session)
        }
        return try body()
    }

    /// Read-only watch authority for this exact retained session and an
    /// explicit printer state observed after its new background baseline.
    func canObserveBackgroundPrint(session: UUID) -> Bool {
        guard sceneIsBackgrounded, existingLocalPrintSession() == session,
              let baseline = backgroundFullReceipt, baseline.session == session,
              let state = lastDisplayState, snapshot?.state == state.value else { return false }
        return state.uptime >= baseline.uptime && (0...30).contains(uptime() - state.uptime)
    }

    /// The direct camera's access: this session's printer, at home or over the
    /// paired relay (`remote`). View-only: no printer command uses it.
    func cameraAccess() -> (host: String, serial: String, accessCode: String, chain: [Data], session: UUID, remote: Bool)? {
        // The camera owns an independent view-only transport. A telemetry gap
        // does not replace this authenticated printer/route/certificate lease.
        // Disconnect/replacement still clears transport/generation as before.
        guard phase == .connected || phase == .stale, transport != nil, let endpoint, let activeAccessCode,
              let chain = transport?.verifiedCertificateChain, !chain.isEmpty else { return nil }
        return (endpoint.host, endpoint.serial, activeAccessCode, chain, generation, connectionUsesRemoteAccess)
    }

    /// Sends one allowed printer command (StudioMQTTCodec.appCommandRoutes) in
    /// its Bambu envelope ("print", "system", "xcam", ...) and waits for the
    /// printer's reply with the same sequence ID. Never retried.
    func sendPrinterCommand(_ fields: [String: Any], envelope: String = "print", timeout: TimeInterval,
                            allowRemote: Bool = false, expectedSession: UUID? = nil,
                            expectedStop: StopTarget? = nil, authorizedBackgroundPrint: UUID? = nil,
                            expectedAlert: StudioPhoneAlertAuthorization? = nil,
                            rackPrintReview: StudioRackPrintReview? = nil,
                            a1ProjectModel: String? = nil) async throws -> [String: Any] {
        guard expectedSession == nil || expectedSession == generation else { throw StudioLANCommandError.notConnected }
        let backgroundPrint = authorizedBackgroundPrint.map { id in
            sceneIsBackgrounded && StudioPrintSendActivity.shared.sending.contains(id) &&
            envelope == "print" && fields["command"] as? String == "project_file" &&
            expectedSession == generation && existingLocalPrintSession() == generation &&
            backgroundFullReceipt.map { $0.session == generation && (0...30).contains(uptime() - $0.uptime) } == true &&
            snapshot?.state.map { StudioLANPrinter.idleStates.contains($0.uppercased()) } == true
        } ?? false
        guard backgroundPrint || (allowRemote ? canSendControlCommands : canSendLocalPrinterCommands), let transport else {
            throw StudioLANCommandError.notConnected
        }
        if let rackPrintReview {
            guard envelope == "print", !allowRemote, expectedSession == generation, rackPrintReview.matches(fields),
                  let sendID = authorizedBackgroundPrint, StudioPrintSendActivity.shared.sending.contains(sendID),
                  withExistingBackgroundPrintReview(sendID, session: generation, { matchesRackPrintReview(rackPrintReview) }) else {
                throw StudioLANCommandError.unsupportedTopology
            }
        } else if let a1ProjectModel {
            guard envelope == "print", fields["command"] as? String == "project_file", !allowRemote,
                  expectedSession == generation, let sendID = authorizedBackgroundPrint,
                  StudioPrintSendActivity.shared.sending.contains(sendID),
                  withExistingBackgroundPrintReview(sendID, session: generation, { projectPrinterModel == a1ProjectModel }) else {
                throw StudioLANCommandError.identityMonitoring
            }
        } else if !StudioPrinterIdentityPolicy.permitsWhileMonitoring(envelope: envelope, fields: fields), let block = identityChangeBlock {
            throw block == StudioLANCommandError.unsupportedTopology.errorDescription ? StudioLANCommandError.unsupportedTopology : StudioLANCommandError.identityMonitoring
        }
        // During a reported or forced firmware update, reject routes that can
        // start, heat, move, or resume hardware. Stop, pause, lights, local
        // dialog-close notices, and settings remain outside this gate.
        if Self.startsOrMoves(envelope: envelope, fields), let upgrade = newestReduced?.firmwareUpgradeState,
           upgrade.isUpdating || upgrade.forceUpgrade || upgrade.consistencyRequest {
            throw StudioLANCommandError.printerUpdating
        }
        if let expectedAlert {
            try verifyPhoneAlert(expectedAlert)
            guard let task = currentTaskIdentity else { throw StudioLANCommandError.identityMonitoring }
            lastPhoneAlertAttempt = expectedAlert.binding.occurrence
            attemptedWarnings[task.printerSerialSHA256] = AttemptedWarning(job: expectedAlert.binding.jobID,
                code: expectedAlert.binding.error, occurrence: expectedAlert.binding.occurrence)
        }
        commandSequence = commandSequence < 99_999_999 ? commandSequence + 1 : 30_000
        let sequence = String(commandSequence)
        lastCommandSequence = sequence
        commandDeliveries = commandDeliveries.filter { commandWaiters[$0.key] != nil }
        var payload = fields; payload["sequence_id"] = sequence
        // Bambu's own JSON leaves "/" unescaped (url, param).
        let json = try JSONSerialization.data(withJSONObject: [envelope: payload], options: [.sortedKeys, .withoutEscapingSlashes])
        let stopPermit: StudioStopPublicationPermit?
        if let expectedStop {
            guard !Task.isCancelled, envelope == "print", fields["command"] as? String == "stop",
                  expectedStop == currentStopTarget, let endpoint, let task = stopTracker.task else {
                throw StudioProblem.message("The print changed. Nothing was sent.")
            }
            let permit = StudioStopPublicationPermit(fence: stopFence, task: task, serial: endpoint.serial,
                sequence: sequence, requested: .init(receivedAt: date(), receivedUptime: uptime()),
                timeout: timeout, clock: receiptClock)
            stopPermit = permit
            stopAttempt = StopAttempt(target: expectedStop, permit: permit)
            stopBinding = nil // Consume before handing the command to the transport.
        } else { stopPermit = nil }
        let session = generation
        let reply: StudioPrinterReportPipeline.CommandReply = try await withCheckedThrowingContinuation { continuation in
            commandWaiters[sequence] = continuation
            commandNames[sequence] = (fields["command"] as? String).map { envelope + "." + $0 }
            let completion: @Sendable (Bool) -> Void = { [weak self] sent in
                guard !sent, let self else { return }
                Task { @MainActor [weak self] in self?.finishCommand(sequence, .failure(StudioLANCommandError.sendFailed)) }
            }
            if let stopPermit { transport.sendConfirmedStop(json, permit: stopPermit, completion: completion) }
            else { transport.sendPrinterCommand(json, completion: completion) }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                stopPermit?.revoke()
                guard let self else { return }
                self.finishCommand(sequence, .failure(self.generation == session ? StudioLANCommandError.timeout
                                                                                  : StudioLANCommandError.notConnected))
            }
        }
        return reply.payload
    }

    /// Sends one AMS / filament command (StudioFilamentCommand) on the local
    /// session and waits for the printer's answer. Never retried: a missing
    /// answer is reported as unconfirmed, and the next status report shows
    /// what the printer actually did.
    func sendFilamentCommand(_ fields: [String: Any], timeout: TimeInterval = 10, expectedSession: UUID? = nil) async throws -> [String: Any] {
        guard let command = fields["command"] as? String, StudioFilamentCommand.names.contains(command) else {
            throw StudioLANCommandError.sendFailed
        }
        return try await sendControlCommand(fields, envelope: "print", timeout: timeout, expectedSession: expectedSession)
    }

    /// The phone's inline drying actions use this entry point after reviewing the current draft.
    func sendAMSDryingCommand(_ fields: [String: Any], amsID: Int, expectedSession: UUID) async throws {
        guard expectedSession == generation, canSendControlCommands else { throw StudioLANCommandError.notConnected }
        guard let action = StudioAMSDryingAction(fields: fields, amsID: amsID) else { throw StudioLANCommandError.sendFailed }
        guard dryingAttempts[amsID]?.state.blocksSend != true else { throw StudioFilamentCommandError.busy }
        guard let snapshot = currentSnapshot, let unit = dryingUnit(amsID, in: snapshot),
              let range = StudioFilamentCommand.dryingRange(typeCode: unit.typeCode) else {
            throw StudioFilamentCommand.InputError.invalid("This AMS can't be dried from here.")
        }
        let state = unit.dryingControlState
        switch action {
        case .start:
            guard state?.allowsStart == true, StudioDryingBlock.messages(unit.cannotDryReasons) == nil else {
                throw StudioFilamentCommand.InputError.invalid("The AMS can't start drying right now.")
            }
            guard let temperature = fields["temp"] as? Int, range.contains(temperature),
                  let hours = fields["duration"] as? Int, (1...24).contains(hours) else {
                throw StudioFilamentCommand.InputError.invalid("Review the drying settings.")
            }
        case .stop:
            guard state?.allowsStop == true else {
                throw StudioFilamentCommand.InputError.invalid("The AMS isn't running a drying cycle.")
            }
        case .unload:
            guard unit.cannotDryReasons?.contains(3) == true,
                  let slot = [0, 1].compactMap({ snapshot.loadedSlot(extruderID: $0) }).first(where: { $0.amsID == amsID }) else {
                throw StudioFilamentCommand.InputError.invalid("The AMS no longer reports an outlet that can be unloaded here.")
            }
            if let block = snapshot.unloadBlock(for: slot) { throw StudioFilamentCommand.InputError.invalid(block) }
        }

        let attempt = DryingAttempt(action: action, typeCode: unit.typeCode, sentAt: uptime(), state: .sending(action))
        dryingAttempts[amsID] = attempt
        do {
            _ = try await sendFilamentCommand(fields, expectedSession: expectedSession)
        } catch {
            if expectedSession == generation, var current = dryingAttempts[amsID], current.id == attempt.id {
                let commandError = error as? StudioFilamentCommandError
                switch commandError {
                case .unconfirmed, .receivedUnconfirmed, .connectionLost, .notAcknowledged:
                    if current.matchedReport { dryingAttempts[amsID] = nil; return }
                    current.state = .unconfirmed(action, error.localizedDescription)
                    current.reportDeadline = uptime()
                    dryingAttempts[amsID] = current
                default:
                    current.state = .failed(action, error.localizedDescription)
                    dryingAttempts[amsID] = current
                }
            }
            throw error
        }
        guard expectedSession == generation, var current = dryingAttempts[amsID], current.id == attempt.id else { return }
        if current.matchedReport { dryingAttempts[amsID] = nil }
        else {
            current.state = .awaitingReport(action)
            current.reportDeadline = uptime() + 20
            dryingAttempts[amsID] = current
        }
    }

    private func dryingUnit(_ amsID: Int, in snapshot: StudioPrinterSnapshot) -> StudioPrinterAMS? {
        guard snapshot.supportsRemoteDrying else { return nil }
        return snapshot.ams.first { $0.id.flatMap(Int.init) == amsID && $0.isPresent != false }
    }

    private func observeDryingCommands(_ fields: [String: PrinterJSON]?, snapshot: StudioPrinterSnapshot,
                                       receipt: TransportReceipt, isFull: Bool) {
        guard !dryingAttempts.isEmpty, statusIsFresh,
              let units = fields?["print"]?.object?["ams"]?.object?["ams"]?.array else { return }
        for row in units {
            guard let fields = row.object, let amsID = fields["id"]?.integer, var attempt = dryingAttempts[amsID],
                  attempt.state.blocksSend, receipt.receivedUptime > attempt.sentAt,
                  let unit = dryingUnit(amsID, in: snapshot), unit.typeCode == attempt.typeCode else { continue }
            let completed: Bool
            let canRetry: Bool
            switch attempt.action {
            case .start, .stop:
                guard fields["info"] != nil, let state = unit.dryingState else { continue }
                let startAccepted = state == 1 || state == 2
                let idle = state == 0 || state == 3
                completed = attempt.action == .start ? startAccepted : idle
                canRetry = attempt.action == .start ? idle : unit.dryingControlState?.allowsStop == true
            case .unload:
                guard let reasons = fields["dry_sf_reason"]?.array,
                      reasons.allSatisfy({ $0.integer != nil }) else { continue }
                completed = !reasons.contains { $0.integer == 3 || $0.integer == 10 }
                canRetry = reasons.contains { $0.integer == 3 }
            }
            if completed {
                if case .sending = attempt.state {
                    if !attempt.matchedReport { attempt.matchedReport = true; dryingAttempts[amsID] = attempt }
                } else { dryingAttempts[amsID] = nil }
            } else if isFull, canRetry, case .unconfirmed(_, let message) = attempt.state,
                      let deadline = attempt.reportDeadline, receipt.receivedUptime > deadline {
                // An explicit current report after the wait can allow another deliberate attempt.
                attempt.state = .failed(attempt.action, message)
                dryingAttempts[amsID] = attempt
            }
        }
    }

    private func expireDryingCommands(now: TimeInterval) {
        for (id, var attempt) in dryingAttempts {
            guard case .awaitingReport = attempt.state, let deadline = attempt.reportDeadline, now >= deadline else { continue }
            attempt.state = .unconfirmed(attempt.action, attempt.action.reportTimeoutMessage)
            dryingAttempts[id] = attempt
        }
    }

    /// Sends one allow-listed control command (any feature) on the local
    /// session and waits for the printer's answer, with the same rules as
    /// filament commands: one at a time, never retried, refusals worded.
    /// `awaitReply: false` is for Bambu's fire-and-forget notices (e.g. the
    /// error-dialog close notice): it returns once the command is handed to
    /// the connection.
    func sendControlCommand(_ fields: [String: Any], envelope: String = "print", timeout: TimeInterval = 10,
                            awaitReply: Bool = true, expectedSession: UUID? = nil, expectedStop: StopTarget? = nil,
                            expectedAlert: StudioPhoneAlertAuthorization? = nil) async throws -> [String: Any] {
        guard expectedSession == nil || expectedSession == generation else { throw StudioLANCommandError.notConnected }
        guard let command = fields["command"] as? String,
              StudioMQTTCodec.appCommandRoutes.contains(envelope + "." + command) else { throw StudioLANCommandError.sendFailed }
        // Raw G-code only as the exact lines the controls panel builds (Bambu's fallbacks).
        if command == "gcode_line" {
            guard let text = fields["param"] as? String, StudioPrintControlCommand.allowedGcode.contains(text) else {
                throw StudioLANCommandError.sendFailed
            }
        }
        if !StudioPrinterIdentityPolicy.permitsWhileMonitoring(envelope: envelope, fields: fields), let block = identityChangeBlock {
            throw block == StudioLANCommandError.unsupportedTopology.errorDescription ? StudioLANCommandError.unsupportedTopology : StudioLANCommandError.identityMonitoring
        }
        guard controlCommandInFlight == nil else { throw StudioFilamentCommandError.busy }
        guard canSendControlCommands else { throw StudioLANCommandError.notConnected }
        controlCommandInFlight = command
        defer {
            controlCommandInFlight = nil
            if expectedStop == nil || expectedStop?.session == generation { transport?.requestFullStatus() }
        }
        if !awaitReply, expectedStop != nil { throw StudioLANCommandError.sendFailed }
        if !awaitReply { try await sendWithoutReply(fields, envelope: envelope); return [:] }
        let reply: [String: Any]
        do { reply = try await sendPrinterCommand(fields, envelope: envelope, timeout: timeout, allowRemote: true, expectedSession: expectedSession, expectedStop: expectedStop, expectedAlert: expectedAlert) }
        catch StudioLANCommandError.timeout {
            // With QoS 1 on: the broker's PUBACK says the printer got it.
            throw lastCommandDelivery == true ? StudioFilamentCommandError.receivedUnconfirmed : StudioFilamentCommandError.unconfirmed
        }
        // It was handed to the connection; the drop may have come after the printer got it.
        catch StudioLANCommandError.notConnected {
            throw lastCommandDelivery == false ? StudioFilamentCommandError.notAcknowledged : StudioFilamentCommandError.connectionLost
        }
        if let failure = StudioFilamentCommandError.refusal(reply) { throw failure }
        return reply
    }

    private func sendWithoutReply(_ fields: [String: Any], envelope: String) async throws {
        guard canSendControlCommands, let transport else { throw StudioLANCommandError.notConnected }
        if !StudioPrinterIdentityPolicy.permitsWhileMonitoring(envelope: envelope, fields: fields), let block = identityChangeBlock {
            throw block == StudioLANCommandError.unsupportedTopology.errorDescription ? StudioLANCommandError.unsupportedTopology : StudioLANCommandError.identityMonitoring
        }
        if Self.startsOrMoves(envelope: envelope, fields), let upgrade = newestReduced?.firmwareUpgradeState,
           upgrade.isUpdating || upgrade.forceUpgrade || upgrade.consistencyRequest {
            throw StudioLANCommandError.printerUpdating
        }
        commandSequence = commandSequence < 99_999_999 ? commandSequence + 1 : 30_000
        var payload = fields; payload["sequence_id"] = String(commandSequence)
        let json = try JSONSerialization.data(withJSONObject: [envelope: payload], options: [.sortedKeys, .withoutEscapingSlashes])
        let sent = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            transport.sendPrinterCommand(json) { continuation.resume(returning: $0) }
        }
        guard sent else { throw StudioLANCommandError.sendFailed }
    }

    var currentStopTarget: StopTarget? {
        guard canSendControlCommands, acceptedSubscription, let endpoint, let target = stopBinding,
              target.session == generation, let task = stopTracker.task,
              task.transportSessionID == generation, task.printerSerialSHA256 == serialSHA256(endpoint.serial),
              task.fingerprint == target.fingerprint, task.state == target.state,
              task.isFresh(at: date(), uptime: uptime()), let control = currentSnapshotControl,
              target.state == control.state, StudioPrintControlRules.gate(.stop, control) == .confirm else { return nil }
        return target
    }

    /// One read per loss of identity, or an explicit recheck. The transport
    /// also applies the shared per-printer limiter. There is no queued Stop.
    func recheckStopIdentity() {
        guard canSendControlCommands, acceptedSubscription, let transport, let control = currentSnapshotControl,
              StudioPrintControlRules.gate(.stop, control) == .confirm, currentStopTarget == nil,
              !checkingStopIdentity, stopAttempt == nil else { return }
        stopReadUntil = uptime() + 5
        transport.requestFullStatus()
    }

    private func retireStopAttempt() {
        guard let attempt = stopAttempt else { return }
        attempt.permit.revoke()
        stopAttempt = nil
    }

    private func retireStop() {
        retireStopAttempt()
        stopTracker.reset()
        if stopBinding != nil { stopBinding = nil }
    }

    /// A selection change must revoke a pending confirmation even if the
    /// original printer keeps reporting and is picked again immediately.
    func rotateStopConfirmation() {
        if let attempt = stopAttempt {
            attempt.permit.revoke()
            // A published command remains under observation on its own store.
            if attempt.permit.publishedAt == nil { retireStop() }
        }
        guard let task = stopTracker.task, currentStopTarget != nil else { return }
        bindStop(task)
    }

    private func bindStop(_ task: StudioPrinterTaskIdentity) {
        guard stopOccurrence < UInt64.max else { retireStop(); return }
        stopOccurrence += 1
        stopBinding = StopTarget(session: generation, fingerprint: task.fingerprint,
                                 state: task.state, occurrence: stopOccurrence)
    }

    private func observeStop(_ job: StudioPrinterJobReport?, raw: [String: PrinterJSON], receipt: TransportReceipt) {
        guard statusIsFresh, acceptedSubscription, let endpoint, let control = currentSnapshotControl,
              stopReceipt.map({ receipt.arrived(after: $0) }) ?? true else { retireStop(); return }
        stopReceipt = receipt
        let hadBinding = stopBinding != nil
        if let old = stopTracker.task, !old.isFresh(at: date(), uptime: uptime()) { retireStop() }
        if let job {
            guard let checked = job.forStop(raw) else { retireStop(); return }
            stopTracker.consume(checked, session: generation, serialSHA256: serialSHA256(endpoint.serial),
                                receivedAt: receipt.receivedAt, receivedUptime: receipt.receivedUptime)
        } else if raw["msg"]?.integer != 1 {
            retireStop(); return // Even a full report with no job fields retires authority.
        }
        guard let task = stopTracker.task, task.isFresh(at: date(), uptime: uptime()),
              task.state == control.state else {
            retireStop()
            if hadBinding { recheckStopIdentity() }
            return
        }
        if let attempt = stopAttempt {
            if task.fingerprint == attempt.target.fingerprint {
                let sent = attempt.permit.publishedAt
                // A matching old PAUSE still describes the original job.
                // It cannot confirm the Stop or re-arm its consumed question.
                if !attempt.terminal, task.state == attempt.target.state,
                   sent != nil || StudioPrintControlRules.gate(.stop, control) == .confirm { return }
                if task.state == "FAILED", let sent, receipt.arrived(after: sent),
                   attempt.terminal || uptime() - sent.receivedUptime < StudioPrintControlExpectation.waitLimit {
                    if !attempt.terminal && task.receivedUptime == receipt.receivedUptime { stopAttempt?.terminal = true }
                    return
                }
            }
            retireStopAttempt()
        }
        guard StudioPrintControlRules.gate(.stop, control) == .confirm else { retireStop(); return }
        if stopBinding?.fingerprint != task.fingerprint || stopBinding?.state != task.state { bindStop(task) }
    }

    func stopConfirmedPrint(_ fields: [String: Any], expected: StopTarget, timeout: TimeInterval = 10) async throws -> [String: Any] {
        guard fields["command"] as? String == "stop", currentStopTarget == expected else {
            throw StudioProblem.message("The print changed. Nothing was sent.")
        }
        do {
            let reply = try await sendControlCommand(fields, timeout: timeout, expectedSession: expected.session, expectedStop: expected)
            guard let attempt = stopAttempt, attempt.target == expected, let task = stopTracker.task,
                  attempt.permit.publishedAt != nil, uptime() - attempt.permit.requested.receivedUptime < timeout,
                  (reply["result"] as? String)?.lowercased() == "success",
                  reply["job_id"].map({ PrinterJSON($0).integerTokenText == (task.jobID ?? "0") }) ?? true,
                  reply["task_id"].map({ PrinterJSON($0).integerTokenText == (task.taskID ?? "0") }) ?? true else {
                throw StudioFilamentCommandError.unconfirmed
            }
            stopAttempt?.answered = true
            return reply
        } catch {
            if stopAttempt?.target == expected { retireStop() }
            throw error
        }
    }

    /// Neither retained UI values nor a delta with just a repeated error can
    /// authorize a response. Require the full, same-message error and task.
    private func observePhoneAlert(report: StudioPrinterJobReport?, raw: [String: PrinterJSON],
                                   snapshot: StudioPrinterSnapshot, received: TransportReceipt) {
        guard let task = taskTracker.task, let jobID = task.jobID,
              ["RUNNING", "PAUSE", "PREPARE"].contains(task.state), snapshot.state == task.state,
              ["O1C", "O1C2", "O1C2-V2"].contains(snapshot.printerModel ?? ""),
              snapshot.productName == nil || snapshot.productName == "Bambu Lab H2C",
              endpoint?.serial.uppercased().hasPrefix(StudioHMSDictionary.deviceType) == true else {
            phoneAlert = nil; return
        }
        if report?.messageKind == .full, report?[.jobID] == jobID,
           report?[.gcodeFile] == task.filename, report?[.state] == task.state,
           let code = raw["print_error"]?.integer, let attempted = attemptedWarnings[task.printerSerialSHA256],
           code == 0 || (StudioPrinterErrorCode.isActive(code) && (code != attempted.code || jobID != attempted.job)) {
            attemptedWarnings[task.printerSerialSHA256] = nil
        }
        guard let error = snapshot.printError, StudioPrinterErrorCode.isActive(error) else {
            phoneAlert = nil; return
        }
        let same = phoneAlert.map { $0.binding.task == task.fingerprint && $0.binding.error == error
            && $0.state == task.state && $0.jobAttribute == snapshot.jobAttribute && $0.hms == snapshot.hms } == true
        if !same { phoneAlert = nil }
        guard report?.messageKind == .full else { return }
        guard raw["print_error"]?.integer == error, report?[.jobID] == jobID,
              report?[.gcodeFile] == task.filename, report?[.state] == task.state else {
            phoneAlert = nil; return
        }
        let attempted = attemptedWarnings[task.printerSerialSHA256]?.occurrence
        if let attempted, lastPhoneAlertAttempt != attempted { lastPhoneAlertAttempt = attempted }
        let binding = StudioPhoneAlertBinding(session: generation, task: task.fingerprint, jobID: jobID,
                                              error: error, occurrence: attempted ?? phoneAlert?.binding.occurrence ?? UUID())
        phoneAlert = .init(binding: binding, receivedUptime: received.receivedUptime,
                           state: task.state, jobAttribute: snapshot.jobAttribute, hms: snapshot.hms)
    }

    var currentPhoneAlert: StudioPhoneAlertEvidence? {
        guard canSendControlCommands, identityChangeBlock == nil, let phoneAlert,
              let task = currentTaskIdentity, phoneAlert.binding.session == generation,
              phoneAlert.binding.task == task.fingerprint, phoneAlert.state == task.state,
              newestReduced?.printError == phoneAlert.binding.error,
              newestReduced?.productName == nil || newestReduced?.productName == "Bambu Lab H2C",
              (0..<15).contains(uptime() - phoneAlert.receivedUptime) else { return nil }
        return phoneAlert
    }

    var phoneAlertResponses: [StudioPhoneAlertResponse] {
        // A version reply can invalidate the catalog without changing the job or
        // warning. Recheck the latest identity here, including at command dispatch.
        guard let evidence = currentPhoneAlert, let snapshot = newestReduced,
              let model = StudioPrinterErrorPresentation(printError: evidence.binding.error,
                  dictionary: alertDictionary(forCurrentReport: snapshot)), model.canRespond else { return [] }
        return StudioPhoneAlertResponse.supported(by: model, snapshot: snapshot)
    }

    private func verifyPhoneAlert(_ authorization: StudioPhoneAlertAuthorization) throws {
        guard !Task.isCancelled, authorization.isSelected(), let current = currentPhoneAlert,
              current.binding == authorization.binding, current.receivedUptime > authorization.after,
              phoneAlertResponses.contains(authorization.response),
              lastPhoneAlertAttempt != current.binding.occurrence else {
            throw StudioProblem.message("The printer, print, or warning changed. No response was sent.")
        }
    }

    func respondToPhoneAlert(_ response: StudioPhoneAlertResponse, for binding: StudioPhoneAlertBinding,
                             isSelected: @escaping @MainActor () -> Bool) async throws {
        let boundary = uptime()
        let approval = StudioPhoneAlertAuthorization(binding: binding, response: response,
                                                      after: boundary, isSelected: isSelected)
        guard isSelected(), currentPhoneAlert?.binding == binding,
              phoneAlertResponses.contains(response), lastPhoneAlertAttempt != binding.occurrence else {
            throw StudioProblem.message("This warning can no longer be answered here.")
        }
        refreshInventoryForSync()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while let current = currentPhoneAlert, current.binding == binding, isSelected(),
              current.receivedUptime <= boundary, !Task.isCancelled, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try verifyPhoneAlert(approval)
        let fields = response == .resume ? StudioPrinterErrorCommand.hmsResume(printError: binding.error, jobID: binding.jobID)
            : StudioPrinterErrorCommand.hmsStop(printError: binding.error, jobID: binding.jobID)
        let reply = try await sendControlCommand(fields, expectedSession: binding.session, expectedAlert: approval)
        guard generation == binding.session, isSelected(), response.acknowledges(reply, binding: binding) else {
            throw StudioProblem.message("The response was not confirmed. Check the printer’s screen.")
        }
    }

    /// Reads the printer's flow-dynamics table (read-only query).
    func refreshFlowProfiles() async throws {
        let version = currentSnapshot?.caliVersion
        let reply = try await sendFilamentCommand(StudioFilamentCommand.fetchFlowProfiles(), timeout: 15)
        guard let profiles = StudioFlowProfile.parse(reply: reply) else { throw StudioFilamentCommandError.refused("The printer could not return its flow dynamics history.") }
        if flowProfiles != profiles { flowProfiles = profiles }
        if flowProfilesVersion != version { flowProfilesVersion = version }
    }

    private func finishCommand(_ sequence: String, _ result: Result<StudioPrinterReportPipeline.CommandReply, Error>) {
        commandNames.removeValue(forKey: sequence)
        guard let waiter = commandWaiters.removeValue(forKey: sequence) else { return }
        waiter.resume(with: result)
    }

    /// A reply to one of our commands, consumed before status parsing. The
    /// reply's shape was read off the main actor; the match happens here.
    private func consumeCommandReply(_ reply: StudioPrinterReportPipeline.CommandReply?, receipt: TransportReceipt) -> Bool {
        // The reply must answer the command we sent under that ID.
        guard !commandWaiters.isEmpty, let reply, let sequence = reply.sequence,
              commandWaiters[sequence] != nil, commandNames[sequence] == reply.route else { return false }
        if let permit = stopAttempt?.permit, permit.sequence == sequence {
            // Even the right sequence cannot answer an unpublished Stop.
            // Ignore stale replies and keep waiting for a real answer.
            guard let sent = permit.publishedAt, receipt.arrived(after: sent),
                  receipt.receivedUptime <= uptime(), receipt.receivedAt <= date(),
                  receipt.receivedUptime - permit.requested.receivedUptime < permit.timeout else { return true }
        }
        finishCommand(sequence, .success(reply))
        return true
    }

    /// The original reply parse, kept for messages over the parse bounds.
    private static func unboundedObject(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Commands that start a job, heat, feed or move hardware.
    static func startsOrMoves(envelope: String, _ fields: [String: Any]) -> Bool {
        guard envelope == "print", let command = fields["command"] as? String else { return false }
        if command == "ams_filament_drying" { return (fields["mode"] as? Int ?? 0) != 0 }
        return ["project_file", "calibration", "extrusion_cali", "flowrate_cali", "ams_change_filament", "ams_get_rfid", "xyz_ctrl", "back_to_center",
                "gcode_line", "set_extrusion_length", "set_nozzle_temp", "set_bed_temp", "set_ctt",
                "nozzle_holder_ctrl", "holder_nozzle_refresh", "select_extruder", "resume", "ams_control",
                "print_speed", "set_fan", "set_airduct", "ignore", "idle_ignore"].contains(command)
    }

    private func failPendingCommands() {
        let waiters = commandWaiters; commandWaiters.removeAll(); commandNames.removeAll()
        waiters.values.forEach { $0.resume(throwing: StudioLANCommandError.notConnected) }
    }

    /// Existing read-only query. Never reconnects or enables an actuator.
    func refreshInventoryForSync(completion: (@Sendable (StudioStatusRequestLimiter.Decision?) -> Void)? = nil) {
        guard acceptedSubscription, phase == .connected || phase == .stale, let transport else { completion?(nil); return }
        if let completion { transport.requestFullStatus(completion: completion) }
        else { transport.requestFullStatus() }
    }

    /// Narrow exception for a read, never a substitute for projectPrinterModel
    /// or command admission. The model must come from this very subscription.
    var directPrintReadSession: UUID? {
        // A quiet but still authenticated subscription can answer a foreground
        // read. It cannot grant command admission or resume a background send.
        let quiet = phase == .stale && !sceneIsBackgrounded && !foregroundAuthorityBlocked
        guard mayReadPrintReviewInventory || quiet, acceptedSubscription, !connectionUsesRemoteAccess,
              transport != nil, activeAccessCode != nil,
              let binding = currentH2CBinding, let inventory = observedPrinterSyncInventory, inventory.binding == binding,
              let code = inventory.modelCode, ["C12", "N7"].contains(code),
              let snapshot = currentSnapshot,
              !StudioPrinterIdentityPolicy.hasConflictingProduct(model: code, product: snapshot.productName),
              modelHistory.state(for: binding.deviceKey) == .clear,
              snapshot.printerModel == code || (snapshot.printerModel == nil && inventory.usesVersionIdentity) else { return nil }
        return generation
    }

    func requestDirectPrintStatus(_ read: StudioStatusRequestLimiter.PrintRead, session: UUID) -> StudioStatusRequestLimiter.Decision? {
        guard session == directPrintReadSession, let endpoint, let transport,
              read == .review ? !sceneIsBackgrounded : existingLocalPrintSession() == session else { return nil }
        return transport.requestPrintStatus(read, serial: endpoint.serial)
    }

    /// Check what the full report itself contained, independently of later
    /// deltas. Identical re-reports are harmless. The sheet also checks the
    /// current selection against the original reviewed plate before sending.
    func hasFullDirectPrintReview(useAMS: Bool, feeds: [StudioFeedReview.Feed]) -> Bool {
        guard let receipt = printFullReceipt, let full = directFullInventory,
              let live = observedPrinterSyncInventory, live.binding == currentH2CBinding,
              full.binding == live.binding, full.modelCode == live.modelCode else { return false }
        let stamp = StudioH2CObservationReceipt(receivedAt: receipt.receivedAt, receivedUptime: receipt.receivedUptime)
        guard full.nozzleReceipt == stamp,
              full.legacyNozzle?.value != nil || (full.modernNozzles?.value != nil && full.extruders?.receipt == stamp),
              full.legacyNozzle?.value == live.legacyNozzle?.value,
              full.modernNozzles?.value == live.modernNozzles?.value,
              full.modernNozzles == nil || full.extruders?.value == live.extruders?.value else { return false }
        if !useAMS {
            guard let holder = verifiedExternalHolder else { return false }
            return full.currentExternalHolder(now: stamp) == holder
        }
        guard full.ams?.receipt == stamp, let units = full.ams?.value, let current = live.ams?.value,
              let physical = feeds.first?.physical, feeds.allSatisfy({ $0.physical == physical }) else { return false }
        // A legacy C12 may omit info. An explicit unbound value (0xE) also
        // decodes to nil, but never qualifies for the single-tool fallback.
        func validBinding(_ unit: StudioPrinterSyncObservedInventory.Unit) -> Bool {
            !unit.present || unit.binding == physical ||
                (full.modelCode == "C12" && !unit.explicitInfo && unit.binding == nil)
        }
        guard units.allSatisfy(validBinding), current.allSatisfy(validBinding) else { return false }
        return feeds.allSatisfy { feed in
            guard let unit = units.first(where: { $0.id == feed.ams_id && $0.present }),
                  let other = current.first(where: { $0.id == unit.id && $0.present }),
                  unit.explicitInfo == other.explicitInfo, unit.binding == other.binding, unit.type == other.type,
                  let tray = unit.trays.first(where: { $0.id == feed.slot_id && $0.present }),
                  !tray.material.isEmpty, tray.material == feed.material, let color = tray.color,
                  StudioPrinterSync.normalizedColor(color) == feed.color else { return false }
            return other.trays.contains(tray)
        }
    }

    /// Read-only recovery after a control response. A delayed response from an
    /// older connection cannot request status from a newly selected printer.
    func refreshTaskStatus(after task: StudioPrinterTaskIdentity) {
        guard acceptedSubscription, phase == .connected || phase == .stale,
              let endpoint, task.transportSessionID == generation,
              task.printerSerialSHA256 == serialSHA256(endpoint.serial) else { return }
        transport?.requestFullStatus()
    }

    /// Reset connection: forgets the printer and its saved access code.
    func forgetForReset() throws {
        for _ in 0..<2 where endpoint != nil { forget() }
        guard endpoint == nil else { throw StudioSetupError.saveFailed }
    }
    /// Reset connection removed everything a paused setup had half-written.
    func setupRecoveryWasReset() {
        if setupRecoveryRequired { setupRecoveryRequired = false }
        if setupRecoveryNeedsSupport { setupRecoveryNeedsSupport = false }
        if phase == .failed { setPhase(.disconnected) }
        setMessage(nil)
    }
    func quarantineIncompleteSetup(unreadable: Bool = false) {
        invalidateTransport(); setupRecoveryRequired = true; setupRecoveryNeedsSupport = unreadable
        resumeRequested = false; activeAccessCode = nil; acceptedSubscription = false
        establishedMonitoring = false; connectedSince = nil
        setPhase(.failed); setMessage(setupRecoveryError.localizedDescription)
    }
    func suspendForSetupRouteChange() -> UUID? {
        savedCredentialRecovery = nil
        let active = resumeRequested && !setupRecoveryRequired
        enteredBackground()
        return active ? generation : nil
    }
    func resumeSetupRouteChange(generation expected: UUID) {
        guard generation == expected, resumeRequested, !setupRecoveryRequired else { return }
        _ = reconnectSavedConnection(recordUsage: nil)
    }

    @discardableResult
    /// Prepares local persistence only. The setup coordinator publishes both
    /// stores together after every write succeeds; authentication is separate.
    func prepareSetup(_ selected: StudioPrinterEndpoint, code: String) throws -> StudioPreparedSetupChange {
        guard !isBusy, canYieldAutomaticRoute, endpoint == nil || endpoint?.serial == selected.serial else {
            throw StudioSetupError.busy
        }
        try StudioLANConnection.validate(host: selected.host, serial: selected.serial, accessCode: code)
        let oldEndpoint = try endpoints.read()
        let oldPreference = try oldEndpoint.map { try endpoints.automaticReconnectPreference(serial: $0.serial) }
        let oldCode = try credentials.read(serial: selected.serial)
        let oldRecoveryEndpoint = try credentials.savedEndpoint(serial: selected.serial)
        let keepLocalSession = !setupRecoveryRequired && !connectionUsesRemoteAccess && statusIsFresh &&
            endpoint?.serial == selected.serial && endpoint?.host == selected.host && activeAccessCode == code
        return .init(write: { [self] in
            try credentials.save(code, serial: selected.serial)
            try credentials.saveEndpoint(selected, serial: selected.serial)
            try endpoints.saveSetup(selected, reconnect: true)
        }, restore: { [self] in
            try StudioSetupTransaction.restoreAll([
                { if let oldCode {
                      try self.credentials.save(oldCode, serial: selected.serial)
                      try self.credentials.saveEndpoint(oldRecoveryEndpoint, serial: selected.serial)
                  } else { try self.credentials.remove(serial: selected.serial) } },
                { if let oldEndpoint { try self.endpoints.saveSetup(oldEndpoint, reconnect: oldPreference ?? nil) }
                  else { try self.endpoints.remove() } }
            ])
        }, publish: { [self] in
            setupRecoveryRequired = false; setupRecoveryNeedsSupport = false
            if endpoint != selected { endpoint = selected }
            savedSerial = selected.serial
            if !savedAccessCodeAvailable { savedAccessCodeAvailable = true }
            if keepLocalSession {
                rememberCode = true
                return
            }
            invalidateTransport(); setPhase(.disconnected)
            activeAccessCode = nil; resumeRequested = false; attemptedSavedConnection = false
            clearSnapshot(); lastStatusDate = nil; establishedMonitoring = false
        })
    }

    func connect(name: String, host: String, serial: String, accessCode: String, remember: Bool,
                 usage: StudioReconnectUsage? = nil) -> Bool {
        guard !setupRecoveryRequired else {
            usage?.finish(.printer, fresh: false)
            message = setupRecoveryError.localizedDescription; return false
        }
        let serial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let code: String
            if !accessCode.isEmpty { code = accessCode }
            else if endpoint?.serial == serial, let activeAccessCode { code = activeAccessCode }
            else if let stored = try credentials.read(serial: serial) { code = stored }
            else { throw StudioPrinterKeychain.CredentialError.unavailable }
            try StudioLANConnection.validate(host: host, serial: serial, accessCode: code)
            let selected = StudioPrinterEndpoint(name: String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)),
                                                 host: host, serial: serial)
            // An explicit retry for the same endpoint keeps presentation only.
            // The authoritative snapshot still clears in start().
            let last: RetainedDisplay?
            if endpoint == selected, let shown = displaySnapshot, let date = displayLastReportDate {
                last = RetainedDisplay(endpoint: selected, snapshot: shown, date: date)
            } else { last = nil }
            start(selected, accessCode: code, remember: remember, usage: usage)
            retainedDisplay = last
            attemptedSavedConnection = true
            return true
        } catch {
            usage?.finish(.printer, fresh: false)
            setMessage(error.localizedDescription)
            return false
        }
    }

    private func start(_ selected: StudioPrinterEndpoint, accessCode: String, remember: Bool, recovering: Bool = false,
                       credentialRecovery: SavedCredentialRecovery? = nil, usage: StudioReconnectUsage? = nil) {
        // On a confirmed loss, the previous non-local route gets a chance immediately
        // even if the new Wi-Fi happens to use the same subnet as the printer.
        let resumeRemote = fastPhoneRecoveryIsActive() && recovering && phase == .reconnecting && connectionUsesRemoteAccess
        invalidateTransport()
        reconnectUsage = usage
        if let recovery = credentialRecovery, recovery.endpoint == selected {
            savedCredentialRecovery = .init(endpoint: selected, generation: generation,
                route: recovery.route, rejectedLocalPeer: recovery.rejectedLocalPeer)
            nextConnectionRoute = recovery.route
            peerRejectionRequiresRemote = recovery.rejectedLocalPeer
        }
        advanceH2CSelection(from: endpoint, to: selected)
        if endpoint != selected { fleetDisconnect = nil; endpoint = selected }
        fleetConnectedReceipt = nil
        activeAccessCode = accessCode; rememberCode = remember; resumeRequested = true
        let savedCode = (try? credentials.read(serial: selected.serial)) != nil
        if savedAccessCodeAvailable != savedCode { savedAccessCodeAvailable = savedCode }
        localRouteReevaluationPending = false
        if !recovering {
            peerRejectionRequiresRemote = false
            nextConnectionRoute = .local
            clearSnapshot(); lastStatusDate = nil
            establishedMonitoring = false; reconnectAttempt = 0
            usedImmediatePhoneRepair = false; lastPhoneBackoffWake = nil
        }
        lastStatusUptime = nil; lastDisplayState = nil; connectedSince = nil
        subscribedUptime = nil; acceptedSubscription = false; setMessage(nil); setPhase(.connecting)
        persistenceWarning = nil
        let token = generation
        jobTrace?.bind(transportSessionID: token, printerSerialSHA256: serialSHA256(selected.serial),
            receivedAt: date(), receivedUptime: uptime())
        let client: any StudioLANTransport
        var races = false
        if let factory = makeAutomaticTransport {
            let candidate = factory(nextConnectionRoute)
            if peerRejectionRequiresRemote {
                // Never fall back onto the address whose unauthenticated peer
                // was just rejected when no saved remote route is available.
                guard nextConnectionRoute == .remote, let candidate, candidate.usesRemoteAccess else {
                    fail(StudioLANConnectionDeadline.certificateFailure); return
                }
                client = candidate
            } else {
                // Ordinary unavailability still uses the existing local backoff.
                client = candidate ?? (nextConnectionRoute == .remote ? factory(.local) : nil)
                    ?? StudioUnavailableAutomaticTransport()
                // A real home attempt may be raced by the paired Mac.
                races = routeRace != nil && nextConnectionRoute == .local && candidate != nil && !client.usesRemoteAccess
            }
        } else { client = makeTransport() }
        transport = client
        setUsesRemoteAccess(client.usesRemoteAccess)
        if races { race = RouteRace() }
        connect(client, to: selected, accessCode: accessCode, leg: races ? .local : nil, token: token)
        if races, let routeRace {
            // Away from home (the printer's subnet is on no interface) the Mac
            // starts at once; at home, after the home route's short head start.
            let delay = resumeRemote ? 0 : routeRace.remoteDelay(selected.host)
            if delay > 0 { routeRace.schedule(delay) { [weak self] in self?.startRaceRemote(token: token) } }
            else { startRaceRemote(token: token) }
        }
        startFreshnessTimer()
    }

    private func connect(_ client: any StudioLANTransport, to endpoint: StudioPrinterEndpoint, accessCode: String,
                         leg: StudioConnectionRoute?, token: UUID) {
        let captureReceipt = receiptClock, fence = stopFence
        // The transport delivers on one serial queue. Its reports are parsed
        // and reduced there, and the main actor applies the finished results
        // in that same order (FIFO, including SUBACK before reports).
        let pipeline = StudioPrinterReportPipeline { [weak self] items in
            defer { fence.applied(items.count) }
            self?.deliver(items, leg: leg, token: token)
        }
        client.connect(host: endpoint.host, serial: endpoint.serial, accessCode: accessCode) { event in
            // Record at the existing transport callback boundary, before decoding
            // and the main-queue hop. A busy UI must not make an older report look new.
            fence.received()
            pipeline.receive(event, receipt: captureReceipt())
        }
    }

    /// One main-queue hop's events from one connection, in arrival order.
    /// Every event passes the same checks as before, one at a time; only the
    /// display snapshot and the inventory signal publish once, at the end.
    private func deliver(_ items: [StudioPrinterReportPipeline.Item], leg: StudioConnectionRoute?, token: UUID) {
        reportBatchDepth += 1
        defer {
            reportBatchDepth -= 1
            if reportBatchDepth == 0 { publishBatch() }
        }
        for item in items {
            // A replaced session never accepts its old connection's events.
            guard generation == token else { return }
            deliver(item, leg: leg)
        }
    }

    private func publishBatch() {
        publishPendingSnapshot()
        if groupingInventoryChangePending {
            groupingInventoryChangePending = false
            groupingInventoryChanges.send(())
        }
    }

    private func publishPendingSnapshot() {
        guard let update = pendingSnapshot else { return }
        pendingSnapshot = nil
        snapshotControl = update.control
        snapshotFeatures = update.features
        snapshot = update.snapshot
    }

    private func clearSnapshot() {
        pendingSnapshot = nil; snapshotControl = nil; snapshotFeatures = nil; newestReduced = nil
        if snapshot != nil { snapshot = nil }
        retainedDisplay = nil
    }

    // An equal write to a @Published value still re-renders every observer of
    // the store. These write only real changes.
    private func setPhase(_ value: Phase) { if phase != value { phase = value } }
    private func setMessage(_ value: String?) { if message != value { message = value } }
    private func setUsesRemoteAccess(_ value: Bool) {
        if connectionUsesRemoteAccess != value { connectionUsesRemoteAccess = value }
    }

    /// The Mac leg of this session's race: at most once, never after a winner.
    private func startRaceRemote(token: UUID) {
        guard generation == token, race?.remoteState == .pending else { return }
        guard let factory = makeAutomaticTransport, let endpoint, let activeAccessCode,
              let remote = factory(.remote), remote.usesRemoteAccess else {
            // No saved Mac pairing: the home route continues alone.
            race?.remoteState = .ended
            finishLostRace(receipt: receiptClock())
            return
        }
        race?.remote = remote; race?.remoteState = .running
        connect(remote, to: endpoint, accessCode: activeAccessCode, leg: .remote, token: token)
    }

    private func deliver(_ item: StudioPrinterReportPipeline.Item, leg: StudioConnectionRoute?) {
        defer { refreshActiveRoute() }
        if let leg {
            if race != nil { raceEvent(item.event, receipt: item.receipt, leg: leg); return }
            // After the race only the winner speaks; the closed loser's late
            // callbacks (status, replies, failures) never reach this session.
            guard leg == wonLeg else { return }
        }
        // A decoded message keeps its bytes only when it exceeded the parse bounds.
        if case .message(let data) = item.event, let report = item.report {
            receiveReport(data, report, receipt: item.receipt)
        } else {
            receive(item.event, receipt: item.receipt)
        }
    }

    /// Before a leg wins nothing it reports is accepted: no status, command
    /// reply or persistence. A failure retires only that leg.
    private func raceEvent(_ event: StudioLANEvent, receipt: TransportReceipt, leg: StudioConnectionRoute) {
        guard let current = race, leg == .local ? current.localAlive : current.remoteState == .running else { return }
        switch event {
        case .connecting, .message, .delivery: return
        case .authenticating:
            // TLS verified the home printer's certificate: home wins at once.
            guard leg == .local else { return }
            settleRace(winner: .local)
            receive(event, receipt: receipt)
        case .subscribed:
            settleRace(winner: leg)
            receive(event, receipt: receipt)
        case .failed, .interrupted, .disconnected, .peerRejectedBeforeAuthentication:
            if leg == .local {
                race?.localAlive = false; race?.localFailure = event
                transport?.disconnect()
                if case .failed = event {
                    // Permission and trust failures stay terminal; they never
                    // fall through to the Mac.
                    race?.remote?.disconnect(); race?.remote = nil; race?.remoteState = .ended
                } else {
                    if case .peerRejectedBeforeAuthentication = event { peerRejectionRequiresRemote = true }
                    // Home is out: the Mac need not wait out the head start.
                    startRaceRemote(token: generation)
                }
            } else {
                race?.remoteCredentialUnavailable = (current.remote as? StudioRemoteAccessUnavailableTransport)?.credentialAccessUnavailable == true
                race?.remote?.disconnect(); race?.remote = nil
                race?.remoteState = .ended; race?.remoteFailure = event
            }
            finishLostRace(receipt: receipt)
        }
    }

    /// Closes the losing leg before the winner's first accepted event, so
    /// there is never a second live command transport.
    private func settleRace(winner leg: StudioConnectionRoute) {
        guard let current = race else { return }
        race = nil; wonLeg = leg
        if leg == .remote, let remote = current.remote {
            if current.localAlive { transport?.disconnect() }
            transport = remote; setUsesRemoteAccess(remote.usesRemoteAccess)
        } else {
            current.remote?.disconnect()
        }
    }

    /// Both legs are out: one outcome through the ordinary paths, with the
    /// same terminal rules as one route at a time.
    private func finishLostRace(receipt: TransportReceipt) {
        guard let current = race, !current.localAlive, current.remoteState == .ended else { return }
        race = nil; wonLeg = nil
        if current.remoteCredentialUnavailable, let remoteFailure = current.remoteFailure,
           case .failed(let reason) = remoteFailure {
            // A home trust/authentication failure still wins over a locked Mac pairing.
            if let localFailure = current.localFailure, case .failed = localFailure { }
            else { suspendForUnavailableSavedCredential(reason); return }
        }
        let outcome: StudioLANEvent
        if peerRejectionRequiresRemote {
            // The home peer was rejected: never back to that address. Without
            // a Mac, or after the Mac failed too, the connection stops.
            guard let remoteFailure = current.remoteFailure else {
                receive(.failed(StudioLANConnectionDeadline.certificateFailure), receipt: receipt); return
            }
            setUsesRemoteAccess(true)
            outcome = remoteFailure
        } else if let failure = current.localFailure, case .failed = failure {
            outcome = failure
        } else if let failure = current.remoteFailure, case .failed = failure {
            outcome = failure
        } else {
            // Unreachable both ways: the ordinary backoff, then another race.
            // The words come from the route the owner is most likely on.
            let home = endpoint.map { routeRace?.localRouteLikely($0.host) != false } ?? true
            outcome = (home ? current.localFailure ?? current.remoteFailure : current.remoteFailure ?? current.localFailure)
                ?? .interrupted("The printer could not be reached.")
        }
        receive(outcome, receipt: receipt)
    }

    /// The route the owner sees; nil until a route has subscribed.
    private func refreshActiveRoute() {
        var value: StudioActiveRoute?
        if acceptedSubscription, let transport, phase == .awaitingStatus || phase == .connected || phase == .stale {
            value = !transport.usesRemoteAccess ? .home : transport.directLinkReady ? .macDirect : .macRelay
        }
        if activeRoute != value { activeRoute = value }
    }

    private func startFreshnessTimer() {
        timer?.invalidate()
        let timer = Timer(fire: Date(timeIntervalSinceNow: 2), interval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkFreshness() }
        }
        self.timer = timer
        // Dragging an iPhone scroll view must not pause the connection check.
        RunLoop.main.add(timer, forMode: fastPhoneRecoveryIsActive() ? .common : .default)
    }

    private func receive(_ event: StudioLANEvent, receipt: TransportReceipt) {
        if acceptedSubscription, let endpoint {
            switch event {
            case .disconnected, .interrupted, .failed: fleetDisconnect = (endpoint, receipt.receivedUptime)
            default: break
            }
        }
        switch event {
        case .connecting: setPhase(.connecting)
        case .authenticating: setPhase(.authenticating)
        case .subscribed:
            peerRejectionRequiresRemote = false
            fleetDisconnect = nil; fleetConnectedReceipt = receipt.receivedUptime
            acceptedSubscription = true; subscribedUptime = uptime(); setPhase(.awaitingStatus)
            if fastPhoneRecoveryIsActive(), let endpoint { lastPhoneLocalLikelihood = routeRace?.localRouteLikely(endpoint.host) }
            bindObservedH2CInventory()
            if observedPrinterSyncInventory?.binding != currentH2CBinding {
                observedPrinterSyncInventory = currentH2CBinding.map { .init(binding: $0) }
            }
            _ = acceptH2CReceipt(receipt)
            persistAcceptedConnection()
        case .message(let data):
            // Reports arrive decoded through their connection's pipeline
            // (deliver). Without one, a message counts as unsubscribed traffic:
            // only a command reply can be taken from it.
            receiveReport(data, .unreduced(data), receipt: receipt)
        case .peerRejectedBeforeAuthentication:
            jobTrace?.retire(reason: .transportFailed, receivedAt: receipt.receivedAt, receivedUptime: receipt.receivedUptime)
            guard makeAutomaticTransport != nil, !connectionUsesRemoteAccess, phase == .connecting,
                  !acceptedSubscription, !peerRejectionRequiresRemote else {
                fail(StudioLANConnectionDeadline.certificateFailure); return
            }
            peerRejectionRequiresRemote = true
            reconnectAfterInterruption("The nearby address did not complete secure verification. Checking the saved Companion connection.")
        case .failed(let reason):
            jobTrace?.retire(reason: .transportFailed, receivedAt: receipt.receivedAt, receivedUptime: receipt.receivedUptime)
            if (transport as? StudioRemoteAccessUnavailableTransport)?.credentialAccessUnavailable == true {
                suspendForUnavailableSavedCredential(reason)
            } else { fail(reason) }
        case .interrupted(let reason):
            jobTrace?.retire(reason: .transportInterrupted, receivedAt: receipt.receivedAt, receivedUptime: receipt.receivedUptime)
            reconnectAfterInterruption(reason)
        case .disconnected:
            jobTrace?.retire(reason: .transportDisconnected, receivedAt: receipt.receivedAt, receivedUptime: receipt.receivedUptime)
            reconnectAfterInterruption("The printer connection ended.")
        case .delivery(let sequence, let acknowledged):
            // Only the wording of a missing reply changes; nothing is re-sent.
            if commandWaiters[sequence] != nil { commandDeliveries[sequence] = acknowledged }
        }
    }

    /// One printer message, already parsed and reduced off the main actor by
    /// its connection's pipeline. Every acceptance rule still runs here, one
    /// message at a time in arrival order, exactly as before: command reply
    /// matching, the SUBACK gate, receipt order, the session's inventory, job
    /// and task facts, trace, malformed-report recovery and freshness.
    private func receiveReport(_ data: Data, _ report: StudioPrinterReportPipeline.Report, receipt: TransportReceipt) {
        if acceptedSubscription {
            // A message over the parse bounds was not parsed off the main actor:
            // the reply check keeps its original unbounded parse (rare).
            let unbounded = report.exceedsBounds && !commandWaiters.isEmpty ? Self.unboundedObject(data) : nil
            if consumeCommandReply(unbounded.flatMap(StudioPrinterReportPipeline.commandReply) ?? report.reply, receipt: receipt) {
                // A get_version answer is also version metadata for the whole app.
                guard unbounded.map(StudioPrinterReportPipeline.isVersionReply) ?? report.isVersionReply else { return }
            }
        }
        // Assigning a @Published value re-renders every observer even when it
        // doesn't change; only clear it when it is set (once per report).
        if latestJobObservation != nil { latestJobObservation = nil }
        // The pipeline reduces exactly the messages after its connection's
        // SUBACK, which are the only ones accepted here.
        guard acceptedSubscription, let reduction = report.reduction else { return }
        groupingInventoryChangePending = true
        let h2cReceiptAccepted = acceptH2CReceipt(receipt)
        let result: StudioPrinterReportPipeline.Reduction
        do { result = try reduction.get() } catch {
            backgroundFullReceipt = nil
            invalidateObservedH2CEvidence()
            clearLoadedFilamentEvidence()
            taskTracker.reset(); phoneAlert = nil; retireStop()
            if skipObjectsObservation != nil { skipObjectsObservation = nil }
            jobTrace?.record(report: nil, marker: traceRejection(error),
                receivedAt: receipt.receivedAt, receivedUptime: receipt.receivedUptime)
            // Malformed reports never refresh last-known state or freshness.
            setMessage("A printer status update could not be read. Waiting for a complete update.")
            transport?.requestFullStatus()
            return
        }
        if !h2cReceiptAccepted { backgroundFullReceipt = nil; clearLoadedFilamentEvidence() }
        // Keep processing every report; only skip a no-op display publication.
        // Receipt freshness, task identity and command replies are independent.
        if let update = result.update {
            if result.acceptedStatusUpdate, result.h2cEvent?.report?.kind == .full, let endpoint {
                transport?.observeFullPrinterModel(update.snapshot.printerModel, serial: endpoint.serial, receivedUptime: receipt.receivedUptime)
            }
            if h2cReceiptAccepted && (result.acceptedStatusUpdate || report.isVersionReply) { observePrinterIdentity(update.snapshot) }
            newestReduced = update.snapshot
            // Feature code decodes fields held in equality-ignored reportTree.
            // A fan/speed/air-duct change, or a change to a feature field
            // (firmware upgrade, print options, camera, job identity), is
            // still a display change; unrelated raw fields (sequence_id) and
            // identical reports are not.
            let current = currentSnapshot
            if update.snapshot != current || (current != nil && (update.control != currentSnapshotControl
                                                                 || update.features != currentSnapshotFeatures)) {
                // A batch publishes its newest snapshot once, at its end. Only
                // readings (temperatures, progress, time) are skipped, though:
                // a pending change that this one differs from beyond them is a
                // transition (state, stage, error, hardware), and it is
                // published first, so observers that follow every published
                // snapshot (alerts, errors, hotend actions) still see it.
                if let pending = pendingSnapshot, pending.milestone != update.milestone { publishPendingSnapshot() }
                pendingSnapshot = update
                if reportBatchDepth == 0 { publishPendingSnapshot() }
            }
        }
        // Preserve accepted report order when a reply includes a full report.
        if report.isVersionReply { transport?.observeVersionReply(data) }
        if h2cReceiptAccepted, let event = result.h2cEvent {
            // This message's own snapshot: a display-equal report is not
            // published, but its job identity (task_id...) is still current.
            if let patch = result.activityStage, let snapshot = result.update?.snapshot {
                if activityStageSession != generation { activityStages = .init() }
                activityStages.observe(patch, snapshot: snapshot)
                activityStageSession = generation
            }
            consumeObservedH2CEvent(event, receipt: receipt)
            if h2cReceiptAccepted && result.acceptedStatusUpdate { observeLoadedFilament(report.tree ?? [:], patch: event.report, receipt: receipt) }
        }
        if h2cReceiptAccepted, result.h2cEvent?.report != nil || report.isVersionReply, let tree = report.tree {
            consumeObservedPrinterSyncData(tree, report: result.h2cEvent?.report, receipt: receipt)
            if result.acceptedStatusUpdate, result.h2cEvent?.report?.usableFull == true {
                printFullReceipt = receipt
                let code = observedPrinterSyncInventory?.modelCode
                directFullInventory = !connectionUsesRemoteAccess && (code == "C12" || code == "N7") ? observedPrinterSyncInventory : nil
            }
        }
        if let job = result.jobReport, let endpoint {
            // A temperature/inventory delta does not make an older
            // gcode_state new. Explicit invalid state retires it.
            if job.presentFields.contains(.state) {
                lastDisplayState = h2cReceiptAccepted
                    ? job[.state].map { (value: $0, uptime: receipt.receivedUptime, receivedAt: receipt.receivedAt) } : nil
            }
            latestJobObservation = .init(transportSessionID: generation,
                printerSerialSHA256: serialSHA256(endpoint.serial),
                receipt: receipt, report: job)
        }
        if h2cReceiptAccepted, let endpoint {
            taskTracker.consume(result.jobReport, session: generation,
                serialSHA256: serialSHA256(endpoint.serial), receivedAt: receipt.receivedAt,
                receivedUptime: receipt.receivedUptime)
        } else { taskTracker.reset() }
        if !h2cReceiptAccepted || taskTracker.task == nil { phoneAlert = nil }
        else if report.tree?["print"]?.object?["command"]?.text == "push_status", let update = result.update {
            observePhoneAlert(report: result.jobReport, raw: report.tree?["print"]?.object ?? [:],
                              snapshot: update.snapshot, received: receipt)
        }
        let skip = h2cReceiptAccepted
            ? StudioSkipObjectsContext.updated(skipObjectsObservation, root: report.tree ?? [:],
                                               task: taskTracker.task, receipt: receipt) : nil
        // Published only when it differs: an unchanged report re-renders no observer.
        if skip != skipObjectsObservation { skipObjectsObservation = skip }
        recordTrace(report: result.jobReport, receipt: receipt)
        if result.acceptedStatusUpdate && result.hasFullStatus {
            fleetConnectedReceipt = h2cReceiptAccepted ? receipt.receivedUptime : nil
            if h2cReceiptAccepted, sceneIsBackgrounded, result.h2cEvent?.report?.kind == .full,
               let boundary = backgroundBoundary, receipt.receivedUptime.isFinite,
               receipt.receivedUptime > boundary {
                backgroundFullReceipt = (generation, receipt.receivedUptime)
            }
            if h2cReceiptAccepted, foregroundAuthorityBlocked, !sceneIsBackgrounded,
               result.h2cEvent?.report?.kind == .full,
               let boundary = awaitingForegroundReportAfter,
               receipt.receivedUptime.isFinite, receipt.receivedUptime > boundary {
                foregroundAuthorityBlocked = false
                awaitingForegroundReportAfter = nil
                savedCredentialRecovery = nil
            }
            if let lastStatusUptime, uptime() - lastStatusUptime > 30 { connectedSince = nil }
            if connectedSince == nil { connectedSince = uptime() }
            establishedMonitoring = true
            lastStatusUptime = uptime(); lastStatusDate = date()
            staleStatusRecovery = nil
            setPhase(.connected)
            if reconnectUsage != nil, statusIsFresh, h2cReceiptAccepted, result.h2cEvent?.report?.kind == .full {
                finishReconnectUsage(fresh: true)
            }
            recordPhoneFreshStatus(receipt: receipt)
            setMessage(persistenceWarning)
        }
        if !h2cReceiptAccepted { retireStop() }
        else if let raw = report.tree?["print"]?.object, raw["command"]?.text == "push_status" {
            observeStop(result.jobReport, raw: raw, receipt: receipt)
        }
        if h2cReceiptAccepted, result.acceptedStatusUpdate, result.hasFullStatus, let snapshot = result.update?.snapshot {
            observeDryingStatusCheck(report.tree, snapshot: snapshot, receipt: receipt)
            observeDryingCommands(report.tree, snapshot: snapshot, receipt: receipt,
                                  isFull: result.h2cEvent?.report?.kind == .full)
        }
    }

    private func persistAcceptedConnection() {
        guard let endpoint, let activeAccessCode else { return }
        do {
            if rememberCode {
                try credentials.save(activeAccessCode, serial: endpoint.serial)
                try credentials.saveEndpoint(endpoint, serial: endpoint.serial)
            } else { try credentials.remove(serial: endpoint.serial) }
            if savedAccessCodeAvailable != rememberCode { savedAccessCodeAvailable = rememberCode }
            try endpoints.save(endpoint)
            try endpoints.setAutomaticReconnect(rememberCode, serial: endpoint.serial)
            let previousSerial = savedSerial
            savedSerial = endpoint.serial
            if let previousSerial, previousSerial != endpoint.serial { try credentials.remove(serial: previousSerial) }
        } catch {
            persistenceWarning = "Connected, but the access code wasn't saved. Keep it handy for next time."
            setMessage(persistenceWarning)
        }
    }

    func checkFreshness() {
        guard !setupRecoveryRequired else { return }
        if stopReadUntil != nil, !checkingStopIdentity { stopReadUntil = nil }
        if let attempt = stopAttempt, observedStoppedPrint == nil,
           uptime() - (attempt.permit.publishedAt ?? attempt.permit.requested).receivedUptime >= StudioPrintControlExpectation.waitLimit {
            retireStop()
        } else if stopBinding != nil, currentStopTarget == nil {
            retireStop()
            recheckStopIdentity()
        }
        expireLoadedFilamentEvidence(now: uptime())
        expireDryingCommands(now: uptime())
        if var check = dryingStatusCheck, check.pending, uptime() >= check.deadline {
            check.result = .noReply
            dryingStatusCheck = check
        }
        defer { refreshActiveRoute() }
        if localRouteReevaluationPending, connectionUsesRemoteAccess,
           phase == .connected || phase == .stale, resumeRequested,
           canYieldAutomaticRoute, automaticRouteChangeAllowed(),
           lastLocalRouteReevaluation.map({ uptime() - $0 >= 10 }) ?? true,
           let endpoint, let activeAccessCode {
            lastLocalRouteReevaluation = uptime()
            // Away from home (the printer's subnet is on no interface) a network
            // change cannot bring the home route back: keep the working Mac
            // session and look again in 10 s while the request stands.
            if routeRace?.localRouteLikely(endpoint.host) != false {
                nextConnectionRoute = .local
                start(endpoint, accessCode: activeAccessCode, remember: rememberCode, recovering: true)
                return
            }
        }
        if phase == .reconnecting, let reconnectAt, uptime() >= reconnectAt,
           resumeRequested, let endpoint, let activeAccessCode {
            start(endpoint, accessCode: activeAccessCode, remember: rememberCode, recovering: true)
            return
        }
        if fastPhoneRecoveryIsActive(), !sceneIsBackgrounded, phase == .connected, acceptedSubscription,
           let lastStatusUptime, uptime() - lastStatusUptime >= Self.phoneStatusSilence,
           lastQuietPhoneProbe.map({ uptime() - $0 >= Self.phoneProbeSpacing }) ?? true,
           canYieldAutomaticRoute, automaticRouteChangeAllowed() {
            // PING checks the existing MQTT socket. It requests no report and grants no fresh status.
            lastQuietPhoneProbe = uptime()
            transport?.probe()
        }
        if let lastStatusUptime, phase == .connected, uptime() - lastStatusUptime > 30 {
            phase = .stale; connectedSince = nil
        } else if phase == .awaitingStatus, let subscribedUptime, uptime() - subscribedUptime > 30 {
            reconnectAfterInterruption("Printer signed in but no current status arrived. Reconnecting…")
        }
        if phase == .stale { recoverStaleRemoteStatus() }
        if phase == .connected, let connectedSince, uptime() - connectedSince >= 60 {
            reconnectAttempt = 0
            usedImmediatePhoneRepair = false
        }
    }

    private func recoverStaleRemoteStatus() {
        guard !sceneIsBackgrounded, resumeRequested, acceptedSubscription, connectionUsesRemoteAccess,
              let transport else { return }
        switch staleStatusRecovery {
        case nil:
            let request = UUID()
            staleStatusRecovery = .requesting(request)
            // A valid MQTT keep-alive can outlast the printer's status feed.
            // Give the existing rate-limited read a chance before replacing the session.
            transport.requestFullStatus { [weak self] decision in
                Task { @MainActor [weak self] in
                    guard let self, case .requesting(let pending) = self.staleStatusRecovery,
                          pending == request else { return }
                    let delay: TimeInterval
                    if case .deferred(_, let wait) = decision { delay = wait }
                    else { delay = 0 }
                    self.staleStatusRecovery = .waitingForReport(until: self.uptime() + delay + 10)
                }
            }
        case .requesting:
            break
        case .waitingForReport(let deadline):
            guard uptime() >= deadline, canYieldAutomaticRoute, automaticRouteChangeAllowed() else { return }
            reconnectAfterInterruption("Printer signed in but no current status arrived. Reconnecting…")
        }
    }

    private func reconnectAfterInterruption(_ reason: String) {
        // Count the first failed user-initiated attempt, never automatic backoff.
        finishReconnectUsage(fresh: false)
        if peerRejectionRequiresRemote && connectionUsesRemoteAccess {
            fail(reason); return
        }
        guard resumeRequested, endpoint != nil, activeAccessCode != nil else {
            fail(reason + " Reconnect when the printer is available.")
            return
        }
        if makeAutomaticTransport != nil {
            // With happy eyeballs every ordinary attempt races both routes;
            // only a rejected home peer forces the Mac alone.
            nextConnectionRoute = peerRejectionRequiresRemote ? .remote
                : routeRace != nil ? .local : connectionUsesRemoteAccess ? .local : .remote
        }
        let phone = fastPhoneRecoveryIsActive() && routeRace != nil && !sceneIsBackgrounded
        let eligible = phone && acceptedSubscription && lastStatusUptime != nil && !usedImmediatePhoneRepair
        let delay: TimeInterval
        if eligible {
            if connectionUsesRemoteAccess, phoneStatusTiming == nil { beginPhoneStatusTiming(.remoteReconnect) }
            usedImmediatePhoneRepair = true
            delay = 0
        } else {
            let ordinary = Self.reconnectDelay(attempt: reconnectAttempt, sinceNetworkChange: lastNetworkChange.map { uptime() - $0 })
            delay = phone && usedImmediatePhoneRepair ? max(1, ordinary) : ordinary
            reconnectAttempt = min(reconnectAttempt + 1, Self.reconnectDelays.count - 1)
        }
        invalidateTransport()
        acceptedSubscription = false; connectedSince = nil
        setPhase(.reconnecting); setMessage(reason + " Reconnecting automatically…")
        reconnectAt = uptime() + delay
        if phone && delay == 0 {
            checkFreshness()
        } else {
            startFreshnessTimer()
            if phone, let routeRace {
                let token = generation
                routeRace.schedule(delay) { [weak self] in
                    guard let self, self.generation == token, self.phase == .reconnecting,
                          self.fastPhoneRecoveryIsActive(), !self.sceneIsBackgrounded else { return }
                    self.checkFreshness()
                }
            }
        }

    }

    private func suspendForUnavailableSavedCredential(_ reason: String) {
        let pending = savedCredentialRecovery
        let continuing = pending?.endpoint == endpoint && pending?.generation == generation
        guard (sceneIsBackgrounded || continuing), resumeRequested, let endpoint, activeAccessCode != nil else {
            fail(reason); return
        }
        let rejectedLocalPeer = pending?.rejectedLocalPeer ?? peerRejectionRequiresRemote
        invalidateTransport()
        savedCredentialRecovery = .init(endpoint: endpoint, generation: generation,
            route: .remote, rejectedLocalPeer: rejectedLocalPeer)
        acceptedSubscription = false; establishedMonitoring = false; connectedSince = nil
        setPhase(.suspended); setMessage(reason)
        // No timer/polling. Only foreground/availability callbacks can retry this
        // retained user intent, and neither callback supplies status authority.
    }

    private func retrySavedCredentialRecoveryIfCurrent() {
        guard let pending = savedCredentialRecovery else { return }
        guard pending.endpoint == endpoint, pending.generation == generation,
              resumeRequested, let endpoint, let activeAccessCode else {
            savedCredentialRecovery = nil; return
        }
        guard !sceneIsBackgrounded, phase == .suspended else { return }
        start(endpoint, accessCode: activeAccessCode, remember: rememberCode,
              recovering: true, credentialRecovery: pending)
    }

    private func fail(_ reason: String) {
        finishReconnectUsage(fresh: false)
        invalidateTransport(); setPhase(.failed); setMessage(reason)
        peerRejectionRequiresRemote = false
        resumeRequested = false; activeAccessCode = nil; acceptedSubscription = false
        establishedMonitoring = false; connectedSince = nil
    }

    func disconnect() {
        fleetDisconnect = nil; fleetConnectedReceipt = nil
        attemptedSavedConnection = true
        invalidateTransport(); setPhase(.disconnected); resumeRequested = false; activeAccessCode = nil
        localRouteReevaluationPending = false; nextConnectionRoute = .local
        acceptedSubscription = false; setMessage(nil)
        establishedMonitoring = false; connectedSince = nil
        if let savedSerial {
            do { try endpoints.setAutomaticReconnect(false, serial: savedSerial) }
            catch { setMessage("Disconnected, but this choice could not be saved. Check available storage before closing the app.") }
        }
    }

    func enteredBackground() {
        guard hasSession, phase != .suspended else { return }
        invalidateTransport(); setPhase(.suspended); acceptedSubscription = false
    }

    /// UIKit lifecycle notification, not a command/identity readiness event.
    func protectedDataDidBecomeAvailable() { retrySavedCredentialRecoveryIfCurrent() }

    func enteredForeground() {
        guard !setupRecoveryRequired else { return }
        if sceneIsBackgrounded {
            sceneIsBackgrounded = false
            backgroundBoundary = nil; backgroundFullReceipt = nil
            awaitingForegroundReportAfter = uptime()
            if acceptedSubscription, phase == .connected || phase == .stale, let transport {
                transport.requestFullStatus()
            }
        }
        requestLocalRouteReevaluation()
        if savedCredentialRecovery != nil {
            retrySavedCredentialRecoveryIfCurrent()
            return
        }
        if phase == .suspended, resumeRequested, let endpoint, let activeAccessCode {
            let last: RetainedDisplay?
            if let snapshot, let date = lastStatusDate {
                last = RetainedDisplay(endpoint: endpoint, snapshot: snapshot, date: date)
            } else if retainedDisplay?.endpoint == endpoint {
                last = retainedDisplay
            } else { last = nil }
            start(endpoint, accessCode: activeAccessCode, remember: rememberCode)
            retainedDisplay = last
            return
        }
        guard phase == .disconnected, !attemptedSavedConnection, let endpoint else { return }
        do {
            guard try endpoints.automaticReconnectPreference(serial: endpoint.serial) != false,
                  let code = try credentials.read(serial: endpoint.serial) else { return }
            try StudioLANConnection.validate(host: endpoint.host, serial: endpoint.serial, accessCode: code)
            attemptedSavedConnection = true
            start(endpoint, accessCode: code, remember: true)
        } catch { setMessage("Can't read the saved connection. Unlock the " + StudioDeviceWord.name + " and try again.") }
    }

    func forget() {
        guard let endpoint else { return }
        disconnect()
        do {
            try credentials.remove(serial: endpoint.serial)
            if savedSerial == endpoint.serial { try endpoints.remove(); savedSerial = nil }
            let restored = try endpoints.read()
            advanceH2CSelection(from: self.endpoint, to: restored)
            if self.endpoint != restored { self.endpoint = restored }
            clearSnapshot(); lastStatusDate = nil
            let savedCode = self.endpoint.flatMap { try? credentials.read(serial: $0.serial) } != nil
            if savedAccessCodeAvailable != savedCode { savedAccessCodeAvailable = savedCode }
        } catch { setMessage("The saved printer could not be removed. Unlock the " + StudioDeviceWord.name + " and try again.") }
    }

    private func recordTrace(report: StudioPrinterJobReport?, receipt: TransportReceipt) {
        guard let jobTrace else { return }
        guard let report else {
            jobTrace.record(report: nil, marker: .nonJob,
                receivedAt: receipt.receivedAt, receivedUptime: receipt.receivedUptime)
            return
        }
        typealias Field = StudioPrinterJobTrace.Field
        let present = Set(report.presentFields.compactMap { Field(rawValue: $0.rawValue) })
        let invalid = Set(report.presentFields.filter { report.values[$0] == nil }.compactMap { Field(rawValue: $0.rawValue) })
        let hashes = Dictionary(uniqueKeysWithValues: report.values.compactMap { field, value -> (Field, String)? in
            guard field != .state, let key = Field(rawValue: field.rawValue) else { return nil }
            return (key, serialSHA256(value))
        })
        let state = report[.state].flatMap { StudioPrinterJobTrace.State(rawValue: $0) }
        jobTrace.record(report: .init(messageKind: report.messageKind == .full ? .full : .delta,
            presentFields: present, invalidFields: invalid, identitySHA256: hashes, state: state),
            marker: nil, receivedAt: receipt.receivedAt, receivedUptime: receipt.receivedUptime)
    }

    private func traceRejection(_ error: Error) -> StudioPrinterJobTrace.Marker {
        switch error as? StudioPrinterTelemetryError {
        case .missingFullStatus: return .missingFullStatus
        case .unsupportedStatusMessage: return .unsupportedStatus
        case .messageTooLarge: return .messageTooLarge
        case .tooDeep: return .tooDeep
        case .invalidEnvelope: return .invalidEnvelope
        case .malformedJSON: return .malformed
        default: return .malformed
        }
    }

    /// The serial's hash, computed once per serial (several reads per report).
    private var serialHash: (serial: String, hash: String)?
    private func serialSHA256(_ serial: String) -> String {
        if let serialHash, serialHash.serial == serial { return serialHash.hash }
        let hash = SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02x", $0) }.joined()
        serialHash = (serial, hash)
        return hash
    }

    private var currentH2CBinding: StudioH2CObservationBinding? {
        guard h2cGenerationsAvailable, acceptedSubscription, let endpoint else { return nil }
        return .init(deviceKey: serialSHA256(endpoint.serial), transportSessionID: generation,
                     selectionGeneration: h2cSelectionGeneration, connectionGeneration: h2cConnectionGeneration)
    }

    private func advanceH2CSelection(from previous: StudioPrinterEndpoint?, to next: StudioPrinterEndpoint?) {
        guard previous?.serial != next?.serial || previous?.host != next?.host ||
              (h2cSelectionGeneration == 0 && next != nil) else { return }
        guard h2cSelectionGeneration < UInt64.max else {
            h2cGenerationsAvailable = false; observedH2CInventory = nil; return
        }
        h2cSelectionGeneration += 1
    }

    private func bindObservedH2CInventory() {
        guard let binding = currentH2CBinding else { observedH2CInventory = nil; return }
        if var inventory = observedH2CInventory {
            do { try inventory.reset(to: binding); observedH2CInventory = inventory }
            catch { h2cGenerationsAvailable = false; observedH2CInventory = nil }
        } else { observedH2CInventory = .init(binding: binding) }
        // A duplicate SUBACK does not erase the transport receipt watermark.
    }

    /// Receipt ordering only. Accepting a timestamp never renews any domain.
    private func acceptH2CReceipt(_ receipt: TransportReceipt) -> Bool {
        guard let binding = currentH2CBinding, observedH2CInventory?.binding == binding else { return false }
        guard receipt.receivedUptime.isFinite, receipt.receivedUptime >= 0,
              receipt.receivedAt.timeIntervalSince1970.isFinite else {
            invalidateObservedH2CEvidence(); return false
        }
        if let previous = h2cReceiptHighWater,
           receipt.receivedUptime < previous.receivedUptime || receipt.receivedAt < previous.receivedAt {
            invalidateObservedH2CEvidence(); return false
        }
        h2cReceiptHighWater = receipt
        return true
    }

    private func consumeObservedH2CEvent(_ event: StudioH2CTelemetryEvent, receipt: TransportReceipt) {
        guard let binding = currentH2CBinding, var inventory = observedH2CInventory,
              inventory.binding == binding else { observedH2CInventory = nil; return }
        do {
            try inventory.consume(event, receipt: .init(receivedAt: receipt.receivedAt,
                                                       receivedUptime: receipt.receivedUptime), binding: binding)
            observedH2CInventory = inventory
        } catch {
            // Adapter rejection is local. It must not enter telemetry recovery,
            // emit a trace marker, alter job facts, or send a status request.
            invalidateObservedH2CEvidence()
        }
    }

    private func consumeObservedPrinterSyncData(_ root: [String: PrinterJSON], report: StudioH2CReportPatch?, receipt: TransportReceipt) {
        guard let binding = currentH2CBinding else { observedPrinterSyncInventory = nil; return }
        if observedPrinterSyncInventory?.binding != binding { observedPrinterSyncInventory = .init(binding: binding) }
        do {
            try observedPrinterSyncInventory?.consume(root: root, report: report,
                receipt: .init(receivedAt: receipt.receivedAt, receivedUptime: receipt.receivedUptime), binding: binding)
        } catch {
            // Adapter failure is local: no status request, retry, trace marker or physical command.
            try? observedPrinterSyncInventory?.invalidate()
        }
    }

    private func invalidateObservedH2CEvidence() {
        directFullInventory = nil
        if observedPrinterSyncInventory?.binding == currentH2CBinding { try? observedPrinterSyncInventory?.invalidate() }
        else { observedPrinterSyncInventory = currentH2CBinding.map { .init(binding: $0) } }
        guard let binding = currentH2CBinding, var inventory = observedH2CInventory,
              inventory.binding == binding else { observedH2CInventory = nil; return }
        do {
            // Preserve generations within this session so a later complete
            // report cannot restore a previously reviewed context by alias.
            try inventory.reset(to: binding)
            observedH2CInventory = inventory
        } catch { h2cGenerationsAvailable = false; observedH2CInventory = nil }
        // Keep the receipt watermark: a second rolled-back callback stays old.
    }

    private func invalidateTransport() {
        // Cancellation, backgrounding and replacement are not connection failures.
        retireStop()
        reconnectUsage = nil
        savedCredentialRecovery = nil
        revokeIdentityDeleteLeases()
        printerIdentity = .monitoring
        printFullReceipt = nil
        directFullInventory = nil
        backgroundFullReceipt = nil
        jobTrace?.retire(reason: .localInvalidation, receivedAt: date(), receivedUptime: uptime())
        latestJobObservation = nil
        taskTracker.reset()
        stopReceipt = nil
        stopFence = StudioStopPublicationFence()
        if stopReadUntil != nil { stopReadUntil = nil }
        if skipObjectsObservation != nil { skipObjectsObservation = nil }
        skipObjects.close()
        // All transport/selection/background paths already pass this seam.
        // Dropping the binding retires every mapping fact before UUID rotation.
        observedH2CInventory = nil; h2cReceiptHighWater = nil
        observedPrinterSyncInventory = nil
        clearLoadedFilamentEvidence()
        if !dryingAttempts.isEmpty { dryingAttempts = [:] }
        if dryingStatusCheck != nil { dryingStatusCheck = nil }
        if h2cConnectionGeneration < UInt64.max { h2cConnectionGeneration += 1 }
        else { h2cGenerationsAvailable = false }
        generation = UUID(); timer?.invalidate(); timer = nil
        staleStatusRecovery = nil; lastQuietPhoneProbe = nil
        // The flow-dynamics table belongs to this printer session.
        if !flowProfiles.isEmpty { flowProfiles = [] }
        if flowProfilesVersion != nil { flowProfilesVersion = nil }
        reconnectAt = nil
        // Both legs of an undecided race close with the session.
        race?.remote?.disconnect(); race = nil; wonLeg = nil
        if activeRoute != nil { activeRoute = nil }
        transport?.disconnect(); transport = nil
        failPendingCommands()
    }
}

/// Decodes one transport connection's printer messages where the transport
/// delivers them (its serial queue) and hands the finished results to the main
/// actor in arrival order. Each message is parsed once; its tree is shared by
/// the reducer, sync inventory and skip objects. At most one main-queue hop is
/// pending per connection (and one per network read, StudioLANReadGroup), so a
/// burst of reports, or reports that arrive while the main thread is busy,
/// costs one hop.
///
/// The store still makes every acceptance decision on the main actor, one
/// event at a time (generation, race leg, SUBACK, command replies, receipt
/// order, trace). This reducer sees exactly the messages its connection
/// delivered after its SUBACK, which are the only ones the store can accept
/// from it. The store may consume a command reply instead of reducing it, but
/// a reply never changes reducer state: only print.push_status and
/// info.get_version do, and push_status is no command route while the store
/// reduces a get_version answer after matching it, as before.
final class StudioPrinterReportPipeline: @unchecked Sendable {
    /// The reducer's result for one message.
    struct Reduction: Sendable {
        struct Update: Sendable {
            /// The reportTree fields feature code reads that neither snapshot
            /// equality nor the print-control view covers: firmware upgrade
            /// (and online version), print options, camera source, and job
            /// identity (activity stage, error dialog). Never the whole tree:
            /// its sequence_id changes with every message.
            static let featureFields = ["upgrade_state", "online", "xcam", "option", "auto_recovery", "sdcard",
                                        "mapping", "ipcam", "job_id", "task_id", "subtask_id", "project_id", "profile_id"]
            static func features(_ snapshot: StudioPrinterSnapshot) -> [PrinterJSON?] {
                featureFields.map { snapshot.reportTree[$0] }
            }

            let snapshot: StudioPrinterSnapshot
            /// Its print-control view and feature fields, computed here rather
            /// than on the main actor.
            let control: StudioPrintControlReport
            let features: [PrinterJSON?]
            /// Readings removed. Only compared inside a batch with more than one
            /// display change, so it is not kept with every queued report.
            var milestone: StudioPrinterSnapshot { snapshot.milestone }

            init(_ snapshot: StudioPrinterSnapshot) {
                self.snapshot = snapshot
                control = StudioPrintControlReport(snapshot)
                features = Self.features(snapshot)
            }
        }
        let update: Update?
        let acceptedStatusUpdate: Bool
        let hasFullStatus: Bool
        let jobReport: StudioPrinterJobReport?
        let activityStage: StudioPrinterActivity.StagePatch?
        let h2cEvent: StudioH2CTelemetryEvent?
    }
    /// A message with a command reply's shape; its waiter receives `payload`.
    struct CommandReply: @unchecked Sendable {
        let route: String
        let sequence: String?
        /// Immutable Foundation JSON, read only after the hop.
        let payload: [String: Any]
    }
    /// One message, parsed once.
    struct Report: Sendable {
        /// nil before this connection's SUBACK: the store ignores those messages.
        let reduction: Result<Reduction, Error>?
        /// The parsed envelope; nil when the message could not be parsed.
        let tree: [String: PrinterJSON]?
        let reply: CommandReply?
        let isVersionReply: Bool
        /// Over the size or nesting bound, so not parsed here.
        let exceedsBounds: Bool

        /// A message without a pipeline: parsed for a command reply only.
        static func unreduced(_ data: Data) -> Report {
            let object = try? StudioPrinterTelemetryReducer.parse(data).object
            return Report(reduction: nil, tree: nil, reply: object.flatMap(StudioPrinterReportPipeline.commandReply),
                          isVersionReply: object.map(StudioPrinterReportPipeline.isVersionReply) ?? false,
                          exceedsBounds: object == nil)
        }
    }
    struct Item: Sendable {
        let event: StudioLANEvent
        let receipt: StudioDeviceStore.TransportReceipt
        let report: Report?
    }

    private let decodeLock = NSLock(), queueLock = NSLock()
    private var reducer = StudioPrinterTelemetryReducer()
    private var subscribed = false
    private var pending: [Item] = []
    private var flushScheduled = false
    private let deliver: @MainActor @Sendable ([Item]) -> Void

    init(deliver: @escaping @MainActor @Sendable ([Item]) -> Void) { self.deliver = deliver }

    /// Call from the transport's delivery queue, in its order.
    func receive(_ event: StudioLANEvent, receipt: StudioDeviceStore.TransportReceipt) {
        decodeLock.lock(); defer { decodeLock.unlock() }
        var event = event, report: Report?
        switch event {
        case .subscribed: subscribed = true
        case .message(let data):
            let decoded = decode(data)
            report = decoded
            // Decoded: only a message over the parse bounds is read again (the
            // store's unbounded reply parse), so the others drop their bytes
            // while they wait for the main actor.
            if !decoded.exceedsBounds { event = .message(Data()) }
        default: break
        }
        // The main actor only ever takes this short lock, never the decode lock.
        queueLock.lock()
        pending.append(Item(event: event, receipt: receipt, report: report))
        let schedule = !flushScheduled
        flushScheduled = true
        queueLock.unlock()
        // Anything that arrives before the main actor runs the flush rides along.
        if schedule {
            StudioLANReadGroup.afterCurrentRead { [self] in DispatchQueue.main.async { self.flush() } }
        }
    }

    private func flush() {
        queueLock.lock()
        let items = pending
        pending = []; flushScheduled = false
        queueLock.unlock()
        MainActor.assumeIsolated { deliver(items) }
    }

    private func decode(_ data: Data) -> Report {
        let parsed = Result { try StudioPrinterTelemetryReducer.parse(data) }
        var reduction: Result<Reduction, Error>?
        if subscribed {
            reduction = Result {
                let snapshot = try reducer.consume(parsed: parsed.map { $0.tree })
                return Reduction(update: snapshot.map(Reduction.Update.init),
                    acceptedStatusUpdate: reducer.acceptedStatusUpdate, hasFullStatus: reducer.hasFullStatus,
                    jobReport: reducer.latestJobReport, activityStage: reducer.latestActivityStage,
                    h2cEvent: reducer.latestH2CEvent)
            }
        }
        let value = try? parsed.get()
        var exceedsBounds = false
        if case .failure(let error) = parsed, let error = error as? StudioPrinterTelemetryError {
            exceedsBounds = error == .messageTooLarge || error == .tooDeep
        }
        return Report(reduction: reduction, tree: value?.tree, reply: value.flatMap { Self.commandReply($0.object) },
                      isVersionReply: value.map { Self.isVersionReply($0.object) } ?? false, exceedsBounds: exceedsBounds)
    }

    /// The route, sequence ID and payload of a message shaped like a reply to
    /// an app command; nil for any other message.
    static func commandReply(_ object: [String: Any]) -> CommandReply? {
        guard object.count == 1, let envelope = object.keys.first, StudioMQTTCodec.appEnvelopes.contains(envelope),
              let payload = object[envelope] as? [String: Any],
              let command = payload["command"] as? String,
              StudioMQTTCodec.appCommandRoutes.contains(envelope + "." + command) else { return nil }
        let sequence: String? = (payload["sequence_id"] as? String) ?? (payload["sequence_id"] as? NSNumber)?.stringValue
        return CommandReply(route: envelope + "." + command, sequence: sequence, payload: payload)
    }

    static func isVersionReply(_ object: [String: Any]) -> Bool {
        (object["info"] as? [String: Any])?["command"] as? String == "get_version"
    }
}

enum StudioFilamentCommandError: LocalizedError, Equatable {
    case busy, unconfirmed, connectionLost, refused(String)
    /// QoS 1 only: the printer's broker acknowledged it, but no reply came.
    case receivedUnconfirmed
    /// QoS 1 only: the connection dropped before the broker acknowledged it.
    case notAcknowledged
    var errorDescription: String? {
        switch self {
        case .busy: return "Another command is still waiting for the printer. Try again when it finishes."
        case .connectionLost: return "The connection dropped after sending, so the printer may have it. Check the printer before trying again."
        case .unconfirmed: return "The printer didn't confirm this command. Check the printer before trying again."
        case .receivedUnconfirmed: return "The printer received the command but hasn't confirmed it. Check the printer before trying again."
        case .notAcknowledged:
            return "The connection dropped before the printer acknowledged the command. It may not have arrived. Check the printer before trying again."
        case .refused(let text): return text
        }
    }

    /// The printer's refusal in a reply, as Bambu Studio words it
    /// (DeviceManager.cpp: ams_change_filament errno/soft_temp; generic err_code/result).
    static func refusal(_ reply: [String: Any]) -> StudioFilamentCommandError? {
        let errno = (reply["errno"] as? NSNumber)?.intValue ?? 0
        let soft = (reply["soft_temp"] as? NSNumber)?.intValue
        if reply["command"] as? String == "ams_change_filament", errno != 0 {
            if errno == -2, let soft {
                return .refused("The chamber is too hot for this filament, which may soften it. Wait until the chamber is below \(soft) °C. You can open the front door or turn on fans to cool it.")
            }
            if errno == -4, let soft { return .refused("The AMS is too hot for this filament. Wait until the AMS is below \(soft) °C.") }
            if errno == -2 {
                return .refused("The chamber is above 45 °C. To avoid clogging, PLA, PETG and TPU can't be loaded now.")
            }
            return .refused("The printer refused the filament change (error \(errno)).")
        }
        let code = (reply["err_code"] as? NSNumber)?.intValue ?? 0
        if code != 0 { return .refused("The printer refused the command (" + StudioPrinterSnapshot.errorText(code) + ").") }
        if (reply["result"] as? String)?.lowercased() == "fail" {
            let reason = (reply["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return .refused("The printer refused the command" + (reason.map { ": " + $0 } ?? ".") )
        }
        return nil
    }
}

enum StudioPrinterIdentityPolicy {
    enum State { case monitoring, supported, unsupported }
    static let codes: Set<String> = ["BL-P001", "BL-P002", "C11", "C12", "C13", "N1", "N2S", "N6", "N6-V2", "N7", "N7-V2", "N9", "O1C", "O1C2", "O1C2-V2", "O1D", "O1D-V2", "O1E", "O1E-V2", "O1S", "O1S-V2"]
    static let products: Set<String> = ["Bambu Lab A1", "Bambu Lab A1 mini", "Bambu Lab A2L", "Bambu Lab H2C", "Bambu Lab H2D", "Bambu Lab H2D Pro", "Bambu Lab H2S", "Bambu Lab P1P", "Bambu Lab P1S", "Bambu Lab P2S", "Bambu Lab X1", "Bambu Lab X1 Carbon", "Bambu Lab X1E", "Bambu Lab X2D"]
    static func hasConflictingProduct(model: String?, product: String?) -> Bool {
        guard let model, let product, products.contains(product) || StudioRackPrinter(model: product) != nil,
              let reported = StudioDevicePresentation.exactModelName(code: model) else { return false }
        return reported != product
    }
    static func exactSupportedModel(code: String?, product: String?) -> String? {
        guard !hasConflictingProduct(model: code, product: product), StudioRackPrinter(model: product) == nil else { return nil }
        if let code, !code.isEmpty {
            guard codes.contains(code) else { return nil }
            return StudioDevicePresentation.exactModelName(code: code)
        }
        return product.flatMap { products.contains($0) ? $0 : nil }
    }
    static func classify(_ snapshot: StudioPrinterSnapshot) -> State {
        if StudioRackPrinter(code: snapshot.printerModel) != nil || StudioRackPrinter(model: snapshot.productName) != nil { return .unsupported }
        if let model = snapshot.printerModel, !model.isEmpty { return codes.contains(model) ? .supported : .monitoring }
        if let product = snapshot.productName, !product.isEmpty { return products.contains(product) ? .supported : .monitoring }
        return .monitoring
    }
    static func permitsWhileMonitoring(envelope: String, fields: [String: Any]) -> Bool {
        guard let command = fields["command"] as? String else { return false }
        return ["print.pause", "print.stop", "system.ledctrl", "info.get_version", "print.get_auto_nozzle_mapping", "print.extrusion_cali_get"].contains(envelope + "." + command)
    }
}

enum StudioLANCommandError: LocalizedError, Equatable {
    case notConnected, sendFailed, timeout, printerUpdating, identityMonitoring, unsupportedTopology
    var errorDescription: String? {
        switch self {
        case .identityMonitoring: return "Waiting to identify this printer before changing it."
        case .unsupportedTopology: return "This printer is not yet supported for changes in Polyform Slicer."
        case .printerUpdating: return "The printer is updating, or waiting for you to confirm an update on its screen."
        case .notConnected: return "Polyform Slicer isn’t connected to the printer."
        case .sendFailed: return "The command couldn't be sent to the printer."
        case .timeout: return "The printer didn't answer in time."
        }
    }
}

// MARK: Pairing v3 handoff (design 14 Nov 2026, §2.4)

extension StudioDeviceStore {
    /// This iPad has proved its printer's access code on its own connection: connected now, with
    /// the code it saved. Only then may a v3 pairing hand the printer to the Mac. No Keychain read.
    var canHandOffPrinter: Bool {
        phase == .connected && !setupRecoveryRequired && savedAccessCodeAvailable && activeAccessCode != nil &&
            endpoint.map { StudioPairingV3.validSerial($0.serial) } == true
    }

    /// The printer and its proved code for the Mac, or nil when the code is not proved. The code
    /// is read from this iPad's own saved item and must equal the one the connection uses.
    func handoffPrinter() -> StudioPrinterHandoff? {
        guard canHandOffPrinter, let endpoint, let activeAccessCode,
              let saved = try? credentials.read(serial: endpoint.serial), saved == activeAccessCode else { return nil }
        return try? StudioPrinterHandoff(name: endpoint.displayName, host: endpoint.host, serial: endpoint.serial, accessCode: Data(saved.utf8))
    }
}
