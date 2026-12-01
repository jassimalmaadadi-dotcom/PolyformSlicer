import Foundation

/// Resource availability and pinned bundle integrity only; this never admits a
/// peer or substitutes for the full selected-printer certificate policy.
public enum PrinterTrustResources {
    public static func validateBundledAnchors() throws -> Int {
        #if os(macOS)
        return try validateBundledAnchors(in: .main)
        #else
        guard let url = Bundle.module.url(forResource: "printer", withExtension: "cer") else {
            throw CameraPolicyError.invalidVendorBundle
        }
        return try CameraBootstrapCandidate.vendorAnchors(Data(contentsOf: url)).count
        #endif
    }

    #if os(macOS)
    /// Offline resource qualification only. This never selects a peer or changes trust roots.
    public static func validateBundledAnchors(in application: Bundle) throws -> Int {
        try CameraBootstrapCandidate.vendorAnchors(bundledData(in: application)).count
    }

    static func bundledData(in application: Bundle = .main) throws -> Data {
        let url: URL?
        if application.bundleURL.pathExtension == "app" {
            // A deployed app must be self-contained. Native SwiftPM's generated
            // accessor otherwise falls back to an absolute build-directory path.
            let expected = application.bundleURL.resolvingSymlinksInPath()
                .appendingPathComponent("Contents/Resources/PrinterFileTransfer_CameraTrustPolicy.bundle")
            guard let resources = application.resourceURL,
                  resources.appendingPathComponent("PrinterFileTransfer_CameraTrustPolicy.bundle").resolvingSymlinksInPath().pathComponents == expected.pathComponents,
                  let bundle = Bundle(url: expected),
                  let resource = bundle.url(forResource: "printer", withExtension: "cer"),
                  resource.resolvingSymlinksInPath().pathComponents.starts(with: expected.pathComponents) else {
                throw CameraPolicyError.invalidVendorBundle
            }
            url = resource
        } else {
            // Keep the ordinary SwiftPM command-line and XCTest resource lookup.
            url = Bundle.module.url(forResource: "printer", withExtension: "cer")
        }
        guard let url, let data = try? Data(contentsOf: url) else { throw CameraPolicyError.invalidVendorBundle }
        return data
    }
    #endif
}
