import CryptoKit
import Foundation
import Security
import SwiftASN1
import X509

// Independent leaf profile. Unlike Studio's chain-dependent helper, this
// explicitly handles every allowed critical extension before accepting a leaf.
enum CameraCertificateProfile {
    struct Leaf {
        let spkiDER: Data
        let notBefore: Date
        let notAfter: Date
        let isV1: Bool
    }

    static func leaf(_ der: Data, serial: String, at date: Date) throws -> Leaf {
        try leaf(der, serial: serial, at: date, directV1IssuerVerified: false)
    }

    private static func leaf(_ der: Data, serial: String, at date: Date, directV1IssuerVerified: Bool) throws -> Leaf {
        guard der.count <= 65_536,
              let native = SecCertificateCreateWithData(nil, der as CFData) else {
            throw CameraPolicyError.malformedCertificate
        }
        let certificate: Certificate
        do { certificate = try Certificate(native) }
        catch { throw CameraPolicyError.malformedCertificate }
        try common(certificate, native: native, at: date)
        do {
            try checkLeafExtensions(certificate)
            if certificate.version == .v1 {
                // Same narrow A1 mini profile as StudioPrinterCertificatePolicy.
                // A v3 certificate still requires explicit CA:FALSE.
                guard directV1IssuerVerified, certificate.extensions.isEmpty,
                      certificate.signatureAlgorithm == .sha256WithRSAEncryption,
                      let key = SecCertificateCopyKey(native),
                      let attributes = SecKeyCopyAttributes(key) as? [String: Any],
                      attributes[kSecAttrKeyType as String] as? String == (kSecAttrKeyTypeRSA as String),
                      (attributes[kSecAttrKeySizeInBits as String] as? NSNumber)?.intValue == 2048 else {
                    throw CameraPolicyError.certificateConstraints
                }
            } else {
                guard certificate.version == .v3, try certificate.extensions.basicConstraints == .notCertificateAuthority else {
                    throw CameraPolicyError.certificateConstraints
                }
            }
            if let usage = try certificate.extensions.keyUsage {
                guard usage.digitalSignature, !usage.keyCertSign, !usage.cRLSign else {
                    throw CameraPolicyError.certificatePurpose
                }
            }
            try identity(certificate, serial: serial)
        } catch let error as CameraPolicyError { throw error }
        catch { throw CameraPolicyError.malformedCertificate }
        var serializer = DER.Serializer()
        // Serializes the full SPKI including algorithm and parameters. The
        // similarly named subjectPublicKeyInfoBytes property is key bits only.
        try serializer.serialize(certificate.publicKey)
        return Leaf(spkiDER: Data(serializer.serializedBytes),
                    notBefore: certificate.notValidBefore, notAfter: certificate.notValidAfter,
                    isV1: certificate.version == .v1)
    }

    static func evaluatedSourceChain(_ chain: [SecCertificate], serial: String,
                                     at date: Date, ftpsV1Issuer: String? = nil) throws -> (Leaf, Date) {
        guard !chain.isEmpty, chain.count <= 16 else { throw CameraPolicyError.sourceChainRejected }
        let directV1IssuerVerified = chain.count == 2 && ftpsV1Issuer.map { pin in
            SHA256.hash(data: SecCertificateCopyData(chain[1]) as Data).map { String(format: "%02x", $0) }.joined() == pin
        } == true
        let leaf = try self.leaf(SecCertificateCopyData(chain[0]) as Data, serial: serial, at: date,
                                 directV1IssuerVerified: directV1IssuerVerified)
        var earliestExpiry = leaf.notAfter
        for native in chain.dropFirst() {
            do {
                let certificate = try Certificate(native)
                try common(certificate, native: native, at: date)
                guard case .isCertificateAuthority? = try certificate.extensions.basicConstraints else {
                    throw CameraPolicyError.certificateConstraints
                }
                if let usage = try certificate.extensions.keyUsage, !usage.keyCertSign {
                    throw CameraPolicyError.certificatePurpose
                }
                earliestExpiry = min(earliestExpiry, certificate.notValidAfter)
            } catch let error as CameraPolicyError { throw error }
            catch { throw CameraPolicyError.malformedCertificate }
        }
        // Native source chain evaluation has already handled issuer critical
        // extensions, linkage, signatures and constraints. Camera has no such
        // predecessor, hence the separate strict extension handling above.
        return (leaf, earliestExpiry)
    }

