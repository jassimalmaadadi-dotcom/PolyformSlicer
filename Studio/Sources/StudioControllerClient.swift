import Foundation
import Darwin
import CryptoKit
import Network
import Security
import UIKit

@MainActor protocol StudioControllerAPI: AnyObject {
    var hasActiveRequests: Bool { get }
    func printerClient(for scope: StudioPrinterScope) -> (any StudioControllerAPI)?
    /// The transport bound to this client, independent of the saved pairing.
    var printSubmissionRoute: StudioUsageSharing.Route { get }
    /// True when this client reaches the Mac through a v3 pairing, whose gateway
    /// credentials the relay cannot read. False for the original pairing and for
    /// the home network.
    var usesProtectedRemotePairing: Bool { get }
    func registerPrintNotifications(controllerID: UUID, sessionID: UUID, installationID: UUID, token: String, enabled: Bool) async throws -> StudioPushRegistration
    func reportFleet(_ report: StudioMobileFleetReport) async throws
    func health() async throws -> StudioControllerHealth
    func status() async throws -> StudioControllerStatus
    func startCamera(controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioCameraSession
    func cameraFrame(sessionID: UUID) async throws -> StudioCameraFrame
    func stopCamera(sessionID: UUID) async throws
    func startH264Camera(controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioCameraSession
    func heartbeatH264Camera(sessionID: UUID, nonce: UUID) async throws -> StudioH264Heartbeat
    func streamH264Camera(sessionID: UUID, printerID: String,
                          receive: @escaping @MainActor @Sendable (StudioH264CameraRecord) throws -> Void) async throws
    func stopH264Camera(sessionID: UUID) async throws
    func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact
    func uploadForStorage(file: URL, id: UUID, sha256: String, byteCount: Int64, progress: @escaping @Sendable (Int64) -> Void) async throws -> StudioControllerArtifact
    func submitStorageOperation(_ request: StudioRemoteStorageRequest) async throws -> StudioRemoteStorageOperation
    func storageOperation(id: UUID) async throws -> StudioRemoteStorageOperation
    func storageContent(id: UUID, expected: StudioRemoteStorageOperation.File, to destination: URL,
                        progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws
    func storageContentResuming(id: UUID, expected: StudioRemoteStorageOperation.File, to destination: URL, resumeDirectory: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws
    func settleStorageOperation(id: UUID, identity: StudioFileTransferIdentity, acknowledge: Bool) async throws -> StudioRemoteStorageOperation?
    func submit(_ request: StudioControllerRequest) async throws -> StudioControllerJob
    func printReviewContract() async throws -> StudioControllerPrintReviewContract
    func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview
    func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference,
                                   clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh
    func authorizePrint(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReview,
                        clientInstanceID: UUID) async throws -> StudioControllerPrintAuthorization
    func confirmPrint(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReview,
                      clientInstanceID: UUID, requestID: UUID, stageRequestID: UUID, confirmedAt: Date) async throws -> StudioControllerPrintAuthorization
    func submitTaskControl(_ request: StudioControllerTaskControlRequest) async throws -> StudioControllerTaskControlJob
    func taskControl(id: UUID) async throws -> StudioControllerTaskControlJob
    func printReview(id: UUID) async throws -> StudioControllerPrintReview
    func job(id: UUID) async throws -> StudioControllerJob
    func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob
    func acknowledgeChamberLight(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerLampAcknowledgmentResponse
    func acknowledgeMotion(_ confirmation: StudioControllerMotionAcknowledgment) async throws -> StudioControllerMotionAcknowledgmentResponse
    func acknowledgePrint(id: UUID, confirmation: StudioControllerPrintAcknowledgment) async throws -> StudioControllerJob
    func submitBridgePrint(_ body: [String: Any]) async throws -> StudioBridgePrintJob
    func bridgePrint(id: UUID) async throws -> StudioBridgePrintJob
    func acknowledgeBridgePrint(id: UUID) async throws -> StudioBridgePrintJob
    func bridgeNozzleMapping(_ body: [String: Any]) async throws -> StudioBridgeNozzleMappingResult
    /// Printing through the Mac's LAN link. The package goes up first with
    /// `upload` (PUT /v1/artifacts); then one POST, followed by GETs only.
    func submitLanPrint(_ submission: StudioLanPrintSubmission) async throws -> StudioLanPrintReceipt
    func lanPrint(id: UUID) async throws -> StudioLanPrintJob
    func voidLanPrint(id: UUID) async throws -> StudioLanPrintVoidOutcome
    func acknowledgeLanPrint(id: UUID) async throws -> StudioLanPrintJob
    func lanNozzleMapping(requestID: UUID, body: [String: Any]) async throws -> StudioLanNozzleMapping
    func invalidate()
    func invalidate(afterCamera cleanup: Task<Void, Never>?)
}

extension StudioControllerAPI {
    func printerClient(for scope: StudioPrinterScope) -> (any StudioControllerAPI)? { nil }
    var usesProtectedRemotePairing: Bool { false }
    var printSubmissionRoute: StudioUsageSharing.Route { .unknown }
    func invalidate(afterCamera cleanup: Task<Void, Never>?) { invalidate() }
    func uploadForStorage(file: URL, id: UUID, sha256: String, byteCount: Int64, progress: @escaping @Sendable (Int64) -> Void) async throws -> StudioControllerArtifact {
        let result = try await upload(file: file, id: id, sha256: sha256, byteCount: byteCount)
        progress(result.byte_count); return result
    }
    func storageContentResuming(id: UUID, expected: StudioRemoteStorageOperation.File, to destination: URL, resumeDirectory: URL,
                               progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        try await storageContent(id: id, expected: expected, to: destination, progress: progress)
    }
    // Unknown adapters cannot prove they are idle enough for an elective switch.
    var hasActiveRequests: Bool { true }
    func submitStorageOperation(_ request: StudioRemoteStorageRequest) async throws -> StudioRemoteStorageOperation { throw StudioRemoteStorageError.unavailable }
    func storageOperation(id: UUID) async throws -> StudioRemoteStorageOperation { throw StudioRemoteStorageError.unavailable }
    func storageContent(id: UUID, expected: StudioRemoteStorageOperation.File, to destination: URL,
                        progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws { throw StudioRemoteStorageError.unavailable }
    func settleStorageOperation(id: UUID, identity: StudioFileTransferIdentity, acknowledge: Bool) async throws -> StudioRemoteStorageOperation? { throw StudioRemoteStorageError.unavailable }
    func reportFleet(_ report: StudioMobileFleetReport) async throws { throw StudioControllerError.incompatibleAPI }
    func registerPrintNotifications(controllerID: UUID, sessionID: UUID, installationID: UUID, token: String, enabled: Bool) async throws -> StudioPushRegistration { throw StudioControllerError.incompatibleAPI }
    func submitBridgePrint(_ body: [String: Any]) async throws -> StudioBridgePrintJob { throw StudioControllerError.incompatibleAPI }
    func bridgePrint(id: UUID) async throws -> StudioBridgePrintJob { throw StudioControllerError.incompatibleAPI }
    func acknowledgeBridgePrint(id: UUID) async throws -> StudioBridgePrintJob { throw StudioControllerError.incompatibleAPI }
    func bridgeNozzleMapping(_ body: [String: Any]) async throws -> StudioBridgeNozzleMappingResult { throw StudioControllerError.incompatibleAPI }
    /// Adapters without the Mac print routes never send anything.
    func submitLanPrint(_ submission: StudioLanPrintSubmission) async throws -> StudioLanPrintReceipt { throw StudioLanPrintFailure.notSent }
    func lanPrint(id: UUID) async throws -> StudioLanPrintJob { throw StudioControllerError.incompatibleAPI }
    func voidLanPrint(id: UUID) async throws -> StudioLanPrintVoidOutcome { throw StudioControllerError.incompatibleAPI }
    func acknowledgeLanPrint(id: UUID) async throws -> StudioLanPrintJob { throw StudioControllerError.incompatibleAPI }
    func lanNozzleMapping(requestID: UUID, body: [String: Any]) async throws -> StudioLanNozzleMapping { throw StudioControllerError.incompatibleAPI }
    func startCamera(controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioCameraSession { throw StudioCameraError.unavailable }
    func cameraFrame(sessionID: UUID) async throws -> StudioCameraFrame { throw StudioCameraError.unavailable }
    func stopCamera(sessionID: UUID) async throws {}
    func startH264Camera(controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioCameraSession { throw StudioCameraError.unavailable }
    func heartbeatH264Camera(sessionID: UUID, nonce: UUID) async throws -> StudioH264Heartbeat { throw StudioCameraError.unavailable }
    func streamH264Camera(sessionID: UUID, printerID: String,
                          receive: @escaping @MainActor @Sendable (StudioH264CameraRecord) throws -> Void) async throws { throw StudioCameraError.unavailable }
    func stopH264Camera(sessionID: UUID) async throws {}
    func acknowledgeMotion(_ confirmation: StudioControllerMotionAcknowledgment) async throws -> StudioControllerMotionAcknowledgmentResponse { throw StudioControllerError.incompatibleAPI }
    func acknowledgePrint(id: UUID, confirmation: StudioControllerPrintAcknowledgment) async throws -> StudioControllerJob { throw StudioControllerError.incompatibleAPI }
    func submitTaskControl(_ request: StudioControllerTaskControlRequest) async throws -> StudioControllerTaskControlJob { throw StudioControllerError.incompatibleAPI }
    func taskControl(id: UUID) async throws -> StudioControllerTaskControlJob { throw StudioControllerError.incompatibleAPI }
    func confirmPrint(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReview,
                      clientInstanceID: UUID, requestID: UUID, stageRequestID: UUID, confirmedAt: Date) async throws -> StudioControllerPrintAuthorization {
        throw StudioControllerError.printUnqualified
    }
    func acknowledgeChamberLight(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerLampAcknowledgmentResponse {
        throw StudioControllerError.incompatibleAPI
    }
    /// Older adapters/fakes cannot acquire conditional physical permission by
    /// treating a metadata observation or a capability bit as authorization.
    func authorizePrint(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReview,
                        clientInstanceID: UUID) async throws -> StudioControllerPrintAuthorization {
        throw StudioControllerError.printUnqualified
    }
}

/// CFNetwork normalizes DNS host case. Compare only ASCII case; retain exact
/// labels, punctuation and non-ASCII bytes, and never change stored pairing IDs.
enum StudioControllerOrigin {
    static func hostsMatch(_ actual: String?, _ expected: String?) -> Bool {
        guard let actual, let expected, !actual.isEmpty, !expected.isEmpty else { return false }
        let fold: (UInt8) -> UInt8 = { (65...90).contains($0) ? $0 + 32 : $0 }
        return actual.utf8.map(fold) == expected.utf8.map(fold)
    }
    static func matches(_ actual: URL, _ expected: URL) -> Bool {
        actual.scheme == "https" && hostsMatch(actual.host, expected.host) && actual.port == expected.port
    }
}

/// A peer was rejected before this HTTP session accepted any server TLS
/// identity. It is not an authentication refusal or permission to retry work.
enum StudioControllerPeerError: Error, Equatable { case rejectedBeforeAuthentication }

/// The delegate's serial callbacks and the main-actor client share only this
/// small lock-protected fact. Accepted TLS permanently closes the fallback gate.
final class StudioControllerPeerVerification: @unchecked Sendable {
    private let lock = NSLock()
    private var accepted = false, rejected = false
    func record(accepted value: Bool) {
        lock.lock(); defer { lock.unlock() }
        if value { accepted = true } else { rejected = true }
    }
    var rejectedBeforeAuthentication: Bool {
        lock.lock(); defer { lock.unlock() }
        return rejected && !accepted
    }
}

/// Anonymous identity shared by this app's paired transports. The gateway ALPN exposes only the class.
struct StudioMobilePresence: Sendable {
    enum DeviceClass: String, Sendable { case ipad, iphone }
    let device: DeviceClass
    let session: UUID

    @MainActor static let current: Self? = {
        guard !ProcessInfo.processInfo.isiOSAppOnMac else { return nil }
        switch UIDevice.current.userInterfaceIdiom {
        case .pad: return .init(device: .ipad, session: UUID())
        case .phone: return .init(device: .iphone, session: UUID())
        default: return nil
        }
    }()
}

/// A printer view shares the paired transport and installation. It never
/// owns a token, reconnects, opens a relay, or changes the primary selection.
struct StudioPrinterScope: Equatable, Sendable {
    let digest: String
    let controller: UUID
    let session: UUID
    let installation: UUID
    let device: StudioMobilePresence.DeviceClass
    let mobileSession: UUID

    init?(digest: String, controller: UUID, session: UUID, installation: UUID, presence: StudioMobilePresence) {
        guard StudioControllerReviewValidation.digest(digest) else { return nil }
        self.digest = digest; self.controller = controller; self.session = session
        self.installation = installation; self.device = presence.device; self.mobileSession = presence.session
    }

    /// No command, camera, pairing, artifact or generic proxy endpoint can
    /// be rebound to another printer. All IDs have canonical wire spelling.
    func path(_ resource: String) throws -> String {
        let components = resource.split(separator: "/", omittingEmptySubsequences: false)
        let base: String, suffixes: Set<String>
        if resource == "v1/status" || resource == "v1/lan-prints/nozzle-mapping" {
            return "v1/printers/" + digest + "/" + resource.dropFirst(3)
        } else if components.starts(with: ["v1", "lan-prints"]) {
            base = "v1/lan-prints"; suffixes = ["void", "acknowledge"]
        } else if components.starts(with: ["v1", "printer-storage", "operations"]) {
            base = "v1/printer-storage/operations"; suffixes = ["void", "acknowledge", "content"]
        } else { throw StudioControllerError.invalidIntent }
        let tail = components.dropFirst(base.split(separator: "/").count)
        if let id = tail.first {
            guard UUID(uuidString: String(id))?.uuidString.lowercased() == String(id),
                  tail.count == 1 || (tail.count == 2 && suffixes.contains(String(tail.last!)))
            else { throw StudioControllerError.invalidIntent }
        }
        return "v1/printers/" + digest + "/" + resource.dropFirst(3)
    }

    /// A revoked scope also returns 404. Only a marked reply from this
    /// namespace can mean its ledger has no record of the operation.
    func verifyGET(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw StudioControllerError.invalidResponse }
        if [200, 404].contains(http.statusCode), http.value(forHTTPHeaderField: "X-Polyform-Printer-Scope") != digest {
            throw StudioControllerError.unavailable
        }
    }

    func matches(_ report: StudioControllerStatus) -> Bool {
        guard report.api_version == 1, report.controller_id == controller, report.session_id == session,
              report.lan_print == nil || report.lan_print?.printer_serial_sha256 == digest,
              report.printer_storage == nil || report.printer_storage?.printer_serial_sha256 == digest else { return false }
        if report.printer == nil {
            // A printer going offline must not hide a previously recorded
            // operation. Only ledger recovery can use this weaker status.
            return report.lan_print?.printer_serial_sha256 == digest &&
                report.printer_model_evidence == nil && report.printer_model_subscription == nil
        }
        guard let identity = report.printer?.identity, identity.isValid, identity.source == "lan_authenticated_mqtt",
              identity.serial_sha256 == digest,
              let subscription = report.printer_model_subscription, subscription.printer_serial_sha256 == digest else { return false }
        if let evidence = report.printer_model_evidence {
            guard evidence.printer_serial_sha256 == digest, evidence.session_id == subscription.session_id else { return false }
        }
        return true
    }
}

/// Only the additional printer's status, LAN print ledger and storage
/// operations are addressable. Artifacts retain the shared transfer budget.
@MainActor private final class StudioScopedPrinterClient: StudioControllerAPI {
    private weak var owner: StudioControllerClient?
    private let scope: StudioPrinterScope
    private var checkedUntil: ContinuousClock.Instant?
    private var hasPrinter = false
    init(owner: StudioControllerClient, scope: StudioPrinterScope) { self.owner = owner; self.scope = scope }

    var printSubmissionRoute: StudioUsageSharing.Route { owner?.printSubmissionRoute ?? .unknown }
    var usesProtectedRemotePairing: Bool { owner?.usesProtectedRemotePairing == true }
    var hasActiveRequests: Bool { owner?.hasActiveRequests == true }
    func invalidate() { owner = nil; checkedUntil = nil }

    func status() async throws -> StudioControllerStatus {
        guard let owner else { throw StudioControllerError.unavailable }
        do {
            let report = try await owner.status(scope: scope)
            guard self.owner === owner, !Task.isCancelled, scope.matches(report) else { throw StudioControllerError.invalidResponse }
            hasPrinter = report.printer != nil
            checkedUntil = .now + .seconds(15)
            return report
        } catch {
            checkedUntil = nil
            throw error
        }
    }
    private func checked(recovery: Bool = false) throws -> StudioControllerClient {
        guard let owner, !Task.isCancelled, recovery || hasPrinter, let checkedUntil, ContinuousClock.now < checkedUntil else {
            throw StudioControllerError.staleStatus
        }
        return owner
    }
    func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact {
        try await checked().upload(file: file, id: id, sha256: sha256, byteCount: byteCount)
    }
    func uploadForStorage(file: URL, id: UUID, sha256: String, byteCount: Int64,
                          progress: @escaping @Sendable (Int64) -> Void) async throws -> StudioControllerArtifact {
        try await checked().uploadForStorage(file: file, id: id, sha256: sha256, byteCount: byteCount, progress: progress)
    }
    func submitLanPrint(_ submission: StudioLanPrintSubmission) async throws -> StudioLanPrintReceipt {
        guard submission.controllerID == scope.controller, submission.sessionID == scope.session,
              (submission.feedReview?.printer_serial_sha256 ?? submission.rackReview?.binding.deviceKey) == scope.digest
        else { throw StudioLanPrintFailure.notSent }
        return try await checked().submitLanPrint(submission, scope: scope)
    }
    func lanPrint(id: UUID) async throws -> StudioLanPrintJob { try await checked(recovery: true).lanPrint(id: id, scope: scope) }
    func voidLanPrint(id: UUID) async throws -> StudioLanPrintVoidOutcome { try await checked().voidLanPrint(id: id, scope: scope) }
    func acknowledgeLanPrint(id: UUID) async throws -> StudioLanPrintJob { try await checked().acknowledgeLanPrint(id: id, scope: scope) }
    func lanNozzleMapping(requestID: UUID, body: [String: Any]) async throws -> StudioLanNozzleMapping {
        try await checked().lanNozzleMapping(requestID: requestID, body: body, scope: scope)
    }
    private func matches(_ identity: StudioFileTransferIdentity) -> Bool {
        identity.printerSHA256 == scope.digest && identity.controllerID == scope.controller && identity.sessionID == scope.session
    }
    func submitStorageOperation(_ request: StudioRemoteStorageRequest) async throws -> StudioRemoteStorageOperation {
        guard matches(request.identity) else { throw StudioRemoteStorageError.stale }
        return try await checked().submitStorageOperation(request, scope: scope)
    }
    func storageOperation(id: UUID) async throws -> StudioRemoteStorageOperation {
        let operation = try await checked(recovery: true).storageOperation(id: id, scope: scope)
        guard operation.controller_id == scope.controller, operation.printer_serial_sha256 == scope.digest else {
            throw StudioControllerError.invalidResponse
        }
        return operation
    }
    func settleStorageOperation(id: UUID, identity: StudioFileTransferIdentity, acknowledge: Bool) async throws -> StudioRemoteStorageOperation? {
        guard matches(identity) else { throw StudioRemoteStorageError.stale }
        return try await checked().settleStorageOperation(id: id, identity: identity, acknowledge: acknowledge, scope: scope)
    }
    func storageContent(id: UUID, expected: StudioRemoteStorageOperation.File, to destination: URL,
                        progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        try await checked().content(id: id, expected: expected, to: destination, resumeDirectory: nil, scope: scope, progress: progress)
    }
    func storageContentResuming(id: UUID, expected: StudioRemoteStorageOperation.File, to destination: URL, resumeDirectory: URL,
                                progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        try await checked().content(id: id, expected: expected, to: destination, resumeDirectory: resumeDirectory, scope: scope, progress: progress)
    }

    func health() async throws -> StudioControllerHealth { throw StudioControllerError.incompatibleAPI }
    func submit(_ request: StudioControllerRequest) async throws -> StudioControllerJob { throw StudioControllerError.incompatibleAPI }
    func job(id: UUID) async throws -> StudioControllerJob { throw StudioControllerError.incompatibleAPI }
    func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob {
        throw StudioControllerError.incompatibleAPI
    }
    func printReviewContract() async throws -> StudioControllerPrintReviewContract { throw StudioControllerError.incompatibleAPI }
    func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview { throw StudioControllerError.incompatibleAPI }
    func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference,
                                    clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh { throw StudioControllerError.incompatibleAPI }
    func printReview(id: UUID) async throws -> StudioControllerPrintReview { throw StudioControllerError.incompatibleAPI }
}

/// Separate control/upload sessions per trusted endpoint. No redirects, cookies, shared credential
/// store, automatic command replay, fallback HTTP, or certificate exceptions.
@MainActor final class StudioControllerClient: StudioControllerAPI {
    private let pairingGeneration = StudioPairAgain.currentGeneration
    private var activeRequests = 0
    private let peerVerification: StudioControllerPeerVerification
    private var invalidated = false
    private(set) var usesProtectedRemotePairing = false
    private(set) var printSubmissionRoute: StudioUsageSharing.Route = .unknown
    var hasActiveRequests: Bool { activeRequests > 0 || !videoStreams.isEmpty }
    private func trackedData(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard !invalidated else { throw CancellationError() }
        activeRequests += 1; defer { activeRequests -= 1 }
        do { return try await session.data(for: request) }
        catch let error as URLError where error.code == .dataLengthExceedsMaximum { throw StudioControllerError.invalidResponse }
    }
    private let configuration: StudioControllerConfiguration
    private let token: String
    private let session: StudioControllerRequestSession
    private let uploadSession: StudioControllerRequestSession
    /// Retained only for exact camera DELETEs after ordinary requests retire.
    private let cameraCleanupSession: StudioControllerRequestSession
    private let videoConfiguration: URLSessionConfiguration
    private let videoProxyHost: String?
    private var videoStreams: [UUID: StudioH264CameraTransport] = [:]
    private var remoteBridge: StudioWebSocketProxy?
    private let readTimeout: TimeInterval
    private let waitForReadDeadline: @Sendable (TimeInterval) async throws -> Void
    private struct ReadResponse: Sendable { let data: Data; let response: URLResponse }
    private struct JobEnvelope: Decodable { let job: StudioControllerJob }
    private struct ReviewEnvelope: Decodable {
        let review: StudioControllerPrintReview
        init(from decoder: Decoder) throws {
            let fields = try decoder.singleValueContainer().decode([String: StudioControllerValue].self)
            guard Set(fields.keys) == ["review"], case .object(let body)? = fields["review"] else {
                throw StudioControllerError.invalidResponse
            }
            review = try StudioControllerPrintReview(fields: body)
        }
    }

    init(configuration: StudioControllerConfiguration, token: String,
         sessionConfiguration: URLSessionConfiguration = .ephemeral, readTimeout: TimeInterval = 8,
         remoteAccess: StudioRemoteAccess? = nil,
         waitForReadDeadline: @escaping @Sendable (TimeInterval) async throws -> Void = {
             try await Task.sleep(for: .seconds($0))
         }) throws {
        guard (16...4096).contains(token.utf8.count),
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw StudioControllerError.credentialsUnavailable }
        self.configuration = configuration; self.token = token
        let verification = StudioControllerPeerVerification()
        self.peerVerification = verification
        guard readTimeout.isFinite, (0.01...20).contains(readTimeout) else { throw StudioControllerError.invalidConfiguration }
        self.readTimeout = readTimeout
        self.waitForReadDeadline = waitForReadDeadline
        sessionConfiguration.urlCache = nil
        sessionConfiguration.httpCookieStorage = nil
        sessionConfiguration.urlCredentialStorage = nil
        sessionConfiguration.httpShouldSetCookies = false
        sessionConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfiguration.timeoutIntervalForRequest = 20
        sessionConfiguration.timeoutIntervalForResource = 180
        sessionConfiguration.tlsMinimumSupportedProtocolVersion = .TLSv12
        if let remoteAccess {
            try remoteAccess.validate(controller: configuration)
            sessionConfiguration.proxyConfigurations = [try remoteAccess.proxyConfiguration()]
        }
        // The non-proxied session sends to the paired computer itself. Custom
        // proxies and historical pairings cannot prove a particular carrier.
        if remoteAccess == nil, sessionConfiguration.proxyConfigurations.isEmpty { printSubmissionRoute = .local }
        session = StudioControllerRequestSession(configuration: sessionConfiguration,
                             delegate: StudioControllerSessionDelegate(configuration: configuration, proxyHost: remoteAccess?.proxyHost, verification: verification), delegateQueue: nil)
        // Only file transfer receives the longer total budget. Keep command
        // responses bounded even if a peer sends a slow trickle of bytes.
        let uploadConfiguration = sessionConfiguration.copy() as! URLSessionConfiguration
        uploadConfiguration.timeoutIntervalForResource = 1800
        uploadSession = StudioControllerRequestSession(configuration: uploadConfiguration,
            delegate: StudioControllerSessionDelegate(configuration: configuration, proxyHost: remoteAccess?.proxyHost, verification: verification), delegateQueue: nil)
        let cleanup = sessionConfiguration.copy() as! URLSessionConfiguration
        cleanup.timeoutIntervalForRequest = readTimeout; cleanup.timeoutIntervalForResource = readTimeout
        cameraCleanupSession = StudioControllerRequestSession(configuration: cleanup,
            delegate: StudioControllerSessionDelegate(configuration: configuration, proxyHost: remoteAccess?.proxyHost, verification: verification), delegateQueue: nil)
        let video = sessionConfiguration.copy() as! URLSessionConfiguration
        video.timeoutIntervalForRequest = 15
        video.timeoutIntervalForResource = 610
        videoConfiguration = video; videoProxyHost = remoteAccess?.proxyHost
    }
    static func paired(configuration: StudioControllerConfiguration, token: String,
                       remoteAccess: StudioRemoteAccess?) async throws -> StudioControllerClient {
        guard let route = remoteAccess, route.usesWebSocket else {
            return try StudioControllerClient(configuration: configuration, token: token, remoteAccess: remoteAccess)
        }
        try route.validate(controller: configuration)
        let bridge = try StudioWebSocketProxy(route: route)
        do {
            let proxy = try await withTaskCancellationHandler {
                try await bridge.configuration()
            } onCancel: { bridge.cancel() }
            try Task.checkCancellation()
            let session = URLSessionConfiguration.ephemeral
            session.proxyConfigurations = [proxy]
            let client = try StudioControllerClient(configuration: configuration, token: token, sessionConfiguration: session)
            client.remoteBridge = bridge
            client.usesProtectedRemotePairing = route.schemaVersion == 3
            // v3 carries opaque TLS exclusively over WSS. Legacy streams
            // can use direct QUIC and are deliberately left unattributed.
            client.printSubmissionRoute = route.schemaVersion == 3 ? .relay : .unknown
            return client
        } catch { bridge.cancel(); throw error }
    }
    func invalidate() { invalidate(afterCamera: nil) }
    func invalidate(afterCamera cleanup: Task<Void, Never>?) {
        guard !invalidated else { return }
        invalidated = true
        videoStreams.values.forEach { $0.cancel() }; videoStreams.removeAll()
        // Retire control and print requests immediately, as before. Only the
        // separate camera DELETE transport outlives this retired generation.
        session.invalidateAndCancel(); uploadSession.invalidateAndCancel()
        let bridge = remoteBridge; remoteBridge = nil
        let releaseSession = cameraCleanupSession
        if let cleanup {
            Task { await cleanup.value; releaseSession.invalidateAndCancel(); bridge?.cancel() }
        } else { releaseSession.invalidateAndCancel(); bridge?.cancel() }
    }
    deinit { videoStreams.values.forEach { $0.cancel() }; session.invalidateAndCancel(); uploadSession.invalidateAndCancel(); cameraCleanupSession.invalidateAndCancel(); remoteBridge?.cancel() }

    func printerClient(for scope: StudioPrinterScope) -> (any StudioControllerAPI)? {
        guard !invalidated else { return nil }
        return StudioScopedPrinterClient(owner: self, scope: scope)
    }

    private func printerRequest(_ resource: String, method: String = "GET", scope: StudioPrinterScope?) throws -> URLRequest {
        guard let scope else { return request(resource, method: method) }
        var scoped = request(try scope.path(resource), method: method)
        scoped.setValue(scope.device.rawValue, forHTTPHeaderField: "X-Polyform-Device-Class")
        scoped.setValue(scope.installation.uuidString.lowercased(), forHTTPHeaderField: "X-Polyform-Installation-ID")
        scoped.setValue(scope.mobileSession.uuidString.lowercased(), forHTTPHeaderField: "X-Polyform-Mobile-Session")
        return scoped
    }

    private func request(_ path: String, method: String = "GET") -> URLRequest {
        Self.recordIsolatedTransportEvent("request", path: path, method: method)
        var request = URLRequest(url: configuration.baseURL.appendingPathComponent(path))
        request.httpMethod = method; request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if method == "GET", path == "v1/health" || path == "v1/status", let presence = StudioMobilePresence.current {
            request.setValue(presence.device.rawValue, forHTTPHeaderField: "X-Polyform-Device-Class")
            request.setValue(presence.session.uuidString.lowercased(), forHTTPHeaderField: "X-Polyform-Mobile-Session")
        }
        request.httpShouldHandleCookies = false
        return request
    }
    private func decode<T: Decodable>(_ type: T.Type, data: Data, response: URLResponse, accepted: Set<Int>) throws -> T {
        guard let http = response as? HTTPURLResponse, let url = http.url,
              StudioControllerOrigin.matches(url, configuration.baseURL) else { throw StudioControllerError.invalidResponse }
        var diagnosticCode: String?
        if http.statusCode >= 400, data.count <= 4096,
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = object["error"] as? [String: Any], let code = error["code"] as? String,
           code.range(of: "^[a-z_]{1,80}$", options: .regularExpression) != nil { diagnosticCode = code }
        Self.recordIsolatedTransportEvent("response", path: url.path, status: http.statusCode, code: diagnosticCode)
        guard accepted.contains(http.statusCode) else {
            if http.statusCode == 409, data.count <= 4096, http.mimeType?.lowercased() == "application/json",
               let object = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
               let error = object["error"] as? [String:Any], let code = error["code"] as? String {
                switch code {
                case "print_terminal_observation_unavailable": throw StudioControllerError.printStoppedNotObserved
                case "printer_action_unresolved": throw StudioControllerError.printHistoryNeedsReview
                case "print_acknowledgment_busy": throw StudioControllerError.busy
                default: break
                }
            }
            switch http.statusCode {
            case 401, 403:
                // 401 from the pinned, paired Mac: it no longer takes this iPad's token (a printer
                // switch or "Sign Out All iPads", design §3.10). Pairing again fixes it.
                if http.statusCode == 401 { StudioPairAgain.reportFromAnyThread(.tokenRefused, generation: pairingGeneration) }
                throw StudioControllerError.denied
            case 404: throw StudioControllerError.notFound
            case 400, 409, 413, 422: throw StudioControllerError.rejected
            default: throw StudioControllerError.unavailable
            }
        }
        guard data.count <= 1_048_576, http.mimeType?.lowercased() == "application/json" else { throw StudioControllerError.invalidResponse }
        do { return try StudioControllerCoding.decoder().decode(type, from: data) }
        catch {
            Self.recordIsolatedTransportEvent("decode_failed", path: url.path, status: http.statusCode)
            throw StudioControllerError.invalidResponse
        }
    }
    #if targetEnvironment(simulator)
    private static let isolatedTraceLock = NSLock()
    #endif
    /// Explicit live simulator sessions only. Retain endpoint categories/status
    /// codes, never URLs, tokens, IDs, payloads or printer/account details.
    static func recordIsolatedTransportEvent(_ event: String, path: String, method: String? = nil,
                                                     status: Int? = nil, code: String? = nil) {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        guard environment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] == "1",
              let value = environment["STUDIO_UI_TEST_SESSION"], let id = UUID(uuidString: value) else { return }
        isolatedTraceLock.lock(); defer { isolatedTraceLock.unlock() }
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioUITests").appendingPathComponent(id.uuidString)
        let file = folder.appendingPathComponent("controller-transport-events.json")
        let category = path.hasSuffix("/reconcile") ? "preparation_inspection"
            : path.contains("/jobs/") ? "job" : path.hasSuffix("/jobs") ? "submission"
            : path.hasSuffix("/status") ? "status" : path.hasSuffix("/health") ? "health" : "other"
        var records = ((try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[String: Any]]) ?? []
        guard records.count < 512 else { return }
        var record: [String: Any] = ["event": event, "endpoint": category, "at": Date().timeIntervalSince1970]
        if let method { record["method"] = method }
        if let status { record["http_status"] = status }
        if let code { record["error_code"] = code }
        records.append(record)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let bytes = try? JSONSerialization.data(withJSONObject: records, options: [.sortedKeys]) {
            try? bytes.write(to: file, options: .atomic)
        }
        #endif
    }
    private func get<T: Decodable>(_ type: T.Type, path: String, scope: StudioPrinterScope? = nil) async throws -> T {
        guard !invalidated else { throw CancellationError() }
        activeRequests += 1; defer { activeRequests -= 1 }
        // A dead health/status request must not hold the foreground supervisor
        // for the upload resource timeout. Cancellation terminates this GET;
        // physical command and upload timeout semantics remain unchanged.
        var r = try printerRequest(path, scope: scope); r.timeoutInterval = readTimeout
        let session = session, timeout = readTimeout, readRequest = r
        let waitForReadDeadline = waitForReadDeadline
        let received = try await withThrowingTaskGroup(of: ReadResponse.self) { group in
            group.addTask {
                do {
                    let (data, response) = try await session.data(for: readRequest)
                    return ReadResponse(data: data, response: response)
                } catch let error as URLError where error.code == .dataLengthExceedsMaximum { throw StudioControllerError.invalidResponse }
            }
            group.addTask {
                try await waitForReadDeadline(timeout)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
        // URLProtocol fixtures do not invoke TLS delegates. Any response also
        // closes the pre-auth gate before semantic/authentication validation.
        peerVerification.record(accepted: true)
        try scope?.verifyGET(received.response)
        return try decode(type, data: received.data, response: received.response, accepted: [200])
    }
    func health() async throws -> StudioControllerHealth {
        do {
            let value = try await get(StudioControllerHealth.self, path: "v1/health")
            guard value.api_version == 1, value.ok else { throw StudioControllerError.incompatibleAPI }
            return value
        } catch {
            if !invalidated, !Task.isCancelled, error is URLError,
               peerVerification.rejectedBeforeAuthentication { throw StudioControllerPeerError.rejectedBeforeAuthentication }
            throw error
        }
    }
    func status() async throws -> StudioControllerStatus {
        try await status(scope: nil)
    }
    fileprivate func status(scope: StudioPrinterScope?) async throws -> StudioControllerStatus {
        let value = try await get(StudioControllerStatus.self, path: "v1/status", scope: scope)
        guard value.api_version == 1 else { throw StudioControllerError.incompatibleAPI }
        guard value.printer?.identity == nil || value.printer?.identity?.isValid == true else { throw StudioControllerError.invalidResponse }
        return value
    }

    func startCamera(controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioCameraSession {
        var r = request("v1/camera/sessions", method: "POST")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["controller_id": controllerID.uuidString.lowercased(),
            "session_id": sessionID.uuidString.lowercased(), "printer_id": printerID])
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.timeoutInterval = readTimeout
        let received = try await boundedCameraRead(r, maximum: 4096)
        return try decode(StudioCameraSession.self, data: received.data, response: received.response, accepted: [201])
    }

    func startH264Camera(controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioCameraSession {
        var r = request("v1/camera/h264/sessions", method: "POST")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["controller_id": controllerID.uuidString.lowercased(),
            "session_id": sessionID.uuidString.lowercased(), "printer_id": printerID])
        r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.timeoutInterval = readTimeout
        let response = try await boundedCameraRead(r, maximum: 4096)
        // The player captures this exact viewer UUID before validating its
        // printer/state, so even a rejected admission can be explicitly closed.
        return try decode(StudioCameraSession.self, data: response.data, response: response.response, accepted: [201])
    }

    func heartbeatH264Camera(sessionID: UUID, nonce: UUID) async throws -> StudioH264Heartbeat {
        var r = request("v1/camera/h264/sessions/" + sessionID.uuidString.lowercased() + "/heartbeat", method: "POST")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["nonce": nonce.uuidString.lowercased()])
        r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.timeoutInterval = readTimeout
        let response = try await boundedCameraRead(r, maximum: 4096)
        guard let http = response.response as? HTTPURLResponse, let url = http.url,
              StudioControllerOrigin.matches(url, configuration.baseURL), http.statusCode == 200,
              http.mimeType == "application/json" else { throw StudioCameraError.unavailable }
        let object = try StudioCameraFlatJSON.object(response.data)
        guard Set(object.keys) == ["session_id", "printer_id", "nonce", "server_monotonic"],
              let viewer = object["session_id"] as? String, UUID(uuidString: viewer) == sessionID,
              let printer = object["printer_id"] as? String, !printer.isEmpty, printer.utf8.count <= 128,
              let receivedNonce = object["nonce"] as? String, UUID(uuidString: receivedNonce) == nonce,
              let server = StudioCameraFlatJSON.number(object["server_monotonic"]) else { throw StudioCameraError.invalidFrame }
        return .init(sessionID: sessionID, printerID: printer, nonce: nonce, serverMonotonic: server)
    }

    func streamH264Camera(sessionID: UUID, printerID: String,
                          receive: @escaping @MainActor @Sendable (StudioH264CameraRecord) throws -> Void) async throws {
        guard !invalidated else { throw CancellationError() }
        var r = request("v1/camera/h264/sessions/" + sessionID.uuidString.lowercased() + "/stream")
        r.timeoutInterval = 15
        r.setValue("application/vnd.polyform.camera-h264", forHTTPHeaderField: "Accept")
        let transport = StudioH264CameraTransport(configuration: configuration, proxyHost: videoProxyHost, verification: peerVerification)
        let key = UUID(); videoStreams[key] = transport
        defer { transport.cancel(); videoStreams.removeValue(forKey: key) }
        try await transport.open(r, configuration: videoConfiguration)
        let reader = Task.detached(priority: .userInitiated) {
            var decoder = StudioH264CameraDecoder(session: sessionID, printer: printerID)
            for try await bytes in transport.bytes {
                try Task.checkCancellation()
                for record in try decoder.append(bytes) {
                    try await receive(record)
                }
            }
            try decoder.finish()
        }
        try await withTaskCancellationHandler { try await reader.value } onCancel: {
            reader.cancel(); transport.cancel()
        }
    }

    func stopH264Camera(sessionID: UUID) async throws {
        var r = request("v1/camera/h264/sessions/" + sessionID.uuidString.lowercased(), method: "DELETE")
        r.timeoutInterval = readTimeout
        let response = try await boundedCameraRead(r, maximum: 4096, cleanup: true)
        struct Released: Decodable { let released: Bool }
        guard try decode(Released.self, data: response.data, response: response.response, accepted: [200]).released else { throw StudioCameraError.invalidFrame }
    }

    func reportFleet(_ report: StudioMobileFleetReport) async throws {
        struct Reply: Decodable { let schema_version: Int; let accepted: Bool }
        var r = request("v1/remote/fleet", method: "PUT")
        r.httpBody = try JSONEncoder().encode(report)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.timeoutInterval = readTimeout
        let received = try await boundedCameraRead(r, maximum: 4096)
        let reply = try decode(Reply.self, data: received.data, response: received.response, accepted: [200])
        guard reply.schema_version == 1, reply.accepted else { throw StudioControllerError.invalidResponse }
    }

    func registerPrintNotifications(controllerID: UUID, sessionID: UUID, installationID: UUID, token: String, enabled: Bool) async throws -> StudioPushRegistration {
        guard (32...512).contains(token.count), token.count.isMultiple(of: 2), token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw StudioControllerError.invalidResponse
        }
        var r = request("v1/print-notifications/installations", method: "POST")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["controller_id": controllerID.uuidString.lowercased(),
            "session_id": sessionID.uuidString.lowercased(), "installation_id": installationID.uuidString.lowercased(),
            "device_token": token, "enabled": enabled])
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.timeoutInterval = readTimeout
        let received = try await boundedCameraRead(r, maximum: 4096)
        let result = try decode(StudioPushRegistration.self, data: received.data, response: received.response, accepted: [200])
        guard result.installation_id == installationID, result.enabled == enabled else { throw StudioControllerError.invalidResponse }
        return result
    }

    func stopCamera(sessionID: UUID) async throws {
        var r = request("v1/camera/sessions/" + sessionID.uuidString.lowercased(), method: "DELETE")
        r.timeoutInterval = readTimeout
        let received = try await boundedCameraRead(r, maximum: 4096, cleanup: true)
        struct Released: Decodable { let released: Bool }
        guard try decode(Released.self, data: received.data, response: received.response, accepted: [200]).released else {
            throw StudioCameraError.invalidFrame
        }
    }

    func cameraFrame(sessionID: UUID) async throws -> StudioCameraFrame {
        let started = ProcessInfo.processInfo.systemUptime
        var r = request("v1/camera/sessions/" + sessionID.uuidString.lowercased() + "/frame")
        r.timeoutInterval = readTimeout
        r.setValue("image/jpeg", forHTTPHeaderField: "Accept")
        let received = try await boundedCameraRead(r, maximum: 524_288)
        guard let http = received.response as? HTTPURLResponse, let url = http.url,
              StudioControllerOrigin.matches(url, configuration.baseURL) else { throw StudioCameraError.invalidFrame }
        if http.statusCode == 409, received.data.count <= 4096,
           let value = try? JSONSerialization.jsonObject(with: received.data) as? [String: Any],
           let error = value["error"] as? [String: Any], let code = error["code"] as? String {
            if code == "camera_not_ready" { throw StudioCameraError.waiting }
            if code == "camera_source_changed" { throw StudioCameraError.changedSource }
            throw StudioCameraError.unavailable
        }
        guard http.statusCode == 200, http.mimeType == "image/jpeg",
              let viewer = http.value(forHTTPHeaderField: "X-Camera-Session").flatMap(UUID.init(uuidString:)), viewer == sessionID,
              let sequenceText = http.value(forHTTPHeaderField: "X-Camera-Sequence"),
              sequenceText.allSatisfy(\.isASCII), let sequence = UInt64(sequenceText), sequence > 0,
              let ageText = http.value(forHTTPHeaderField: "X-Camera-Age-Ms"), let age = Int(ageText), (0...2500).contains(age),
              let printer = http.value(forHTTPHeaderField: "X-Camera-Printer"), !printer.isEmpty, printer.utf8.count <= 128,
              received.data.starts(with: [0xff, 0xd8]), received.data.suffix(2) == Data([0xff, 0xd9]) else {
            throw StudioCameraError.invalidFrame
        }
        let transit = ProcessInfo.processInfo.systemUptime - started
        guard transit.isFinite, transit >= 0 else { throw StudioCameraError.invalidFrame }
        // Valid but late (a slow relay): skipped by the store, not fatal.
        guard transit <= 2.5 else { throw StudioCameraError.staleFrame }
        let effectiveAge = age + Int(ceil(transit * 1000))
        guard effectiveAge <= 2500 else { throw StudioCameraError.staleFrame }
        return StudioCameraFrame(sessionID: viewer, printerID: printer, sequence: sequence, ageMilliseconds: effectiveAge, jpeg: received.data)
    }

    private func boundedCameraRead(_ request: URLRequest, maximum: Int, cleanup: Bool = false) async throws -> ReadResponse {
        if cleanup {
            guard request.httpMethod == "DELETE", let url = request.url,
                  StudioControllerOrigin.matches(url, configuration.baseURL),
                  url.path.range(of: #"^/v1/camera/(h264/)?sessions/[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil else {
                throw StudioCameraError.invalidFrame
            }
        } else { guard !invalidated else { throw CancellationError() } }
        activeRequests += 1; defer { activeRequests -= 1 }
        let session = cleanup ? cameraCleanupSession : session, timeout = readTimeout
        let waitForReadDeadline = waitForReadDeadline
        return try await withThrowingTaskGroup(of: ReadResponse.self) { group in
            group.addTask {
                let (bytes, response) = try await session.bytes(for: request)
                defer { bytes.task.cancel() }
                guard response.expectedContentLength <= maximum else { throw StudioCameraError.invalidFrame }
                var data = Data()
                for try await byte in bytes {
                    guard data.count < maximum else { throw StudioCameraError.invalidFrame }
                    data.append(byte)
                }
                return ReadResponse(data: data, response: response)
            }
            group.addTask {
                try await waitForReadDeadline(timeout)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
    private struct ArtifactTransfer: Decodable {
        let schema_version: Int
        let controller_id: UUID
        let artifact_id: UUID
        let sha256: String
        let byte_count: Int64
        let committed_bytes: Int64
        let chunk_bytes: Int
        let state: String
        let artifact: StudioControllerArtifact?
        func checked(id: UUID, sha: String, count: Int64, controller: UUID) throws -> Self {
            guard schema_version == 1, controller_id == controller, artifact_id == id, sha256 == sha,
                  byte_count == count, (0...count).contains(committed_bytes), chunk_bytes == 1_048_576,
                  ["creating", "uploading", "completed", "cancelled"].contains(state),
                  state != "completed" || (committed_bytes == count && artifact?.artifact_id == id &&
                    artifact?.sha256 == sha && artifact?.byte_count == count) else { throw StudioControllerError.changedArtifact }
            return self
        }
    }
    private func transferReply(_ request: URLRequest) async throws -> ArtifactTransfer {
        var request = request; request.timeoutInterval = 60
        let (stream, response) = try await uploadSession.bytes(for: request)
        defer { stream.task.cancel() }
        guard response.expectedContentLength <= 16_384 else { throw StudioControllerError.invalidResponse }
        var bytes = Data()
        for try await byte in stream {
            try Task.checkCancellation()
            guard bytes.count < 16_384 else { throw StudioControllerError.invalidResponse }
            bytes.append(byte)
        }
        if let http = response as? HTTPURLResponse, http.statusCode == 404 || http.statusCode == 405 {
            throw StudioRemoteStorageError.unavailable
        }
        return try decode(ArtifactTransfer.self, data: bytes, response: response, accepted: [200])
    }
    private static func transferInterrupted(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed].contains(error.code)
    }
    private func uploadChunked(file: URL, id: UUID, sha256: String, byteCount: Int64, progress: @escaping @Sendable (Int64) -> Void) async throws -> StudioControllerArtifact {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw StudioControllerError.changedArtifact }
        defer { Darwin.close(fd) }
        var original = stat()
        guard fstat(fd, &original) == 0, original.st_mode & S_IFMT == S_IFREG,
              original.st_size == byteCount, original.st_nlink == 1 else { throw StudioControllerError.changedArtifact }
        func unchanged() throws {
            var now = stat()
            guard fstat(fd, &now) == 0, now.st_size == original.st_size,
                  now.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
                  now.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
                  now.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
                  now.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else { throw StudioControllerError.changedArtifact }
        }
        let controller = (try await health()).controller_id
        let path = "v1/artifact-transfers/" + id.uuidString.lowercased()
        let cancelRequest = request(path + "/cancel", method: "POST"), cancellationSession = uploadSession
        // Best-effort owner cancellation affects only this unadmitted byte
        // session. A lost cleanup reply is safe: the server also expires idle
        // staging leases, retaining a tombstone and every printer ledger.
        defer {
            if Task.isCancelled {
                var cancel = cancelRequest; cancel.timeoutInterval = 10
                cancellationSession.sendBestEffort(cancel)
            }
        }
        let begin = try postJSON(path, ["sha256": sha256, "byte_count": byteCount])
        var receipt: ArtifactTransfer
        do { receipt = try await transferReply(begin) }
        catch {
            guard Self.transferInterrupted(error) else { throw error }
            // Byte manifests are idempotent; no printer operation is submitted.
            receipt = try await transferReply(begin)
        }
        receipt = try receipt.checked(id: id, sha: sha256, count: byteCount, controller: controller)
        progress(receipt.committed_bytes)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3600))
        while receipt.committed_bytes < byteCount {
            try Task.checkCancellation(); try unchanged()
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            guard receipt.state == "uploading" else { throw StudioControllerError.changedArtifact }
            let offset = receipt.committed_bytes
            let count = Int(min(Int64(receipt.chunk_bytes), byteCount - offset))
            var data = Data(count: count), consumed = 0
            while consumed < count {
                let n = data.withUnsafeMutableBytes { raw in
                    pread(fd, raw.baseAddress!.advanced(by: consumed), count - consumed, off_t(offset) + off_t(consumed))
                }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw StudioControllerError.changedArtifact }; consumed += n
            }
            try unchanged()
            var put = request(path + "/chunks/" + String(offset), method: "PUT")
            put.httpBody = data
            put.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            put.setValue(String(count), forHTTPHeaderField: "Content-Length")
            put.setValue(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), forHTTPHeaderField: "X-Chunk-SHA256")
            do { receipt = try await transferReply(put) }
            catch {
                guard Self.transferInterrupted(error) else { throw error }
                receipt = try await transferReply(request(path))
                receipt = try receipt.checked(id: id, sha: sha256, count: byteCount, controller: controller)
                guard receipt.committed_bytes == offset || receipt.committed_bytes == offset + Int64(count) else {
                    throw StudioControllerError.changedArtifact
                }
                if receipt.committed_bytes == offset { receipt = try await transferReply(put) }
            }
            receipt = try receipt.checked(id: id, sha: sha256, count: byteCount, controller: controller)
            guard receipt.committed_bytes == offset + Int64(count) else { throw StudioControllerError.invalidResponse }
            progress(receipt.committed_bytes)
        }
        try unchanged(); try Task.checkCancellation()
        if receipt.state != "completed" {
            let complete = request(path + "/complete", method: "POST")
            do { receipt = try await transferReply(complete) }
            catch {
                guard Self.transferInterrupted(error) else { throw error }
                receipt = try await transferReply(request(path))
                receipt = try receipt.checked(id: id, sha: sha256, count: byteCount, controller: controller)
                if receipt.state == "uploading" { receipt = try await transferReply(complete) }
            }
        }
        receipt = try receipt.checked(id: id, sha: sha256, count: byteCount, controller: controller)
        guard receipt.state == "completed", let artifact = receipt.artifact else { throw StudioControllerError.invalidResponse }
        return artifact
    }

    func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact {
        try await uploadForStorage(file: file, id: id, sha256: sha256, byteCount: byteCount, progress: { _ in })
    }
    func uploadForStorage(file: URL, id: UUID, sha256: String, byteCount: Int64,
                          progress: @escaping @Sendable (Int64) -> Void) async throws -> StudioControllerArtifact {
        activeRequests += 1; defer { activeRequests -= 1 }
        guard file.isFileURL, (1...1_073_741_824).contains(byteCount), sha256.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw StudioControllerError.changedArtifact }
        if byteCount > 30 * 1_048_576 {
            return try await uploadChunked(file: file, id: id, sha256: sha256, byteCount: byteCount, progress: progress)
        }
        var r = request("v1/artifacts/" + id.uuidString.lowercased(), method: "PUT")
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        r.setValue(String(byteCount), forHTTPHeaderField: "Content-Length")
        r.setValue(sha256, forHTTPHeaderField: "X-Artifact-SHA256")
        let (data, response) = try await uploadSession.upload(for: r, fromFile: file)
        let artifact = try decode(StudioControllerArtifact.self, data: data, response: response, accepted: [200, 201])
        guard artifact.artifact_id == id, artifact.sha256 == sha256, artifact.byte_count == byteCount else {
            throw StudioControllerError.changedArtifact
        }
        progress(byteCount)
        return artifact
    }
    private struct StorageEnvelope: Decodable { let operation: StudioRemoteStorageOperation }
    private struct StorageVoidEnvelope: Decodable {
        let operation_id: UUID
        let voided: Bool
        let operation: StudioRemoteStorageOperation?
    }
    func submitStorageOperation(_ value: StudioRemoteStorageRequest) async throws -> StudioRemoteStorageOperation {
        try await submitStorageOperation(value, scope: nil)
    }
    fileprivate func submitStorageOperation(_ value: StudioRemoteStorageRequest, scope: StudioPrinterScope?) async throws -> StudioRemoteStorageOperation {
        let r = try postJSON("v1/printer-storage/operations", value.body(), scope: scope)
        let response = try await boundedCameraRead(r, maximum: 262_144)
        let operation = try storageDecode(StorageEnvelope.self, response, accepted: [200, 201]).operation
        guard operation.matches(id: value.id, identity: value.identity, kind: value.kind) else { throw StudioControllerError.invalidResponse }
        return operation
    }
    func storageOperation(id: UUID) async throws -> StudioRemoteStorageOperation {
        try await storageOperation(id: id, scope: nil)
    }
    fileprivate func storageOperation(id: UUID, scope: StudioPrinterScope?) async throws -> StudioRemoteStorageOperation {
        let response = try await boundedCameraRead(printerRequest(Self.storagePath(id), scope: scope), maximum: 262_144)
        try scope?.verifyGET(response.response)
        let operation = try storageDecode(StorageEnvelope.self, response, accepted: [200]).operation
        guard operation.operation_id == id else { throw StudioControllerError.invalidResponse }
        return operation
    }
    func settleStorageOperation(id: UUID, identity: StudioFileTransferIdentity, acknowledge: Bool) async throws -> StudioRemoteStorageOperation? {
        try await settleStorageOperation(id: id, identity: identity, acknowledge: acknowledge, scope: nil)
    }
    fileprivate func settleStorageOperation(id: UUID, identity: StudioFileTransferIdentity, acknowledge: Bool, scope: StudioPrinterScope?) async throws -> StudioRemoteStorageOperation? {
        guard let controller = identity.controllerID, StudioControllerReviewValidation.digest(identity.printerSHA256) else { throw StudioControllerError.invalidIntent }
        let body: [String: Any] = ["controller_id": controller.uuidString.lowercased(), "session_id": identity.sessionID.uuidString.lowercased(),
                                  "printer_serial_sha256": identity.printerSHA256]
        let r = try postJSON(Self.storagePath(id) + (acknowledge ? "/acknowledge" : "/void"), body, scope: scope)
        let response = try await boundedCameraRead(r, maximum: 262_144)
        if acknowledge {
            let operation = try storageDecode(StorageEnvelope.self, response, accepted: [200]).operation
            guard operation.operation_id == id, operation.controller_id == controller,
                  operation.printer_serial_sha256 == identity.printerSHA256 else { throw StudioControllerError.invalidResponse }
            return operation
        }
        let value = try storageDecode(StorageVoidEnvelope.self, response, accepted: [200])
        guard value.operation_id == id, value.voided == (value.operation == nil) else { throw StudioControllerError.invalidResponse }
        if let operation = value.operation {
            guard operation.operation_id == id, operation.controller_id == controller,
                  operation.printer_serial_sha256 == identity.printerSHA256 else { throw StudioControllerError.invalidResponse }
        }
        return value.operation
    }
    private static func storagePath(_ id: UUID) -> String { "v1/printer-storage/operations/" + id.uuidString.lowercased() }
    private func storageDecode<T: Decodable>(_ type: T.Type, _ response: ReadResponse, accepted: Set<Int>) throws -> T {
        if let http = response.response as? HTTPURLResponse, let url = http.url,
           StudioControllerOrigin.matches(url, configuration.baseURL), http.statusCode == 409,
           response.data.count <= 4096, let json = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
           let error = json["error"] as? [String: Any], let code = error["code"] as? String,
           code.range(of: "^[a-z_]{1,80}$", options: .regularExpression) != nil { throw StudioRemoteStorageError.operation(code) }
        return try decode(type, data: response.data, response: response.response, accepted: accepted)
    }
    func storageContent(id: UUID, expected: StudioRemoteStorageOperation.File, to destination: URL,
                        progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        try await content(id: id, expected: expected, to: destination, resumeDirectory: nil, progress: progress)
    }
    func storageContentResuming(id: UUID, expected: StudioRemoteStorageOperation.File, to destination: URL, resumeDirectory: URL,
                               progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        try await content(id: id, expected: expected, to: destination, resumeDirectory: resumeDirectory, progress: progress)
    }
    fileprivate func content(id: UUID, expected: StudioRemoteStorageOperation.File, to destination: URL, resumeDirectory: URL?,
                         scope: StudioPrinterScope? = nil, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        activeRequests += 1; defer { activeRequests -= 1 }
        guard expected.valid, destination.isFileURL, !FileManager.default.fileExists(atPath: destination.path) else { throw StudioControllerError.invalidIntent }
        var r = try printerRequest(Self.storagePath(id) + "/content", scope: scope)
        r.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        // System container parents can use /var aliases. Resolve the parent,
        // but never follow an existing destination (including dangling links).
        var destinationInfo = stat()
        guard lstat(destination.path, &destinationInfo) < 0, errno == ENOENT else { throw StudioControllerError.invalidIntent }
        let canonicalDestination = destination.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(destination.lastPathComponent)
        let session = uploadSession, origin = configuration.baseURL, contentRequest = r
        let task = Task.detached(priority: .utility) {
            try await Self.receiveStorageContent(session: session, request: contentRequest, origin: origin,
                                                 expected: expected, destination: canonicalDestination, resumeDirectory: resumeDirectory, progress: progress)
        }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    /// Resume only this immutable receipt into the same destination. A private
    /// journal commits each MiB after fsync; cancellation preserves committed
    /// bytes, never starts or repeats a printer operation.
    nonisolated private static func receiveResumableStorageContent(session: StudioControllerRequestSession, request: URLRequest, origin: URL,
        expected: StudioRemoteStorageOperation.File, destination: URL, resumeDirectory: URL?,
        progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        guard let url = request.url, let operation = UUID(uuidString: url.deletingLastPathComponent().lastPathComponent),
              destination.standardizedFileURL == destination.resolvingSymlinksInPath().standardizedFileURL else {
            throw StudioControllerError.invalidIntent
        }
        let folder = resumeDirectory ?? destination.deletingLastPathComponent().appendingPathComponent(".studio-download-" + operation.uuidString.lowercased())
        guard folder.standardizedFileURL.path == folder.resolvingSymlinksInPath().path else { throw StudioControllerError.changedArtifact }
        try StudioRemoteDownloadJournal.privateDirectory(folder)
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw StudioControllerError.changedArtifact }
        defer { Darwin.close(directory) }
        var folderInfo = stat()
        guard fstat(directory, &folderInfo) == 0, folderInfo.st_uid == geteuid(), folderInfo.st_mode & 0o7777 == 0o700 else {
            throw StudioControllerError.changedArtifact
        }
        func regular(_ fd: Int32, maximum: Int64) throws -> stat {
            var info = stat()
            guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o7777 == 0o600,
                  info.st_size >= 0, info.st_size <= maximum else { throw StudioControllerError.changedArtifact }
            return info
        }
        let lease = openat(directory, "lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lease >= 0 else { throw StudioControllerError.changedArtifact }
        defer { Darwin.close(lease) }
        _ = try regular(lease, maximum: 0)
        guard flock(lease, LOCK_EX | LOCK_NB) == 0 else { throw StudioRemoteStorageError.busy }
        let identity: [String: Any] = ["version": 1, "operation": operation.uuidString.lowercased(),
            "sha256": expected.sha256, "size": expected.size,
            "destination": destination.lastPathComponent]
        func checkpoint(_ offset: Int64, _ digest: SHA256) throws {
            var copy = digest, value = identity
            value["committed"] = offset
            value["prefix_sha256"] = copy.finalize().map { String(format: "%02x", $0) }.joined()
            let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            guard data.count <= 4096 else { throw StudioControllerError.invalidIntent }
            let temporary = ".resume-" + UUID().uuidString
            let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw StudioControllerError.changedArtifact }
            defer { Darwin.close(fd); unlinkat(directory, temporary, 0) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: data); try handle.synchronize()
            var previous = stat()
            let found = fstatat(directory, "resume.json", &previous, AT_SYMLINK_NOFOLLOW)
            guard (found < 0 && errno == ENOENT) || (found == 0 && previous.st_mode & S_IFMT == S_IFREG &&
                previous.st_uid == geteuid() && previous.st_nlink == 1 && previous.st_mode & 0o7777 == 0o600) else {
                throw StudioControllerError.changedArtifact
            }
            guard renameat(directory, temporary, directory, "resume.json") == 0, fsync(directory) == 0 else {
                throw StudioControllerError.changedArtifact
            }
        }
        var committed: Int64 = 0, savedPrefix: String?
        let journal = openat(directory, "resume.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if journal >= 0 {
            defer { Darwin.close(journal) }
            let info = try regular(journal, maximum: 4096)
            let bytes = try FileHandle(fileDescriptor: journal, closeOnDealloc: false).read(upToCount: Int(info.st_size) + 1) ?? Data()
            guard let saved = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  Set(saved.keys) == Set(identity.keys).union(["committed", "prefix_sha256"]),
                  identity.allSatisfy({ key, value in String(describing: saved[key] ?? "") == String(describing: value) }),
                  let count = saved["committed"] as? NSNumber, CFGetTypeID(count) != CFBooleanGetTypeID(),
                  count.doubleValue == Double(count.int64Value), (0...expected.size).contains(count.int64Value),
                  let prefix = saved["prefix_sha256"] as? String, prefix.count == 64 else { throw StudioControllerError.changedArtifact }
            committed = count.int64Value; savedPrefix = prefix
        } else if errno != ENOENT { throw StudioControllerError.changedArtifact }
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (savedPrefix == nil ? O_CREAT | O_EXCL : 0)
        var fd = openat(directory, "bytes.part", flags, 0o600)
        if fd < 0, errno == EEXIST, savedPrefix == nil {
            fd = openat(directory, "bytes.part", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { throw StudioControllerError.changedArtifact }
        defer { Darwin.close(fd) }
        let info = try regular(fd, maximum: expected.size)
        guard info.st_size >= committed, savedPrefix != nil || info.st_size == 0 else { throw StudioControllerError.changedArtifact }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var digest = SHA256(), checked: Int64 = 0
        while checked < committed {
            try Task.checkCancellation()
            let data = try handle.read(upToCount: Int(min(65_536, committed - checked))) ?? Data()
            guard !data.isEmpty else { throw StudioControllerError.changedArtifact }
            digest.update(data: data); checked += Int64(data.count)
        }
        if let savedPrefix {
            let copy = digest
            guard copy.finalize().map({ String(format: "%02x", $0) }).joined() == savedPrefix else {
                throw StudioControllerError.changedArtifact
            }
        }
        guard ftruncate(fd, off_t(committed)) == 0 else { throw StudioControllerError.changedArtifact }
        try handle.seek(toOffset: UInt64(committed)); try handle.synchronize()
        try checkpoint(committed, digest)
        let free = try FileManager.default.attributesOfFileSystem(forPath: folder.path)[.systemFreeSize] as? NSNumber
        guard let free, free.int64Value > expected.size - committed + 64 * 1_048_576 else { throw StudioRemoteStorageError.storageSpace }
        progress(committed, expected.size)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3600))
        while committed < expected.size {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            let end = min(expected.size, committed + 1_048_576) - 1
            var range = request; range.timeoutInterval = 60
            range.setValue("bytes=\(committed)-\(end)", forHTTPHeaderField: "Range")
            let (stream, response) = try await session.bytes(for: range)
            defer { stream.task.cancel() }
            guard let http = response as? HTTPURLResponse, let received = http.url,
                  StudioControllerOrigin.matches(received, origin), received.path == url.path,
                  http.statusCode == 206, http.mimeType == "application/octet-stream",
                  http.expectedContentLength == end - committed + 1,
                  http.value(forHTTPHeaderField: "Content-Range") == "bytes \(committed)-\(end)/\(expected.size)",
                  http.value(forHTTPHeaderField: "X-Artifact-SHA256") == expected.sha256,
                  http.value(forHTTPHeaderField: "X-Storage-Operation-ID") == operation.uuidString.lowercased() else {
                throw StudioControllerError.invalidResponse
            }
            var chunk = Data(); chunk.reserveCapacity(Int(end - committed + 1))
            for try await byte in stream {
                try Task.checkCancellation()
                guard Int64(chunk.count) < end - committed + 1 else { throw StudioControllerError.invalidResponse }
                chunk.append(byte)
            }
            guard Int64(chunk.count) == end - committed + 1 else { throw StudioControllerError.invalidResponse }
            try handle.write(contentsOf: chunk); try handle.synchronize()
            digest.update(data: chunk); committed += Int64(chunk.count)
            try checkpoint(committed, digest); progress(committed, expected.size)
        }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == expected.sha256 else {
            throw StudioControllerError.changedArtifact
        }
        var named = stat()
        guard fstatat(directory, "bytes.part", &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_dev == info.st_dev, named.st_ino == info.st_ino, named.st_nlink == 1,
              named.st_size == expected.size else { throw StudioControllerError.changedArtifact }
        // Exclusive hard-link publication cannot overwrite a chosen path.
        guard linkat(directory, "bytes.part", AT_FDCWD, destination.path, 0) == 0 else {
            throw StudioControllerError.changedArtifact
        }
        unlinkat(directory, "bytes.part", 0); unlinkat(directory, "resume.json", 0)
        fsync(directory)
    }

    nonisolated private static func receiveStorageContent(session: StudioControllerRequestSession, request: URLRequest, origin: URL,
        expected: StudioRemoteStorageOperation.File, destination: URL, resumeDirectory: URL?,
        progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        if expected.size > 30 * 1_048_576 {
            return try await receiveResumableStorageContent(session: session, request: request, origin: origin,
                expected: expected, destination: destination, resumeDirectory: resumeDirectory, progress: progress)
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                let partial = destination.deletingLastPathComponent().appendingPathComponent(".storage-\(UUID()).part")
                defer { try? FileManager.default.removeItem(at: partial) }
                let (bytes, response) = try await session.bytes(for: request, maximumQueuedBytes: expected.size)
                defer { bytes.task.cancel() }
                guard let http = response as? HTTPURLResponse, let url = http.url,
                      StudioControllerOrigin.matches(url, origin), url.path == request.url?.path,
                      http.statusCode == 200, http.mimeType == "application/octet-stream",
                      http.expectedContentLength == expected.size,
                      http.value(forHTTPHeaderField: "X-Artifact-SHA256") == expected.sha256 else { throw StudioControllerError.invalidResponse }
                let descriptor = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard descriptor >= 0 else { throw StudioControllerError.changedArtifact }
                let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                defer { try? handle.close() }
                var digest = SHA256(), count: Int64 = 0, chunk = Data()
                chunk.reserveCapacity(65_536)
                for try await byte in bytes {
                    guard count < expected.size else { throw StudioControllerError.invalidResponse }
                    chunk.append(byte); count += 1
                    if chunk.count == 65_536 {
                        try Task.checkCancellation(); digest.update(data: chunk); try handle.write(contentsOf: chunk)
                        chunk.removeAll(keepingCapacity: true); progress(count, expected.size)
                    }
                }
                if !chunk.isEmpty { digest.update(data: chunk); try handle.write(contentsOf: chunk) }
                guard count == expected.size,
                      digest.finalize().map({ String(format: "%02x", $0) }).joined() == expected.sha256 else { throw StudioRemoteStorageError.changed }
                try Task.checkCancellation(); try handle.synchronize(); try handle.close()
                try FileManager.default.moveItem(at: partial, to: destination)
                progress(count, expected.size)
            }
            group.addTask { try await Task.sleep(for: .seconds(300)); throw URLError(.timedOut) }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }
    private struct BridgeJobEnvelope: Decodable { let job: StudioBridgePrintJob }
    private struct BridgeMappingEnvelope: Decodable { let mapping: StudioBridgeNozzleMappingResult }
    private func postJSON(_ path: String, _ body: [String: Any]?, scope: StudioPrinterScope? = nil) throws -> URLRequest {
        var r = try printerRequest(path, method: "POST", scope: scope)
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) } ?? Data()
        guard data.count <= 65_536 else { throw StudioControllerError.invalidIntent }
        r.httpBody = data
        r.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
        if body != nil { r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }
    func submitBridgePrint(_ body: [String: Any]) async throws -> StudioBridgePrintJob {
        let (data, response) = try await trackedData(for: try postJSON("v1/bridge-prints", body))
        return try decode(BridgeJobEnvelope.self, data: data, response: response, accepted: [200, 201]).job
    }
    func bridgePrint(id: UUID) async throws -> StudioBridgePrintJob {
        try await get(BridgeJobEnvelope.self, path: "v1/bridge-prints/" + id.uuidString.lowercased()).job
    }
    func acknowledgeBridgePrint(id: UUID) async throws -> StudioBridgePrintJob {
        let (data, response) = try await trackedData(for: try postJSON("v1/bridge-prints/" + id.uuidString.lowercased() + "/acknowledge", nil))
        return try decode(BridgeJobEnvelope.self, data: data, response: response, accepted: [200]).job
    }
    func bridgeNozzleMapping(_ body: [String: Any]) async throws -> StudioBridgeNozzleMappingResult {
        var r = try postJSON("v1/bridge-prints/nozzle-mapping", body)
        r.timeoutInterval = 30
        let (data, response) = try await trackedData(for: r)
        return try decode(BridgeMappingEnvelope.self, data: data, response: response, accepted: [200]).mapping
    }
    func submit(_ value: StudioControllerRequest) async throws -> StudioControllerJob {
        guard value.hasValidDispatchMode, value.kind == .print ? value.hasFrozenPrintReference : value.print_review == nil else {
            throw StudioControllerError.invalidIntent
        }
        var r = request("v1/jobs", method: "POST")
        r.httpBody = try StudioControllerCoding.encoder().encode(value)
        guard let body = r.httpBody, body.count <= 65_536 else { throw StudioControllerError.invalidIntent }
        r.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await trackedData(for: r)
        guard data.count <= 1_048_576 else { throw StudioControllerError.invalidResponse }
        if value.mode == "guarded_dispatch", let http = response as? HTTPURLResponse, [200, 201].contains(http.statusCode) {
            try validateReviewJSONNumbers(data, allowProcessStart: true)
        }
        let job = try decode(JobEnvelope.self, data: data, response: response, accepted: [200, 201]).job
        guard job.matches(value) else { throw StudioControllerError.invalidResponse }
        return job
    }
    /// JSONDecoder can coerce 1.0 to Int64. The review schema contains no
    /// floating-point fields; reject those tokens before typed decoding.
    private func validateReviewJSONNumbers(_ data: Data, allowProcessStart: Bool = false) throws {
        var visited = 0
        func walk(_ value: Any, depth: Int, key: String? = nil) throws {
            visited += 1
            guard depth <= 32, visited <= 10_000 else { throw StudioControllerError.invalidResponse }
            if let number = value as? NSNumber {
                guard !["f", "d"].contains(String(cString: number.objCType)) || (allowProcessStart && key == "process_started_at")
                else { throw StudioControllerError.invalidResponse }
            } else if let object = value as? [String: Any] {
                for (key, child) in object { try walk(child, depth: depth + 1, key: key) }
            } else if let array = value as? [Any] {
                for child in array { try walk(child, depth: depth + 1) }
            }
        }
        do { try walk(JSONSerialization.jsonObject(with: data), depth: 0) }
        catch { throw StudioControllerError.invalidResponse }
    }
    func printReviewContract() async throws -> StudioControllerPrintReviewContract {
        let value = try await get(StudioControllerPrintReviewContract.self, path: "v1/contracts/print-review")
        guard value.schema_version == 1, value.review_supported else { throw StudioControllerError.incompatibleAPI }
        // Negotiation never enables Print, even if a remote controller advertises it.
        return value
    }
    func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview {
        guard intent.isValid else { throw StudioControllerError.invalidIntent }
        var r = request("v1/print-reviews", method: "POST")
        // Only this nonphysical observation can wait for bounded worker setup
        // and navigation. Command submission keeps the normal session budget.
        r.timeoutInterval = 40
        let body = try StudioControllerCoding.encoder().encode(intent)
        guard body.count <= 65_536 else { throw StudioControllerError.invalidIntent }
        r.httpBody = body; r.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await trackedData(for: r)
        guard data.count <= 65_536 else { throw StudioControllerError.invalidResponse }
        try validateReviewJSONNumbers(data)
        let review = try decode(ReviewEnvelope.self, data: data, response: response, accepted: [201]).review
        guard review.matches(intent) else { throw StudioControllerError.invalidResponse }
        return review
    }
    func printReview(id: UUID) async throws -> StudioControllerPrintReview {
        let (data, response) = try await trackedData(for: request("v1/print-reviews/" + id.uuidString.lowercased()))
        guard data.count <= 65_536 else { throw StudioControllerError.invalidResponse }
        try validateReviewJSONNumbers(data)
        let review = try decode(ReviewEnvelope.self, data: data, response: response, accepted: [200]).review
        guard review.reviewID == id else { throw StudioControllerError.invalidResponse }
        return review
    }
    func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference,
                                   clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh {
        guard intent.isValid, approved.isValid else { throw StudioControllerError.invalidIntent }
        var fields = try StudioControllerCoding.decoder().decode([String: StudioControllerValue].self,
            from: StudioControllerCoding.encoder().encode(intent))
        fields["approved_review"] = .object(["schema_version": .integer(1),
            "review_id": .string(approved.review_id.uuidString.lowercased()), "review_sha256": .string(approved.review_sha256)])
        fields["client_instance_id"] = .string(clientInstanceID.uuidString.lowercased())
        let body = try StudioControllerCoding.encoder().encode(fields)
        guard body.count <= 65_536 else { throw StudioControllerError.invalidIntent }
        var r = request("v1/print-reviews", method: "POST"); r.timeoutInterval = 40
        r.httpBody = body; r.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // One nonphysical observation. Lost replies are never retried here.
        let (data, response) = try await trackedData(for: r)
        guard data.count <= 65_536 else { throw StudioControllerError.invalidResponse }
        try validateReviewJSONNumbers(data)
        let value = try decode(StudioControllerPrintReviewRefresh.self, data: data, response: response, accepted: [201])
        guard value.review.matches(intent), value.review.reference == approved else { throw StudioControllerError.invalidResponse }
        return value
    }
    private struct TaskControlEnvelope: Decodable { let control: StudioControllerTaskControlJob }
    func submitTaskControl(_ control: StudioControllerTaskControlRequest) async throws -> StudioControllerTaskControlJob {
        let body = try StudioControllerCoding.encoder().encode(control)
        var r = request("v1/task-controls", method: "POST"); r.httpBody = body
        r.setValue(String(body.count), forHTTPHeaderField: "Content-Length"); r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Persisted by the store before this one POST. Never retry an input.
        let (data, response) = try await trackedData(for: r)
        guard data.count <= 65_536 else { throw StudioControllerError.invalidResponse }
        let value = try decode(TaskControlEnvelope.self, data: data, response: response, accepted: [200, 201]).control
        guard value.request == control else { throw StudioControllerError.invalidResponse }; return value
    }
    func taskControl(id: UUID) async throws -> StudioControllerTaskControlJob {
        let (data, response) = try await trackedData(for: request("v1/task-controls/" + id.uuidString.lowercased()))
        guard data.count <= 65_536 else { throw StudioControllerError.invalidResponse }
        let value = try decode(TaskControlEnvelope.self, data: data, response: response, accepted: [200]).control
        guard value.request.id == id else { throw StudioControllerError.invalidResponse }; return value
    }

    func authorizePrint(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReview,
                        clientInstanceID: UUID) async throws -> StudioControllerPrintAuthorization {
        guard intent.isValid, approved.matches(intent), approved.reference.isValid,
              approved.pairedClientID == nil || approved.pairedClientID == clientInstanceID else { throw StudioControllerError.invalidIntent }
        var fields = try StudioControllerCoding.decoder().decode([String: StudioControllerValue].self,
            from: StudioControllerCoding.encoder().encode(intent))
        fields["approved_review"] = .object(["schema_version": .integer(1),
            "review_id": .string(approved.reviewID.uuidString.lowercased()), "review_sha256": .string(approved.reference.review_sha256)])
        fields["client_instance_id"] = .string(clientInstanceID.uuidString.lowercased())
        fields["mode"] = .string("guarded_dispatch")
        let body = try StudioControllerCoding.encoder().encode(fields)
        guard body.count <= 65_536 else { throw StudioControllerError.invalidIntent }
        var r = request("v1/print-authorizations", method: "POST")
        r.httpBody = body; r.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // One fast owner check. This neither re-observes the app nor sends to
        // the printer; a lost reply is never automatically retried.
        let (data, response) = try await trackedData(for: r)
        guard data.count <= 65_536 else { throw StudioControllerError.invalidResponse }
        try validateReviewJSONNumbers(data)
        let value = try decode(StudioControllerPrintAuthorization.self, data: data, response: response, accepted: [201])
        guard value.review == approved else { throw StudioControllerError.invalidResponse }
        if let authorization = value.dispatchAuthorization {
            guard authorization.matches(intent, review: approved, stageRequestID: authorization.stageRequestID,
                                        clientInstanceID: clientInstanceID) else { throw StudioControllerError.invalidResponse }
        }
        return value
    }

    func confirmPrint(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReview,
                      clientInstanceID: UUID, requestID: UUID, stageRequestID: UUID, confirmedAt: Date) async throws -> StudioControllerPrintAuthorization {
        guard intent.isValid, approved.matches(intent), approved.reference.isValid,
              approved.pairedClientID == nil || approved.pairedClientID == clientInstanceID else { throw StudioControllerError.invalidIntent }
        var fields = try StudioControllerCoding.decoder().decode([String: StudioControllerValue].self,
            from: StudioControllerCoding.encoder().encode(intent))
        fields["approved_review"] = .object(["schema_version": .integer(1),
            "review_id": .string(approved.reviewID.uuidString.lowercased()), "review_sha256": .string(approved.reference.review_sha256)])
        fields["client_instance_id"] = .string(clientInstanceID.uuidString.lowercased())
        fields["mode"] = .string("guarded_dispatch")
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        fields["confirmation"] = .object([
            "schema_version": .integer(2), "source": .string("paired_native_print_confirmation"),
            "readiness_id": .string(requestID.uuidString.lowercased()), "intended_request_id": .string(requestID.uuidString.lowercased()),
            "client_instance_id": .string(clientInstanceID.uuidString.lowercased()),
            "controller_id": .string(intent.controller_id.uuidString.lowercased()), "session_id": .string(intent.session_id.uuidString.lowercased()),
            "printer_id": .string(intent.printer_id), "stage_request_id": .string(stageRequestID.uuidString.lowercased()),
            "print_review": fields["approved_review"]!, "confirmed_at": .string(formatter.string(from: confirmedAt)),
            "expires_at": .string(formatter.string(from: confirmedAt.addingTimeInterval(30))), "user_confirmed": .bool(true)])
        let body = try StudioControllerCoding.encoder().encode(fields)
        guard body.count <= 65_536 else { throw StudioControllerError.invalidIntent }
        var r = request("v1/print-confirmations", method: "POST")
        r.httpBody = body; r.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Called only after final Print. No file grant or automatic retry.
        // A returned permission still does not mean the printer started.
        let (data, response) = try await trackedData(for: r)
        guard data.count <= 65_536 else { throw StudioControllerError.invalidResponse }
        try validateReviewJSONNumbers(data)
        let value = try decode(StudioControllerPrintAuthorization.self, data: data, response: response, accepted: [201])
        guard value.review == approved else { throw StudioControllerError.invalidResponse }
        guard value.dispatchAuthorization?.intendedRequestID == requestID else { throw StudioControllerError.invalidResponse }
        if let authorization = value.dispatchAuthorization {
            guard authorization.matches(intent, review: approved, stageRequestID: authorization.stageRequestID,
                                        clientInstanceID: clientInstanceID) else { throw StudioControllerError.invalidResponse }
        }
        return value
    }
    func acknowledgePrint(id: UUID, confirmation: StudioControllerPrintAcknowledgment) async throws -> StudioControllerJob {
        var r = request("v1/jobs/" + id.uuidString.lowercased() + "/print-acknowledgment", method: "POST")
        r.httpBody = try StudioControllerCoding.encoder().encode(confirmation)
        r.setValue(String(r.httpBody!.count), forHTTPHeaderField: "Content-Length")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await trackedData(for: r)
        let job = try decode(JobEnvelope.self, data: data, response: response, accepted: [200]).job
        guard job.id == id, job.print_resolution?.matches(job) == true,
              job.print_resolution?.receiptID == confirmation.acknowledgment_id
        else { throw StudioControllerError.invalidResponse }
        return job
    }

    /// One explicit review POST. Ambiguous replies are never retried here.
    func acknowledgeMotion(_ confirmation: StudioControllerMotionAcknowledgment) async throws -> StudioControllerMotionAcknowledgmentResponse {
        guard confirmation.context.review.isValid else { throw StudioControllerError.invalidIntent }
        let id = confirmation.context.review.job_id
        var r = request("v1/jobs/" + id.uuidString.lowercased() + "/motion-acknowledgment", method: "POST")
        r.httpBody = try StudioControllerCoding.encoder().encode(confirmation)
        r.setValue(String(r.httpBody!.count), forHTTPHeaderField: "Content-Length")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await trackedData(for: r)
        guard data.count <= 16_384 else { throw StudioControllerError.invalidResponse }
        if (response as? HTTPURLResponse)?.statusCode == 200 { try validateReviewJSONNumbers(data) }
        let value = try decode(StudioControllerMotionAcknowledgmentResponse.self, data: data, response: response, accepted: [200])
        guard value.matches(confirmation) else { throw StudioControllerError.invalidResponse }
        return value
    }

    func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob {
        struct Context: Encodable {
            let controller_id: UUID
            let session_id: UUID
            let printer_id: String
        }
        var r = request("v1/jobs/" + id.uuidString.lowercased() + "/reconcile", method: "POST")
        r.httpBody = try StudioControllerCoding.encoder().encode(Context(controller_id: controllerID, session_id: sessionID, printer_id: printerID))
        r.setValue(String(r.httpBody!.count), forHTTPHeaderField: "Content-Length")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // This schedules inspection only. It never resubmits /v1/jobs or uploads.
        let (data, response) = try await trackedData(for: r)
        let job = try decode(JobEnvelope.self, data: data, response: response, accepted: [200, 202]).job
        guard job.id == id, job.kind == .preparePrint, job.printer_id == printerID,
              job.state == .uncertain || job.state == .succeeded else { throw StudioControllerError.invalidResponse }
        return job
    }
    func acknowledgeChamberLight(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerLampAcknowledgmentResponse {
        guard !printerID.isEmpty, printerID.utf8.count <= 128 else { throw StudioControllerError.invalidIntent }
        let context = StudioControllerLampAcknowledgmentContext(controller_id: controllerID, session_id: sessionID, printer_id: printerID)
        var r = request("v1/jobs/" + id.uuidString.lowercased() + "/chamber-light-acknowledgment", method: "POST")
        r.httpBody = try StudioControllerCoding.encoder().encode(context)
        r.setValue(String(r.httpBody!.count), forHTTPHeaderField: "Content-Length")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await trackedData(for: r)
        guard data.count <= 1_048_576 else { throw StudioControllerError.invalidResponse }
        if (response as? HTTPURLResponse)?.statusCode == 200 { try validateReviewJSONNumbers(data) }
        let value = try decode(StudioControllerLampAcknowledgmentResponse.self, data: data, response: response, accepted: [200])
        guard value.matches(id: id, context: context) else { throw StudioControllerError.invalidResponse }
        return value
    }
    func job(id: UUID) async throws -> StudioControllerJob {
        let (data, response) = try await trackedData(for: request("v1/jobs/" + id.uuidString.lowercased()))
        guard data.count <= 1_048_576 else { throw StudioControllerError.invalidResponse }
        if (response as? HTTPURLResponse)?.statusCode == 200,
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let job = root["job"] as? [String: Any], job["mode"] != nil || job["dispatch_authorization"] != nil || job["lamp_acknowledgment"] != nil {
            try validateReviewJSONNumbers(data, allowProcessStart: true)
        }
        let job = try decode(JobEnvelope.self, data: data, response: response, accepted: [200]).job
        guard job.id == id else { throw StudioControllerError.invalidResponse }
        return job
    }
}

// MARK: - Printing through the Mac's LAN link (/v1/lan-prints)

extension StudioControllerClient {
    private struct LanJobEnvelope: Decodable { let job: StudioLanPrintJob }
    private struct LanSubmitEnvelope: Decodable { let job: StudioLanPrintJob; let created: Bool? }
    private struct LanVoidEnvelope: Decodable { let voided: Bool?; let job: StudioLanPrintJob? }
    private struct LanMappingEnvelope: Decodable { let mapping: StudioLanNozzleMapping }

    /// Answers that prove the controller handled nothing: it refused before
    /// reading or recording the request.
    static let lanPrintRefusalStatuses: Set<Int> = [400, 401, 403, 404, 405, 408, 409, 411, 413, 415, 422, 429]

    private static func lanPath(_ id: UUID, _ suffix: String = "") -> String {
        "v1/lan-prints/" + id.uuidString.lowercased() + suffix
    }

    /// The one print POST. The caller has recorded the job as `submitting`
    /// first. A lost, late or unreadable answer is thrown as is (unknown
    /// outcome); nothing here retries or replays it.
    func submitLanPrint(_ submission: StudioLanPrintSubmission) async throws -> StudioLanPrintReceipt {
        try await submitLanPrint(submission, scope: nil)
    }
    fileprivate func submitLanPrint(_ submission: StudioLanPrintSubmission, scope: StudioPrinterScope?) async throws -> StudioLanPrintReceipt {
        let r: URLRequest
        do { r = try postJSON("v1/lan-prints", submission.body(), scope: scope) } catch { throw StudioLanPrintFailure.notSent }
        let (data, response) = try await trackedData(for: r)
        let reply = try lanPrintDecode(LanSubmitEnvelope.self, data: data, response: response, accepted: [200, 201, 202])
        guard reply.job.job_id == submission.jobID else { throw StudioControllerError.invalidResponse }
        let created = reply.created ?? ((response as? HTTPURLResponse)?.statusCode != 200)
        return StudioLanPrintReceipt(job: reply.job, created: created)
    }

    /// Read-only. 404 is `StudioControllerError.notFound`: the Mac has no row.
    func lanPrint(id: UUID) async throws -> StudioLanPrintJob {
        try await lanPrint(id: id, scope: nil)
    }
    fileprivate func lanPrint(id: UUID, scope: StudioPrinterScope?) async throws -> StudioLanPrintJob {
        let job = try await get(LanJobEnvelope.self, path: Self.lanPath(id), scope: scope).job
        guard job.job_id == id else { throw StudioControllerError.invalidResponse }
        return job
    }

    /// Tombstone for a job whose POST answer was lost and the Mac has no row
    /// for. Only an explicit `voided: true` (and no job) clears it.
    func voidLanPrint(id: UUID) async throws -> StudioLanPrintVoidOutcome {
        try await voidLanPrint(id: id, scope: nil)
    }
    fileprivate func voidLanPrint(id: UUID, scope: StudioPrinterScope?) async throws -> StudioLanPrintVoidOutcome {
        let (data, response) = try await trackedData(for: try postJSON(Self.lanPath(id, "/void"), nil, scope: scope))
        let reply = try lanPrintDecode(LanVoidEnvelope.self, data: data, response: response, accepted: [200])
        if let job = reply.job {
            guard job.job_id == id else { throw StudioControllerError.invalidResponse }
            return .job(job)
        }
        guard reply.voided == true else { throw StudioControllerError.invalidResponse }
        return .voided
    }

    /// The owner checked the printer. Only sets the Mac's flag; never replays.
    func acknowledgeLanPrint(id: UUID) async throws -> StudioLanPrintJob {
        try await acknowledgeLanPrint(id: id, scope: nil)
    }
    fileprivate func acknowledgeLanPrint(id: UUID, scope: StudioPrinterScope?) async throws -> StudioLanPrintJob {
        let (data, response) = try await trackedData(for: try postJSON(Self.lanPath(id, "/acknowledge"), ["checked": true], scope: scope))
        let job = try lanPrintDecode(LanJobEnvelope.self, data: data, response: response, accepted: [200]).job
        guard job.job_id == id else { throw StudioControllerError.invalidResponse }
        return job
    }

    /// The read-only hotend query (`get_auto_nozzle_mapping`), asked by the
    /// Mac on its own LAN session. `body` is the query without `command`.
    func lanNozzleMapping(requestID: UUID, body: [String: Any]) async throws -> StudioLanNozzleMapping {
        try await lanNozzleMapping(requestID: requestID, body: body, scope: nil)
    }
    fileprivate func lanNozzleMapping(requestID: UUID, body: [String: Any], scope: StudioPrinterScope?) async throws -> StudioLanNozzleMapping {
        var r = try postJSON("v1/lan-prints/nozzle-mapping", ["request_id": requestID.uuidString.lowercased(), "body": body], scope: scope)
        r.timeoutInterval = 30
        let (data, response) = try await trackedData(for: r)
        let value = try lanPrintDecode(LanMappingEnvelope.self, data: data, response: response, accepted: [200]).mapping
        guard value.request_id == requestID else { throw StudioControllerError.invalidResponse }
        return value
    }

    /// Like `decode`, but keeps the controller's error code so a refusal
    /// (nothing recorded) can be told apart from an unknown outcome.
    private func lanPrintDecode<T: Decodable>(_ type: T.Type, data: Data, response: URLResponse, accepted: Set<Int>) throws -> T {
        guard let http = response as? HTTPURLResponse, let url = http.url,
              StudioControllerOrigin.matches(url, configuration.baseURL) else { throw StudioControllerError.invalidResponse }
        guard accepted.contains(http.statusCode) else {
            var code: String?
            if data.count <= 4096, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = object["error"] as? [String: Any], let value = error["code"] as? String,
               value.range(of: "^[a-z_]{1,80}$", options: .regularExpression) != nil { code = value }
            Self.recordIsolatedTransportEvent("response", path: url.path, status: http.statusCode, code: code)
            if Self.lanPrintRefusalStatuses.contains(http.statusCode) {
                throw StudioLanPrintFailure.refused(status: http.statusCode, code: code)
            }
            if (500...599).contains(http.statusCode) { throw StudioLanPrintFailure.serverError(status: http.statusCode, code: code) }
            throw StudioControllerError.unavailable
        }
        Self.recordIsolatedTransportEvent("response", path: url.path, status: http.statusCode)
        guard data.count <= 1_048_576, http.mimeType?.lowercased() == "application/json" else { throw StudioControllerError.invalidResponse }
        do { return try StudioControllerCoding.decoder().decode(type, from: data) }
        catch {
            Self.recordIsolatedTransportEvent("decode_failed", path: url.path, status: http.statusCode)
            throw StudioControllerError.invalidResponse
        }
    }
}

class StudioControllerSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    let configuration: StudioControllerConfiguration
    let proxyHost: String?
    let verification: StudioControllerPeerVerification
    init(configuration: StudioControllerConfiguration, proxyHost: String? = nil,
         verification: StudioControllerPeerVerification = .init()) {
        self.configuration = configuration; self.proxyHost = proxyHost; self.verification = verification
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let proxyHost, StudioControllerOrigin.hostsMatch(challenge.protectionSpace.host, proxyHost) {
            // Public relay identity uses ordinary system trust. This branch
            // cannot accept the distinct private controller's pinned identity.
            completionHandler(.performDefaultHandling, nil); return
        }
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              StudioControllerOrigin.hostsMatch(challenge.protectionSpace.host, configuration.baseURL.host),
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        let accepted = StudioControllerTrust.evaluate(trust, configuration: configuration)
        verification.record(accepted: accepted)
        guard accepted else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never forward the bearer token or replay an actuation at another URL.
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            urlSession(session, didReceive: challenge, completionHandler: completionHandler)
        } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
}
