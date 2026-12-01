import CryptoKit
import Foundation
import XCTest
@testable import StudioPrinterLinkCore

final class ReplyClassificationTests: XCTestCase {
    /// Identical table to StudioLANPrint.swift:194-208.
    func testClassificationTable() {
        let cases: [([String: Any], PrintOutcome, Int)] = [
            (["result": "success", "err_code": 0], .sent, 0),
            (["result": "success"], .sent, 0),
            (["result": "SUCCESS", "err_code": "0"], .sent, 0),
            (["result": "success", "err_code": 50_348_044], .refused, 50_348_044),
            (["result": "success", "err_code": "7"], .refused, 7),
            (["result": "fail"], .refused, 0),
            (["result": "failed", "reason": "busy"], .refused, 0),
            (["result": "FAIL", "err_code": 0], .refused, 0),
            (["err_code": 3], .refused, 3),
            ([:], .unknown, 0),
            (["result": "ok"], .unknown, 0),
            (["result": "pending", "err_code": 0], .unknown, 0),
            (["result": 1], .unknown, 0),
            (["result": "success", "err_code": "x"], .sent, 0),
            (["result": "success", "err_code": true], .refused, 1), // NSNumber, as on the iPad
        ]
        for (reply, outcome, code) in cases {
            let value = ReplyClassifier.classify(reply)
            XCTAssertEqual(value.outcome, outcome, "\(reply)")
            XCTAssertEqual(value.errCode, code, "\(reply)")
        }
        XCTAssertEqual(ReplyClassifier.classify(["result": "failed", "reason": "busy"]).reason, "busy")
    }

    func testEngineOutcomes() throws {
        func run(_ body: (Harness, String) -> Void) throws -> [String: Any]? {
            let h = try Harness()
            h.runToReady()
            h.go()
            let sequence = try XCTUnwrap(h.lastProjectFileSequence)
            body(h, sequence)
            XCTAssertEqual(h.channel.projectFileCount(), 1, "Never resent")
            return h.events("result").last
        }
        let refused = try run { h, s in h.reply(["result": "fail", "err_code": 50_348_044, "reason": "busy\u{7}"], sequence: s) }
        XCTAssertEqual(refused?["outcome"] as? String, "refused")
        XCTAssertEqual(refused?["err_code"] as? Int, 50_348_044)
        XCTAssertEqual(refused?["reason"] as? String, "busy")

        let unclear = try run { h, s in h.reply(["result": "pending"], sequence: s) }
        XCTAssertEqual(unclear?["outcome"] as? String, "unknown")

        let silent = try run { h, _ in h.advance(19.9); XCTAssertTrue(h.events("result").isEmpty); h.advance(0.2) }
        XCTAssertEqual(silent?["outcome"] as? String, "unknown")
        XCTAssertTrue(silent?["err_code"] is NSNull)
        XCTAssertEqual(silent?["reason"] as? String, "no_reply")

        let dropped = try run { h, _ in h.channel.drop() }
        XCTAssertEqual(dropped?["outcome"] as? String, "unknown")
        XCTAssertEqual(dropped?["reason"] as? String, "connection_lost")

        let mismatched = try run { h, s in
            h.reply(["result": "success"], sequence: "1") // another sequence
            let other: [String: Any] = ["print": ["command": "get_auto_nozzle_mapping", "sequence_id": s, "result": "success"]]
            h.channel.deliver(Harness.publish(other)) // same sequence, other command
            XCTAssertTrue(h.events("result").isEmpty)
            h.reply(["result": "success", "err_code": 0], sequence: s)
        }
        XCTAssertEqual(mismatched?["outcome"] as? String, "sent")

        let numericSequence = try run { h, s in
            let reply: [String: Any] = ["print": ["command": "project_file", "sequence_id": Int(s)!, "result": "success"]]
            h.channel.deliver(Harness.publish(reply))
        }
        XCTAssertEqual(numericSequence?["outcome"] as? String, "sent", "A numeric sequence_id matches, as on the iPad")
    }

    func testLateReplyAfterUnknownChangesNothing() throws {
        let h = try Harness()
        h.runToReady()
        h.go()
        let sequence = try XCTUnwrap(h.lastProjectFileSequence)
        h.advance(20)
        let count = h.lines.count
        h.reply(["result": "success"], sequence: sequence)
        XCTAssertEqual(h.lines.count, count)
    }

    func testTransportFailureAfterHandoffIsUnknown() throws {
        let h = try Harness()
        h.runToReady()
        h.channel.sendSucceeds = false
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1)
        XCTAssertEqual(h.lastEvent?["event"] as? String, "result")
        XCTAssertEqual(h.lastEvent?["outcome"] as? String, "unknown", "Handed to the transport: never reported as not sent")
        XCTAssertTrue(h.events("not_sent").isEmpty)
    }
}

