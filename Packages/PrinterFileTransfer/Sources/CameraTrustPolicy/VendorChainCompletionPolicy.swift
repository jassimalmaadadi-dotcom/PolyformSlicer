import Foundation
import Security
import X509

/// Preferred ordinary PKI path: complete an omitted intermediate, without
/// changing any trust anchor or accepting an unsuccessful chain evaluation.
/// The SPKI experiment is not used for camera acceptance here.
public struct VendorChainCompletionPolicy {
    private let selection: CameraSelection
    private let supplementalCAs: [Data]
    private let anchors: [SecCertificate]
    private let ftpsV1: (issuer: String, sourceLeaf: Data)?

    // SHA-256 of the same BBL CA DER pinned by StudioPrinterCertificatePolicy.
    static let ftpsV1IssuerSHA256 = "030bca81cece18b7eff3cfd2b75d09d3efca893bc069609e37fa04257fe4d840"

    public init(sourceDER: [Data], selection: CameraSelection, at date: Date = Date()) throws {
        try self.init(sourceDER: sourceDER, selection: selection, anchors: Self.vendorAnchors(), at: date)
    }

    package init(ftpsSourceDER: [Data], selection: CameraSelection) throws {
        try self.init(sourceDER: ftpsSourceDER, selection: selection, anchors: Self.vendorAnchors(), at: Date(),
                      ftpsV1Issuer: Self.ftpsV1IssuerSHA256)
    }

    private static func vendorAnchors() throws -> [SecCertificate] {
        #if os(macOS)
        return try CameraBootstrapCandidate.vendorAnchors(PrinterTrustResources.bundledData())
        #else
        guard let url = Bundle.module.url(forResource: "printer", withExtension: "cer") else {
            throw CameraPolicyError.invalidVendorBundle
        }
        return try CameraBootstrapCandidate.vendorAnchors(Data(contentsOf: url))
        #endif
    }

    // Internal synthetic-fixture entry point. Public callers cannot choose roots.
    init(sourceDER: [Data], selection: CameraSelection, anchors: [SecCertificate], at date: Date,
         ftpsV1Issuer: String? = nil) throws {
        let (profile, _) = try CameraBootstrapCandidate.validatedProfile(sourceDER: sourceDER, selection: selection,
            anchors: anchors, at: .init(wall: date), ftpsV1Issuer: ftpsV1Issuer)
        if profile.isV1, let issuer = ftpsV1Issuer {
            ftpsV1 = (issuer, sourceDER[0])
        } else {
            ftpsV1 = nil
        }
        var cas: [Data] = []
        for der in sourceDER.dropFirst() {
            let certificate = try Certificate(derEncoded: Array(der))
            guard case .isCertificateAuthority? = try certificate.extensions.basicConstraints else {
                throw CameraPolicyError.certificateConstraints
            }
            if !cas.contains(der) { cas.append(der) }
        }
        self.selection = selection
        self.supplementalCAs = cas
        self.anchors = anchors
    }

    public var supplementalCertificateCount: Int { supplementalCAs.count }

    /// peerDER[0] MUST be copied from the CURRENT camera TLS peer. It is never
    /// replaced with a source leaf. Supplemental CAs remain untrusted inputs;
    /// validatedProfile checks the native chain against the fixed vendor roots.
    public func validateCameraPeer(peerDER: [Data], at date: Date = Date()) throws {
        try validatePeer(peerDER, at: date, ftpsV1Issuer: nil)
    }

    package func validateTransferPeer(peerDER: [Data], at date: Date = Date()) throws {
        // Only a v1 source can authorize v1 FTPS, and only for the identical
        // certificate. Still re-evaluate the live chain at every trust check.
        if let ftpsV1, peerDER.first != ftpsV1.sourceLeaf { throw CameraPolicyError.identityMismatch }
        try validatePeer(peerDER, at: date, ftpsV1Issuer: ftpsV1?.issuer)
    }

    private func validatePeer(_ peerDER: [Data], at date: Date, ftpsV1Issuer: String?) throws {
        guard !peerDER.isEmpty, peerDER.count <= 16 else { throw CameraPolicyError.sourceChainRejected }
        var combined = peerDER
        for ca in supplementalCAs where !combined.contains(ca) { combined.append(ca) }
        _ = try CameraBootstrapCandidate.validatedProfile(sourceDER: combined, selection: selection,
            anchors: anchors, at: .init(wall: date), ftpsV1Issuer: ftpsV1Issuer)
    }
}
