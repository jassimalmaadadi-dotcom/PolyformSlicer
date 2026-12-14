import SwiftUI
import UIKit

#if targetEnvironment(simulator)
private enum StudioControllerPresentationFixtureMode: String {
    case phase3CompanionOnly = "phase3-companion-only"
    case phase3Camera = "phase3-camera-offline"
    case phase3CameraH264 = "phase3-camera-h264"
    case phase3CameraStalled = "phase3-camera-stalled"
    case phoneAwayCamera = "phone-away-camera-h264"
    case awayHotends = "print-hotends-away"
    case companionInvitation = "companion-invitation"
    var usesAwayRoute: Bool { self == .phoneAwayCamera || self == .awayHotends || self == .companionInvitation }
    case phase3Storage = "phase3-storage-offline"
    case phase3StorageUnavailable = "phase3-storage-unavailable"
    case phase3StorageMismatch = "phase3-storage-mismatch"
    var isPhase3: Bool { rawValue.hasPrefix("phase3-") || usesAwayRoute }
    var hasH264Camera: Bool { self == .phase3CameraH264 || self == .phoneAwayCamera }
    var hasPhase3Camera: Bool { self == .phase3Camera || self == .phase3CameraStalled || hasH264Camera }
    static let phase3WholeAppNames = ["phase3-companion-only", "phase3-camera-offline", "phase3-camera-h264", "phase3-camera-stalled", "phase3-storage-offline", "phase3-storage-unavailable", "phase3-storage-mismatch", "phone-away-camera-h264", "print-hotends-away", "companion-invitation"]
    case configurationError = "connected-configuration-error"
    case connectionRetry = "connection-retry-after-health-failure"
    case savedConnection = "saved-connection-one-button"
    case taskControls = "task-controls-offline"
    case lampControls = "lamp-controls-offline"
    case motionControls = "motion-controls-offline"
    case motionAdmission = "motion-admission-blocked"
    case uncertainPrint = "uncertain-print-offline"
    case nativeWorkflow = "native-package-workflow-no-owner"
    case guardedConfirmation = "guarded-confirmation-no-owner"
    case historicalReview = "historical-review-without-result"
    case retainedReviewRejected = "retained-review-rejected"
    case retainedReviewUnavailable = "retained-review-response-unavailable"
}
/// Explicit offline UI fixture. It never constructs StudioControllerClient,
/// contacts an endpoint, reads saved credentials, or supports real printer commands.
@MainActor private final class StudioControllerPresentationFixture: ObservableObject {
    @Published private(set) var ready = false
    @Published private(set) var setupError: String?
    let api: StudioControllerPresentationFixtureAPI
    let store: StudioControllerStore
    let guardedPackage: StudioPrintPackage?

    private let mode: StudioControllerPresentationFixtureMode
    private let fixtureConfiguration: StudioControllerConfiguration?
    private let modelHistory: StudioModelRestrictionHistory

