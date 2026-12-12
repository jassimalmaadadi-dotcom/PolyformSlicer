import Foundation
import XCTest
@testable import StudioPrinterLinkCore

final class WatchTests: XCTestCase {
    func testCancellationDuringPreparationEndsRemoteWaitWithoutClaimingPrinting() throws {
        for file in [nil, Fixture.printerFile] as [String?] {
            for idle in ["IDLE", "FAILED"] {
                let h = try sent()
                var preparing: [String: Any] = ["gcode_state": "PREPARE"]
                if let file { preparing["gcode_file"] = file }
                h.report(preparing)
                h.report(["gcode_state": idle])
                XCTAssertEqual(h.events("watch").last?["state"] as? String, "attention")
                XCTAssertFalse(h.events("watch").contains { $0["state"] as? String == "printing" })
                XCTAssertEqual(h.channel.projectFileCount(), 1)
            }
        }
    }

    func testOldIdleTransitionsWithoutBusyEvidenceDoNotSettleRemoteWait() throws {
        let h = try sent(after: ["gcode_state": "FINISH", "print_error": 0, "ams": Harness.loadedAMS])
        h.report(["gcode_state": "IDLE"])
        h.report(["gcode_state": "FAILED"])
        XCTAssertTrue(h.events("watch").isEmpty)
        XCTAssertEqual(h.channel.projectFileCount(), 1)
    }

    private func sent() throws -> Harness {
        let h = try Harness()
        h.runToReady()
        h.go()
        h.reply(["result": "success", "err_code": 0], sequence: try XCTUnwrap(h.lastProjectFileSequence))
        return h
    }

    func testAttentionOnPauseOrANewError() throws {
        let paused = try sent()
        paused.report(["gcode_state": "PAUSE", "gcode_file": Fixture.printerFile])
        XCTAssertEqual(paused.events("watch").last?["state"] as? String, "attention")

        let error = try sent()
        error.report(["gcode_state": "PREPARE", "gcode_file": "/sdcard/" + Fixture.printerFile, "print_error": 50_348_044])
        XCTAssertEqual(error.events("watch").map { $0["state"] as? String }, ["attention"])

        let otherFile = try sent()
        otherFile.report(["gcode_state": "PAUSE", "gcode_file": "someone-else.gcode.3mf"])
        otherFile.report(["gcode_state": "RUNNING"])
        XCTAssertTrue(otherFile.events("watch").isEmpty, "Only our file's marker counts")
    }

    /// start -> upload -> go -> success answer, with `idle` as every report
    /// the printer sent before the command (so the merged report holds only it).
    private func sent(after idle: [String: Any]) throws -> Harness {
        let h = try Harness()
        h.command(h.startCommand())
        h.subscribe()
        h.report(idle)
        h.uploader.finish(.success(Fixture.printerFile))
        h.report(idle)
        XCTAssertNotNil(h.events("ready").last)
        h.go()
        h.reply(["result": "success", "err_code": 0], sequence: try XCTUnwrap(h.lastProjectFileSequence))
        XCTAssertEqual(h.events("result").last?["outcome"] as? String, "sent")
        return h
    }

    private func pushalls(_ h: Harness) -> Int {
        h.channel.publishedObjects().filter { ($0["pushing"] as? [String: Any])?["command"] as? String == "pushall" }.count
    }

    private var marker: String { PrintWatch.marker(forPrinterFile: Fixture.printerFile) }

