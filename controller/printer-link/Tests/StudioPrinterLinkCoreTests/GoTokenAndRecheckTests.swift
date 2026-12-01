import Foundation
import XCTest
@testable import StudioPrinterLinkCore

/// project_file is published only for the job awaiting go, with its one-time
/// token, within 10 s of ready, and after re-checking the same session, a
/// fresh (<5 s) report and an idle printer. Every refusal publishes nothing.
final class GoTokenAndRecheckTests: XCTestCase {
    func testHappyPathPublishesOnceThenWatchesTheStart() throws {
        let h = try Harness()
        h.engine.announce()
        XCTAssertEqual(h.events("started").first?["credential"] as? String, "ok")
        h.command(h.startCommand())
        XCTAssertEqual(h.channels.count, 1)
        XCTAssertTrue(h.channel.started)
        h.subscribe()
        let pushall = { h.channel.publishedObjects().filter { ($0["pushing"] as? [String: Any])?["command"] as? String == "pushall" }.count }
        XCTAssertEqual(pushall(), 1, "Preflight asks for a full report")
        XCTAssertTrue(h.uploader.requests.isEmpty, "No upload before a fresh idle report")
        h.idleReport()
        let upload = try XCTUnwrap(h.uploader.requests.first)
        XCTAssertEqual(upload.chain, Fixture.chain, "Upload is bound to the chain this MQTT session verified")
        XCTAssertEqual(upload.session, h.engine.session?.id)
        XCTAssertEqual(upload.host, "192.168.1.20")
        XCTAssertEqual(upload.serial, Fixture.serial)
        XCTAssertEqual(upload.byteCount, h.artifactBytes.count)
        XCTAssertEqual(upload.sha256, String(repeating: "a", count: 64))
        XCTAssertEqual(upload.artifact.path, h.artifact.path)
        h.uploader.report(1024)
        h.uploader.report(2048) // within 0.5 s: coalesced
        h.now += 1
        h.uploader.report(h.artifactBytes.count)
        XCTAssertEqual(h.events("upload_progress").map { $0["confirmed_bytes"] as? Int }, [1024, 4096])
        h.uploader.finish(.success(Fixture.printerFile))
        XCTAssertEqual(pushall(), 2, "Re-check after the upload asks for a fresh report")
        XCTAssertTrue(h.events("ready").isEmpty)
        h.idleReport()
        let ready = try XCTUnwrap(h.events("ready").first)
        XCTAssertEqual(Set(ready.keys), ["event", "job_id", "token", "printer_file", "report_age_ms"])
        XCTAssertEqual(ready["token"] as? String, Fixture.token)
        XCTAssertEqual(ready["printer_file"] as? String, Fixture.printerFile)
        XCTAssertEqual(ready["report_age_ms"] as? Int, 0)
        XCTAssertEqual(h.channel.projectFileCount(), 0, "Nothing is published before go")

        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1)
        let sequence = try XCTUnwrap(h.lastProjectFileSequence)
        h.reply(["result": "success", "err_code": 0], sequence: sequence)
        let result = try XCTUnwrap(h.events("result").first)
        XCTAssertEqual(result["outcome"] as? String, "sent")
        XCTAssertEqual(result["err_code"] as? Int, 0)
        h.report(["gcode_state": "PREPARE", "gcode_file": Fixture.printerFile])
        h.report(["gcode_state": "PREPARE"])
        h.report(["gcode_state": "RUNNING"])
        XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, ["preparing", "printing"])
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1, "Published exactly once")
        XCTAssertEqual(h.events.map { $0["event"] as? String },
                       ["started", "upload_progress", "upload_progress", "ready", "result", "watch", "watch"])
    }

    func testBrokerPubackIsNotPrinterAcceptanceAndNeverTriggersRetry() throws {
        let h = try Harness()
        h.runToReady(); h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1)
        h.channel.deliver(Data([0x40, 0x02, 0x00, 0x07]))
        XCTAssertTrue(h.events("result").isEmpty)
        XCTAssertTrue(h.events("watch").isEmpty)
        XCTAssertTrue(h.engine.session?.isSubscribed == true)
        h.now += 21; h.engine.tick()
        XCTAssertEqual(h.events("result").last?["outcome"] as? String, "unknown")
        XCTAssertEqual(h.channel.projectFileCount(), 1)
    }

    func testWrongTokenEndsTheJobWithoutPublishing() throws {
        let h = try Harness()
        h.runToReady()
        h.go(token: String(repeating: "cd", count: 32))
        XCTAssertEqual(h.lastEvent?["event"] as? String, "not_sent")
        XCTAssertEqual(h.lastEvent?["stage"] as? String, "command")
        XCTAssertEqual(h.lastEvent?["code"] as? String, "go_rejected")
        let count = h.lines.count
        h.go() // the right token afterwards is still refused: one attempt only
        XCTAssertEqual(h.channel.projectFileCount(), 0)
        XCTAssertEqual(h.lines.count, count)
    }

    func testLateTokenNeverPublishes() throws {
        let h = try Harness()
        h.runToReady()
        h.advance(10.5)
        XCTAssertEqual(h.lastEvent?["code"] as? String, "go_expired")
        XCTAssertEqual(h.lastEvent?["stage"] as? String, "command")
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 0)

        let late = try Harness()
        late.runToReady()
        late.now += 10.5 // before any tick noticed the deadline
        late.go()
        XCTAssertEqual(late.lastEvent?["code"] as? String, "go_expired")
        XCTAssertEqual(late.channel.projectFileCount(), 0)
    }

    func testDuplicateTokenPublishesOnce() throws {
        let h = try Harness()
        h.runToReady()
        h.go()
        let count = h.lines.count
        h.go()
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1)
        XCTAssertEqual(h.lines.count, count, "A repeated go produces no event")
        let sequence = try XCTUnwrap(h.lastProjectFileSequence)
        h.reply(["result": "success", "err_code": 0], sequence: sequence)
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1)
    }

    func testGoForAnotherJobOrBeforeReadyIsIgnored() throws {
        let h = try Harness()
        h.command(h.startCommand())
        h.subscribe()
        h.idleReport()
        h.go() // during the upload
        XCTAssertEqual(h.channel.projectFileCount(), 0)
        XCTAssertTrue(h.lines.isEmpty)
        h.uploader.finish(.success(Fixture.printerFile))
        h.idleReport()
        h.go(jobID: Fixture.otherJobID)
        XCTAssertEqual(h.channel.projectFileCount(), 0)
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1)
    }

    func testRecheckRefusesWhenThePrinterBecameBusy() throws {
        let h = try Harness()
        h.runToReady()
        h.report(["gcode_state": "RUNNING"])
        h.go()
        XCTAssertEqual(h.lastEvent?["event"] as? String, "not_sent")
        XCTAssertEqual(h.lastEvent?["code"] as? String, "printer_busy")
        XCTAssertEqual(h.lastEvent?["stage"] as? String, "command")
        XCTAssertEqual(h.channel.projectFileCount(), 0)
    }

    func testRecheckRefusesAStaleReport() throws {
        let h = try Harness()
        h.runToReady()
        h.now += 6 // inside the 10 s go window, outside the 5 s freshness
        h.go()
        XCTAssertEqual(h.lastEvent?["code"] as? String, "printer_status_stale")
        XCTAssertEqual(h.channel.projectFileCount(), 0)

        let fresh = try Harness()
        fresh.runToReady()
        fresh.now += 4.9
        fresh.go()
        XCTAssertEqual(fresh.channel.projectFileCount(), 1)
    }

    func testRecheckRefusesAnotherSession() throws {
        let h = try Harness()
        h.runToReady()
        h.channel.drop()
        XCTAssertEqual(h.lastEvent?["code"] as? String, "session_changed")
        XCTAssertEqual(h.lastEvent?["stage"] as? String, "command")
        h.go()
        XCTAssertEqual(h.channels.count, 1, "No reconnect is made to publish")
        XCTAssertEqual(h.channels.flatMap { $0.publishedObjects() }.filter {
            ($0["print"] as? [String: Any])?["command"] as? String == "project_file" }.count, 0)
    }

    func testSessionLostDuringUploadFailsAfterTheUpload() throws {
        let h = try Harness()
        h.command(h.startCommand())
        h.subscribe()
        h.idleReport()
        h.channel.drop()
        XCTAssertTrue(h.lines.isEmpty, "The upload is left to finish; no partial cancel")
        h.uploader.finish(.success(Fixture.printerFile))
        XCTAssertEqual(h.lastEvent?["code"] as? String, "session_changed")
        XCTAssertEqual(h.lastEvent?["stage"] as? String, "command")
        XCTAssertTrue(h.events("ready").isEmpty)
    }

    func testPostUploadBusyOrSilentPrinterGetsNoReady() throws {
        let busy = try Harness()
        busy.command(busy.startCommand())
        busy.subscribe()
        busy.idleReport()
        busy.uploader.finish(.success(Fixture.printerFile))
        busy.report(["gcode_state": "PREPARE"])
        XCTAssertEqual(busy.lastEvent?["code"] as? String, "printer_busy")
        XCTAssertTrue(busy.events("ready").isEmpty)

        let silent = try Harness()
        silent.command(silent.startCommand())
        silent.subscribe()
        silent.idleReport()
        silent.uploader.finish(.success(Fixture.printerFile))
        silent.advance(10)
        XCTAssertEqual(silent.lastEvent?["code"] as? String, "printer_status_stale")
        XCTAssertEqual(silent.lastEvent?["stage"] as? String, "command")
        XCTAssertTrue(silent.events("ready").isEmpty)
    }

    func testTokenFailureEndsWithoutReady() throws {
        let h = try Harness()
        h.tokens = []
        h.runToReady()
        XCTAssertTrue(h.events("ready").isEmpty)
        XCTAssertEqual(h.lastEvent?["code"] as? String, "token_unavailable")
    }

    func testTokenComparison() {
        XCTAssertTrue(PrintLinkEngine.equal(Fixture.token, Fixture.token))
        XCTAssertFalse(PrintLinkEngine.equal(Fixture.token, String(Fixture.token.dropLast()) + "c"))
        XCTAssertFalse(PrintLinkEngine.equal(Fixture.token, String(Fixture.token.dropLast())))
        let random = try? XCTUnwrap(PrintLinkEngine.randomToken())
        XCTAssertEqual(random?.count, 64)
        XCTAssertNotEqual(PrintLinkEngine.randomToken(), PrintLinkEngine.randomToken())
    }
}
