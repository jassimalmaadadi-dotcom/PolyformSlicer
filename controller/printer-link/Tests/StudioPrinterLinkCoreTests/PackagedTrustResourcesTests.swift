import CameraTrustPolicy
import Foundation
import XCTest
@testable import StudioPrinterLinkCore

/// Offline real Bundle lookup and pinned certificate parsing. No helper, Keychain,
/// network or certificate policy is replaced; the normal module resource exists.
final class PackagedTrustResourcesTests: XCTestCase {
    private var root: URL!
    private var anchors: Data!

    override func setUpWithError() throws {
        root = studioTestTemporaryDirectory.appendingPathComponent("PackagedTrust-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        anchors = try Data(contentsOf: package.appendingPathComponent("Resources/printer.cer"))
    }
    override func tearDownWithError() throws { if let root { try FileManager.default.removeItem(at: root) } }

    private func app() throws -> URL {
        let app = root.appendingPathComponent(UUID().uuidString + ".app", isDirectory: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "org.polyform.test.packaged-trust." + UUID().uuidString,
                                  "CFBundleName": "Trust fixture", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        return app
    }
    private func resource(in parent: URL, nested: Bool, bytes: Data) throws -> URL {
        let bundle = parent.appendingPathComponent("PrinterFileTransfer_CameraTrustPolicy.bundle", isDirectory: true)
        let directory = nested ? bundle.appendingPathComponent("Contents/Resources", isDirectory: true) : bundle
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: directory.appendingPathComponent("printer.cer"))
        if nested {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundlePackageType": "BNDL",
                "CFBundleIdentifier": "org.polyform.test.trust." + UUID().uuidString], format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        }
        return bundle
    }
    private func count(_ app: URL) throws -> Int {
        try PrinterTrustResources.validateBundledAnchors(in: XCTUnwrap(Bundle(url: app)))
    }

    func testOrdinarySwiftPMResourceAndActualInstallationLoaderRemainAvailable() throws {
        XCTAssertGreaterThan(try PrinterTrustResources.validateBundledAnchors(), 0)
        XCTAssertTrue(LinkRuntime.uploadTrustBundlePresent())
    }
    func testPackagedNestedBundleUsesTheActualPinnedLoader() throws {
        let app = try app()
        _ = try resource(in: app.appendingPathComponent("Contents/Resources"), nested: true, bytes: anchors)
        XCTAssertEqual(try count(app), try PrinterTrustResources.validateBundledAnchors())
    }
    func testPackagedFlatBundleUsesTheActualPinnedLoader() throws {
        let app = try app()
        _ = try resource(in: app.appendingPathComponent("Contents/Resources"), nested: false, bytes: anchors)
        XCTAssertEqual(try count(app), try PrinterTrustResources.validateBundledAnchors())
    }
    func testMissingPackagedResourceCannotFallBackToTheAvailableBuildResource() throws {
        XCTAssertGreaterThan(try PrinterTrustResources.validateBundledAnchors(), 0)
        let app = try app()
        XCTAssertThrowsError(try count(app))
    }
    func testAppRootResourceIsNotAnAlternativeToTheSealedResourcesDirectory() throws {
        let app = try app()
        _ = try resource(in: app, nested: false, bytes: anchors)
        XCTAssertGreaterThan(try PrinterTrustResources.validateBundledAnchors(), 0)
        XCTAssertThrowsError(try count(app))
    }
    func testCorruptPreferredResourceCannotFallBackToAValidRootOrBuildCopy() throws {
        let app = try app()
        _ = try resource(in: app.appendingPathComponent("Contents/Resources"), nested: true, bytes: Data("invalid".utf8))
        _ = try resource(in: app, nested: false, bytes: anchors)
        XCTAssertGreaterThan(try PrinterTrustResources.validateBundledAnchors(), 0)
        XCTAssertThrowsError(try count(app))
    }
    func testPackagedBundleSymlinkCannotEscapeIntoScratch() throws {
        let app = try app()
        let outside = try resource(in: root.appendingPathComponent("outside"), nested: true, bytes: anchors)
        let target = app.appendingPathComponent("Contents/Resources/PrinterFileTransfer_CameraTrustPolicy.bundle")
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside)
        XCTAssertThrowsError(try count(app))
    }
    func testPackagedCertificateSymlinkCannotEscapeIntoScratch() throws {
        let app = try app()
        let bundle = try resource(in: app.appendingPathComponent("Contents/Resources"), nested: true, bytes: anchors)
        let certificate = bundle.appendingPathComponent("Contents/Resources/printer.cer")
        let outside = root.appendingPathComponent("outside.cer")
        try anchors.write(to: outside)
        try FileManager.default.removeItem(at: certificate)
        try FileManager.default.createSymbolicLink(at: certificate, withDestinationURL: outside)
        XCTAssertThrowsError(try count(app))
    }
}
