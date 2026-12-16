import Combine
import CryptoKit
import Foundation

@MainActor final class StudioControllerStore: ObservableObject {
    private static let missingPrinterGuidance = "Connected. Updating…"
    enum Phase: Equatable { case disconnected, connecting, connected, unavailable }
    enum ConnectionRecovery: Equatable { case stopped, monitoring, reconnecting, needsAttention }
    enum PrintReviewState: Equatable {
        case requesting, saved, explicitlyRejected, responseUnavailable, historicalIntentWithoutResult, requestNotSubmitted, receivedNotSaved
        var title: String {
            switch self {
            case .requesting: return "Requesting print review"
            case .saved: return "Review saved"
            case .explicitlyRejected: return "Review request rejected"
            case .responseUnavailable: return "Review reply unavailable"
            case .historicalIntentWithoutResult: return "No review result is saved"
            case .requestNotSubmitted: return "Review request was not sent"
            case .receivedNotSaved: return "Review could not be saved"
            }
        }
        var explanation: String {
            switch self {
            case .requesting: return "Your computer is checking the print review. Printing is a separate step."
            case .saved: return "Saved metadata only. Printing requires separate authorization and confirmation."
            case .explicitlyRejected: return "Your computer rejected this review request. No new review is available."
            case .responseUnavailable: return "No usable review reply was received. The request will not be retried automatically."
            case .historicalIntentWithoutResult: return "This saved request has no stored result. It will not be retried automatically."
            case .requestNotSubmitted: return "The new review request could not start. No new review was submitted."
            case .receivedNotSaved: return "A review reply arrived, but its saved record could not be written. Printing is blocked."
            }
        }
    }
    struct JobObservationID: Hashable {
        fileprivate let generation: UUID
        fileprivate let requestID: UUID
    }
    struct PreparationContext: Equatable { fileprivate let generation: UUID }
    /// Ephemeral feedback for one reviewed motion request, never control authority.
    struct MotionActivity: Equatable {
        let attempt: StudioControllerAttempt
        let isSubmitting: Bool
        let observedUptime: TimeInterval
        var message: String {
            attempt.job?.outcomeTitle ?? (isSubmitting ? "Waiting for your computer's reply."
                : "Movement outcome unknown. Check this request; it will not be sent again.")
        }
    }
    private struct MotionActivityReceipt {
        let activity: MotionActivity
        let binding: StudioDeviceControlModels.PrinterBinding
    }
    @Published private var motionActivityReceipt: MotionActivityReceipt?
    private var motionActivityRestoreRequest: UUID?
    enum PreparationOutcome: Equatable {
        case recorded(UUID)
        case packageUnavailable
        case notRecorded(String)
    }
    struct PrintConfirmation: Sendable {
        fileprivate let generation: UUID
        fileprivate let configuration: StudioControllerConfiguration
        fileprivate let package: StudioPrintPackage
        fileprivate let request: StudioControllerRequest
        fileprivate let review: StudioControllerPrintReview
        fileprivate let stageRequestID: UUID
        fileprivate let clientInstanceID: UUID
        fileprivate let choiceExpiresUptime: TimeInterval
        fileprivate let guardedDispatch: Bool
        let summary: PrintConfirmationSummary
    }
    struct PrintConfirmationSummary: Sendable {
        struct Row: Identifiable, Sendable { let label: String; let value: String; var id: String { label } }
        let rows: [Row]
    }
    enum PrintOperationState: Equatable {
        case checking, authorizationUnavailable, notSent, submitting, queued, dispatching, uncertain, taskStarted, preparing, paused, taskFinished, taskFailed
        var title: String {
            switch self {
            case .checking: return "Checking approved print choices"
            case .authorizationUnavailable: return "Print authorization is unavailable"
            case .notSent: return "Print was not sent"
            case .submitting: return "Submitting print request"
            case .queued: return "Print request queued"
            case .dispatching: return "Your computer is checking and sending this print"
            case .uncertain: return "Print outcome is unknown"
            case .preparing: return "Printer is preparing"
            case .paused: return "Print paused"
            case .taskFinished: return "Print finished — reported by Connect"
            case .taskFailed: return "Print ended — reported by Connect"
            case .taskStarted: return "Print started — reported by Connect"
            }
        }
        var explanation: String {
            switch self {
            case .checking: return "Your computer must approve these exact saved choices before a print request is sent."
            case .authorizationUnavailable: return "No print request was submitted. Current owner readiness and the enrolled iPad are required."
            case .notSent: return "No print input was performed. Check the explanation before creating another request."
            case .submitting: return "Waiting for your computer's reply. This saved request will not be sent again."
            case .queued: return "This saved request is being tracked automatically. It will not be submitted again."
            case .dispatching: return "Your computer will compare the printer and the print file as they are now with the approved choices."
            case .uncertain: return "Check this same job and the printer. Do not resend; delivery does not prove a print started."
            case .preparing: return "Connect reports the exact new job preparing. Printing has not been confirmed yet."
            case .paused: return "Connect reports this job paused. It will not be resumed automatically."
            case .taskFinished: return "Connect reports this staged job finished. Check the physical print."
            case .taskFailed: return "Connect reports this staged job failed or canceled. Nothing will be resent."
            case .taskStarted: return "Connect reports the exact newly staged job printing. This does not confirm print completion."
            }
        }
    }
    @Published private var printOperationState: PrintOperationState?
    @Published private(set) var printExplanation: String?
    var printState: PrintOperationState? {
        if let phase = (attempt == nil ? lastJob : attempt?.job)?.print_observation?.phase {
            switch phase {
            case "preparing": return .preparing
            case "printing": return .taskStarted
            case "paused": return .paused
            case "finished": return .taskFinished
            case "failed", "cancelled": return .taskFailed
            default: break
            }
        }
        if let printOperationState { return printOperationState }
        if let attempt, attempt.request.kind == .print {
            switch attempt.job?.state {
            case .accepted, .awaitingExecution: return .queued
            case .running: return .dispatching
            default: return .uncertain
            }
        }
        guard let job = lastJob, job.kind == .print else { return nil }
        switch job.state {
        case .succeeded: return .taskStarted
        case .failed: return .notSent
        case .uncertain: return .uncertain
        case .accepted, .awaitingExecution: return .queued
        case .running: return .dispatching
        case .delivered: return .uncertain // Never a valid Print state.
        }
    }
    @Published private(set) var phase: Phase = .disconnected
    let camera = StudioCameraStore()
    var cameraAvailable: Bool {
        phase == .connected && statusIsFresh &&
            (status?.capabilities["camera_h264_live"] == true || status?.capabilities["camera"] == true)
    }
    func playCamera(still: Bool = false, measurePhone: Bool = false, retryFirstPictureWhile: (() -> Bool)? = nil) {
        guard cameraAvailable, !still || connectionUsesRemoteAccess, let api = client,
              let report = status, let printer = report.printer else { return }
        let request: StudioCameraStore.Request = still ? .awayStill : (connectionUsesRemoteAccess ? .awayLive : .live)
        let generation = self.generation, controller = report.controller_id, session = report.session_id
        let retry: (() -> Bool)? = retryFirstPictureWhile.map { workspaceIsCurrent in
            { [weak self] in
                guard let self, self.generation == generation, self.connectionUsesRemoteAccess, self.cameraAvailable,
                      let current = self.status, current.controller_id == controller, current.session_id == session,
                      current.printer?.id == printer.id, current.capabilities["camera_h264_live"] == true else { return false }
                return workspaceIsCurrent()
            }
        }
        camera.start(api: api, controllerID: report.controller_id, controllerSession: report.session_id, printerID: printer.id,
                     nativeVideo: report.capabilities["camera_h264_live"] == true, request: request, measurePhone: measurePhone,
                     retryFirstPictureWhile: retry)
    }
    @Published private(set) var configuration: StudioControllerConfiguration?
    @Published private(set) var status: StudioControllerStatus?
    @Published private(set) var latencyMilliseconds: Int?
    @Published private(set) var lampMessage: String?
    private var lampExpiryUptime: TimeInterval?
    private var lastLampObservation: StudioControllerChamberLight?
    @Published private(set) var lampAcknowledgmentPending: StudioControllerLampAcknowledgmentPending?
    @Published private(set) var acknowledgedLampAttempt: StudioControllerAcknowledgedLampAttempt?
    private var lampNameBinding: (controller: UUID, session: UUID, printer: String, name: String)?
    @Published private(set) var message: String?
    @Published private(set) var isBusy = false
    @Published private(set) var printAcknowledgmentPending: StudioControllerPrintAcknowledgment?
    @Published private(set) var resolvedPrintHistory: [StudioControllerAttempt] = []
    @Published private(set) var resolvedMotionHistory: [StudioControllerAttempt] = []
    /// Uncertain Home/move commands the owner checked and cleared here (newest last).
    @Published private(set) var ownerCheckedMotionHistory: [StudioControllerOwnerCheckedMotion] = []
    @Published private(set) var attempt: StudioControllerAttempt?
    private let printUsage: any StudioPrintUsageRecording
    private var pendingSupervisedUsage: (id: UUID, startedAt: Date, route: StudioUsageSharing.Route)?
    @Published private(set) var taskControlAttempt: StudioControllerTaskControlAttempt?
    @Published private(set) var taskControlMessage: String?
    private var taskControlReceipt: (observation: StudioControllerTaskObservation, receivedAt: Date, uptime: TimeInterval, expiry: TimeInterval)?
    @Published private(set) var lastJob: StudioControllerJob?
    @Published private(set) var savedTokenAvailable = false
    @Published private(set) var connectionRecovery: ConnectionRecovery = .stopped
    // This identity describes user intent, not a transport generation. A
    // handshake may replace the transport without cancelling its own task.
    @Published private var connectionIntentID: UUID?
    var connectionObservationID: UUID? { connectionIntentID }
    @Published private(set) var printReview: StudioControllerSavedPrintReview?
    @Published private var reviewOperationState: PrintReviewState?
    var printReviewState: PrintReviewState? {
        if let reviewOperationState { return reviewOperationState }
        if printReview?.review != nil { return .saved }
        return printReview == nil ? nil : .historicalIntentWithoutResult
    }
    private var reviewExpiryUptime: TimeInterval?
    private var reviewGeneration: UUID?
    private struct ReviewChoiceLifetime {
        let reference: StudioControllerPrintReviewReference
        let generation: UUID
        let receivedAt: Date
        let expiresUptime: TimeInterval
    }
    private var reviewChoiceLifetime: ReviewChoiceLifetime?

    let setupRecovery: any StudioSetupRecoveryPersistence
    @Published private(set) var setupRecoveryRequired = false
    @Published private(set) var setupRecoveryNeedsSupport = false
    private var setupRecoveryError: StudioSetupError { setupRecoveryNeedsSupport ? .recoveryUnreadable : .recoveryRequired }
    private let credentials: any StudioControllerCredentials
    private let persistence: any StudioControllerPersistence
    private let makeClient: (StudioControllerConfiguration, String) async throws -> any StudioControllerAPI
    private let makeAutomaticClient: ((StudioConnectionRoute, StudioControllerConfiguration, String) async throws -> (any StudioControllerAPI)?)?
    private var nextConnectionRoute: StudioConnectionRoute = .local
    private var pendingCredentialPersistence = false
    private var localRouteReevaluationPending = false
    private var lastLocalRouteReevaluation: TimeInterval?
    private var homeMayBeOffLink = false
    private var homeSubnetWasLikely: Bool?
    private var lastNetworkWake: TimeInterval?
    private var pendingNetworkWake = false
    @Published private(set) var connectionUsesRemoteAccess = false
    var automaticRouteChangeAllowed: () -> Bool = { false }
    var canPairWithPendingPrintReview: (StudioDeviceStore?) -> Bool = { _ in false }
    var canYieldAutomaticRoute: Bool {
        !isBusy && client?.hasActiveRequests != true && pendingPrintSubmissionID == nil && pendingDeviceControlReviewID == nil &&
            attempt == nil && taskControlAttempt == nil && lampAcknowledgmentPending == nil && printAcknowledgmentPending == nil &&
            jobObserverLease == nil && (camera.phase == .stopped || camera.phase == .unavailable)
    }
    func requestLocalRouteReevaluation() {
        guard makeAutomaticClient != nil, connectionUsesRemoteAccess, phase == .connected else { return }
        localRouteReevaluationPending = true
    }

    /// A usable path is an opportunity to recheck the paired connection.
    /// The normal route race still has to authenticate the Mac and printer.
    func networkChanged(pathChanged: Bool = true) {
        guard connectionObserverLease != nil, makeAutomaticClient != nil, let routeRace,
              let selected = reconnectConfiguration,
              phase == .connected || connectionRecovery == .reconnecting else { return }
        let homeSubnetLikely = routeRace.localRouteLikely(selected.baseURL.host ?? "")
        let subnetChanged = homeSubnetWasLikely.map { $0 != homeSubnetLikely } ?? false
        if homeSubnetWasLikely != nil { homeSubnetWasLikely = homeSubnetLikely }
        let shouldWake = pathChanged || subnetChanged
        if phase == .connected {
            if connectionUsesRemoteAccess {
                if shouldWake { lastLocalRouteReevaluation = nil }
                requestLocalRouteReevaluation()
            } else {
                homeMayBeOffLink = !homeSubnetLikely
            }
        }

        // Repeated notifications and flapping must not eat the outage backoff.
        let now = uptime()
        guard shouldWake, !pendingNetworkWake, lastNetworkWake.map({ now - $0 >= 1 }) ?? true else { return }
        lastNetworkWake = now
        if connectionPollWait != nil { wakeConnectionPoll() }
        else { pendingNetworkWake = true }
    }
    /// An initial unavailable route must not discard the owner's Remember
    /// choice when the authenticated connection succeeds on a later attempt.
    private func persistSessionCredential(_ selected: StudioControllerConfiguration, secret: String, generation g: UUID) throws {
        guard generation == g, !Task.isCancelled else { throw CancellationError() }
        guard pendingCredentialPersistence else { return }
        if reconnectAutomatically == true {
            try credentials.save(secret, account: selected.credentialAccount)
            try credentials.saveConfiguration(selected, account: selected.credentialAccount)
        } else { try credentials.remove(account: selected.credentialAccount) }
        savedTokenAvailable = reconnectAutomatically == true
        pendingCredentialPersistence = false
    }
    private func recordUnavailableRoute() {
        // With happy eyeballs every ordinary attempt races both routes again.
        if makeAutomaticClient != nil {
            nextConnectionRoute = routeRace != nil ? .local : connectionUsesRemoteAccess ? .local : .remote
        }
    }
    /// Happy eyeballs between home and the paired Mac (StudioRouteRace). nil
    /// keeps the one-route-at-a-time order (local, then remote after a failure).
    private let routeRace: StudioRouteRace?
    /// The health race of the handshake in progress; closed by a reset.
    private var routeRaceInFlight: StudioControllerRouteRace?
    private func makeConnectionClient(_ selected: StudioControllerConfiguration, _ secret: String, generation g: UUID) async throws -> any StudioControllerAPI {
        guard let factory = makeAutomaticClient else { return try await makeClient(selected, secret) }
        let route = nextConnectionRoute
        setUsesRemoteAccess(route == .remote)
        if let api = try await factory(route, selected, secret) { return api }
        // No remote pairing: retain the local route and its existing backoff.
        guard route == .remote else { throw StudioControllerError.unavailable }
        guard generation == g, !Task.isCancelled else { throw CancellationError() }
        setUsesRemoteAccess(false)
        guard let api = try await factory(.local, selected, secret) else { throw StudioControllerError.unavailable }
        return api
    }
    private let now: () -> Date
    private let uptime: () -> TimeInterval
    private let jobPollSleep: @MainActor (TimeInterval) async throws -> Void
    private let connectionPollSleep: @MainActor (TimeInterval) async throws -> Void
    private var connectionPollWait: (id: UUID, task: Task<Void, Error>)?
    private let preparationPollSleep: @MainActor (TimeInterval) async throws -> Void
    private var connectionObserverLease: UUID?
    private var connectionReadGeneration: UUID?
    private var pendingPrintSubmissionID: UUID?
    private var reconnectConfiguration: StudioControllerConfiguration?
    private var sessionToken: String?
    private var reconnectAutomatically: Bool?
    private var lastConnectionError: Error?
    private var jobObserverLease: UUID?
    @Published private var lampCompletionObservationID: JobObservationID?
    private let clientIdentity: StudioControllerLocalClientIdentity?
    var clientInstanceID: UUID? { clientIdentity?.id }
    var supportsPrintNotifications: Bool { phase == .connected && status?.capabilities["print_notifications"] == true }

    private var fleetInstallationID: UUID?
    private var registeredFleet: (generation: UUID, session: UUID, installation: UUID, received: TimeInterval,
                                  presence: StudioMobilePresence, digests: Set<String>)?
    private var additionalPrinters: [String: StudioControllerStore] = [:]
    private weak var pairingOwner: StudioControllerStore?
    private(set) var printerScopeDigest: String?
    private var printerScope: StudioPrinterScope?
    private var ownerGeneration: UUID?
    private var scopedRead: Task<Void, Never>?

    /// A stable view per saved serial. Only the original store can pair,
    /// persist credentials or establish a transport.
    func additionalPrinter(_ digest: String) -> StudioControllerStore? {
        guard printerScopeDigest == nil, StudioControllerReviewValidation.digest(digest),
              digest != expectedPrinterSerialSHA256 else { return nil }
        if let existing = additionalPrinters[digest] { return existing }
        let child = StudioControllerStore(credentials: StudioControllerMemoryCredentials(),
            persistence: StudioControllerMemoryPersistence(), modelHistory: modelHistory,
            makeClient: { _, _ in throw StudioControllerError.incompatibleAPI }, now: now, uptime: uptime)
        child.pairingOwner = self
        child.printerScopeDigest = digest
        child.expectedPrinterSerialSHA256 = digest
        additionalPrinters[digest] = child
        return child
    }

    /// Revoke access immediately on local removal, even before the next
    /// heartbeat. A changed IP does not replace an authenticated serial.
    func retainAdditionalPrinters(_ saved: Set<String>) {
        for digest in Array(additionalPrinters.keys) where !saved.contains(digest) {
            additionalPrinters.removeValue(forKey: digest)?.retirePrinterScope()
            registeredFleet?.digests.remove(digest)
        }
    }

    private func authorizedScope(_ digest: String) -> StudioPrinterScope? {
        guard printerScopeDigest == nil, transportIsFresh, let report = status, let registration = registeredFleet,
              registration.generation == generation, registration.session == report.session_id,
              (0..<30).contains(uptime() - registration.received), registration.digests.contains(digest),
              let primary = expectedPrinterSerialSHA256 ?? report.printer?.identity?.serial_sha256,
              report.printer == nil || (report.printer?.identity?.isValid == true && report.printer?.identity?.serial_sha256 == primary),
              report.printer_fleet?.authorizes(digest, primary: primary) == true else { return nil }
        return StudioPrinterScope(digest: digest, controller: report.controller_id, session: report.session_id,
                                  installation: registration.installation, presence: registration.presence)
    }

    private var scopeIsCurrent: Bool {
        guard let digest = printerScopeDigest else { return true }
        guard let owner = pairingOwner, let printerScope, owner.generation == ownerGeneration,
              owner.additionalPrinters[digest] === self else { return false }
        return owner.authorizedScope(digest) == printerScope
    }

    var additionalPrinterGuidance: String? {
        guard let digest = printerScopeDigest, let owner = pairingOwner, owner.configuration != nil else { return nil }
        guard owner.transportIsFresh else { return "Reconnect to Companion on your computer to check this printer." }
        let update = "Update Companion to enable printing and files for additional printers."
        let verify = "Companion hasn’t verified this printer yet. Check its connection on your computer, then refresh."
        guard let fleet = owner.status?.printer_fleet else { return update }
        guard fleet.schema_version == 1,
              let primary = owner.expectedPrinterSerialSHA256 ?? owner.status?.printer?.identity?.serial_sha256,
              fleet.printers.allSatisfy(\.recognized),
              Set(fleet.printers.map(\.id)).count == fleet.printers.count,
              fleet.printers.filter(\.primary).map(\.id) == [primary],
              let member = fleet.printers.first(where: { $0.id == digest && !$0.primary }) else { return verify }
        // Older hosts report a monitoring roster without the per-printer control.
        guard let enabled = member.print_files_enabled else { return update }
        guard enabled else {
            return "In Companion, enable printing and files for this printer. You can also connect directly on its Wi-Fi."
        }
        guard scopeIsCurrent && statusIsFresh else { return verify }
        return nil
    }

    /// Resolve recovery by the recorded namespace, irrespective of today's picker.
    /// A legacy nil scope is always the original controller.
    func recoveryController(for digest: String?) -> StudioControllerStore? {
        guard let owner = printerScopeDigest == nil ? self : pairingOwner else { return nil }
        guard let digest else { return owner }
        guard let child = owner.additionalPrinters[digest], child.scopeIsCurrent else { return nil }
        return child
    }

    private func retirePrinterScope() {
        scopedRead?.cancel(); scopedRead = nil
        guard printerScope != nil || client != nil else { return }
        resetTransport()
        printerScope = nil; ownerGeneration = nil
        controllerID = nil; selectionSession = nil; selectedPrinterID = nil
        // Preserve any last-known ledger blocker. Freshness and the scoped
        // client have already been revoked, so the old report grants nothing.
        printerModelReceipt = nil
        connectionUsesRemoteAccess = false
    }

    private func refreshPrinterViews() {
        for (digest, child) in additionalPrinters {
            guard let scope = authorizedScope(digest), let client else {
                child.retirePrinterScope()
                continue
            }
            if child.printerScope != scope || child.ownerGeneration != generation || child.client == nil {
                child.retirePrinterScope()
                guard let scoped = client.printerClient(for: scope), scoped !== client else { continue }
                child.printerScope = scope; child.ownerGeneration = generation
                child.client = scoped; child.controllerID = scope.controller; child.selectionSession = scope.session
                child.connectionUsesRemoteAccess = connectionUsesRemoteAccess
            }
            guard !child.isBusy, child.scopedRead == nil else { continue }
            child.scopedRead = Task { @MainActor [weak child] in
                guard let child, !Task.isCancelled else { return }
                let generation = child.generation
                defer { if child.generation == generation { child.scopedRead = nil } }
                guard child.scopeIsCurrent else { return }
                _ = await child.readCurrentStatus()
            }
        }
    }

    /// Bind only a roster that Companion actually accepted on this session.
    func acceptRegisteredFleet(_ report: StudioMobileFleetReport, connection: UUID) {
        guard connection == generation, transportIsFresh, report.controllerSession == selectionSession else { return }
        registeredFleet = (generation, report.controllerSession, report.installation, uptime(), report.presence,
                           Set(report.inventory.printers.map(\.id)))
        refreshPrinterViews()
    }

    /// Bind a dashboard update to this paired connection and the current Companion process.
    func reportFleet(_ inventory: StudioMobileFleetInventory, presence: StudioMobilePresence) async throws {
        guard phase == .connected, let api = client, let report = status,
              report.controller_id == controllerID, report.session_id == selectionSession,
              let localID = clientInstanceID else { throw StudioControllerError.unavailable }
        let installation = try fleetInstallationID ?? StudioMobileFleetReport.installationID(for: localID)
        fleetInstallationID = installation
        let revision = try StudioMobileFleetReport.nextRevision(for: installation)
        let connection = generation
        let update = StudioMobileFleetReport(inventory: inventory, presence: presence, installation: installation,
                                             controllerSession: report.session_id, revision: revision)
        try await api.reportFleet(update)
        guard !Task.isCancelled else { return }
        acceptRegisteredFleet(update, connection: connection)
    }

    /// Registration only; no printer control, print submission or credential discovery.
    func registerPrintNotifications(token: String, enabled: Bool) async throws -> StudioPushRegistration {
        guard phase == .connected, let api = client, let report = status,
              report.controller_id == controllerID, report.session_id == selectionSession,
              let installation = clientInstanceID else { throw StudioControllerError.incompatibleAPI }
        let epoch = generation
        let result = try await api.registerPrintNotifications(controllerID: report.controller_id, sessionID: report.session_id,
            installationID: installation, token: token, enabled: enabled)
        guard generation == epoch else { throw StudioControllerError.invalidResponse }
        return result
    }
    private var client: (any StudioControllerAPI)?
    private var generation = UUID()
    var recoveryConnectionGeneration: UUID { generation }
    private var controllerID: UUID?
    private var selectionSession: UUID?
    // Presentation evidence only. Status polling cannot establish a release
    // identity or restore one lost since the health/status handshake.
    private var handshakeBuild: StudioCompanionBuild?