    /// Case (a): the previous job had the same name and FINISHED, and this
    /// session never saw gcode_file. That leftover is never "printing".
    func testLeftoverFinishWithTheSameTaskNameIsNotPrinting() throws {
        let leftover: [String: Any] = ["gcode_state": "FINISH", "subtask_name": "Benchy", "print_error": 0,
                                       "ams": Harness.loadedAMS]
        let h = try sent(after: leftover)
        XCTAssertTrue(h.events("watch").isEmpty, "Nothing is judged on the answer itself")
        XCTAssertEqual(pushalls(h), 3, "A full report is asked for after the answer")
        h.report(leftover)   // the full report repeats the old state
        XCTAssertTrue(h.events("watch").isEmpty, "A repeated FINISH by name is not evidence")
        h.report(["gcode_state": "FAILED", "subtask_name": "Benchy"])
        h.report(["gcode_state": "PREPARE", "subtask_name": "Benchy"])
        h.report(["gcode_state": "RUNNING", "subtask_name": "Benchy"])
        XCTAssertTrue(h.events("watch").isEmpty, "The task name alone never settles the job (nor hints, as it is the old name)")
        h.report(["gcode_file": Fixture.printerFile])
        XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, ["printing"],
                       "Our file, in a state the printer moved to after the command")
    }

    /// A new task name (not the previous job's) carried after the command is
    /// a preparing hint only; printing needs our file.
    func testTaskNameAloneIsOnlyAPreparingHint() throws {
        let h = try sent(after: ["gcode_state": "IDLE", "subtask_name": "Earlier", "print_error": 0,
                                 "ams": Harness.loadedAMS])
        h.report(["gcode_state": "PREPARE", "subtask_name": "Benchy"])
        h.report(["gcode_state": "RUNNING"])
        h.report(["gcode_state": "PAUSE"])
        XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, ["preparing"])
        h.report(["gcode_state": "RUNNING", "gcode_file": Fixture.printerFile])
        XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, ["preparing", "printing"])
    }

    /// Case (b): the marker arrives in a delta while gcode_state still holds
    /// the previous job's FINISH or FAILED.
    func testMarkerOverALeftoverFinishNeedsAStateChange() throws {
        let finished: [String: Any] = ["gcode_state": "FINISH", "gcode_file": "old.gcode.3mf", "subtask_name": "Earlier",
                                       "print_error": 0, "ams": Harness.loadedAMS]
        let h = try sent(after: finished)
        h.report(["gcode_file": "/sdcard/" + Fixture.printerFile])
        XCTAssertTrue(h.events("watch").isEmpty, "The old FINISH is not evidence for the new file")
        h.report(["gcode_state": "FINISH", "gcode_file": Fixture.printerFile, "subtask_name": "Benchy"])
        XCTAssertTrue(h.events("watch").isEmpty, "FINISH unchanged since the publish proves nothing yet")
        h.report(["gcode_state": "PREPARE"])
        h.report(["gcode_state": "FINISH"])
        XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, ["preparing", "completed"],
                       "After it left idle for our file, FINISH is this job's")

        let failed: [String: Any] = ["gcode_state": "FAILED", "gcode_file": "old.gcode.3mf", "subtask_name": "Benchy",
                                     "print_error": 50_348_044, "ams": Harness.loadedAMS]
        let f = try sent(after: failed)
        XCTAssertTrue(f.events("watch").isEmpty)
        f.report(["gcode_file": Fixture.printerFile])
        f.report(["gcode_state": "FAILED", "gcode_file": Fixture.printerFile, "print_error": 50_348_044])
        XCTAssertTrue(f.events("watch").isEmpty, "The same FAILED and the same error as before the command")
        f.report(["print_error": 50_364_437])
        XCTAssertEqual(f.events("watch").map { $0["state"] as? String }, ["attention"], "A new error after the command")

        let idle = try sent(after: ["gcode_state": "IDLE", "gcode_file": "old.gcode.3mf", "print_error": 0,
                                    "ams": Harness.loadedAMS])
        idle.report(["gcode_state": "FINISH", "gcode_file": Fixture.printerFile])
        XCTAssertEqual(idle.events("watch").map { $0["state"] as? String }, ["completed"],
                       "IDLE at publish, FINISH of our file after it: a short print that ran")
    }

    /// Reports between the publish and the answer may predate the printer
    /// processing the command: only reports after the answer count.
    func testReportsBeforeTheAnswerAreNotEvidence() throws {
        let h = try Harness()
        h.runToReady()
        h.go()
        let sequence = try XCTUnwrap(h.lastProjectFileSequence)
        h.report(["gcode_state": "RUNNING", "gcode_file": Fixture.printerFile])
        h.reply(["result": "success", "err_code": 0], sequence: sequence)
        XCTAssertTrue(h.events("watch").isEmpty)
        h.report(["gcode_state": "RUNNING"])
        XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, ["printing"])
    }

    /// Case (c): a reconnected session starts empty; its reports are all after
    /// the command, but a leftover-looking FINISH by name still is not enough.
    func testReconnectedSessionNeedsTheSameEvidence() throws {
        let h = try sent(after: ["gcode_state": "FINISH", "subtask_name": "Benchy", "print_error": 0,
                                 "ams": Harness.loadedAMS])
        h.channel.drop()
        h.advance(10)
        XCTAssertEqual(h.channels.count, 2)
        h.subscribe()
        h.report(["gcode_state": "FINISH", "subtask_name": "Benchy"])
        h.report(["gcode_state": "RUNNING"])
        XCTAssertTrue(h.events("watch").isEmpty, "No marker: a running job by the old name is not ours")
        h.report(["gcode_state": "RUNNING", "gcode_file": Fixture.printerFile])
        XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, ["printing"])
        XCTAssertEqual(h.channels.reduce(0) { $0 + $1.projectFileCount() }, 1)
    }

    func testVerdictUsesOnlyFieldsCarriedAfterTheFence() {
        var report = PrinterReportState()
        report.apply(["gcode_state": "FINISH", "subtask_name": "Benchy", "print_error": 0], at: 1)
        let baseline = WatchBaseline(error: 0, state: "FINISH", jobName: "Benchy")
        func verdict(after: Int, moved: Bool? = nil, marker: String? = nil) -> PrintWatch.Verdict {
            PrintWatch.verdict(report, after: after, marker: marker ?? self.marker, taskName: "Benchy", baseline: baseline,
                               stateMoved: moved ?? PrintWatch.stateMoved(report, after: after, baseline: baseline),
                               preparingReported: false)
        }
        XCTAssertEqual(verdict(after: 1), PrintWatch.Verdict.none, "No report after the fence")
        XCTAssertEqual(verdict(after: 0), PrintWatch.Verdict.none, "FINISH by the old name")
        report.apply(["gcode_file": Fixture.printerFile], at: 2)
        XCTAssertTrue(report.received("gcode_file", after: 1))
        XCTAssertFalse(report.received("gcode_state", after: 1))
        XCTAssertEqual(verdict(after: 1, moved: true), PrintWatch.Verdict.none, "The state was not carried after the fence")
        report.apply(["gcode_state": "FINISH"], at: 3)
        XCTAssertFalse(PrintWatch.stateMoved(report, after: 1, baseline: baseline))
        XCTAssertEqual(verdict(after: 1), PrintWatch.Verdict.none, "Unchanged since the publish")
        XCTAssertEqual(verdict(after: 1, moved: true), PrintWatch.Verdict.completed, "After it moved, FINISH of our file")
        report.apply(["gcode_state": "RUNNING"], at: 4)
        XCTAssertTrue(PrintWatch.stateMoved(report, after: 3, baseline: baseline))
        XCTAssertFalse(PrintWatch.stateMoved(report, after: 4, baseline: baseline))
        XCTAssertEqual(verdict(after: 3), PrintWatch.Verdict.printing)
        XCTAssertEqual(verdict(after: 3, marker: ""), PrintWatch.Verdict.none, "An empty marker matches nothing")
        report.apply(["print_error": 0], at: 5)
        XCTAssertEqual(verdict(after: 3, moved: false), PrintWatch.Verdict.none, "No new error, state not moved")
        report.apply(["print_error": 50_348_044], at: 6)
        XCTAssertEqual(verdict(after: 3, moved: false), PrintWatch.Verdict.attention, "A new error on our file")
    }

    func testUnconfirmedAfterTwentyFiveMinutes() throws {
        let h = try sent()
        h.advance(25 * 60 - 1)
        XCTAssertTrue(h.events("watch").isEmpty)
        h.advance(1)
        XCTAssertEqual(h.events("watch").last?["state"] as? String, "unconfirmed")
        h.report(["gcode_state": "RUNNING", "gcode_file": Fixture.printerFile])
        XCTAssertEqual(h.events("watch").count, 1)
    }

    func testWatchReconnectsReadOnlyAfterADrop() throws {
        let h = try sent()
        h.channel.drop()
        XCTAssertEqual(h.channels.count, 1)
        h.advance(10)
        XCTAssertEqual(h.channels.count, 2, "A new read-only session follows the start")
        h.subscribe()
        XCTAssertEqual(h.channel.publishedObjects().count, 1, "Only pushall on the new session")
        h.report(["gcode_state": "RUNNING", "gcode_file": Fixture.printerFile])
        XCTAssertEqual(h.events("watch").last?["state"] as? String, "printing")
        XCTAssertEqual(h.channels.reduce(0) { $0 + $1.projectFileCount() }, 1)
    }

    func testIdleSessionClosesAfterTwoMinutes() throws {
        let h = try sent()
        h.report(["gcode_state": "RUNNING", "gcode_file": Fixture.printerFile])
        h.advance(119)
        XCTAssertFalse(h.channel.cancelled)
        XCTAssertNotNil(h.engine.session)
        h.advance(1.5)
        XCTAssertTrue(h.channel.cancelled)
        XCTAssertNil(h.engine.session)
        XCTAssertEqual(h.channel.sent.last, Data([0xe0, 0x00]), "MQTT DISCONNECT before closing")
    }

    func testShutdownStopsEverything() throws {
        let h = try Harness()
        h.command(h.startCommand())
        h.subscribe()
        h.idleReport()
        h.command(["cmd": "shutdown"])
        XCTAssertEqual(h.uploader.cancelled, 1)
        XCTAssertTrue(h.channel.cancelled)
        XCTAssertTrue(h.engine.stopped)
        h.uploader.finish(.success(Fixture.printerFile))
        h.go()
        XCTAssertTrue(h.lines.isEmpty)
    }
}