final class PreflightTests: XCTestCase {
    private func notSent(_ h: Harness) -> (stage: String?, code: String?) {
        let event = h.events("not_sent").last
        return (event?["stage"] as? String, event?["code"] as? String)
    }

    func testCredentialUnavailableNeverConnects() throws {
        let h = try Harness()
        h.credentials.value = nil
        h.engine.announce()
        XCTAssertEqual(h.events("started").first?["credential"] as? String, "unavailable")
        XCTAssertEqual(h.events("started").first?["version"] as? String, PrintLinkEngine.version)
        h.command(h.startCommand())
        XCTAssertEqual(notSent(h).stage, "preflight")
        XCTAssertEqual(notSent(h).code, "credential_unavailable")
        XCTAssertTrue(h.channels.isEmpty)
        h.credentials.value = Data([0x41, 0x0a])
        h.command(h.startCommand(jobID: Fixture.otherJobID))
        XCTAssertEqual(notSent(h).code, "credential_unavailable", "Control characters are refused")
    }

    func testCredentialLookupUsesTheHelpersOwnItem() throws {
        let h = try Harness()
        h.engine.announce()
        let read = try XCTUnwrap(h.credentials.reads.first)
        XCTAssertEqual(read.service, "org.polyform.Studio.controller-print")
        let expected = SHA256.hash(data: Data(Fixture.serial.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(read.account, expected, "Account is the lowercase SHA-256 of the serial")
        let query = KeychainCredentialProvider.query(service: "s", account: "a")
        XCTAssertEqual(query[kSecUseAuthenticationUI as String] as? String, kSecUseAuthenticationUIFail as String,
                       "A failed read never prompts")
    }

    func testArtifactMustBeTheStagedReadOnlyFile() throws {
        let h = try Harness()
        h.command(h.startCommand(path: "/etc/hosts"))
        XCTAssertEqual(notSent(h).code, "artifact_invalid")
        let ids = ["10000000-0000-4000-8000-000000000001", "10000000-0000-4000-8000-000000000002",
                   "10000000-0000-4000-8000-000000000003", "10000000-0000-4000-8000-000000000004"]
        h.command(h.startCommand(jobID: ids[0], path: h.root.appendingPathComponent("missing.3mf").path))
        XCTAssertEqual(notSent(h).code, "artifact_missing")
        h.command(h.startCommand(jobID: ids[1], byteCount: 10))
        XCTAssertEqual(notSent(h).code, "artifact_invalid")
        h.command(h.startCommand(jobID: ids[2], path: h.root.path + "/../" + h.root.lastPathComponent + "/x/../" +
                                 h.artifact.lastPathComponent))
        XCTAssertEqual(notSent(h).code, "artifact_invalid")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: h.artifact.path)
        h.command(h.startCommand(jobID: ids[3]))
        XCTAssertEqual(notSent(h).code, "artifact_invalid")
        XCTAssertTrue(h.channels.isEmpty)
        XCTAssertTrue(h.credentials.reads.isEmpty, "Artifact checks run before the credential is read")
    }

    func testPrinterMustBeIdleAndFresh() throws {
        let busy = try Harness()
        busy.command(busy.startCommand())
        busy.subscribe()
        busy.report(["gcode_state": "RUNNING", "ams": Harness.loadedAMS])
        XCTAssertEqual(notSent(busy).code, "printer_busy")
        XCTAssertEqual(notSent(busy).stage, "preflight")
        XCTAssertTrue(busy.uploader.requests.isEmpty)

        let stale = try Harness()
        stale.command(stale.startCommand())
        stale.subscribe()
        stale.advance(9.5)
        XCTAssertTrue(stale.lines.isEmpty)
        stale.advance(0.5)
        XCTAssertEqual(notSent(stale).code, "printer_status_stale")
        XCTAssertTrue(stale.uploader.requests.isEmpty)

        let partial = try Harness()
        partial.command(partial.startCommand())
        partial.subscribe()
        partial.report(["nozzle_temper": 25]) // a delta without gcode_state is not enough
        XCTAssertTrue(partial.uploader.requests.isEmpty)
        partial.idleReport()
        XCTAssertEqual(partial.uploader.requests.count, 1)

        for state in ["FINISH", "FAILED", "idle"] {
            let h = try Harness()
            h.command(h.startCommand())
            h.subscribe()
            h.idleReport(["gcode_state": state])
            XCTAssertEqual(h.uploader.requests.count, 1, state)
        }
    }

    func testMappingIsCheckedAgainstTheLiveReport() throws {
        func run(_ mapping2: [[String: Int]], ams: [String: Any] = Harness.loadedAMS, extra: [String: Any] = [:]) throws -> String? {
            let h = try Harness()
            var project = Harness.defaultProject
            var mapping = project["mapping"] as! [String: Any]
            mapping["ams_mapping"] = mapping2.map { _ in 0 }
            mapping["ams_mapping2"] = mapping2
            project["mapping"] = mapping
            h.command(h.startCommand(project: project))
            h.subscribe()
            var fields = extra
            fields["ams"] = ams
            h.idleReport(fields)
            return h.uploader.requests.isEmpty ? (h.events("not_sent").last?["code"] as? String) : nil
        }
        XCTAssertNil(try run([["ams_id": 0, "slot_id": 0]]))
        XCTAssertEqual(try run([["ams_id": 0, "slot_id": 1]]), "mapped_slot_empty")
        XCTAssertEqual(try run([["ams_id": 0, "slot_id": 3]]), "mapped_slot_empty")
        XCTAssertEqual(try run([["ams_id": 1, "slot_id": 0]]), "mapped_ams_missing")
        XCTAssertEqual(try run([["ams_id": 255, "slot_id": 255]]), "no_mapped_filament")
        XCTAssertEqual(try run([["ams_id": 255, "slot_id": 0]]), "mapped_slot_empty")
        XCTAssertNil(try run([["ams_id": 255, "slot_id": 0]], extra: ["vt_tray": ["id": "255", "tray_type": "PETG"]]))
        XCTAssertNil(try run([["ams_id": 254, "slot_id": 0]],
                             extra: ["vir_slot": [["id": "254", "tray_type": "PLA"], ["id": "255", "tray_type": ""]]]))
        XCTAssertNil(try run([["ams_id": 0, "slot_id": 0]], ams: ["ams": [["id": 0, "tray": [["id": 0, "tray_type": "PLA"]]]]]),
                     "Numeric IDs compare as text, as the bridge rule does")
    }

    func testConnectionFailuresEndThePreflight() throws {
        let tls = try Harness()
        tls.command(tls.startCommand())
        tls.channel.onState?(.failed("tls_rejected"))
        XCTAssertEqual(notSent(tls).code, "tls_rejected")
        XCTAssertTrue(tls.channel.cancelled)

        let auth = try Harness()
        auth.command(auth.startCommand())
        auth.channel.becomeReady()
        auth.channel.deliver(Data([0x20, 0x02, 0x00, 0x05]))
        XCTAssertEqual(notSent(auth).code, "authentication_rejected")

        let timeout = try Harness()
        timeout.command(timeout.startCommand())
        timeout.advance(25)
        XCTAssertEqual(notSent(timeout).code, "connection_timeout")
    }

    func testInvalidBusyAndRepeatedStarts() throws {
        let h = try Harness()
        var bad = h.startCommand()
        bad["plate_index"] = true
        h.command(bad)
        XCTAssertEqual(notSent(h).code, "invalid_request")
        XCTAssertTrue(h.channels.isEmpty)

        let live = try Harness()
        live.command(live.startCommand())
        live.subscribe()
        live.idleReport()
        live.command(live.startCommand()) // same ID while uploading: ignored, never ends the live job
        XCTAssertTrue(live.lines.isEmpty)
        live.command(live.startCommand(jobID: Fixture.otherJobID))
        XCTAssertEqual(live.events("not_sent").last?["job_id"] as? String, Fixture.otherJobID)
        XCTAssertEqual(notSent(live).code, "busy")
        live.uploader.finish(.success(Fixture.printerFile))
        live.idleReport()
        XCTAssertEqual(live.events("ready").count, 1)
    }

    func testUploadFailureIsNotSent() throws {
        let h = try Harness()
        h.command(h.startCommand())
        h.subscribe()
        h.idleReport()
        h.uploader.finish(.failure(UploadFailure(stage: .upload, code: "upload_timeout_partial_file_possible")))
        XCTAssertEqual(notSent(h).stage, "upload")
        XCTAssertEqual(notSent(h).code, "upload_timeout_partial_file_possible")
        XCTAssertTrue(h.events("ready").isEmpty)
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 0)

        let changed = try Harness()
        changed.command(changed.startCommand())
        changed.subscribe()
        changed.idleReport()
        changed.uploader.finish(.failure(UploadFailure(stage: .preflight, code: "artifact_changed")))
        XCTAssertEqual(notSent(changed).stage, "preflight")
    }
}
