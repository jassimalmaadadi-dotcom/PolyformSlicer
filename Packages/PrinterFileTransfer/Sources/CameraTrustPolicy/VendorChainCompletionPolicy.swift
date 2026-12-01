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

    public init(sourceDER: [Data], selection: CameraSelection, at date: Date = Date()) throws {
        #if os(macOS)
        let anchors = try CameraBootstrapCandidate.vendorAnchors(PrinterTrustResources.bundledData())
        #else
        guard let url = Bundle.module.url(forResource: "printer", withExtension: "cer") else {
            throw CameraPolicyError.invalidVendorBundle
        }
        let anchors = try CameraBootstrapCandidate.vendorAnchors(Data(contentsOf: url))
        #endif
        self = try Self(sourceDER: sourceDER, selection: selection, anchors: anchors, at: date)
    }

    // Internal synthetic-fixture entry point. Public callers cannot choose roots.
    init(sourceDER: [Data], selection: CameraSelection, anchors: [SecCertificate], at date: Date) throws {
        _ = try CameraBootstrapCandidate.makeCandidate(sourceDER: sourceDER, selection: selection,
                                                        anchors: anchors, at: .init(wall: date))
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
    /// makeCandidate performs native chain validation to the fixed vendor roots.
    public func validateCameraPeer(peerDER: [Data], at date: Date = Date()) throws {
        guard !peerDER.isEmpty, peerDER.count <= 16 else { throw CameraPolicyError.sourceChainRejected }
        var combined = peerDER
        for ca in supplementalCAs where !combined.contains(ca) { combined.append(ca) }
        _ = try CameraBootstrapCandidate.makeCandidate(sourceDER: combined, selection: selection,
                                                        anchors: anchors, at: .init(wall: date))
    }
}
