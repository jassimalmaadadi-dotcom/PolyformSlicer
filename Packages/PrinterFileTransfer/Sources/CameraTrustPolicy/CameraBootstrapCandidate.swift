import CryptoKit
import Darwin
import Foundation
import Security

public enum CameraPolicyError: String, Error {
    case invalidSelection, invalidClock, invalidVendorBundle, sourceChainRejected
    case malformedCertificate, certificateTime, certificateConstraints, certificatePurpose
    case weakOrUnsupportedAlgorithm, unhandledCriticalExtension, identityMismatch, keyMismatch
    case inactiveSource, bindingChanged, candidateExpired, candidateConsumedOrInvalidated
}

/// Caller-supplied routing/selection context, not authenticated endpoint metadata.
/// This first experimental profile deliberately accepts numeric IPv4 + port 322 only.
public struct CameraSelection: Equatable {
    public let serial: String
    public let ip: String
    public let port: UInt16
    public let generation: UUID

    public init(serial: String, ip: String, port: UInt16 = 322, generation: UUID) throws {
        guard CameraCertificateProfile.validSerial(serial), port == 322 else { throw CameraPolicyError.invalidSelection }
        var address = in_addr()
        guard ip.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { throw CameraPolicyError.invalidSelection }
        var result = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &result, socklen_t(result.count)) != nil else { throw CameraPolicyError.invalidSelection }
        let normalized = String(cString: result)
        guard normalized == ip else { throw CameraPolicyError.invalidSelection }
        self.serial = serial
        self.ip = normalized
        self.port = port
        self.generation = generation
    }
}

public struct CameraPolicyInstant {
    public let wall: Date
    public let monotonic: TimeInterval
    public init(wall: Date = Date(), monotonic: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.wall = wall
        self.monotonic = monotonic
    }
}

/// Certificate/profile match only. Intentionally has no `authenticated`,
/// `trustedTLS` or `credentialsAllowed` property. No public constructor.
public struct CameraCertificateEligibility {
    public let cameraPKIValidated = false
    public let cameraTLSProofVerified = false
    public let freshMQTTMetadataVerified = false
    public let transportLifecycleVerified = false
    public let canonicalSPKIMatched = true
    public let boundSelection: CameraSelection
    public let expiresAt: Date
    public let monotonicDeadline: TimeInterval
}

/// Pure experimental policy state, NEVER a networking authorization token.
/// Value copies cannot enforce single-use across threads: production integration
/// must own one instance on one actor/serial queue and bind its TLS callbacks.
public struct CameraBootstrapCandidate {
    public static let policyVersion = "experimental-mqtt-camera-spki-v1"
    public static let maximumAcquisitionSeconds: TimeInterval = 60
    public static let vendorBundleSHA256 = "36f2bcee347ec7adce719b5fd350099591a4d3d0ec4e039c7019890d78e152a0"
    private let sourceSPKI: Data
    private let selection: CameraSelection
    private let created: CameraPolicyInstant
    private let sourceExpires: Date
    private var active = true

    private init(sourceSPKI: Data, selection: CameraSelection, created: CameraPolicyInstant, sourceExpires: Date) {
        self.sourceSPKI = sourceSPKI
        self.selection = selection
        self.created = created
        self.sourceExpires = sourceExpires
    }

    /// Validates supplied source certificate bytes against only the unchanged
    /// vendor bundle. This proves certificate eligibility, NOT fresh MQTT TLS
    /// possession or certificate provenance. Live transport must establish both.
    public static func makeVendorCandidate(sourceDER: [Data], selection: CameraSelection,
                                           at instant: CameraPolicyInstant = .init()) throws -> Self {
        #if os(macOS)
        let data = try PrinterTrustResources.bundledData()
        #else
        let url = Bundle.module.url(forResource: "printer", withExtension: "cer")
        guard let url, let data = try? Data(contentsOf: url) else { throw CameraPolicyError.invalidVendorBundle }
        #endif
        return try makeCandidate(sourceDER: sourceDER, selection: selection,
                                 anchors: vendorAnchors(data), at: instant)
    }

    /// Internal injection point for public synthetic fixture roots only. The CLI
    /// and public API cannot replace the production anchor set.
    static func makeCandidate(sourceDER: [Data], selection: CameraSelection,
                              anchors: [SecCertificate], at instant: CameraPolicyInstant) throws -> Self {
        let (profile, expires) = try validatedProfile(sourceDER: sourceDER, selection: selection,
                                                      anchors: anchors, at: instant)
        return Self(sourceSPKI: profile.spkiDER, selection: selection, created: instant, sourceExpires: expires)
    }

