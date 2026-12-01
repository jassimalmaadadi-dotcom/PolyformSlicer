import Foundation
import Security
import XCTest
@testable import StudioPrinterLinkCore

final class EnrollmentTests: XCTestCase {
    func testEnrollmentBecomesAvailableWithoutRestartNetworkOrReplay() throws {
        let h = try Harness()
        h.credentials.value = nil
        h.engine.announce()
        XCTAssertEqual(h.events("started").last?["credential"] as? String, "unavailable")
        h.credentials.value = Data(Fixture.accessCode.utf8)
        h.now += 9; h.engine.tick()
        XCTAssertEqual(h.events("started").count, 1)
        h.now += 1; h.engine.tick()
        XCTAssertEqual(h.events("started").last?["credential"] as? String, "ok")
        h.now += 10; h.engine.tick()
        XCTAssertEqual(h.events("started").count, 2, "Unchanged readiness does not pulse the UI")
        h.credentials.value = nil
        h.now += 10; h.engine.tick()
        XCTAssertEqual(h.events("started").last?["credential"] as? String, "unavailable")
        XCTAssertTrue(h.channels.isEmpty)
        XCTAssertTrue(h.uploader.requests.isEmpty)
        XCTAssertTrue(h.events.allSatisfy { $0["event"] as? String == "started" })
    }

    func testCredentialRefreshDoesNotInterruptAnActiveRequest() throws {
        let h = try Harness()
        h.engine.announce()
        h.command(h.startCommand())
        let reads = h.credentials.reads.count
        h.credentials.value = nil
        h.now += 10; h.engine.tick()
        XCTAssertEqual(h.credentials.reads.count, reads)
        XCTAssertEqual(h.events("started").count, 1)
        XCTAssertEqual(h.channels.count, 1)
        XCTAssertTrue(h.uploader.requests.isEmpty)
    }

    func testReadinessPollingWaitsForMappingReplyOrTimeoutWithoutOpeningOrReplaying() throws {
        for timeOut in [false, true] {
            let h = try Harness()
            h.engine.announce()
            let body: [String: Any] = ["version": 1, "group_info": [["id": 0, "ext": 1, "dia": 0.4, "vol": "Standard"]]]
            h.command(["cmd": "nozzle_mapping", "request_id": Fixture.requestID, "body": body])
            h.subscribe()
            let query = try XCTUnwrap(h.channel.publishedObjects().compactMap { $0["print"] as? [String: Any] }
                .first { $0["command"] as? String == "get_auto_nozzle_mapping" })
            let sequence = try XCTUnwrap(query["sequence_id"] as? String)
            let reads = h.credentials.reads.count
            h.credentials.value = nil
            h.now += 10; h.engine.tick()
            XCTAssertEqual(h.credentials.reads.count, reads, "The idle readiness poll must skip an active mapping query")
            XCTAssertEqual(h.events("started").count, 1)
            if timeOut {
                h.now += 5; h.engine.tick()
                XCTAssertEqual(h.events("error").last?["code"] as? String, "mapping_timeout")
                XCTAssertEqual(h.credentials.reads.count, reads, "The timeout tick began with a query in flight")
            } else {
                h.channel.deliver(Harness.publish(["print": [
                    "command": "get_auto_nozzle_mapping", "sequence_id": sequence,
                    "result": "success", "mapping": [16]
                ]]))
                XCTAssertEqual(h.events("nozzle_mapping").count, 1)
            }
            h.engine.tick()
            XCTAssertEqual(h.credentials.reads.count, reads + 1)
            XCTAssertEqual(h.events("started").last?["credential"] as? String, "unavailable")
            XCTAssertEqual(h.events("started").count, 2)
            XCTAssertEqual(h.channels.count, 1, "Readiness refresh cannot open a printer session")
            XCTAssertEqual(h.channel.publishedObjects().compactMap { $0["print"] as? [String: Any] }
                .filter { $0["command"] as? String == "get_auto_nozzle_mapping" }.count, 1)
            XCTAssertEqual(h.channel.projectFileCount(), 0)
            XCTAssertTrue(h.uploader.requests.isEmpty)
        }
    }

