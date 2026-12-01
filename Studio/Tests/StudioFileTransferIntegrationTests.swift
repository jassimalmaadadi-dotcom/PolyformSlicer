import CryptoKit
import Foundation
import PrinterFileTransfer
import XCTest

/// Public API/runtime checks only. No selection, credentials, socket, FTP,
/// printer interaction or control command is created by these tests.
final class StudioFileTransferIntegrationTests: XCTestCase {
    func testQualifiedTLSRuntimeAndPinnedResourceLoadInsideStudio() throws {
        let result = try PrinterTransferRuntime.check()
        XCTAssertEqual(result.libraryVersion, "OpenSSL 3.5.9 29 Sep 2026")
        XCTAssertTrue(result.tlsContextCreated)
        XCTAssertTrue(result.sha256KnownVectorPassed)
        XCTAssertGreaterThan(result.pinnedVendorAnchorCount, 0)
        XCTAssertEqual(result.networkConnectionsOpened, 0)
        XCTAssertFalse(result.printerTransportQualified)
    }

    func testApprovedFileSnapshotRemainsBoundToManifestAfterSourceReplacement() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("synthetic.gcode.3mf")
        let bytes = Data((0..<131_073).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        try bytes.write(to: file)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let package = try ImmutablePrintPackage(file: file, expectedSHA256: digest, expectedByteCount: bytes.count)
        try Data("replacement is not approved".utf8).write(to: file, options: .atomic)
        XCTAssertEqual(package.sha256, digest)
        XCTAssertEqual(package.byteCount, bytes.count)
        XCTAssertThrowsError(try ImmutablePrintPackage(file: file, expectedSHA256: digest, expectedByteCount: bytes.count))
    }

    func testBadManifestAndInvalidLimitsRejectWithoutTransport() throws {
        XCTAssertThrowsError(try TransferLimits(wholeOperationSeconds: .infinity))
        XCTAssertThrowsError(try TransferLimits(wholeOperationSeconds: 1, idleSeconds: 2))
        XCTAssertThrowsError(try ImmutablePrintPackage(data: Data()))
        XCTAssertThrowsError(try ImmutablePrintPackage(file: URL(fileURLWithPath: "/missing-offline-test-file"),
            expectedSHA256: "not-a-digest", expectedByteCount: 1))
    }
}