    // Full native verification always precedes profile checks. The FTPS-only
    // issuer pin is never supplied by the camera candidate path.
    static func validatedProfile(sourceDER: [Data], selection: CameraSelection,
                                 anchors: [SecCertificate], at instant: CameraPolicyInstant,
                                 ftpsV1Issuer: String? = nil) throws -> (CameraCertificateProfile.Leaf, Date) {
        guard instant.monotonic.isFinite, instant.monotonic >= 0,
              instant.wall.timeIntervalSince1970.isFinite else { throw CameraPolicyError.invalidClock }
        guard !sourceDER.isEmpty, sourceDER.count <= 16, !anchors.isEmpty else { throw CameraPolicyError.sourceChainRejected }
        let native = try sourceDER.map { der -> SecCertificate in
            guard der.count <= 65_536, let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
                throw CameraPolicyError.malformedCertificate
            }
            return certificate
        }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(native as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust,
              SecTrustSetAnchorCertificates(trust, anchors as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetVerifyDate(trust, instant.wall as CFDate) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let anchor = chain.last else { throw CameraPolicyError.sourceChainRejected }
        let finalDER = SecCertificateCopyData(anchor) as Data
        guard anchors.contains(where: { SecCertificateCopyData($0) as Data == finalDER }),
              let leaf = chain.first, SecCertificateCopyData(leaf) as Data == sourceDER[0] else {
            throw CameraPolicyError.sourceChainRejected
        }
        return try CameraCertificateProfile.evaluatedSourceChain(chain, serial: selection.serial, at: instant.wall,
                                                                  ftpsV1Issuer: ftpsV1Issuer)
    }

    public mutating func invalidate() { active = false }

    /// Every attempt consumes this state even on rejection. There is no camera
    /// key-learning path. Reconnecting/rotation requires a new validated source.
    public mutating func evaluateCamera(leafDER: Data, currentSelection: CameraSelection,
                                        sourceStillActive: Bool,
                                        at instant: CameraPolicyInstant = .init()) throws -> CameraCertificateEligibility {
        guard active else { throw CameraPolicyError.candidateConsumedOrInvalidated }
        active = false
        guard sourceStillActive else { throw CameraPolicyError.inactiveSource }
        guard currentSelection == selection else { throw CameraPolicyError.bindingChanged }
        guard instant.monotonic.isFinite, instant.monotonic >= created.monotonic,
              instant.wall.timeIntervalSince1970.isFinite, instant.wall >= created.wall else {
            throw CameraPolicyError.invalidClock
        }
        let deadline = created.monotonic + Self.maximumAcquisitionSeconds
        let wallDeadline = min(sourceExpires, created.wall.addingTimeInterval(Self.maximumAcquisitionSeconds))
        guard instant.monotonic < deadline, instant.wall < wallDeadline else { throw CameraPolicyError.candidateExpired }
        let camera = try CameraCertificateProfile.leaf(leafDER, serial: selection.serial, at: instant.wall)
        guard camera.spkiDER == sourceSPKI else { throw CameraPolicyError.keyMismatch }
        return CameraCertificateEligibility(boundSelection: selection,
                                            expiresAt: min(wallDeadline, camera.notAfter),
                                            monotonicDeadline: deadline)
    }

    static func vendorAnchors(_ data: Data) throws -> [SecCertificate] {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == vendorBundleSHA256, data.count <= 65_536,
              let text = String(data: data, encoding: .utf8) else { throw CameraPolicyError.invalidVendorBundle }
        var encoded: String?
        var result: [SecCertificate] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line == "-----BEGIN CERTIFICATE-----" {
                guard encoded == nil else { throw CameraPolicyError.invalidVendorBundle }
                encoded = ""
            } else if line == "-----END CERTIFICATE-----" {
                guard let body = encoded, let der = Data(base64Encoded: body),
                      let cert = SecCertificateCreateWithData(nil, der as CFData) else { throw CameraPolicyError.invalidVendorBundle }
                result.append(cert)
                encoded = nil
            } else {
                guard encoded != nil, line.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                    (48...57).contains($0) || $0 == 43 || $0 == 47 || $0 == 61 }) else { throw CameraPolicyError.invalidVendorBundle }
                encoded?.append(line)
            }
        }
        guard encoded == nil, result.count == 5 else { throw CameraPolicyError.invalidVendorBundle }
        return result
    }
}