    func invitationBuild(pairedThrough owner: StudioControllerStore) -> StudioCompanionBuild? {
        guard self === owner || pairingOwner === owner,
              owner.hasPairedConnection, owner.savedTokenAvailable, owner.connectionRecovery == .monitoring,
              !owner.setupRecoveryRequired, !owner.persistenceBroken, owner.transportIsFresh,
              let build = owner.handshakeBuild, owner.status?.companion_build == build,
              transportIsFresh, statusIsFresh, printerIdentityMatchesMonitoring == true,
              controllerID == owner.controllerID, selectionSession == owner.selectionSession,
              status?.companion_build == build else { return nil }
        return build
    }
    // Presentation reviews live only in this process. Their command UUIDs and
    // uncertain outcomes continue to belong to the existing durable ledger.
    private var consumedDeviceControlReviews: [UUID: TimeInterval] = [:]
    /// One reviewed device-control tap held while an already-running read-only
    /// status GET finishes. New observer reads pause; the review is not renewed.
    private var pendingDeviceControlReviewID: UUID?
    /// isBusy only because of a read-only health/status observation, never a
    /// command, handshake, upload or preparation.
    private var isReadOnlyObservationOnly: Bool {
        isBusy && connectionReadGeneration != nil && connectionReadGeneration == generation
    }
    // Scoped status strips control capabilities. Preserve only a veto from
    // the full report, never authority to act on another printer's task.
    private var reportedActivityBlocksInvitation = false
    private let invitationTaskActive = CurrentValueSubject<Bool, Never>(false)
    var invitationTaskActivity: AnyPublisher<Void, Never> {
        invitationTaskActive.filter { $0 }.map { _ in () }.eraseToAnyPublisher()
    }
    private static func taskBlocksInvitation(_ report: StudioControllerStatus) -> Bool {
        if let task = report.task_control?.task, ["PREPARE", "RUNNING", "PAUSE"].contains(task.state) { return true }
        if case .string(let phase)? = report.observed_print?.observation["phase"],
           ["preparing", "printing", "paused"].contains(phase) { return true }
        return false
    }
    private func recordInvitationActivity(_ report: StudioControllerStatus, taskActive: Bool) {
        let acceptable = ["idle", "unknown", "finish", "finished", "completed"]
        let busy = report.printer.map { !acceptable.contains($0.state.lowercased()) } ?? false
        reportedActivityBlocksInvitation = busy || taskActive
        invitationTaskActive.send(taskActive)
    }
    /// Keep a presented invitation stable during a routine refresh. A queued
    /// user action waiting for that same read is still protected work.
    var blocksUsageInvitation: Bool {
        invitationOperationInProgress || (transportIsFresh && reportedActivityBlocksInvitation)
    }
    private var invitationOperationInProgress: Bool {
        (isBusy && !isReadOnlyObservationOnly) || pendingPrintSubmissionID != nil || pendingDeviceControlReviewID != nil
    }
    /// Sharing and the informational reminder do not change routes. A status GET can
    /// continue, but never interrupt a command, its review or reconciliation.
    /// The caller checks printer state, alarms and camera presentation.
    var blocksInformationalPrompt: Bool {
        guard !invitationOperationInProgress, !persistenceBroken, !invitationTaskActive.value,
              attempt == nil, taskControlAttempt?.isUnresolved != true, jobObserverLease == nil,
              lampAcknowledgmentPending == nil, printAcknowledgmentPending == nil else { return true }
        // A validated archive can retain the original "printing" observation
        // or uncertain dispatch. Do not rewrite printState or the ledger.
        if printOperationState == nil, let job = lastJob, job.print_resolution?.isResolution == true,
           resolvedPrintHistory.last?.job == job { return false }
        switch printState {
        case .checking, .submitting, .queued, .dispatching, .uncertain, .taskStarted, .preparing, .paused: return true
        default: return false
        }
    }
    private var selectedPrinterID: String?
    private var statusUptime: TimeInterval?
    // Retained receipt is negative replay evidence, not current availability.
    // Missing/invalid metadata immediately clears motionStatusAvailable without
    // allowing the next copy of the same snapshot to acquire a new receipt time.
    private var motionStatusReceipt: StudioControllerMotionStatus.Receipt?
    private var motionReviewDates: [UUID: (reference: StudioControllerMotionReviewReference, date: Date)] = [:]
    private var motionStatusAvailable = false
    private var motionSnapshotInvalidated = false
    private var observedPrintReceipt: (value: StudioControllerObservedPrint, received: Date, uptime: TimeInterval, expiry: TimeInterval)?
    @Published private var expectedPrinterSerialSHA256: String?
    @Published private(set) var observedPrinterSerialSHA256: String?

    /// Bind the independently authenticated monitor to the selected print
    /// target. Names and server aliases are never used as serial identity.
    func bindPrinterMonitoring(serial: String?) {
        guard printerScopeDigest == nil else { return }
        let expected = serial.map { StudioControllerConfiguration.sha256(Data($0.utf8)) }
        if expected != expectedPrinterSerialSHA256 { clearMotionStatus(); motionActivityReceipt = nil }
        expectedPrinterSerialSHA256 = expected
    }
    var printerIdentityMatchesMonitoring: Bool? {
        guard let expectedPrinterSerialSHA256, let observedPrinterSerialSHA256 else { return nil }
        return expectedPrinterSerialSHA256 == observedPrinterSerialSHA256
    }
    private var printerBindingPermitsActions: Bool {
        expectedPrinterSerialSHA256 == nil || printerIdentityMatchesMonitoring == true
    }
    private func reviewMatchesMonitoring(_ review: StudioControllerPrintReview) -> Bool {
        guard let expectedPrinterSerialSHA256 else { return true }
        guard case .string(let serial)? = review.target["serial"] else { return false }
        return StudioControllerConfiguration.sha256(Data(serial.utf8)) == expectedPrinterSerialSHA256
    }
    private struct PrinterModelReceipt {
        let generation: UUID
        let subscription: UUID
        let serial: String
        let observedAt: Date
        let subscribedAt: Date
        let receivedUptime: TimeInterval
        let model: String?
        let product: String?
    }
    private let modelHistory: StudioModelRestrictionHistory
    private var modelHistoryObserver: AnyCancellable?
    private var printerModelReceipt: PrinterModelReceipt?
    // Restrictive evidence survives reconnect/gaps; it never grants authority.
    private var unqualifiedModelSerials: Set<String> = []

    private func acceptPrinterModelEvidence(_ report: StudioControllerStatus) {
        guard let subscription = report.printer_model_subscription,
              let identity = report.printer?.identity, identity.isValid,
              StudioControllerReviewValidation.digest(subscription.printer_serial_sha256),
              identity.serial_sha256 == subscription.printer_serial_sha256,
              expectedPrinterSerialSHA256 == nil || expectedPrinterSerialSHA256 == subscription.printer_serial_sha256 else { return }
        if subscription.unqualified_observed { unqualifiedModelSerials.insert(subscription.printer_serial_sha256) }
        guard let evidence = report.printer_model_evidence,
              subscription.session_id == evidence.session_id,
              subscription.printer_serial_sha256 == evidence.printer_serial_sha256 else { return }
        let age = now().timeIntervalSince(evidence.observed_at), stamp = uptime()
        let subscriptionAge = now().timeIntervalSince(subscription.subscribed_at)
        let modelAfterSubscription = evidence.observed_at.timeIntervalSince(subscription.subscribed_at)
        guard age.isFinite, age >= -5, stamp.isFinite, stamp >= 0,
              subscriptionAge.isFinite, subscriptionAge >= -5,
              modelAfterSubscription.isFinite, modelAfterSubscription >= -5 else { return }
        // Model identity is stable inside one live authenticated subscription.
        // A late client may join it; generic status never renews observed_at.
        if let old = printerModelReceipt, old.generation == generation,
           old.subscription == subscription.session_id,
           old.subscribedAt != subscription.subscribed_at { return }
        if let old = printerModelReceipt, old.generation == generation,
           old.subscription == evidence.session_id, old.serial == evidence.printer_serial_sha256,
           old.observedAt == evidence.observed_at, old.subscribedAt == subscription.subscribed_at, old.model == evidence.printer_type,
           old.product == evidence.product_name { return }
        printerModelReceipt = .init(generation: generation, subscription: evidence.session_id,
            serial: evidence.printer_serial_sha256, observedAt: evidence.observed_at,
            subscribedAt: subscription.subscribed_at, receivedUptime: stamp, model: evidence.printer_type,
            product: evidence.product_name)
        if evidence.printer_type == "N10" || evidence.printer_type == "N10-V2" || evidence.product_name == "Bambu Lab H3C" {
            modelHistory.observeH3C(serialHash: evidence.printer_serial_sha256)
        }
        var snapshot = StudioPrinterSnapshot()
        snapshot.printerModel = evidence.printer_type; snapshot.productName = evidence.product_name
        if case .unsupported = StudioPrinterIdentityPolicy.classify(snapshot) {
            unqualifiedModelSerials.insert(evidence.printer_serial_sha256)
        }
    }

    /// Narrow model authority for a project file on a reviewed rack feed.
    /// Ordinary Companion commands continue to honor the rack restriction.
    func rackProjectModelEvidence(for printer: StudioRackPrinter) -> StudioRemotePrintModelProof? {
        guard statusIsFresh, let report = status, let lan = report.lan_print, lan.helperReady,
              lan.rack_print_review == 1, lan.rack_printer_model == printer.model,
              let identity = report.printer?.identity, identity.isValid,
              identity.serial_sha256 == lan.printer_serial_sha256,
              expectedPrinterSerialSHA256 == nil || expectedPrinterSerialSHA256 == identity.serial_sha256,
              let subscription = report.printer_model_subscription,
              subscription.printer_serial_sha256 == identity.serial_sha256,
              let evidence = report.printer_model_evidence, evidence.session_id == subscription.session_id,
              evidence.printer_serial_sha256 == identity.serial_sha256,
              let receipt = printerModelReceipt, receipt.generation == generation,
              receipt.subscription == subscription.session_id, receipt.serial == identity.serial_sha256,
              receipt.observedAt == evidence.observed_at, receipt.subscribedAt == subscription.subscribed_at,
              receipt.model == evidence.printer_type, receipt.product == evidence.product_name,
              uptime() >= receipt.receivedUptime, now().timeIntervalSince(receipt.observedAt) >= -5,
              StudioRackPrinter(code: receipt.model) == printer,
              !StudioPrinterIdentityPolicy.hasConflictingProduct(model: receipt.model, product: receipt.product) else {
            return nil
        }
        return .init(controllerID: report.controller_id, controllerSession: report.session_id,
                     connectionGeneration: recoveryConnectionGeneration, printerSerialSHA256: identity.serial_sha256,
                     printerSubscription: subscription.session_id, printerModel: receipt.model, printerProduct: receipt.product)
    }

    static let macHasNotIdentifiedPrinter = "Your computer has not identified this printer yet. If this stays, update Polyform Slicer Companion on your computer."

    /// A1 firmware can identify the model in the authenticated version
    /// command only. Companion attests that proof separately for project files.
    var a1ProjectModelEvidence: StudioRemotePrintModelProof? {
        guard statusIsFresh, let report = status, let lan = report.lan_print, lan.helperReady,
              let code = lan.a1_version_printer_type, ["N1", "N2S"].contains(code),
              let identity = report.printer?.identity, identity.isValid, identity.source == "lan_authenticated_mqtt",
              identity.serial_sha256 == lan.printer_serial_sha256,
              expectedPrinterSerialSHA256 == nil || expectedPrinterSerialSHA256 == identity.serial_sha256,
              let subscription = report.printer_model_subscription, !subscription.unqualified_observed,
              subscription.printer_serial_sha256 == identity.serial_sha256,
              !unqualifiedModelSerials.contains(identity.serial_sha256),
              modelHistory.allowsCurrentIdentity(serialHash: identity.serial_sha256, h3cQualified: false),
              now().timeIntervalSince(subscription.subscribed_at) >= -5 else { return nil }
        if let evidence = report.printer_model_evidence {
            guard evidence.session_id == subscription.session_id, evidence.printer_serial_sha256 == identity.serial_sha256,
                  evidence.printer_type == nil || evidence.printer_type == code,
                  !StudioPrinterIdentityPolicy.hasConflictingProduct(model: code, product: evidence.product_name) else { return nil }
        }
        return .init(controllerID: report.controller_id, controllerSession: report.session_id,
                     connectionGeneration: recoveryConnectionGeneration, printerSerialSHA256: identity.serial_sha256,
                     printerSubscription: subscription.session_id, printerModel: code)
    }

    /// Product-only identity is narrower than normal model monitoring. Even a
    /// fresh status poll must not extend the life of an old OTA observation.
    var hasCurrentH2CProduct: Bool {
        guard modelIdentityChangeBlock == nil, let receipt = printerModelReceipt,
              status?.printer?.identity?.source == "lan_authenticated_mqtt",
              receipt.model == nil, receipt.product == StudioRemotePrintModelProof.h2cProduct,
              let lan = status?.lan_print, lan.helperReady, lan.feed_review == 1,
              lan.h2c_product_review == 1, lan.h2c_tool_review == 1,
              lan.printer_serial_sha256 == receipt.serial else { return false }
        return (-5...30).contains(now().timeIntervalSince(receipt.observedAt)) &&
            (0...30).contains(uptime() - receipt.receivedUptime)
    }

    var projectPrintIdentityChangeBlock: String? {
        a1ProjectModelEvidence != nil ? nil : modelIdentityChangeBlock
    }

    var modelIdentityChangeBlock: String? {
        let selectedSerial = expectedPrinterSerialSHA256 ?? status?.printer?.identity?.serial_sha256
        if statusIsFresh, let selectedSerial, unqualifiedModelSerials.contains(selectedSerial) {
            return StudioLANCommandError.unsupportedTopology.errorDescription
        }
        // A current report from the Mac that names the printer but carries no
        // model observation at all: the Mac has not identified it. A companion
        // from before 4 Nov 2026 never does, so say what would clear it. The
        // check itself is unchanged: nothing is allowed without the observation.
        if statusIsFresh, let report = status, report.printer?.identity?.isValid == true,
           report.printer_model_subscription == nil, report.printer_model_evidence == nil {
            return Self.macHasNotIdentifiedPrinter
        }
        guard statusIsFresh, let report = status,
              let subscription = report.printer_model_subscription,
              let evidence = report.printer_model_evidence,
              let identity = report.printer?.identity, identity.isValid,
              let expected = selectedSerial,
              identity.serial_sha256 == expected,
              subscription.printer_serial_sha256 == expected,
              evidence.printer_serial_sha256 == expected,
              subscription.session_id == evidence.session_id,
              !subscription.unqualified_observed,
              let receipt = printerModelReceipt, receipt.generation == generation,
              receipt.subscription == subscription.session_id, receipt.serial == expected,
              receipt.observedAt == evidence.observed_at,
              receipt.subscribedAt == subscription.subscribed_at,
              receipt.model == evidence.printer_type, receipt.product == evidence.product_name else {
            return StudioLANCommandError.identityMonitoring.errorDescription
        }
        if unqualifiedModelSerials.contains(expected) { return StudioLANCommandError.unsupportedTopology.errorDescription }
        guard modelHistory.allowsCurrentIdentity(serialHash: expected, h3cQualified: false) else {
            return StudioLANCommandError.identityMonitoring.errorDescription
        }
        let elapsed = uptime() - receipt.receivedUptime
        let wallAge = now().timeIntervalSince(receipt.observedAt)
        let modelAfterSubscription = receipt.observedAt.timeIntervalSince(receipt.subscribedAt)
        let subscriptionAge = now().timeIntervalSince(receipt.subscribedAt)
        guard elapsed.isFinite, elapsed >= 0, wallAge.isFinite, wallAge >= -5,
              subscriptionAge.isFinite, subscriptionAge >= -5,
              modelAfterSubscription.isFinite, modelAfterSubscription >= -5 else {
            return StudioLANCommandError.identityMonitoring.errorDescription
        }
        var snapshot = StudioPrinterSnapshot()
        snapshot.printerModel = receipt.model; snapshot.productName = receipt.product
        switch StudioPrinterIdentityPolicy.classify(snapshot) {
        case .supported: return nil
        case .unsupported: return StudioLANCommandError.unsupportedTopology.errorDescription
        case .monitoring: return StudioLANCommandError.identityMonitoring.errorDescription
        }
    }

    private func requireModelIdentity(_ kind: StudioControllerCommand) throws {
        // Existing observation and light controls remain available; separate
        // task-control Stop/Pause paths are unchanged.
        guard kind != .refreshStatus, kind != .setChamberLight, kind != .amsDryStop else { return }
        guard modelIdentityChangeBlock == nil else { throw StudioControllerError.staleStatus }
    }

    private func acceptPrinterIdentity(_ report: StudioControllerStatus) {
        guard report.controller_id == controllerID, report.session_id == selectionSession,
              let printer = report.printer, printer.id == selectedPrinterID else { return }
        acceptPrinterModelEvidence(report)
        // A reply omitting the observation is not a changed selection. Keep
        // the same-session identity, but never extend feature freshness.
        let observed = printer.identity?.isValid == true ? printer.identity?.serial_sha256 : nil
        if observedPrinterSerialSHA256 != observed { observedPrinterSerialSHA256 = observed }
    }
    var transportIsFresh: Bool {
        guard scopeIsCurrent, phase == .connected, let stamp = statusUptime, (0...15).contains(uptime() - stamp),
              let report = status, report.api_version == 1, report.controller_id == controllerID,
              report.session_id == selectionSession else { return false }
        return report.printer == nil || report.printer?.id == selectedPrinterID
    }
    private var legacyPrintDates = false
    private var legacyMotionDates = false
    private var persistenceBroken = false
    private struct PreparedPrintBinding: Sendable {
        let generation: UUID
        let configuration: StudioControllerConfiguration
        let package: StudioPrintPackage
        let request: StudioControllerRequest
    }
    // API v1 preparation does not carry the native revision. Keep that local
    // binding only for this connection; restart cannot infer it from a job.
    private var preparedPrintBinding: PreparedPrintBinding?
    // In-memory continuity only. No review/authorization lifetime is retained,
    // and a cold launch or different helper session cannot infer this binding.
    private var suspendedCompletedPreparation: PreparedPrintBinding?

    private func completedPreparation(_ binding: PreparedPrintBinding?) -> PreparedPrintBinding? {
        guard attempt == nil, let binding, let job = lastJob, job.kind == .preparePrint,
              job.state == .succeeded, job.hasValidSuccessEvidence(for: binding.request) else { return nil }
        return binding
    }

