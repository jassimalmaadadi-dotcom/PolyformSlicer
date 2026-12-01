import Darwin
import Foundation
import XCTest
@testable import StudioPrinterLinkCore

final class CompanionSetupTests: XCTestCase {
    // Synthetic public certificate from StudioControllerTestFixture; its private
    // key was discarded. No real installation, credentials or network is used.
    private static let certificate = "MIIDBTCCAe2gAwIBAgIJAPYeWqrx3ZNVMA0GCSqGSIb3DQEBCwUAMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDAeFw0yNjEwMTMwODE5NDBaFw0yNjEwMjAwODE5NDBaMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAK8f44XgAqSm0cxNBBd4eSwh2mUY1w2xT34zYVLnuf4yk7gbpoHKHa4O8LcTtuUag9Nc7AKVEeIbea753SOss6dku/pEGSvKdc7rhBedRYtbz13a9EcI3GtZcB4Rg1h/0w4/+gT4c0bHxlOVNmsvxeG5O1G3tBiyUlHI1TqV87SMHDWkTekhJJ3YlZa7N+ynVp3wouzdAZWxY6+iFTREyj9RCbez9evYcE5qaY6MEwbG/uKh3BR2U1wmACQyQf1H9aAmiowEGvzAwxGf/+aziOrxZ0Uiv+QczrfN0fG/W+KFWhBJmabUcczt+GNqmaqUM4K6fko6uOFjgWEtPWuJax0CAwEAAaNOMEwwGgYDVR0RBBMwEYIPY29udHJvbGxlci50ZXN0MBMGA1UdJQQMMAoGCCsGAQUFBwMBMAsGA1UdDwQEAwIFoDAMBgNVHRMBAf8EAjAAMA0GCSqGSIb3DQEBCwUAA4IBAQB0QtSsAXX2qLGHair7NIBLkqKvU6/GZZmcs4y1nnlfIdc71blpZaoDGqVKjCXGJszU+oBnRSmX+LT9tNuw3VAKv7rlnaKkH7b9EWTit4gxeTS0S+UOCpWt8rUjjajUFMHNBTXJLBQjKt34YNrwhpjEQet54ibs48FzqWZmMNqpVz2ufEEHj/KIaPKcqyU814g0u7PSCo434R0Vdb1YnF3kXFeNVuSYIbXDoityqTfIrixfOFcNBv6ubMlKZD2JyPUskgL/TN2sOkcE6rccqDPNyawbdGmHwFw7spe/1cGn9tqaJgQxrx6Cl6YJaVnAPlLRvuEINQ0EGLrXQiUpc709"

