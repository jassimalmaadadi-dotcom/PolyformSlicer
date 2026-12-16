import CryptoKit
import Foundation
import UIKit
import XCTest
@testable import Studio

@MainActor final class StudioPrintUsageSpy: StudioPrintUsageRecording {
    var enabled = true
    var capture: StudioUsageSharing?
    var events: [StudioUsageSharing.Event] = []
    var routes: [StudioUsageSharing.Route] = []
    var keys: [String] = []
    var milestones: [StudioUsageSharing.PrintMetric] = []
    var reasons: [StudioUsageSharing.PrintMetric] = []
    var recovered: [String] = []
    func printMilestone(_ metric: StudioUsageSharing.PrintMetric, jobKey: String, startedAt: Date) {
        milestones.append(metric)
        capture?.printMilestone(metric, jobKey: jobKey, startedAt: startedAt)
    }
    func recoverPrintStart(jobKey: String, startedAt: Date) {
        recovered.append(jobKey)
        capture?.recoverPrintStart(jobKey: jobKey, startedAt: startedAt)
    }
    func printOutcome(_ event: StudioUsageSharing.Event, route: StudioUsageSharing.Route, jobKey: String, startedAt: Date) {
        printOutcome(event, route: route, jobKey: jobKey, startedAt: startedAt, reason: nil)
    }
    func printOutcome(_ event: StudioUsageSharing.Event, route: StudioUsageSharing.Route, jobKey: String,
                      startedAt: Date, reason: StudioUsageSharing.PrintMetric?) {
        if let reason { reasons.append(reason) }
        XCTAssertTrue(enabled)
        events.append(event)
        routes.append(route)
        keys.append(jobKey)
        capture?.printOutcome(event, route: route, jobKey: jobKey, startedAt: startedAt, reason: reason)
    }
}

private actor BlockingSyntheticUpload {
    private var continuation: CheckedContinuation<String, Error>?
    private var started = false
    func upload() async throws -> String {
        started = true
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func didStart() -> Bool { started }
    func finish() { continuation?.resume(returning: "native-fixture.gcode.3mf"); continuation = nil }
}

private final class PrintReviewClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 100
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
    func now() -> TimeInterval { lock.withLock { time } }
    func receipt() -> StudioDeviceStore.TransportReceipt {
        let time = now()
        return .init(receivedAt: Date(timeIntervalSince1970: time), receivedUptime: time)
    }
}

/// Keep the production limiter between the actual Direct sender and the
/// synthetic subscription, including its initial full read and command reply.
private final class LimitedPrintTransport: StudioLANTransport {
    let clock = PrintReviewClock()
    lazy var limiter = StudioStatusRequestLimiter(clock: clock.now)
    let wire = AuthorityGraceTransport()
    var verifiedCertificateChain: [Data]? { wire.verifiedCertificateChain }
    var reads: [StudioStatusRequestLimiter.PrintRead] = []
    var onRead: ((StudioStatusRequestLimiter.PrintRead) -> Void)?
    private var serial = ""
    private var emit: (@Sendable (StudioLANEvent) -> Void)?
    private(set) var monitorAttempts = 0

    func message(_ bytes: Data) { emit?(.message(bytes)) }
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        self.serial = serial
        emit = event
        wire.connect(host: host, serial: serial, accessCode: accessCode, event: event)
        requestFullStatus()
    }
    func disconnect() { wire.disconnect() }
    func requestFullStatus() {
        monitorAttempts += 1
        if limiter.request(serial: serial) == .sent { wire.requestFullStatus() }
    }
    func requestPrintStatus(_ read: StudioStatusRequestLimiter.PrintRead, serial: String) -> StudioStatusRequestLimiter.Decision {
        XCTAssertEqual(serial, self.serial)
        let decision = limiter.requestForPrint(read, serial: serial)
        if decision == .sent { reads.append(read); onRead?(read) }
        return decision
    }
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) {
        wire.sendPrinterCommand(json, completion: completion)
    }
}

/// Local (LAN-only + Developer Mode) printing: the command allow-list, the
/// print command's fields, Bambu's tray numbering and the job record's rules.
/// No network and no printer.
@MainActor final class StudioLANPrintTests: XCTestCase {
    private let serial = "31BTEST000001"

    func testOnlyThePrintAndHotendCommandsCanBeSent() throws {
        let allowed = try JSONSerialization.data(withJSONObject: ["print": ["command": "project_file", "sequence_id": "30001"]])
        let frame = try StudioMQTTCodec.printerCommand(serial: serial, json: allowed)
        XCTAssertEqual(frame.first, 0x30, "QoS 0 PUBLISH without retain")
        XCTAssertNotNil(frame.range(of: Data("device/\(serial)/request".utf8)))
        XCTAssertNoThrow(try StudioMQTTCodec.printerCommand(serial: serial, json: try JSONSerialization.data(
            withJSONObject: ["print": ["command": "get_auto_nozzle_mapping", "sequence_id": "30002"]])))
        let rejected: [[String: Any]] = [
            ["print": ["command": "gcode_line", "sequence_id": "1", "param": "G28"]],
            ["print": ["command": "stop", "sequence_id": "1"]],
            ["print": ["command": "project_file"]],
            ["print": ["command": "project_file", "sequence_id": "x1"]],
            ["print": ["command": "project_file", "sequence_id": "1"], "system": ["command": "ledctrl"]],
            ["pushing": ["command": "pushall", "sequence_id": "1"]],
        ]
        for value in rejected {
            XCTAssertThrowsError(try StudioMQTTCodec.printerCommand(serial: serial,
                json: try JSONSerialization.data(withJSONObject: value)), "\(value)")
        }
        XCTAssertThrowsError(try StudioMQTTCodec.printerCommand(serial: "not a serial", json: allowed))
    }