    init(credentials: any StudioControllerCredentials, persistence: any StudioControllerPersistence,
         modelHistory: StudioModelRestrictionHistory = .shared,
         makeClient: @escaping (StudioControllerConfiguration, String) async throws -> any StudioControllerAPI = { try StudioControllerClient(configuration: $0, token: $1) },
         makeAutomaticClient: ((StudioConnectionRoute, StudioControllerConfiguration, String) async throws -> (any StudioControllerAPI)?)? = nil,
         now: @escaping () -> Date = Date.init, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         clientIdentity: StudioControllerLocalClientIdentity? = nil,
         jobPollSleep: @escaping @MainActor (TimeInterval) async throws -> Void = { seconds in
             try await Task.sleep(for: .seconds(seconds))
         }, preparationPollSleep: @escaping @MainActor (TimeInterval) async throws -> Void = { seconds in
             try await Task.sleep(for: .seconds(seconds))
         }, connectionPollSleep: @escaping @MainActor (TimeInterval) async throws -> Void = { seconds in
             try await Task.sleep(for: .seconds(seconds))
         }, setupRecovery: (any StudioSetupRecoveryPersistence)? = nil, routeRace: StudioRouteRace? = nil,
         printUsage: any StudioPrintUsageRecording = StudioUsageSharing.shared) {
        self.printUsage = printUsage
        self.credentials = credentials; self.persistence = persistence; self.makeClient = makeClient
        self.setupRecovery = setupRecovery ?? StudioSetupMemoryRecovery()
        self.modelHistory = modelHistory
        self.makeAutomaticClient = makeAutomaticClient; self.routeRace = routeRace
        self.now = now; self.uptime = uptime; self.clientIdentity = clientIdentity; self.jobPollSleep = jobPollSleep
        self.connectionPollSleep = connectionPollSleep
        self.preparationPollSleep = preparationPollSleep
        do {
            let saved = try persistence.read(); legacyPrintDates = saved.jobDatesPreserveMilliseconds != true
            legacyMotionDates = saved.motionJobDatesPreserveMilliseconds != true
            configuration = saved.configuration; attempt = saved.attempt
            reconnectAutomatically = saved.reconnectAutomatically; controllerID = saved.pairedControllerID
            selectedPrinterID = saved.pairedPrinterID ?? saved.attempt?.request.printer_id
            resolvedMotionHistory = saved.resolvedMotionHistory ?? []
            guard resolvedMotionHistory.count <= 1, resolvedMotionHistory.allSatisfy({ archived in
                archived.job?.motion_resolution?.matches(archived, now: now()) == true
                    && archived.request.id != saved.attempt?.request.id
            }) else { throw StudioControllerError.invalidResponse }
            ownerCheckedMotionHistory = saved.ownerCheckedMotionHistory ?? []
            guard ownerCheckedMotionHistory.allSatisfy({ $0.isValid && $0.attempt.request.id != saved.attempt?.request.id })
            else { throw StudioControllerError.invalidResponse }
            printAcknowledgmentPending = saved.printAcknowledgmentPending
            resolvedPrintHistory = saved.resolvedPrintHistory ?? []
            guard resolvedPrintHistory.allSatisfy({ archived in
                guard let job = archived.job, let receipt = job.print_resolution, receipt.matches(job) else { return false }
                return job.effectivePrintResult != nil || receipt.matchesHistoricalBinding(job,attempt:archived)
            }) else { throw StudioControllerError.invalidResponse }
            if let pending = printAcknowledgmentPending {
                guard let attempt, attempt.request.kind == .print, pending.controller_id == attempt.request.controller_id,
                      pending.printer_id == attempt.request.printer_id, pending.client_instance_id == clientIdentity?.id,
                      pending.previous_job_stopped, pending.no_retry_confirmed else { throw StudioControllerError.invalidResponse }
            }
            printReview = saved.printReview
            taskControlAttempt = saved.taskControlAttempt
            if let control = taskControlAttempt, let job = control.job, job.request != control.request { throw StudioControllerError.invalidResponse }
            lampAcknowledgmentPending = saved.lampAcknowledgmentPending
            acknowledgedLampAttempt = saved.acknowledgedLampAttempt
            if let pending = lampAcknowledgmentPending {
                guard let attempt, pending.matches(attempt) else { throw StudioControllerError.invalidResponse }
                // Only this precise pending Lamp record restores subsecond
                // dates; no legacy Print/Prepare serialization is changed.
                self.attempt = pending.originalAttempt
            }
            if let history = acknowledgedLampAttempt, !history.isValid { throw StudioControllerError.invalidResponse }
            if let printReview {
                guard printReview.intent.isValid, printReview.review == nil || printReview.review!.matches(printReview.intent) else {
                    throw StudioControllerError.invalidResponse
                }
            }
            if let proof = attempt?.printConfirmation, let request = attempt?.request, !proof.matches(request) {
                throw StudioControllerError.invalidResponse
            }
            if let request = attempt?.request {
                if request.mode == "guarded_dispatch" {
                    guard attempt?.printConfirmation == nil, attempt?.guardedPrint?.matches(request) == true,
                          attempt?.guardedPrint?.authorization.clientInstanceID == clientIdentity?.id else { throw StudioControllerError.invalidResponse }
                } else if attempt?.guardedPrint != nil { throw StudioControllerError.invalidResponse }
            }
            if let original = attempt {
                if let serial = original.motionSerialSHA256 {
                    guard StudioControllerReviewValidation.digest(serial), original.request.motion_review?.isValid == true,
                          [.home, .jog].contains(original.request.kind) else { throw StudioControllerError.invalidResponse }
                }
                if let job = original.job, job.state == .delivered {
                    guard let serial = original.motionSerialSHA256,
                          job.hasValidMotionDelivery(for: original.request, serialSHA256: serial) else { throw StudioControllerError.invalidResponse }
                }
                if let receipt = original.job?.motion_resolution {
                    guard receipt.matches(original, now: now()) else { throw StudioControllerError.invalidResponse }
                }
                if [.home, .jog].contains(original.request.kind), original.job == nil || original.job?.state == .uncertain {
                    motionActivityRestoreRequest = original.request.id
                }
            }
            lastJob = attempt == nil ? (resolvedMotionHistory.last?.job ?? resolvedPrintHistory.last?.job ?? acknowledgedLampAttempt?.originalAttempt.job) : attempt?.job
            if attempt != nil { message = StudioControllerError.unresolvedAttempt.localizedDescription }
        } catch { persistenceBroken = true; message = "Your computer's saved state could not be read. Commands are blocked so an unfinished attempt is not lost." }
        do { setupRecoveryRequired = try self.setupRecovery.read() != nil }
        catch { setupRecoveryRequired = true; setupRecoveryNeedsSupport = true }
        if setupRecoveryRequired { message = setupRecoveryError.localizedDescription; connectionRecovery = .needsAttention }
        if !setupRecoveryRequired, !persistenceBroken, let configuration {
            do { savedTokenAvailable = try credentials.read(account: configuration.credentialAccount) != nil }
            catch {
                // A locked Keychain is independent of the durable command ledger.
                // Explicit token entry remains possible when the ledger was read.
                if attempt == nil { message = StudioControllerError.credentialsUnavailable.localizedDescription }
            }
            // Legacy remembered connections resume only when a saved token
            // exists. An explicit Disconnect survives relaunch via false.
            if reconnectAutomatically == true || (reconnectAutomatically == nil && savedTokenAvailable) {
                reconnectConfiguration = configuration; connectionIntentID = UUID()
            }
        }
        modelHistoryObserver = modelHistory.$revision.dropFirst().sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }
    static func application(testSession: UUID? = nil, modelHistory: StudioModelRestrictionHistory = .shared) -> StudioControllerStore {
        #if targetEnvironment(simulator)
        if let testSession, let fixture = StudioDataUIFixture.shared.productionRecovery, fixture.session == testSession { return fixture.controller(modelHistory: modelHistory) }
        #endif
        let identity = try? StudioControllerLocalClientIdentity.loadOrCreate()
        if let testSession {
            #if targetEnvironment(simulator)
            if let fixture = StudioSavedConnectionUITestFixture.storeIfRequested(modelHistory: modelHistory) { return fixture }
            #endif
            let ledger = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("StudioUITests", isDirectory: true).appendingPathComponent(testSession.uuidString.lowercased(), isDirectory: true)
                .appendingPathComponent("controller-ledger.json")
            let store = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: StudioControllerFilePersistence(url: ledger), modelHistory: modelHistory, makeClient: { configuration, token in
                #if targetEnvironment(simulator)
                let provisioned = ProcessInfo.processInfo.environment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] == "1"
                return try StudioFixtureConnectionPolicy.withProvisionedController(host: configuration.baseURL.host, explicitlyProvisioned: provisioned) {
                    try StudioControllerClient(configuration: configuration, token: token)
                }
                #else
                throw StudioControllerError.unavailable
                #endif
            }, clientIdentity: identity)
            #if targetEnvironment(simulator)
            store.loadExplicitSimulatorProvisioning(session: testSession)
            #endif
            return store
        }
        return StudioControllerStore(credentials: StudioControllerKeychain(), persistence: StudioControllerFilePersistence(),
            modelHistory: modelHistory, makeAutomaticClient: { route, configuration, token in
                if route == .local { return try StudioControllerClient(configuration: configuration, token: token) }
                guard let pairing = try StudioRemoteAccessKeychain.read() else { return nil }
                return try await StudioControllerClient.paired(configuration: configuration, token: token, remoteAccess: pairing)
            },
            clientIdentity: identity, setupRecovery: StudioSetupFileRecovery.shared, routeRace: .production)
    }

    private func persist() throws {
        try persistence.save(.init(configuration: configuration, attempt: attempt, printReview: printReview,
            lampAcknowledgmentPending: lampAcknowledgmentPending, acknowledgedLampAttempt: acknowledgedLampAttempt,
            reconnectAutomatically: reconnectAutomatically, pairedControllerID: controllerID, pairedPrinterID: selectedPrinterID, taskControlAttempt: taskControlAttempt,
            printAcknowledgmentPending: printAcknowledgmentPending, resolvedPrintHistory: resolvedPrintHistory, jobDatesPreserveMilliseconds: !legacyPrintDates,
            resolvedMotionHistory: resolvedMotionHistory, motionJobDatesPreserveMilliseconds: !legacyMotionDates,
            ownerCheckedMotionHistory: ownerCheckedMotionHistory.isEmpty ? nil : ownerCheckedMotionHistory))
    }

    /// An uncertain Home or move the owner may clear here after checking the
    /// printer. A print, lamp or still-running command never qualifies.
    var ownerCheckableMotion: StudioControllerAttempt? {
        guard let attempt, [.jog, .home].contains(attempt.request.kind), attempt.job?.state == .uncertain,
              lampAcknowledgmentPending == nil, printAcknowledgmentPending == nil else { return nil }
        return attempt
    }

    /// The owner checked the printer: archive the uncertain Home or move on
    /// this iPad so it stops blocking prints. Sends nothing to the printer or
    /// the Mac, whose own record is unchanged.
    func clearCheckedMotion() throws {
        guard !isBusy, !persistenceBroken, let original = ownerCheckableMotion else { throw StudioControllerError.invalidIntent }
        let oldHistory = ownerCheckedMotionHistory, oldLast = lastJob
        ownerCheckedMotionHistory = Array((oldHistory + [.init(attempt: original, checked_at: now())]).suffix(20))
        attempt = nil; lastJob = original.job
        do { try persist() } catch {
            attempt = original; ownerCheckedMotionHistory = oldHistory; lastJob = oldLast
            persistenceBroken = true; throw error
        }
        clearMotionStatus()
        message = "Cleared the old \(original.request.kind == .home ? "Home" : "move") command. Nothing was sent to the printer."
    }
    func quarantineIncompleteSetup(unreadable: Bool = false) {
        suspendConnectionObservation(); resetTransport(preserveCompletedPreparation: true)
        setupRecoveryRequired = true; setupRecoveryNeedsSupport = unreadable; connectionIntentID = nil; reconnectConfiguration = nil; sessionToken = nil
        pendingCredentialPersistence = false; connectionRecovery = .needsAttention
        message = setupRecoveryError.localizedDescription
    }
    func suspendForSetupRouteChange() -> UUID? {
        let active = connectionIntentID != nil && connectionRecovery != .needsAttention && !setupRecoveryRequired
        enteredBackground()
        return active ? generation : nil
    }
    func resumeSetupRouteChange(generation expected: UUID) async {
        guard generation == expected, connectionIntentID != nil, !setupRecoveryRequired, let configuration else { return }
        // A carrier edit is not a new Remember choice. In particular, a saved
        // older token must not turn a current explicit false into true.
        await connect(configuration: configuration, token: sessionToken ?? "",
            remember: reconnectAutomatically ?? savedTokenAvailable, preservePairing: true)
    }

    func prepareSetup(_ selected: StudioControllerConfiguration, token: String,
                      allowNewMac: Bool = false) throws -> StudioPreparedSetupChange {
        guard !persistenceBroken, canYieldAutomaticRoute,
              configuration == nil || configuration == selected || allowNewMac else { throw StudioSetupError.busy }
        let previous = try persistence.read()
        let oldToken = try credentials.read(account: selected.credentialAccount)
        let oldRecoveryConfiguration = try credentials.savedConfiguration(account: selected.credentialAccount)
        let replacesMac = configuration.map { $0 != selected } ?? false
        let retiredAccount = replacesMac && configuration?.credentialAccount != selected.credentialAccount
            ? configuration?.credentialAccount : nil
        let retiredToken: String?
        let retiredRecoveryConfiguration: StudioControllerConfiguration?
        if let retiredAccount {
            retiredToken = try credentials.read(account: retiredAccount)
            retiredRecoveryConfiguration = try credentials.savedConfiguration(account: retiredAccount)
        } else {
            retiredToken = nil; retiredRecoveryConfiguration = nil
        }
        var retirementAttempted = false
        var updated = previous
        updated.configuration = selected; updated.reconnectAutomatically = true
        if replacesMac { updated.pairedControllerID = nil; updated.pairedPrinterID = nil }
        return .init(write: { [self] in
            try credentials.save(token, account: selected.credentialAccount)
            try credentials.saveConfiguration(selected, account: selected.credentialAccount)
            try persistence.save(updated)
            if let retiredAccount {
                retirementAttempted = true
                // Removing the credential also removes its recovery metadata.
                try credentials.remove(account: retiredAccount)
            }
        }, restore: { [self] in
            try StudioSetupTransaction.restoreAll([
                { if retirementAttempted, let retiredAccount {
                      if let retiredToken {
                          try self.credentials.save(retiredToken, account: retiredAccount)
                          try self.credentials.saveConfiguration(retiredRecoveryConfiguration, account: retiredAccount)
                      } else { try self.credentials.remove(account: retiredAccount) }
                  } },
                { if let oldToken {
                      try self.credentials.save(oldToken, account: selected.credentialAccount)
                      try self.credentials.saveConfiguration(oldRecoveryConfiguration, account: selected.credentialAccount)
                  } else { try self.credentials.remove(account: selected.credentialAccount) } },
                { try self.persistence.save(previous) }
            ])
        }, publish: { [self] in
            setupRecoveryRequired = false; setupRecoveryNeedsSupport = false
            suspendConnectionObservation(); resetTransport(preserveCompletedPreparation: !replacesMac)
            if replacesMac {
                controllerID = nil; selectedPrinterID = nil; lastConnectionError = nil
                nextConnectionRoute = .local; localRouteReevaluationPending = false
                setMessage(nil)
            }
            configuration = selected; savedTokenAvailable = true; reconnectAutomatically = true
            sessionToken = nil; reconnectConfiguration = selected; connectionIntentID = nil
            pendingCredentialPersistence = false; connectionRecovery = .stopped
        })
    }

    /// Manual fields/import may replace the Mac session or its target. Require
    /// the composed app-wide idle fence; GET-only recovery keeps using connect.
    func connectEditedConfiguration(_ selected: StudioControllerConfiguration, token: String, remember: Bool) async -> Bool {
        guard canYieldAutomaticRoute, automaticRouteChangeAllowed() || (configuration == nil && canPairWithPendingPrintReview(nil)) else {
            message = StudioSetupError.busy.localizedDescription; return false
        }
        let intent = UUID()
        await connect(configuration: selected, token: token, remember: remember, ownedIntent: intent)
        return connectionIntentID == intent && phase == .connected && configuration == selected
    }

    func connect(configuration selected: StudioControllerConfiguration, token: String, remember: Bool,
                 preservePairing: Bool = false, ownedIntent: UUID? = nil) async {
        guard printerScopeDigest == nil else { return }
        guard !setupRecoveryRequired else { message = setupRecoveryError.localizedDescription; return }
        guard !persistenceBroken else {
            message = "The saved state of the last attempt is unavailable. Reconnecting is blocked so unfinished commands are not lost."
            return
        }
        guard !isBusy else { message = StudioControllerError.busy.localizedDescription; return }
        guard attempt == nil || attempt?.configuration == selected else { message = StudioControllerError.unresolvedAttempt.localizedDescription; return }
        suspendConnectionObservation(); connectionIntentID = nil; sessionToken = nil; reconnectConfiguration = nil
        nextConnectionRoute = .local; localRouteReevaluationPending = false; homeSubnetWasLikely = nil
        resetTransport(preserveCompletedPreparation: preservePairing)
        isBusy = true; setPhase(.connecting); setMessage(nil); lastConnectionError = nil
        let g = generation
        do {
            let secret = try token.isEmpty ? credentials.read(account: selected.credentialAccount) : token
            guard let secret, !secret.isEmpty else { throw StudioControllerError.credentialsUnavailable }
            // Unremembered tokens remain in memory for this app session only.
            sessionToken = secret; reconnectConfiguration = selected; reconnectAutomatically = remember
            pendingCredentialPersistence = true
            connectionIntentID = ownedIntent ?? UUID()
            try await handshake(selected: selected, secret: secret, generation: g, automatic: preservePairing)
            try persistSessionCredential(selected, secret: secret, generation: g)
            guard generation == g else { return }
            setRecovery(.monitoring)
        } catch {
            guard generation == g else { return }
            setPhase(.unavailable); setMessage(safeMessage(error)); client?.invalidate(); client = nil
            statusUptime = nil; lastConnectionError = error
            if Self.isTransientConnectionError(error) { recordUnavailableRoute() }
            setRecovery(!persistenceBroken && Self.isTransientConnectionError(error) ? .reconnecting : .needsAttention)
        }
        if generation == g { setBusy(false) }
    }

    /// A newly committed pairing can report in the foreground even when its first
    /// printer is offline. Explicit Disconnect clears the saved reconnect preference.
    var canStartPairedMonitoring: Bool {
        configuration != nil && savedTokenAvailable && reconnectAutomatically == true &&
            connectionIntentID == nil && connectionRecovery == .stopped && phase == .disconnected &&
            !isBusy && !setupRecoveryRequired && !persistenceBroken
    }

    func startPairedMonitoring() {
        guard canStartPairedMonitoring else { return }
        reconnectConfiguration = configuration
        connectionIntentID = UUID()
    }

    /// Restores this paired transport only. It never prepares, reconciles,
    /// authorizes or resubmits an existing operation.
    func reconnectSavedConnection() async {
        if printerScopeDigest != nil {
            if scopeIsCurrent { await refresh() }
            else { await pairingOwner?.reconnectSavedConnection() }
            return
        }
        guard !setupRecoveryRequired else { message = setupRecoveryError.localizedDescription; return }
        guard let configuration else { return }
        if phase == .connected {
            if !statusIsFresh { await refresh() }
            return
        }
        await connect(configuration: configuration, token: sessionToken ?? "",
            remember: reconnectAutomatically != false || savedTokenAvailable, preservePairing: true)
    }
    var hasPairedConnection: Bool { configuration != nil && controllerID != nil && selectedPrinterID != nil }

    func disconnect() {
        suspendConnectionObservation(); connectionIntentID = nil; sessionToken = nil; reconnectConfiguration = nil
        reconnectAutomatically = false; setRecovery(.stopped); lastConnectionError = nil
        pendingCredentialPersistence = false
        nextConnectionRoute = .local; localRouteReevaluationPending = false
        resetTransport()
        if !persistenceBroken {
            do { try persist() }
            catch {
                persistenceBroken = true
                message = "Couldn't save the disconnect. Auto-reconnect is off until Polyform Slicer restarts; saved commands are kept."
            }
        }
    }
    /// Reset connection: forgets this Mac (its address, certificate pin and token, and which Mac
    /// and printer it was paired to), so setup can start again with any Mac. Print and command
    /// history stay as saved. Refused while any command is in flight or unresolved; nothing is
    /// sent to the Mac.
    func forgetPairing() throws {
        guard !persistenceBroken, canYieldAutomaticRoute else { throw StudioSetupError.busy }
        let selected = configuration
        suspendConnectionObservation(); connectionIntentID = nil; sessionToken = nil; reconnectConfiguration = nil
        lastConnectionError = nil; pendingCredentialPersistence = false
        nextConnectionRoute = .local; localRouteReevaluationPending = false
        resetTransport()
        let previous = (configuration, reconnectAutomatically, controllerID, selectedPrinterID)
        configuration = nil; reconnectAutomatically = nil; controllerID = nil; selectedPrinterID = nil
        do {
            try persist()
            if let selected {
                try credentials.remove(account: selected.credentialAccount)
                try credentials.saveConfiguration(nil, account: selected.credentialAccount)
            }
        } catch {
            (configuration, reconnectAutomatically, controllerID, selectedPrinterID) = previous
            try? persist()
            throw StudioSetupError.saveFailed
        }
        if savedTokenAvailable { savedTokenAvailable = false }
        setRecovery(.stopped); setMessage(nil)
    }
    /// Reset connection removed everything a paused setup had half-written.
    func setupRecoveryWasReset() {
        if setupRecoveryRequired { setupRecoveryRequired = false }
        if setupRecoveryNeedsSupport { setupRecoveryNeedsSupport = false }
        setRecovery(.stopped); setMessage(nil)
    }
    private func resetTransport(preserveCompletedPreparation: Bool = false) {
        handshakeBuild = nil
        registeredFleet = nil
        for child in additionalPrinters.values { child.retirePrinterScope() }
        homeMayBeOffLink = false
        clearMotionStatus()
        if motionActivityReceipt != nil { motionActivityReceipt = nil }
        let cameraCleanup = camera.stop()
        let retiredUnsubmittedPrint = pendingPrintSubmissionID != nil && attempt == nil && printOperationState == .checking
        // Connection recovery must not erase why the last final tap stopped.
        // A persisted command always takes precedence: its outcome may be
        // unknown, and must never be replaced by a local not-sent notice.
        let retainedPrintFailure = attempt == nil && (printOperationState == .notSent || printOperationState == .authorizationUnavailable)
            ? (printOperationState, printExplanation) : nil
        suspendedCompletedPreparation = preserveCompletedPreparation
            ? completedPreparation(preparedPrintBinding ?? suspendedCompletedPreparation) : nil
        generation = UUID(); jobObserverLease = nil; if lampCompletionObservationID != nil { lampCompletionObservationID = nil }; reviewGeneration = nil; reviewExpiryUptime = nil; client?.invalidate(afterCamera: cameraCleanup); client = nil
        // An undecided handshake race closes both of its clients now.
        routeRaceInFlight?.cancel(); routeRaceInFlight = nil
        connectionReadGeneration = nil; pendingPrintSubmissionID = nil; pendingDeviceControlReviewID = nil
        if reviewOperationState != nil { reviewOperationState = nil }
        reviewChoiceLifetime = nil
        let printOutcome: (state: PrintOperationState?, explanation: String?)
        if retiredUnsubmittedPrint {
            printOutcome = (.notSent, "The connection changed before the print request was submitted. Nothing was sent. Review the prepared print again.")
        } else if let retainedPrintFailure {
            printOutcome = retainedPrintFailure
        } else { printOutcome = (nil, nil) }
        if printOperationState != printOutcome.state { printOperationState = printOutcome.state }
        if printExplanation != printOutcome.explanation { printExplanation = printOutcome.explanation }
        preparedPrintBinding = nil
        if observedPrinterSerialSHA256 != nil { observedPrinterSerialSHA256 = nil }
        setPhase(.disconnected); setBusy(false); statusUptime = nil; lampExpiryUptime = nil; setLatency(nil)
        // Retain last status and any durable attempt, but never treat it as fresh.
    }
    func enteredBackground() {
        suspendConnectionObservation(); nextConnectionRoute = .local; localRouteReevaluationPending = false
        resetTransport(preserveCompletedPreparation: true)
    }

    func suspendConnectionObservation() {
        connectionObserverLease = nil; lastNetworkWake = nil; pendingNetworkWake = false
        wakeConnectionPoll()
    }

    private func wakeConnectionPoll() {
        let waiting = connectionPollWait
        connectionPollWait = nil
        waiting?.task.cancel()
    }

    private func waitForConnectionPoll(_ delay: TimeInterval) async throws {
        let id = UUID(), sleep = connectionPollSleep
        let task = Task { try await sleep(delay) }
        connectionPollWait = (id, task)
        defer { if connectionPollWait?.id == id { connectionPollWait = nil } }
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch is CancellationError {
            try Task.checkCancellation()
            guard connectionPollWait?.id != id else { throw CancellationError() }
        }
    }

    // The connection poll rewrites these every few seconds. An equal write to
    // a @Published value still re-renders every observer of this store, so
    // these write only real changes.
    private func setPhase(_ value: Phase) { if phase != value { phase = value } }
    private func setMessage(_ value: String?) { if message != value { message = value } }
    private func setBusy(_ value: Bool) { if isBusy != value { isBusy = value } }
    private func setRecovery(_ value: ConnectionRecovery) { if connectionRecovery != value { connectionRecovery = value } }
    private func setLatency(_ value: Int?) { if latencyMilliseconds != value { latencyMilliseconds = value } }
    private func setUsesRemoteAccess(_ value: Bool) {
        if connectionUsesRemoteAccess != value { connectionUsesRemoteAccess = value }
    }

    private static func isTransientConnectionError(_ error: Error) -> Bool {
        if (error as? StudioControllerError) == .unavailable { return true }
        if case .proxyUnavailable = error as? StudioRemoteAccessError { return true }
        let codes: Set<URLError.Code> = [.timedOut, .networkConnectionLost, .notConnectedToInternet,
            .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed]
        return (error as? URLError).map { codes.contains($0.code) } == true
    }

    private func handshake(selected: StudioControllerConfiguration, secret: String, generation g: UUID,
                           automatic: Bool, observationLease: UUID? = nil) async throws {
        let expectedController = automatic && configuration == selected ? controllerID : nil
        let expectedPrinter = automatic && configuration == selected ? selectedPrinterID : nil
        var api: any StudioControllerAPI
        let start: TimeInterval
        let health: StudioControllerHealth
        if let routeRace, let factory = makeAutomaticClient, nextConnectionRoute == .local {
            // Happy eyeballs: only health (a read-only GET) runs on either
            // route before one wins; the loser is invalidated first.
            let race = StudioControllerRouteRace(factory: { try await factory($0, selected, secret) },
                                                 isTransient: { Self.isTransientConnectionError($0) }, uptime: uptime)
            routeRaceInFlight = race; setUsesRemoteAccess(false)
            let winner: StudioControllerRouteRace.Winner
            do { winner = try await race.run(remoteDelay: routeRace.remoteDelay(selected.baseURL.host ?? ""), schedule: routeRace.schedule) }
            catch {
                if routeRaceInFlight === race { routeRaceInFlight = nil }
                guard generation == g, !Task.isCancelled,
                      observationLease == nil || observationLease == connectionObserverLease else { throw CancellationError() }
                // As one route at a time: after a rejected home peer the Mac's failure is what stands.
                setUsesRemoteAccess(race.localRejected)
                throw error
            }
            if routeRaceInFlight === race { routeRaceInFlight = nil }
            guard generation == g, !Task.isCancelled,
                  observationLease == nil || observationLease == connectionObserverLease else {
                winner.api.invalidate(); throw CancellationError()
            }
            api = winner.api; client = api; start = winner.started; health = winner.health
            setUsesRemoteAccess(winner.route == .remote)
        } else {
            api = try await makeConnectionClient(selected, secret, generation: g)
            guard generation == g, !Task.isCancelled,
                  observationLease == nil || observationLease == connectionObserverLease else {
                api.invalidate(); throw CancellationError()
            }
            client = api
            start = uptime()
            do { health = try await api.health() }
            catch {
                guard generation == g, !Task.isCancelled,
                      observationLease == nil || observationLease == connectionObserverLease else { throw CancellationError() }
                guard (error as? StudioControllerPeerError) == .rejectedBeforeAuthentication, !connectionUsesRemoteAccess,
                      let factory = makeAutomaticClient else { throw error }
                // Only this first health handshake may try the saved remote after
                // local TLS rejection. No HTTP response or command was accepted.
                // Retire the failed client, keep pins/identity, and require a real
                // remote candidate: absence must never retry the colliding address.
                api.invalidate(); client = nil
                setUsesRemoteAccess(true); nextConnectionRoute = .remote
                guard let remote = try await factory(.remote, selected, secret) else { throw error }
                guard generation == g, !Task.isCancelled,
                      observationLease == nil || observationLease == connectionObserverLease else {
                    remote.invalidate(); throw CancellationError()
                }
                api = remote; client = remote
                health = try await remote.health()
            }
        }
        guard generation == g, !Task.isCancelled,
              observationLease == nil || observationLease == connectionObserverLease else { throw CancellationError() }
        let report = try await api.status()
        let motionArrival = report.motion_control.map { _ in (date: now(), uptime: uptime()) }
        guard generation == g, !Task.isCancelled,
              observationLease == nil || observationLease == connectionObserverLease else { throw CancellationError() }
        guard health.api_version == 1, health.ok, report.api_version == 1,
              health.controller_id == report.controller_id,
              expectedController == nil || expectedController == health.controller_id,
              attempt == nil || attempt?.request.controller_id == health.controller_id else { throw StudioControllerError.invalidResponse }
        try StudioCompanionCompatibility.validate(health: health.companion_build, status: report.companion_build,
                                                  remote: connectionUsesRemoteAccess, protectedPairing: api.usesProtectedRemotePairing)
        let reportedPrinter = report.printer?.id ?? (report.chamber_light?.isValid == true ? report.chamber_light?.printer_id : nil)
        guard expectedPrinter == nil || reportedPrinter == nil || expectedPrinter == reportedPrinter else {
            throw StudioControllerError.invalidResponse
        }
        if configuration != selected { configuration = selected }
        controllerID = health.controller_id; selectionSession = report.session_id
        handshakeBuild = health.companion_build
        recordInvitationActivity(report, taskActive: Self.taskBlocksInvitation(report))
        selectedPrinterID = reportedPrinter ?? expectedPrinter
        status = report; statusUptime = uptime(); acceptPrinterIdentity(report); acceptLampStatus(report); acceptTaskControlStatus(report); acceptObservedPrint(report)
        setLatency(max(0, Int((uptime() - start) * 1000)))
        do { try persist() } catch { persistenceBroken = true; throw error }
        if automatic, let retained = completedPreparation(suspendedCompletedPreparation), retained.configuration == selected,
           retained.request.controller_id == health.controller_id, retained.request.session_id == report.session_id,
           retained.request.printer_id == selectedPrinterID {
            preparedPrintBinding = .init(generation: g, configuration: retained.configuration,
                package: retained.package, request: retained.request)
        }
        suspendedCompletedPreparation = nil
        homeSubnetWasLikely = routeRace?.localRouteLikely(selected.baseURL.host ?? "")
        setPhase(.connected); lastConnectionError = nil
        acceptMotionStatus(report, arrival: motionArrival)
        await observeTaskControl(using: api, generation: g)
        setMessage(attempt != nil ? StudioControllerError.unresolvedAttempt.localizedDescription
            : report.printer == nil ? Self.missingPrinterGuidance : report.companion_build?.displayName)
    }

    /// Foreground-only supervision. This method can call health/status GETs;
    /// it cannot upload, prepare, review, authorize or submit a command.
    func maintainConnection() async {
        guard !setupRecoveryRequired else { return }
        guard let intent = connectionIntentID, let selected = reconnectConfiguration,
              !persistenceBroken, connectionObserverLease == nil, !Task.isCancelled else { return }
        requestLocalRouteReevaluation()
        let lease = UUID(); connectionObserverLease = lease
        defer {
            if connectionObserverLease == lease {
                connectionObserverLease = nil
                pendingNetworkWake = false
            }
        }
        var consecutiveFailures = 0
        while connectionIntentID == intent, connectionObserverLease == lease, !Task.isCancelled, !persistenceBroken {
            var delay: TimeInterval = 5
            if homeMayBeOffLink, !connectionUsesRemoteAccess, phase == .connected,
               canYieldAutomaticRoute, automaticRouteChangeAllowed() {
                homeMayBeOffLink = false
                if routeRace?.localRouteLikely(selected.baseURL.host ?? "") == false {
                    nextConnectionRoute = .local
                    resetTransport(preserveCompletedPreparation: true)
                }
            }
            if localRouteReevaluationPending, connectionUsesRemoteAccess, phase == .connected,
               canYieldAutomaticRoute, automaticRouteChangeAllowed(),
               lastLocalRouteReevaluation.map({ uptime() - $0 >= 10 }) ?? true {
                lastLocalRouteReevaluation = uptime()
                // Away from home (an address on no current subnet) a network
                // change cannot bring the home route back: keep the working
                // Mac session and look again in 10 s while the request stands.
                if routeRace?.localRouteLikely(selected.baseURL.host ?? "") != false {
                    localRouteReevaluationPending = false
                    nextConnectionRoute = .local
                    resetTransport(preserveCompletedPreparation: true)
                }
            }
            if isBusy || pendingPrintSubmissionID != nil || pendingDeviceControlReviewID != nil { delay = 1 }
            else {
                let wasMonitoring = client != nil && phase == .connected
                let g: UUID
                if !wasMonitoring {
                    if let failure = lastConnectionError, !Self.isTransientConnectionError(failure) {
                        setRecovery(.needsAttention); return
                    }
                    resetTransport(preserveCompletedPreparation: true); g = generation; isBusy = true; setPhase(.connecting)
                    setRecovery(.reconnecting)
                } else { g = generation; isBusy = true; connectionReadGeneration = g }
                defer { if connectionReadGeneration == g { connectionReadGeneration = nil } }
                do {
                    if let api = client, phase == .connected {
                        try await refresh(using: api, generation: g, observationLease: lease)
                        // A new helper session expires old preparation/review
                        // bindings. Re-handshake on the next read-only cycle.
                        if status?.session_id != selectionSession ||
                            (status?.printer?.id != nil && status?.printer?.id != selectedPrinterID) {
                            resetTransport(preserveCompletedPreparation: true); delay = 1
                        }
                    } else {
                        let secret = try sessionToken ?? credentials.read(account: selected.credentialAccount)
                        guard let secret, !secret.isEmpty else { throw StudioControllerError.credentialsUnavailable }
                        try await handshake(selected: selected, secret: secret, generation: g, automatic: true, observationLease: lease)
                        guard connectionIntentID == intent, connectionObserverLease == lease else { throw CancellationError() }
                        try persistSessionCredential(selected, secret: secret, generation: g)
                    }
                    guard connectionIntentID == intent, connectionObserverLease == lease, !Task.isCancelled else {
                        if generation == g { setBusy(false) }; return
                    }
                    consecutiveFailures = 0; setRecovery(client == nil ? .reconnecting : .monitoring)
                } catch {
                    guard generation == g else { return }
                    guard connectionIntentID == intent, connectionObserverLease == lease,
                          !Task.isCancelled, !(error is CancellationError) else { setBusy(false); return }
                    client?.invalidate(); client = nil; statusUptime = nil; setPhase(.unavailable)
                    setMessage(safeMessage(error)); lastConnectionError = error
                    if !Self.isTransientConnectionError(error) || persistenceBroken {
                        setBusy(false); setRecovery(.needsAttention); return
                    }
                    recordUnavailableRoute()
                    setRecovery(.reconnecting)
                    if wasMonitoring {
                        // This is the first confirmed loss of an established
                        // session. Repair now; back off if the handshake fails.
                        delay = 0
                    } else {
                        delay = [1.0, 2.0, 5.0, 10.0, 30.0][min(consecutiveFailures, 4)]
                        consecutiveFailures += 1
                    }
                }
                if generation == g { setBusy(false) }
            }
            if pendingNetworkWake {
                // The current read or handshake has finished. Run the usual
                // route and operation checks before deciding what to do next.
                pendingNetworkWake = false
                lastNetworkWake = uptime()
                continue
            }
            do { if delay > 0 { try await waitForConnectionPoll(delay) } }
            catch { return }
        }
    }

    var statusIsFresh: Bool {
        guard scopeIsCurrent, printerBindingPermitsActions, phase == .connected, let stamp = statusUptime, (0...15).contains(uptime() - stamp),
              let report = status, report.controller_id == controllerID,
              report.session_id == selectionSession, report.printer?.id == selectedPrinterID,
              report.worker.connected, let age = report.worker.heartbeat_age_seconds,
              age.isFinite, (0...15).contains(age), let printer = report.printer else { return false }
        return (-5...30).contains(now().timeIntervalSince(printer.observed_at))
    }
    private func acceptLampStatus(_ report: StudioControllerStatus) {
        guard let lamp = report.chamber_light, lamp.isValid,
              report.printer == nil || report.printer?.id == lamp.printer_id else {
            lampExpiryUptime = nil; lastLampObservation = nil; return
        }
        let age = now().timeIntervalSince(lamp.observed_at)
        guard age.isFinite, age >= -5, age < 15 else { lampExpiryUptime = nil; return }
        let expires = uptime() + min(15, 15 - max(0, age))
        if lastLampObservation == lamp, let original = lampExpiryUptime { lampExpiryUptime = min(original, expires) }
        else { lampExpiryUptime = expires }
        lastLampObservation = lamp
        if let name = lamp.verifiedName, report.controller_id == controllerID, report.session_id == selectionSession,
           lamp.printer_id == selectedPrinterID {
            lampNameBinding = (report.controller_id, report.session_id, lamp.printer_id, name)
        }
    }
    var lampObservation: StudioControllerChamberLight? {
        guard attempt?.request.kind != .setChamberLight || attempt?.job?.state != .uncertain,
              phase == .connected, let report = status, report.controller_id == controllerID,
              report.session_id == selectionSession, report.worker.connected,
              let heartbeat = report.worker.heartbeat_age_seconds, heartbeat.isFinite, (0...15).contains(heartbeat),
              let lamp = report.chamber_light, lamp.isValid,
              lamp.printer_id == selectedPrinterID, report.printer == nil || report.printer?.id == lamp.printer_id,
              let received = statusUptime, (0...15).contains(uptime() - received),
              let expires = lampExpiryUptime, uptime() < expires else { return nil }
        return lamp
    }
    private var lampRequestReady: Bool {
        printerBindingPermitsActions && !persistenceBroken && attempt == nil && lampObservation != nil && status?.capabilities["set_chamber_light"] == true
    }
    var canSetChamberLight: Bool { !isBusy && lampRequestReady }
    var lampRequestPending: Bool { attempt?.request.kind == .setChamberLight && attempt?.job?.state.isTerminal != true }
    /// Display identity may outlive the light-state lease only in this same
    /// selected status. It never renews Lamp freshness or command eligibility.
    var lampPrinterName: String? {
        guard phase == .connected, let report = status, report.controller_id == controllerID,
              report.session_id == selectionSession else { return nil }
        func bounded(_ text: String) -> String? {
            !text.isEmpty && text.utf8.count <= 128 && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
                && !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) ? text : nil
        }
        if let printer = report.printer, printer.id == selectedPrinterID { return bounded(printer.name) }
        guard report.printer == nil, let name = lampNameBinding, name.controller == report.controller_id,
              name.session == report.session_id, name.printer == selectedPrinterID,
              report.chamber_light?.printer_id == name.printer else { return nil }
        return name.name
    }
    private var freshLampAcknowledgmentContext: StudioControllerLampAcknowledgmentContext? {
        guard printerBindingPermitsActions, !persistenceBroken, phase == .connected, let report = status, report.controller_id == controllerID,
              report.session_id == selectionSession, report.worker.connected,
              let heartbeat = report.worker.heartbeat_age_seconds, heartbeat.isFinite, (0...15).contains(heartbeat),
              let lamp = report.chamber_light, lamp.isValid, lamp.printer_id == selectedPrinterID,
              report.printer == nil || report.printer?.id == lamp.printer_id,
              let received = statusUptime, (0...15).contains(uptime() - received),
              let expires = lampExpiryUptime, uptime() < expires,
              report.capabilities["set_chamber_light"] == true else { return nil }
        return .init(controller_id: report.controller_id, session_id: report.session_id, printer_id: lamp.printer_id)
    }
    var canAcknowledgeChamberLight: Bool {
        guard !isBusy, !persistenceBroken, phase == .connected, client != nil, let attempt,
              attempt.request.kind == .setChamberLight, attempt.job?.state == .uncertain,
              configuration == attempt.configuration, controllerID == attempt.request.controller_id else { return false }
        if let pending = lampAcknowledgmentPending { return pending.matches(attempt) }
        // This is eligibility for an explicit metadata check, not freshness or
        // On/Off authority. Unknown input deliberately retired the live lease.
        // The method acquires and rechecks fresh status before its one POST.
        guard let report = status, report.controller_id == attempt.request.controller_id,
              report.session_id == selectionSession, selectedPrinterID == attempt.request.printer_id,
              report.printer == nil || report.printer?.id == attempt.request.printer_id else { return false }
        return true
    }
    /// Explicit read-only metadata continuation. A pending POST is never
    /// replayed: every subsequent call uses GET of the original command UUID.
    func acknowledgeChamberLight() async {
        guard canAcknowledgeChamberLight, let api = client, let original = attempt else { return }
        let g = generation; isBusy = true
        defer { if generation == g { isBusy = false } }
        var submittedAcknowledgment: StudioControllerLampAcknowledgmentPending?
        do {
            if let pending = lampAcknowledgmentPending {
                let job = try await api.job(id: original.request.id)
                guard generation == g, !Task.isCancelled, attempt == original,
                      lampAcknowledgmentPending == pending, configuration == original.configuration else { throw CancellationError() }
                guard job.lamp_acknowledgment != nil else { throw StudioControllerError.unresolvedAttempt }
                try finishLampAcknowledgment(job, original: pending.originalAttempt, context: pending.context)
            } else {
                try await refresh(using: api, generation: g)
                guard generation == g, !Task.isCancelled, attempt == original, configuration == original.configuration,
                      let context = freshLampAcknowledgmentContext, context.controller_id == original.request.controller_id,
                      context.printer_id == original.request.printer_id else { throw StudioControllerError.staleStatus }
                let pending = StudioControllerLampAcknowledgmentPending(originalAttempt: original, context: context)
                guard pending.isValid else { throw StudioControllerError.invalidResponse }
                lampAcknowledgmentPending = pending
                do { try persist() } catch { persistenceBroken = true; throw error }
                // Persist the exact metadata intent before the sole POST.
                submittedAcknowledgment = pending
                let response = try await api.acknowledgeChamberLight(id: original.request.id, controllerID: context.controller_id,
                    sessionID: context.session_id, printerID: context.printer_id)
                guard generation == g, !Task.isCancelled, attempt == original, lampAcknowledgmentPending == pending,
                      configuration == original.configuration, controllerID == context.controller_id,
                      selectionSession == context.session_id, selectedPrinterID == context.printer_id,
                      response.matches(id: original.request.id, context: context),
                      let proof = response.job.lamp_acknowledgment,
                      (-5..<15).contains(now().timeIntervalSince(proof.observed_at)) else { throw StudioControllerError.invalidResponse }
                try finishLampAcknowledgment(response.job, original: original, context: context)
            }
            // Saved proof is history only. One separate status GET can acquire
            // current freshness; acknowledgment timestamps are never published.
            try await refresh(using: api, generation: g)
        } catch {
            // Only a definite rejection of this invocation's POST permits a
            // later explicit check. GET failures and ambiguous replies retain
            // the saved marker and can only recover through the same job GET.
            if generation == g, !Task.isCancelled, attempt == original,
               configuration == original.configuration, let submitted = submittedAcknowledgment,
               lampAcknowledgmentPending == submitted,
               let rejection = error as? StudioControllerError,
               [.rejected, .denied, .notFound].contains(rejection) {
                lampAcknowledgmentPending = nil
                do { try persist() } catch {
                    lampAcknowledgmentPending = submitted
                    persistenceBroken = true
                }
            }
            if generation == g {
                lampMessage = lampAcknowledgmentPending != nil
                    ? "Light check reply unavailable. Check this same request; its acknowledgment will not be submitted again."
                    : "Light check unavailable. The prior lamp request remains unconfirmed."
            }
        }
    }
    private func finishLampAcknowledgment(_ job: StudioControllerJob, original: StudioControllerAttempt,
                                          context: StudioControllerLampAcknowledgmentContext) throws {
        guard attempt == original, original.request.kind == .setChamberLight, original.job?.state == .uncertain,
              job.hasValidLampAcknowledgment(for: original.request, context: context),
              job.withoutLampAcknowledgment == original.job,
              let proof = job.lamp_acknowledgment, proof.acknowledged_at <= now().addingTimeInterval(5) else {
            throw StudioControllerError.invalidResponse
        }
        let history = StudioControllerAcknowledgedLampAttempt(originalAttempt: original, acknowledgment: proof)
        guard history.isValid else { throw StudioControllerError.invalidResponse }
        let previousHistory = acknowledgedLampAttempt, previousPending = lampAcknowledgmentPending
        acknowledgedLampAttempt = history; lastJob = original.job; attempt = nil; lampAcknowledgmentPending = nil
        lampExpiryUptime = nil; lastLampObservation = nil
        do { try persist() } catch {
            attempt = original; acknowledgedLampAttempt = previousHistory; lampAcknowledgmentPending = previousPending
            persistenceBroken = true; throw error
        }
        lampMessage = "Prior lamp request remains unconfirmed. Studio-reported state was checked; you can continue."
        message = lampMessage
    }
    var lampOutcomeText: String? {
        if let lampMessage { return lampMessage }
        if attempt?.request.kind == .setChamberLight { return attempt?.job?.outcomeTitle ?? "Lamp reply unavailable. Check this request; it will not be sent again." }
        if let history = acknowledgedLampAttempt, history.originalAttempt.job?.id == lastJob?.id {
            return "Prior lamp request unconfirmed · checked Studio state " + (history.acknowledgment.state == "on" ? "On" : "Off") + " (history)"
        }
        return lastJob?.kind == .setChamberLight ? lastJob?.outcomeTitle : nil
    }
    func setChamberLight(on: Bool) async {
        guard !isBusy, let api = client else { return }
        isBusy = true; let g = generation; lampMessage = "Checking chamber light"
        defer { if generation == g { isBusy = false } }
        do {
            try await refresh(using: api, generation: g)
            guard generation == g, !Task.isCancelled, lampRequestReady, let report = status, let lamp = lampObservation
            else { throw StudioControllerError.staleStatus }
            let request = StudioControllerRequest(id: UUID(), kind: .setChamberLight, controller_id: report.controller_id,
                session_id: report.session_id, printer_id: lamp.printer_id, parameters: ["on": .bool(on)], artifact_id: nil)
            lampMessage = "Submitting lamp request"
            try await submit(request, using: api, generation: g)
            if generation == g {
                lampMessage = nil
                if attempt == nil { try await refresh(using: api, generation: g) }
            }
        } catch {
            if generation == g { lampMessage = attempt?.request.kind == .setChamberLight
                ? "Lamp outcome unknown. Check this request; it will not be sent again."
                : (attempt != nil ? "An existing command needs reconciliation before changing the lamp." : "Light request was not sent. Refresh your computer's status and check the selected printer.") }
        }
    }

    func canSend(_ kind: StudioControllerCommand) -> Bool {
        if kind == .setChamberLight { return canSetChamberLight }
        if kind == .print {
            guard !isBusy, let package = preparedPrintBinding?.package,
                  case .integer(let plate)? = preparedPrintBinding?.request.parameters["plate_index"] else { return false }
            return (try? printBinding(package: package, plateIndex: Int(plate), currentRevision: package.revision)) != nil
        }
        guard !isBusy, !persistenceBroken, attempt == nil, statusIsFresh,
              status?.capabilities[kind.rawValue] == true, let printer = status?.printer else { return false }
        if !kind.requiresIdleCloudPrinter { return true }
        return printer.state == "idle" && printer.cloud_connected == true
    }
    var blockingReason: String {
        if attempt != nil { return "A previous command needs reconciliation." }
        if !statusIsFresh { return "Fresh worker and printer status is required." }
        if status?.printer?.cloud_connected != true { return "Cloud connectivity has not been confirmed." }
        if status?.printer?.state != "idle" { return "The selected printer must be idle." }
        return "Each action must be enabled on your computer first."
    }

    func refresh() async { _ = await readCurrentStatus() }

    /// A Print sheet refresh waits for a concurrent status poll, then makes
    /// its own read. A busy command, failed read or replaced connection never
    /// counts as a successful recheck of the previous printer.
    func refreshPrintStatus() async -> Bool {
        if printerScopeDigest != nil, !scopeIsCurrent, let owner = pairingOwner {
            _ = await owner.refreshPrintStatus()
            guard !Task.isCancelled else { return false }
            owner.refreshPrinterViews()
        }
        guard scopeIsCurrent else { return false }
        let g = generation, session = selectionSession, serial = status?.printer?.identity?.serial_sha256
        let subscription = status?.printer_model_subscription?.session_id
        let until = ContinuousClock.now + .seconds(20)
        while generation == g && isReadOnlyObservationOnly {
            guard ContinuousClock.now < until else { return false }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        guard generation == g, !Task.isCancelled, ContinuousClock.now < until, await readCurrentStatus() else { return false }
        return generation == g && !Task.isCancelled && ContinuousClock.now < until &&
            statusIsFresh && selectionSession == session && status?.printer?.identity?.serial_sha256 == serial &&
            status?.printer_model_subscription?.session_id == subscription
    }

    private func readCurrentStatus() async -> Bool {
        guard !isBusy, pendingPrintSubmissionID == nil, pendingDeviceControlReviewID == nil, let api = client else { return false }
        isBusy = true; let g = generation
        connectionReadGeneration = g
        defer { if generation == g { isBusy = false; connectionReadGeneration = nil } }
        do {
            try await refresh(using: api, generation: g)
            return generation == g && !Task.isCancelled
        } catch {
            if generation == g, !Task.isCancelled {
                statusUptime = nil; setMessage(safeMessage(error)); lastConnectionError = error
                client?.invalidate(); client = nil; setPhase(.unavailable)
                if Self.isTransientConnectionError(error) {
                    recordUnavailableRoute()
                    setRecovery(.reconnecting)
                    wakeConnectionPoll()
                } else {
                    setRecovery(.needsAttention)
                }
            }
            return false
        }
    }
    /// One owner-confirmed append-only review. This method only submits the
    /// review and reads status. It never resumes a print or repeats movement.
    func acknowledgePreviousMotion(_ reviewed: StudioControllerMotionReviewContext, expectedPrinterSerialSHA256: String) async -> String {
        let link = StudioControllerRemotePrintLink(self)
        guard !isBusy, pendingPrintSubmissionID == nil, pendingDeviceControlReviewID == nil,
              let api = client, let clientInstanceID,
              link.remoteMotionReviewForPrinter(expectedPrinterSerialSHA256) == reviewed else {
            return "The connection or previous action changed. Check the current status and review again."
        }
        let g = generation
        let confirmation = StudioControllerMotionAcknowledgment(context: reviewed, clientInstanceID: clientInstanceID)
        isBusy = true; statusUptime = nil
        defer { if generation == g { isBusy = false } }
        var accepted = false
        do {
            let reply = try await api.acknowledgeMotion(confirmation)
            guard reply.matches(confirmation) else { throw StudioControllerError.invalidResponse }
            accepted = true
        } catch {
            // A lost reply may still have saved the review. Never POST again:
            // refresh the status below and leave a new Print tap to the owner.
        }
        guard generation == g, !Task.isCancelled else {
            return "The connection changed during the review. Check the current status before printing."
        }
        do { try await refresh(using: api, generation: g) }
        catch {
            guard generation == g else { return "The connection changed during the review. Check the current status before printing." }
            statusUptime = nil
            return "Your computer's current status couldn't be read. Check again before printing; the review was not sent again."
        }
        guard generation == g, transportIsFresh,
              status?.lan_print?.printer_serial_sha256 == expectedPrinterSerialSHA256 else {
            return "The connection or printer changed. Reconnect and check the current status before printing."
        }
        if status?.lan_print?.admission_blocker == nil, status?.lan_print?.unreadable == false {
            return accepted ? "Review saved. Check the print setup, then tap Print when you're ready." :
                "Your computer no longer reports the previous-action issue. Check the print setup, then tap Print when you're ready."
        }
        return accepted ? "Review saved. Your computer still reports an issue that needs attention before printing." :
            "The review couldn't be confirmed. Your computer's status was checked; review the current issue before trying again."
    }

    private func refresh(using api: any StudioControllerAPI, generation g: UUID, observationLease: UUID? = nil) async throws {
        let start = uptime(); var report = try await api.status()
        let motionArrival = report.motion_control.map { _ in (date: now(), uptime: uptime()) }
        guard generation == g, !Task.isCancelled,
              observationLease == nil || observationLease == connectionObserverLease else { throw CancellationError() }
        if report.controller_id != controllerID || report.session_id != selectionSession || report.companion_build != handshakeBuild {
            handshakeBuild = nil
        }
        guard report.api_version == 1, report.controller_id == controllerID else { throw StudioControllerError.invalidResponse }
        let taskActive = Self.taskBlocksInvitation(report)
        if printerScopeDigest != nil {
            guard scopeIsCurrent, let printerScope, printerScope.matches(report),
                  report.printer == nil || selectedPrinterID == nil || selectedPrinterID == report.printer?.id
            else { throw StudioControllerError.invalidResponse }
            // Do not grant primary-only control, camera or bridge capabilities
            // merely because a scoped status includes them.
            var local = StudioControllerStatus(api_version: 1, controller_id: report.controller_id,
                session_id: report.session_id, worker: report.worker, capabilities: [:], printer: report.printer,
                lan_print: report.lan_print, printer_storage: report.printer_storage)
            local.printer_model_subscription = report.printer_model_subscription
            local.printer_model_evidence = report.printer_model_evidence
            local.companion_build = report.companion_build
            report = local
            if let printer = report.printer { selectedPrinterID = printer.id }
            setPhase(.connected)
        }
        // The status itself changes every poll (worker heartbeat age); the
        // values around it publish only when they change.
        recordInvitationActivity(report, taskActive: taskActive)
        status = report; statusUptime = uptime(); acceptPrinterIdentity(report); acceptLampStatus(report); acceptTaskControlStatus(report); acceptObservedPrint(report); setLatency(max(0, Int((uptime() - start) * 1000)))
        acceptMotionStatus(report, arrival: motionArrival)
        if attempt != nil {
            setMessage(StudioControllerError.unresolvedAttempt.localizedDescription)
        } else if report.session_id == selectionSession, report.printer == nil {
            setMessage(preparedPrintBinding != nil
                ? "Fresh printer observation is unavailable. Reviewing the completed preparation can request a new observation."
                : Self.missingPrinterGuidance)
        } else if report.session_id != selectionSession || report.printer?.id != selectedPrinterID {
            setMessage("The connection to your computer or the selected printer changed. Reconnect before sending commands.")
        } else { setMessage(nil) }
        await observeTaskControl(using: api, generation: g)
    }
    private func requireReady(_ kind: StudioControllerCommand) throws -> StudioControllerStatus {
        try requireModelIdentity(kind)
        guard kind != .print else { throw StudioControllerError.printUnqualified }
        guard !persistenceBroken, attempt == nil else { throw StudioControllerError.unresolvedAttempt }
        guard statusIsFresh, let report = status, report.capabilities[kind.rawValue] == true,
              let printer = report.printer else { throw StudioControllerError.staleStatus }
        guard !kind.requiresIdleCloudPrinter || (printer.state == "idle" && printer.cloud_connected == true) else { throw StudioControllerError.staleStatus }
        return report
    }

    /// Wait only for read-only observation to catch up. Never re-upload, submit
    /// a job twice, change the selected target, or relax the freshness bounds.
    private func preparationReady(using api: any StudioControllerAPI, generation g: UUID,
                                  stage: String) async throws -> StudioControllerStatus {
        for index in 0..<6 {
            guard generation == g, !Task.isCancelled else { throw CancellationError() }
            try await refresh(using: api, generation: g)
            guard generation == g, !Task.isCancelled else { throw CancellationError() }
            do { return try requireReady(.preparePrint) }
            catch StudioControllerError.staleStatus {
                recordPreparationReadiness(stage: stage)
                // An actual changed identity/session must be re-paired through
                // normal recovery. A fresh but unsupported capability is final.
                guard index < 5, !statusIsFresh, let report = status,
                      report.controller_id == controllerID, report.session_id == selectionSession,
                      report.printer == nil || report.printer?.id == selectedPrinterID,
                      printerIdentityMatchesMonitoring != false else { throw StudioControllerError.staleStatus }
                message = "Waiting for a fresh printer check…"
                try await preparationPollSleep(2)
            }
        }
        throw StudioControllerError.staleStatus
    }

    /// Explicit owner-device XCTest diagnostics contain only predicate results
    /// and ages. Normal application launches never write this verification file.
    private func recordPreparationReadiness(stage: String) {
        guard ProcessInfo.processInfo.environment["STUDIO_OWNER_PRINT_READINESS_TRACE"] == "1" else { return }
        var value: [String: Any] = ["stage": stage, "connected": phase == .connected,
            "controller_matches": status?.controller_id == controllerID,
            "session_matches": status?.session_id == selectionSession,
            "printer_matches": status?.printer?.id == selectedPrinterID,
            "expected_serial_present": expectedPrinterSerialSHA256 != nil,
            "observed_serial_present": observedPrinterSerialSHA256 != nil,
            "serial_matches": printerBindingPermitsActions,
            "worker_connected": status?.worker.connected == true,
            "prepare_capability": status?.capabilities["prepare_print"] == true]
        if let stamp = statusUptime { value["receipt_age"] = uptime() - stamp }
        if let age = status?.worker.heartbeat_age_seconds, age.isFinite { value["heartbeat_age"] = age }
        if let printer = status?.printer { value["observation_age"] = now().timeIntervalSince(printer.observed_at) }
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioVerification", isDirectory: true)
        let file = folder.appendingPathComponent("owner-print-readiness.json")
        var records = ((try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[String: Any]]) ?? []
        guard records.count < 64 else { return }
        records.append(value)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let bytes = try? JSONSerialization.data(withJSONObject: records, options: [.sortedKeys]) {
            try? bytes.write(to: file, options: [.atomic, .completeFileProtection])
        }
    }

    private func clearMotionStatus() {
        motionStatusReceipt = nil; motionStatusAvailable = false; motionSnapshotInvalidated = false
        motionReviewDates = [:]
    }

    private func motionResolutionDate(for binding: StudioDeviceControlModels.PrinterBinding) -> Date? {
        resolvedMotionHistory.last.flatMap { archived in
            guard archived.configuration == binding.configuration, archived.request.controller_id == binding.controllerID,
                  archived.request.printer_id == binding.printerID, archived.motionSerialSHA256 == binding.serialSHA256
            else { return nil }
            return archived.job?.motion_resolution?.resolved_at
        }
    }

    private func acceptMotionStatus(_ report: StudioControllerStatus, arrival: (date: Date, uptime: TimeInterval)?) {
        defer {
            restoreMotionActivityIfNeeded()
            if let receipt = motionActivityReceipt, !motionActivityMatchesCurrentContext(receipt) { motionActivityReceipt = nil }
        }
        motionStatusAvailable = false
        guard let value = report.motion_control, let arrival,
              let binding = captureDeviceControlBinding(),
              value.printer_id == binding.printerID, value.serial_sha256 == binding.serialSHA256 else { return }
        if let original = motionStatusReceipt {
            let old = original.status
            let sameSource = old.provider_id == value.provider_id && old.adapter_session_id == value.adapter_session_id
            if sameSource, old.snapshot_id == value.snapshot_id {
                guard !motionSnapshotInvalidated, original.binding == binding, old == value else {
                    motionSnapshotInvalidated = true; return
                }
                motionStatusAvailable = true // Keep the original arrival clocks.
                return
            }
            if sameSource {
                guard value.revision > old.revision, value.observed_at >= old.observed_at else {
                    motionSnapshotInvalidated = true; return
                }
            }
        }
        guard let receipt = value.receipt(binding: binding, receivedAt: arrival.date, receivedUptime: arrival.uptime) else { return }
        motionReviewDates = motionReviewDates.filter { arrival.date.timeIntervalSince($0.value.date) <= 30 }
        if motionReviewDates.count >= 32, let oldest = motionReviewDates.min(by: { $0.value.date < $1.value.date })?.key {
            motionReviewDates.removeValue(forKey: oldest)
        }
        motionReviewDates[value.snapshot_id] = (.init(providerID: value.provider_id, adapterSessionID: value.adapter_session_id,
            selectionGeneration: value.selection_generation, hardwareGeneration: value.hardware_generation, snapshotID: value.snapshot_id), value.observed_at)
        motionStatusReceipt = receipt; motionSnapshotInvalidated = false; motionStatusAvailable = true
    }

    /// Routine delivery feedback lasts five seconds; failures and uncertainty
    /// remain until a newer submitted action or a changed connection/source.
    var currentMotionActivity: MotionActivity? {
        guard let receipt = motionActivityReceipt, statusIsFresh,
              captureDeviceControlBinding() == receipt.binding,
              motionActivityMatchesCurrentContext(receipt) else { return nil }
        let age = uptime() - receipt.activity.observedUptime
        guard age.isFinite, age >= 0 else { return nil }
        if let state = receipt.activity.attempt.job?.state, state == .delivered || state == .succeeded,
           age >= 5 { return nil }
        return receipt.activity
    }

    private func motionActivityMatchesCurrentContext(_ receipt: MotionActivityReceipt) -> Bool {
        let binding = receipt.binding
        guard generation == binding.selectionGeneration, configuration == binding.configuration,
              controllerID == binding.controllerID, selectionSession == binding.sessionID,
              selectedPrinterID == binding.printerID, let report = status,
              report.controller_id == binding.controllerID, report.session_id == binding.sessionID,
              report.printer?.id == binding.printerID, report.printer?.identity?.isValid == true,
              report.printer?.identity?.serial_sha256 == binding.serialSHA256,
              expectedPrinterSerialSHA256 == nil || expectedPrinterSerialSHA256 == binding.serialSHA256,
              let reference = receipt.activity.attempt.request.motion_review else { return false }
        // Missing optional motion metadata cannot establish a new source or
        // erase an already bound command failure. It grants no availability.
        guard let source = report.motion_control else { return true }
        return source.provider_id == reference.provider_id && source.adapter_session_id == reference.adapter_session_id
            && source.selection_generation == reference.selection_generation && source.hardware_generation == reference.hardware_generation
            && source.printer_id == binding.printerID && source.serial_sha256 == binding.serialSHA256
    }

    private func restoreMotionActivityIfNeeded() {
        guard let requestID = motionActivityRestoreRequest, statusIsFresh, status?.motion_control != nil,
              let restored = attempt, restored.request.id == requestID else { return }
        // The first fresh source either binds this historical uncertainty or
        // retires it; a later return to an old selection cannot resurrect it.
        beginMotionActivity(restored, isSubmitting: false)
    }

    private func beginMotionActivity(_ submitted: StudioControllerAttempt, isSubmitting: Bool = true) {
        motionActivityReceipt = nil
        motionActivityRestoreRequest = nil
        guard [.home, .jog].contains(submitted.request.kind), let binding = captureDeviceControlBinding(),
              submitted.configuration == binding.configuration, submitted.motionSerialSHA256 == binding.serialSHA256,
              submitted.request.controller_id == binding.controllerID, submitted.request.session_id == binding.sessionID,
              submitted.request.printer_id == binding.printerID else { return }
        let receipt = MotionActivityReceipt(activity: .init(attempt: submitted, isSubmitting: isSubmitting, observedUptime: uptime()), binding: binding)
        if motionActivityMatchesCurrentContext(receipt) { motionActivityReceipt = receipt }
    }

    private func finishMotionActivitySubmission(_ request: StudioControllerRequest) {
        guard let receipt = motionActivityReceipt, receipt.activity.attempt.request == request,
              receipt.activity.isSubmitting else { return }
        motionActivityReceipt = .init(activity: .init(attempt: receipt.activity.attempt, isSubmitting: false,
            observedUptime: uptime()), binding: receipt.binding)
    }

    private func acceptMotionActivity(_ job: StudioControllerJob, for request: StudioControllerRequest) {
        guard let receipt = motionActivityReceipt, receipt.activity.attempt.request == request else { return }
        var accepted = receipt.activity.attempt; accepted.job = job
        guard accepted != receipt.activity.attempt || receipt.activity.isSubmitting else { return }
        motionActivityReceipt = .init(activity: .init(attempt: accepted, isSubmitting: false, observedUptime: uptime()), binding: receipt.binding)
    }

    var currentMotionSnapshot: StudioDeviceControlModels.MotionSnapshot? {
        guard motionStatusAvailable, !motionSnapshotInvalidated, let receipt = motionStatusReceipt,
              let binding = captureDeviceControlBinding(), status?.motion_control == receipt.status else { return nil }
        if let resolved = motionResolutionDate(for: binding), receipt.status.observed_at <= resolved { return nil }
        return receipt.project(binding: binding, now: now(), uptime: uptime(), capabilities: status?.capabilities ?? [:])
    }

    var motionControlReadiness: StudioDeviceControlModels.Readiness {
        if attempt != nil || taskControlAttempt?.isUnresolved == true { return .unresolvedRequest }
        if modelIdentityChangeBlock != nil { return .unavailable }
        // A routine read-only status poll must not flicker reviewed controls
        // off; sending still waits for it and then revalidates everything.
        if (isBusy && !isReadOnlyObservationOnly) || pendingPrintSubmissionID != nil || pendingDeviceControlReviewID != nil { return .busy }
        guard !persistenceBroken, client != nil, let snapshot = currentMotionSnapshot,
              ["idle", "unknown"].contains(status?.printer?.state ?? ""),
              snapshot.sourceIdentity != nil, snapshot.sourceSnapshotID != nil,
              snapshot.idle == true, snapshot.upgrading == false,
              snapshot.jogAvailable || snapshot.homeAvailable else { return .unavailable }
        return .ready
    }

    var motionControlUnavailableReason: String? {
        if attempt != nil || taskControlAttempt?.isUnresolved == true {
            return "The previous request is unconfirmed. Check its status before another action."
        }
        if (isBusy && !isReadOnlyObservationOnly) || pendingPrintSubmissionID != nil || pendingDeviceControlReviewID != nil {
            return "Wait for the current request to finish."
        }
        if persistenceBroken { return "Requests cannot be saved safely. Movement is unavailable." }
        if printerIdentityMatchesMonitoring == false { return "The printer selections differ. Check connection settings before moving." }
        if !printerBindingPermitsActions { return "Movement is unavailable until the print connection confirms the selected printer." }
        if let block = modelIdentityChangeBlock { return block }
        if !statusIsFresh { return "Fresh verified printer status is required for movement." }
        if status?.motion_control == nil { return "Movement is not available from this connection." }
        guard let snapshot = currentMotionSnapshot else { return "Movement details expired or changed. Refresh movement status." }
        if !["idle", "unknown"].contains(status?.printer?.state ?? "") || snapshot.idle != true {
            return "Movement is available only while the printer is idle."
        }
        if snapshot.upgrading != false { return "Controls are unavailable during a firmware update." }
        if !snapshot.jogAvailable && !snapshot.homeAvailable { return "This connection does not support movement controls for this printer." }
        return nil
    }

    var motionControlOutcome: String? {
        if let attempt, [.jog, .home].contains(attempt.request.kind) {
            return message ?? attempt.job?.state.title ?? "Movement outcome unknown. Check this request; it will not be sent again."
        }
        guard let job = lastJob, [.jog, .home].contains(job.kind) else { return nil }
        return job.outcomeTitle
    }

    func sendMotionControl(_ review: StudioDeviceControlModels.ReviewedAction) async {
        guard motionControlReadiness == .ready else { message = motionControlUnavailableReason; return }
        await sendDeviceControl(review, latestMotion: { self.currentMotionSnapshot })
    }

    /// Only an exact reviewed motion reference may use authenticated report
    /// readiness instead of generic cloud state. Legacy sends and every other
    /// command retain requireReady's existing cloud/idle requirements.
    private func requireReviewedMotionReady(_ review: StudioDeviceControlModels.ReviewedAction) throws -> StudioControllerStatus {
        try requireModelIdentity(review.intent.kind)
        guard [.home, .jog].contains(review.intent.kind), review.motionReview?.isValid == true,
              !persistenceBroken, attempt == nil, taskControlAttempt?.isUnresolved != true,
              pendingPrintSubmissionID == nil else { throw StudioControllerError.unresolvedAttempt }
        guard statusIsFresh, let report = status, report.capabilities[review.intent.kind.rawValue] == true,
              let printer = report.printer, ["idle", "unknown"].contains(printer.state),
              let snapshot = currentMotionSnapshot else { throw StudioControllerError.staleStatus }
        if let resolved = motionResolutionDate(for: review.binding) {
            guard let reference = review.motionReview, let original = motionReviewDates[reference.snapshot_id],
                  original.reference == reference, original.date > resolved else { throw StudioControllerError.staleStatus }
        }
        try review.validate(latest: snapshot, readiness: .ready, now: uptime())
        return report
    }

    func captureDeviceControlBinding() -> StudioDeviceControlModels.PrinterBinding? {
        guard statusIsFresh, let configuration, let report = status, let printer = report.printer,
              let identity = printer.identity, identity.isValid else { return nil }
        return .init(configuration: configuration, controllerID: report.controller_id, sessionID: report.session_id,
                     printerID: printer.id, serialSHA256: identity.serial_sha256, selectionGeneration: generation)
    }

    func sendDeviceControl(_ review: StudioDeviceControlModels.ReviewedAction,
                           latestMotion: @MainActor () -> StudioDeviceControlModels.MotionSnapshot?) async {
        await sendReviewedDeviceControl(review) {
            guard let latest = latestMotion() else { throw StudioDeviceControlModels.Issue.missingEvidence }
            try review.validate(latest: latest, readiness: .ready, now: self.uptime())
        }
    }

    func sendDeviceControl(_ review: StudioDeviceControlModels.ReviewedAction,
                           latestDrying: @MainActor () -> StudioDeviceControlModels.DryingSnapshot?) async {
        await sendReviewedDeviceControl(review) {
            guard let latest = latestDrying() else { throw StudioDeviceControlModels.Issue.missingEvidence }
            try review.validate(latest: latest, readiness: .ready, now: self.uptime())
        }
    }

    private func sendReviewedDeviceControl(_ review: StudioDeviceControlModels.ReviewedAction,
                                           validateObservation: @MainActor () throws -> Void) async {
        guard pendingPrintSubmissionID == nil, pendingDeviceControlReviewID == nil, !persistenceBroken, attempt == nil,
              taskControlAttempt?.isUnresolved != true else { return }
        if isBusy {
            // The person tapped while a read-only status GET was running. Hold
            // this exact reviewed tap (no new polls) for a bounded time, then
            // perform every normal check. Never a silent drop or a renewal.
            guard isReadOnlyObservationOnly else { message = "Wait for the current request to finish. Nothing was sent."; return }
            let pendingGeneration = generation
            pendingDeviceControlReviewID = review.reviewID
            defer { if pendingDeviceControlReviewID == review.reviewID { pendingDeviceControlReviewID = nil } }
            for _ in 0..<50 {
                guard generation == pendingGeneration, !Task.isCancelled, isBusy,
                      connectionReadGeneration == pendingGeneration else { break }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
            }
            guard generation == pendingGeneration, !Task.isCancelled, !isBusy else {
                if generation == pendingGeneration {
                    message = "The connection could not finish checking in time. Nothing was sent. Review the action again."
                }
                return
            }
            pendingDeviceControlReviewID = nil
        }
        guard let api = client else { return }
        let captured = uptime()
        consumedDeviceControlReviews = consumedDeviceControlReviews.filter { captured < $0.value || captured - $0.value <= 60 }
        guard consumedDeviceControlReviews[review.reviewID] == nil,
              consumedDeviceControlReviews.count < 2048 else {
            message = "This control request has already been used. Review a new request before continuing."; return
        }
        consumedDeviceControlReviews[review.reviewID] = captured
        isBusy = true; let g = generation
        defer { if generation == g { isBusy = false } }
        do {
            guard captureDeviceControlBinding() == review.binding else { throw StudioDeviceControlModels.Issue.changedContext }
            try validateObservation()
            let parameters = try review.intent.parameters()
            try await refresh(using: api, generation: g)
            guard generation == g, captureDeviceControlBinding() == review.binding else {
                throw StudioDeviceControlModels.Issue.changedContext
            }
            let report: StudioControllerStatus
            if review.motionReview == nil { report = try requireReady(review.intent.kind) }
            else { report = try requireReviewedMotionReady(review) }
            try validateObservation()
            let request = StudioControllerRequest(id: UUID(), kind: review.intent.kind, controller_id: report.controller_id,
                session_id: report.session_id, printer_id: review.binding.printerID, parameters: parameters, artifact_id: nil,
                motion_review: review.motionReview)
            try await submit(request, using: api, generation: g,
                             motionSerialSHA256: review.motionReview == nil ? nil : review.binding.serialSHA256)
        } catch {
            if generation == g {
                message = error is StudioDeviceControlModels.Issue
                    ? "Printer details or control availability changed. Review the current settings before trying again."
                    : safeMessage(error)
            }
        }
    }

    func send(_ intent: StudioControllerIntent) async {
        guard !isBusy, let api = client else { return }
        isBusy = true; let g = generation
        defer { if generation == g { isBusy = false } }
        do {
            let parameters = try intent.parameters()
            try await refresh(using: api, generation: g)
            let report = try requireReady(intent.kind)
            let request = StudioControllerRequest(id: UUID(), kind: intent.kind, controller_id: report.controller_id,
                session_id: report.session_id, printer_id: report.printer!.id, parameters: parameters, artifact_id: nil)
            try await submit(request, using: api, generation: g)
        } catch { if generation == g { message = safeMessage(error) } }
    }

    /// Native package preparation and official-client review are distinct from
    /// final printing. Both package paths retain identical byte/revision guards.
    var canBeginPreparation: Bool {
        phase == .connected && configuration != nil && client != nil
            && !isBusy && !persistenceBroken && attempt == nil
    }
    func capturePreparationContext() -> PreparationContext? {
        guard canSend(.preparePrint) else {
            if attempt != nil { message = "Check the existing command before preparing another package." }
            else if status?.capabilities[StudioControllerCommand.preparePrint.rawValue] != true {
                message = "Your computer has not enabled preparing print files. Refresh its status before trying again."
            } else {
                message = "Polyform Slicer needs a current status from your computer and the selected printer to prepare this print file. Refresh and try again."
            }
            return nil
        }
        return PreparationContext(generation: generation)
    }
    func prepareForPrinter(package: StudioPrintPackage, plateIndex: Int, context: PreparationContext? = nil,
                           currentRevision: @escaping @MainActor () -> UInt64) async {
        guard context == nil || context?.generation == generation else {
            message = "Your computer changed while the print file was prepared. Review the target again."
            return
        }
        await submitPackage(package, kind: .preparePrint, plateIndex: plateIndex, currentRevision: currentRevision)
    }
    /// One foreground operation owns refresh, native packaging and submission.
    /// Background GETs cannot take the busy slot while the package is built.
    func prepareForPrinter(plateIndex: Int, currentRevision: @escaping @MainActor () -> UInt64,
                           makePackage: @MainActor () async -> StudioPrintPackage?) async -> PreparationOutcome {
        guard canBeginPreparation, let api = client else {
            return .notRecorded("The connection is busy or unavailable. No preparation was submitted.")
        }
        let g = generation; isBusy = true
        defer { if generation == g { isBusy = false } }
        do {
            _ = try await preparationReady(using: api, generation: g, stage: "before_package")
            guard let package = await makePackage() else { return .packageUnavailable }
            guard generation == g, !Task.isCancelled else { throw StudioControllerError.changedArtifact }
            if let id = await submitPackage(package, kind: .preparePrint, plateIndex: plateIndex,
                                             currentRevision: currentRevision, ownedGeneration: g) {
                return .recorded(id)
            }
            return .notRecorded(generation == g ? message ?? "Preparation was not recorded. No package was opened."
                : "The connection changed during preparation. No new preparation was submitted.")
        } catch {
            let detail = safeMessage(error)
            if generation == g { message = detail }
            return .notRecorded(detail)
        }
    }
    func canPrintPreparedPackage(_ package: StudioPrintPackage, plateIndex: Int, currentRevision: UInt64) -> Bool {
        !isBusy && (try? approvedPrintChoices(package: package, plateIndex: plateIndex, currentRevision: currentRevision)) != nil
    }
    /// Explains intent eligibility only. It never refreshes a review or grants
    /// permission to send, and it preserves the original choice lifetime.
    func printUnavailableExplanation(package: StudioPrintPackage, plateIndex: Int, currentRevision: UInt64) -> String? {
        if attempt != nil { return "Check the existing job before creating another print request. Do not resend it." }
        if persistenceBroken { return "The review or request could not be saved. Printing is blocked until it can be saved." }
        if isBusy { return nil }
        guard let saved = printReview, let review = saved.review else {
            return "Review the prepared package before printing."
        }
        if package.revision != currentRevision || review.projectRevision != currentRevision {
            return "The slice changed. Prepare the current slice and review it again."
        }
        if let prepared = preparedPrintBinding, prepared.package != package {
            return "The print package changed. Prepare this package and review it again."
        }
        if saved.intent.parameters["plate_index"] != .integer(Int64(plateIndex)) {
            return "The selected plate changed. Prepare this plate and review it again."
        }
        if now() >= review.expiresAt || (reviewChoiceLifetime.map { uptime() >= $0.expiresUptime } == true) {
            return "Review expired. Review the prepared package again."
        }
        if let lifetime = reviewChoiceLifetime, now() < lifetime.receivedAt {
            return "The clock changed. Review the prepared package again."
        }
        if preparedPrintBinding == nil {
            return "This saved review is history. Prepare and review the current package in this connection."
        }
        if reviewChoiceLifetime == nil {
            return "Review the prepared package again before printing. Saved choices do not restore print permission."
        }
        if phase != .connected || configuration == nil || client == nil {
            return "Connect to your computer before printing."
        }
        if saved.configuration != configuration || review.controllerID != controllerID || review.sessionID != selectionSession {
            return "The connection to your computer or the printer changed. Prepare and review the print file again."
        }
        if clientIdentity == nil || (review.pairedClientID != nil && review.pairedClientID != clientIdentity?.id) {
            return "This review is not bound to this iPad. Prepare and review the package again."
        }
        if status?.capabilities["supervised_dispatch_authorize"] != true && status?.capabilities["supervised_print_check"] != true {
            return "Your computer has not enabled approving prints."
        }
        return canPrintPreparedPackage(package, plateIndex: plateIndex, currentRevision: currentRevision) ? nil
            : "The saved choices no longer match this prepared package. Prepare and review it again."
    }
    func capturePrintConfirmation(package: StudioPrintPackage, plateIndex: Int, currentRevision: UInt64) -> PrintConfirmation? {
        guard !isBusy, attempt == nil else { return nil }
        guard let configuration,
              let choices = try? approvedPrintChoices(package: package, plateIndex: plateIndex, currentRevision: currentRevision),
              let prepared = preparedPrintBinding, let identity = clientIdentity,
              let choiceLifetime = reviewChoiceLifetime else {
            printOperationState = .notSent
            printExplanation = printUnavailableExplanation(package: package, plateIndex: plateIndex, currentRevision: currentRevision)
            message = printExplanation
            return nil
        }
        return .init(generation: generation, configuration: configuration, package: package, request: choices.0,
            review: choices.1, stageRequestID: prepared.request.id, clientInstanceID: identity.id,
            choiceExpiresUptime: choiceLifetime.expiresUptime,
            guardedDispatch: status?.capabilities["supervised_dispatch_authorize"] == true,
            summary: Self.confirmationSummary(review: choices.1, package: package, printerLabel: status?.printer?.id == choices.0.printer_id ? status?.printer?.name : nil))
    }
    private static func confirmationSummary(review: StudioControllerPrintReview, package: StudioPrintPackage,
                                            printerLabel: String?) -> PrintConfirmationSummary {
        func text(_ value: StudioControllerValue?) -> String {
            switch value {
            case .string(let value): return value
            case .integer(let value): return String(value)
            case .bool(let value): return value ? "On" : "Off"
            default: return "Unavailable"
            }
        }
        func calibration(_ value: StudioControllerValue?) -> String {
            switch text(value) { case "auto": return "Automatic"; case "on": return "On"; case "off": return "Off"; default: return "Unavailable" }
        }
        let fields = review.fields
        let target: [String: StudioControllerValue] = { if case .object(let v)? = fields["target"] { return v }; return [:] }()
        let artifact: [String: StudioControllerValue] = { if case .object(let v)? = fields["artifact"] { return v }; return [:] }()
        let options: [String: StudioControllerValue] = { if case .object(let v)? = fields["options"] { return v }; return [:] }()
        let mappings: [[String: StudioControllerValue]] = {
            if case .array(let values)? = fields["mapping"] { return values.compactMap { if case .object(let v) = $0 { return v }; return nil } }; return []
        }()
        var rows: [PrintConfirmationSummary.Row] = [
            .init(label: "Printer", value: printerLabel ?? text(target["model"])),
            .init(label: "Package", value: package.url.lastPathComponent + " · " + String(package.archiveSHA256.prefix(8))),
            .init(label: "Plate", value: text(artifact["plate_index"]))]
        for mapping in mappings {
            let prefix = mappings.count == 1 ? "" : "Filament " + text(mapping["project_filament_group"]) + " "
            let side: String = { switch text(mapping["nozzle_side"]) { case "right": return "Right"; case "left": return "Left"; default: return "Unavailable" } }()
            let diameter: String = { if case .integer(let um)? = mapping["nozzle_diameter_um"] { return String(format: "%g mm", Double(um) / 1000) }; return "Unavailable" }()
            rows.append(.init(label: prefix + "Material", value: text(mapping["material_type"])))
            rows.append(.init(label: prefix + "AMS slot", value: text(mapping["ams_id"]) + " / " + text(mapping["slot_id"])))
            rows.append(.init(label: prefix + "Nozzle", value: side + " · " + text(mapping["nozzle_type"]) + " · " + diameter))
        }
        rows.append(contentsOf: [
            .init(label: "Plate surface", value: text(options["plate_surface"])),
            .init(label: "Bed leveling", value: calibration(options["bed_leveling"])),
            .init(label: "Flow calibration", value: calibration(options["flow_calibration"])),
            .init(label: "Nozzle offset calibration", value: calibration(options["nozzle_offset_calibration"])),
            .init(label: "Timelapse", value: text(options["timelapse"])), .init(label: "Use AMS", value: text(options["use_ams"]))])
        return .init(rows: rows)
    }
    /// Intent eligibility starts a check; it never admits a physical command.
    /// Old live readiness may expire while the person reads immutable choices.
    private func approvedPrintChoices(package: StudioPrintPackage, plateIndex: Int, currentRevision: UInt64) throws
        -> (StudioControllerRequest, StudioControllerPrintReview) {
        guard !persistenceBroken, attempt == nil else { throw StudioControllerError.unresolvedAttempt }
        guard phase == .connected, client != nil, clientIdentity != nil,
              (status?.capabilities["supervised_dispatch_authorize"] == true || status?.capabilities["supervised_print_check"] == true),
              let saved = printReview, saved.configuration == configuration,
              let review = saved.review, review.matches(saved.intent), reviewMatchesMonitoring(review), review.controllerID == controllerID,
              review.sessionID == selectionSession, review.pairedClientID == nil || review.pairedClientID == clientIdentity?.id,
              let lifetime = reviewChoiceLifetime, lifetime.reference == review.reference, lifetime.generation == generation,
              now() >= lifetime.receivedAt, uptime() < lifetime.expiresUptime,
              now() < review.expiresAt else { throw StudioControllerError.printUnqualified }
        let artifact = try preparedArtifact(package: package, plateIndex: plateIndex, currentRevision: currentRevision,
                                            requireFreshObservation: false)
        guard printReviewMatches(artifact: artifact, plateIndex: plateIndex, projectRevision: currentRevision) else {
            throw StudioControllerError.staleReview
        }
        return (try review.frozenPrintRequest(id: UUID(), intent: saved.intent), review)
    }
    private func printBinding(package: StudioPrintPackage, plateIndex: Int, currentRevision: UInt64) throws -> StudioControllerPrintConfirmationBinding {
        guard !persistenceBroken, attempt == nil else { throw StudioControllerError.unresolvedAttempt }
        guard statusIsFresh, status?.capabilities["print"] == true, let identity = clientIdentity,
              let readiness = status?.supervised_print, readiness.isFresh(at: now()),
              let prepared = preparedPrintBinding, let saved = printReview, saved.configuration == configuration,
              let review = saved.review, review.matches(saved.intent), reviewMatchesMonitoring(review), review.controllerID == controllerID,
              review.sessionID == selectionSession, now() < review.expiresAt else { throw StudioControllerError.printUnqualified }
        let artifact = try preparedArtifact(package: package, plateIndex: plateIndex, currentRevision: currentRevision)
        guard printReviewMatches(artifact: artifact, plateIndex: plateIndex, projectRevision: currentRevision),
              readiness.matches(saved.intent, review: review, stageRequestID: prepared.request.id, clientInstanceID: identity.id)
        else { throw StudioControllerError.staleReview }
        return .init(readiness: readiness, review: review)
    }
    func submitPrint(package: StudioPrintPackage, plateIndex: Int, confirmation: PrintConfirmation? = nil,
                     currentRevision: @escaping @MainActor () -> UInt64) async {
        guard taskControlAttempt?.isUnresolved != true else {
            message = "Check the pending printer control before starting another print."; return
        }
        guard let confirmation else {
            message = (attempt == nil ? StudioControllerError.printUnqualified : .unresolvedAttempt).localizedDescription
            if attempt == nil { printOperationState = .notSent; printExplanation = message }
            return
        }
        // A status GET can start while the person reads the confirmation.
        // Retain this exact final tap until that read finishes, without allowing
        // another observer read or a duplicate tap to replace its intent.
        guard pendingPrintSubmissionID == nil else { return }
        let pendingID = confirmation.request.id, pendingGeneration = generation
        let finalTapAt = now(), finalTapUptime = uptime()
        pendingPrintSubmissionID = pendingID
        defer { if pendingPrintSubmissionID == pendingID { pendingPrintSubmissionID = nil } }
        printOperationState = .checking; printExplanation = nil
        for _ in 0..<90 {
            guard generation == pendingGeneration, !Task.isCancelled,
                  uptime() < confirmation.choiceExpiresUptime else { break }
            guard isBusy, connectionReadGeneration == pendingGeneration else { break }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
        }
        guard generation == pendingGeneration else { return }
        guard !Task.isCancelled, uptime() < confirmation.choiceExpiresUptime,
              !isBusy, let api = client else {
            printOperationState = .notSent
            printExplanation = "The connection could not finish checking in time. No print request was sent. Review the prepared print again."
            message = printExplanation
            return
        }
        printOperationState = .checking; printExplanation = nil
        isBusy = true; let g = generation
        defer { if generation == g { isBusy = false } }
        do {
            guard confirmation.generation == g, confirmation.configuration == configuration,
                  confirmation.package == package, package.revision == currentRevision(), !Task.isCancelled,
                  uptime() < confirmation.choiceExpiresUptime else { throw StudioControllerError.staleReview }
            if confirmation.guardedDispatch {
                try await submitGuardedPrint(package: package, plateIndex: plateIndex, confirmation: confirmation,
                    api: api, generation: g, confirmedAt: finalTapAt, confirmedUptime: finalTapUptime,
                    currentRevision: currentRevision)
                return
            }
            try await refresh(using: api, generation: g)
            guard let initialModelProof = StudioControllerRemotePrintLink(self).remotePrintModelProof else {
                throw StudioControllerError.staleStatus
            }
            guard let prepared = preparedPrintBinding, let saved = printReview,
                  prepared.request.id == confirmation.stageRequestID, preparedReviewEnvelopeIsFresh(for: prepared),
                  saved.review == confirmation.review,
                  try approvedPrintChoices(package: package, plateIndex: plateIndex, currentRevision: currentRevision()).1 == confirmation.review,
                  case .integer(let bytes)? = confirmation.request.parameters["artifact_byte_count"] else {
                throw StudioControllerError.staleReview
            }
            try await Task.detached(priority: .utility) { try Self.verifyPreparedBytes(package, expectedCount: bytes) }.value
            guard generation == g, !Task.isCancelled, uptime() < confirmation.choiceExpiresUptime,
                  currentRevision() == package.revision else { throw StudioControllerError.staleReview }
            let checked = try await api.refreshApprovedPrintReview(saved.intent, approved: confirmation.review.reference,
                clientInstanceID: confirmation.clientInstanceID)
            guard generation == g, !Task.isCancelled, checked.review == confirmation.review,
                  printReview?.review == confirmation.review, uptime() < confirmation.choiceExpiresUptime else {
                throw StudioControllerError.staleReview
            }
            guard let readiness = checked.supervisedPrint else {
                message = "The approved choices were checked. Current owner readiness is unavailable; nothing was sent."
                printOperationState = .authorizationUnavailable; printExplanation = message
                return
            }
            // Return the original review unchanged. The new gate's own source
            // timestamp is fresh. A stale transport is rechecked below without
            // extending the original approval or readiness deadlines.
            let binding = StudioControllerPrintConfirmationBinding(readiness: readiness, review: confirmation.review)
            let receivedAt = now()
            let remaining = min(readiness.expiresAt.timeIntervalSince(receivedAt),
                15 - max(0, receivedAt.timeIntervalSince(readiness.observedAt)))
            let readinessExpiresUptime = uptime() + max(0, remaining)
            try await Task.detached(priority: .utility) { try Self.verifyPreparedBytes(package, expectedCount: bytes) }.value
            if !statusIsFresh { try await refresh(using: api, generation: g) }
            guard StudioControllerRemotePrintLink(self).remotePrintModelProof == initialModelProof else {
                throw StudioControllerError.staleStatus
            }
            guard generation == g, !Task.isCancelled, currentRevision() == package.revision,
                  uptime() < confirmation.choiceExpiresUptime, now() < confirmation.review.expiresAt,
                  try approvedPrintChoices(package: package, plateIndex: plateIndex, currentRevision: currentRevision()).1 == confirmation.review,
                  preparedPrintBinding?.request.id == confirmation.stageRequestID,
                  uptime() < readinessExpiresUptime, readiness.isFresh(at: now()), readiness.matches(saved.intent, review: confirmation.review,
                    stageRequestID: confirmation.stageRequestID, clientInstanceID: confirmation.clientInstanceID),
                  binding.matches(confirmation.request) else { throw StudioControllerError.staleReview }
            // No suspension between final local admission and durable one-POST
            // intent. Server/worker recheck their current owner and replay fences.
            try await submit(confirmation.request, using: api, generation: g, printConfirmation: binding)
        } catch {
            if generation == g {
                message = attempt == nil ? "Print verification failed. Nothing was sent. " + safeMessage(error) : safeMessage(error)
                if attempt == nil { printOperationState = .notSent; printExplanation = message }
            }
        }
    }
    private func submitGuardedPrint(package: StudioPrintPackage, plateIndex: Int, confirmation: PrintConfirmation,
                                    api: any StudioControllerAPI, generation g: UUID,
                                    confirmedAt: Date, confirmedUptime: TimeInterval,
                                    currentRevision: @escaping @MainActor () -> UInt64) async throws {
        var pairedConfirmationAttempted = false
        defer {
            // The server may have consumed this review even if the consent
            // reply was lost. Keep the prepared file and immutable review, but
            // require a new review before another final Print confirmation.
            if pairedConfirmationAttempted && generation == g && attempt == nil { reviewChoiceLifetime = nil }
        }
        try await refresh(using: api, generation: g)
        guard let initialModelProof = StudioControllerRemotePrintLink(self).remotePrintModelProof else {
            throw StudioControllerError.staleStatus
        }
        guard generation == g, !Task.isCancelled, status?.capabilities["supervised_dispatch_authorize"] == true,
              let saved = printReview, saved.review == confirmation.review,
              preparedPrintBinding?.request.id == confirmation.stageRequestID,
              clientInstanceID == confirmation.clientInstanceID,
              try approvedPrintChoices(package: package, plateIndex: plateIndex, currentRevision: currentRevision()).1 == confirmation.review,
              case .integer(let bytes)? = confirmation.request.parameters["artifact_byte_count"]
        else { throw StudioControllerError.staleReview }
        try await Task.detached(priority: .utility) { try Self.verifyPreparedBytes(package, expectedCount: bytes) }.value
        guard generation == g, !Task.isCancelled, uptime() < confirmation.choiceExpiresUptime,
              currentRevision() == package.revision else { throw StudioControllerError.staleReview }
        let response: StudioControllerPrintAuthorization
        if status?.capabilities["paired_print_confirmation"] == true {
            guard (0..<30).contains(now().timeIntervalSince(confirmedAt)),
                  (0..<30).contains(uptime() - confirmedUptime) else { throw StudioControllerError.staleReview }
            pairedConfirmationAttempted = true
            do {
                response = try await api.confirmPrint(saved.intent, approved: confirmation.review,
                    clientInstanceID: confirmation.clientInstanceID, requestID: confirmation.request.id,
                    stageRequestID: confirmation.stageRequestID, confirmedAt: confirmedAt)
            } catch { throw StudioControllerError.printConfirmationNeedsReview }
        } else {
            response = try await api.authorizePrint(saved.intent, approved: confirmation.review,
                clientInstanceID: confirmation.clientInstanceID)
        }
        let receivedAt = now(), receivedUptime = uptime()
        guard generation == g, !Task.isCancelled, response.review == confirmation.review,
              printReview?.review == confirmation.review, uptime() < confirmation.choiceExpiresUptime,
              preparedPrintBinding?.request.id == confirmation.stageRequestID,
              clientInstanceID == confirmation.clientInstanceID else { throw StudioControllerError.staleReview }
        guard let authorization = response.dispatchAuthorization else {
            printOperationState = .authorizationUnavailable
            printExplanation = "Your computer did not give this iPad a current approval. No print request was sent."
            message = printExplanation; return
        }
        guard authorization.matches(saved.intent, review: confirmation.review,
                  stageRequestID: confirmation.stageRequestID, clientInstanceID: confirmation.clientInstanceID),
              authorization.isAdmissible(at: receivedAt) else { throw StudioControllerError.staleReview }
        let admissionExpiresUptime = receivedUptime + max(0, min(authorization.admissionExpiresAt.timeIntervalSince(receivedAt),
            authorization.ownerExpiresAt.timeIntervalSince(receivedAt), authorization.reviewExpiresAt.timeIntervalSince(receivedAt)))
        let binding = StudioControllerGuardedPrintBinding(authorization: authorization, review: confirmation.review)
        let request = try binding.frozenPrintRequest(id: confirmation.request.id, intent: saved.intent)
        try await Task.detached(priority: .utility) { try Self.verifyPreparedBytes(package, expectedCount: bytes) }.value
        if !statusIsFresh { try await refresh(using: api, generation: g) }
        guard StudioControllerRemotePrintLink(self).remotePrintModelProof == initialModelProof else {
            throw StudioControllerError.staleStatus
        }
        guard generation == g, !Task.isCancelled, now() >= receivedAt, uptime() >= receivedUptime,
              uptime() < admissionExpiresUptime, uptime() < confirmation.choiceExpiresUptime,
              currentRevision() == package.revision, status?.capabilities["supervised_dispatch_authorize"] == true,
              preparedPrintBinding?.request.id == confirmation.stageRequestID, clientInstanceID == confirmation.clientInstanceID,
              try approvedPrintChoices(package: package, plateIndex: plateIndex, currentRevision: currentRevision()).1 == confirmation.review,
              authorization.isAdmissible(at: now()), binding.matches(request)
        else { throw StudioControllerError.staleReview }
        // The exact approved reference and authorization are persisted before
        // one POST. No observation or ownership lifetime is renewed here.
        try await submit(request, using: api, generation: g, guardedPrint: binding)
    }
    /// The live revision closure invalidates an artifact changed during upload.
    /// Upload success alone never opens a package or starts a print.
    @discardableResult
    private func submitPackage(_ package: StudioPrintPackage, kind: StudioControllerCommand, plateIndex: Int,
                               currentRevision: @escaping @MainActor () -> UInt64, ownedGeneration: UUID? = nil) async -> UUID? {
        guard let api = client,
              ownedGeneration.map({ $0 == generation && isBusy }) ?? !isBusy else {
            message = "The connection is busy or unavailable. No preparation was submitted."
            return nil
        }
        // A new preparation may replace the loaded package behind the review.
        // Retain its immutable history, but require a newly created observation.
        reviewGeneration = nil; reviewExpiryUptime = nil
        reviewChoiceLifetime = nil
        preparedPrintBinding = nil
        suspendedCompletedPreparation = nil
        isBusy = true; let g = generation
        defer { if ownedGeneration == nil, generation == g { isBusy = false } }
        var submittedID: UUID?
        var staged: URL?
        defer { if let staged { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) } }
        do {
            guard package.revision == currentRevision(), (1...64).contains(plateIndex) else { throw StudioControllerError.changedArtifact }
            guard kind == .preparePrint else { throw StudioControllerError.invalidIntent }
            _ = try await preparationReady(using: api, generation: g, stage: "before_upload")
            let exports = FileManager.default.temporaryDirectory.appendingPathComponent("StudioControllerUploads", isDirectory: true)
            let file = try await Task.detached(priority: .utility) {
                try package.prepareExport(in: exports, filename: "print.gcode.3mf")
            }.value
            staged = file
            guard generation == g, !Task.isCancelled, package.revision == currentRevision() else { throw StudioControllerError.changedArtifact }
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard let count = attributes[.size] as? NSNumber, (1...1_073_741_824).contains(count.int64Value) else { throw StudioControllerError.changedArtifact }
            let artifactID = UUID()
            let artifact = try await api.upload(file: file, id: artifactID, sha256: package.archiveSHA256, byteCount: count.int64Value)
            guard artifact.artifact_id == artifactID, artifact.sha256 == package.archiveSHA256,
                  artifact.byte_count == count.int64Value else { throw StudioControllerError.changedArtifact }
            let report = try await preparationReady(using: api, generation: g, stage: "after_upload")
            guard package.revision == currentRevision(), !Task.isCancelled else { throw StudioControllerError.changedArtifact }
            let request = StudioControllerRequest(id: UUID(), kind: kind, controller_id: report.controller_id,
                session_id: report.session_id, printer_id: report.printer!.id,
                parameters: ["plate_index": .integer(Int64(plateIndex)), "artifact_sha256": .string(artifact.sha256),
                             "artifact_byte_count": .integer(artifact.byte_count)], artifact_id: artifact.artifact_id)
            guard let configuration else { throw StudioControllerError.staleStatus }
            preparedPrintBinding = .init(generation: g, configuration: configuration, package: package, request: request)
            submittedID = request.id
            try await submit(request, using: api, generation: g)
        } catch { if generation == g { message = safeMessage(error) } }
        guard let id = submittedID, attempt?.request.id == id || lastJob?.id == id else { return nil }
        return id
    }

    func canReviewPreparedPrint(package: StudioPrintPackage, plateIndex: Int, currentRevision: UInt64) -> Bool {
        // This starts a metadata refresh. Admission after that refresh still
        // requires the exact fresh worker/controller/target envelope.
        phase == .connected && client != nil && !isBusy && hasCompletedPreparation(package: package, plateIndex: plateIndex, currentRevision: currentRevision)
    }

    /// Local continuity only. This does not grant permission to review or print.
    func hasCompletedPreparation(package: StudioPrintPackage, plateIndex: Int, currentRevision: UInt64) -> Bool {
        (try? preparedArtifact(package: package, plateIndex: plateIndex, currentRevision: currentRevision,
                              requireFreshObservation: false)) != nil
    }

    /// Reuse only the completed preparation's exact upload receipt. No export,
    /// upload, Open, replacement preparation, or physical command occurs here.
    func reviewPreparedPrint(package: StudioPrintPackage, plateIndex: Int,
                             currentRevision: @escaping @MainActor () -> UInt64) async {
        guard !isBusy else { return }
        guard phase == .connected, client != nil else {
            message = "The connection is recovering. Review will be available when it reconnects; the prepared package has not been sent again."
            return
        }
        do {
            guard !persistenceBroken, attempt == nil else { throw StudioControllerError.unresolvedAttempt }
            guard preparedPrintBinding != nil else {
                message = "The completed preparation's local package binding is unavailable after restart or reconnect. Review is pending; the package will not be opened again."
                return
            }
            let artifact = try preparedArtifact(package: package, plateIndex: plateIndex, currentRevision: currentRevision(),
                                                requireFreshObservation: false)
            guard let binding = preparedPrintBinding else { throw StudioControllerError.staleReview }
            await createPrintReview(artifact: artifact, plateIndex: plateIndex, projectRevision: package.revision,
                currentRevision: currentRevision, preparedBinding: binding)
        } catch { message = safeMessage(error) }
    }

    private func preparedArtifact(package: StudioPrintPackage, plateIndex: Int, currentRevision: UInt64,
                                  requireFreshObservation: Bool = true) throws -> StudioControllerArtifact {
        guard !persistenceBroken, attempt == nil else { throw StudioControllerError.unresolvedAttempt }
        guard package.revision == currentRevision, (1...64).contains(plateIndex),
              let binding = preparedPrintBinding, binding.package == package,
              case .integer(let plate)? = binding.request.parameters["plate_index"], plate == Int64(plateIndex),
              case .string(let digest)? = binding.request.parameters["artifact_sha256"], digest == package.archiveSHA256,
              case .integer(let bytes)? = binding.request.parameters["artifact_byte_count"],
              let artifactID = binding.request.artifact_id else { throw StudioControllerError.changedArtifact }
        guard binding.generation == generation, binding.configuration == configuration,
              !requireFreshObservation || preparedReviewEnvelopeIsFresh(for: binding),
              binding.request.controller_id == controllerID, binding.request.session_id == selectionSession,
              selectedPrinterID == binding.request.printer_id,
              let job = lastJob, job.kind == .preparePrint, job.state == .succeeded,
              job.expires_at >= job.created_at, job.hasValidSuccessEvidence(for: binding.request) else {
            throw StudioControllerError.staleReview
        }
        return .init(artifact_id: artifactID, sha256: digest, byte_count: bytes)
    }

    /// A missing printer observation is unknown, not a changed target. Only the
    /// exact retained preparation may request metadata that re-observes it.
    private func preparedReviewEnvelopeIsFresh(for binding: PreparedPrintBinding) -> Bool {
        guard printerBindingPermitsActions, phase == .connected, let stamp = statusUptime, (0...15).contains(uptime() - stamp),
              let report = status, report.controller_id == controllerID,
              report.controller_id == binding.request.controller_id,
              report.session_id == selectionSession, report.session_id == binding.request.session_id,
              selectedPrinterID == binding.request.printer_id, report.worker.connected,
              let age = report.worker.heartbeat_age_seconds, age.isFinite, (0...15).contains(age) else { return false }
        return report.printer == nil || statusIsFresh
    }

    nonisolated private static func verifyPreparedBytes(_ package: StudioPrintPackage, expectedCount: Int64) throws {
        let properties = try package.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              let count = properties.fileSize, Int64(count) == expectedCount, (1...1_073_741_824).contains(expectedCount) else {
            throw StudioControllerError.changedArtifact
        }
        let file = try FileHandle(forReadingFrom: package.url)
        defer { try? file.close() }
        var digest = SHA256(), readBytes: Int64 = 0
        while let chunk = try file.read(upToCount: 65_536), !chunk.isEmpty {
            readBytes += Int64(chunk.count)
            guard readBytes <= expectedCount else { throw StudioControllerError.changedArtifact }
            digest.update(data: chunk)
        }
        guard readBytes == expectedCount,
              digest.finalize().map({ String(format: "%02x", $0) }).joined() == package.archiveSHA256 else {
            throw StudioControllerError.changedArtifact
        }
    }

    /// Review creation is metadata-only. The caller supplies the immutable upload
    /// receipt and project revision, never hardware, options, or qualification.
    func createPrintReview(artifact: StudioControllerArtifact, plateIndex: Int, projectRevision: UInt64,
                           currentRevision: @escaping @MainActor () -> UInt64) async {
        await createPrintReview(artifact: artifact, plateIndex: plateIndex, projectRevision: projectRevision,
            currentRevision: currentRevision, preparedBinding: nil)
    }
    private func createPrintReview(artifact: StudioControllerArtifact, plateIndex: Int, projectRevision: UInt64,
                                  currentRevision: @escaping @MainActor () -> UInt64,
                                  preparedBinding: PreparedPrintBinding?) async {
        guard !isBusy, let api = client, let configuration else { return }
        reviewOperationState = .requesting
        var metadataPOSTStarted = false, reviewSavedThisOperation = false, reviewReplyReceived = false
        reviewGeneration = nil; reviewExpiryUptime = nil
        isBusy = true; let g = generation
        defer { if generation == g { isBusy = false } }
        do {
            guard !persistenceBroken, attempt == nil else { throw StudioControllerError.unresolvedAttempt }
            guard projectRevision == currentRevision() else { throw StudioControllerError.changedArtifact }
            try await refresh(using: api, generation: g)
            guard let report = status else { throw StudioControllerError.staleStatus }
            let printerID: String
            if let binding = preparedBinding {
                guard try preparedArtifact(package: binding.package, plateIndex: plateIndex, currentRevision: currentRevision()) == artifact else {
                    throw StudioControllerError.changedArtifact
                }
                printerID = binding.request.printer_id
            } else {
                guard statusIsFresh, let printer = report.printer else { throw StudioControllerError.staleStatus }
                printerID = printer.id
            }
            let intent = try StudioControllerPrintReviewIntent(controllerID: report.controller_id, sessionID: report.session_id,
                printerID: printerID, artifact: artifact, plateIndex: plateIndex, projectRevision: projectRevision)
            let contract = try await api.printReviewContract()
            guard generation == g, contract.schema_version == 1, contract.review_supported else { throw StudioControllerError.incompatibleAPI }
            if let binding = preparedBinding {
                try await refresh(using: api, generation: g)
                // This is the last awaited status operation before the POST.
                // Hash after it, then recheck the local binding without yielding.
                try await Task.detached(priority: .utility) {
                    try Self.verifyPreparedBytes(binding.package, expectedCount: artifact.byte_count)
                }.value
                guard generation == g, !Task.isCancelled else { throw StudioControllerError.staleReview }
                guard try preparedArtifact(package: binding.package, plateIndex: plateIndex, currentRevision: currentRevision()) == artifact else {
                    throw StudioControllerError.changedArtifact
                }
            }
            guard preparedBinding.map({ preparedReviewEnvelopeIsFresh(for: $0) }) ?? statusIsFresh,
                  projectRevision == currentRevision(), !Task.isCancelled else { throw StudioControllerError.changedArtifact }
            let previous = printReview
            printReview = .init(configuration: configuration, intent: intent, review: nil)
            reviewExpiryUptime = nil; reviewGeneration = nil; reviewChoiceLifetime = nil
            // Persist intent before the metadata POST; a lost reply never retries automatically.
            do { try persist() } catch { printReview = previous; persistenceBroken = true; throw error }
            metadataPOSTStarted = true
            let review = try await api.createPrintReview(intent)
            guard generation == g else { return }
            guard review.matches(intent), reviewMatchesMonitoring(review) else { throw StudioControllerError.invalidResponse }
            reviewReplyReceived = true
            let receivedAt = now(), receivedUptime = uptime()
            reviewChoiceLifetime = .init(reference: review.reference, generation: g, receivedAt: receivedAt,
                expiresUptime: receivedUptime + max(0, review.expiresAt.timeIntervalSince(receivedAt)))
            printReview = .init(configuration: configuration, intent: intent, review: review)
            do { try persist() } catch { persistenceBroken = true; throw error }
            reviewSavedThisOperation = true
            guard projectRevision == currentRevision(), !Task.isCancelled else { throw StudioControllerError.changedArtifact }
            try await refresh(using: api, generation: g)
            guard statusIsFresh, status?.session_id == intent.session_id,
                  status?.printer?.id == intent.printer_id else { throw StudioControllerError.staleReview }
            if let binding = preparedBinding {
                // The persisted response remains immutable history even if the
                // package or preparation changed while awaiting that response.
                try await Task.detached(priority: .utility) {
                    try Self.verifyPreparedBytes(binding.package, expectedCount: artifact.byte_count)
                }.value
                guard generation == g, !Task.isCancelled else { throw StudioControllerError.staleReview }
                guard try preparedArtifact(package: binding.package, plateIndex: plateIndex, currentRevision: currentRevision()) == artifact else {
                    throw StudioControllerError.changedArtifact
                }
            }
            guard projectRevision == currentRevision(), !Task.isCancelled else { throw StudioControllerError.changedArtifact }
            if review.hasFreshDeclaredContext(at: now()) {
                reviewGeneration = g
                reviewExpiryUptime = uptime() + review.remainingDeclaredLifetime(at: now())
            }
            message = review.blockers.isEmpty ? "Print review saved. Print acceptance remains unqualified."
                : "Print review saved with unresolved hardware or observation requirements."
            reviewOperationState = .saved
        } catch {
            if generation == g {
                if reviewSavedThisOperation { reviewOperationState = .saved }
                else if reviewReplyReceived { reviewOperationState = .receivedNotSaved }
                else if metadataPOSTStarted {
                    if let code = error as? StudioControllerError, [.rejected, .denied, .notFound].contains(code) {
                        reviewOperationState = .explicitlyRejected
                    } else { reviewOperationState = .responseUnavailable }
                } else { reviewOperationState = .requestNotSubmitted }
                message = safeMessage(error)
            }
        }
    }

    /// Historical GET does not renew observation time, expiry, or local qualification.
    func readPrintReview() async {
        guard !isBusy, !persistenceBroken, let api = client, let saved = printReview, let original = saved.review,
              configuration == saved.configuration else { return }
        isBusy = true; let g = generation
        reviewOperationState = .requesting
        defer { if generation == g { isBusy = false } }
        do {
            let received = try await api.printReview(id: original.reviewID)
            guard generation == g else { return }
            guard received.reference == original.reference, received == original,
                  received.matches(saved.intent) else { throw StudioControllerError.invalidResponse }
            reviewOperationState = .saved
            message = "Stored print review read. Its original expiry and blockers are unchanged."
        } catch {
            if generation == g {
                reviewGeneration = nil; reviewExpiryUptime = nil
                if let code = error as? StudioControllerError, [.rejected, .denied, .notFound].contains(code) {
                    reviewOperationState = .explicitlyRejected
                } else { reviewOperationState = .responseUnavailable }
                message = (error as? StudioControllerError) == .notFound
                    ? "The saved review could not be found; its local copy is unchanged."
                    : safeMessage(error)
            }
        }
    }

    /// Fresh server declarations are useful for review, but do not establish a
    /// live adapter lease or enable actuation. Restart/background clears this flag.
    var printReviewHasFreshDeclaredContext: Bool {
        guard !persistenceBroken, attempt == nil, statusIsFresh, reviewGeneration == generation,
              let expires = reviewExpiryUptime, uptime() < expires,
              let saved = printReview, saved.configuration == configuration, let review = saved.review,
              review.matches(saved.intent), reviewMatchesMonitoring(review), review.controllerID == controllerID,
              review.sessionID == selectionSession, status?.session_id == review.sessionID,
              status?.printer?.id == saved.intent.printer_id else { return false }
        return review.hasFreshDeclaredContext(at: now())
    }
    func printReviewMatches(artifact: StudioControllerArtifact, plateIndex: Int, projectRevision: UInt64) -> Bool {
        guard let saved = printReview, let review = saved.review,
              let current = try? StudioControllerPrintReviewIntent(controllerID: saved.intent.controller_id,
                sessionID: saved.intent.session_id, printerID: saved.intent.printer_id,
                artifact: artifact, plateIndex: plateIndex, projectRevision: projectRevision) else { return false }
        return saved.intent == current && review.matches(current)
    }

    private func submit(_ request: StudioControllerRequest, using api: any StudioControllerAPI, generation g: UUID,
                        printConfirmation: StudioControllerPrintConfirmationBinding? = nil,
                        guardedPrint: StudioControllerGuardedPrintBinding? = nil,
                        motionSerialSHA256: String? = nil) async throws {
        guard generation == g, !Task.isCancelled, let configuration else { throw CancellationError() }
        try requireModelIdentity(request.kind)
        guard !resolvedMotionHistory.contains(where: { $0.request.id == request.id }) else { throw StudioControllerError.invalidIntent }
        guard request.motion_review == nil || (request.motion_review?.isValid == true &&
            motionSerialSHA256.map(StudioControllerReviewValidation.digest) == true) else { throw StudioControllerError.invalidIntent }
        if [.home, .jog].contains(request.kind) { legacyMotionDates = false }
        attempt = .init(configuration: configuration, request: request, job: nil,
            printConfirmation: printConfirmation, guardedPrint: guardedPrint, motionSerialSHA256: motionSerialSHA256)
        // This write must succeed BEFORE the POST. No automatic POST replay exists.
        do { try persist() }
        catch { attempt = nil; persistenceBroken = true; throw error }
        if let submitted = attempt { beginMotionActivity(submitted) }
        defer { finishMotionActivitySubmission(request) }
        if request.kind == .print {
            printOperationState = .submitting; printExplanation = nil
            pendingSupervisedUsage = printUsage.enabled ? (request.id, Date(), api.printSubmissionRoute) : nil
            if let pending = pendingSupervisedUsage {
                printUsage.printMilestone(.printAttempt, jobKey: request.id.uuidString, startedAt: pending.startedAt)
            }
            // This connection may consume its preparation only once. The
            // durable attempt preserves reconciliation across restart.
            preparedPrintBinding = nil
        }
        do {
            let job = try await api.submit(request)
            guard generation == g else { return }
            try accept(job, for: request)
        } catch {
            guard generation == g else { return }
            // Only an explicit nonacceptance response can clear the local attempt.
            if let error = error as? StudioControllerError, error == .denied || error == .rejected {
                attempt = nil
                if motionActivityReceipt?.activity.attempt.request == request { motionActivityReceipt = nil }
                do { try persist() } catch { persistenceBroken = true }
                if request.kind == .print {
                    printOperationState = .notSent; printExplanation = "Your computer rejected this request. Nothing was sent."
                    finishSupervisedUsage(request.id, .printFailed, reason: .printCommandFailed)
                }
                throw error
            }
            message = "Command outcome unknown. Check this job before another action; it will not be resent."
            if request.kind == .print { printOperationState = .uncertain; printExplanation = nil }
        }
    }
    /// A stable identity for SwiftUI's foreground task. State progress and busy
    /// changes never create a replacement observer or a new command request.
    var jobObservationID: JobObservationID? {
        // A successful Lamp GET clears the durable attempt before its one
        // status refresh. Keep that same SwiftUI task alive until the refresh
        // completes; terminal acceptance must not cancel its own read-back.
        if let completion = lampCompletionObservationID, completion.generation == generation,
           phase == .connected, !persistenceBroken, client != nil, jobObserverLease != nil { return completion }
        guard phase == .connected, !persistenceBroken, client != nil, let attempt,
              configuration == attempt.configuration, controllerID == attempt.request.controller_id,
              attempt.job?.state.isTerminal != true ||
                ([StudioControllerCommand.preparePrint, .print].contains(attempt.request.kind) && attempt.job?.state == .uncertain) else { return nil }
        return .init(generation: generation, requestID: attempt.request.id)
    }

    /// SwiftUI cancels its task when the scene becomes inactive. Retire the
    /// lease synchronously so a quick return to the foreground can start a new
    /// observer even while the old GET is finishing cancellation.
    func suspendJobObservation() { jobObserverLease = nil; lampCompletionObservationID = nil }

    /// Reads only the exact persisted UUID. Stops after a bounded foreground
    /// window, terminal outcome, permanent error, cancellation or connection
    /// change. The existing manual check remains available after this returns.
    func observeExistingJob() async {
        guard let identity = jobObservationID, jobObserverLease == nil, let api = client else { return }
        let lease = UUID(), started = uptime()
        jobObserverLease = lease
        defer {
            if jobObserverLease == lease { jobObserverLease = nil }
            if lampCompletionObservationID == identity { lampCompletionObservationID = nil }
        }
        // Only this foreground lease may request one inspection of an
        // uncertain preparation. The server inspects the persisted stage; it
        // never opens another package or authorizes a physical command.
        var requestedPreparationInspection = false
        let maximumDuration: TimeInterval = attempt?.request.kind == .print ? 1800 : 90
        let delays: [TimeInterval] = [1, 2, 3] + Array(repeating: 5, count: attempt?.request.kind == .print ? 359 : 15)
        for delay in delays {
            do { try await jobPollSleep(delay) } catch { return }
            guard !Task.isCancelled, jobObserverLease == lease, jobObservationID == identity else { return }
            let elapsed = uptime() - started
            guard elapsed.isFinite, elapsed >= 0, elapsed < maximumDuration else { break }
            // Serialize with manual checks and other explicit user operations.
            // Waiting for them spends this observer's existing budget.
            if isBusy { continue }
            guard let pending = attempt, pending.request.id == identity.requestID else { return }
            isBusy = true
            var shouldStop = false
            do {
                let job = try await api.job(id: identity.requestID)
                guard generation == identity.generation else { return }
                if Task.isCancelled || jobObserverLease != lease || jobObservationID != identity {
                    isBusy = false; return
                }
                if pending.request.kind == .setChamberLight, job.state == .succeeded {
                    lampCompletionObservationID = identity
                }
                try accept(job, for: pending.request)
                if pending.request.kind == .preparePrint, job.state == .uncertain,
                   !requestedPreparationInspection {
                    StudioControllerClient.recordIsolatedTransportEvent("automatic_inspection_context", path: "/reconcile")
                    let context = try await api.status()
                    guard generation == identity.generation else { return }
                    guard !Task.isCancelled, jobObserverLease == lease, jobObservationID == identity else {
                        isBusy = false
                        return
                    }
                    guard context.api_version == 1, context.controller_id == pending.request.controller_id
                    else { throw StudioControllerError.invalidResponse }
                    let inspectionElapsed = uptime() - started
                    guard inspectionElapsed.isFinite, inspectionElapsed >= 0, inspectionElapsed < 90 else {
                        isBusy = false
                        break
                    }
                    // Context reads can fail before any inspection is sent.
                    // Consume this lease's one POST only at the send boundary;
                    // any ambiguous reply after this point permits only GETs.
                    requestedPreparationInspection = true
                    let inspected = try await api.reconcilePreparation(id: pending.request.id,
                        controllerID: context.controller_id, sessionID: context.session_id,
                        printerID: pending.request.printer_id)
                    guard generation == identity.generation else { return }
                    guard !Task.isCancelled, jobObserverLease == lease, jobObservationID == identity else {
                        isBusy = false
                        return
                    }
                    guard inspected.state == .uncertain || inspected.state == .succeeded
                    else { throw StudioControllerError.invalidResponse }
                    try accept(inspected, for: pending.request)
                }
                if pending.request.kind == .setChamberLight, job.state == .succeeded {
                    try await refresh(using: api, generation: identity.generation)
                    if lampCompletionObservationID == identity { lampCompletionObservationID = nil }
                }
            } catch {
                guard generation == identity.generation else { return }
                if Task.isCancelled || jobObserverLease != lease { isBusy = false; return }
                message = safeMessage(error)
                // Only bounded connectivity failures can be retried with GET.
                // Missing jobs and invalid/denied responses retain the attempt.
                let retryableURLCodes: Set<URLError.Code> = [.timedOut, .networkConnectionLost,
                    .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed]
                let transient = (error as? StudioControllerError) == .unavailable
                    || (error as? URLError).map { retryableURLCodes.contains($0.code) } == true
                shouldStop = !transient || persistenceBroken
            }
            if generation == identity.generation { isBusy = false }
            if shouldStop || jobObservationID != identity { return }
        }
        if !Task.isCancelled, jobObserverLease == lease, jobObservationID == identity {
            message = "This job is still unresolved. Use Check existing job to update its status; it will not be sent again."
        }
    }

    func reconcile() async {
        guard !isBusy, let api = client, let attempt,
              configuration == attempt.configuration, controllerID == attempt.request.controller_id else { return }
        isBusy = true; let g = generation
        defer { if generation == g { isBusy = false } }
        do {
            let job = try await api.job(id: attempt.request.id)
            guard generation == g else { return }
            try accept(job, for: attempt.request)
            if attempt.request.kind == .setChamberLight, job.state == .succeeded {
                try await refresh(using: api, generation: g)
            }
        } catch { if generation == g { message = safeMessage(error) } }
    }
    var canAcknowledgePrint: Bool {
        !isBusy && !persistenceBroken && phase == .connected && client != nil && clientInstanceID != nil
            && attempt?.request.kind == .print && attempt?.job?.state == .uncertain
            && attempt?.configuration == configuration
            && !["printing", "preparing", "paused"].contains(attempt?.job?.print_observation?.phase ?? "")
    }
    /// Called only by the explicit stopped-job confirmation. Saves the intent
    /// first so a lost reply can be recovered by GET, never by replaying Print.
    func acknowledgeStoppedPrint() async {
        guard canAcknowledgePrint, let api = client, let original = attempt, let clientInstanceID,
              let controllerID, let selectionSession else { return }
        isBusy = true; let g = generation
        defer { if generation == g { isBusy = false } }
        do {
            if printAcknowledgmentPending == nil {
                printAcknowledgmentPending = .init(controllerID: controllerID, sessionID: selectionSession,
                    clientID: clientInstanceID, printerID: original.request.printer_id)
                do { try persist() } catch { persistenceBroken = true; throw error }
            }
            let job = try await api.acknowledgePrint(id: original.request.id, confirmation: printAcknowledgmentPending!)
            guard generation == g else { return }
            try accept(job, for: original.request)
        } catch { if generation == g { message = safeMessage(error) } }
    }

    var canInspectPreparation: Bool {
        !isBusy && !persistenceBroken && phase == .connected && client != nil
            && attempt?.request.kind == .preparePrint && attempt?.job?.state == .uncertain
            && attempt?.configuration == configuration && attempt?.request.controller_id == controllerID
    }

    /// Explicit inspection of the existing prepare UUID. Never repeats Open,
    /// uploads again, or creates a replacement request after an uncertain result.
    func inspectPreparation() async {
        StudioControllerClient.recordIsolatedTransportEvent("manual_inspection_entered", path: "/reconcile")
        guard canInspectPreparation, let api = client, let attempt else {
            StudioControllerClient.recordIsolatedTransportEvent(isBusy ? "manual_inspection_busy" : "manual_inspection_not_admitted", path: "/reconcile")
            return
        }
        isBusy = true; let g = generation
        defer { if generation == g { isBusy = false } }
        do {
            // The Device pane may have been replaced by Preview. Refresh server
            // context only; do not require a new printer/idle/cloud observation.
            let current = try await api.status()
            guard generation == g, current.api_version == 1,
                  current.controller_id == attempt.request.controller_id else { throw StudioControllerError.invalidResponse }
            let job = try await api.reconcilePreparation(id: attempt.request.id, controllerID: current.controller_id,
                sessionID: current.session_id, printerID: attempt.request.printer_id)
            guard generation == g else { return }
            guard job.state == .uncertain || job.state == .succeeded else { throw StudioControllerError.invalidResponse }
            try accept(job, for: attempt.request)
            if job.state == .uncertain { message = "Inspection requested for the existing package. Check this job for its result; the package will not be opened again." }
        } catch { if generation == g { message = safeMessage(error) } }
    }

    private func validatedPrintOutcome(_ job: StudioControllerJob, request: StudioControllerRequest) -> Bool {
        if request.mode == "guarded_dispatch" {
            guard let proof = attempt?.guardedPrint, clientInstanceID == proof.authorization.clientInstanceID,
                  attempt?.printConfirmation == nil else { return false }
            return job.hasValidGuardedPrintOutcome(for: request, binding: proof)
        }
        guard let proof = attempt?.printConfirmation, clientInstanceID == proof.readiness.clientInstanceID,
              attempt?.guardedPrint == nil else { return false }
        return job.hasValidSupervisedPrintOutcome(for: request, confirmation: proof)
    }
    private func accept(_ job: StudioControllerJob, for request: StudioControllerRequest) throws {
        if job.lamp_acknowledgment != nil {
            guard request.kind == .setChamberLight, let original = attempt,
                  original.request == request else { throw StudioControllerError.invalidResponse }
            let context = lampAcknowledgmentPending?.context ?? .init(controller_id: request.controller_id,
                session_id: request.session_id, printer_id: request.printer_id)
            try finishLampAcknowledgment(job, original: original, context: context)
            return
        }
        guard job.print_observation == nil || job.print_observation?.matches(job) == true,
              job.print_resolution == nil || job.print_resolution?.matches(job) == true else { throw StudioControllerError.invalidResponse }
        guard job.matches(request), job.expires_at >= job.created_at else { throw StudioControllerError.invalidResponse }
        var resolvedMotion: StudioControllerAttempt?
        if let receipt = job.motion_resolution {
            guard var archived = attempt, archived.request == request else { throw StudioControllerError.invalidResponse }
            archived.job = job
            guard receipt.matches(archived, now: now()) else { throw StudioControllerError.invalidResponse }
            resolvedMotion = archived
        }
        if job.state == .delivered {
            guard let original = attempt, original.request == request,
                  let serial = original.motionSerialSHA256,
                  job.hasValidMotionDelivery(for: request, serialSHA256: serial) else { throw StudioControllerError.invalidResponse }
        }
        let ownerResolvedMissingOutcome = attempt.map { original in
            job.effectivePrintResult == nil && job.print_resolution?.matchesHistoricalBinding(job,attempt:original) == true
                && job.print_resolution?.clientInstanceID == clientInstanceID
        } ?? false
        if job.effectivePrintResult == nil, job.print_resolution != nil, !ownerResolvedMissingOutcome { throw StudioControllerError.invalidResponse }
        let noDispatchProof = request.kind == .print && request.mode == "guarded_dispatch" && job.state == .failed
            && clientInstanceID == attempt?.guardedPrint?.authorization.clientInstanceID
            && attempt?.printConfirmation == nil
            && (attempt?.job == nil || attempt?.job?.state == .accepted)
            && job.hasValidServerDispatchNotStarted(for: request, binding: attempt?.guardedPrint)
        let originalAttempt = noDispatchProof ? attempt : nil
        let originalLastJob = lastJob, originalPrintState = printOperationState
        if request.kind == .print, job.state == .succeeded || job.state == .failed {
            guard noDispatchProof || validatedPrintOutcome(job, request: request) else { throw StudioControllerError.invalidResponse }
        }
        if request.kind == .print, job.state == .uncertain, job.effectivePrintResult != nil {
            guard validatedPrintOutcome(job, request: request) else { throw StudioControllerError.invalidResponse }
        }
        if request.kind == .setChamberLight, job.state == .uncertain, job.result != nil,
           !job.hasValidLampOutcome(for: request) { throw StudioControllerError.invalidResponse }
        if request.kind == .setChamberLight { lampMessage = nil; lampExpiryUptime = nil }
        if job.state == .succeeded, request.mode != "guarded_dispatch", !job.hasValidSuccessEvidence(for: request) { throw StudioControllerError.invalidResponse }
        if let previous = attempt?.job {
            let exactDates = job.created_at == previous.created_at && job.expires_at == previous.expires_at
            // Old ledger encoding discarded subsecond dates. Recover those
            // fractions only for the same immutable uncertain Print response;
            // request, original outcome, error, review and artifact stay exact.
            let restoredDates = legacyPrintDates && request.kind == .print && previous.state == .uncertain && job.state == .uncertain
                && previous.result == job.result && previous.error == job.error && (ownerResolvedMissingOutcome || validatedPrintOutcome(job,request:request))
                && floor(job.created_at.timeIntervalSince1970) == previous.created_at.timeIntervalSince1970
                && floor(job.expires_at.timeIntervalSince1970) == previous.expires_at.timeIntervalSince1970
            // Legacy motion persistence used whole seconds. Only the typed,
            // bound no-input receipt may restore fractions of the same record.
            let motionWithPreviousDates = StudioControllerJob(id: job.id, kind: job.kind, printer_id: job.printer_id,
                state: job.state, artifact_id: job.artifact_id, parameters: job.parameters, created_at: previous.created_at,
                expires_at: previous.expires_at, result: job.result, error: job.error)
            let restoredMotionDates = legacyMotionDates && resolvedMotion != nil && previous.state == .uncertain
                && previous.motion_resolution == nil && previous.withoutMotionResolution == motionWithPreviousDates
                && floor(job.created_at.timeIntervalSince1970) == previous.created_at.timeIntervalSince1970
                && floor(job.expires_at.timeIntervalSince1970) == previous.expires_at.timeIntervalSince1970
            guard exactDates || restoredDates || restoredMotionDates else { throw StudioControllerError.invalidResponse }
            if restoredDates { legacyPrintDates = false }
            // A durable inspector result can arrive after app restart. Only a
            // bound preparation success can resolve uncertainty; absence or an
            // inspection error cannot prove that Open never happened.
            let preparationResolved = request.kind == .preparePrint && previous.state == .uncertain
                && job.state == .succeeded && job.hasValidSuccessEvidence(for: request)
            let printResolved = false // Historical unknown Send records are never rewritten as success.
            let motionReceiptAdded = resolvedMotion != nil && previous.state == .uncertain && job.state == .uncertain
                && (previous.motion_resolution == nil || previous.motion_resolution == job.motion_resolution)
                && (previous.withoutMotionResolution == job.withoutMotionResolution || restoredMotionDates)
            let stillUncertain = previous.state == .uncertain && job.state == .uncertain && (request.kind == .preparePrint ||
                (request.kind == .print && previous.result == job.result && previous.error == job.error &&
                 (previous.recovered_print_result == nil || previous.recovered_print_result == job.recovered_print_result) && (ownerResolvedMissingOutcome || validatedPrintOutcome(job, request: request))))
            guard !previous.state.isTerminal || previous == job || preparationResolved || printResolved || stillUncertain || motionReceiptAdded else {
                throw StudioControllerError.invalidResponse
            }
            let rank: [StudioControllerJob.State: Int] = [.accepted: 0, .awaitingExecution: 1, .running: 2, .succeeded: 3, .failed: 3, .uncertain: 3, .delivered: 3]
            guard rank[job.state, default: -1] >= rank[previous.state, default: 0] else { throw StudioControllerError.invalidResponse }
        }
        if let archived = resolvedMotion {
            let original = attempt, oldHistory = resolvedMotionHistory, oldLast = lastJob, oldLegacy = legacyMotionDates
            resolvedMotionHistory = [archived]; attempt = nil; lastJob = job; legacyMotionDates = false
            do { try persist() } catch {
                attempt = original; resolvedMotionHistory = oldHistory; lastJob = oldLast; legacyMotionDates = oldLegacy
                persistenceBroken = true; throw error
            }
            clearMotionStatus()
            acceptMotionActivity(job, for: request)
            message = job.outcomeTitle
            return
        }
        if let receipt = job.print_resolution, let original = attempt {
            guard receipt.matches(job), receipt.clientInstanceID == clientInstanceID else { throw StudioControllerError.invalidResponse }
            var archived = original; archived.job = job
            let oldHistory = resolvedPrintHistory, oldPending = printAcknowledgmentPending
            let oldReview = printReview, oldBinding = preparedPrintBinding
            resolvedPrintHistory.append(archived); attempt = nil; printAcknowledgmentPending = nil
            printReview = nil; preparedPrintBinding = nil; lastJob = job
            do { try persist() } catch {
                attempt = original; resolvedPrintHistory = oldHistory; printAcknowledgmentPending = oldPending
                printReview = oldReview; preparedPrintBinding = oldBinding; persistenceBroken = true; throw error
            }
            printOperationState = nil; message = receipt.title + ". Review a new print when ready."
            recordSupervisedUsage(job)
            return
        }
        lastJob = job; attempt?.job = job
        if request.kind == .print {
            switch job.state {
            case .accepted, .awaitingExecution: printOperationState = .queued
            case .running: printOperationState = .dispatching
            case .uncertain: printOperationState = job.print_observation?.phase == "printing" ? .taskStarted : .uncertain
            case .failed: printOperationState = .notSent
            case .succeeded: printOperationState = .taskStarted
            case .delivered: throw StudioControllerError.invalidResponse
            }
            printExplanation = nil
        }
        if job.state == .succeeded || job.state == .failed || job.state == .delivered { attempt = nil }
        do { try persist() } catch {
            if noDispatchProof {
                attempt = originalAttempt; lastJob = originalLastJob; printOperationState = originalPrintState
            }
            persistenceBroken = true; throw error
        }
        acceptMotionActivity(job, for: request)
        if request.kind == .print { recordSupervisedUsage(job) }
        message = job.outcomeTitle
    }

    /// Only called after accept() has validated the exact request and
    /// receipt. Connect dispatch and worker execution are not printer starts.
    private func recordSupervisedUsage(_ job: StudioControllerJob) {
        guard pendingSupervisedUsage?.id == job.id else { return }
        if job.print_observation?.phase == "printing" ||
            job.print_observation?.fields["initial_start"] != nil ||
            job.print_resolution?.fields["kind"] == .string("connect_terminal_after_start") {
            finishSupervisedUsage(job.id, .printStarted)
        } else if job.state == .failed || job.print_observation?.phase == "failed" {
            finishSupervisedUsage(job.id, .printFailed, reason: job.print_observation?.phase == "failed" ? .printPrinterFailed : nil)
        } else if job.print_resolution != nil || ["cancelled", "finished"].contains(job.print_observation?.phase ?? "") {
            finishSupervisedUsage(job.id, .printUnconfirmed)
        }
    }

    private func finishSupervisedUsage(_ id: UUID, _ event: StudioUsageSharing.Event,
                                       reason: StudioUsageSharing.PrintMetric? = nil) {
        guard let pending = pendingSupervisedUsage, pending.id == id else { return }
        pendingSupervisedUsage = nil
        if printUsage.enabled {
            printUsage.printOutcome(event, route: pending.route, jobKey: id.uuidString, startedAt: pending.startedAt, reason: reason)
        }
    }

    private func safeMessage(_ error: Error) -> String {
        if error is StudioControllerPeerError { return StudioControllerError.invalidCertificate.localizedDescription }
        if let error = error as? StudioRemoteAccessError { return error.localizedDescription }
        if let error = error as? StudioControllerError { return error.localizedDescription }
        if let error = error as? StudioCompanionCompatibilityError { return error.localizedDescription }
        if let error = error as? StudioPrintPackageError { return error.localizedDescription }
        if let error = error as? URLError, [.serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .secureConnectionFailed].contains(error.code) {
            return StudioControllerError.invalidCertificate.localizedDescription
        }
        return StudioControllerError.unavailable.localizedDescription
    }
}

