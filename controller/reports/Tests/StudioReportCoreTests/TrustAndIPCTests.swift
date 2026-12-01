import Darwin
import Foundation
import Security
import XCTest
@testable import StudioReportCore

final class TrustAndIPCTests: XCTestCase {
    private let serial = "TESTH2C123456789"

    private func certificate(_ name: String) throws -> SecCertificate {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "der", subdirectory: "Fixtures"))
        return try XCTUnwrap(SecCertificateCreateWithData(nil, try Data(contentsOf: url) as CFData))
    }
    private func trust(_ name: String, serial expected: String? = nil, anchor: String = "root") throws -> Bool {
        let leaf = try certificate(name), root = try certificate(anchor)
        var value: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates([leaf, root] as CFArray, SecPolicyCreateBasicX509(), &value), errSecSuccess)
        return StudioPrinterTrust.evaluate(try XCTUnwrap(value), serial: expected ?? serial, anchors: [root],
            verificationDate: ISO8601DateFormatter().date(from: "2026-10-12T00:00:00Z")!)
    }

    func testOriginalVendorPolicyAcceptsSyntheticLongLivedSerialCertificate() throws {
        XCTAssertTrue(try trust("legacy-ten-year"))
    }
    func testWrongPeerSerialOrUnrelatedAnchorNeverPassesTLS() throws {
        XCTAssertFalse(try trust("legacy-ten-year", serial: "OTHERPRINTER123"))
        XCTAssertFalse(try trust("legacy-ten-year", anchor: "other"))
    }
    func testTamperedWeakWrongPurposeAndSANMismatchNeverPassTLS() throws {
        for name in ["tampered-signature", "weak-leaf", "client-only", "san-mismatch"] {
            XCTAssertFalse(try trust(name), name)
        }
    }

    private func config(_ changes: [String: Any] = [:]) throws -> Data {
        var fields: [String: Any] = ["schema_version": 1, "enabled": false, "host": "192.168.1.2",
            "serial": serial, "credential_source": "keychain", "request_initial_status": false]
        for (key, value) in changes { fields[key] = value }
        return try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    }
    func testExplicitDisabledConfigurationAndExactSecretFreeSchema() throws {
        let value = try ReaderConfiguration.decode(config())
        XCTAssertFalse(value.enabled); XCTAssertFalse(value.requestInitialStatus)
        XCTAssertEqual(value.credentialSource, "keychain")
        XCTAssertEqual(value.serialHash.count, 64)
        for change: [String: Any] in [["enabled": 1], ["schema_version": true],
                                     ["access_code": "SYNTHETIC"], ["credential_source": "Bambu-app"],
                                     ["request_initial_status": "yes"]] {
            XCTAssertThrowsError(try ReaderConfiguration.decode(config(change)))
        }
        // JSONSerialization encodes NSNumber(1.0) as integer 1. Preserve the
        // wire spelling here so this actually exercises a floating JSON value.
        let fractionalVersion = String(decoding: try config(), as: UTF8.self)
            .replacingOccurrences(of: "\"schema_version\":1", with: "\"schema_version\":1.0")
        XCTAssertTrue(fractionalVersion.contains("\"schema_version\":1.0"))
        XCTAssertThrowsError(try ReaderConfiguration.decode(Data(fractionalVersion.utf8)))
    }
    func testLocalLiteralOnlyNoDNSPublicLoopbackOrIPv6ScopeBypass() throws {
        for host in ["192.168.1.2", "10.20.0.1", "172.16.1.1", "169.254.1.1", "fd00::1", "fe80::1"] {
            XCTAssertTrue(ReaderConfiguration.privateAddress(host), host)
        }
        for host in ["localhost", "printer.local", "8.8.8.8", "127.0.0.1", "::1", "fe80::1%en0",
                     "::ffff:192.168.1.1", "192.168.1.2 ", "172.32.0.1"] {
            XCTAssertThrowsError(try ReaderConfiguration.decode(config(["host": host])), host)
        }
    }
    func testOptionalRefreshIntervalIsExplicitIntegerBoundedAndRequiresReads() throws {
        for interval in [3, 10, 300] {
            XCTAssertEqual(try ReaderConfiguration.decode(config(["enabled": true, "request_initial_status": true,
                "status_refresh_seconds": interval])).statusRefreshSeconds, interval)
        }
        for invalid: Any in [2, 301, true, "10", NSNull()] {
            XCTAssertThrowsError(try ReaderConfiguration.decode(config(["enabled": true, "request_initial_status": true,
                "status_refresh_seconds": invalid])))
        }
        XCTAssertThrowsError(try ReaderConfiguration.decode(config(["enabled": true, "status_refresh_seconds": 10])))
        XCTAssertThrowsError(try ReaderConfiguration.decode(config(["request_initial_status": true, "status_refresh_seconds": 10])))
        let floatWire = String(decoding: try config(["enabled": true, "request_initial_status": true, "status_refresh_seconds": 10]), as: UTF8.self)
            .replacingOccurrences(of: "\"status_refresh_seconds\":10", with: "\"status_refresh_seconds\":10.0")
        XCTAssertThrowsError(try ReaderConfiguration.decode(Data(floatWire.utf8)))
    }
    func testCredentialValidationNeverAcceptsEmptyMultilineOrOversizedData() throws {
        XCTAssertEqual(try ReaderCredentials.validated(Data("SYNTHETIC-ONLY".utf8)), "SYNTHETIC-ONLY")
        for data in [Data(), Data("one\ntwo".utf8), Data(repeating: 65, count: 129), Data([0xff])] {
            XCTAssertThrowsError(try ReaderCredentials.validated(data))
        }
        let query = ReaderCredentials.query(account: "synthetic")
        XCTAssertEqual(query[kSecAttrService as String] as? String, "org.polyform.Studio.controller-reports")
        XCTAssertEqual(query[kSecUseAuthenticationUI as String] as? String, kSecUseAuthenticationUIFail as String)
    }
    func testBinaryIPCIncludesExactRawBytesAndNoExtraMetadataFields() throws {
        let raw = Data(#"{ "print": {"msg":1,"home_flag":131079} }"#.utf8)
        let header = ReportEnvelope(kind: "report", session: UUID(), serialHash: String(repeating: "a", count: 64),
            sequence: 1, receipt: .init(wall: 1800000000.125, monotonic: 50.25))
        let frame = try IPCFrame.encode(header, payload: raw)
        let length = frame.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        let metadataLength = frame.dropFirst(4).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        XCTAssertEqual(length, frame.count - 4)
        let metadata = frame.subdata(in: 8..<(8 + metadataLength))
        XCTAssertEqual(try JSONDecoder().decode(ReportEnvelope.self, from: metadata), header)
        XCTAssertEqual(frame.suffix(raw.count), raw)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: metadata) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["schema_version", "kind", "session_id", "serial_sha256", "sequence", "received_at", "received_monotonic"])
        XCTAssertThrowsError(try IPCFrame.encode(header, payload: Data(repeating: 65, count: IPCFrame.maximumPayload + 1)))
    }
    private func anonymousPipe() throws -> (Int32, Int32) {
        var descriptors: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&descriptors), 0)
        return (descriptors[0], descriptors[1])
    }
    func testPrivatePipesRejectStdoutWrongDirectionAndRegularFiles() throws {
        XCTAssertThrowsError(try PrivatePipe(fd: STDOUT_FILENO, output: true))
        let (readFD, writeFD) = try anonymousPipe()
        defer { close(readFD); close(writeFD) }
        XCTAssertThrowsError(try PrivatePipe(fd: readFD, output: true))
        XCTAssertThrowsError(try PrivatePipe(fd: writeFD, output: false))
        let file = open("/dev/null", O_WRONLY)
        defer { close(file) }
        XCTAssertThrowsError(try PrivatePipe(fd: file, output: true))
    }
    func testPrivatePipeEOFBoundsAndBlockedOutputTimeout() throws {
        let (readFD, writeFD) = try anonymousPipe()
        let input = try PrivatePipe(fd: readFD, output: false)
        _ = Data("synthetic".utf8).withUnsafeBytes { Darwin.write(writeFD, $0.baseAddress, $0.count) }
        close(writeFD)
        XCTAssertEqual(try input.readToEnd(maximum: 12), Data("synthetic".utf8))
        let (blockedRead, blockedWrite) = try anonymousPipe()
        defer { close(blockedRead) }
        let output = try PrivatePipe(fd: blockedWrite, output: true)
        XCTAssertThrowsError(try output.write(Data(repeating: 65, count: IPCFrame.maximumPayload), timeout: 0.01))
    }
    func testInjectedOwnerCredentialFailureIsRetryableBeforeTrustOrNetwork() throws {
        let (configRead, configWrite) = try anonymousPipe(), (reportRead, reportWrite) = try anonymousPipe()
        defer { close(reportRead) }
        let bytes = try config(["enabled": true])
        _ = bytes.withUnsafeBytes { Darwin.write(configWrite, $0.baseAddress, $0.count) }; close(configWrite)
        var reads = 0
        let result = ReportRuntime.run(arguments: ["--config-fd", String(configRead), "--report-fd", String(reportWrite)], credentialProvider: { account in
            reads += 1; XCTAssertEqual(account.count, 64); throw CocoaError(.fileReadNoPermission)
        })
        XCTAssertEqual(result, 65); XCTAssertEqual(reads, 1)
        var output = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(reportRead, &output, output.count); XCTAssertGreaterThan(count, 8)
        let data = Data(output.prefix(count)), size = data.dropFirst(4).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        let header = try JSONDecoder().decode(ReportEnvelope.self, from: data.subdata(in: 8..<(8 + size)))
        XCTAssertEqual(header.code, "credential_unavailable")
    }
    func testDisabledRuntimeNeverReadsCredentialOrStartsNetwork() throws {
        let (configRead, configWrite) = try anonymousPipe()
        let (reportRead, reportWrite) = try anonymousPipe()
        defer { close(reportRead) }
        let bytes = try config()
        _ = bytes.withUnsafeBytes { Darwin.write(configWrite, $0.baseAddress, $0.count) }; close(configWrite)
        XCTAssertEqual(ReportRuntime.run(arguments: ["--config-fd", String(configRead), "--report-fd", String(reportWrite)]), 65)
        var output = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(reportRead, &output, output.count)
        XCTAssertGreaterThan(count, 8)
        let data = Data(output.prefix(count))
        let size = data.dropFirst(4).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        let header = try JSONDecoder().decode(ReportEnvelope.self, from: data.subdata(in: 8..<(8 + size)))
        XCTAssertEqual(header.code, "disabled"); XCTAssertEqual(header.sequence, 0)
    }
}