    func testExactLocalTaskTypeAndFinishOnlyEvidence() throws {
        for (raw, matches) in [("42", true), ("\"42\"", true), ("\"042\"", false), ("42.0", false),
                               ("true", false), ("0", false), ("2147483648", false)] {
            let value = try JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed])
            XCTAssertEqual(StudioPrinterJobReport.localID(PrinterJSON(value)) == "42", matches)
        }
        var watch = StudioLANStartWatch(marker: "native-unique", taskName: "A",
            baseline: .init(state: "IDLE", gcodeFile: nil, jobName: nil, printError: 0))
        XCTAssertEqual(watch.observe(.init(state: "FINISH", gcodeFile: "native-unique.gcode.3mf", jobName: "A", printError: 0)), .completed)
        let job = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .completed, taskName: "A")
        XCTAssertTrue(job.finished)
        XCTAssertFalse(job.blocks)
        XCTAssertEqual(job.headline, "Print completed")
    }

    func testPostUploadEvidenceMustArriveStrictlyAfterTransfer() {
        let date = Date()
        let boundary = StudioDeviceStore.TransportReceipt(receivedAt: date, receivedUptime: 12)
        XCTAssertFalse(boundary.arrived(after: boundary))
        XCTAssertFalse(StudioDeviceStore.TransportReceipt(receivedAt: date, receivedUptime: 11).arrived(after: boundary))
        XCTAssertFalse(StudioDeviceStore.TransportReceipt(receivedAt: date.addingTimeInterval(-1), receivedUptime: 13).arrived(after: boundary))
        XCTAssertTrue(StudioDeviceStore.TransportReceipt(receivedAt: date, receivedUptime: 13).arrived(after: boundary))
        func timely(wall: TimeInterval, uptime: TimeInterval) -> Bool {
            StudioDeviceStore.TransportReceipt(receivedAt: date.addingTimeInterval(wall), receivedUptime: 12 + uptime)
                .arrived(after: boundary, within: 10)
        }
        XCTAssertTrue(timely(wall: 9.95, uptime: 9.95))
        XCTAssertFalse(timely(wall: 9.95, uptime: 10.05))
        XCTAssertFalse(timely(wall: 10.05, uptime: 9.95))
    }

    func testExternalSourceUsesOnlyOneReportedLoadedHolder() throws {
        typealias Holder = StudioPrinterSyncObservedInventory.ExternalHolder
        for id in [254, 255] {
            let slot: [String: Any] = ["id": String(id), "tray_type": "PLA"]
            XCTAssertEqual(Holder.read(["vt_tray": PrinterJSON(slot)])?.id, id)
            XCTAssertEqual(Holder.read(["vir_slot": PrinterJSON([slot])])?.id, id)
            XCTAssertNil(Holder.read(["vt_tray": PrinterJSON(slot), "vir_slot": PrinterJSON([slot, slot])]))
            XCTAssertNil(Holder.read(["vt_tray": PrinterJSON(["id": id])]))
            XCTAssertNil(Holder.read(["vt_tray": PrinterJSON(["id": String(id), "tray_type": ""])]))
        }
        XCTAssertNil(Holder.read([:]))
        let raw = try JSONSerialization.jsonObject(with: Data(StudioDeviceUIFixture.a1MiniCapturedStatus.utf8))
        let report = try XCTUnwrap(PrinterJSON(raw).object?["print"]?.object)
        XCTAssertEqual(Holder.read(report)?.id, 254)
    }

    func testProjectFileCarriesPlateFileMappingAndOptions() throws {
        let (folder, package) = try makePackage()
        defer { try? FileManager.default.removeItem(at: folder) }
        let request = StudioLANPrinter.Request(package: package, taskName: "Benchy", plateIndex: 2,
            amsMapping: [0, -1], amsMapping2: [["ams_id": 0, "slot_id": 0], ["ams_id": 255, "slot_id": 255]],
            nozzleMapping: [16], useAMS: true, bedLeveling: 2, flowCalibration: 0, nozzleOffsetCalibration: 2, timelapse: false)
        let fields = StudioLANPrinter.projectFile(request, file: "native-x.gcode.3mf")
        XCTAssertEqual(fields["command"] as? String, "project_file")
        XCTAssertEqual(fields["param"] as? String, "Metadata/plate_2.gcode")
        XCTAssertEqual(fields["url"] as? String, "ftp:///native-x.gcode.3mf")
        XCTAssertEqual(fields["subtask_name"] as? String, "Benchy")
        XCTAssertEqual(fields["ams_mapping"] as? [Int], [0, -1])
        XCTAssertEqual(fields["ams_mapping2"] as? [[String: Int]], [["ams_id": 0, "slot_id": 0], ["ams_id": 255, "slot_id": 255]])
        XCTAssertEqual(fields["nozzle_mapping"] as? [Int], [16])
        XCTAssertEqual(fields["use_ams"] as? Bool, true)
        XCTAssertEqual(fields["bed_leveling"] as? Bool, false, "As Bambu Studio: the boolean means On; Auto is the integer field")
        XCTAssertEqual(fields["flow_cali"] as? Bool, false)
        XCTAssertEqual(fields["vibration_cali"] as? Bool, false)
        XCTAssertEqual(fields["auto_bed_leveling"] as? Int, 2)
        XCTAssertEqual(fields["extrude_cali_flag"] as? Int, 0)
        XCTAssertEqual(fields["extrude_cali_manual_mode"] as? Int, 0)
        XCTAssertEqual(fields["nozzle_offset_cali"] as? Int, 2)
        XCTAssertEqual(fields["cfg"] as? String, "0")
        XCTAssertNil(fields["auto_flow_cali"], "Not a field the printer reads")
        XCTAssertNil(fields["auto_offset_cali"], "Not a field the printer reads")
        XCTAssertNil(fields["md5"], "No computed hash; the field-proven frame omits it")
        XCTAssertNil(fields["sequence_id"], "The device store assigns the sequence ID")
        let withoutRack = StudioLANPrinter.Request(package: package, taskName: "Benchy", plateIndex: 1, amsMapping: [0],
            amsMapping2: [["ams_id": 0, "slot_id": 0]], nozzleMapping: nil, useAMS: true, bedLeveling: 1,
            flowCalibration: 1, nozzleOffsetCalibration: 0, timelapse: true)
        let on = StudioLANPrinter.projectFile(withoutRack, file: "f.gcode.3mf")
        XCTAssertNil(on["nozzle_mapping"])
        XCTAssertEqual(on["bed_leveling"] as? Bool, true, "On sets the boolean")
        XCTAssertEqual(on["flow_cali"] as? Bool, true)
        XCTAssertEqual(on["extrude_cali_flag"] as? Int, 1)
        XCTAssertEqual(on["nozzle_offset_cali"] as? Int, 0)
    }

    func testBambuTrayNumbersAndProjectWideMapping() {
        func slot(_ ams: Int, _ tray: Int) -> StudioBridgePrintSlot {
            StudioBridgePrintSlot(amsID: ams, slotID: tray, material: "PLA", color: "#000000", filamentID: "GFA00", extruder: 2)
        }
        XCTAssertEqual(slot(0, 0).trayID, 0)
        XCTAssertEqual(slot(1, 3).trayID, 7)
        XCTAssertEqual(slot(128, 0).trayID, 128, "AMS HT maps by its own unit ID, as Bambu's AMS mapping")
        XCTAssertEqual(slot(129, 0).trayID, 129)
        XCTAssertEqual(slot(254, 0).trayID, -1)
        let used = [StudioBridgePrintFilament(index: 1, presetName: "PLA", material: "PLA", filamentID: "GFA00",
                                              color: "#000000", extruder: 2, slot: slot(128, 0))]
        let arrays = StudioBridgePrintPlan.mappingArrays(projectFilamentCount: 3, used: used)
        XCTAssertEqual(arrays.v0, [-1, 128, -1])
        XCTAssertEqual(arrays.v1, [["ams_id": 255, "slot_id": 255], ["ams_id": 128, "slot_id": 0], ["ams_id": 255, "slot_id": 255]])
    }

    func testPrintReviewIdentifiesAConnectedP2SWhenThePlateWasSlicedForAnotherPrinter() {
        let connected = StudioDevicePresentation.exactModelName(code: "N7")
        XCTAssertEqual(connected, "Bambu Lab P2S")
        XCTAssertEqual(StudioPrintSheet.modelMismatch(prepared: "Bambu Lab H2C", reported: connected),
            "This plate is set up for Bambu Lab H2C. The connected printer is Bambu Lab P2S. Choose it in Prepare, then slice again.")
        XCTAssertNil(StudioPrintSheet.modelMismatch(prepared: "Bambu Lab P2S", reported: connected))
        XCTAssertNil(StudioPrintSheet.modelMismatch(prepared: "Bambu Lab H2C", reported: nil))
    }

    func testRecordRecoveryNeverTurnsAnUnknownSendIntoARetry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lan-print-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let uploading = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .uploading, taskName: "A")
        let sending = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .sending, taskName: "B", remoteFile: "f")
        let folder = root.appendingPathComponent("StudioLANPrint")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode([uploading, sending]).write(to: folder.appendingPathComponent("jobs.json"))

        let usage = StudioPrintUsageSpy()
        let printer = StudioLANPrinter(storageRoot: root, usage: usage)
        XCTAssertTrue(usage.events.isEmpty, "Pre-consent rows must not be counted on recovery")
        XCTAssertEqual(printer.jobs.map(\.state), [.failed, .uncertain],
                       "An upload alone printed nothing; a print command that may have gone out is unknown")
        XCTAssertEqual(printer.blockingJob?.id, sending.id, "An unknown outcome blocks the next print")
        XCTAssertTrue(printer.jobs[1].detail?.contains("won't resend") == true)

        printer.acknowledge(uploading.id)  // only unknown jobs need acknowledging
        XCTAssertFalse(printer.jobs[0].acknowledged)
        printer.acknowledge(sending.id)
        XCTAssertNil(printer.blockingJob)
        XCTAssertEqual(StudioLANPrinter(storageRoot: root).blockingJob?.id, nil, "Acknowledgement is durable")
    }

    func testJobStatesDescribeWhatHappened() {
        var job = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .uploading, taskName: "A")
        XCTAssertTrue(job.blocks); XCTAssertFalse(job.finished)
        job.state = .sending; XCTAssertTrue(job.blocks)
        job.state = .sent; XCTAssertTrue(job.blocks, "Acceptance alone must not allow a second print"); XCTAssertTrue(job.finished)
        job.state = .failed; job.reason = "The printer refused the print: busy."
        XCTAssertEqual(job.detail, "Nothing was printed. The printer refused the print: busy.")
        job.state = .uncertain; XCTAssertTrue(job.blocks)
        job.acknowledged = true; XCTAssertFalse(job.blocks)
        job.state = .attention; job.reason = "The printer paused the print. Error 0300-8003."
        XCTAssertFalse(job.blocks); XCTAssertTrue(job.finished)
        XCTAssertEqual(job.headline, "The printer needs attention")
        XCTAssertEqual(job.detail, "The printer paused the print. Error 0300-8003.")
        job.state = .printing; job.reason = nil
        XCTAssertEqual(job.headline, "Printing")
    }

    func testPrinterErrorsReadAsBambuShowsThem() {
        XCTAssertEqual(StudioPrinterSnapshot.errorText(0x0300_8003), "0300-8003")
        XCTAssertEqual(StudioPrinterSnapshot.errorText(-1), "FFFF-FFFF")
        XCTAssertEqual(StudioPrinterHMS(attr: 0x0300_0100, code: 0x0001_0007).text, "0300_0100_0001_0007")
        var snapshot = StudioPrinterSnapshot()
        XCTAssertNil(snapshot.errorSummary)
        snapshot.printError = 0x0300_8003
        snapshot.hms = [StudioPrinterHMS(attr: 0x0C00_0100, code: 0x0002_0001)]
        XCTAssertEqual(snapshot.errorSummary, "Error 0300-8003, HMS 0C00_0100_0002_0001")
    }

    // MARK: Start watch: only evidence from after the print command

    private let marker = "native-0f6c2c8e-3d1a-4f7e-9b55-6c1c2b7d9a10"
    private var ourFile: String { marker + ".gcode.3mf" }

    func testIdleReportsNeverReleaseAnAcceptedPrint() {
        let session = UUID()
        var watch = StudioLANStartWatch(marker: marker, taskName: "B",
                                       baseline: .init(state: "FINISH", gcodeFile: nil, jobName: "A", printError: 0))
        for state in ["FINISH", "IDLE", "IDLE"] {
            XCTAssertNil(watch.observe(.init(state: state, gcodeFile: ourFile, jobName: "B", printError: 0),
                                       session: session, expectedSession: session, isFresh: true))
        }
        XCTAssertFalse(watch.sawBusy)
        let accepted = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .sent, taskName: "B")
        XCTAssertTrue(accepted.blocks, "Fresh idle alone does not cancel the accepted command")
    }

    func testOtherSessionsAndStaleReportsCannotSettleStartWatch() {
        let session = UUID(), other = UUID()
        var watch = StudioLANStartWatch(marker: marker, taskName: "B",
                                       baseline: .init(state: "IDLE", gcodeFile: nil, jobName: "A", printError: 0))
        let preparing = StudioLANStartWatch.Report(state: "PREPARE", gcodeFile: ourFile, jobName: "B", printError: 0)
        XCTAssertNil(watch.observe(preparing, session: other, expectedSession: session, isFresh: true))
        XCTAssertNil(watch.observe(preparing, session: session, expectedSession: session, isFresh: false))
        XCTAssertFalse(watch.sawBusy, "Rejected reports cannot contribute busy-to-idle evidence")
        XCTAssertEqual(watch.observe(preparing, session: session, expectedSession: session, isFresh: true), .preparing)
        let idle = StudioLANStartWatch.Report(state: "IDLE", gcodeFile: nil, jobName: "A", printError: 0)
        XCTAssertNil(watch.observe(idle, session: other, expectedSession: session, isFresh: true))
        XCTAssertNil(watch.observe(idle, session: nil, expectedSession: session, isFresh: true))
        XCTAssertNil(watch.observe(idle, session: session, expectedSession: session, isFresh: false))
        XCTAssertEqual(watch.observe(idle, session: session, expectedSession: session, isFresh: true),
                       .attention(StudioLANStartWatch.stoppedBeforeStart))
    }

    func testAcceptedPrintRemainsBlockedAfterRelaunchUntilOwnerChecks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("accepted-print-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let accepted = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .sent, taskName: "B", remoteFile: ourFile, pendingUsageRoute: .direct)
        let folder = root.appendingPathComponent("StudioLANPrint")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode([accepted]).write(to: folder.appendingPathComponent("jobs.json"))
        let usage = StudioPrintUsageSpy()
        let printer = StudioLANPrinter(storageRoot: root, usage: usage)
        XCTAssertEqual(printer.latest?.state, .uncertain)
        XCTAssertTrue(printer.latest?.commandAccepted == true)
        XCTAssertTrue(printer.latest?.detail?.contains("accepted the job") == true)
        XCTAssertFalse(printer.latest?.detail?.contains("answer was lost") == true)
        XCTAssertEqual(printer.blockingJob?.id, accepted.id)
        XCTAssertEqual(StudioLANPrinter(storageRoot: root, usage: usage).blockingJob?.id, accepted.id, "Recovery is durable")
        printer.acknowledge(accepted.id)
        XCTAssertNil(StudioLANPrinter(storageRoot: root, usage: usage).blockingJob)
        XCTAssertEqual(usage.events, [.printUnconfirmed])
        XCTAssertEqual(usage.routes, [.direct])
        XCTAssertEqual(usage.keys, [accepted.id.uuidString])
        XCTAssertEqual(printer.latest?.remoteFile, ourFile, "Keep the original record; never create a retry")
    }

    func testUnconfirmedAcceptedPrintKeepsItsAcceptanceAcrossEncoding() throws {
        let job = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .uncertain, taskName: "B", commandAccepted: true)
        let restored = try JSONDecoder().decode(StudioLANPrintJob.self, from: JSONEncoder().encode(job))
        XCTAssertTrue(restored.blocks)
        XCTAssertTrue(restored.commandAccepted)
        XCTAssertEqual(restored.headline, "Print start not confirmed")
        XCTAssertFalse(restored.detail?.contains("answer was lost") == true)
    }

    func testUnreadableHistoryBlocksBeforeAnyDirectPrintWorkAndPreservesBytes() async throws {
        let (root, package) = try makePackage()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("StudioLANPrint")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("jobs.json"), original = Data("[broken history".utf8)
        try original.write(to: file)
        let printer = StudioLANPrinter(storageRoot: root)
        XCTAssertNotNil(printer.recordIssue)
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                                      makeTransport: { fatalError("This test must never create a network transport") }, modelHistory: .fixture(session: UUID()))
        let request = StudioLANPrinter.Request(package: package, taskName: "B", plateIndex: 1, amsMapping: [0],
            amsMapping2: [], nozzleMapping: nil, useAMS: true, bedLeveling: 2, flowCalibration: 2,
            nozzleOffsetCalibration: 2, timelapse: false)
        do {
            try await printer.start(request, device: device, created: { _ in XCTFail("Must not create a print") })
            XCTFail("Unreadable history must block")
        } catch {
            XCTAssertEqual(error.localizedDescription, StudioLANPrintError.historyUnavailable.localizedDescription)
        }
        XCTAssertTrue(printer.jobs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), original, "Never replace unreadable history with an empty ledger")
        XCTAssertNotNil(StudioLANPrinter(storageRoot: root).recordIssue)
    }

    func testLeftoverFinishWithOurFileIsNotPrintingUntilThePrinterMoves() {
        // The previous job finished; a partial update brings our file name
        // while the merged gcode_state still holds that FINISH.
        let baseline = StudioLANStartWatch.Report(state: "FINISH", gcodeFile: "native-old.gcode.3mf", jobName: "Benchy",
                                                  printError: 0, hms: [])
        var watch = StudioLANStartWatch(marker: marker, taskName: "Benchy", baseline: baseline)
        XCTAssertNil(watch.observe(.init(state: "FINISH", gcodeFile: ourFile, jobName: "Benchy", printError: 0)),
                     "A FINISH left from the last print is not evidence")
        XCTAssertNil(watch.observe(.init(state: "FINISH", gcodeFile: ourFile, jobName: "Benchy", printError: 0)))
        XCTAssertEqual(watch.observe(.init(state: "PREPARE", gcodeFile: ourFile, jobName: "Benchy", printError: 0)), .preparing)
        XCTAssertNil(watch.observe(.init(state: "PREPARE", gcodeFile: ourFile, jobName: "Benchy", printError: 0)), "Shown once")
        XCTAssertEqual(watch.observe(.init(state: "RUNNING", gcodeFile: ourFile, jobName: "Benchy", printError: 0,
                                           hms: ["0300_0100_0001_0007"])),
                       .printing(newHMS: ["0300_0100_0001_0007"]))
    }

    func testLeftoverFailedWithOurFileIsNotAttentionUntilThePrinterMoves() {
        let baseline = StudioLANStartWatch.Report(state: "FAILED", gcodeFile: "native-old.gcode.3mf", jobName: "A", printError: 0)
        var watch = StudioLANStartWatch(marker: marker, taskName: "B", baseline: baseline)
        XCTAssertNil(watch.observe(.init(state: "FAILED", gcodeFile: ourFile, jobName: "B", printError: 0)))
        XCTAssertNil(watch.observe(.init(state: "PREPARE", gcodeFile: "native-old.gcode.3mf", jobName: "A", printError: 0)),
                     "Moved, but not our file yet")
        XCTAssertEqual(watch.observe(.init(state: "FAILED", gcodeFile: ourFile, jobName: "B", printError: 0)),
                       .attention("The printer stopped the print."), "A FAILED reported after the move is ours")
    }

    func testTheSameTaskNameAloneNeverSettlesTheJob() {
        // The same project printed again; gcode_file isn't reported at all.
        let baseline = StudioLANStartWatch.Report(state: "FINISH", gcodeFile: nil, jobName: "Benchy", printError: 0)
        var watch = StudioLANStartWatch(marker: marker, taskName: "Benchy", baseline: baseline)
        for state in ["FINISH", "RUNNING", "PAUSE"] {
            XCTAssertNil(watch.observe(.init(state: state, gcodeFile: nil, jobName: "Benchy", printError: 0)), state)
        }
        XCTAssertEqual(watch.observe(.init(state: "FAILED", gcodeFile: nil, jobName: "Benchy", printError: 0)),
                       .attention(StudioLANStartWatch.stoppedBeforeStart), "Busy then idle ends the wait, never printing")
        // A task name that changed is a hint only.
        var renamed = StudioLANStartWatch(marker: marker, taskName: "Gear",
                                          baseline: .init(state: "IDLE", gcodeFile: nil, jobName: "Benchy", printError: 0))
        XCTAssertEqual(renamed.observe(.init(state: "PREPARE", gcodeFile: nil, jobName: "Gear", printError: 0)), .preparing)
        XCTAssertNil(renamed.observe(.init(state: "RUNNING", gcodeFile: nil, jobName: "Gear", printError: 0)),
                     "Printing needs our file in gcode_file")
    }

    func testCancelWhilePreparingEndsTheWait() {
        let baseline = StudioLANStartWatch.Report(state: "IDLE", gcodeFile: nil, jobName: nil, printError: 0)
        // Our file prepares, then the owner cancels and the printer goes back to IDLE.
        var ours = StudioLANStartWatch(marker: marker, taskName: "B", baseline: baseline)
        XCTAssertEqual(ours.observe(.init(state: "PREPARE", gcodeFile: ourFile, jobName: "B", printError: 0)), .preparing)
        XCTAssertEqual(ours.observe(.init(state: "IDLE", gcodeFile: ourFile, jobName: "B", printError: 0)),
                       .attention(StudioLANStartWatch.stoppedBeforeStart))
        // Our file never showed in the report; busy then idle still ends it.
        var unseen = StudioLANStartWatch(marker: marker, taskName: "B", baseline: baseline)
        XCTAssertNil(unseen.observe(.init(state: "PREPARE", gcodeFile: nil, jobName: "A", printError: 0)))
        XCTAssertEqual(unseen.observe(.init(state: "IDLE", gcodeFile: nil, jobName: "A", printError: 0)),
                       .attention(StudioLANStartWatch.stoppedBeforeStart))
        // Idle-to-idle moves (FINISH left from before, then IDLE) are not a cancel.
        var leftover = StudioLANStartWatch(marker: marker, taskName: "B",
                                           baseline: .init(state: "FINISH", gcodeFile: nil, jobName: "A", printError: 0))
        XCTAssertNil(leftover.observe(.init(state: "IDLE", gcodeFile: nil, jobName: "A", printError: 0)))
        XCTAssertNil(leftover.observe(.init(state: "IDLE", gcodeFile: ourFile, jobName: "B", printError: 0)))
        XCTAssertEqual(leftover.observe(.init(state: "RUNNING", gcodeFile: ourFile, jobName: "B", printError: 0)),
                       .printing(newHMS: []))
    }

    func testOnlyANewPrintErrorWithOurFileNeedsAttention() {
        let baseline = StudioLANStartWatch.Report(state: "IDLE", gcodeFile: "native-old.gcode.3mf", jobName: "A",
                                                  printError: 0x0300_8003, hms: ["0C00_0100_0002_0001"])
        var watch = StudioLANStartWatch(marker: marker, taskName: "B", baseline: baseline)
        XCTAssertNil(watch.observe(.init(state: "IDLE", gcodeFile: ourFile, jobName: "B", printError: 0x0300_8003)),
                     "The previous error is not this print's")
        XCTAssertNil(watch.observe(.init(state: "IDLE", gcodeFile: "native-old.gcode.3mf", jobName: "A", printError: 0x0500_4001)),
                     "Not our file")
        XCTAssertEqual(watch.observe(.init(state: "IDLE", gcodeFile: ourFile, jobName: "B", printError: 0x0500_4001)),
                       .attention("The printer reported an error."))
    }

    func testRunningOurFileFromIdleIsPrintingAndAPauseNeedsAttention() {
        let baseline = StudioLANStartWatch.Report(state: "IDLE", gcodeFile: nil, jobName: nil, printError: 0,
                                                  hms: ["0C00_0100_0002_0001"])
        var running = StudioLANStartWatch(marker: marker, taskName: "B", baseline: baseline)
        XCTAssertEqual(running.observe(.init(state: "running", gcodeFile: "/" + ourFile, jobName: "B", printError: 0,
                                             hms: ["0C00_0100_0002_0001"])),
                       .printing(newHMS: []), "Old HMS alerts aren't reported as new")
        var paused = StudioLANStartWatch(marker: marker, taskName: "B", baseline: baseline)
        XCTAssertEqual(paused.observe(.init(state: "PAUSE", gcodeFile: ourFile, jobName: "B", printError: 0)),
                       .attention("The printer paused the print."))
        var empty = StudioLANStartWatch(marker: "", taskName: "B", baseline: baseline)
        XCTAssertNil(empty.observe(.init(state: "RUNNING", gcodeFile: ourFile, jobName: "B", printError: 0)),
                     "No marker, no match")
    }

    func testWatchReportReadsThePrintersMergedSnapshot() {
        var snapshot = StudioPrinterSnapshot()
        snapshot.state = "finish"; snapshot.gcodeFile = ourFile; snapshot.jobName = "Benchy"; snapshot.printError = 7
        snapshot.hms = [StudioPrinterHMS(attr: 0x0300_0100, code: 0x0001_0007)]
        XCTAssertEqual(StudioLANStartWatch.Report(snapshot),
                       .init(state: "FINISH", gcodeFile: ourFile, jobName: "Benchy", printError: 7, hms: ["0300_0100_0001_0007"]))
        XCTAssertEqual(StudioLANStartWatch.Report(nil), .init())
    }

    func testOtherLedgerRefusalReadsAsItsReason() {
        XCTAssertEqual(StudioLANPrintError.otherLedger("A command sent through your computer needs checking first.").errorDescription,
                       "A command sent through your computer needs checking first.")
    }

    // MARK: Device backlog (2026-10-20)

    func testCancelUploadIsRefusedOnceThePrintCommandMayHaveGone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lan-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sending = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .sending, taskName: "B", remoteFile: "f")
        let folder = root.appendingPathComponent("StudioLANPrint")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode([sending]).write(to: folder.appendingPathComponent("jobs.json"))
        let printer = StudioLANPrinter(storageRoot: root)
        XCTAssertFalse(printer.canCancelUpload(sending.id), "Past .sending nothing can be cancelled")
        XCTAssertFalse(printer.cancelUpload(sending.id))
        XCTAssertFalse(printer.cancelUpload(UUID()))
        XCTAssertTrue(printer.cancelledUploads.isEmpty)
        XCTAssertNil(printer.startingJob, "A recovered job isn't uploading")
    }

    func testStartErrorsReadAsSentencesWithCodesAfter() {
        var snapshot = StudioPrinterSnapshot()
        snapshot.printError = 0x0300_8003
        snapshot.hms = [
            StudioPrinterHMS(attr: 0x0500_0200, code: 0x0003_000A),
            StudioPrinterHMS(attr: 0x0300_0100, code: 0x0001_0007),
        ]
        let text = StudioLANPrinter.readableErrors(snapshot, serial: nil) ?? ""
        XCTAssertTrue(text.contains("Technical details: Error 0300-8003, HMS 0300_0100_0001_0007."), text)
        XCTAssertEqual(StudioLANStartWatch.Report(snapshot).hms, ["0300_0100_0001_0007"])
        XCTAssertNil(StudioLANPrinter.readableErrors(StudioPrinterSnapshot(), serial: nil))
        XCTAssertNil(StudioLANPrinter.readableNotices(snapshot, codes: [], serial: nil))
        XCTAssertTrue(StudioLANPrinter.readableNotices(snapshot, codes: ["0300_0100_0001_0007"], serial: nil)?
            .hasSuffix("Technical details: HMS 0300_0100_0001_0007.") == true)
    }

    func testSlotPickerSaysWhyASlotCantBeUsed() {
        let pla = StudioBridgePrintFilament(index: 0, presetName: "PLA", material: "PLA", filamentID: "", color: "#FFFFFF", extruder: 1, slot: nil)
        func slot(_ material: String, extruder: Int) -> StudioBridgePrintSlot {
            StudioBridgePrintSlot(amsID: 0, slotID: 0, material: material, color: "#000000", filamentID: "", extruder: extruder)
        }
        XCTAssertNil(StudioPrintSheet.slotRefusal(slot("PLA", extruder: 1), for: pla, twoNozzles: true))
        XCTAssertEqual(StudioPrintSheet.slotRefusal(slot("PETG", extruder: 1), for: pla, twoNozzles: true), "PETG loaded, plate needs PLA")
        XCTAssertEqual(StudioPrintSheet.slotRefusal(slot("PLA", extruder: 2), for: pla, twoNozzles: true), "Feeds the right nozzle")
        XCTAssertEqual(StudioPrintSheet.slotRefusal(slot("", extruder: 1), for: pla, twoNozzles: true), "No filament type set")
    }

    /// The Print sheet's hero title: the project name without extension, hyphens or underscores.
    func testPrintSheetDisplayName() {
        XCTAssertEqual(StudioPrintSheet.displayName("painted-two-material-bridge"), "Painted two material bridge")
        XCTAssertEqual(StudioPrintSheet.displayName("benchy_v2.3mf"), "Benchy v2")
        XCTAssertEqual(StudioPrintSheet.displayName("Cube.STL"), "Cube")
        XCTAssertEqual(StudioPrintSheet.displayName("Bracket  --  left.gcode.3mf"), "Bracket left")
        XCTAssertEqual(StudioPrintSheet.displayName("Untitled project"), "Untitled project")
        XCTAssertEqual(StudioPrintSheet.displayName("---"), "---", "nothing left: the raw title")
    }

    /// UX #20: leaving the screen mid-send keeps the printer connection until
    /// the send is through; coming back cancels the waiting close.
    func testLeavingTheScreenWaitsForASendBeforeClosingTheConnection() {
        XCTAssertEqual(StudioPrintSendActivity.closeDecision(sendsInFlight: 0), .closeNow)
        XCTAssertEqual(StudioPrintSendActivity.closeDecision(sendsInFlight: 1), .closeAfterSend)

        let activity = StudioPrintSendActivity()
        var closed = 0
        activity.closeWhenIdle { closed += 1 }
        XCTAssertEqual(closed, 1, "Nothing in flight: it closes at once")

        let first = UUID(), second = UUID()
        activity.began(first); activity.began(second)
        activity.closeWhenIdle { closed += 1 }
        XCTAssertEqual(closed, 1, "A send in flight keeps the connection")
        XCTAssertTrue(activity.hasPendingClose)
        activity.ended(first)
        XCTAssertEqual(closed, 1, "…until every send is through")
        activity.ended(second)
        XCTAssertEqual(closed, 2)
        XCTAssertFalse(activity.hasPendingClose)

        activity.began(first)
        activity.closeWhenIdle { closed += 1 }
        activity.returnedToScreen()
        activity.ended(first)
        XCTAssertEqual(closed, 2, "Back on screen: the connection stays")
    }

    /// When iPadOS ends the background time, an upload stops (and the print
    /// is never sent); a print command already out is left to the printer's
    /// answer. Nothing is retried or claimed.
    func testBackgroundTimeRunningOutNeverRetriesOrClaimsSuccess() {
        XCTAssertEqual(StudioLANPrinter.sendTimeExpiry(.uploading), .stopUpload)
        XCTAssertEqual(StudioLANPrinter.sendTimeExpiry(.sending), .awaitAnswer)
        for state: StudioLANPrintJob.State in [.sent, .printing, .attention, .failed, .uncertain] {
            XCTAssertEqual(StudioLANPrinter.sendTimeExpiry(state), .nothing)
        }
        XCTAssertEqual(StudioLANPrinter.sendTimeExpiry(nil), .nothing)
        XCTAssertTrue(StudioLANPrinter.backgroundExpiredText.contains("wasn't sent"))
    }

    func testP1SAndP2SRecoverAfterAMSExpiryThenRequireAnotherFullReadToStart() async throws {
        for code in ["C12", "N7"] { try await checkDirectAMS(code, response: "complete") }
    }

    func testDirectAMSChangeOrIncompleteFullReportStopsTheCommand() async throws {
        try await checkDirectAMS("C12", response: "changed")
        try await checkDirectAMS("N7", response: "missingNozzle")
    }

    func testDirectAMSDeltaAndLateFullReportCannotStartAfterTimeout() async throws {
        try await checkDirectAMS("N7", response: "delta")
    }

    func testQuietDirectSessionAllowsOnlyReviewUntilTheFullReportArrives() async throws {
        for code in ["C12", "N7"] { try await checkDirectAMS(code, response: "quiet") }
    }

    func testDirectAMSFullReportDeadlineUsesTheCapturedReceipt() async throws {
        try await checkDirectAMS("C12", response: "nearDeadline")
        try await checkDirectAMS("N7", response: "late")
    }

    func testDirectAMSFullReportSurvivesOnlyMatchingHardwareDeltas() async throws {
        try await checkDirectAMS("N7", response: "sameDelta")
        try await checkDirectAMS("C12", response: "changedDelta")
        try await checkDirectAMS("N7", response: "changedNozzle")
    }

    func testP1SExplicitlyUnboundFullCannotBeRepairedByAnImplicitBindingDelta() async throws {
        try await checkDirectAMS("C12", response: "unboundFull")
    }

    func testInvalidatedDirectAMSIdentityCannotDowngradeThePostUploadCheck() async throws {
        try await checkDirectAMS("C12", response: "malformed")
    }

    private func checkDirectAMS(_ code: String, response: String) async throws {
        let (root, package) = try makePackage()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = LimitedPrintTransport()
        let clock = transport.clock, wire = transport.wire
        wire.acknowledges = true
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: clock.now, date: { clock.receipt().receivedAt },
            receiptClock: { clock.receipt() }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        XCTAssertTrue(device.connect(name: "Fixture", host: "192.168.1.10", serial: serial, accessCode: "fixture", remember: false))
        let model = try XCTUnwrap(StudioDevicePresentation.exactModelName(code: code))
        var catalog = ProfileCatalogState()
        let nozzle = StudioNozzleCapability(logicalExtruder: 1, maximumCount: 1, defaultVolumeType: 0,
            flows: [.init(value: 0, label: "Standard", variant: "Direct Drive Standard")])
        catalog.printers = [StudioPreset(name: model + " 0.4 nozzle", alias: "", compatible: true, nozzleCount: 1,
            system: true, printerModel: model, nozzleDiameters: [0.4], nozzleCapabilities: [nozzle], physicalExtruderMap: [0])]
        func report(_ kind: String = "complete", subscribe: Bool = false, delta: Bool = false) {
            let trays = [["id": "0", "tray_type": "PLA", "tray_color": "FF0000FF"],
                         ["id": "1", "tray_type": kind == "changed" ? "PETG" : "PLA", "tray_color": "FFFFFFFF"]]
            var unit: [String: Any] = ["id": "0", "tray": trays]
            if code == "N7" { unit["info"] = "1003" } // AMS 2, physical extruder 0
            if kind == "unboundFull" { unit["info"] = "0E01" }
            var inventory: [String: Any] = ["ams": ["ams_exist_bits": "1", "tray_exist_bits": "3", "ams": [unit]] as [String: Any]]
            if kind != "missingNozzle" { inventory["nozzle_diameter"] = kind == "changedNozzle" ? "0.6" : "0.4" }
            if delta {
                inventory["msg"] = 1
                inventory["command"] = "push_status"
                transport.message(try! JSONSerialization.data(withJSONObject: ["print": inventory]))
            } else {
                wire.fullReport(model: code, subscribe: subscribe, inventory: inventory)
            }
        }
        func inventory() throws -> StudioPrinterSyncInventory { try device.printerSyncInventory(.filaments, catalog: catalog) }
        report(subscribe: true)
        let connectedBy = Date().addingTimeInterval(3)
        while device.phase != .connected && Date() < connectedBy { await Task.yield() }
        await settleDeviceIdentityFixture(device)
        let session = try XCTUnwrap(device.directPrintReadSession)
        let original = try inventory()
        let choice = try XCTUnwrap(original.slots.last)
        let selected = StudioBridgePrintSlot(syncSlot: choice, catalog: catalog)
        XCTAssertEqual(selected.slotID, 1)
        let reviewed = StudioBridgePrintFilament(index: 0, presetName: "PLA", material: "PLA", filamentID: "",
            color: "#FF0000FF", extruder: 1, slot: selected)
        clock.advance(31)
        if response == "quiet" {
            device.checkFreshness()
            XCTAssertEqual(device.phase, .stale)
            XCTAssertNil(device.localPrintAccess())
            XCTAssertFalse(device.canSendLocalPrinterCommands)
            XCTAssertEqual(device.directPrintReadSession, session)
            XCTAssertNil(device.requestDirectPrintStatus(.afterUpload, session: session))
            XCTAssertEqual(wire.connections, 1)
        } else {
            wire.deltaReport(state: "IDLE")
            while device.lastStatusDate != clock.receipt().receivedAt && Date() < connectedBy { await Task.yield() }
            XCTAssertTrue(device.statusIsFresh)
        }
        XCTAssertThrowsError(try inventory())
        let stale = StudioBridgePrintPlan.autoMap([reviewed], slots: [], manualChoices: [0: reviewed])
        XCTAssertNil(stale.first?.slot)
        device.refreshInventoryForSync()
        XCTAssertEqual(wire.statusRequests, 1, "The normal monitor read is still throttled")
        let first = try XCTUnwrap(StudioDirectPrintCheck(device: device, session: session))
        XCTAssertFalse(first.answered(by: device))
        XCTAssertEqual(device.requestDirectPrintStatus(.review, session: session), .deferred(age: 0, delay: 10))
        XCTAssertEqual(transport.reads, [.review])
        clock.advance(10)
        let retry = try XCTUnwrap(StudioDirectPrintCheck(device: device, session: session))
        clock.advance(1)
        report()
        let refreshedBy = Date().addingTimeInterval(3)
        while !retry.answered(by: device) && Date() < refreshedBy { await Task.yield() }
        XCTAssertTrue(retry.answered(by: device))
        XCTAssertEqual(try inventory(), original)
        let slots = original.slots.map { StudioBridgePrintSlot(syncSlot: $0, catalog: catalog) }
        let restored = StudioBridgePrintPlan.autoMap(stale, slots: slots, manualChoices: [0: reviewed])
        XCTAssertEqual(restored, [reviewed], "Retain a manual choice even when another color ranks first")
        let mapping = StudioBridgePrintPlan.mappingArrays(projectFilamentCount: 1, used: restored)
        let feed = try XCTUnwrap(StudioPrintHotendChoice.verifiedAMSFeed(for: reviewed, source: choice, catalog: catalog))
        let request = StudioLANPrinter.Request(package: package, taskName: "Fixture", plateIndex: 1,
            amsMapping: mapping.v0, amsMapping2: mapping.v1, nozzleMapping: nil, useAMS: true,
            bedLeveling: 0, flowCalibration: 0, nozzleOffsetCalibration: 0, timelapse: false,
            printerSerialSHA256: StudioRemotePrintPolicy.printerSerialSHA256(serial), printerModel: model,
            feedEvidence: .init(feeds: [feed], tools: [.init(id: 0, diameter_um: 400)]))
        transport.onRead = { read in
            XCTAssertEqual(read, .afterUpload)
            clock.advance(response == "nearDeadline" ? 9.95 : response == "late" ? 10.05 : 1)
            switch response {
            case "delta": wire.deltaReport(state: "IDLE")
            case "unboundFull":
                report("unboundFull")
                clock.advance(0.05)
                report(delta: true) // Same C12 trays, info omitted.
            case "sameDelta", "changedDelta", "changedNozzle":
                report()
                clock.advance(0.05)
                report(response == "changedDelta" ? "changed" : response, delta: true)
            case "nearDeadline":
                report()
                clock.advance(0.25) // Sender sees the on-time callback after 10 s.
            default: report(response)
            }
        }
        defer { transport.onRead = nil }
        wire.onProjectCommand = { fields in
            XCTAssertEqual(fields["ams_mapping"] as? [Int], mapping.v0)
            XCTAssertEqual(fields["ams_mapping2"] as? [[String: Int]], mapping.v1)
        }
        let gate = BlockingSyntheticUpload()
        let printer = StudioLANPrinter(storageRoot: root, testUpload: { _, _, _ in
            if response == "malformed" { return try await gate.upload() }
            return "ams-review.gcode.3mf"
        })
        let send = Task {
            try await printer.start(request, device: device, blockedElsewhere: {
                guard let latest = try? inventory(), latest.binding == original.binding,
                      let tray = latest.slots.first(where: { $0.id == choice.id }),
                      StudioPrintHotendChoice.verifiedAMSFeed(for: reviewed, source: tray, catalog: catalog) == feed else {
                    return "The loaded filament or nozzle changed."
                }
                return nil
            })
        }
        if response == "malformed" {
            let by = Date().addingTimeInterval(3)
            while !(await gate.didStart()) && Date() < by { await Task.yield() }
            guard await gate.didStart() else { send.cancel(); return XCTFail("No upload to interrupt") }
            clock.advance(0.5)
            transport.message(Data("malformed fixture".utf8))
            while device.directPrintReadSession != nil && Date() < by { await Task.yield() }
            XCTAssertNil(device.directPrintReadSession)
            let previous = transport.monitorAttempts
            await gate.finish()
            while transport.monitorAttempts == previous && Date() < by { await Task.yield() }
            XCTAssertGreaterThan(transport.monitorAttempts, previous)
            // Ordinary monitoring is throttled. An unsolicited full plus a
            // corrective delta must not be mistaken for complete evidence.
            clock.advance(1)
            report("missingNozzle")
            clock.advance(0.1)
            report(delta: true)
        }
        try await send.value
        XCTAssertEqual(transport.reads, response == "malformed" ? [.review, .review] : [.review, .review, .afterUpload])
        XCTAssertEqual(wire.statusRequests, 1)
        if response == "unboundFull" {
            XCTAssertEqual(try inventory(), original, "The current delta alone permits legacy fallback")
            XCTAssertFalse(device.hasFullDirectPrintReview(useAMS: true, feeds: [feed]))
            XCTAssertEqual(wire.commands, 0)
        }
        if response == "complete" {
            func verifies(physical: Int = 0, material: String = "PLA", color: String = "#FFFFFFFF") -> Bool {
                device.hasFullDirectPrintReview(useAMS: true, feeds: [.init(index: feed.index, ams_id: feed.ams_id,
                    slot_id: feed.slot_id, physical: physical, material: material, color: color)])
            }
            XCTAssertTrue(verifies())
            XCTAssertFalse(verifies(material: "PETG"))
            XCTAssertFalse(verifies(color: "#FF0000FF"))
            if code == "N7" { XCTAssertFalse(verifies(physical: 1)) }
        }
        if ["complete", "nearDeadline", "sameDelta", "quiet"].contains(response) {
            XCTAssertEqual(printer.jobs.last?.commandAccepted, true)
            do {
                try await printer.start(request, device: device)
                XCTFail("A duplicate print bypassed the active job")
            } catch StudioLANPrintError.busy {}
            XCTAssertEqual(wire.commands, 1)
        } else {
            XCTAssertEqual(printer.jobs.last?.state, .failed)
            let reason = try XCTUnwrap(printer.jobs.last?.reason)
            let expected = response.hasPrefix("changed") ? "changed" : ["delta", "late"].contains(response) ? "No fresh" : "together"
            XCTAssertTrue(reason.contains(expected), reason)
            clock.advance(1)
            report()
            let lateBy = Date().addingTimeInterval(3)
            while device.printFullReceipt != clock.receipt() && Date() < lateBy { await Task.yield() }
            XCTAssertEqual(device.printFullReceipt, clock.receipt())
            XCTAssertEqual(printer.jobs.last?.state, .failed)
            XCTAssertEqual(wire.commands, 0)
        }
        XCTAssertEqual(printer.jobs.count, 1)
    }

    func testExpiredLargeFlushReviewAfterHashingStopsBeforeDirectUpload() async throws {
        let (root, package) = try makePackage()
        defer { try? FileManager.default.removeItem(at: root) }
        let printer = StudioLANPrinter(storageRoot: root, testUpload: { _, _, _ in
            XCTFail("An expired large-flush review reached the upload")
            return "unexpected.gcode.3mf"
        })
        let transport = AuthorityGraceTransport()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                                       makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        XCTAssertTrue(device.connect(name: "Fixture", host: "192.168.1.10", serial: serial, accessCode: "fixture", remember: false))
        transport.fullReport(model: "C12")
        let deadline = Date().addingTimeInterval(3)
        while device.phase != .connected && Date() < deadline { await Task.yield() }
        await settleDeviceIdentityFixture(device)
        let request = StudioLANPrinter.Request(package: package, taskName: "Fixture", plateIndex: 1,
            amsMapping: [], amsMapping2: [], nozzleMapping: nil, useAMS: false,
            bedLeveling: 0, flowCalibration: 0, nozzleOffsetCalibration: 0, timelapse: false,
            printerSerialSHA256: StudioRemotePrintPolicy.printerSerialSHA256(serial), printerModel: "Bambu Lab P1S")
        var checks = 0
        try await printer.start(request, device: device, flushReviewBeforeUpload: {
            checks += 1
            return StudioFlushCapability.needsRefresh
        })
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(transport.commands, 0)
        XCTAssertEqual(printer.jobs.count, 1)
        XCTAssertEqual(printer.jobs.first?.state, .failed)
        XCTAssertTrue(printer.jobs.first?.reason?.contains(StudioFlushCapability.needsRefresh) == true)
    }

    func testExactProjectPrinterCanStartDirectlyWithoutHardwareQualification() async throws {
        let (root, package) = try makePackage()
        defer { try? FileManager.default.removeItem(at: root) }
        for (model, code) in StudioPrinterAcceptanceCases.catalog where StudioRackPrinter(code: code) == nil {
            let printer = StudioLANPrinter(storageRoot: root.appendingPathComponent(code),
                testUpload: { _, _, _ in "model-start-fixture.gcode.3mf" })
            let transport = AuthorityGraceTransport()
            transport.acknowledges = true
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(),
                endpoints: StudioPrinterMemoryEndpoint(), makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
            defer { device.disconnect() }
            XCTAssertTrue(device.connect(name: "Fixture", host: "192.168.1.10", serial: serial,
                                         accessCode: "fixture", remember: false), code)
            transport.fullReport(model: code)
            let deadline = Date().addingTimeInterval(3)
            while device.phase != .connected && Date() < deadline { await Task.yield() }
            await settleDeviceIdentityFixture(device)
            var request = StudioLANPrinter.Request(package: package, taskName: "Fixture", plateIndex: 1,
                amsMapping: [], amsMapping2: [], nozzleMapping: nil, useAMS: false,
                bedLeveling: 0, flowCalibration: 0, nozzleOffsetCalibration: 0, timelapse: false,
                printerSerialSHA256: StudioRemotePrintPolicy.printerSerialSHA256(serial), printerModel: model)
            request.printerModel = model == "Bambu Lab A1" ? "Bambu Lab A1 mini" : "Bambu Lab A1"
            do {
                try await printer.start(request, device: device)
                XCTFail("Mismatched Direct start: " + code)
            } catch StudioLANPrintError.otherLedger(let message) {
                XCTAssertTrue(message.contains("Choose it in Prepare"))
            }
            request.printerModel = model
            XCTAssertEqual(transport.commands, 0, code)
            XCTAssertTrue(printer.jobs.isEmpty, code)
            try await printer.start(request, device: device)
            XCTAssertEqual(transport.commands, 1, code)
            XCTAssertEqual(printer.jobs.last?.commandAccepted, true, code)
            print("SIM_START \(code) direct acknowledged onePublish")
        }
    }

    func testUnknownAndUnsupportedIdentitiesNeverUploadDirectly() async throws {
        let (root, package) = try makePackage()
        defer { try? FileManager.default.removeItem(at: root) }
        let printer = StudioLANPrinter(storageRoot: root, testUpload: { _, _, _ in
            XCTFail("An unknown or unsupported identity reached the upload")
            throw StudioLANCommandError.unsupportedTopology
        })
        for code in ["N10", "N8", "FUTURE"] {
            let transport = AuthorityGraceTransport()
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(),
                endpoints: StudioPrinterMemoryEndpoint(), makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
            defer { device.disconnect() }
            XCTAssertTrue(device.connect(name: "Fixture", host: "192.168.1.10", serial: serial,
                                         accessCode: "fixture", remember: false))
            transport.fullReport(model: code)
            let deadline = Date().addingTimeInterval(3)
            while device.phase != .connected && Date() < deadline { await Task.yield() }
            await settleDeviceIdentityFixture(device)
            let request = StudioLANPrinter.Request(package: package, taskName: "Fixture", plateIndex: 1,
                amsMapping: [], amsMapping2: [], nozzleMapping: nil, useAMS: false,
                bedLeveling: 0, flowCalibration: 0, nozzleOffsetCalibration: 0, timelapse: false,
                printerModel: "Bambu Lab A1 mini")
            transport.unsolicitedProjectReply(result: "success")
            do {
                try await printer.start(request, device: device)
                XCTFail("Unknown or unsupported Direct start: " + code)
            } catch StudioLANCommandError.identityMonitoring {}
            XCTAssertEqual(transport.commands, 0, code)
            XCTAssertTrue(printer.jobs.isEmpty, code)
        }
    }

    func testRackStartRequiresExactSlotAndKeepsGeneralMutationRestricted() async throws {
        for (model, changesDuringUpload) in [(StudioRackPrinter.h3c, false), (.p3c, false), (.p3c, true)] {
            let (root, package) = try makePackage()
            let transport = AuthorityGraceTransport()
            transport.acknowledges = true
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(),
                endpoints: StudioPrinterMemoryEndpoint(), makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
            defer { device.disconnect(); try? FileManager.default.removeItem(at: root) }
            let upload = BlockingSyntheticUpload()
            let printer = StudioLANPrinter(storageRoot: root, testUpload: { _, _, _ in try await upload.upload() })
            XCTAssertTrue(device.connect(name: "Fixture", host: "192.168.1.10", serial: serial,
                                         accessCode: "fixture", remember: false))
            transport.rackReport(model)
            let connectedBy = Date().addingTimeInterval(3)
            while device.phase != .connected && Date() < connectedBy { await Task.yield() }
            await settleDeviceIdentityFixture(device)
            XCTAssertNotNil(device.identityChangeBlock)
            let rack = try device.rackPrintFeeds(for: model)
            let feed = try XCTUnwrap(rack.feeds.first, model.name)
            let tray = model.trayBase + 2
            let station = model == .h3c ? 32 : 33
            let mapping = [["ams_id": station, "slot_id": 2]]
            XCTAssertEqual(feed.spool.id, "\(station):2")
            XCTAssertEqual(feed.spool.legacyTrayID, tray)
            XCTAssertEqual(feed.nozzleDiameter, 0.4)
            let review = StudioRackPrintReview(printer: model, binding: rack.binding, archiveSHA256: package.archiveSHA256,
                plate: 1, feeds: [feed], v0: [tray], v1: mapping)
            let request = StudioLANPrinter.Request(package: package, taskName: "Fixture", plateIndex: 1,
                amsMapping: [tray], amsMapping2: mapping, nozzleMapping: nil, useAMS: true,
                bedLeveling: 0, flowCalibration: 0, nozzleOffsetCalibration: 0, timelapse: false,
                printerSerialSHA256: rack.binding.deviceKey, printerModel: model.model, rackPrintReview: review)
            var wrong = StudioLANPrinter.Request(package: package, taskName: "Fixture", plateIndex: 1,
                amsMapping: [tray], amsMapping2: [["ams_id": station, "slot_id": 1]], nozzleMapping: nil, useAMS: true,
                bedLeveling: 0, flowCalibration: 0, nozzleOffsetCalibration: 0, timelapse: false,
                printerSerialSHA256: rack.binding.deviceKey, printerModel: model.model, rackPrintReview: review)
            do {
                try await printer.start(wrong, device: device)
                XCTFail("A different rack slot must be rejected before upload")
            } catch StudioLANPrintError.otherLedger {}
            wrong.rackPrintReview = nil
            do {
                try await printer.start(wrong, device: device)
                XCTFail("A rack print must prove its mapping")
            } catch StudioLANCommandError.identityMonitoring {}
            XCTAssertTrue(printer.jobs.isEmpty)
            XCTAssertEqual(transport.commands, 0)
            let send = Task { try await printer.start(request, device: device) }
            let uploadDeadline = Date().addingTimeInterval(5)
            while !(await upload.didStart()) && Date() < uploadDeadline { await Task.yield() }
            guard await upload.didStart() else {
                send.cancel()
                XCTFail("Expected approved synthetic upload on " + model.name)
                return
            }
            if changesDuringUpload {
                transport.rackReport(model, compatible: false)
                let changeDeadline = Date().addingTimeInterval(3)
                while device.matchesRackPrintReview(review) && Date() < changeDeadline { await Task.yield() }
                XCTAssertFalse(device.matchesRackPrintReview(review))
            }
            await upload.finish()
            try await send.value
            XCTAssertEqual(transport.commands, changesDuringUpload ? 0 : 1)
            XCTAssertEqual(printer.jobs.last?.commandAccepted, !changesDuringUpload)
            XCTAssertNotNil(device.identityChangeBlock)
        }
    }

    func testPrintUsageRequiresRunningAndConsumesOneOutcome() {
        for state in [StudioLANPrintJob.State.uploading, .sent, .sending, .submitting, .uploadingToMac] {
            var job = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: state, taskName: "Fixture", pendingUsageRoute: .direct)
            XCTAssertNil(job.takeUsageOutcome())
        }
        var completed = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .completed, taskName: "Fixture",
                                          commandAccepted: true, pendingUsageRoute: .direct)
        var runningFirst = completed
        XCTAssertEqual(completed.takeUsageOutcome()?.0, .printUnconfirmed)
        XCTAssertEqual(runningFirst.takeUsageOutcome(sawRunning: true)?.0, .printStarted)
        XCTAssertNil(runningFirst.takeUsageOutcome(sawRunning: true))
        var legacy = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .printing, taskName: "Fixture",
                                        route: .viaMac, pendingUsageRoute: .local)
        XCTAssertEqual(legacy.takeUsageOutcome()?.0, .printUnconfirmed)
        var paused = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .attention, taskName: "Fixture",
                                        pendingUsageRoute: .direct)
        var failed = paused
        XCTAssertEqual(paused.takeUsageOutcome()?.0, .printUnconfirmed)
        XCTAssertEqual(failed.takeUsageOutcome(matchedFailure: true)?.0, .printFailed)
    }

    func testA1MiniWithoutCommandReplyRequiresTheNewLocalTaskToStart() async throws {
        let capture = StudioUsageFlowTest.begin()
        try await verifyA1Starts(["running", "versionOnlyA1", "different", "preparedThenDifferent"], capture: capture)
        await StudioUsageFlowTest.finish(capture)
    }

    func testA1MiniProjectPairCanStartOnlyTheMatchingTaskOnDirect() async throws {
        try await verifyA1Starts(["miniProjects", "miniOtherTask", "rapidResume"], capture: nil)
    }

    private func verifyA1Starts(_ scenarios: [String], capture: StudioUsageSharing?) async throws {
        for scenario in scenarios {
            let versionOnly = scenario == "versionOnlyA1"
            let projectPair = scenario == "miniProjects" || scenario == "miniOtherTask"
            let resumed = scenario == "rapidResume"
            let expectingPrint = scenario == "running" || versionOnly || scenario == "miniProjects" || resumed
            let (root, package) = try makePackage()
            let transport = AuthorityGraceTransport()
            transport.acknowledges = true
            transport.projectReply = { _ in nil }
            transport.onProjectCommand = { fields in
                XCTAssertEqual(fields["url"] as? String, "ftp://a1-mini-start.gcode.3mf")
                XCTAssertEqual(fields["param"] as? String, "Metadata/plate_1.gcode")
                let taskID = fields["subtask_id"] as? String
                XCTAssertTrue(taskID.flatMap(Int32.init).map { $0 > 0 } == true)
                XCTAssertEqual(fields["task_id"] as? String, taskID)
                XCTAssertEqual(fields["project_id"] as? String, taskID)
                if resumed {
                    transport.fullReport(state: "PAUSE", file: "a1-mini-start.gcode.3mf", model: "N1", subtaskID: taskID)
                }
                if scenario == "preparedThenDifferent" {
                    transport.fullReport(state: "PREPARE", file: "a1-mini-start.gcode.3mf", model: "N1", subtaskID: taskID)
                }
                transport.fullReport(state: "RUNNING", file: "a1-mini-start.gcode.3mf",
                                     model: versionOnly ? "N2S" : "N1", subtaskID: expectingPrint ? taskID : "0")
            }
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(),
                endpoints: StudioPrinterMemoryEndpoint(), makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
            defer {
                transport.onProjectCommand = nil
                device.disconnect()
                try? FileManager.default.removeItem(at: root)
            }
            let usage = StudioPrintUsageSpy()
            usage.capture = capture
            let printer = StudioLANPrinter(storageRoot: root, testUpload: { _, _, _ in "a1-mini-start.gcode.3mf" },
                                           printerReplyTimeout: 0.2, usage: usage)
            XCTAssertTrue(device.connect(name: "Fixture", host: "192.168.1.10", serial: serial,
                                         accessCode: "fixture", remember: false))
            if projectPair { transport.versionOnlyMiniProjects() }
            else if versionOnly { transport.versionOnlyA1Report() }
            else { transport.fullReport(model: "N1") }
            let connectedBy = Date().addingTimeInterval(3)
            while device.phase != .connected && Date() < connectedBy { await Task.yield() }
            await settleDeviceIdentityFixture(device)
            if projectPair {
                XCTAssertEqual(device.directVersionA1ProjectModel, "Bambu Lab A1 mini")
                XCTAssertNotNil(device.identityChangeBlock, "Version evidence alone must not authorize other controls")
            }
            if versionOnly {
                XCTAssertEqual(device.directVersionA1ProjectModel, "Bambu Lab A1")
                XCTAssertNotNil(device.identityChangeBlock)
            }
            let request = StudioLANPrinter.Request(package: package, taskName: "Fixture", plateIndex: 1,
                amsMapping: [2], amsMapping2: [["ams_id": 0, "slot_id": 2]], nozzleMapping: nil, useAMS: true,
                bedLeveling: 0, flowCalibration: 0, nozzleOffsetCalibration: 0, timelapse: false,
                printerSerialSHA256: StudioRemotePrintPolicy.printerSerialSHA256(serial),
                printerModel: versionOnly ? "Bambu Lab A1" : "Bambu Lab A1 mini")
            try await printer.start(request, device: device)
            if expectingPrint {
                let runningBy = Date().addingTimeInterval(4)
                let expected: StudioLANPrintJob.State = resumed ? .attention : .printing
                while printer.jobs.last?.state != expected && Date() < runningBy { await Task.yield() }
                XCTAssertEqual(usage.milestones, [.printAttempt, .printUploaded, .printAccepted])
                XCTAssertEqual(printer.jobs.last?.state, expected)
                XCTAssertEqual(printer.jobs.last?.commandAccepted, true)
            } else if scenario == "preparedThenDifferent" {
                try await Task.sleep(for: .seconds(2.2))
                XCTAssertEqual(printer.jobs.last?.state, .sent, "A matching PREPARE cannot attribute another task's RUNNING")
                XCTAssertEqual(printer.jobs.last?.commandAccepted, true)
            } else {
                try await Task.sleep(for: .milliseconds(1200))
                XCTAssertEqual(printer.jobs.last?.state, .sending)
                XCTAssertEqual(printer.jobs.last?.commandAccepted, false)
                XCTAssertEqual(printer.jobs.last?.reason, "Waiting for the printer to report this job.")
                do {
                    try await printer.start(request, device: device)
                    XCTFail("An unconfirmed job must keep the print gate closed")
                } catch StudioLANPrintError.busy {}
            }
            XCTAssertEqual(transport.commands, 1)
            XCTAssertEqual(usage.events, expectingPrint ? [.printStarted] : [], scenario)
            XCTAssertEqual(usage.routes, expectingPrint ? [.direct] : [], scenario)
        }
    }

    func testDirectStartRequiresMatchingUnambiguousAcknowledgementAndNeverResends() async throws {
        for scenario in ["accepted", "resumed", "refusal", "malformedCode", "absent", "wrongSequence", "commandless"] {
            let (root, package) = try makePackage()
            let transport = AuthorityGraceTransport()
            transport.acknowledges = true
            transport.projectReply = { sequence in
                switch scenario {
                case "accepted", "resumed": return ["command": "project_file", "sequence_id": sequence, "result": "success"]
                case "refusal": return ["command": "project_file", "sequence_id": sequence, "result": "fail", "err_code": 175]
                case "malformedCode": return ["command": "project_file", "sequence_id": sequence, "result": "success", "err_code": false]
                case "wrongSequence": return ["command": "project_file", "sequence_id": "999", "result": "success"]
                case "commandless": return ["sequence_id": sequence, "result": "success"]
                default: return nil
                }
            }
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
            defer { device.disconnect(); try? FileManager.default.removeItem(at: root) }
            let usage = StudioPrintUsageSpy()
            let printer = StudioLANPrinter(storageRoot: root, testUpload: { _, _, _ in "native-ack-fixture.gcode.3mf" }, usage: usage)
            XCTAssertTrue(device.connect(name: "Fixture", host: "192.168.1.10", serial: serial,
                                         accessCode: "fixture", remember: false))
            transport.fullReport(model: "O1C2")
            let connectedBy = Date().addingTimeInterval(3)
            while device.phase != .connected && Date() < connectedBy { await Task.yield() }
            await settleDeviceIdentityFixture(device)
            let request = StudioLANPrinter.Request(package: package, taskName: "Fixture", plateIndex: 1,
                amsMapping: [], amsMapping2: [], nozzleMapping: [], useAMS: false,
                bedLeveling: 0, flowCalibration: 0, nozzleOffsetCalibration: 0, timelapse: false, printerModel: "Bambu Lab H2C")
            let start = Task { try await printer.start(request, device: device) }
            if ["absent", "wrongSequence", "commandless"].contains(scenario) {
                let sentBy = Date().addingTimeInterval(3)
                while transport.commands == 0 && Date() < sentBy { await Task.yield() }
                for _ in 0..<100 { await Task.yield() }
                XCTAssertEqual(printer.jobs.last?.state, .sending, scenario)
                device.disconnect()
            }
            try await start.value
            if scenario == "resumed" {
                let id = try XCTUnwrap(printer.jobs.last?.id)
                XCTAssertEqual(usage.milestones, [.printAttempt, .printUploaded, .printAccepted])
                transport.fullReport(state: "PAUSE", file: "native-ack-fixture.gcode.3mf", model: "O1C2")
                let limit = Date().addingTimeInterval(4)
                while printer.watchingJob != nil && Date() < limit { await Task.yield() }
                XCTAssertEqual(usage.events, [.printUnconfirmed])
                XCTAssertEqual(usage.reasons, [.printPaused])
                transport.fullReport(state: "RUNNING", file: "native-ack-fixture.gcode.3mf", model: "O1C2")
                while usage.recovered.isEmpty && Date() < limit { await Task.yield() }
                transport.fullReport(state: "RUNNING", file: "native-ack-fixture.gcode.3mf", model: "O1C2")
                for _ in 0..<20 { await Task.yield() }
                XCTAssertEqual(usage.recovered, [id.uuidString])
                XCTAssertEqual(printer.latest?.state, .attention, "Analytics must not change the operational ledger")
                XCTAssertEqual(transport.commands, 1)
                continue
            }
            if scenario == "refusal" { XCTAssertEqual(usage.reasons, [.printCommandFailed]) }
            if scenario == "accepted" {
                XCTAssertEqual(printer.jobs.last?.commandAccepted, true)
                XCTAssertNotNil(printer.watchingJob)
                XCTAssertTrue(usage.events.isEmpty, "Command approval is not a start")
                transport.fullReport(state: "RUNNING", file: "other.gcode.3mf", model: "O1C2")
                for _ in 0..<100 { await Task.yield() }
                XCTAssertNotEqual(printer.jobs.last?.state, .printing)
                XCTAssertTrue(usage.events.isEmpty, "Wrong file")
                transport.fullReport(state: "RUNNING", file: "native-ack-fixture.gcode.3mf", model: "O1C2")
                let runningBy = Date().addingTimeInterval(3)
                while printer.jobs.last?.state != .printing && Date() < runningBy { await Task.yield() }
                XCTAssertEqual(printer.jobs.last?.state, .printing)
                XCTAssertEqual(transport.commands, 1)
                XCTAssertEqual(usage.events, [.printStarted])
                XCTAssertEqual(usage.routes, [.direct])
                XCTAssertEqual(usage.keys, [try XCTUnwrap(printer.jobs.last).id.uuidString])
                print("SIM_START O1C2 direct accepted matchingJob onePublish")
                continue
            }
            XCTAssertEqual(printer.jobs.last?.state, scenario == "refusal" ? .failed : .uncertain, scenario)
            XCTAssertNotEqual(printer.jobs.last?.commandAccepted, true, scenario)
            XCTAssertEqual(transport.commands, 1, scenario)
            XCTAssertNil(printer.watchingJob)
            XCTAssertEqual(usage.events, [scenario == "refusal" ? .printFailed : .printUnconfirmed], scenario)
            XCTAssertEqual(usage.routes, [.direct])
            print("SIM_START O1C2 direct \(scenario) \(scenario == "refusal" ? "failed" : "uncertain") onePublish")
        }
    }

    func testBackgroundUploadFinalCommandRequiresFreshFullReport() async throws {
        for scenario in ["noFull", "freshFull", "freshWatch", "sessionEnded", "foregroundWithoutFull"] {
            let fresh = scenario == "freshFull" || scenario == "freshWatch"
            let (folder, package) = try makePackage()
            let transport = AuthorityGraceTransport(), gate = BlockingSyntheticUpload()
            transport.acknowledges = fresh
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(),
                endpoints: StudioPrinterMemoryEndpoint(), makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
            let activity = StudioBackgroundActivity(begin: { _, _ in UIBackgroundTaskIdentifier(rawValue: 1) }, end: { _ in })
            let printer = StudioLANPrinter(storageRoot: folder, backgroundActivity: activity,
                testUpload: { _, _, _ in try await gate.upload() })
            XCTAssertTrue(device.connect(name: "Fixture", host: "192.168.1.10", serial: serial,
                                         accessCode: "fixture", remember: false))
            transport.fullReport(model: "O1C2")
            let deadline = Date().addingTimeInterval(8)
            while device.phase != .connected && Date() < deadline { await Task.yield() }
            XCTAssertEqual(device.phase, .connected)
            await settleDeviceIdentityFixture(device)
            let request = StudioLANPrinter.Request(package: package, taskName: "Fixture", plateIndex: 1,
                amsMapping: [], amsMapping2: [], nozzleMapping: [], useAMS: false,
                bedLeveling: 0, flowCalibration: 0, nozzleOffsetCalibration: 0, timelapse: false, printerModel: "Bambu Lab H2C")
            let send = Task { try await printer.start(request, device: device) }
            let uploadDeadline = Date().addingTimeInterval(8)
            while !(await gate.didStart()) && Date() < uploadDeadline { await Task.yield() }
            guard await gate.didStart() else {
                send.cancel()
                XCTFail("The H2C fixture did not reach its synthetic upload: " + scenario)
                return
            }
            device.sceneEnteredBackground()
            XCTAssertFalse(device.canSendControlCommands)
            if fresh {
                transport.fullReport(model: "O1C2")
                let limit = Date().addingTimeInterval(8)
                while printer.startingJob.map({ !device.canFinishBackgroundPrint($0.id, session: device.existingLocalPrintSession() ?? UUID()) }) ?? true {
                    if Date() >= limit { XCTFail("Fresh full report not accepted"); break }
                    await Task.yield()
                }
            }
            if scenario == "sessionEnded" { device.disconnect() }
            if scenario == "foregroundWithoutFull" { device.enteredForeground() }
            var closes = 0
            if scenario == "freshFull" {
                StudioPrintSendActivity.shared.closeWhenIdle { closes += 1; device.enteredBackground() }
                XCTAssertEqual(closes, 0)
            }
            await gate.finish()
            try await send.value
            XCTAssertEqual(transport.commands, fresh ? 1 : 0)
            if fresh { XCTAssertTrue(printer.jobs.last?.commandAccepted == true) }
            if scenario == "freshFull" {
                XCTAssertEqual(closes, 1)
                XCTAssertFalse(StudioPrintSendActivity.shared.hasPendingClose)
                XCTAssertFalse(StudioPrintSendActivity.shared.isSending)
                XCTAssertEqual(device.phase, .suspended)
            }
            if scenario == "freshWatch" {
                transport.fullReport(state: "RUNNING", file: "native-fixture.gcode.3mf", model: "O1C2")
                let limit = Date().addingTimeInterval(8)
                while printer.jobs.last?.state != .printing && Date() < limit {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertEqual(printer.jobs.last?.state, .printing)
                XCTAssertEqual(transport.commands, 1)
                XCTAssertFalse(StudioPrintSendActivity.shared.isSending)
            }
            XCTAssertFalse(device.canSendControlCommands)
        }
    }

    func testMappedH2CBackgroundSendRechecksFrozenInventory() async throws {
        for scenario in ["unchanged", "changedNozzle", "unqualifiedModel"] {
            let (folder, package) = try makePackage()
            let transport = AuthorityGraceTransport(), gate = BlockingSyntheticUpload()
            transport.acknowledges = true
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(),
                endpoints: StudioPrinterMemoryEndpoint(), makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
            let activity = StudioBackgroundActivity(begin: { _, _ in UIBackgroundTaskIdentifier(rawValue: 1) }, end: { _ in })
            let printer = StudioLANPrinter(storageRoot: folder, backgroundActivity: activity,
                testUpload: { _, _, _ in try await gate.upload() })
            XCTAssertTrue(device.connect(name: "Fixture H2C", host: "192.168.1.10", serial: serial,
                                         accessCode: "fixture", remember: false))
            transport.h2cReport(subscribe: true)
            let initialDeadline = Date().addingTimeInterval(8)
            while (try? device.printerSyncInventory(.printer)) == nil && Date() < initialDeadline { await Task.yield() }
            let reviewedPrinter = try device.printerSyncInventory(.printer)
            let reviewedAMS = try device.printerSyncInventory(.filaments)
            let nozzles = try device.reportedNozzlesForMapping()
            func slots(_ inventory: StudioPrinterSyncInventory) -> [StudioBridgePrintSlot] {
                inventory.slots.map { .init(amsID: $0.amsID, slotID: $0.trayID, material: $0.material,
                                             color: $0.color, filamentID: $0.filamentID, extruder: $0.logicalExtruder) }
            }
            let slot = try XCTUnwrap(slots(reviewedAMS).first)
            let filaments = [StudioBridgePrintFilament(index: 0, presetName: "PLA", material: "PLA",
                filamentID: slot.filamentID, color: slot.color, extruder: 2, slot: slot)]
            XCTAssertTrue(StudioPrintHotendChoice.slotsMatch(filaments, current: slots(reviewedAMS)))
            let slice = StudioPrintHotendChoice.Slice(dynamic: false,
                requirements: [.init(key: 0, extruder: 2, flow: 0, diameter: 0.4)])
            let reviewed = StudioPrintHotendChoice.Review(slice: slice, inventory: reviewedPrinter, ams: reviewedAMS,
                replacementTarget: nozzles.replacementTarget, package: package, filaments: filaments, calibration: 0)
            func currentReview() -> StudioPrintHotendChoice.Review? {
                guard let inventory = try? device.printerSyncInventory(.printer),
                      let ams = try? device.printerSyncInventory(.filaments),
                      let nozzles = try? device.reportedNozzlesForMapping(),
                      StudioPrintHotendChoice.slotsMatch(filaments, current: slots(ams)),
                      StudioPrintHotendChoice.unambiguous(inventory.nozzles, replacementTarget: nozzles.replacementTarget) else { return nil }
                return .init(slice: slice, inventory: inventory, ams: ams, replacementTarget: nozzles.replacementTarget,
                             package: package, filaments: filaments, calibration: 0)
            }
            XCTAssertNil(StudioPrintHotendChoice.reviewProblem(mapping: [0], reviewed: reviewed, current: currentReview()))
            let fresh = try XCTUnwrap(currentReview())
            XCTAssertEqual(StudioPrintHotendChoice.restoring([0: 0], from: reviewed, to: fresh, recommendation: [0]), [0])
            XCTAssertNil(StudioPrintHotendChoice.restoring([0: 1], from: reviewed, to: fresh, recommendation: [0]),
                         "A right-side toolpath cannot restore a manual left hotend")
            XCTAssertNil(StudioPrintHotendChoice.restoring([1: 0], from: reviewed, to: fresh, recommendation: [0]))
            let anotherSetup = StudioPrintHotendChoice.Review(slice: fresh.slice, inventory: fresh.inventory, ams: fresh.ams,
                replacementTarget: fresh.replacementTarget, package: fresh.package, filaments: fresh.filaments, calibration: 1)
            XCTAssertNil(StudioPrintHotendChoice.restoring([0: 0], from: reviewed, to: anotherSetup, recommendation: [0]))
            await settleDeviceIdentityFixture(device)
            let request = StudioLANPrinter.Request(package: package, taskName: "Mapped H2C", plateIndex: 1,
                amsMapping: [3], amsMapping2: [["ams_id": 0, "slot_id": 3]], nozzleMapping: [0], useAMS: true,
                bedLeveling: 0, flowCalibration: 0, nozzleOffsetCalibration: 0, timelapse: false, printerModel: "Bambu Lab H2C")
            var reviewChecks = 0
            let send = Task { try await printer.start(request, device: device, blockedElsewhere: {
                reviewChecks += 1
                return StudioPrintHotendChoice.reviewProblem(mapping: [0], reviewed: reviewed, current: currentReview())
            }) }
            let uploadDeadline = Date().addingTimeInterval(8)
            while !(await gate.didStart()) && Date() < uploadDeadline { await Task.yield() }
            guard await gate.didStart() else {
                send.cancel()
                XCTFail("Mapped send did not reach its synthetic upload: " + scenario)
                return
            }
            device.sceneEnteredBackground()
            XCTAssertNil(currentReview(), "General inventory access is blocked in background")
            transport.h2cReport(model: scenario == "unqualifiedModel" ? "N10" : "O1C2",
                                diameter: scenario == "changedNozzle" ? 0.6 : 0.4)
            let limit = Date().addingTimeInterval(8)
            while printer.startingJob.map({ !device.canFinishBackgroundPrint($0.id, session: device.existingLocalPrintSession() ?? UUID()) }) ?? true {
                if Date() >= limit { XCTFail("Background full report was not accepted"); break }
                await Task.yield()
            }
            XCTAssertFalse(device.canSendControlCommands)
            await gate.finish()
            try await send.value
            XCTAssertEqual(reviewChecks, 2, "Preflight and final frozen mapping checks must both run: " + scenario)
            XCTAssertEqual(transport.commands, scenario == "unchanged" ? 1 : 0, scenario)
            XCTAssertFalse(device.canSendControlCommands)
        }
    }

    private func makePackage() throws -> (URL, StudioPrintPackage) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lan-package-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("plate.gcode.3mf")
        let bytes = Data("synthetic package".utf8)
        try bytes.write(to: file)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let source = String(repeating: "a", count: 40)
        let receipt: [String: Any] = ["schema_version": 1, "structurally_verified": true, "physical_print_qualified": false,
            "revision": 7, "source_sha": source, "archive_sha256": hash, "gcode_sha256": String(repeating: "b", count: 64),
            "path": file.path]
        return (folder, try StudioPrintPackage(path: file.path, receipt: receipt, expectedRevision: 7, sourceCommit: source))
    }
}