/// Generated by the app and saved independently of endpoint/test provisioning.
/// An existing malformed record is never replaced with a convenient new ID.
struct StudioControllerLocalClientIdentity: Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    private struct Record: Codable { let schema_version: Int; let origin: String; let id: UUID; let created_at: Date }
    static func loadOrCreate(at selectedURL: URL? = nil) throws -> Self {
        let url = selectedURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioController", isDirectory: true).appendingPathComponent("client-instance.json")
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            guard data.count <= 4096 else { throw StudioControllerError.invalidResponse }
            let value = try StudioControllerCoding.decoder().decode(Record.self, from: data)
            guard value.schema_version == 1, value.origin == "app_generated_persisted", value.created_at.timeIntervalSince1970.isFinite,
                  value.created_at.timeIntervalSince1970 > 0 else { throw StudioControllerError.invalidResponse }
            return .init(id: value.id, createdAt: value.created_at)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let value = Record(schema_version: 1, origin: "app_generated_persisted", id: UUID(), created_at: Date())
        try StudioControllerCoding.encoder().encode(value).write(to: url, options: .atomic)
        // Confirm the persisted value before exposing it for owner enrollment.
        return try loadOrCreate(at: url)
    }
}

#if targetEnvironment(simulator)
extension StudioControllerStore {
    /// Explicit isolated simulator provisioning only. Loading never connects.
    /// No token travels through launch arguments, logging, or production storage.
    private func loadExplicitSimulatorProvisioning(session: UUID) {
        guard ProcessInfo.processInfo.environment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] == "1" else { return }
        struct Provisioning: Decodable {
            let address: String
            let certificate_pem: String
            let certificate_sha256: String
            let token: String
        }
        do {
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let file = documents.appendingPathComponent("StudioUITests", isDirectory: true)
                .appendingPathComponent(session.uuidString, isDirectory: true).appendingPathComponent("controller.json")
            let properties = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard properties.isRegularFile == true, properties.isSymbolicLink != true,
                  let size = properties.fileSize, size <= 131_072 else { throw StudioControllerError.invalidConfiguration }
            let p = try JSONDecoder().decode(Provisioning.self, from: Data(contentsOf: file))
            let c = try StudioControllerConfiguration(address: p.address, certificate: Data(p.certificate_pem.utf8), fingerprint: p.certificate_sha256)
            try credentials.save(p.token, account: c.credentialAccount)
            configuration = c; savedTokenAvailable = true; try persist()
        } catch { message = "The isolated controller test configuration could not be loaded." }
    }
}
#endif