    private static func common(_ certificate: Certificate, native: SecCertificate, at date: Date) throws {
        guard certificate.notValidBefore <= date, date < certificate.notValidAfter else {
            throw CameraPolicyError.certificateTime
        }
        guard let key = SecCertificateCopyKey(native),
              let attributes = SecKeyCopyAttributes(key) as? [String: Any],
              let bits = (attributes[kSecAttrKeySizeInBits as String] as? NSNumber)?.intValue,
              let type = attributes[kSecAttrKeyType as String] as? String,
              (type == (kSecAttrKeyTypeRSA as String) && bits >= 2048) ||
              (type == (kSecAttrKeyTypeECSECPrimeRandom as String) && bits >= 256) else {
            throw CameraPolicyError.weakOrUnsupportedAlgorithm
        }
        let allowed: [Certificate.SignatureAlgorithm] = [
            .sha256WithRSAEncryption, .sha384WithRSAEncryption, .sha512WithRSAEncryption,
            .ecdsaWithSHA256, .ecdsaWithSHA384, .ecdsaWithSHA512
        ]
        guard allowed.contains(certificate.signatureAlgorithm) else {
            throw CameraPolicyError.weakOrUnsupportedAlgorithm
        }
        do {
            if let eku = try certificate.extensions.extendedKeyUsage, !eku.contains(.serverAuth) {
                throw CameraPolicyError.certificatePurpose
            }
        } catch let error as CameraPolicyError { throw error }
        catch { throw CameraPolicyError.malformedCertificate }
    }

    private static func checkLeafExtensions(_ certificate: Certificate) throws {
        for ext in certificate.extensions {
            switch ext.oid {
            case .X509ExtensionID.basicConstraints:
                _ = try BasicConstraints(ext)
            case .X509ExtensionID.keyUsage:
                _ = try KeyUsage(ext)
            case .X509ExtensionID.extendedKeyUsage:
                _ = try ExtendedKeyUsage(ext)
            case .X509ExtensionID.subjectAlternativeName:
                _ = try SubjectAlternativeNames(ext)
            case .X509ExtensionID.subjectKeyIdentifier:
                guard !ext.critical else { throw CameraPolicyError.unhandledCriticalExtension }
                _ = try SubjectKeyIdentifier(ext)
            case .X509ExtensionID.authorityKeyIdentifier:
                guard !ext.critical else { throw CameraPolicyError.unhandledCriticalExtension }
                _ = try AuthorityKeyIdentifier(ext)
            case .X509ExtensionID.authorityInformationAccess:
                guard !ext.critical else { throw CameraPolicyError.unhandledCriticalExtension }
                _ = try AuthorityInformationAccess(ext) // Parse only; never fetch.
            case .X509ExtensionID.nameConstraints:
                // Not a supported end-entity restriction. Never silently ignore.
                throw CameraPolicyError.certificateConstraints
            default:
                if ext.critical { throw CameraPolicyError.unhandledCriticalExtension }
                // Unknown noncritical extensions are not trust assertions used
                // by this policy. X509 has already validated their outer DER.
            }
        }
    }

    private static func identity(_ certificate: Certificate, serial: String) throws {
        let commonNames = certificate.subject.flatMap { $0 }.filter { $0.type == .RDNAttributeType.commonName }
        if let names = try certificate.extensions.subjectAlternativeNames {
            guard names.count == 1, case .dnsName(let name)? = names.first,
                  exactIdentity(name, serial), commonNames.count <= 1 else { throw CameraPolicyError.identityMismatch }
            if let cn = commonNames.first {
                guard let value = String(cn.value), exactIdentity(value, serial) else { throw CameraPolicyError.identityMismatch }
            }
        } else {
            guard commonNames.count == 1, let value = String(commonNames[0].value),
                  exactIdentity(value, serial) else { throw CameraPolicyError.identityMismatch }
        }
    }

    static func validSerial(_ serial: String) -> Bool {
        (1...63).contains(serial.utf8.count) && serial.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
        }
    }

    static func exactIdentity(_ a: String, _ b: String) -> Bool {
        validSerial(a) && validSerial(b) && a.utf8.elementsEqual(b.utf8)
    }
}