    init(modelHistory: StudioModelRestrictionHistory = .fixture(session: UUID())) {
        let mode = StudioControllerPresentationFixtureMode(rawValue: ProcessInfo.processInfo.environment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] ?? "") ?? .configurationError
        self.mode = mode
        self.modelHistory = modelHistory
        let api = StudioControllerPresentationFixtureAPI()
        api.mode = mode
        if mode == .companionInvitation {
            let env = ProcessInfo.processInfo.environment
            guard case .fixture(let session) = StudioUISessionAdmission.decide(environment: env),
                  let digest = env["STUDIO_UI_TEST_COMPANION_BUILD"],
                  let version = env["STUDIO_UI_TEST_COMPANION_VERSION"] else { fatalError("Missing synthetic Companion") }
            // Keep installation preferences stable even when the paired computer changes.
            api.controllerID = env["STUDIO_UI_TEST_COMPANION_ID"].flatMap(UUID.init(uuidString:)) ?? session
            api.pauseUntilIdle = env["STUDIO_UI_TEST_COMPANION_ROLLOUT"] == "pauseThenIdle"
            api.invitationBuild = .init(build_id: digest, version: version, client_min: 1, client_max: 2,
                remote_protocol: 3, data_read_min: 1, data_read_max: 1, data_write: 1)
        }
        api.startSyntheticMotionPulse()
        self.api = api
        let persistence = StudioControllerMemoryPersistence()
        api.persistence = persistence
        var configuration: StudioControllerConfiguration?
        var failure: String?
        var guardedPackage: StudioPrintPackage?
        var identity: StudioControllerLocalClientIdentity?
        do {
            let configured = try Self.makeConfiguration()
            configuration = configured
            if mode == .connectionRetry {
                persistence.state = .init(configuration: configured, attempt: nil, printReview: nil)
            } else if mode == .savedConnection || mode == .nativeWorkflow || mode == .taskControls || mode == .lampControls || mode == .motionControls || mode == .motionAdmission || mode.isPhase3 {
                persistence.state = .init(configuration: configured, attempt: nil, printReview: nil,
                    reconnectAutomatically: mode.usesAwayRoute, pairedControllerID: api.controllerID,
                    pairedPrinterID: "synthetic-ui-printer")
                if mode == .companionInvitation || mode == .phoneAwayCamera,
                   ProcessInfo.processInfo.environment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] == "saved77" {
                    var stop = try api.completedStop()
                    if mode == .phoneAwayCamera {
                        api.heldStop = stop.job
                        stop.job = nil
                    }
                    persistence.state.taskControlAttempt = stop
                }
                if mode == .nativeWorkflow || mode == .taskControls || mode == .motionAdmission {
                    let session = UUID(uuidString: ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"]!)!
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("StudioNativeWorkflowUIFixture", isDirectory: true).appendingPathComponent(session.uuidString, isDirectory: true)
                    identity = try StudioControllerLocalClientIdentity.loadOrCreate(at: folder.appendingPathComponent("synthetic-client-instance.json"))
                }
            } else if mode == .guardedConfirmation {
                let session = UUID(uuidString: ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"]!)!
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("StudioGuardedUIFixture", isDirectory: true).appendingPathComponent(session.uuidString, isDirectory: true)
                guardedPackage = try Self.makePackage(in: folder)
                identity = try StudioControllerLocalClientIdentity.loadOrCreate(at: folder.appendingPathComponent("synthetic-client-instance.json"))
            } else if mode != .configurationError {
                let intent = try StudioControllerPrintReviewIntent(controllerID: api.controllerID,
                    sessionID: api.sessionID, printerID: "synthetic-ui-printer",
                    artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400),
                    plateIndex: 1, projectRevision: 7)
                let review = mode == .historicalReview ? nil : try StudioControllerPrintReview(
                    fields: fixtureReviewFields(intent: intent, at: Date().addingTimeInterval(-3600)))
                api.initialReview = review
                var historicalAttempt: StudioControllerAttempt?
                if mode == .uncertainPrint, let review {
                    let request = try review.frozenPrintRequest(id: UUID(), intent: intent)
                    let date = Date().addingTimeInterval(-3600)
                    let job = StudioControllerJob(id: request.id, kind: .print, printer_id: request.printer_id,
                        state: .uncertain, artifact_id: request.artifact_id, parameters: request.parameters,
                        created_at: date, expires_at: date.addingTimeInterval(300), result: nil, error: nil,
                        print_review: request.print_review)
                    historicalAttempt = .init(configuration: configured, request: request, job: job)
                    api.originalAttempt = historicalAttempt
                }
                persistence.state = .init(configuration: configured, attempt: historicalAttempt,
                    printReview: .init(configuration: configured, intent: intent, review: review))
            }
        } catch { failure = "Offline UI fixture could not initialize." }
        fixtureConfiguration = configuration
        self.guardedPackage = guardedPackage
        let credentials = StudioControllerMemoryCredentials()
        if mode == .savedConnection || mode == .nativeWorkflow || mode == .taskControls || mode == .lampControls || mode == .motionControls || mode == .motionAdmission || mode.isPhase3, let configuration {
            try? credentials.save("synthetic-offline-ui-fixture", account: configuration.credentialAccount)
        }
        let automaticClient: ((StudioConnectionRoute, StudioControllerConfiguration, String) async throws -> (any StudioControllerAPI)?)?
        if mode.usesAwayRoute {
            automaticClient = { route, _, _ in
                guard route == .remote else { return nil }
                api.clientCreations += 1
                return api
            }
        } else {
            automaticClient = nil
        }
        store = StudioControllerStore(credentials: credentials,
            persistence: persistence, modelHistory: modelHistory, makeClient: { _, token in
                api.clientCreations += 1
                if mode == .connectionRetry {
                    guard token == "synthetic-retry-token" else { throw StudioControllerError.credentialsUnavailable }
                    api.matchedSyntheticTokens += 1
                }
                return api
            }, makeAutomaticClient: automaticClient, clientIdentity: identity,
            routeRace: mode.usesAwayRoute
                ? .init(remoteDelay: { _ in 0 }, localRouteLikely: { _ in false }, schedule: { _, work in work() })
                : nil)
        // This simulator-only fixture has no live Device or transfer work.
        // Production installs the composed whole-app fence in StudioView.
        store.automaticRouteChangeAllowed = { true }
        if mode == .savedConnection, StudioPrinterConnectionAction.restoresMacLinkInThisProcess, let configuration {
            // Match a just-committed pairing with no connection running yet.
            do {
                let saved = try store.prepareSetup(configuration, token: "synthetic-offline-ui-fixture")
                try saved.write(); saved.publish()
            } catch { failure = "The synthetic saved pairing could not be prepared." }
        }
        setupError = failure
    }
    func prepare() async {
        guard !ready, setupError == nil, let fixtureConfiguration else { return }
        if mode == .connectionRetry || mode == .savedConnection || mode == .lampControls || mode == .motionControls || mode == .motionAdmission || mode.isPhase3 { ready = true; return } // All connections are explicit UI taps.
        if mode == .guardedConfirmation || mode == .nativeWorkflow {
            // Use the injected real history read, not assumed scheduling or injected authority.
            let serialHash = StudioControllerConfiguration.sha256(Data("STUDIOTEST0001".utf8))
            api.modelHistoryWaits += 1
            var historyReady = modelHistory.state(for: serialHash) == .clear
            if !historyReady {
                for await _ in modelHistory.$revision.values {
                    guard !Task.isCancelled else { return }
                    switch modelHistory.state(for: serialHash) {
                    case .clear: historyReady = true
                    case .loading, .recording: continue
                    case .observedH3C, .unavailable:
                        setupError = "Synthetic model history did not permit preparation."; return
                    }
                    break
                }
            }
            guard !Task.isCancelled, historyReady else { return }
            api.modelHistoryReady += 1
        }
        await store.connect(configuration: fixtureConfiguration, token: "synthetic-offline-ui-fixture", remember: false)
        guard store.phase == .connected else { setupError = "Offline UI fixture could not initialize."; return }
        if mode == .guardedConfirmation, let guardedPackage {
            // The actual Store validates local bytes, saves preparation, and saves an immutable review.
            // Every API reply is synthetic, with no owner authorization or physical command capability.
            await store.prepareForPrinter(package: guardedPackage, plateIndex: 1, currentRevision: { 7 })
            guard store.canReviewPreparedPrint(package: guardedPackage, plateIndex: 1, currentRevision: 7) else {
                setupError = "Synthetic package preparation did not complete."; return
            }
            await store.reviewPreparedPrint(package: guardedPackage, plateIndex: 1, currentRevision: { 7 })
            guard store.canPrintPreparedPackage(guardedPackage, plateIndex: 1, currentRevision: 7) else {
                setupError = "Synthetic review could not enable the authorization check."; return
            }
        } else if mode == .retainedReviewRejected || mode == .retainedReviewUnavailable {
            // Exercise the real Store's public metadata GET path; no endpoint/client/command.
            await store.readPrintReview()
        }
        ready = true
    }
    private static func makePackage(in folder: URL) throws -> StudioPrintPackage {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Synthetic-Benchy.gcode.3mf")
        let bytes = Data("synthetic verified package".utf8)
        try bytes.write(to: file)
        let source = String(repeating: "a", count: 40)
        let receipt: [String: Any] = ["schema_version": 1, "structurally_verified": true,
            "physical_print_qualified": false, "revision": 7, "source_sha": source,
            "archive_sha256": StudioControllerConfiguration.sha256(bytes),
            "gcode_sha256": String(repeating: "b", count: 64), "path": file.path]
        return try StudioPrintPackage(path: file.path, receipt: receipt, expectedRevision: 7, sourceCommit: source)
    }
    private static func makeConfiguration() throws -> StudioControllerConfiguration {
        // Public synthetic certificate copied from StudioControllerTestFixture.
        // Its discarded private key and controller.test address confer no authority.
        let certificate = Data(base64Encoded: "MIIDBTCCAe2gAwIBAgIJAPYeWqrx3ZNVMA0GCSqGSIb3DQEBCwUAMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDAeFw0yNjEwMTMwODE5NDBaFw0yNjEwMjAwODE5NDBaMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAK8f44XgAqSm0cxNBBd4eSwh2mUY1w2xT34zYVLnuf4yk7gbpoHKHa4O8LcTtuUag9Nc7AKVEeIbea753SOss6dku/pEGSvKdc7rhBedRYtbz13a9EcI3GtZcB4Rg1h/0w4/+gT4c0bHxlOVNmsvxeG5O1G3tBiyUlHI1TqV87SMHDWkTekhJJ3YlZa7N+ynVp3wouzdAZWxY6+iFTREyj9RCbez9evYcE5qaY6MEwbG/uKh3BR2U1wmACQyQf1H9aAmiowEGvzAwxGf/+aziOrxZ0Uiv+QczrfN0fG/W+KFWhBJmabUcczt+GNqmaqUM4K6fko6uOFjgWEtPWuJax0CAwEAAaNOMEwwGgYDVR0RBBMwEYIPY29udHJvbGxlci50ZXN0MBMGA1UdJQQMMAoGCCsGAQUFBwMBMAsGA1UdDwQEAwIFoDAMBgNVHRMBAf8EAjAAMA0GCSqGSIb3DQEBCwUAA4IBAQB0QtSsAXX2qLGHair7NIBLkqKvU6/GZZmcs4y1nnlfIdc71blpZaoDGqVKjCXGJszU+oBnRSmX+LT9tNuw3VAKv7rlnaKkH7b9EWTit4gxeTS0S+UOCpWt8rUjjajUFMHNBTXJLBQjKt34YNrwhpjEQet54ibs48FzqWZmMNqpVz2ufEEHj/KIaPKcqyU814g0u7PSCo434R0Vdb1YnF3kXFeNVuSYIbXDoityqTfIrixfOFcNBv6ubMlKZD2JyPUskgL/TN2sOkcE6rccqDPNyawbdGmHwFw7spe/1cGn9tqaJgQxrx6Cl6YJaVnAPlLRvuEINQ0EGLrXQiUpc709")!
        let configuration = try StudioControllerConfiguration(address: "https://controller.test:8443",
            certificate: certificate, fingerprint: StudioControllerConfiguration.sha256(certificate))
        return configuration
    }

}