extension StudioControllerStore {
    private func acceptObservedPrint(_ report: StudioControllerStatus) {
        guard let value = report.observed_print, let identity = report.printer?.identity, identity.isValid,
              value.fields["controller_id"] == .string(report.controller_id.uuidString.lowercased()),
              value.fields["session_id"] == .string(report.session_id.uuidString.lowercased()),
              value.fields["printer_id"] == .string(report.printer?.id ?? ""),
              value.observation["serial_sha256"] == .string(identity.serial_sha256),
              (0..<15).contains(now().timeIntervalSince(value.observedAt)) else { observedPrintReceipt = nil; return }
        if let old = observedPrintReceipt, old.value.observation["observation_id"] == value.observation["observation_id"] {
            if old.value != value { observedPrintReceipt = nil }; return
        }
        observedPrintReceipt = (value, now(), uptime(), uptime() + 15 - now().timeIntervalSince(value.observedAt))
    }
    var currentObservedPrint: StudioControllerObservedPrint? {
        guard printerBindingPermitsActions, phase == .connected, let report = status,
              report.controller_id == controllerID, report.session_id == selectionSession, report.worker.connected,
              let heartbeat = report.worker.heartbeat_age_seconds, (0..<15).contains(heartbeat),
              let stamp = statusUptime, (0..<15).contains(uptime()-stamp), let receipt = observedPrintReceipt,
              now() >= receipt.received, uptime() >= receipt.uptime, uptime() < receipt.expiry,
              (0..<15).contains(now().timeIntervalSince(receipt.value.observedAt)),
              report.observed_print == receipt.value,
              receipt.value.fields["printer_id"] == .string(selectedPrinterID ?? "") else { return nil }
        return receipt.value
    }
    private func acceptTaskControlStatus(_ report: StudioControllerStatus) {
        guard let snapshot = report.task_control else { taskControlReceipt = nil; return }
        let value = snapshot.task, age = now().timeIntervalSince(value.observedAt)
        guard age.isFinite, (0..<15).contains(age), report.controller_id == controllerID,
              value.printerID == selectedPrinterID, let identity = report.printer?.identity, identity.isValid,
              value.fields["serial_sha256"] == .string(identity.serial_sha256)
        else { taskControlReceipt = nil; return }
        if let old = taskControlReceipt, old.observation.fields["observation_id"] == value.fields["observation_id"] {
            if old.observation != value { taskControlReceipt = nil }; return
        }
        taskControlReceipt = (value, now(), uptime(), uptime() + 15 - age)
    }
    var currentControlTask: StudioControllerTaskObservation? {
        guard printerBindingPermitsActions, phase == .connected, let report = status,
              report.controller_id == controllerID, report.session_id == selectionSession,
              report.worker.connected, let heartbeat = report.worker.heartbeat_age_seconds, (0...15).contains(heartbeat),
              let received = statusUptime, (0..<15).contains(uptime() - received), let receipt = taskControlReceipt,
              now() >= receipt.receivedAt, uptime() >= receipt.uptime, uptime() < receipt.expiry,
              (0..<15).contains(now().timeIntervalSince(receipt.observation.observedAt)),
              report.task_control?.task == receipt.observation, receipt.observation.printerID == selectedPrinterID else { return nil }
        return receipt.observation
    }
    func canControlTask(_ action: StudioControllerTaskAction) -> Bool {
        guard action != .resume || modelIdentityChangeBlock == nil else { return false }
        guard !isBusy, !persistenceBroken, taskControlAttempt?.isUnresolved != true,
              let task = currentControlTask, clientInstanceID != nil,
              status?.task_control?.capabilities[action.rawValue] == true else { return false }
        return action.accepts(task.state)
    }
    func noteTaskControlNeedsFreshStatus() {
        taskControlMessage = taskControlAttempt?.isUnresolved == true
            ? "The control outcome is unknown. Checking status will not send it again."
            : "Printer status changed. Refresh the current print before trying again. Nothing was sent."
    }
    func controlTask(_ action: StudioControllerTaskAction, expected: StudioControllerTaskObservation, stopConfirmed: Bool = false) async {
        guard canControlTask(action), let current = currentControlTask, current.target == expected.target,
              let report = status, let clientID = clientInstanceID, let api = client,
              action != .stop || stopConfirmed else { taskControlMessage = "Printer status changed. Check the current print and try again."; return }
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let g = generation
        do {
            let request = try StudioControllerTaskControlRequest(fields: ["schema_version": .integer(1),
                "id": .string(UUID().uuidString.lowercased()), "controller_id": .string(report.controller_id.uuidString.lowercased()),
                "session_id": .string(report.session_id.uuidString.lowercased()), "client_instance_id": .string(clientID.uuidString.lowercased()),
                "action": .string(action.rawValue), "task": .object(current.target), "confirmed_at": .string(formatter.string(from: now())),
                "stop_confirmed": .bool(action == .stop)])
            taskControlAttempt = .init(request: request, job: nil)
            do { try persist() } catch { persistenceBroken = true; taskControlMessage = "The printer control could not be saved. Nothing was sent."; return }
            taskControlReceipt = nil
            isBusy = true; taskControlMessage = action.pendingTitle
            defer { if generation == g { isBusy = false } }
            let job = try await api.submitTaskControl(request)
            guard generation == g, !Task.isCancelled, job.request == request else { return }
            taskControlAttempt?.job = job
            do { try persist() } catch { persistenceBroken = true; throw error }
            describeTaskControl(job)
            if job.isTerminal {
                do { try await refresh(using: api, generation: g) }
                catch { if generation == g { taskControlReceipt = nil } }
            }
        } catch {
            if generation == g { taskControlMessage = "The control outcome is unknown. Checking status will not send it again." }
        }
    }
    private func describeTaskControl(_ job: StudioControllerTaskControlJob) {
        switch job.state {
        case "accepted", "running": taskControlMessage = job.request.action.pendingTitle
        case "succeeded":
            taskControlMessage = switch job.request.action { case .pause: "Printer reports paused."; case .resume: "Printer reports printing."; case .stop: "Printer reports this print stopped." }
        case "failed": taskControlMessage = "The control was not sent. Refresh printer status before trying again."
        default: taskControlMessage = "The control outcome is unknown. Checking status will not send it again."
        }
    }
    private func observeTaskControl(using api: any StudioControllerAPI, generation g: UUID) async {
        guard let original = taskControlAttempt, original.isUnresolved else { return }
        do {
            let job = try await api.taskControl(id: original.request.id)
            guard generation == g, !Task.isCancelled, taskControlAttempt?.request == original.request,
                  job.request == original.request else { return }
            taskControlAttempt?.job = job; try persist(); describeTaskControl(job)
        } catch {
            if generation == g { taskControlMessage = "The control outcome is still unknown. No control was repeated." }
        }
    }
    func checkTaskControl() async {
        guard !isBusy, phase == .connected, let api = client else { return }
        let g = generation; isBusy = true
        defer { if generation == g { isBusy = false } }
        await observeTaskControl(using: api, generation: g)
    }
}

