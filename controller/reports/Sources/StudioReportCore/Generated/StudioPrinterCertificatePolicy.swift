import CryptoKit
import Foundation
import Security
import X509

/// Explicit policy for the vendor's private LAN PKI, not WebPKI and not a
/// fallback after an SSL policy error. Apple documents BasicX509 plus explicit
/// peer checks for local TLS identities that lack conventional DNS/IP SANs:
/// https://developer.apple.com/documentation/network/creating-an-identity-for-local-network-tls
enum StudioPrinterCertificatePolicy {
    // SHA-256 of the DER-encoded BBL CA in the checksum-verified vendor resource.
    static let legacyIssuerSHA256 = "030bca81cece18b7eff3cfd2b75d09d3efca893bc069609e37fa04257fe4d840"

    static func accepts(_ chain: [SecCertificate], expectedSerial: String, at date: Date,
                        legacyIssuer: String = legacyIssuerSHA256) -> Bool {
        guard StudioPrinterTrust.validSerial(expectedSerial), chain.count >= 2, chain.count <= 16 else { return false }
        do {
            for (index, native) in chain.enumerated() {
                // Apple's maintained ASN.1/X.509 parser handles structure,
                // duplicate extensions and extension decoding. Never treat an
                // extension parse failure as an absent, unconstrained extension.
                let certificate = try Certificate(native)
                guard certificate.notValidBefore <= date, date <= certificate.notValidAfter,
                      strongKey(native), strongSignature(certificate.signatureAlgorithm) else { return false }
                let constraints = try certificate.extensions.basicConstraints
                let usage = try certificate.extensions.keyUsage
                let extendedUsage = try certificate.extensions.extendedKeyUsage
                // RFC 5280: absent KU/EKU is unrestricted. If present, issuer
                // restrictions also apply; client-only intermediate CAs reject.
                if let extendedUsage, !extendedUsage.contains(.serverAuth) { return false }
                if index == 0 {
                    if constraints != .notCertificateAuthority {
                        // The A1 mini v1 profile has no extensions. The native verifier must
                        // already have built a signed, two-certificate path to this exact CA.
                        guard constraints == nil, certificate.version == .v1, certificate.extensions.isEmpty,
                              chain.count == 2, certificate.signatureAlgorithm == .sha256WithRSAEncryption,
                              let key = SecCertificateCopyKey(native),
                              let attributes = SecKeyCopyAttributes(key) as? [String: Any],
                              attributes[kSecAttrKeyType as String] as? String == (kSecAttrKeyTypeRSA as String),
                              (attributes[kSecAttrKeySizeInBits as String] as? NSNumber)?.intValue == 2048
                        else { return false }
                        let issuer = SecCertificateCopyData(chain[1]) as Data
                        guard SHA256.hash(data: issuer).map({ String(format: "%02x", $0) }).joined() == legacyIssuer
                        else { return false }
                    }
                    if let usage {
                        guard usage.digitalSignature, !usage.keyCertSign, !usage.cRLSign else { return false }
                    }
                    guard try matchesIdentity(certificate, serial: expectedSerial) else { return false }
                } else {
                    guard case .isCertificateAuthority? = constraints else { return false }
                    if let usage, !usage.keyCertSign { return false }
                }
            }
            return true
        } catch {
            return false
        }
    }

    private static func matchesIdentity(_ certificate: Certificate, serial: String) throws -> Bool {
        // Enumerate every CN, including multiple AVAs in one RDN. APIs that
        // return just the first common name would hide ambiguous identities.
        let commonNames = certificate.subject.flatMap { $0 }.filter { $0.type == .RDNAttributeType.commonName }
        if let names = try certificate.extensions.subjectAlternativeNames {
            // Initial vendor profile intentionally supports one exact DNS SAN.
            // Multiple/other SANs, wildcards, or conflicting CNs need a reviewed
            // future profile; no mismatch is retried against a legacy CN.
            guard names.count == 1, case .dnsName(let name)? = names.first,
                  exactIdentity(name, serial: serial), commonNames.count <= 1 else { return false }
            return commonNames.first.map { String($0.value).map { exactIdentity($0, serial: serial) } ?? false } ?? true
        }
        guard commonNames.count == 1, let name = String(commonNames[0].value) else { return false }
        return exactIdentity(name, serial: serial)
    }

    static func exactIdentity(_ name: String, serial: String) -> Bool {
        // Swift String equality permits Unicode canonical equivalence. Device
        // identities are ASCII bytes; a Kelvin sign must not equal ASCII K.
        StudioPrinterTrust.validSerial(name) && StudioPrinterTrust.validSerial(serial) &&
            name.utf8.elementsEqual(serial.utf8)
    }

    private static func strongKey(_ certificate: SecCertificate) -> Bool {
        guard let key = SecCertificateCopyKey(certificate),
              let attributes = SecKeyCopyAttributes(key) as? [String: Any],
              let bits = (attributes[kSecAttrKeySizeInBits as String] as? NSNumber)?.intValue,
              let type = attributes[kSecAttrKeyType as String] as? String else { return false }
        if type == (kSecAttrKeyTypeRSA as String) { return bits >= 2048 }
        if type == (kSecAttrKeyTypeECSECPrimeRandom as String) { return bits >= 256 }
        return false
    }

    private static func strongSignature(_ algorithm: Certificate.SignatureAlgorithm) -> Bool {
        let allowed: [Certificate.SignatureAlgorithm] = [
            .sha256WithRSAEncryption, .sha384WithRSAEncryption, .sha512WithRSAEncryption,
            .ecdsaWithSHA256, .ecdsaWithSHA384, .ecdsaWithSHA512
        ]
        return allowed.contains(algorithm)
    }
}