    private struct Fixture {
        var sources: [String: Data] = [:]
        var context: [String: Any] = [:]
        let root = "/private/studio-synthetic-setup"
        let serial = "SYNTHETIC123456"
        let token = String(repeating: "T", count: 43)
        let secret = String(repeating: "e", count: 64)
        var credentialReads = 0
        var loaded: CompanionLoadedSetup {
            get throws {
                let raw = try CompanionSetupContext.canonical(context)
                return .init(context: try CompanionSetupContext.decode(raw),
                    descriptor: try .init(path: root + "/setup.json", sha256: CompanionSetupContext.digest(raw)))
            }
        }
        init(mutateWorker: ((inout [String: Any]) -> Void)? = nil,
             mutateRemote: ((inout [String: Any]) -> Void)? = nil) throws {
            let pem = "-----BEGIN CERTIFICATE-----\n" + CompanionSetupTests.certificate + "\n-----END CERTIFICATE-----\n"
            let der = try XCTUnwrap(Data(base64Encoded: CompanionSetupTests.certificate))
            let pin = CompanionSetupContext.digest(der), controller = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
            let address = "https://studio-mac.local:8443", host = "192.168.20.42"
            let helper = Data("synthetic executable bytes; never run".utf8)
            let helperPath = root + "/helper"
            var worker: [String: Any] = ["expectedPrinterSerial": serial, "reports": ["enabled": true, "host": host],
                "lan_print": ["enabled": true, "executable": helperPath,
                    "executable_sha256": CompanionSetupContext.digest(helper), "root": root]]
            mutateWorker?(&worker)
            var remote: [String: Any] = ["schema_version": 2, "proxy_host": "relay.example.test", "proxy_port": 443,
                "username": "synthetic-device-id", "secret": secret, "controller_address": address,
                "controller_certificate_sha256": pin, "printer_host": host,
                "printer_serial_sha256": CompanionSetupContext.digest(Data(serial.utf8))]
            mutateRemote?(&remote)
            sources[root + "/config"] = try CompanionSetupContext.canonical(["api_version": 1, "controller_id": controller, "bearer_token": token])
            sources[root + "/worker"] = try CompanionSetupContext.canonical(worker)
            sources[root + "/certificate"] = Data(pem.utf8)
            sources[root + "/remote"] = try CompanionSetupContext.canonical(remote)
            sources[helperPath] = helper
            var seals: [String: Any] = [:]
            for key in ["config", "worker", "certificate", "helper"] {
                seals[root + "/" + key] = ["private": key != "helper", "sha256": CompanionSetupContext.digest(sources[root + "/" + key]!)]
            }
            sources[root + "/manifest"] = try CompanionSetupContext.canonical([
                "schema_version": 4, "controller_id": controller, "certificate_pin": pin,
                "config": root + "/config", "worker_config": root + "/worker", "cert": root + "/certificate",
                "tls_host": "studio-mac.local", "port": 8443, "files": seals,
                // Deliberately unavailable authority files: export must not read them.
                "key": root + "/DO_NOT_READ_PRIVATE_KEY", "grant": root + "/DO_NOT_READ_GRANT"])
            context = ["schema_version": 1, "kind": "studio_companion_setup_context",
                "printer": ["name": "Synthetic printer", "host": host, "serial": serial],
                "controller_address": address, "controller_id": controller, "certificate_sha256": pin]
            for key in CompanionSetupContext.fileKeys {
                context[key] = ["path": root + "/" + key, "sha256": CompanionSetupContext.digest(sources[root + "/" + key]!)]
            }
        }
        mutating func export(helperMatches: Bool = true, code: Data = Data("synthetic-code".utf8), denied: Bool = false, cancelAt: Int? = nil) throws -> Data {
            let loaded = try self.loaded
            var files = sources
            files[loaded.descriptor.path] = try CompanionSetupContext.canonical(context)
            var count = 0, cancellationChecks = 0
            defer { credentialReads += count }
            return try CompanionSetupExporter.data(loaded, read: { file, maximum in
                let bytes = try XCTUnwrap(files[file.path], "Unexpected file read")
                guard bytes.count <= maximum, CompanionSetupContext.digest(bytes) == file.sha256 else { throw CompanionSetupError.changedInstallation }
                return bytes
            }, ownHelper: { _ in helperMatches }, credential: { service, account in
                count += 1
                XCTAssertEqual(service, LinkConfiguration.keychainServiceBase)
                XCTAssertEqual(account, CompanionSetupContext.digest(Data(loaded.context.serial.utf8)))
                if denied { throw CompanionSetupError.credentialUnavailable }
                return code
            }, checkCancellation: {
                cancellationChecks += 1
                if cancellationChecks == cancelAt { throw CancellationError() }
            })
        }
    }

    func testExactCombinedSchemaUsesOneOwnCredentialReadAfterSourceValidation() throws {
        var fixture = try Fixture()
        let data = try fixture.export()
        XCTAssertLessThanOrEqual(data.count, 196_608)
        let value = try CompanionSetupContext.object(data)
        XCTAssertEqual(Set(value.keys), ["schema_version", "kind", "printer", "controller", "remote"])
        XCTAssertEqual(value["kind"] as? String, "studio_setup")
        let printer = try XCTUnwrap(value["printer"] as? [String: Any])
        XCTAssertEqual(Set(printer.keys), ["name", "host", "serial", "access_code"])
        XCTAssertEqual(printer["access_code"] as? String, "synthetic-code")
        XCTAssertEqual(printer["serial"] as? String, fixture.serial)
        let controller = try XCTUnwrap(value["controller"] as? [String: Any])
        XCTAssertEqual(Set(controller.keys), ["schema_version", "address", "certificate_pem", "certificate_sha256", "token"])
        XCTAssertEqual(controller["token"] as? String, fixture.token)
        XCTAssertEqual((value["remote"] as? [String: Any])?["secret"] as? String, fixture.secret)
        XCTAssertEqual(fixture.credentialReads, 1)
        let descriptor = try CompanionSetupContext.canonical(fixture.context)
        XCTAssertFalse(String(decoding: descriptor, as: UTF8.self).contains(fixture.token))
        XCTAssertFalse(String(decoding: descriptor, as: UTF8.self).contains(fixture.secret))
        XCTAssertFalse(String(decoding: descriptor, as: UTF8.self).contains("synthetic-code"))
    }