@MainActor private final class StudioControllerPresentationFixtureAPI: ObservableObject, StudioControllerAPI {
    var controllerID = UUID()
    var invitationBuild: StudioCompanionBuild?
    var pauseUntilIdle = false
    // Hold the route-change fence closed throughout the saved-pairing
    // reminder tests, like a host that is continuously answering status GETs.
    var hasActiveRequests: Bool {
        mode != .companionInvitation ||
            ["saved", "saved77"].contains(ProcessInfo.processInfo.environment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] ?? "")
    }
    let sessionID = UUID()
    private let replacementSessionID = UUID()
    var mode: StudioControllerPresentationFixtureMode = .configurationError
    var initialReview: StudioControllerPrintReview?
    var persistence: StudioControllerMemoryPersistence?
    var originalAttempt: StudioControllerAttempt?
    @Published var uncertainJobReads: [UUID] = []
    @Published var reviewReads = 0
    @Published var reviewCreates = 0
    @Published var clientCreations = 0
    @Published var healthReads = 0
    @Published var matchedSyntheticTokens = 0
    @Published var statusReads = 0
    @Published private(set) var motionAcknowledgments = 0
    private var motionAdmissionResolved = false
    @Published var delayedStatusReads = 0
    private var postReviewStatusReads = 0
    @Published var unsupportedCalls = 0
    @Published var modelHistoryWaits = 0
    @Published var modelHistoryReady = 0
    @Published var metadataUploads = 0
    @Published var preparationSubmits = 0
    @Published var authorizationChecks = 0
    @Published var physicalSubmits = 0
    @Published private(set) var hotendQueries = 0
    @Published var taskControlSubmits = 0
    @Published var preparationJobReads = 0
    // Lamp requests are in-memory protocol simulations. They never reach a
    // worker, network client or real printer, and confer no adapter qualification.
    @Published private(set) var lampSubmits = 0
    @Published private(set) var lampRequestIDs: [UUID] = []
    @Published private(set) var lampDesiredStates: [String] = []
    @Published private(set) var lampJobReads: [UUID] = []
    @Published private(set) var lampState = "off"
    @Published private(set) var lampRepliesLost = 0
    private var lampJobs: [UUID: StudioControllerJob] = [:]
    // This source advances independently of HTTP-style status reads. GET never
    // changes the report timestamp/revision/snapshot or creates qualification.
    @Published private(set) var motionReportPulses = 0
    @Published private(set) var motionSubmits = 0
    @Published private(set) var motionRequestIDs: [UUID] = []
    @Published private(set) var motionReviews: [[String: Any]] = []
    @Published private(set) var motionParameters: [[String: Any]] = []
    @Published private(set) var motionJobReads: [UUID] = []
    @Published private(set) var motionRepliesLost = 0
    private(set) var motionObservedAt = Date.distantPast
    private(set) var motionSnapshotID = UUID()
    private let motionProviderID = UUID(), motionAdapterSessionID = UUID()
    private var motionSnapshot: StudioControllerMotionStatus?
    private var motionPulseTask: Task<Void, Never>?
    private var motionJobs: [UUID: StudioControllerJob] = [:]
    private var motionIssued: [UUID: (reference: StudioControllerMotionReviewReference, observedAt: Date)] = [:]
    var motionIssuedSnapshotIDs: [String] { motionIssued.keys.map { $0.uuidString.lowercased() }.sorted() }
    deinit { motionPulseTask?.cancel() }
    func startSyntheticMotionPulse() {
        guard mode == .motionControls, motionPulseTask == nil else { return }
        publishSyntheticMotionReport()
        motionPulseTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.publishSyntheticMotionReport()
            }
        }
    }
    private func publishSyntheticMotionReport() {
        guard mode == .motionControls else { return }
        motionReportPulses += 1; motionObservedAt = Date(); motionSnapshotID = UUID()
        motionIssued = motionIssued.filter { motionObservedAt.timeIntervalSince($0.value.observedAt) <= 15 }
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fields: [String: Any] = ["schema_version": 1, "printer_id": "synthetic-ui-printer",
            "serial_sha256": StudioControllerConfiguration.sha256(Data("STUDIOTEST0001".utf8)),
            "adapter_session_id": motionAdapterSessionID.uuidString.lowercased(), "provider_id": motionProviderID.uuidString.lowercased(),
            "selection_generation": 1, "hardware_generation": 1, "revision": motionReportPulses,
            "snapshot_id": motionSnapshotID.uuidString.lowercased(), "observed_at": formatter.string(from: motionObservedAt),
            "home_flags": 7, "idle": true, "upgrading": false,
            "actions": Dictionary(uniqueKeysWithValues: StudioControllerMotionStatus.actionKeys.map { ($0, true) })]
        motionSnapshot = try? StudioControllerCoding.decoder().decode(StudioControllerMotionStatus.self,
            from: JSONSerialization.data(withJSONObject: fields))
    }

    private var preparedJobs: [UUID: StudioControllerJob] = [:]
    private var modelSubscriptions: [UUID: (id: UUID, subscribedAt: Date)] = [:]
    private var preparationReadyAt: Date?
    private var workflowFailure: String? {
        guard mode == .nativeWorkflow else { return nil }
        return ProcessInfo.processInfo.environment["STUDIO_UI_TEST_CONTROLLER_WORKFLOW_FAILURE"]
    }
    // Phase 3 uses the same camera and storage protocols as production, backed
    // entirely by this object. No URLSession, live transport or credentials.
    @Published private(set) var cameraStarts = 0
    @Published private(set) var cameraFrames = 0
    @Published private(set) var cameraReleases = 0
    @Published private(set) var cameraLeaseCount = 0
    @Published private(set) var cameraInvalidRequests = 0
    @Published private(set) var storageListRequests = 0
    @Published private(set) var storageMutationRequests = 0
    @Published private(set) var storageIdentityRejections = 0
    private var cameraLeases: [UUID: UInt64] = [:]
    private let storageEntryID = UUID()
    private var storageReceipts: [UUID: StudioRemoteStorageOperation] = [:]
    private var phase3SerialHash: String { StudioControllerConfiguration.sha256(Data("STUDIOTEST0001".utf8)) }

    private lazy var phase3JPEG: Data = {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 360), format: format).image { context in
            UIColor(white: 0.22, alpha: 1).setFill(); context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
            UIColor(white: 0.45, alpha: 1).setStroke()
            let grid = UIBezierPath()
            for x in stride(from: 40, through: 600, by: 40) { grid.move(to: CGPoint(x: CGFloat(x), y: 40)); grid.addLine(to: CGPoint(x: CGFloat(x), y: 320)) }
            for y in stride(from: 40, through: 320, by: 40) { grid.move(to: CGPoint(x: 40, y: CGFloat(y))); grid.addLine(to: CGPoint(x: 600, y: CGFloat(y))) }
            grid.lineWidth = 1; grid.stroke()
            let title = "SYNTHETIC CAMERA"
            title.draw(at: CGPoint(x: 148, y: 115), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 28), .foregroundColor: UIColor.white])
            "Offline UI fixture · no printer".draw(at: CGPoint(x: 172, y: 155),
                withAttributes: [.font: UIFont.systemFont(ofSize: 20), .foregroundColor: UIColor.white])
        }
        return image.jpegData(compressionQuality: 0.8)!
    }()

    func startH264Camera(controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioCameraSession {
        guard mode.hasH264Camera else { throw StudioCameraError.unavailable }
        return try await startCamera(controllerID: controllerID, sessionID: sessionID, printerID: printerID)
    }

    func heartbeatH264Camera(sessionID: UUID, nonce: UUID) async throws -> StudioH264Heartbeat {
        guard mode.hasH264Camera, cameraLeases[sessionID] != nil else { throw StudioCameraError.changedSource }
        return .init(sessionID: sessionID, printerID: "synthetic-ui-printer", nonce: nonce,
                     serverMonotonic: ProcessInfo.processInfo.systemUptime)
    }

    func streamH264Camera(sessionID: UUID, printerID: String,
                          receive: @escaping @MainActor @Sendable (StudioH264CameraRecord) throws -> Void) async throws {
        guard mode.hasH264Camera, printerID == "synthetic-ui-printer", cameraLeases[sessionID] != nil else {
            throw StudioCameraError.changedSource
        }
        let sps = SyntheticCameraPicture.sps, pps = SyntheticCameraPicture.pps
        let format = StudioH264CameraDecoder.formatID(sps: sps, pps: pps)
        try receive(.configuration(.init(id: format, sps: sps, pps: pps, width: 64, height: 48)))
        let rate = UInt32(StudioPhoneCameraMetrics.nominalFramesPerSecond)
        let interval = Duration.nanoseconds(1_000_000_000 / Int64(rate))
        let clock = ContinuousClock()
        var nextPicture = clock.now
        var timestamp: UInt32 = 0
        while !Task.isCancelled, let count = cameraLeases[sessionID] {
            try receive(.picture(.init(formatID: format, timestamp: timestamp, isIDR: true,
                                       nals: [SyntheticCameraPicture.idrs[Int(count % 2)]],
                                       receivedMonotonic: ProcessInfo.processInfo.systemUptime)))
            cameraLeases[sessionID] = count + 1
            cameraFrames += 1
            timestamp &+= 90_000 / rate
            nextPicture = max(nextPicture.advanced(by: interval), clock.now)
            try await clock.sleep(until: nextPicture)
        }
    }

    func stopH264Camera(sessionID: UUID) async throws { try await stopCamera(sessionID: sessionID) }

    /// A 64×48, 4:2:0 baseline H.264 picture with four bright colors. The
    /// twelve I_PCM macroblocks contain only generated samples.
    private enum SyntheticCameraPicture {
        static let sps = Data([0x67, 0x42, 0x00, 0x0a, 0xda, 0x11, 0xe4])
        static let pps = Data([0x68, 0xce, 0x38, 0x80])
        static let idrs = [picture(number: 0), picture(number: 1)]

        private static func picture(number: Int) -> Data {
            var bits: [Bool] = []
            func appendUE(_ value: Int) {
                let binary = Array(String(value + 1, radix: 2))
                bits += Array(repeating: false, count: binary.count - 1) + binary.map { $0 == "1" }
            }
            func bytes(_ bits: [Bool]) -> [UInt8] {
                stride(from: 0, to: bits.count, by: 8).map { start in
                    bits[start..<start + 8].reduce(UInt8(0)) { ($0 << 1) | ($1 ? 1 : 0) }
                }
            }
            appendUE(0) // first macroblock
            appendUE(2) // I slice
            appendUE(0) // PPS
            bits += Array(repeating: false, count: 4) // frame number
            appendUE(number) // IDR picture number
            bits += [false, false] // reference-picture marking
            appendUE(0) // slice QP delta
            var rbsp: [UInt8] = []
            for block in 0..<12 {
                appendUE(25) // I_PCM
                bits += Array(repeating: false, count: (8 - bits.count % 8) % 8)
                rbsp += bytes(bits)
                bits.removeAll(keepingCapacity: true)
                let upper = block < 4, left = block % 4 < 2
                rbsp += Array(repeating: upper ? 186 : 208, count: 256)
                rbsp += Array(repeating: left ? 154 : 50, count: 64)
                rbsp += Array(repeating: upper ? 65 : 128, count: 64)
            }
            rbsp.append(0x80)
            var payload = Data([0x65])
            var zeroCount = 0
            for byte in rbsp {
                if zeroCount >= 2, byte <= 3 { payload.append(3); zeroCount = 0 }
                payload.append(byte)
                zeroCount = byte == 0 ? zeroCount + 1 : 0
            }
            return payload
        }
    }

    private func phase3Status() -> StudioControllerStatus {
        if mode == .phase3CompanionOnly {
            return .init(api_version: 1, controller_id: controllerID, session_id: sessionID,
                         worker: .init(connected: false, heartbeat_age_seconds: nil), capabilities: [:], printer: nil)
        }
        let hash = mode == .phase3StorageMismatch ? String(repeating: "a", count: 64) : phase3SerialHash
        let storage = StudioRemoteStorageStatus(schema_version: 1, enabled: mode != .phase3StorageUnavailable,
            helper: mode == .phase3StorageUnavailable ? "unsupported" : "ready", printer_serial_sha256: hash,
            max_store_bytes: 31_457_280, max_download_bytes: 31_457_280, max_listing_entries: 256,
            blocking_operation_id: nil, active: nil)
        return .init(api_version: 1, controller_id: controllerID, session_id: sessionID,
            worker: .init(connected: true, heartbeat_age_seconds: 0),
            capabilities: ["refresh_status": true, "camera": mode.hasPhase3Camera,
                           "camera_h264_live": mode.hasH264Camera],
            printer: .init(id: "synthetic-ui-printer", name: "Synthetic UI printer", state: pauseUntilIdle ? "paused" : (mode.hasPhase3Camera ? "unknown" : "idle"),
                observed_at: Date(), cloud_connected: nil,
                identity: .init(schema_version: 1, serial_sha256: hash, source: "lan_authenticated_mqtt")),
            printer_storage: storage)
    }

    func startCamera(controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioCameraSession {
        guard mode.hasPhase3Camera, controllerID == self.controllerID, sessionID == self.sessionID,
              printerID == "synthetic-ui-printer", cameraLeases.isEmpty else {
            cameraInvalidRequests += 1; throw StudioCameraError.unavailable
        }
        let id = UUID(); cameraLeases[id] = 0; cameraStarts += 1; cameraLeaseCount = cameraLeases.count
        return .init(session_id: id, printer_id: printerID, state: "awaiting_frame")
    }
    func cameraFrame(sessionID: UUID) async throws -> StudioCameraFrame {
        guard mode.hasPhase3Camera, let sequence = cameraLeases[sessionID] else {
            cameraInvalidRequests += 1; throw StudioCameraError.changedSource
        }
        // The stalled mode delivers one real frame then cooperatively waits;
        // the production watchdog must retire it and release its exact lease.
        let holdFirstStill = mode == .phoneAwayCamera
            && ProcessInfo.processInfo.environment["STUDIO_UI_TEST_AWAY_CAMERA_HOLD_STILL"] == "1"
        let stall = holdFirstStill || (mode == .phase3CameraStalled && sequence > 0)
        try await Task.sleep(for: .milliseconds(stall ? 30_000 : 500))
        try Task.checkCancellation()
        guard cameraLeases[sessionID] == sequence else { throw StudioCameraError.changedSource }
        cameraLeases[sessionID] = sequence + 1; cameraFrames += 1
        return .init(sessionID: sessionID, printerID: "synthetic-ui-printer", sequence: sequence + 1,
            ageMilliseconds: 0, jpeg: phase3JPEG)
    }
    func stopCamera(sessionID: UUID) async throws {
        guard cameraLeases.removeValue(forKey: sessionID) != nil else {
            cameraInvalidRequests += 1; throw StudioCameraError.changedSource
        }
        cameraReleases += 1; cameraLeaseCount = cameraLeases.count
    }

    func submitStorageOperation(_ request: StudioRemoteStorageRequest) async throws -> StudioRemoteStorageOperation {
        guard mode.isPhase3 else { throw unsupported() }
        guard request.kind == .list else {
            storageMutationRequests += 1; throw StudioRemoteStorageError.unavailable
        }
        guard mode != .phase3StorageUnavailable, mode != .phase3StorageMismatch,
              request.identity.controllerID == controllerID, request.identity.sessionID == sessionID,
              request.identity.printerSHA256 == phase3SerialHash, request.directory == nil else {
            storageIdentityRejections += 1; throw StudioRemoteStorageError.unavailable
        }
        storageListRequests += 1
        let now = Date().timeIntervalSince1970
        let receipt = StudioRemoteStorageOperation(operation_id: request.id, controller_id: controllerID,
            session_id: sessionID, printer_serial_sha256: phase3SerialHash, kind: .list, state: .completed,
            error: nil, created_at: now, updated_at: now, acknowledged: false,
            result: .init(directory: [], entries: [.init(entry_id: storageEntryID, name: "Synthetic bracket.gcode.3mf",
                kind: "file", size: 1234, modified_ms: Int64(now * 1000))], mode: "MLSD", skipped_lines: 0, file: nil, deleted: nil))
        storageReceipts[request.id] = receipt
        return receipt
    }
    func storageOperation(id: UUID) async throws -> StudioRemoteStorageOperation {
        guard mode.isPhase3, let receipt = storageReceipts[id] else { throw StudioRemoteStorageError.unavailable }
        return receipt
    }

    private var taskState = "RUNNING"
    private var taskObservationID = UUID()
    private let taskAdapterSession = UUID()
    private var taskJobs: [UUID: StudioControllerTaskControlJob] = [:]
    private func taskObservation(at date: Date) throws -> StudioControllerTaskObservation {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try .init(fields: ["schema_version": .integer(1), "printer_id": .string("synthetic-ui-printer"),
            "serial_sha256": .string(StudioControllerConfiguration.sha256(Data("STUDIOTEST0001".utf8))),
            "adapter_session_id": .string(taskAdapterSession.uuidString.lowercased()), "job_id": .string("12345"),
            "task_id": .string("synthetic-task-A"), "filename": .string("bracket.gcode.3mf"),
            "observation_id": .string(taskObservationID.uuidString.lowercased()), "state": .string(taskState),
            "observed_at": .string(formatter.string(from: date))])
    }
    // Construct a validated receipt in the saved ledger, without submitting a control.
    func completedStop() throws -> StudioControllerTaskControlAttempt {
        let now = Date()
        let observation = try taskObservation(at: now)
        let request = try StudioControllerTaskControlRequest(fields: [
            "schema_version": .integer(1), "id": .string(UUID().uuidString.lowercased()),
            "controller_id": .string(controllerID.uuidString.lowercased()), "session_id": .string(sessionID.uuidString.lowercased()),
            "client_instance_id": .string(UUID().uuidString.lowercased()), "action": .string("stop"),
            "task": .object(observation.target), "stop_confirmed": .bool(true),
            "confirmed_at": .string(ISO8601DateFormatter().string(from: now.addingTimeInterval(-3)))])
        var result = observation.fields
        result["state"] = .string(request.action.resultState)
        let job = try StudioControllerTaskControlJob(fields: ["request": .object(request.fields), "state": .string("succeeded"),
            "input_started_at": .number(now.timeIntervalSince1970 - 2), "result": .object(result), "error": .null])
        return .init(request: request, job: job)
    }
    func submitTaskControl(_ request: StudioControllerTaskControlRequest) async throws -> StudioControllerTaskControlJob {
        guard mode == .taskControls else { throw unsupported() }
        if let old = taskJobs[request.id] { guard old.request == request else { throw unsupported() }; return old }
        taskControlSubmits += 1
        let started = Date(); try await Task.sleep(for: .milliseconds(30))
        taskState = request.action.resultState; taskObservationID = UUID()
        StudioDeviceUIFixture.applySyntheticTaskState(taskState)
        let observation = try taskObservation(at: Date())
        let job = try StudioControllerTaskControlJob(fields: ["request": .object(request.fields), "state": .string("succeeded"),
            "input_started_at": .number(started.timeIntervalSince1970), "result": .object(observation.fields), "error": .null])
        taskJobs[request.id] = job
        return job
    }
    var heldStop: StudioControllerTaskControlJob?
    var cameraCoverOpened = false
    func taskControl(id: UUID) async throws -> StudioControllerTaskControlJob {
        if let heldStop, id == heldStop.request.id {
            if cameraCoverOpened { return heldStop }
            return try .init(fields: ["request": .object(heldStop.request.fields), "state": .string("accepted"),
                "input_started_at": .null, "result": .null, "error": .null])
        }
        guard mode == .taskControls, let job = taskJobs[id] else { throw unsupported() }; return job
    }
    private var motionAdmissionReview: StudioControllerMotionReview {
        .init(job_id: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!, kind: .home,
            created_at: Date(timeIntervalSince1970: 1_792_173_727),
            printer_serial_sha256: StudioControllerConfiguration.sha256(Data("STUDIOTEST0001".utf8)),
            record_sha256: String(repeating: "b", count: 64), binding_sha256: String(repeating: "c", count: 64))
    }
    func acknowledgeMotion(_ confirmation: StudioControllerMotionAcknowledgment) async throws -> StudioControllerMotionAcknowledgmentResponse {
        motionAcknowledgments += 1
        guard mode == .motionAdmission, confirmation.context.controllerID == controllerID,
              confirmation.context.sessionID == sessionID, confirmation.context.review == motionAdmissionReview else { throw unsupported() }
        motionAdmissionResolved = true
        return .init(resolution: .init(schema_version: 1, acknowledgment_id: confirmation.acknowledgment_id,
            job_id: motionAdmissionReview.job_id, kind: motionAdmissionReview.kind,
            printer_serial_sha256: confirmation.printer_serial_sha256, record_sha256: confirmation.record_sha256,
            binding_sha256: confirmation.binding_sha256, resolved_at: Date()))
    }
    func health() async throws -> StudioControllerHealth {
        healthReads += 1
        if mode == .connectionRetry, healthReads == 1 {
            // Keep Connecting visible for the UI assertion; only this offline fake waits.
            try await Task.sleep(for: .seconds(6))
            throw URLError(.networkConnectionLost)
        }
        return .init(api_version: 1, controller_id: controllerID, ok: true, companion_build: invitationBuild)
    }
    func status() async throws -> StudioControllerStatus {
        statusReads += 1
        if mode == .awayHotends {
            let report = StudioControllerStatus(api_version: 1, controller_id: controllerID, session_id: sessionID,
                worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: ["refresh_status": true],
                printer: .init(id: "synthetic-ui-printer", name: "Synthetic H2C", state: "idle", observed_at: Date(), cloud_connected: nil,
                    identity: .init(schema_version: 1, serial_sha256: phase3SerialHash, source: "lan_authenticated_mqtt")),
                lan_print: .init(enabled: true, helper: "ready", blocking_job_id: nil, blocking_state: nil, active: nil,
                    printer_serial_sha256: phase3SerialHash, feed_review: 1,
                    h2c_product_review: StudioDeviceUIFixture.productOnlyH2C ? 1 : nil,
                    h2c_tool_review: StudioDeviceUIFixture.productOnlyH2C ? 1 : nil))
            // Preparation and the first manual refresh return product only.
            // Polls alone never supply the code. The next explicit refresh does.
            return attachingModelObservation(report, session: sessionID,
                printerType: !StudioDeviceUIFixture.productOnlyH2C && StudioDeviceUIFixture.awayHotendEvidence.reads >= 3
                    ? "O1C2" : nil, product: "Bambu Lab H2C")
        }
        if mode.isPhase3 {
            var report = phase3Status()
            report.companion_build = invitationBuild
            return report
        }
        if mode == .motionAdmission {
            let review = motionAdmissionReview
            return .init(api_version: 1, controller_id: controllerID, session_id: sessionID,
                worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: [:],
                printer: .init(id: "synthetic-ui-printer", name: "Synthetic UI printer", state: "idle", observed_at: Date(), cloud_connected: nil,
                    identity: .init(schema_version: 1, serial_sha256: review.printer_serial_sha256, source: "lan_authenticated_mqtt")),
                lan_print: .init(enabled: true, helper: "ready", blocking_job_id: nil, blocking_state: nil, active: nil,
                    printer_serial_sha256: review.printer_serial_sha256,
                    admission_blocker: motionAdmissionResolved ? nil : .init(code: "printer_action_unresolved", motion_review: review)))
        }
        if mode == .motionControls {
            guard let motionSnapshot else { throw unsupported() }
            let reference = StudioControllerMotionReviewReference(providerID: motionProviderID, adapterSessionID: motionAdapterSessionID,
                selectionGeneration: 1, hardwareGeneration: 1, snapshotID: motionSnapshotID)
            if motionIssued[motionSnapshotID] == nil { motionIssued[motionSnapshotID] = (reference, motionObservedAt) }
            let report = StudioControllerStatus(api_version: 1, controller_id: controllerID, session_id: sessionID,
                worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: ["jog": true, "home": true],
                printer: .init(id: "synthetic-ui-printer", name: "Synthetic UI printer", state: "idle",
                    observed_at: motionObservedAt, cloud_connected: true,
                    identity: .init(schema_version: 1, serial_sha256: StudioControllerConfiguration.sha256(Data("STUDIOTEST0001".utf8)),
                                    source: "connect_selected_device_ui")), motion_control: motionSnapshot)
            return attachingModelObservation(report, session: sessionID)
        }
        if mode == .lampControls {
            let observed = Date()
            return .init(api_version: 1, controller_id: controllerID, session_id: sessionID,
                worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: ["set_chamber_light": true],
                printer: .init(id: "synthetic-ui-printer", name: "Synthetic UI printer", state: "unknown",
                    observed_at: observed, cloud_connected: nil,
                    identity: .init(schema_version: 1, serial_sha256: StudioControllerConfiguration.sha256(Data("STUDIOTEST0001".utf8)),
                                    source: "connect_selected_device_ui")),
                chamber_light: .init(schema_version: 1, printer_id: "synthetic-ui-printer", state: lampState,
                    observed_at: observed, process_id: 123, window_id: 456,
                    selected_printer_label_verified: true, online_verified: true, name: "Synthetic UI printer"))
        }
        if reviewCreates > 0 { postReviewStatusReads += 1 }
        if workflowFailure == "slow-status-after-review", postReviewStatusReads >= 2, delayedStatusReads == 0 {
            delayedStatusReads += 1
            try await Task.sleep(for: .seconds(8))
        }
        if mode == .guardedConfirmation || mode == .savedConnection || mode == .nativeWorkflow || mode == .taskControls || mode == .uncertainPrint {
            let observedSession = workflowFailure == "changed-session-after-review" && postReviewStatusReads >= 2 ? replacementSessionID : sessionID
            var report = StudioControllerStatus(api_version: 1, controller_id: controllerID, session_id: observedSession,
                worker: .init(connected: !(workflowFailure == "replacement-review-preflight" && preparationSubmits >= 2), heartbeat_age_seconds: 0),
                capabilities: mode == .guardedConfirmation || mode == .nativeWorkflow
                    ? ["prepare_print": true, "supervised_dispatch_authorize": true, "print": false]
                    : mode == .uncertainPrint ? [:] : ["refresh_status": true],
                printer: workflowFailure == "missing-printer-after-review" && reviewCreates > 0 ? nil : .init(id: "synthetic-ui-printer", name: "Synthetic UI printer", state: "unknown",
                    observed_at: Date(), cloud_connected: nil,
                    identity: .init(schema_version: 1, serial_sha256: StudioControllerConfiguration.sha256(Data("STUDIOTEST0001".utf8)), source: "connect_selected_device_ui")),
                task_control: mode == .taskControls ? taskSnapshot() : nil)
            // Offline preparation follows the same identified-model gate as the
            // real Store. Supply a synthetic, session-bound H2C observation;
            // physical capabilities and owner authorization stay absent.
            // Resume and movement through the Mac pass the same gate
            // (StudioControllerStore.modelIdentityChangeBlock), so their
            // fixtures carry the observation too, as a current companion does.
            if [.guardedConfirmation, .nativeWorkflow, .taskControls].contains(mode) {
                report = attachingModelObservation(report, session: observedSession)
            }
            return report
        }
        return .init(api_version: 1, controller_id: controllerID, session_id: sessionID,
            worker: .init(connected: false, heartbeat_age_seconds: nil), capabilities: [:], printer: nil)
    }
    /// A synthetic, session-bound H2C observation, as a current companion
    /// reports once it has identified the printer. Resume, movement, storage
    /// and printing through the Mac all pass the same identified-model gate
    /// (StudioControllerStore.modelIdentityChangeBlock).
    private func attachingModelObservation(_ report: StudioControllerStatus, session: UUID,
                                           printerType: String? = "O1C2", product: String = "H2C") -> StudioControllerStatus {
        guard let identity = report.printer?.identity else { return report }
        var report = report
        let observedAt = Date()
        let subscription = modelSubscriptions[session] ?? (id: UUID(), subscribedAt: observedAt)
        modelSubscriptions[session] = subscription
        report.printer_model_subscription = .init(session_id: subscription.id,
            printer_serial_sha256: identity.serial_sha256,
            subscribed_at: subscription.subscribedAt, unqualified_observed: false)
        report.printer_model_evidence = .init(session_id: subscription.id,
            printer_serial_sha256: identity.serial_sha256,
            printer_type: printerType, product_name: product, observed_at: observedAt)
        return report
    }
    func lanNozzleMapping(requestID: UUID, body: [String: Any]) async throws -> StudioLanNozzleMapping {
        guard mode == .awayHotends else { throw StudioControllerError.incompatibleAPI }
        hotendQueries += 1
        guard StudioDeviceUIFixture.productOnlyH2C || StudioDeviceUIFixture.awayHotendEvidence.reads >= 3,
              let mapping = body["ams_mapping"] as? [Int], mapping.indices.contains(1), mapping[1] == 3,
              let filaments = body["fila_info"] as? [[String: Any]], filaments.count == 1,
              filaments.first?["direction"] as? Int == 2 else { throw unsupported() }
        if !StudioDeviceUIFixture.productOnlyH2C, hotendQueries == 1 {
            throw StudioLanPrintFailure.serverError(status: 504, code: "mapping_timeout")
        }
        return .init(request_id: requestID, reply: ["result": .string("success"), "version": .integer(0),
                                                  "errno": .integer(0), "mapping": .array([.integer(0)])])
    }
    func submitLanPrint(_ submission: StudioLanPrintSubmission) async throws -> StudioLanPrintReceipt {
        if mode == .awayHotends { physicalSubmits += 1 }
        throw StudioControllerError.incompatibleAPI
    }
    private func taskSnapshot() -> StudioControllerTaskControlSnapshot? {
        taskObservationID = UUID()
        let body: [String: StudioControllerValue] = ["schema_version": .integer(1), "task": .object(try! taskObservation(at: Date()).fields),
            "capabilities": .object(["pause": .bool(taskState == "RUNNING"), "resume": .bool(taskState == "PAUSE"),
                                     "stop": .bool(["PREPARE", "RUNNING", "PAUSE"].contains(taskState))])]
        return try? StudioControllerCoding.decoder().decode(StudioControllerTaskControlSnapshot.self, from: StudioControllerCoding.encoder().encode(body))
    }
    private func unsupported() -> StudioControllerError {
        unsupportedCalls += 1
        return .incompatibleAPI
    }
    func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact {
        guard mode == .guardedConfirmation || mode == .nativeWorkflow else { throw unsupported() }
        metadataUploads += 1
        return .init(artifact_id: id, sha256: sha256, byte_count: byteCount)
    }
    func submit(_ request: StudioControllerRequest) async throws -> StudioControllerJob {
        if mode == .lampControls { return try submitSyntheticLamp(request) }
        if mode == .motionControls { return try submitSyntheticMotion(request) }
        guard mode == .guardedConfirmation || mode == .nativeWorkflow, request.kind == .preparePrint else {
            physicalSubmits += 1
            throw unsupported() // Hard denial: no physical command can be submitted by this fixture.
        }
        preparationSubmits += 1
        let details: [String: StudioControllerValue] = ["artifact_id": .string(request.artifact_id!.uuidString),
            "artifact_sha256": request.parameters["artifact_sha256"]!, "artifact_byte_count": request.parameters["artifact_byte_count"]!,
            "requested_plate_index": request.parameters["plate_index"]!, "stage_request_id": .string(request.id.uuidString),
            "printer_id": .string(request.printer_id), "send_performed": .bool(false), "review_presented": .bool(false)]
        let job = StudioControllerJob(id: request.id, kind: request.kind, printer_id: request.printer_id, state: .succeeded,
            artifact_id: request.artifact_id, parameters: request.parameters, created_at: Date(), expires_at: Date().addingTimeInterval(300),
            result: .object(["evidence": .string("package_opened"), "details": .object(details)]), error: nil,
            print_review: request.print_review, mode: request.mode, dispatch_authorization: request.dispatch_authorization)
        preparedJobs[request.id] = job
        if workflowFailure == "delayed-preparation" {
            preparationReadyAt = Date().addingTimeInterval(12)
            return pendingPreparation(job)
        }
        return job
    }
    private func submitSyntheticMotion(_ request: StudioControllerRequest) throws -> StudioControllerJob {
        guard [.home, .jog].contains(request.kind), request.controller_id == controllerID, request.session_id == sessionID,
              request.printer_id == "synthetic-ui-printer", request.artifact_id == nil, request.print_review == nil,
              request.mode == nil, request.dispatch_authorization == nil, let review = request.motion_review,
              let issued = motionIssued[review.snapshot_id], issued.reference == review,
              (0...15).contains(Date().timeIntervalSince(issued.observedAt)) else { throw unsupported() }
        if request.kind == .jog {
            guard Set(request.parameters.keys) == ["axis", "distance_mm"],
                  case .string(let axis)? = request.parameters["axis"], ["x", "y", "z"].contains(axis),
                  case .integer(let distance)? = request.parameters["distance_mm"], [-10, -1, 1, 10].contains(distance) else { throw unsupported() }
        } else {
            guard request.parameters == ["axes": .array([.string("x"), .string("y"), .string("z")])] else { throw unsupported() }
        }
        // Count every POST, including duplicate IDs; tests must detect replay.
        motionSubmits += 1; motionRequestIDs.append(request.id)
        motionReviews.append(try JSONSerialization.jsonObject(with: StudioControllerCoding.encoder().encode(review)) as! [String: Any])
        motionParameters.append(try JSONSerialization.jsonObject(with: StudioControllerCoding.encoder().encode(request.parameters)) as! [String: Any])
        if let old = motionJobs[request.id] { return old }
        let date = Date()
        let job = StudioControllerJob(id: request.id, kind: request.kind, printer_id: request.printer_id, state: .uncertain,
            artifact_id: nil, parameters: request.parameters, created_at: date, expires_at: date.addingTimeInterval(300),
            result: nil, error: .object(["code": .string("motion_physical_outcome_unobserved")]))
        motionJobs[request.id] = job
        motionRepliesLost += 1
        throw URLError(.networkConnectionLost) // Durable in-memory UUID result, recoverable only by GET.
    }
    private func submitSyntheticLamp(_ request: StudioControllerRequest) throws -> StudioControllerJob {
        guard request.kind == .setChamberLight, request.controller_id == controllerID, request.session_id == sessionID,
              request.printer_id == "synthetic-ui-printer", Set(request.parameters.keys) == ["on"],
              case .bool(let on)? = request.parameters["on"], request.artifact_id == nil,
              request.print_review == nil, request.mode == nil, request.dispatch_authorization == nil else { throw unsupported() }
        // Count every valid POST call, even a duplicate UUID, so replay cannot
        // accidentally satisfy an exactly-once UI assertion.
        lampSubmits += 1; lampRequestIDs.append(request.id)
        let desired = on ? "on" : "off"
        lampDesiredStates.append(desired)
        if let old = lampJobs[request.id] {
            guard old.hasValidLampOutcome(for: request) else { throw unsupported() }
            return old
        }
        let initial = lampState, observed = Date()
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let details: [String: StudioControllerValue] = ["schema_version": .integer(1), "job_id": .string(request.id.uuidString),
            "printer_id": .string(request.printer_id), "desired_state": .string(desired), "initial_state": .string(initial),
            "state": .string(desired), "observed_at": .string(formatter.string(from: observed)),
            "process_id": .integer(123), "window_id": .integer(456), "input_attempted": .bool(initial != desired),
            "outcome": .string(initial == desired ? "already_desired" : "state_observed"),
            "selected_printer_label_verified": .bool(true), "online_verified": .bool(true)]
        let job = StudioControllerJob(id: request.id, kind: request.kind, printer_id: request.printer_id, state: .succeeded,
            artifact_id: nil, parameters: request.parameters, created_at: observed, expires_at: observed.addingTimeInterval(300),
            result: .object(["evidence": .string("chamber_light_observed"), "details": .object(details)]), error: nil)
        guard job.hasValidLampOutcome(for: request) else { throw unsupported() }
        lampState = desired; lampJobs[request.id] = job
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_LAMP_LOST_REPLY"] == "1", lampSubmits == 1 {
            lampRepliesLost += 1
            throw URLError(.networkConnectionLost) // Result remains recoverable by this exact UUID only.
        }
        return job
    }
    func printReviewContract() async throws -> StudioControllerPrintReviewContract {
        guard mode == .guardedConfirmation || mode == .nativeWorkflow else { throw unsupported() }
        return .init(schema_version: 1, review_supported: true, dispatch_qualified: false, acceptance_qualified: false)
    }
    func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview {
        reviewCreates += 1
        guard mode == .guardedConfirmation || mode == .nativeWorkflow else { throw unsupported() }
        if workflowFailure == "lost-review" { throw URLError(.networkConnectionLost) }
        let date = Date()
        var fields = fixtureReviewFields(intent: intent, at: date, guardedChoices: true,
            printerSerial: mode == .nativeWorkflow ? "STUDIOTEST0001" : "synthetic-serial")
        if workflowFailure == "expiring-review" {
            let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            fields["expires_at"] = .string(formatter.string(from: date.addingTimeInterval(18)))
        }
        let review = try StudioControllerPrintReview(fields: fields)
        initialReview = review
        return review
    }
    func authorizePrint(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReview,
                        clientInstanceID: UUID) async throws -> StudioControllerPrintAuthorization {
        guard mode == .guardedConfirmation || mode == .nativeWorkflow, approved == initialReview, approved.matches(intent) else { throw unsupported() }
        authorizationChecks += 1
        if workflowFailure == "lost-authorization" { throw URLError(.networkConnectionLost) }
        return try .init(review: approved, dispatchAuthorization: nil,
            authorizationBlocker: "owner_supervised_readiness_unavailable")
    }
    func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference,
        clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh { throw unsupported() }
    func printReview(id: UUID) async throws -> StudioControllerPrintReview {
        reviewReads += 1
        guard initialReview?.reviewID == id else { throw unsupported() }
        switch mode {
        case .retainedReviewRejected: throw StudioControllerError.notFound
        case .retainedReviewUnavailable: throw URLError(.networkConnectionLost)
        default: throw unsupported()
        }
    }
    func job(id: UUID) async throws -> StudioControllerJob {
        if mode == .motionControls {
            guard let job = motionJobs[id] else { throw unsupported() }
            motionJobReads.append(id); return job
        }
        if mode == .lampControls {
            guard let job = lampJobs[id] else { throw unsupported() }
            lampJobReads.append(id)
            return job
        }
        if mode == .uncertainPrint, id == originalAttempt?.request.id, let job = originalAttempt?.job {
            uncertainJobReads.append(id)
            return job // Same historical result; no fabricated execution or dispatch proof.
        }
        guard workflowFailure == "delayed-preparation", let job = preparedJobs[id] else { throw unsupported() }
        preparationJobReads += 1
        return Date() < (preparationReadyAt ?? .distantPast) ? pendingPreparation(job) : job
    }
    private func pendingPreparation(_ job: StudioControllerJob) -> StudioControllerJob {
        .init(id: job.id, kind: job.kind, printer_id: job.printer_id, state: .accepted,
              artifact_id: job.artifact_id, parameters: job.parameters, created_at: job.created_at, expires_at: job.expires_at,
              result: nil, error: nil, print_review: job.print_review, mode: job.mode, dispatch_authorization: job.dispatch_authorization)
    }
    func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob { throw unsupported() }
    func invalidate() {}
}