// MARK: - Print jobs through the Mac bridge (Bambu's own library)

extension StudioControllerStore {
    /// True when the controller reports the owner-enabled bridge print path.
    var bridgePrintAvailable: Bool { status?.bridge_print?.print_supported == true }
    var bridgePrintBlockingJob: UUID? { status?.bridge_print?.blocking_job_id }
    /// A blocking bridge job, or a bridge ledger the iPad couldn't read.
    var bridgePrintBlocks: Bool { bridgePrintBlockingJob != nil || status?.bridgePrintUnreadable == true }

    /// Uploads the verified sliced package once; the returned artifact is what
    /// the controller hands to the bridge.
    func uploadBridgePrintPackage(_ package: StudioPrintPackage) async throws -> StudioControllerArtifact {
        guard let api = client else { throw StudioControllerError.unavailable }
        let exports = FileManager.default.temporaryDirectory.appendingPathComponent("StudioBridgePrintUploads", isDirectory: true)
        let file = try await Task.detached(priority: .utility) {
            try package.prepareExport(in: exports, filename: "print.gcode.3mf")
        }.value
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let count = attributes[.size] as? NSNumber, (1...1_073_741_824).contains(count.int64Value) else {
            throw StudioControllerError.changedArtifact
        }
        return try await api.upload(file: file, id: UUID(), sha256: package.archiveSHA256, byteCount: count.int64Value)
    }

