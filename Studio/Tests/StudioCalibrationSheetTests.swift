import XCTest
@testable import Studio

/// Device > Calibration and the flow-dynamics (K) history: the exact fields
/// Bambu Studio sends (calibration option bits, extrusion_cali_set / _del),
/// the dialog's gates and the completion latch. No printer, no network.
final class StudioCalibrationSheetTests: XCTestCase {
    private static let calibrationFile = "/usr/etc/print/auto_cali_for_user_param.gcode"

    @MainActor
    private func snapshot(_ replacements: [(String, String)] = []) throws -> StudioPrinterSnapshot {
        var json = StudioFilamentUIFixture.initial
        for (old, new) in replacements {
            XCTAssertTrue(json.contains(old), "fixture lacks \(old)")
            json = json.replacingOccurrences(of: old, with: new)
        }
        var reducer = StudioPrinterTelemetryReducer()
        return try XCTUnwrap(try reducer.consume(Data(json.utf8)))
    }

    private func wire(_ fields: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["print": fields], options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    @MainActor
    private func fixtureRecords() throws -> [StudioCalibrationRecord] {
        try XCTUnwrap(StudioCalibrationRecord.parse(reply: ["command": "extrusion_cali_get", "result": "success",
            "nozzle_diameter": "0.4", "filaments": StudioFilamentUIFixture.flowProfiles]))
    }

    // MARK: Command

    func testCalibrationOptionBitsMatchBambuStudio() throws {
        typealias Item = StudioCalibrationItem
        XCTAssertEqual(Item.allCases.map(\.bit), [1, 2, 4, 8, 16, 32, 64])
        XCTAssertEqual(Item.allCases.map(\.key),
                       ["xcam_cali", "bed_leveling", "vibration", "motor_noise", "nozzle_cali", "bed_cali", "clump_pos_cali"])
        XCTAssertEqual(StudioCalibrationCommand.option([.bedLeveling, .vibration, .nozzleOffset]), 22, "H2C default")
        XCTAssertEqual(StudioCalibrationCommand.option([.bedLeveling, .vibration, .nozzleOffset, .highTemperatureBed]), 54)
        XCTAssertEqual(StudioCalibrationCommand.option([.motorNoise]), 8)
        XCTAssertEqual(StudioCalibrationCommand.option(Set(Item.allCases)), 127)
        XCTAssertFalse(Item.defaultSelection.contains(.highTemperatureBed), "STUDIO-10091: unchecked by default")
        XCTAssertEqual(Item.defaultSelection.count, 6)

        let fields = try XCTUnwrap(StudioCalibrationCommand.start([.bedLeveling, .vibration, .nozzleOffset]))
        XCTAssertEqual(try wire(fields), #"{"print":{"command":"calibration","option":22}}"#)
        XCTAssertEqual(try wire(XCTUnwrap(StudioCalibrationCommand.start([.highTemperatureBed]))),
                       #"{"print":{"command":"calibration","option":32}}"#)
        XCTAssertNil(StudioCalibrationCommand.start([]), "nothing selected sends nothing")
    }

    func testRoutesAreAllowListed() {
        XCTAssertEqual(StudioCalibrationCommand.routes, ["print.calibration", "print.extrusion_cali_get",
                                                         "print.extrusion_cali_set", "print.extrusion_cali_del"])
        XCTAssertTrue(StudioCalibrationCommand.routes.isSubset(of: StudioMQTTCodec.appCommandRoutes))
        XCTAssertEqual(try wire(StudioCalibrationCommand.fetchHistory()),
                       #"{"print":{"command":"extrusion_cali_get","filament_id":""}}"#)
    }

    /// The Flow dynamics wizard's routes sit beside the sheet's: results,
    /// the legacy automatic start and choosing a saved result for a slot.
    func testFlowDynamicsRoutesAreAllowListedBesideTheSheets() {
        let all = StudioCalibrationCommand.routes.union(StudioFlowDynamicsCommand.routes)
        XCTAssertEqual(all, ["print.calibration", "print.extrusion_cali_get", "print.extrusion_cali_set", "print.extrusion_cali_del",
                             "print.extrusion_cali_get_result", "print.extrusion_cali", "print.extrusion_cali_sel"])
        XCTAssertTrue(all.isSubset(of: StudioMQTTCodec.appCommandRoutes))
        XCTAssertFalse(StudioMQTTCodec.appCommandRoutes.contains("print.flowrate_cali"), "flow rate is not built")
    }

    /// A refused table read ("result": "fail") is not an empty table.
    func testHistoryParseRejectsARefusal() {
        XCTAssertNil(StudioCalibrationRecord.parse(reply: ["command": "extrusion_cali_get", "result": "fail", "reason": "busy",
                                                           "filaments": [] as [[String: Any]]]))
        XCTAssertEqual(StudioCalibrationRecord.parse(reply: ["command": "extrusion_cali_get", "result": "success",
                                                             "filaments": [] as [[String: Any]]]), [])
    }

    // MARK: Report and gates

    @MainActor
    func testH2CReportShowsBambusOptions() throws {
        let report = StudioCalibrationReport(try snapshot())
        XCTAssertTrue(report.supported)
        XCTAssertTrue(report.fdmMode)
        XCTAssertFalse(report.isInPrinting)
        XCTAssertFalse(report.isCalibrationRunning)
        XCTAssertEqual(report.visibleItems, [.bedLeveling, .vibration, .nozzleOffset, .highTemperatureBed],
                       "no lidar, no clumping position; motor noise only when the printer says so")
        XCTAssertTrue(report.rackSupported, "fun bit 60")
        XCTAssertEqual(report.caliVersion, 3)
        XCTAssertEqual(report.rightNozzleDiameter, 0.4)
    }

    @MainActor
    func testMotorNoiseFollowsHomeFlagThenFun() throws {
        // fun bit 10 (new protocol) wins over home_flag.
        let viaFun = StudioCalibrationReport(try snapshot([(#""fun":"1000000000000000""#, #""fun":"1000000000000400""#)]))
        XCTAssertTrue(viaFun.visibleItems.contains(.motorNoise))
        let funClear = StudioCalibrationReport(try snapshot([(#""home_flag":0"#, #""home_flag":2097152"#)]))
        XCTAssertFalse(funClear.visibleItems.contains(.motorNoise), "fun bit 10 = 0 overrides home_flag bit 21")
        // Without the new-protocol fields, home_flag bit 21 decides.
        let viaHomeFlag = StudioCalibrationReport(try snapshot([(#""home_flag":0"#, #""home_flag":2097152"#),
                                                                (#""fun":"1000000000000000","#, "")]))
        XCTAssertTrue(viaHomeFlag.visibleItems.contains(.motorNoise))
        XCTAssertFalse(viaHomeFlag.rackSupported)
    }

    func testStartButtonStates() {
        typealias Start = StudioCalibrationStart
        var idle = StudioCalibrationReport()
        idle.state = "IDLE"
        let selection = StudioCalibrationItem.defaultSelection
        XCTAssertEqual(Start.button(idle, selection: selection, completed: false, canSend: true, commandInFlight: false),
                       .init(title: "Start calibration", enabled: true))
        XCTAssertEqual(Start.button(idle, selection: [], completed: false, canSend: true, commandInFlight: false),
                       .init(title: "No step selected", enabled: false))
        XCTAssertEqual(Start.button(idle, selection: [.microLidar, .clumpingPosition], completed: false, canSend: true,
                                    commandInFlight: false).title, "No step selected", "hidden options don't count")
        XCTAssertEqual(Start.button(idle, selection: selection, completed: true, canSend: true, commandInFlight: false),
                       .init(title: "Completed", enabled: true))

        let offline = Start.button(idle, selection: selection, completed: false, canSend: false, commandInFlight: false)
        XCTAssertFalse(offline.enabled)
        XCTAssertNotNil(offline.reason)
        XCTAssertFalse(Start.button(idle, selection: selection, completed: false, canSend: true, commandInFlight: true).enabled)
        XCTAssertFalse(Start.button(idle, selection: selection, completed: false, canSend: true, commandInFlight: false,
                                    awaitingReport: true).enabled, "no second start while an accepted one isn't reported")

        var printing = idle
        printing.state = "RUNNING"; printing.gcodeFile = "native.gcode.3mf"
        for state in ["RUNNING", "PAUSE", "PREPARE", "SLICING"] {
            printing.state = state
            let button = Start.button(printing, selection: selection, completed: false, canSend: true, commandInFlight: false)
            XCTAssertEqual(button.title, "Start calibration")
            XCTAssertFalse(button.enabled, "Bambu would re-enable it with a box ticked; the iPad keeps it off while \(state)")
            XCTAssertEqual(button.reason, "The printer is busy with a print.")
        }

        var calibrating = idle
        calibrating.state = "RUNNING"; calibrating.gcodeFile = Self.calibrationFile; calibrating.stage = 1
        XCTAssertTrue(calibrating.isCalibrationRunning)
        XCTAssertEqual(Start.button(calibrating, selection: selection, completed: false, canSend: true, commandInFlight: false),
                       .init(title: "Calibrating", enabled: false))
        calibrating.stage = nil
        XCTAssertTrue(calibrating.isCalibrationRunning, "stg_cur missing or 255 is \"not 0\" for Bambu")
        calibrating.stage = 0
        XCTAssertFalse(calibrating.isCalibrationRunning)

        var laser = idle
        laser.fdmMode = false
        XCTAssertEqual(Start.button(laser, selection: selection, completed: false, canSend: true, commandInFlight: false),
                       .init(title: "Calibration", enabled: false, reason: "Printer 2D mode does not support 3D calibration"))

        var changing = idle
        changing.changingFilament = true
        XCTAssertFalse(Start.button(changing, selection: selection, completed: false, canSend: true, commandInFlight: false).enabled)

        var other = idle
        other.supported = false
        XCTAssertFalse(Start.button(other, selection: selection, completed: false, canSend: true, commandInFlight: false).enabled)
    }

    @MainActor
    func testGatesFromReports() throws {
        let selection = StudioCalibrationItem.defaultSelection
        func button(_ snapshot: StudioPrinterSnapshot) -> StudioCalibrationStart.Button {
            StudioCalibrationStart.button(StudioCalibrationReport(snapshot), selection: selection, completed: false,
                                          canSend: true, commandInFlight: false)
        }
        XCTAssertTrue(button(try snapshot()).enabled)
        XCTAssertFalse(button(try snapshot([(#""gcode_state":"IDLE""#, #""gcode_state":"RUNNING","gcode_file":"native.gcode.3mf""#)])).enabled)
        XCTAssertEqual(button(try snapshot([(#""device":{"extruder":"#, #""device":{"type":16,"extruder":"#)])).title, "Calibration")
        XCTAssertFalse(button(try snapshot([(#""printer_type":"O1C2""#, #""printer_type":"O1D""#)])).enabled)

        let running = try snapshot([(#""gcode_state":"IDLE""#,
            #""gcode_state":"RUNNING","gcode_file":"/usr/etc/print/auto_cali_for_user_param.gcode","mc_print_stage":2,"stg":[13,2,1],"stg_cur":1"#)])
        XCTAssertEqual(button(running).title, "Calibrating")
        XCTAssertEqual(StudioCalibrationReport(running).steps.map(\.status), [.done, .done, .current])
    }

    func testStepListUsesBambuStageNames() {
        let steps = StudioCalibrationReport.steps([13, 2, 1, 3], current: 1)
        XCTAssertEqual(steps.map(\.name), ["Homing toolhead", "Heatbed preheating", "Auto bed leveling", "Vibration compensation"])
        XCTAssertEqual(steps.map(\.status), [.done, .done, .current, .upcoming])
        XCTAssertEqual(StudioCalibrationReport.steps([13, 2], current: nil).map(\.status), [.upcoming, .upcoming])
        XCTAssertEqual(StudioCalibrationReport.steps([13, 2], current: 40).map(\.status), [.upcoming, .upcoming],
                       "no match ticks nothing")
        XCTAssertEqual(StudioCalibrationReport.steps([39, 40], current: nil, allDone: true).map(\.name),
                       ["Nozzle offset calibration", "High-temperature auto bed leveling"])
    }

    func testConfirmationListsStepsAndTime() {
        let text = StudioCalibrationStart.confirmation([.bedLeveling, .vibration, .nozzleOffset])
        XCTAssertEqual(text.title, "Start calibration?")
        XCTAssertTrue(text.message.contains("Auto bed leveling, Vibration compensation and Nozzle offset calibration"))
        XCTAssertTrue(text.message.contains("The printer will heat and move for about 35 minutes. Clear the build plate."))
        let hot = StudioCalibrationStart.confirmation([.highTemperatureBed])
        XCTAssertTrue(hot.message.contains("about 20 minutes"))
        XCTAssertTrue(hot.message.contains("heats the bed to a high temperature"))
    }

    // MARK: Completion latch

    private func report(_ state: String, file: String? = nil, printStage: Int?, stage: Int? = nil,
                        stages: [Int] = []) -> StudioCalibrationReport {
        var report = StudioCalibrationReport()
        report.state = state; report.gcodeFile = file; report.printStage = printStage
        report.stage = stage; report.stageList = stages
        return report
    }

    func testCompletedOnlyAfterRunningThenStageOne() {
        var progress = StudioCalibrationProgress()
        progress.observe(report("IDLE", printStage: 1))
        progress.observe(report("PREPARE", file: Self.calibrationFile, printStage: 2, stage: 13, stages: [13, 2, 1]))
        progress.observe(report("RUNNING", file: Self.calibrationFile, printStage: 2, stage: 1, stages: [13, 2, 1]))
        XCTAssertEqual(progress.outcome, .noResult)
        progress.observe(report("IDLE", file: Self.calibrationFile, printStage: 1, stage: 0))
        XCTAssertEqual(progress.outcome, .completed)
        XCTAssertEqual(progress.lastStages, [13, 2, 1])
        progress.reset()
        XCTAssertEqual(progress.outcome, .noResult)
    }

    func testNoCompletionWithoutSeeingTheRun() {
        var progress = StudioCalibrationProgress()
        progress.observe(report("IDLE", file: Self.calibrationFile, printStage: 2, stage: 0))
        progress.observe(report("IDLE", file: Self.calibrationFile, printStage: 1, stage: 0))
        XCTAssertEqual(progress.outcome, .noResult, "Bambu would latch Completed here; the iPad never saw it run")
    }

    func testStopIsNeverCompleted() {
        var progress = StudioCalibrationProgress()
        progress.observe(report("RUNNING", file: Self.calibrationFile, printStage: 2, stage: 3, stages: [13, 3]))
        progress.observe(report("FAILED", file: Self.calibrationFile, printStage: 2, stage: 3, stages: [13, 3]))
        XCTAssertEqual(progress.outcome, .stopped)
        progress.observe(report("FAILED", file: Self.calibrationFile, printStage: 1, stage: 3))
        XCTAssertEqual(progress.outcome, .stopped)
    }

    func testStageOneSeenWhileStillRunningCompletesAfterwards() {
        var progress = StudioCalibrationProgress()
        progress.observe(report("RUNNING", file: Self.calibrationFile, printStage: 2, stage: 3, stages: [13, 3]))
        // The last report that still reads as running already carries mc_print_stage 1.
        progress.observe(report("RUNNING", file: Self.calibrationFile, printStage: 1, stage: 3, stages: [13, 3]))
        XCTAssertEqual(progress.outcome, .noResult, "not claimed while the report still reads as running")
        progress.observe(report("IDLE", file: Self.calibrationFile, printStage: 1, stage: 0))
        XCTAssertEqual(progress.outcome, .completed)

        // Any other mc_print_stage change clears the edge (parse_state_changed_event).
        var cleared = StudioCalibrationProgress()
        cleared.observe(report("RUNNING", file: Self.calibrationFile, printStage: 2, stage: 3, stages: [3]))
        cleared.observe(report("RUNNING", file: Self.calibrationFile, printStage: 1, stage: 3, stages: [3]))
        cleared.observe(report("RUNNING", file: Self.calibrationFile, printStage: 2, stage: 3, stages: [3]))
        cleared.observe(report("IDLE", file: Self.calibrationFile, printStage: 2, stage: 0))
        XCTAssertEqual(cleared.outcome, .ended)

        // A stop after the edge is still a stop.
        var stopped = StudioCalibrationProgress()
        stopped.observe(report("RUNNING", file: Self.calibrationFile, printStage: 2, stage: 3, stages: [3]))
        stopped.observe(report("RUNNING", file: Self.calibrationFile, printStage: 1, stage: 3, stages: [3]))
        stopped.observe(report("FAILED", file: Self.calibrationFile, printStage: 1, stage: 3))
        XCTAssertEqual(stopped.outcome, .stopped)
    }

    func testEndedThenCompletedAndNewJobClears() {
        var progress = StudioCalibrationProgress()
        progress.observe(report("RUNNING", file: Self.calibrationFile, printStage: 2, stage: 39, stages: [39]))
        progress.observe(report("IDLE", file: Self.calibrationFile, printStage: 2, stage: 0))
        XCTAssertEqual(progress.outcome, .ended, "no completion signal yet")
        progress.observe(report("IDLE", file: Self.calibrationFile, printStage: 1, stage: 0))
        XCTAssertEqual(progress.outcome, .completed)
        progress.observe(report("RUNNING", file: "native.gcode.3mf", printStage: 2, stage: 0))
        XCTAssertEqual(progress.outcome, .noResult)
    }

    // MARK: Flow-dynamics history

    @MainActor
    func testHistoryParseKeepsEveryBambuField() throws {
        let records = try fixtureRecords()
        XCTAssertEqual(records.count, 4)
        let first = records[0]
        XCTAssertEqual(first.caliIndex, 1)
        XCTAssertEqual(first.flowLetter, "H")
        XCTAssertEqual(first.flowName, "High Flow")
        XCTAssertEqual(first.nozzleIDCode, "HH00-0.4")
        XCTAssertEqual(first.k, 0.018, accuracy: 1e-9)
        XCTAssertEqual(first.n, 1.4, accuracy: 1e-9)
        XCTAssertEqual(first.nozzleIDLabel, "R")
        XCTAssertEqual(first.kText, "0.018")
        XCTAssertEqual(records[2].nozzlePosition, 18)
        XCTAssertEqual(records[2].nozzleIDLabel, "3", "rack holder 0x12 is holder 3")
        XCTAssertEqual(records[3].extruderID, 1)
        XCTAssertEqual(records[3].nozzleIDLabel, "N/A")

        let rows: [[String: Any]] = [
            ["cali_idx": "7", "filament_id": "GFA00", "k_value": 0.02, "n_coef": 1, "nozzle_id": "HB00-0.6",
             "extruder_id": 1, "nozzle_sn": "SN1", "ams_id": 2, "slot_id": 3, "tray_id": 11, "confidence": 1],
            ["cali_idx": 8, "filament_id": "GFA00", "k_value": "11", "nozzle_id": "HS00-0.4"],
            ["cali_idx": 9, "filament_id": "GFA00", "k_value": "-0.1", "nozzle_id": "HS00-0.4"],
            ["cali_idx": 10, "filament_id": "GFA00", "k_value": "0.03", "nozzle_id": "X", "nozzle_diameter": 0.8],
        ]
        let reply: [String: Any] = ["command": "extrusion_cali_get", "nozzle_diameter": "0.6", "filaments": rows]
        let parsed = try XCTUnwrap(StudioCalibrationRecord.parse(reply: reply))
        XCTAssertEqual(parsed.map(\.caliIndex), [7, 10], "K outside 0...10 is dropped")
        XCTAssertEqual(parsed[0].diameter, 0.6, "a row without a diameter takes the reply's")
        XCTAssertEqual(parsed[0].flowLetter, "B")
        XCTAssertEqual(parsed[0].nozzleSN, "SN1")
        XCTAssertEqual([parsed[0].amsID, parsed[0].slotID, parsed[0].trayID, parsed[0].confidence], [2, 3, 11, 1])
        XCTAssertEqual(parsed[1].flowLetter, "S", "a short nozzle_id reads as standard")
        XCTAssertEqual(parsed[1].nozzleIDCode, "HS00-0.8")
        XCTAssertNil(StudioCalibrationRecord.parse(reply: ["command": "extrusion_cali_get"]))
    }

    @MainActor
    func testHistoryRowsPerNozzle() throws {
        let records = try fixtureRecords()
        XCTAssertEqual(StudioCalibrationHistory.rows(records, extruderID: 0, diameter: 0.4).map(\.name),
                       ["PLA Basic HF test", "PLA Matte", "PLA Matte rack"])
        XCTAssertEqual(StudioCalibrationHistory.rows(records, extruderID: 1, diameter: 0.4).map(\.name), ["PETG HF"])
        XCTAssertTrue(StudioCalibrationHistory.rows(records, extruderID: 0, diameter: 0.6).isEmpty)
        XCTAssertEqual(StudioCalibrationHistory.defaultDiameter(nil), 0.4)
        XCTAssertEqual(StudioCalibrationHistory.defaultDiameter(0.6), 0.6)
        XCTAssertEqual(StudioCalibrationHistory.defaultDiameter(0.5), 0.4)
    }

    @MainActor
    func testEditCommandMatchesBambuStudio() throws {
        let records = try fixtureRecords()
        let fields = StudioCalibrationCommand.edit(records[0], name: "PLA HF", k: 0.025)
        let expected: [String: Any] = ["command": "extrusion_cali_set", "nozzle_diameter": "0.4", "filaments": [[
            "ams_id": 0, "cali_idx": 1, "extruder_id": 0, "filament_id": "GFA00", "k_value": "0.025000",
            "n_coef": "1.400000", "name": "PLA HF", "nozzle_diameter": "0.4", "nozzle_id": "HH00-0.4", "nozzle_pos": 0,
            "nozzle_sn": "", "setting_id": "GFSA00", "slot_id": 0, "tray_id": -1] as [String: Any]]]
        XCTAssertEqual(fields as NSDictionary, expected as NSDictionary)
        XCTAssertTrue(try wire(fields).hasPrefix(#"{"print":{"command":"extrusion_cali_set","filaments":[{"ams_id":0,"cali_idx":1,"#))

        var unplaced = records[1]
        unplaced.nozzlePosition = -1
        unplaced.caliIndex = -1
        let row = try XCTUnwrap((StudioCalibrationCommand.edit(unplaced, name: "x", k: 0.02)["filaments"] as? [[String: Any]])?.first)
        XCTAssertNil(row["nozzle_pos"], "nozzle_pos / nozzle_sn only when nozzle_pos >= 0")
        XCTAssertNil(row["nozzle_sn"])
        XCTAssertNil(row["cali_idx"], "cali_idx only when >= 0")
        XCTAssertEqual(row["tray_id"] as? Int, -1, "tray_id is always written")
        XCTAssertEqual(row["k_value"] as? String, "0.020000")
    }

    @MainActor
    func testDeleteCommandSendsTheRecordsOwnExtruderAndNozzle() throws {
        let records = try fixtureRecords()
        let left: [String: Any] = ["command": "extrusion_cali_del", "cali_idx": 4, "extruder_id": 1, "filament_id": "GFG02",
                                   "nozzle_diameter": "0.4", "nozzle_id": "HS00-0.4", "nozzle_pos": 1, "nozzle_sn": ""]
        XCTAssertEqual(StudioCalibrationCommand.delete(records[3]) as NSDictionary, left as NSDictionary,
                       "the record's own extruder (Bambu's history window sends 0)")
        let rack: [String: Any] = ["command": "extrusion_cali_del", "cali_idx": 3, "extruder_id": 0, "filament_id": "GFA01",
                                   "nozzle_diameter": "0.4", "nozzle_id": "HS00-0.4", "nozzle_pos": 18, "nozzle_sn": ""]
        XCTAssertEqual(StudioCalibrationCommand.delete(records[2]) as NSDictionary, rack as NSDictionary)
        XCTAssertEqual(try wire(StudioCalibrationCommand.delete(records[3])),
                       #"{"print":{"cali_idx":4,"command":"extrusion_cali_del","extruder_id":1,"filament_id":"GFG02","nozzle_diameter":"0.4","nozzle_id":"HS00-0.4","nozzle_pos":1,"nozzle_sn":""}}"#)
        var unplaced = records[0]
        unplaced.nozzlePosition = -1
        let fields = StudioCalibrationCommand.delete(unplaced)
        XCTAssertNil(fields["nozzle_pos"])
        XCTAssertNil(fields["nozzle_sn"])
    }

    func testSendResultClassification() {
        XCTAssertEqual(StudioCalibrationSendResult(StudioFilamentCommandError.unconfirmed),
                       .uncertain(StudioFilamentCommandError.unconfirmed.localizedDescription))
        XCTAssertEqual(StudioCalibrationSendResult(StudioFilamentCommandError.connectionLost),
                       .uncertain(StudioFilamentCommandError.connectionLost.localizedDescription))
        XCTAssertEqual(StudioCalibrationSendResult(StudioFilamentCommandError.busy),
                       .failed(StudioFilamentCommandError.busy.localizedDescription))
        XCTAssertEqual(StudioCalibrationSendResult(StudioFilamentCommandError.refused("No.")), .failed("No."))
        XCTAssertEqual(StudioCalibrationSendResult(StudioLANCommandError.sendFailed),
                       .failed(StudioLANCommandError.sendFailed.localizedDescription))
    }

    @MainActor
    func testReadBackComparesTheExactSentValues() throws {
        let records = try fixtureRecords()
        var table = records
        table[1].name = "Matte 2"; table[1].k = 0.0241
        XCTAssertTrue(StudioCalibrationHistory.tableShows(table, edit: records[1], name: "Matte 2", k: 0.0241))
        XCTAssertFalse(StudioCalibrationHistory.tableShows(records, edit: records[1], name: "PLA Matte", k: 0.0241),
                       "0.024 vs 0.0241 differs on the wire, though by less than 0.0005")
        XCTAssertFalse(StudioCalibrationHistory.tableShows(table, edit: records[1], name: "Matte 3", k: 0.0241))
        XCTAssertFalse(StudioCalibrationHistory.tableShows(nil, edit: records[1], name: "Matte 2", k: 0.0241))
        XCTAssertTrue(StudioCalibrationHistory.tableShows(Array(records.dropLast()), deleted: records[3]))
        XCTAssertFalse(StudioCalibrationHistory.tableShows(records, deleted: records[3]))
        XCTAssertFalse(StudioCalibrationHistory.tableShows(nil, deleted: records[3]))

        typealias H = StudioCalibrationHistory
        XCTAssertEqual(H.verdict(.failed("Refused."), read: true, shows: true, done: "ok", notShown: "no"), .error("Refused."),
                       "a refusal is a failure whatever the table shows")
        XCTAssertEqual(H.verdict(.answered, read: true, shows: true, done: "ok", notShown: "no"), .done("ok"))
        XCTAssertEqual(H.verdict(.answered, read: true, shows: false, done: "ok", notShown: "no"), .warning("no"))
        guard case .warning = H.verdict(.answered, read: false, shows: false, done: "ok", notShown: "no") else {
            return XCTFail("an unread table is never success")
        }
        XCTAssertEqual(H.verdict(.uncertain("No answer."), read: true, shows: false, done: "ok", notShown: "no"), .warning("No answer."))
        guard case .done = H.verdict(.uncertain("No answer."), read: true, shows: true, done: "ok", notShown: "no") else {
            return XCTFail("the table may confirm an unanswered command")
        }
    }

    func testFloatTextMatchesStdToStringOfFloat() {
        XCTAssertEqual(StudioCalibrationCommand.floatText(0.02), "0.020000")
        XCTAssertEqual(StudioCalibrationCommand.floatText(1.4), "1.400000")
        XCTAssertEqual(StudioCalibrationCommand.floatText(0), "0.000000")
        XCTAssertEqual(StudioCalibrationCommand.floatText(0.0185), "0.018500")
    }

    @MainActor
    func testEditValidationUsesBambusRules() throws {
        let records = try fixtureRecords()
        let matte = records[1]
        func error(_ name: String, _ k: String) -> StudioCalibrationHistory.EditError? {
            if case .failure(let failure) = StudioCalibrationHistory.validateEdit(matte, name: name, kText: k, history: records) {
                return failure
            }
            return nil
        }
        XCTAssertEqual(error(String(repeating: "a", count: 41), "0.02"), .nameTooLong)
        XCTAssertNil(error(String(repeating: "a", count: 40), "0.02"))
        XCTAssertEqual(error("   ", "0.02"), .nameEmpty)
        XCTAssertEqual(error("", "0.02"), .nameEmpty)
        XCTAssertEqual(error("Matte", "0"), .invalidK, "K must be above 0")
        XCTAssertEqual(error("Matte", "2"), .invalidK, "K must be below 2")
        XCTAssertEqual(error("Matte", "abc"), .invalidK)
        XCTAssertEqual(error("Matte", ""), .invalidK)
        XCTAssertEqual(error("PLA Matte rack", "0.02"), .duplicateName("PLA Matte rack"),
                       "same filament, extruder, flow and diameter")
        XCTAssertNil(error("PLA Matte", "0.02"), "keeping the name is fine")
        XCTAssertEqual(StudioCalibrationHistory.EditError.invalidK.localizedDescription, "K must be 0–2.")

        guard case .success(let value) = StudioCalibrationHistory.validateEdit(matte, name: "Matte 2", kText: " 0,031 ",
                                                                              history: records) else {
            return XCTFail("expected a valid edit")
        }
        XCTAssertEqual(value.name, "Matte 2")
        XCTAssertEqual(value.k, 0.031, accuracy: 1e-12)
        // A different filament may reuse a name.
        guard case .success = StudioCalibrationHistory.validateEdit(records[0], name: "PLA Matte", kText: "0.018",
                                                                   history: records) else {
            return XCTFail("a different filament may use the name")
        }
    }

    // MARK: Simulated printer

    #if targetEnvironment(simulator)
    @MainActor
    private func handle(_ fixture: StudioFilamentUIFixture, _ fields: [String: Any]) throws -> (handled: Bool, reply: [String: Any]) {
        // Through JSON, as the fixture receives it (numbers become NSNumber).
        let object = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: fields))
        let wireFields = try XCTUnwrap(object as? [String: Any])
        let name = try XCTUnwrap(fields["command"] as? String)
        var reply: [String: Any] = ["command": name, "sequence_id": "1", "result": "success"]
        let handled = StudioFilamentUIFixture.calibrationFixture(fixture, "print", name, wireFields, &reply)
        return (handled, reply)
    }

    @MainActor
    func testSimulatedPrinterEditsAndDeletesProfiles() throws {
        StudioCalibrationSimulator.reset()
        defer { StudioCalibrationSimulator.reset() }
        let fixture = StudioFilamentUIFixture()
        fixture.report = ["gcode_state": "IDLE", "cali_version": 3]
        XCTAssertFalse(try handle(fixture, StudioCalibrationCommand.fetchHistory()).handled,
                       "the filament fixture answers until a profile is edited")
        XCTAssertFalse(try handle(fixture, ["command": "ams_control", "param": "done"]).handled)

        let records = try fixtureRecords()
        let edited = try handle(fixture, StudioCalibrationCommand.edit(records[1], name: "PLA Matte 2", k: 0.03))
        XCTAssertTrue(edited.handled)
        XCTAssertEqual(edited.reply["result"] as? String, "success")
        XCTAssertEqual(fixture.report["cali_version"] as? Int, 4)

        let table = try handle(fixture, StudioCalibrationCommand.fetchHistory())
        XCTAssertTrue(table.handled)
        let after = try XCTUnwrap(StudioCalibrationRecord.parse(reply: table.reply))
        let matte = try XCTUnwrap(after.first { $0.id == records[1].id })
        XCTAssertEqual(matte.name, "PLA Matte 2")
        XCTAssertEqual(matte.k, 0.03, accuracy: 1e-9)

        XCTAssertEqual(try handle(fixture, StudioCalibrationCommand.delete(records[3])).reply["result"] as? String, "success")
        let remaining = try XCTUnwrap(StudioCalibrationRecord.parse(reply: try handle(fixture, StudioCalibrationCommand.fetchHistory()).reply))
        XCTAssertEqual(remaining.count, 3)
        XCTAssertFalse(remaining.contains { $0.id == records[3].id })
        XCTAssertEqual(fixture.report["cali_version"] as? Int, 5)

        let again = try handle(fixture, StudioCalibrationCommand.delete(records[3])).reply
        XCTAssertEqual(again["result"] as? String, "fail")
    }

    @MainActor
    func testSimulatedPrinterStartsTheSelectedStages() throws {
        StudioCalibrationSimulator.reset()
        defer { StudioCalibrationSimulator.reset() }
        let fixture = StudioFilamentUIFixture()
        fixture.report = ["gcode_state": "IDLE", "mc_print_stage": 1]
        let started = try handle(fixture, try XCTUnwrap(StudioCalibrationCommand.start([.bedLeveling, .vibration, .nozzleOffset])))
        XCTAssertTrue(started.handled)
        XCTAssertEqual(started.reply["result"] as? String, "success")
        XCTAssertEqual(fixture.report["gcode_state"] as? String, "PREPARE")
        XCTAssertEqual(fixture.report["stg"] as? [Int], [13, 2, 1, 3, 7, 14, 39])
        XCTAssertEqual(fixture.report["stg_cur"] as? Int, 13)
        XCTAssertTrue((fixture.report["gcode_file"] as? String ?? "").contains("auto_cali_for_user"))

        let busy = try handle(fixture, try XCTUnwrap(StudioCalibrationCommand.start([.vibration])))
        XCTAssertEqual(busy.reply["result"] as? String, "fail", "refused while it runs")
        let invalid = try handle(fixture, ["command": "calibration", "option": 0])
        XCTAssertEqual(invalid.reply["result"] as? String, "fail")
    }
    #endif
}