final class NozzleQueryTests: XCTestCase {
    private let body: [String: Any] = ["version": 1, "group_info": [["id": 0, "ext": 1, "dia": 0.4, "vol": "Standard"]]]

    func testQueryPublishesTheHotendQueryAndReturnsTheReply() throws {
        let h = try Harness()
        h.command(["cmd": "nozzle_mapping", "request_id": Fixture.requestID, "body": body])
        XCTAssertEqual(h.channels.count, 1)
        h.subscribe()
        let query = try XCTUnwrap(h.channel.publishedObjects().compactMap { $0["print"] as? [String: Any] }.first)
        XCTAssertEqual(query["command"] as? String, "get_auto_nozzle_mapping")
        XCTAssertEqual(query["version"] as? Int, 1)
        let sequence = try XCTUnwrap(query["sequence_id"] as? String)
        let reply: [String: Any] = ["print": ["command": "get_auto_nozzle_mapping", "sequence_id": sequence,
                                              "result": "success", "mapping": [16, 17]]]
        h.channel.deliver(Harness.publish(reply))
        let event = try XCTUnwrap(h.events("nozzle_mapping").first)
        XCTAssertEqual(event["request_id"] as? String, Fixture.requestID)
        XCTAssertEqual((event["reply"] as? [String: Any])?["mapping"] as? [Int], [16, 17])
        XCTAssertEqual(h.channel.projectFileCount(), 0)
    }

