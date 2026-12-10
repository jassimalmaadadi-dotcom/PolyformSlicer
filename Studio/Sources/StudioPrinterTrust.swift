import CryptoKit
import Foundation
import Network
import Security

/// Trust for the printer's local TLS service, independent of its current IP address.
/// This is transport identity verification, not authorization to control the printer.
enum StudioPrinterTrust {
    enum TrustError: LocalizedError {
        case invalidSerial
        case missingAnchors
        case invalidAnchors

        var errorDescription: String? {
            switch self {
            case .invalidSerial:
                return "Enter the printer's serial number exactly as shown on the printer."
            case .missingAnchors:
                return "The printer certificate bundle is missing. Reinstall this version of Polyform Slicer."
            case .invalidAnchors:
                return "The printer certificate bundle is invalid. Reinstall this version of Polyform Slicer."
            }
        }
    }

    // Unchanged resources/cert/printer.cer from the pinned Bambu Studio source.
    // Update this digest only with a reviewed vendor resource/source revision.
    static let vendorAnchorsSHA256 = "36f2bcee347ec7adce719b5fd350099591a4d3d0ec4e039c7019890d78e152a0"
    private static let verificationQueue = DispatchQueue(label: "org.polyform.Studio.printer-trust")

    /// `verifiedChain` receives the printer's chain (leaf first, without the
    /// vendor anchor) only after it passed this policy; the local file upload
    /// binds its own TLS session to that same printer identity.
    static func makeTLSOptions(serial: String, verdict: StudioTrustVerdict? = nil,
                               verifiedChain: (@Sendable ([Data]) -> Void)? = nil) throws -> NWProtocolTLS.Options {
        guard validSerial(serial) else { throw TrustError.invalidSerial }
        let anchors = try bundledAnchors()
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_tls_server_name(options.securityProtocolOptions, serial)
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, peerTrust, complete in
            let trust = sec_trust_copy_ref(peerTrust).takeRetainedValue()
            let accepted = evaluate(trust, serial: serial, anchors: anchors)
            if !accepted { verdict?.reject() }
            if accepted, let verifiedChain, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], chain.count > 1 {
                verifiedChain(chain.dropLast().map { SecCertificateCopyData($0) as Data })
            }
            complete(accepted)
        }, verificationQueue)
        return options
    }

    static func bundledAnchors() throws -> [SecCertificate] {
        try loadVendorAnchors(at: Bundle.main.url(forResource: "printer", withExtension: "cer",
                                                  subdirectory: "CoreResources/cert"))
    }

    /// Separate URL loader makes missing/corrupt bundle failures testable without replacing app resources.
    static func loadVendorAnchors(at url: URL?) throws -> [SecCertificate] {
        guard let url = url else { throw TrustError.missingAnchors }
        guard let data = try? Data(contentsOf: url) else { throw TrustError.missingAnchors }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == vendorAnchorsSHA256 else { throw TrustError.invalidAnchors }
        let anchors = try decodePEMCertificates(data)
        guard anchors.count == 5 else { throw TrustError.invalidAnchors }
        return anchors
    }

    /// Parse every PEM block; never silently discard a malformed certificate or trailing content.
    static func decodePEMCertificates(_ data: Data) throws -> [SecCertificate] {
        guard data.count <= 65_536, let text = String(data: data, encoding: .utf8) else {
            throw TrustError.invalidAnchors
        }
        var certificates: [SecCertificate] = []
        var body: String?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line == "-----BEGIN CERTIFICATE-----" {
                guard body == nil else { throw TrustError.invalidAnchors }
                body = ""
            } else if line == "-----END CERTIFICATE-----" {
                guard let encoded = body, !encoded.isEmpty,
                      let der = Data(base64Encoded: encoded),
                      let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
                    throw TrustError.invalidAnchors
                }
                certificates.append(certificate)
                body = nil
            } else {
                guard body != nil,
                      line.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                          || (48...57).contains($0) || $0 == 43 || $0 == 47 || $0 == 61 }) else {
                    throw TrustError.invalidAnchors
                }
                body?.append(line)
            }
        }
        guard body == nil, !certificates.isEmpty else { throw TrustError.invalidAnchors }
        return certificates
    }

    /// One vendor-LAN policy. Production always supplies bundledAnchors(), never
    /// user trust, TOFU, certificate exceptions or an SSL-error fallback.
    static func evaluate(_ trust: SecTrust, serial: String, anchors: [SecCertificate],
                         verificationDate: Date? = nil) -> Bool {
        let date = verificationDate ?? Date()
        guard validSerial(serial), !anchors.isEmpty,
              SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, anchors as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetVerifyDate(trust, date as CFDate) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let anchor = chain.last else { return false }
        // Also bind the evaluated chain's actual final certificate to this
        // invocation's supplied anchors, including on reused SecTrust objects.
        let anchorData = SecCertificateCopyData(anchor) as Data
        guard anchors.contains(where: { SecCertificateCopyData($0) as Data == anchorData }) else { return false }
        return StudioPrinterCertificatePolicy.accepts(chain, expectedSerial: serial, at: date)
    }

    static func validSerial(_ serial: String) -> Bool {
        // Printer serials are DNS-safe ASCII labels. Do not turn an IP, wildcard, or padded value into an identity.
        (1...63).contains(serial.utf8.count) && serial.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
        }
    }
}

/// Whether a certificate check turned a peer away during one connection attempt.
///
/// A TLS error alone does not say that: a handshake also breaks when the network changes under
/// it or the peer hangs up. Only a certificate that one of our own checks refused is a trust
/// failure; anything else is an interruption like any other (owner's iPad, 12 Nov 2026: back on
/// home Wi-Fi from a hotspot, a broken handshake was shown as "could not be verified" and the
/// connection stopped for good).
final class StudioTrustVerdict: @unchecked Sendable {
    private let lock = NSLock()
    private var refused = false
    func reject() { lock.lock(); refused = true; lock.unlock() }
    var rejected: Bool { lock.lock(); defer { lock.unlock() }; return refused }
}