@MainActor struct StudioControllerPresentationFixturePanel: View {
    let package: StudioPrintPackage?
    let currentRevision: @MainActor () -> UInt64
    let preparePackage: @MainActor () async -> StudioPrintPackage?
    var packageReadinessIssue: @MainActor () -> String? = { "Open a model in Prepare before reviewing a plate." }
    var changeProjectSetup: (@MainActor () -> Void)? = nil
    var printPlateIntent: UUID? = nil
    var claimPrintPlateIntent: @MainActor (UUID) -> Bool = { _ in false }
    @StateObject private var fixture = StudioControllerPresentationFixture()

    static var isRequested: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil
            && environment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"].flatMap(StudioControllerPresentationFixtureMode.init(rawValue:)) != nil
            && !(["saved-connection-one-button", "native-package-workflow-no-owner", "task-controls-offline", "lamp-controls-offline", "motion-controls-offline", "motion-admission-blocked"] + StudioControllerPresentationFixtureMode.phase3WholeAppNames).contains(environment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] ?? "")
            && environment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] != "1"
            && environment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] != "1"
    }
    var body: some View {
        VStack(spacing: 0) {
            StudioControllerPresentationFixtureBanner(api: fixture.api, store: fixture.store)
            if fixture.ready {
                StudioControllerPanel(store: fixture.store, package: fixture.guardedPackage ?? package,
                    currentRevision: fixture.guardedPackage != nil ? { 7 } : currentRevision,
                    preparePackage: fixture.guardedPackage != nil ? { fixture.guardedPackage } : preparePackage,
                    packageReadinessIssue: fixture.guardedPackage != nil ? { nil } : packageReadinessIssue,
                    changeProjectSetup: changeProjectSetup,
                    printPlateIntent: printPlateIntent, claimPrintPlateIntent: claimPrintPlateIntent)
            } else if let error = fixture.setupError {
                Text(error).foregroundStyle(.red)
            } else { ProgressView("Loading offline UI fixture…") }
        }
        .task { await fixture.prepare() }
    }
}
/// Whole-app scope is necessary to exercise the actual Device connection
/// action. It is simulator-only, explicit-test-session-only and synthetic.
@MainActor enum StudioSavedConnectionUITestFixture {
    private static var active: StudioControllerPresentationFixture?
    static func uses(_ store: StudioControllerStore) -> Bool { active?.store === store }
    static func storeIfRequested(modelHistory: StudioModelRestrictionHistory) -> StudioControllerStore? {
        let environment = ProcessInfo.processInfo.environment
        guard environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil,
              (["saved-connection-one-button", "native-package-workflow-no-owner", "task-controls-offline", "lamp-controls-offline", "motion-controls-offline", "motion-admission-blocked"] + StudioControllerPresentationFixtureMode.phase3WholeAppNames).contains(environment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] ?? ""),
              environment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] != "1", environment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] != "1"
        else { return nil }
        let fixture = StudioControllerPresentationFixture(modelHistory: modelHistory)
        active = fixture
        return fixture.setupError == nil ? fixture.store : nil
    }
    /// Compact evidence for the Device overlay, so reading counters does not
    /// open another workspace or interfere with the camera's lifecycle.
    @ViewBuilder static var phase3Diagnostics: some View {
        if let active, active.api.mode.isPhase3 {
            StudioPhase3FixtureDiagnostics(api: active.api, store: active.store)
        }
    }
    @ViewBuilder static var diagnostics: some View {
        if let active { StudioControllerPresentationFixtureBanner(api: active.api, store: active.store) }
    }
}
@MainActor private struct StudioPhase3FixtureDiagnostics: View {
    @ObservedObject var api: StudioControllerPresentationFixtureAPI
    @ObservedObject var store: StudioControllerStore
    var body: some View {
        Text("Synthetic Phase 3 · no network or hardware")
            .font(.system(size: 10)).foregroundStyle(.secondary).padding(4)
            .accessibilityIdentifier("controller.presentationFixture")
            .accessibilityValue(StudioControllerPresentationFixtureBanner(api: api, store: store).receipt)
            .allowsHitTesting(false)
            .task(id: store.status?.printer?.state) {
                // Exercise the same foreground session from pause through a
                // new idle report. Only the synthetic API can enter this path.
                guard api.pauseUntilIdle, store.status?.printer?.state == "paused" else { return }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                api.pauseUntilIdle = false
                await store.refresh()
            }
            .task {
                // The root receipt appears before Watch Live. The camera
                // cover mounts its own receipt with the same playing lease.
                guard api.heldStop != nil, store.camera.phase == .live, !api.cameraCoverOpened else { return }
                api.cameraCoverOpened = true
                await store.checkTaskControl()
            }
    }
}
@MainActor private struct StudioControllerPresentationFixtureBanner: View {
    @ObservedObject var api: StudioControllerPresentationFixtureAPI
    @ObservedObject var store: StudioControllerStore
    var body: some View {
        Text(api.mode == .motionControls ? "Offline UI fixture · Synthetic motion reports · No controller or printer connection"
            : api.mode == .lampControls ? "Offline UI fixture · Synthetic lamp state · No controller or printer connection"
            : api.mode == .configurationError || api.mode == .connectionRetry ? "Offline UI fixture · No controller or printer connection"
            : "Offline UI fixture · Synthetic review for synthetic-ui-printer · No controller or printer connection")
            .font(.footnote).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 8)
            .background(Color(.secondarySystemBackground))
            .accessibilityIdentifier("controller.presentationFixture")
            .accessibilityValue(receipt)
    }
    private func reviewBodySHA256(_ review: StudioControllerPrintReview?) -> String {
        guard let review, let data = try? StudioControllerCoding.encoder().encode(review) else { return "none" }
        return StudioControllerConfiguration.sha256(data)
    }
    var receipt: String {
        var fields: [String: Any] = ["schema_version": 1, "fixture": api.mode.rawValue,
            "store_connected": store.phase == .connected, "client_creations": api.clientCreations,
            "health_reads": api.healthReads, "status_reads": api.statusReads,
            "model_history_waits": api.modelHistoryWaits, "model_history_ready": api.modelHistoryReady,
            "motion_review_acknowledgments": api.motionAcknowledgments,
            "delayed_status_reads": api.delayedStatusReads,
            "matched_synthetic_tokens": api.matchedSyntheticTokens, "saved_token_available": store.savedTokenAvailable,
            "unsupported_calls": api.unsupportedCalls, "network_client_created": false,
            "camera_starts": api.cameraStarts, "camera_frames": api.cameraFrames,
            "camera_releases": api.cameraReleases, "camera_active_leases": api.cameraLeaseCount,
            "camera_invalid_requests": api.cameraInvalidRequests,
            "storage_list_requests": api.storageListRequests, "storage_mutation_requests": api.storageMutationRequests,
            "storage_identity_rejections": api.storageIdentityRejections,

            "metadata_review_reads": api.reviewReads, "metadata_review_creates": api.reviewCreates,
            "metadata_uploads": api.metadataUploads, "preparation_submits": api.preparationSubmits,
            "preparation_job_reads": api.preparationJobReads,
            "uncertain_job_reads": api.uncertainJobReads.map { $0.uuidString },
            "original_request_id": api.originalAttempt?.request.id.uuidString ?? "none",
            "attempt_unchanged": api.originalAttempt != nil && store.attempt == api.originalAttempt,
            "persisted_attempt_unchanged": api.originalAttempt != nil && api.persistence?.state.attempt == api.originalAttempt,
            "preparation_job_state": store.lastJob?.kind == .preparePrint ? store.lastJob!.state.rawValue : "none",
            "authorization_checks": api.authorizationChecks, "physical_submits": api.physicalSubmits, "synthetic_task_controls": api.taskControlSubmits,
            "synthetic_lamp_posts": api.lampSubmits, "synthetic_lamp_request_ids": api.lampRequestIDs.map { $0.uuidString },
            "synthetic_lamp_desired_states": api.lampDesiredStates, "synthetic_lamp_job_reads": api.lampJobReads.map { $0.uuidString },
            "synthetic_lamp_state": api.lampState, "synthetic_lamp_lost_replies": api.lampRepliesLost,
            "synthetic_motion_report_pulses": api.motionReportPulses, "synthetic_motion_posts": api.motionSubmits,
            "synthetic_motion_request_ids": api.motionRequestIDs.map { $0.uuidString },
            "synthetic_motion_reviews": api.motionReviews, "synthetic_motion_parameters": api.motionParameters,
            "synthetic_motion_job_reads": api.motionJobReads.map { $0.uuidString }, "synthetic_motion_lost_replies": api.motionRepliesLost,
            "synthetic_motion_issued_snapshot_ids": api.motionIssuedSnapshotIDs,
            "synthetic_motion_snapshot_id": api.motionSnapshotID.uuidString.lowercased(),
            "synthetic_motion_observed_at": api.motionObservedAt.timeIntervalSince1970,
            "motion_pending_request_id": store.attempt.map { [.jog, .home].contains($0.request.kind) ? $0.request.id.uuidString : "none" } ?? "none",
            "motion_last_job_id": store.lastJob.map { [.jog, .home].contains($0.kind) ? $0.id.uuidString : "none" } ?? "none",
            "motion_last_job_state": store.lastJob.map { [.jog, .home].contains($0.kind) ? $0.state.rawValue : "none" } ?? "none",

            "lamp_pending_request_id": store.attempt?.request.kind == .setChamberLight ? store.attempt!.request.id.uuidString : "none",
            "lamp_last_job_id": store.lastJob?.kind == .setChamberLight ? store.lastJob!.id.uuidString : "none",
            "lamp_last_job_state": store.lastJob?.kind == .setChamberLight ? store.lastJob!.state.rawValue : "none",
            "owner_authorization_provided": false,
            "connection_phase": String(describing:store.phase), "busy":store.isBusy,
            "status_fresh":store.statusIsFresh,"can_prepare":store.canSend(.preparePrint),
            "message":store.message ?? "none",
            "print_state": store.printState.map { String(describing: $0) } ?? "none",
            "review_state": store.printReviewState.map { String(describing: $0) } ?? "none",
            "review_body_unchanged": store.printReview?.review == api.initialReview,
            "review_body_sha256": reviewBodySHA256(store.printReview?.review),
            "original_review_body_sha256": reviewBodySHA256(api.initialReview),
            "physical_capability_count": StudioControllerCommand.allCases.filter { $0 != .preparePrint && store.status?.capabilities[$0.rawValue] == true }.count,
            "reported_printer_exists": store.status?.printer != nil,
            "credentials": "memory-only", "persistence": "memory-only"]
        if api.mode == .companionInvitation {
            fields["reminder_state"] = store.status?.printer?.state
            fields["reminder_host"] = store.status?.controller_id.uuidString
        }
        if let stop = api.heldStop {
            fields["camera_stop_reconciled"] = store.taskControlAttempt?.job == stop
        }
        if api.mode == .awayHotends {
            fields["hotend_queries"] = api.hotendQueries
            let evidence = StudioDeviceUIFixture.awayHotendEvidence
            fields["inventory_reads"] = evidence.reads
            fields["direct_commands"] = evidence.commands
        }
        let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

// Validated synthetic DTO shape adapted from the existing Store unit fixture.
private func fixtureReviewFields(intent: StudioControllerPrintReviewIntent, at date: Date, guardedChoices: Bool = false,
                                 printerSerial: String = "synthetic-serial") -> [String: StudioControllerValue] {
    typealias V = StudioControllerValue
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func uuid() -> V { .string(UUID().uuidString.lowercased()) }
    return ["schema_version": .integer(1), "review_id": uuid(), "review_sha256": .string(String(repeating: "a", count: 64)),
            "controller_id": .string(intent.controller_id.uuidString.lowercased()), "session_id": .string(intent.session_id.uuidString.lowercased()),
            "paired_client_id": .null, "created_at": .string(f.string(from: date)), "expires_at": .string(f.string(from: date.addingTimeInterval(guardedChoices ? 120 : 15))),
            "adapter": .object(["id": .string("synthetic-adapter"), "version": .string("test-1"), "session_generation": uuid()]),
            "target": .object(["printer_id": .string(intent.printer_id), "serial": .string(printerSerial), "model": .string("H2C"), "firmware": .string("synthetic"), "selection_generation": uuid(), "hardware_generation": uuid()]),
            "artifact": .object(["artifact_id": .string(intent.artifact_id.uuidString.lowercased()), "sha256": intent.parameters["artifact_sha256"]!, "byte_count": intent.parameters["artifact_byte_count"]!, "plate_index": intent.parameters["plate_index"]!, "project_revision": intent.parameters["project_revision"]!]),
            "mapping": .array([.object(["filament_index": .integer(0), "project_filament_group": .integer(1), "ams_id": guardedChoices ? .string("AMS-A") : .null, "slot_id": guardedChoices ? .string("A1") : .null, "material_type": .string("PLA"), "slot_generation": guardedChoices ? uuid() : .null, "nozzle_side": .string("right"), "hotend_identifier": .string("R"), "rack_id": .null, "nozzle_diameter_um": .integer(400), "nozzle_type": .string("Standard"), "nozzle_generation": uuid()])]),
            "options": .object(["plate_surface": .string(guardedChoices ? "Textured PEI Plate" : "Textured PEI"), "bed_leveling": .string("auto"), "flow_calibration": .string(guardedChoices ? "auto" : "off"), "nozzle_offset_calibration": .string(guardedChoices ? "auto" : "on"), "timelapse": .bool(false), "use_ams": .bool(guardedChoices)]),
            "observation": .object(["id": uuid(), "observed_at": .string(f.string(from: date)), "source_reported_at": .null, "source": .string("synthetic-offline-metadata"), "qualified": .bool(false), "freshness_method": .string("unqualified"), "receipt_id": uuid()]), "blockers": .array(["component_observations_only", "material_mapping_unqualified", "paired_client_unqualified", "physical_hardware_acceptance_pending", "review_observation_unqualified"].sorted().map { .string($0) })]
}

#endif