    func testQueryTimesOutAndRefusesDuringAPrint() throws {
        let h = try Harness()
        h.command(["cmd": "nozzle_mapping", "request_id": Fixture.requestID, "body": body])
        h.subscribe()
        h.advance(15)
        XCTAssertEqual(h.events("error").last?["code"] as? String, "mapping_timeout")
        XCTAssertEqual(h.events("error").last?["request_id"] as? String, Fixture.requestID)

        let busy = try Harness()
        busy.runToReady()
        busy.command(["cmd": "nozzle_mapping", "request_id": Fixture.requestID, "body": body])
        XCTAssertEqual(busy.events("error").last?["code"] as? String, "print_job_in_progress")
    }
}

/// The access code goes only into the MQTT CONNECT packet and the FTPS
/// upload request; never into an event, a published command or an error.
final class SecrecyTests: XCTestCase {
    func testCredentialNeverAppearsInOutput() throws {
        var transcripts: [String] = []
        var published: [Data] = []
        var harnesses: [Harness] = []

        let happy = try Harness()
        happy.engine.announce()
        happy.runToReady()
        happy.go()
        happy.reply(["result": "fail", "err_code": 1, "reason": "x"], sequence: try XCTUnwrap(happy.lastProjectFileSequence))
        harnesses.append(happy)

        let refused = try Harness()
        refused.command(refused.startCommand())
        refused.channel.becomeReady()
        refused.channel.deliver(Data([0x20, 0x02, 0x00, 0x05]))
        harnesses.append(refused)

        let query = try Harness()
        query.command(["cmd": "nozzle_mapping", "request_id": Fixture.requestID, "body": ["version": 1]])
        query.subscribe()
        query.advance(15)
        harnesses.append(query)

        for h in harnesses {
            transcripts += h.lines
            published += h.channels.flatMap { $0.publishedJSON() }
        }
        XCTAssertFalse(transcripts.isEmpty)
        for line in transcripts { XCTAssertFalse(line.contains(Fixture.accessCode), line) }
        for json in published { XCTAssertNil(json.range(of: Data(Fixture.accessCode.utf8))) }
        // Only the CONNECT packet (first bytes sent on each session) carries it.
        for h in harnesses {
            for channel in h.channels {
                let carrying = channel.sent.filter { $0.range(of: Data(Fixture.accessCode.utf8)) != nil }
                XCTAssertEqual(carrying.count, 1)
                XCTAssertEqual(carrying.first?.first, 0x10, "MQTT CONNECT")
            }
        }
        XCTAssertEqual(happy.uploader.requests.first?.accessCode, Fixture.accessCode, "The upload gets it directly")
    }
}

/// generate_sources.py --check: byte-identical copies, frozen dependency tree
/// and lockfile pins. Also proves the copied vendor anchors load.
final class GeneratedSourcesTests: XCTestCase {
    static let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testGenerateSourcesCheckPasses() throws {
        let python = URL(fileURLWithPath: "/usr/bin/python3")
        guard FileManager.default.isExecutableFile(atPath: python.path) else { throw XCTSkip("python3 unavailable") }
        let process = Process()
        process.executableURL = python
        process.arguments = ["-I", "-B", Self.packageRoot.appendingPathComponent("generate_sources.py").path, "--check"]
        process.environment = ["PYTHONDONTWRITEBYTECODE": "1", "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.currentDirectoryURL = studioTestTemporaryDirectory
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, text)
        XCTAssertTrue(text.contains(#""network_attempted": false"#), text)
    }

    func testCopiedVendorAnchorsLoad() throws {
        let anchors = try StudioPrinterTrust.loadVendorAnchors(at: Self.packageRoot.appendingPathComponent("Resources/printer.cer"))
        XCTAssertEqual(anchors.count, 5)
        XCTAssertTrue(StudioMQTTCodec.printerCommands.isSuperset(of: ["project_file", "get_auto_nozzle_mapping"]))
    }
}