    func testCreateUsesDedicatedSerialDigestAndVerifiesOnlyAfterSuccessfulAdd() {
        let secret = Data("synthetic-code".utf8)
        var added: [String: Any] = [:], reads = 0
        let result = CredentialEnrollment.create(serial: Fixture.serial, accessCode: secret, add: { added = $0; return errSecSuccess }, read: { service, account in
            reads += 1
            XCTAssertEqual(service, LinkConfiguration.keychainServiceBase)
            XCTAssertEqual(account, "2419fd42b682cb5434296371fb88d6661737509b7695e8046911d4572419f2ad")
            return secret
        })
        XCTAssertEqual(result, .created); XCTAssertEqual(reads, 1)
        XCTAssertEqual(added[kSecValueData as String] as? Data, secret)
        XCTAssertEqual(added[kSecAttrService as String] as? String, LinkConfiguration.keychainServiceBase)
        XCTAssertEqual(added[kSecAttrAccount as String] as? String, "2419fd42b682cb5434296371fb88d6661737509b7695e8046911d4572419f2ad")
        XCTAssertFalse(String(describing: added.keys).contains(Fixture.serial))
    }

    func testExistingOrDeniedItemIsNeverReadUpdatedOrDeleted() {
        for status in [errSecDuplicateItem, errSecAuthFailed, errSecInteractionNotAllowed] {
            var adds = 0
            let result = CredentialEnrollment.create(serial: Fixture.serial, accessCode: Data("synthetic".utf8), add: { _ in adds += 1; return status }, read: { _, _ in
                XCTFail("No existing credential read"); return Data()
            })
            XCTAssertEqual(adds, 1)
            XCTAssertEqual(result, status == errSecDuplicateItem ? .alreadyExists : .unavailable)
        }
    }

    func testInvalidInputDoesNotReachKeychain() {
        // The shared serial contract accepts 1–63 ASCII alphanumeric bytes;
        // a short word is syntactically valid, while padding/IPs are not.
        for (serial, code) in [("bad serial", Data("valid".utf8)), ("", Data("valid".utf8)),
                               ("127.0.0.1", Data("valid".utf8)), (String(repeating: "A", count: 64), Data("valid".utf8)),
                               (Fixture.serial, Data()),
                               (Fixture.serial, Data("code\n".utf8)), (Fixture.serial, Data(repeating: 65, count: 129))] {
            XCTAssertEqual(CredentialEnrollment.create(serial: serial, accessCode: code, add: { _ in
                XCTFail("Invalid input must not write"); return errSecSuccess
            }, read: { _, _ in XCTFail("Invalid input must not read"); return Data() }), .invalidInput)
        }
    }

    func testFailedReadBackDoesNotReportReadyOrRemoveCreatedItem() {
        XCTAssertEqual(CredentialEnrollment.create(serial: Fixture.serial, accessCode: Data("synthetic".utf8), add: { _ in errSecSuccess }, read: { _, _ in
            throw CredentialError.unavailable
        }), .savedButUnreadable)
        XCTAssertEqual(CredentialEnrollment.create(serial: Fixture.serial, accessCode: Data("synthetic".utf8), add: { _ in errSecSuccess }, read: { _, _ in
            Data("different".utf8)
        }), .savedButUnreadable)
    }

    func testZeroInputInstallationReportIsNotCredentialOrPrintReadiness() {
        let ready = LinkInstallation.report(signature: { true }, mqtt: { true }, ftps: { true })
        XCTAssertEqual(ready["ready_for_enrollment"] as? Bool, true)
        for key in ["credentials_read", "network_created", "print_attempted", "authority_changed"] { XCTAssertEqual(ready[key] as? Bool, false) }
        let bad = LinkInstallation.report(signature: { false }, mqtt: { true }, ftps: { true })
        XCTAssertEqual(bad["ready_for_enrollment"] as? Bool, false)
        let missing = LinkInstallation.report(signature: { true }, mqtt: { true }, ftps: { false })
        XCTAssertEqual(missing["ready_for_enrollment"] as? Bool, false)
    }
}