    func submitBridgePrint(_ body: [String: Any]) async throws -> StudioBridgePrintJob {
        guard let api = client else { throw StudioControllerError.unavailable }
        return try await api.submitBridgePrint(body)
    }

    func bridgePrintJob(id: UUID) async throws -> StudioBridgePrintJob {
        guard let api = client else { throw StudioControllerError.unavailable }
        return try await api.bridgePrint(id: id)
    }

    func acknowledgeBridgePrint(id: UUID) async throws -> StudioBridgePrintJob {
        guard let api = client else { throw StudioControllerError.unavailable }
        let job = try await api.acknowledgeBridgePrint(id: id)
        await refresh()
        return job
    }

    func bridgeNozzleMapping(_ body: [String: Any]) async throws -> StudioBridgeNozzleMappingResult {
        guard let api = client else { throw StudioControllerError.unavailable }
        return try await api.bridgeNozzleMapping(body)
    }
}

// MARK: - Printing through the Mac's LAN link (StudioRemotePrint)

/// The Mac route uses this connection's own client (it never opens a second
/// relay session), and only while the controller is connected.
extension StudioControllerStore: StudioRemotePrintAPIProviding {
    var ledgerReadAPI: (any StudioControllerAPI)? {
        guard transportIsFresh, printerScopeDigest == nil || status?.lan_print?.printer_serial_sha256 == printerScopeDigest else { return nil }
        return client
    }
    var remotePrintAPI: (any StudioControllerAPI)? {
        guard phase == .connected, printerScopeDigest == nil || statusIsFresh else { return nil }
        return client
    }
}