    func testChangedSelectedSourceOrHelperNeverReadsCredential() throws {
        for key in ["manifest", "config", "worker", "certificate", "remote"] {
            var fixture = try Fixture()
            fixture.sources[fixture.root + "/" + key] = Data("changed".utf8)
            XCTAssertThrowsError(try fixture.export(), key)
            XCTAssertEqual(fixture.credentialReads, 0)
        }
        var moved = try Fixture()
        XCTAssertThrowsError(try moved.export(helperMatches: false))
        XCTAssertEqual(moved.credentialReads, 0)
    }

    func testResealedIdentityMismatchesStillRefuseBeforeCredentialRead() throws {
        for (key, value) in [("printer_host", "192.168.20.99"), ("printer_serial_sha256", String(repeating: "b", count: 64)),
                             ("controller_certificate_sha256", String(repeating: "a", count: 64)),
                             ("controller_address", "https://other-mac.local:8443"), ("proxy_host", "bad.invalid/path")] {
            var fixture = try Fixture(mutateRemote: { $0[key] = value })
            XCTAssertThrowsError(try fixture.export(), key)
            XCTAssertEqual(fixture.credentialReads, 0)
        }
        var worker = try Fixture(mutateWorker: { $0["expectedPrinterSerial"] = "OTHERPRINTER123" })
        XCTAssertThrowsError(try worker.export())
        XCTAssertEqual(worker.credentialReads, 0)
    }

    func testDescriptorRejectsDuplicateUnknownKeysLimitsAndNonCanonicalEncoding() throws {
        let fixture = try Fixture()
        let raw = try CompanionSetupContext.canonical(fixture.context)
        XCTAssertNoThrow(try CompanionSetupContext.decode(raw))
        XCTAssertThrowsError(try CompanionSetupContext.decode(raw + Data("\n".utf8)))
        let duplicate = Data("{\"kind\":\"unexpected\",".utf8) + raw.dropFirst()
        XCTAssertThrowsError(try CompanionSetupContext.decode(duplicate))
        var changed = fixture.context; changed["private_key"] = "not allowed"
        XCTAssertThrowsError(try CompanionSetupContext.decode(CompanionSetupContext.canonical(changed)))
        XCTAssertThrowsError(try CompanionSetupContext.decode(Data(repeating: 32, count: 65537)))
        XCTAssertFalse(CompanionSetupContext.validAddress("https://127.invalid:8443"))
        XCTAssertFalse(CompanionSetupContext.validAddress("https://192.168.1.2:8443/path"))
        XCTAssertFalse(CompanionSetupContext.validAddress("https://example.com:8443"))
    }

    func testInvalidOwnCredentialCannotProduceExport() throws {
        var locked = try Fixture()
        XCTAssertThrowsError(try locked.export(denied: true))
        XCTAssertEqual(locked.credentialReads, 1)
        for code in [Data(), Data("invalid\n".utf8), Data(repeating: 65, count: 129)] {
            var fixture = try Fixture()
            XCTAssertThrowsError(try fixture.export(code: code))
            XCTAssertEqual(fixture.credentialReads, 1)
        }
    }

    func testPrivateExportNeverReplacesAFileOrFollowsSymlink() throws {
        let root = studioTestTemporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Studio Setup.json"), data = Data("synthetic export".utf8)
        try CompanionSetupFiles.writeNew(data, to: destination)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)
        XCTAssertThrowsError(try CompanionSetupFiles.writeNew(Data("replacement".utf8), to: destination))
        XCTAssertEqual(try Data(contentsOf: destination), data)
        let alias = root.appendingPathComponent("alias.json")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: destination)
        XCTAssertThrowsError(try CompanionSetupFiles.writeNew(Data("replacement".utf8), to: alias))
        XCTAssertEqual(try Data(contentsOf: destination), data)
        XCTAssertEqual(try CompanionSetupFiles.read(destination.path), data)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)
        XCTAssertThrowsError(try CompanionSetupFiles.read(destination.path))
    }

    func testCancellationFencesEverySourceHelperCredentialAndReturnBoundary() throws {
        // descriptor, helper hash, manifest/config/worker/remote/certificate,
        // pre-Keychain, post-Keychain and final returned payload.
        for boundary in 1...10 {
            var fixture = try Fixture()
            XCTAssertThrowsError(try fixture.export(cancelAt: boundary)) { error in
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertEqual(fixture.credentialReads, boundary <= 8 ? 0 : 1)
        }
    }

    func testMaliciousFIFOIsRejectedWithoutWaitingForWriter() throws {
        let directory = studioTestTemporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let fifo = directory.appendingPathComponent("saved-reference.json")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try CompanionSetupFiles.read(fifo.path, maximum: 8192))
    }
}
