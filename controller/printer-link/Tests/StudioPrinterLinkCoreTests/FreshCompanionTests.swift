import Foundation
import XCTest
@testable import StudioPrinterLinkCore

@MainActor final class FreshCompanionTests: XCTestCase {
    func testReportHandoffReadsOnlySameOwnerExactAccount() throws {
        let account = String(repeating: "a", count: 64)
        var calls: [(String, String)] = []
        let code = Data("synthetic-owner-code".utf8)
        let received = try ReportCredentialBridge.read(account: account) { service, selected in
            calls.append((service, selected)); return code
        }
        XCTAssertEqual(received, code); XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.0, LinkConfiguration.keychainServiceBase)
        XCTAssertEqual(calls.first?.1, account)
        XCTAssertThrowsError(try ReportCredentialBridge.read(account: "other-service") { _, _ in
            XCTFail("Invalid account must not retrieve any credential"); return code
        })
    }
    func testPreviewHasPrivateSyntheticCredentialAndInstallerProviders() throws {
        let root = studioTestTemporaryDirectory.appendingPathComponent("fresh-preview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let preview = try CompanionSetupPreview(root: root, state: .first)
        XCTAssertEqual(preview.enroll(serial: preview.serial, bytes: Data("synthetic-code".utf8)), .created)
        XCTAssertEqual(preview.enroll(serial: preview.serial, bytes: Data("replacement-code".utf8)), .alreadyExists)
        XCTAssertEqual(preview.values.values.first, Data("synthetic-code".utf8))
        XCTAssertTrue(preview.prepare().prepared == true); XCTAssertTrue(preview.activate().activated == true)
        try preview.export()
        let path = root.appendingPathComponent("Synthetic iPad Setup.json")
        let result = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        XCTAssertEqual(result["contains_live_credentials"] as? Bool, false)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertThrowsError(try preview.export(), "No overwrite in the fake path either")
    }
    func testLargeStorageCommandIsBoundedWithoutAllocatingPayload() throws {
        let command: [String: Any] = ["cmd": "storage", "operation_id": UUID().uuidString.lowercased(), "kind": "store_file",
            "printer_serial_sha256": String(repeating: "a", count: 64), "artifact_path": "/synthetic/archive.3mf",
            "artifact_sha256": String(repeating: "b", count: 64), "artifact_byte_count": 1_073_741_824]
        XCTAssertNotNil(StorageCommand.parse(command))
        var tooLarge = command; tooLarge["artifact_byte_count"] = 1_073_741_825
        XCTAssertNil(StorageCommand.parse(tooLarge))
        XCTAssertEqual(StorageCommand.maximumBytes, 1_073_741_824)
    }

    func testCompanionServiceRequestIsExactAndStartsTheBundledService() {
        let manifest = "/tmp/synthetic-user/Library/Application Support/Polyform Studio Companion/private/installation.json"
        for role in ["controller", "relay"] {
            let request = CompanionService.request(["--companion-service", role, "--manifest", manifest])
            XCTAssertEqual(request?.role, role); XCTAssertEqual(request?.manifest, manifest)
        }
        XCTAssertEqual(CompanionService.serviceArguments(role: "controller", manifest: manifest),
                       ["-m", "controller.server.native_server", "--manifest", manifest])
        XCTAssertEqual(CompanionService.serviceArguments(role: "relay", manifest: manifest),
                       ["-m", "controller.server.native_server", "--manifest", manifest, "--role", "relay"])
        for arguments in [["--companion-service", "printer", "--manifest", manifest], ["--companion-service", "relay", "--manifest", "relative/installation.json"],
                          ["--companion-service", "relay", "--manifest"], ["--companion-service", "relay", "--manifest", manifest, "extra"],
                          ["--companion-service", "relay", "--config", manifest], ["--config-fd", "4"], []] {
            XCTAssertNil(CompanionService.request(arguments), "\(arguments)")
        }
    }

    func testCompanionServiceUsesOnlyAnInterpreterInsideTheRuntime() {
        func named(_ python: Any) -> String? {
            CompanionService.interpreter(manifest: (try? JSONSerialization.data(withJSONObject: ["python": python])) ?? Data())
        }
        XCTAssertEqual(named("python/bin/python3.12"), "python/bin/python3.12")
        for bad in ["/usr/bin/python3", "python/../../outside", "", "../python"] as [Any] + [7] { XCTAssertNil(named(bad), "\(bad)") }
        XCTAssertNil(CompanionService.interpreter(manifest: Data("not json".utf8)))
    }
}