// MARK: - Happy eyeballs for the controller handshake

/// One handshake's race between the home controller address and the paired
/// Mac (StudioRouteRace): home first, the Mac after the head start, or at once
/// when home is out. Only `health()` (a read-only GET) runs before a winner,
/// and every other client is invalidated before the store uses the winner, so
/// nothing after health ever runs on two routes. The failure rules are those
/// of one route at a time: a rejected home peer may only be followed by the
/// Mac, and trust, identity or authorization failures at home never fall
/// through to it.
@MainActor final class StudioControllerRouteRace {
    struct Winner {
        let api: any StudioControllerAPI
        let health: StudioControllerHealth
        let route: StudioConnectionRoute
        /// When the winner's health request started (the latency baseline).
        let started: TimeInterval
    }
    private enum Leg { case pending, running, ended }
    private let factory: @MainActor (StudioConnectionRoute) async throws -> (any StudioControllerAPI)?
    private let isTransient: (Error) -> Bool
    private let uptime: () -> TimeInterval
    private var continuation: CheckedContinuation<Void, Error>?
    private var winner: Winner?
    private var finished = false
    private var local = Leg.running, remote = Leg.pending
    private var clients: [StudioConnectionRoute: any StudioControllerAPI] = [:]
    private var localError: Error?, remoteError: Error?
    /// The home address answered with a TLS peer that is not the paired controller.
    private(set) var localRejected = false

    init(factory: @escaping @MainActor (StudioConnectionRoute) async throws -> (any StudioControllerAPI)?,
         isTransient: @escaping (Error) -> Bool, uptime: @escaping () -> TimeInterval) {
        self.factory = factory; self.isTransient = isTransient; self.uptime = uptime
    }

    /// The winning route's client and health, or the outcome's error.
    func run(remoteDelay: TimeInterval,
             schedule: @MainActor @Sendable (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void) async throws -> Winner {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation
            Task { @MainActor in await self.leg(.local) }
            if remoteDelay > 0 { schedule(remoteDelay) { [weak self] in self?.startRemote() } }
            else { startRemote() }
        }
        guard let winner else { throw CancellationError() }
        return winner
    }

    /// The store moved on (reset, disconnect, background): every client goes.
    func cancel() { finish(throwing: CancellationError()) }

    private func startRemote() {
        guard !finished, remote == .pending else { return }
        remote = .running
        Task { @MainActor in await self.leg(.remote) }
    }

    private func leg(_ route: StudioConnectionRoute) async {
        let api: any StudioControllerAPI
        do {
            guard let made = try await factory(route) else { ended(route, nil); return }
            api = made
        } catch { ended(route, error); return }
        guard !finished, (route == .local ? local : remote) == .running else { api.invalidate(); return }
        clients[route] = api
        let started = uptime()
        do {
            let health = try await api.health()
            guard !finished, clients[route] != nil else { return }
            clients.removeValue(forKey: route)
            winner = Winner(api: api, health: health, route: route, started: started)
            finish(throwing: nil)
        } catch { ended(route, error) }
    }

    private func ended(_ route: StudioConnectionRoute, _ error: Error?) {
        guard !finished else { return }
        clients.removeValue(forKey: route)?.invalidate()
        if route == .local {
            local = .ended; localError = error
            if let error, (error as? StudioControllerPeerError) == .rejectedBeforeAuthentication {
                localRejected = true; startRemote()
            } else if let error, !isTransient(error) {
                remote = .ended; clients.removeValue(forKey: .remote)?.invalidate()
            } else {
                // Home is unreachable: the Mac need not wait out the head start.
                startRemote()
            }
        } else {
            remote = .ended; remoteError = error
        }
        guard local == .ended, remote == .ended else { return }
        finish(throwing: outcome())
    }

    private func outcome() -> Error {
        if localRejected { return remoteError ?? localError ?? StudioControllerError.unavailable }
        if let localError, !isTransient(localError) { return localError }
        if let remoteError, !isTransient(remoteError) { return remoteError }
        return remoteError ?? localError ?? StudioControllerError.unavailable
    }

    private func finish(throwing error: Error?) {
        guard !finished else { return }
        finished = true
        let losers = Array(clients.values); clients.removeAll()
        losers.forEach { $0.invalidate() }
        let continuation = self.continuation; self.continuation = nil
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }
}
