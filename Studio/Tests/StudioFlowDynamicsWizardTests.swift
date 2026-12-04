import CryptoKit
import PrinterFileTransfer
import XCTest
@testable import Studio

/// Device > Calibration > Flow dynamics: the exact fields Bambu Studio sends
/// (extrusion_cali_get_result / _set / _sel / legacy extrusion_cali and the
/// calibration print's project_file), the engine request, result parsing,
/// the capability gates and the run state machine. No printer, no network.
final class StudioFlowDynamicsWizardTests: XCTestCase {
    private func wire(_ fields: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["print": fields], options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    /// Same JSON value (numbers compared by value, so 0.4 is 0.4 however it prints).
    private func sameJSON(_ value: [String: Any], _ expected: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(expected.utf8)) as? [String: Any])
        let produced = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: value)) as? [String: Any])
        XCTAssertEqual(NSDictionary(dictionary: produced), NSDictionary(dictionary: parsed), file: file, line: line)
    }

    private func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    @MainActor
    private func snapshot(_ replacements: [(String, String)] = []) throws -> StudioPrinterSnapshot {
        var text = StudioFilamentUIFixture.initial
        for (old, new) in replacements {
            XCTAssertTrue(text.contains(old), "fixture lacks \(old)")
            text = text.replacingOccurrences(of: old, with: new)
        }
        var reducer = StudioPrinterTelemetryReducer()
        return try XCTUnwrap(try reducer.consume(Data(text.utf8)))
    }

    private static let flowFun = ("\"fun\":\"1000000000000000\"", "\"fun\":\"1000010000000080\"")

    private func makePackage() throws -> StudioPrintPackage {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flow-package-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("calibration.gcode.3mf")
        let bytes = Data("synthetic calibration package".utf8)
        try bytes.write(to: file)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let source = String(repeating: "a", count: 40)
        let receipt: [String: Any] = ["schema_version": 1, "structurally_verified": true, "physical_print_qualified": false,
            "revision": 7, "source_sha": source, "archive_sha256": hash, "gcode_sha256": String(repeating: "b", count: 64),
            "path": file.path]
        return try StudioPrintPackage(path: file.path, receipt: receipt, expectedRevision: 7, sourceCommit: source)
    }

    private let rightStd = StudioFlowDynamicsNozzle(extruderID: 0, diameter: 0.4, flowLetter: "S")
    private let leftStd = StudioFlowDynamicsNozzle(extruderID: 1, diameter: 0.4, flowLetter: "S")
    private func slot(_ ams: Int, _ index: Int, extruder: Int, filament: String = "GFA00", name: String = "PLA Basic") -> StudioFlowDynamicsSlot {
        StudioFlowDynamicsSlot(amsID: ams, slotID: index, extruderID: extruder, filamentID: filament, settingID: "GFS" + filament.dropFirst(2),
                               filamentName: name, color: "FFFFFF", material: "PLA")
    }

    // MARK: Golden messages

    @MainActor
    func testRoutesAreAllowListedAndGated() {
        XCTAssertEqual(StudioFlowDynamicsCommand.routes,
                       ["print.extrusion_cali_get_result", "print.extrusion_cali", "print.extrusion_cali_sel"])
        XCTAssertTrue(StudioFlowDynamicsCommand.routes.isSubset(of: StudioMQTTCodec.appCommandRoutes))
        XCTAssertTrue(StudioCalibrationCommand.routes.isSubset(of: StudioMQTTCodec.appCommandRoutes))
        // The firmware-update gate: starting a calibration heats and moves.
        for command in ["extrusion_cali", "flowrate_cali", "project_file", "calibration"] {
            XCTAssertTrue(StudioDeviceStore.startsOrMoves(envelope: "print", ["command": command]), command)
        }
        for command in ["extrusion_cali_get_result", "extrusion_cali_set", "extrusion_cali_sel", "extrusion_cali_get", "stop"] {
            XCTAssertFalse(StudioDeviceStore.startsOrMoves(envelope: "print", ["command": command]), command)
        }
    }

    func testGetResultMatchesBambuStudio() throws {
        XCTAssertEqual(try wire(StudioFlowDynamicsCommand.getResult(diameter: 0.4)),
                       #"{"print":{"command":"extrusion_cali_get_result","nozzle_diameter":"0.4"}}"#)
        XCTAssertEqual(try wire(StudioFlowDynamicsCommand.getResult(diameter: 0.6)),
                       #"{"print":{"command":"extrusion_cali_get_result","nozzle_diameter":"0.6"}}"#)
        // A directly connected rack asks for every diameter: "", never "0".
        XCTAssertEqual(try wire(StudioFlowDynamicsCommand.getResult(diameter: nil)),
                       #"{"print":{"command":"extrusion_cali_get_result","nozzle_diameter":""}}"#)
        XCTAssertEqual(try wire(StudioFlowDynamicsCommand.getResult(diameter: 0.5)),
                       #"{"print":{"command":"extrusion_cali_get_result","nozzle_diameter":"0"}}"#, "to_string_nozzle_diameter")
    }

    func testAutomaticSaveMatchesBambuStudio() throws {
        let rows: [StudioFlowDynamicsCommand.SaveRow] = [
            .init(trayID: 1, extruderID: 0, nozzleIDCode: "HS00-0.4", diameter: 0.4, amsID: 0, slotID: 1,
                  filamentID: "GFA01", settingID: "GFSA01", name: "Right Nozzle_R_Std_PLA Matte", k: 0.021, n: 1.3,
                  nozzlePosition: 0, nozzleSN: "SN1"),
            .init(trayID: 128, caliIndex: 7, extruderID: 1, nozzleIDCode: "HH00-0.4", diameter: 0.4, amsID: 128, slotID: 0,
                  filamentID: "GFG02", settingID: "GFSG02", name: "Left Nozzle_HF_PETG HF", k: 0.035, n: 1.4),
        ]
        let fields = try XCTUnwrap(StudioFlowDynamicsCommand.save(rows, automatic: true))
        XCTAssertEqual(try wire(fields), #"{"print":{"command":"extrusion_cali_set","filaments":["#
            + #"{"ams_id":0,"extruder_id":0,"filament_id":"GFA01","k_value":"0.021000","n_coef":"1.300000","name":"Right Nozzle_R_Std_PLA Matte","#
            + #""nozzle_diameter":"0.4","nozzle_id":"HS00-0.4","nozzle_pos":0,"nozzle_sn":"SN1","setting_id":"GFSA01","slot_id":1,"tray_id":1},"#
            + #"{"ams_id":128,"cali_idx":7,"extruder_id":1,"filament_id":"GFG02","k_value":"0.035000","n_coef":"1.400000","name":"Left Nozzle_HF_PETG HF","#
            + #""nozzle_diameter":"0.4","nozzle_id":"HH00-0.4","setting_id":"GFSG02","slot_id":0,"tray_id":128}],"nozzle_diameter":"0.4"}}"#)
        XCTAssertNil(StudioFlowDynamicsCommand.save([], automatic: true), "nothing to save sends nothing")
    }

    func testManualSaveSendsLiteralNCoefAndBambusZeroAmsSlot() throws {
        let row = StudioFlowDynamicsCommand.SaveRow(trayID: 2, extruderID: 0, nozzleIDCode: "HS00-0.4", diameter: 0.4,
            filamentID: "GFG99", settingID: "", name: "Generic PETG", k: 0.04, n: 1.9)
        XCTAssertEqual(try wire(XCTUnwrap(StudioFlowDynamicsCommand.save([row], automatic: false))),
                       #"{"print":{"command":"extrusion_cali_set","filaments":[{"ams_id":0,"extruder_id":0,"filament_id":"GFG99","#
                       + #""k_value":"0.040000","n_coef":"0.0","name":"Generic PETG","nozzle_diameter":"0.4","nozzle_id":"HS00-0.4","#
                       + #""setting_id":"","slot_id":0,"tray_id":2}],"nozzle_diameter":"0.4"}}"#)
    }

    func testSelectMatchesBambuStudio() throws {
        XCTAssertEqual(try wire(StudioFlowDynamicsCommand.select(StudioFilamentSlot(amsID: 0, slotID: 2), caliIndex: 9,
                                                                 filamentID: "GFG99", diameter: 0.4)),
                       #"{"print":{"ams_id":0,"cali_idx":9,"command":"extrusion_cali_sel","filament_id":"GFG99","nozzle_diameter":"0.4","slot_id":2,"tray_id":2}}"#)
        XCTAssertEqual(try wire(StudioFlowDynamicsCommand.select(StudioFilamentSlot(amsID: 128, slotID: 0), caliIndex: 3,
                                                                 filamentID: "GFG02", diameter: 0.4, nozzlePosition: 1, nozzleSN: "L1")),
                       #"{"print":{"ams_id":128,"cali_idx":3,"command":"extrusion_cali_sel","filament_id":"GFG02","nozzle_diameter":"0.4","#
                       + #""nozzle_pos":1,"nozzle_sn":"L1","slot_id":0,"tray_id":128}}"#)
    }

    func testLegacyStartMatchesBambuStudio() throws {
        let filament = StudioFlowDynamicsCommand.LegacyFilament(slot: slot(0, 1, extruder: 0, filament: "GFA01"), nozzle: rightStd,
                                                                 bedTemperature: 65, nozzleTemperature: 220, maxVolumetricSpeed: 21)
        XCTAssertEqual(try wire(XCTUnwrap(StudioFlowDynamicsCommand.legacyStart([filament]))),
                       #"{"print":{"command":"extrusion_cali","filaments":[{"ams_id":0,"bed_temp":65,"extruder_id":0,"filament_id":"GFA01","#
                       + #""max_volumetric_speed":"21.000000","nozzle_diameter":"0.4","nozzle_id":"HS00-0.4","nozzle_temp":220,"#
                       + #""setting_id":"GFSA01","slot_id":1,"tray_id":1}],"mode":0,"nozzle_diameter":"0.4"}}"#)
        XCTAssertNil(StudioFlowDynamicsCommand.legacyStart([]))
    }

    func testEngineRequestsFollowTheContract() throws {
        let printer = "Bambu Lab H2C 0.4 nozzle"
        // "extruder" is the slicer's index: 0 left, 1 right.
        let filaments = [StudioFlowDynamicsEngine.Filament(preset: "Bambu PETG HF @BBL H2C", color: "#2850E0", extruder: 0, nozzleVolumeType: "High Flow"),
                         StudioFlowDynamicsEngine.Filament(preset: "Bambu PLA Basic @BBL H2C", color: "#FFFFFF", extruder: 1, nozzleVolumeType: "Standard")]
        try sameJSON(StudioFlowDynamicsEngine.automatic(printer: printer, diameter: 0.4, plate: .texturedPEI, filaments: filaments),
                       ##"{"command":"calibrate","filaments":[{"color":"#2850E0","extruder":0,"nozzle_volume_type":"High Flow","preset":"Bambu PETG HF @BBL H2C"},"##
                       + ##"{"color":"#FFFFFF","extruder":1,"nozzle_volume_type":"Standard","preset":"Bambu PLA Basic @BBL H2C"}],"##
                       + #""mode":"auto_pa_line","nozzle_diameter":0.4,"plate_type":"Textured PEI Plate","printer":"Bambu Lab H2C 0.4 nozzle"}"#)
        // By eye carries the wizard's plate and nozzle size, never the open project's.
        try sameJSON(StudioFlowDynamicsEngine.byEye(.pattern, printer: printer, diameter: 0.6, plate: .cool, range: .directDrive, filament: filaments[1]),
                       ##"{"command":"calibrate","end":0.05,"extruder":1,"filament":{"color":"#FFFFFF","extruder":1,"nozzle_volume_type":"Standard","##
                       + #""preset":"Bambu PLA Basic @BBL H2C"},"mode":"pa_pattern","nozzle_diameter":0.6,"pass":1,"plate_type":"Cool Plate","#
                       + #""print_numbers":true,"printer":"Bambu Lab H2C 0.4 nozzle","start":0,"step":0.005}"#)
        // Physical extruder IDs (0 right, 1 left) become the slicer's (1 right, 0 left).
        XCTAssertEqual(StudioFlowDynamicsEngine.logicalExtruder(0), 1, "right")
        XCTAssertEqual(StudioFlowDynamicsEngine.logicalExtruder(1), 0, "left")
        // A plan's request: left nozzle first whatever the tap order, slot
        // colours as "#RRGGBB", each slot's own extruder and nozzle flow.
        let plan = StudioFlowDynamicsPlan(mode: .automatic,
            slots: [slot(0, 0, extruder: 0), slot(128, 0, extruder: 1, filament: "GFG02"), slot(0, 1, extruder: 0, filament: "GFA01")],
            nozzles: [rightStd, StudioFlowDynamicsNozzle(extruderID: 1, diameter: 0.4, flowLetter: "H")], plate: .engineering)
        XCTAssertEqual(plan.slots.map(\.id), ["128-0", "0-0", "0-1"], "left first, tap order within a nozzle")
        try sameJSON(XCTUnwrap(StudioFlowDynamicsEngine.request(for: plan, presets: ["B", "A", "C"], printer: printer)),
                       ##"{"command":"calibrate","filaments":[{"color":"#FFFFFF","extruder":0,"nozzle_volume_type":"High Flow","preset":"B"},"##
                       + ##"{"color":"#FFFFFF","extruder":1,"nozzle_volume_type":"Standard","preset":"A"},"##
                       + ##"{"color":"#FFFFFF","extruder":1,"nozzle_volume_type":"Standard","preset":"C"}],"##
                       + #""mode":"auto_pa_line","nozzle_diameter":0.4,"plate_type":"Engineering Plate","printer":"Bambu Lab H2C 0.4 nozzle"}"#)
        XCTAssertNil(StudioFlowDynamicsEngine.request(for: plan, presets: ["A"], printer: printer), "one preset per slot")
        XCTAssertNil(StudioFlowDynamicsEngine.request(for: plan, presets: ["B", "A", "C"], printer: ""), "the connected printer is named")
        let e3d = StudioFlowDynamicsPlan(mode: .automatic, slots: [slot(0, 0, extruder: 0)],
            nozzles: [StudioFlowDynamicsNozzle(extruderID: 0, diameter: 0.4, flowLetter: "B")], plate: .engineering)
        XCTAssertNil(StudioFlowDynamicsEngine.request(for: e3d, presets: ["A"], printer: printer), "no engine flow type for E3D High Flow")
        let line = StudioFlowDynamicsPlan(mode: .line, slots: [slot(0, 0, extruder: 0)], nozzles: [rightStd], plate: .cool, range: .directDrive)
        try sameJSON(XCTUnwrap(StudioFlowDynamicsEngine.request(for: line, presets: ["A"], printer: printer)),
                       ##"{"command":"calibrate","end":0.05,"extruder":1,"filament":{"color":"#FFFFFF","extruder":1,"nozzle_volume_type":"Standard","##
                       + #""preset":"A"},"mode":"pa_line","nozzle_diameter":0.4,"pass":1,"plate_type":"Cool Plate","#
                       + #""print_numbers":true,"printer":"Bambu Lab H2C 0.4 nozzle","start":0,"step":0.005}"#)
        XCTAssertEqual(StudioFlowDynamicsMode.allCases.map(\.subtaskName),
                       ["auto_pa_line_calib_mode", "pa_line_calib_mode", "pa_pattern_calib_mode"], "CalibUtils.cpp:351-359")
        XCTAssertEqual(StudioFlowDynamicsPlate.allCases.map(\.printerCode), ["pc", "ep", "pei", "pte", "suprtack"])
    }

    /// The engine's answer names, for each project filament, which request
    /// filament it is (request_index). Anything that doesn't name every
    /// chosen filament exactly once, on its nozzle, is refused.
    func testEngineAnswerGivesTheProjectFilamentOrder() throws {
        let plan = StudioFlowDynamicsPlan(mode: .automatic,
            slots: [slot(0, 1, extruder: 0), slot(128, 0, extruder: 1), slot(254, 0, extruder: 1)], nozzles: [rightStd, leftStd],
            plate: .texturedPEI)
        XCTAssertEqual(plan.slots.map(\.id), ["128-0", "254-0", "0-1"])
        func entry(_ filament: Int, _ request: Int, _ extruder: Int) -> [String: Any] {
            ["filament": filament, "request_index": request, "extruder": extruder, "preset": "P\(request)"]
        }
        let answer: [String: Any] = ["mode": "auto_pa_line", "filaments": [entry(1, 1, 0), entry(2, 0, 0), entry(3, 2, 1)]]
        let filaments = try XCTUnwrap(StudioFlowDynamicsEngine.projectFilaments(answer, plan: plan))
        XCTAssertEqual(filaments.map(\.requestIndex), [1, 0, 2])
        XCTAssertEqual(filaments.map(\.preset), ["P1", "P0", "P2"])

        XCTAssertNil(StudioFlowDynamicsEngine.projectFilaments(nil, plan: plan), "no answer")
        XCTAssertNil(StudioFlowDynamicsEngine.projectFilaments(["mode": "auto_pa_line"], plan: plan), "automatic needs the list")
        XCTAssertNil(StudioFlowDynamicsEngine.projectFilaments(["filaments": [entry(1, 1, 0), entry(2, 0, 0)]], plan: plan), "one missing")
        XCTAssertNil(StudioFlowDynamicsEngine.projectFilaments(["filaments": [entry(1, 1, 0), entry(2, 1, 0), entry(3, 2, 1)]], plan: plan),
                     "one twice")
        XCTAssertNil(StudioFlowDynamicsEngine.projectFilaments(["filaments": [entry(1, 1, 0), entry(2, 0, 0), entry(3, 3, 1)]], plan: plan),
                     "an index outside the request")
        XCTAssertNil(StudioFlowDynamicsEngine.projectFilaments(["filaments": [entry(1, 1, 1), entry(2, 0, 0), entry(3, 2, 1)]], plan: plan),
                     "on the other nozzle than asked")
        XCTAssertNil(StudioFlowDynamicsEngine.projectFilaments(["filaments": [entry(2, 1, 0), entry(1, 0, 0), entry(3, 2, 1)]], plan: plan),
                     "numbered out of order")
        XCTAssertNil(StudioFlowDynamicsEngine.projectFilaments(["filaments": [["filament": 1, "request_index": true, "extruder": 0],
                                                                              entry(2, 0, 0), entry(3, 2, 1)]], plan: plan), "not a number")

        // By eye: one filament; the list may be missing.
        let byEye = StudioFlowDynamicsPlan(mode: .line, slots: [slot(0, 0, extruder: 0)], nozzles: [rightStd], plate: .cool, range: .directDrive)
        XCTAssertEqual(StudioFlowDynamicsEngine.projectFilaments(["mode": "pa_line", "extruder": 1, "preset": "A"], plan: byEye)?.map(\.requestIndex), [0])
        XCTAssertEqual(StudioFlowDynamicsEngine.projectFilaments(["filaments": [entry(1, 0, 1)]], plan: byEye)?.map(\.requestIndex), [0])
        XCTAssertNil(StudioFlowDynamicsEngine.projectFilaments(["mode": "pa_line", "extruder": 0], plan: byEye), "built for the left nozzle")
    }

    // MARK: Calibration print

    @MainActor
    func testCalibrationProjectFileCarriesBambusTaskFields() throws {
        let package = try makePackage()
        // Tapped right (A2), then HT-A and the left spool; the request lists them
        // left first; the engine's answer numbers them 254, 128, then A2.
        let plan = StudioFlowDynamicsPlan(mode: .automatic,
            slots: [slot(0, 1, extruder: 0, filament: "GFA01"), slot(128, 0, extruder: 1, filament: "GFG02"), slot(254, 0, extruder: 1, filament: "GFU99")],
            nozzles: [rightStd, leftStd], plate: .texturedPEI, rack: true)
        let answer: [StudioFlowDynamicsEngine.ProjectFilament] = [.init(requestIndex: 1, extruder: 0, preset: nil),
            .init(requestIndex: 0, extruder: 0, preset: nil), .init(requestIndex: 2, extruder: 1, preset: nil)]
        let prepared = StudioFlowDynamicsPrepared(package: package, minutes: 14, filaments: answer)
        let fields = StudioLANPrinter.projectFile(try XCTUnwrap(plan.lanRequest(prepared)), file: "studio-cal.gcode.3mf")
        XCTAssertEqual(try json(fields),
            #"{"ams_mapping":[254,128,1],"ams_mapping2":[{"ams_id":254,"slot_id":0},{"ams_id":128,"slot_id":0},{"ams_id":0,"slot_id":1}],"#
            + #""auto_bed_leveling":0,"bed_leveling":true,"bed_type":"pte","cfg":"0","command":"project_file","#
            + #""extrude_cali_flag":1,"extrude_cali_manual_mode":0,"file":"studio-cal.gcode.3mf","flow_cali":true,"#
            + #""layer_inspect":true,"nozzle_mapping":[1,1,0],"nozzle_offset_cali":2,"param":"Metadata/plate_1.gcode","#
            + #""profile_id":"0","project_id":"0","subtask_id":"0","subtask_name":"auto_pa_line_calib_mode","task_id":"0","#
            + #""timelapse":false,"url":"ftp:///studio-cal.gcode.3mf","use_ams":true,"vibration_cali":false}"#)
        XCTAssertNil(plan.lanRequest(StudioFlowDynamicsPrepared(package: package, minutes: 14, filaments: Array(answer.prefix(2)))),
                     "an answer that leaves a filament out sends nothing")

        let byEye = StudioFlowDynamicsPlan(mode: .line, slots: [slot(254, 0, extruder: 1, filament: "GFU99")], nozzles: [leftStd],
                                           plate: .cool, range: .directDrive)
        let one = StudioFlowDynamicsPrepared(package: package, minutes: 9, filaments: [.init(requestIndex: 0, extruder: 0, preset: nil)])
        let manual = StudioLANPrinter.projectFile(try XCTUnwrap(byEye.lanRequest(one)), file: "f.gcode.3mf")
        XCTAssertEqual(manual["subtask_name"] as? String, "pa_line_calib_mode")
        XCTAssertEqual(manual["flow_cali"] as? Bool, false, "by eye: flow_cali false, auto_flow_cali 0")
        XCTAssertEqual(manual["extrude_cali_flag"] as? Int, 0)
        XCTAssertEqual(manual["bed_leveling"] as? Bool, true)
        XCTAssertEqual(manual["auto_bed_leveling"] as? Int, 0)
        XCTAssertEqual(manual["bed_type"] as? String, "pc")
        XCTAssertEqual(manual["use_ams"] as? Bool, false, "every filament external: use_ams false")
        XCTAssertNil(manual["nozzle_mapping"], "no rack: no nozzle_mapping")
    }

    /// The calibration fields enter project_file only through the new
    /// optional values: an ordinary print's command is byte for byte the
    /// same as before (the same golden the Mac helper pins).
    @MainActor
    func testOrdinaryPrintProjectFileIsUnchanged() throws {
        let package = try makePackage()
        let request = StudioLANPrinter.Request(package: package, taskName: "Benchy", plateIndex: 2, amsMapping: [0, -1],
            amsMapping2: [["ams_id": 0, "slot_id": 0], ["ams_id": 255, "slot_id": 255]], nozzleMapping: [16],
            useAMS: true, bedLeveling: 2, flowCalibration: 0, nozzleOffsetCalibration: 2, timelapse: false)
        XCTAssertNil(request.bedType); XCTAssertNil(request.bedLevelingOn)
        XCTAssertEqual(try json(StudioLANPrinter.projectFile(request, file: "native-x.gcode.3mf")),
            #"{"ams_mapping":[0,-1],"ams_mapping2":[{"ams_id":0,"slot_id":0},{"ams_id":255,"slot_id":255}],"#
            + #""auto_bed_leveling":2,"bed_leveling":false,"bed_type":"auto","cfg":"0","command":"project_file","#
            + #""extrude_cali_flag":0,"extrude_cali_manual_mode":0,"file":"native-x.gcode.3mf","flow_cali":false,"#
            + #""layer_inspect":true,"nozzle_mapping":[16],"nozzle_offset_cali":2,"param":"Metadata/plate_2.gcode","#
            + #""profile_id":"0","project_id":"0","subtask_id":"0","subtask_name":"Benchy","task_id":"0","#
            + #""timelapse":false,"url":"ftp:///native-x.gcode.3mf","use_ams":true,"vibration_cali":false}"#)
        let on = StudioLANPrinter.Request(package: package, taskName: #"Cube/1 "x""#, plateIndex: 1, amsMapping: [3],
            amsMapping2: [["ams_id": 0, "slot_id": 3]], nozzleMapping: nil, useAMS: false, bedLeveling: 1,
            flowCalibration: 1, nozzleOffsetCalibration: 0, timelapse: true)
        XCTAssertEqual(try json(StudioLANPrinter.projectFile(on, file: "f.gcode.3mf")),
            #"{"ams_mapping":[3],"ams_mapping2":[{"ams_id":0,"slot_id":3}],"auto_bed_leveling":1,"#
            + #""bed_leveling":true,"bed_type":"auto","cfg":"0","command":"project_file","extrude_cali_flag":1,"#
            + #""extrude_cali_manual_mode":0,"file":"f.gcode.3mf","flow_cali":true,"layer_inspect":true,"#
            + #""nozzle_offset_cali":0,"param":"Metadata/plate_1.gcode","profile_id":"0","project_id":"0","#
            + #""subtask_id":"0","subtask_name":"Cube/1 \"x\"","task_id":"0","timelapse":true,"#
            + #""url":"ftp:///f.gcode.3mf","use_ams":false,"vibration_cali":false}"#)
    }

    // MARK: Results

    func testResultParseFollowsBambusRules() throws {
        let reply: [String: Any] = ["command": "extrusion_cali_get_result", "result": "success", "nozzle_diameter": "0.4", "filaments": [
            ["extruder_id": 0, "nozzle_id": "HS00-0.4", "tray_id": 0, "ams_id": 0, "slot_id": 1, "filament_id": "GFA01",
             "setting_id": "GFSA01", "name": "", "k_value": "0.021000", "n_coef": "1.300000", "confidence": 0, "nozzle_pos": 0, "nozzle_sn": "SN"],
            ["extruder_id": 1, "nozzle_id": "HH00-0.4", "tray_id": 3, "ams_id": 128, "slot_id": 0, "filament_id": "GFG02",
             "k_value": 0.03, "n_coef": 1.4, "confidence": 1, "nozzle_diameter": 0.4],
            ["extruder_id": 1, "tray_id": 254, "ams_id": 254, "slot_id": 0, "filament_id": "GFU99", "k_value": "0", "confidence": 2],
            ["extruder_id": 0, "tray_id": 2, "ams_id": 0, "slot_id": 2, "filament_id": "GFG99", "k_value": "12.5", "confidence": 0],
        ]]
        guard case .rows(let rows) = StudioFlowDynamicsResults.parse(reply, newAutomatic: true) else { return XCTFail("rows") }
        XCTAssertEqual(rows.count, 3, "K outside 0...10 is dropped")
        XCTAssertEqual(rows.map(\.trayID), [1, 128, 254], "new auto: tray_id from ams_id / slot_id")
        XCTAssertEqual(rows.map(\.confidence), [0, 1, 2])
        XCTAssertEqual(rows.map(StudioFlowDynamicsResults.isUsable), [true, false, false], "only confidence 0 is a result")
        XCTAssertEqual(rows[0].diameter, 0.4, "a row without a diameter takes the reply's")
        XCTAssertEqual(rows[0].k, 0.021, accuracy: 1e-9); XCTAssertEqual(rows[1].k, 0.03, accuracy: 1e-9, "numbers or strings")
        XCTAssertEqual(rows[0].n, 1.3, accuracy: 1e-9)
        XCTAssertEqual(rows[0].nozzlePosition, 0); XCTAssertEqual(rows[0].nozzleSN, "SN")
        guard case .rows(let old) = StudioFlowDynamicsResults.parse(reply, newAutomatic: false) else { return XCTFail("rows") }
        XCTAssertEqual(old.map(\.trayID), [0, 3, 254], "older printers keep the reported tray_id")

        let failed: [String: Any] = ["command": "extrusion_cali_get_result", "result": "fail", "reason": "no result", "err_code": 50364480]
        XCTAssertEqual(StudioFlowDynamicsResults.parse(failed, newAutomatic: true), .failed(reason: "no result", code: 50364480))
        XCTAssertEqual(StudioFlowDynamicsResults.parse(["result": "success"], newAutomatic: true), .unreadable)
    }

    /// Short plain default names; the slot keeps two spools of one filament apart.
    func testDefaultNamesArePlainUniqueAndFit() {
        XCTAssertEqual(StudioFlowDynamicsResults.defaultName(filament: "PLA Basic", slotLabel: "A1", extruderID: 0, rack: true, nozzlePosition: 0),
                       "PLA Basic · A1 · Right")
        XCTAssertEqual(StudioFlowDynamicsResults.defaultName(filament: "PLA Basic", slotLabel: "A2", extruderID: 0),
                       "PLA Basic · A2 · Right", "the same filament in another slot gets another name")
        XCTAssertEqual(StudioFlowDynamicsResults.defaultName(filament: "Generic PETG", slotLabel: "HT-A", extruderID: 1, rack: true, nozzlePosition: 1),
                       "Generic PETG · HT-A · Left")
        XCTAssertEqual(StudioFlowDynamicsResults.defaultName(filament: "PLA Matte", slotLabel: "A3", extruderID: 0, rack: true, nozzlePosition: 0x12),
                       "PLA Matte · A3 · Rack 3", "a hotend on the rack")
        XCTAssertEqual(StudioFlowDynamicsResults.defaultName(filament: "PLA Matte", slotLabel: "A3", extruderID: 0, rack: false, nozzlePosition: 0x12),
                       "PLA Matte · A3 · Right")
        let long = StudioFlowDynamicsResults.defaultName(filament: "Bambu PLA Silk Dual Color Very Long Name Edition",
                                                         slotLabel: "Right spool", extruderID: 0)
        XCTAssertEqual(long, "Bambu PLA Silk · Right spool · Right", "shortened between words")
        XCTAssertLessThanOrEqual(long.unicodeScalars.count, StudioFlowDynamicsResults.maximumNameLength, "the printer keeps 40 characters")
        XCTAssertEqual(StudioFlowDynamicsResults.defaultName(filament: " ", slotLabel: "B4", extruderID: 1), "B4 · Left")

        // Two rows of one save with the same name, filament, nozzle and flow: the printer would keep only one.
        typealias Row = (name: String, filamentID: String, extruderID: Int, nozzleIDCode: String)
        let white: Row = ("PLA Basic", "GFA00", 0, "HS00-0.4"), black: Row = ("PLA Basic", "GFA00", 0, "HS00-0.4")
        XCTAssertEqual(StudioFlowDynamicsResults.duplicateName([white, black]), "PLA Basic")
        XCTAssertNil(StudioFlowDynamicsResults.duplicateName([white, ("PLA Basic", "GFA00", 1, "HS00-0.4")]), "other nozzle")
        XCTAssertNil(StudioFlowDynamicsResults.duplicateName([white, ("PLA Basic", "GFA00", 0, "HH00-0.4")]), "other flow")
        XCTAssertNil(StudioFlowDynamicsResults.duplicateName([white, ("PLA Basic", "GFA01", 0, "HS00-0.4")]), "other filament")
        XCTAssertNil(StudioFlowDynamicsResults.duplicateName([white, ("PLA Basic · A2", "GFA00", 0, "HS00-0.4")]))
    }

    // MARK: Gates

    @MainActor
    func testCapabilityFromFunBits() throws {
        let plain = StudioFlowDynamicsCapability(try snapshot())
        XCTAssertTrue(plain.supported); XCTAssertFalse(plain.automatic); XCTAssertFalse(plain.newAutomatic); XCTAssertTrue(plain.rack)
        XCTAssertEqual(plain.methods(), [.byEye], "no fun bit 7: By eye only")

        let full = StudioFlowDynamicsCapability(try snapshot([Self.flowFun]))
        XCTAssertTrue(full.automatic); XCTAssertTrue(full.newAutomatic); XCTAssertTrue(full.rack)
        XCTAssertEqual(full.methods(), [.automatic, .byEye])

        let legacy = StudioFlowDynamicsCapability(try snapshot([("\"fun\":\"1000000000000000\"", "\"fun\":\"80\"")]))
        XCTAssertTrue(legacy.automatic); XCTAssertFalse(legacy.newAutomatic); XCTAssertFalse(legacy.rack)
        XCTAssertEqual(legacy.methods(), [.byEye], "legacy auto needs filament values Studio doesn't have")
        XCTAssertEqual(legacy.methods(legacyValuesAvailable: true), [.automatic, .byEye])

        let other = StudioFlowDynamicsCapability(try snapshot([Self.flowFun, ("\"printer_type\":\"O1C2\"", "\"printer_type\":\"N2S\"")]))
        XCTAssertFalse(other.supported); XCTAssertEqual(other.methods(), [])
    }

    @MainActor
    func testSlotsAndEligibility() throws {
        let report = try snapshot([Self.flowFun])
        let slots = StudioFlowDynamicsSlot.inventory(report)
        XCTAssertEqual(slots.map(\.id), ["0-0", "0-1", "0-2", "128-0", "254-0"], "empty trays and the empty right spool are left out")
        XCTAssertEqual(slots.first { $0.id == "128-0" }?.extruderID, 1)
        XCTAssertEqual(slots.first { $0.id == "0-0" }?.extruderID, 0)
        XCTAssertEqual(slots.first { $0.id == "254-0" }?.label, "Left spool")
        XCTAssertEqual(slots.first { $0.id == "0-0" }?.filamentName, "PLA Basic")
        XCTAssertEqual(slots.first { $0.id == "0-1" }?.trayIndex, 1)

        let nozzle = StudioFlowDynamicsNozzle(report, extruderID: 0)
        XCTAssertEqual(nozzle.diameter, 0.4); XCTAssertEqual(nozzle.flowLetter, "S"); XCTAssertEqual(nozzle.nozzleIDCode, "HS00-0.4")
        XCTAssertEqual(nozzle.headline(rack: true), "0.4 mm · Standard · Nozzle R")
        XCTAssertEqual(StudioFlowDynamicsNozzle(report, extruderID: 1).headline(rack: true), "0.4 mm · Standard")

        let pla = slot(0, 0, extruder: 0)
        XCTAssertNil(StudioFlowDynamicsEligibility.problem(pla, nozzle: rightStd, method: .automatic))
        for tpu in ["GFU03", "GFU04"] {
            XCTAssertNotNil(StudioFlowDynamicsEligibility.problem(slot(0, 0, extruder: 0, filament: tpu), nozzle: rightStd, method: .automatic))
            XCTAssertNil(StudioFlowDynamicsEligibility.problem(slot(0, 0, extruder: 0, filament: tpu), nozzle: rightStd, method: .byEye))
        }
        let small = StudioFlowDynamicsNozzle(extruderID: 0, diameter: 0.2, flowLetter: "S")
        XCTAssertNotNil(StudioFlowDynamicsEligibility.problem(pla, nozzle: small, method: .automatic), "0.2 mm: no automatic")
        XCTAssertNil(StudioFlowDynamicsEligibility.problem(pla, nozzle: small, method: .byEye))
        let unset = StudioFlowDynamicsNozzle(extruderID: 0, diameter: 0.4, flowLetter: nil)
        XCTAssertNotNil(StudioFlowDynamicsEligibility.problem(pla, nozzle: unset, method: .automatic), "flow type unset")
        XCTAssertNotNil(StudioFlowDynamicsEligibility.problem(pla, nozzle: unset, method: .byEye))
        // Greyed out up front, not refused after Start.
        let tpuNozzle = StudioFlowDynamicsNozzle(extruderID: 0, diameter: 0.4, flowLetter: "U")
        XCTAssertEqual(StudioFlowDynamicsEligibility.problem(pla, nozzle: tpuNozzle, method: .automatic),
                       "Automatic calibration doesn't support the TPU High Flow nozzle. Use By eye.", "check_tpu_volume_type_before_cali")
        XCTAssertNil(StudioFlowDynamicsEligibility.problem(pla, nozzle: tpuNozzle, method: .byEye))
        let e3d = StudioFlowDynamicsNozzle(extruderID: 1, diameter: 0.4, flowLetter: "B")
        for method in [StudioFlowDynamicsMethod.automatic, .byEye] {
            XCTAssertEqual(StudioFlowDynamicsEligibility.problem(slot(128, 0, extruder: 1), nozzle: e3d, method: method),
                           "Polyform Slicer can't calibrate the E3D High Flow nozzle yet.", "no engine flow type for E3D High Flow")
        }

        let mixed = [0: StudioFlowDynamicsNozzle(extruderID: 0, diameter: 0.6, flowLetter: "S"), 1: leftStd]
        XCTAssertEqual(StudioFlowDynamicsEligibility.selectionProblem([pla, slot(128, 0, extruder: 1)], nozzles: mixed, method: .automatic),
                       "Choose filaments on nozzles of the same size.")
        XCTAssertNil(StudioFlowDynamicsEligibility.selectionProblem([pla, slot(128, 0, extruder: 1)], nozzles: [0: rightStd, 1: leftStd], method: .automatic))
        XCTAssertEqual(StudioFlowDynamicsEligibility.selectionProblem([pla, slot(0, 1, extruder: 0)], nozzles: [0: rightStd], method: .byEye),
                       "Choose one filament.")
        let nine = (0..<9).map { slot($0 / 4, $0 % 4, extruder: 0) }
        XCTAssertEqual(StudioFlowDynamicsEligibility.selectionProblem(nine, nozzles: [0: rightStd], method: .automatic), "Choose up to 8 filaments.")
    }

    func testRangeRules() {
        XCTAssertNil(StudioFlowDynamicsRange.directDrive.problem(pattern: .line))
        XCTAssertEqual(StudioFlowDynamicsRange.directDrive.lineCount, 11)
        XCTAssertEqual(StudioFlowDynamicsRange.parse(start: "0,01", end: "0.06", step: " 0.005 "), .init(start: 0.01, end: 0.06, step: 0.005))
        XCTAssertNil(StudioFlowDynamicsRange.parse(start: "", end: "0.05", step: "0.005"))
        XCTAssertNotNil(StudioFlowDynamicsRange(start: -0.01, end: 0.05, step: 0.005).problem(pattern: .line))
        XCTAssertNotNil(StudioFlowDynamicsRange(start: 0, end: 2.5, step: 0.005).problem(pattern: .line))
        XCTAssertNotNil(StudioFlowDynamicsRange(start: 0, end: 0.05, step: 0.0005).problem(pattern: .line))
        XCTAssertNotNil(StudioFlowDynamicsRange(start: 0.05, end: 0.05, step: 0.005).problem(pattern: .line), "end ≥ start + step")
        XCTAssertNotNil(StudioFlowDynamicsRange(start: 0, end: 1, step: 0.005).problem(pattern: .line), "more lines than the plate holds")
        // The pattern prints up to 100 steps (the engine refuses more after Start).
        XCTAssertEqual(StudioFlowDynamicsRange(start: 0, end: 1, step: 0.005).problem(pattern: .pattern),
                       "That range has too many steps for the pattern. Use a bigger step.")
        XCTAssertNil(StudioFlowDynamicsRange(start: 0, end: 0.5, step: 0.005).problem(pattern: .pattern), "exactly 100 steps")
        XCTAssertNotNil(StudioFlowDynamicsRange(start: 0, end: 0.505, step: 0.005).problem(pattern: .pattern), "101 steps")
        // Lines are counted rounded up, as Bambu counts them: 88 fit on the H2C's 320 mm plate.
        XCTAssertEqual(StudioFlowDynamicsRange(start: 0, end: 0.087, step: 0.001).lineCount, 88)
        XCTAssertNil(StudioFlowDynamicsRange(start: 0, end: 0.087, step: 0.001).problem(pattern: .line))
        XCTAssertEqual(StudioFlowDynamicsRange(start: 0, end: 0.0875, step: 0.001).lineCount, 89, "a part step is a line")
        XCTAssertNotNil(StudioFlowDynamicsRange(start: 0, end: 0.0875, step: 0.001).problem(pattern: .line))
    }

    @MainActor
    func testStartIsCheckedAgainstTheNewestReport() throws {
        let idle = try snapshot([Self.flowFun])
        let slots = StudioFlowDynamicsSlot.inventory(idle).filter { ["0-0", "128-0"].contains($0.id) }
        let plan = StudioFlowDynamicsPlan(mode: .automatic, slots: slots,
            nozzles: [StudioFlowDynamicsNozzle(idle, extruderID: 0), StudioFlowDynamicsNozzle(idle, extruderID: 1)], plate: .texturedPEI, rack: true)
        XCTAssertNil(plan.startProblem(idle, canSend: true, identityBlock: nil))
        XCTAssertNotNil(plan.startProblem(idle, canSend: false, identityBlock: nil), "not connected locally")
        XCTAssertEqual(plan.startProblem(idle, canSend: true, identityBlock: "Checking the printer."), "Checking the printer.", "identity block")
        let busy = try snapshot([Self.flowFun, ("\"gcode_state\":\"IDLE\"", "\"gcode_state\":\"RUNNING\"")])
        XCTAssertEqual(plan.startProblem(busy, canSend: true, identityBlock: nil), "The printer is busy. Start when it is idle.")
        let updating = try snapshot([Self.flowFun, ("\"cfg\":\"60003\"", "\"cfg\":\"60007\"")])
        XCTAssertTrue(updating.firmwareUpgradeState.forceUpgrade)
        XCTAssertEqual(plan.startProblem(updating, canSend: true, identityBlock: nil), "The printer is updating its firmware.")
        let swapped = try snapshot([Self.flowFun, ("\"tray_info_idx\":\"GFA00\"", "\"tray_info_idx\":\"GFA05\"")])
        XCTAssertEqual(plan.startProblem(swapped, canSend: true, identityBlock: nil), "The filament in A1 changed. Choose the filaments again.")
        let nozzle = try snapshot([Self.flowFun, ("{\"id\":1,\"diameter\":0.4,\"type\":\"HS00\"", "{\"id\":1,\"diameter\":0.6,\"type\":\"HS00\"")])
        XCTAssertEqual(plan.startProblem(nozzle, canSend: true, identityBlock: nil), "The left nozzle changed. Choose the filaments again.")
        XCTAssertEqual(plan.confirmation(minutes: 14).message,
                       "The printer will heat the bed and nozzles and print test lines for about 14 minutes. Clear the build plate.")
    }

    // MARK: Run

    func testRunClaimsAResultOnlyAfterSeeingIt() {
        typealias Report = StudioFlowDynamicsRun.Report
        var run = StudioFlowDynamicsRun(mode: .automatic)
        // An earlier calibration's FINISH still in the report: no claim.
        run.observe(Report(state: "FINISH", jobName: "auto_pa_line_calib_mode"))
        XCTAssertEqual(run.phase, .waiting)
        run.observe(Report(state: "IDLE", jobName: ""))
        XCTAssertEqual(run.phase, .waiting)
        run.observe(Report(state: "PREPARE", jobName: "auto_pa_line_calib_mode"))
        XCTAssertEqual(run.phase, .preparing)
        run.observe(Report(state: "RUNNING", jobName: "auto_pa_line_calib_mode"))
        XCTAssertEqual(run.phase, .running)
        run.observe(Report(state: "FINISH", jobName: "auto_pa_line_calib_mode"))
        XCTAssertEqual(run.phase, .finished)
        run.observe(Report(state: "IDLE", jobName: "auto_pa_line_calib_mode"))
        XCTAssertEqual(run.phase, .finished, "finished stays")

        var stopped = StudioFlowDynamicsRun(mode: .line)
        stopped.observe(Report(state: "RUNNING", jobName: "pa_line_calib_mode"))
        stopped.observe(Report(state: "FAILED", jobName: "pa_line_calib_mode"))
        XCTAssertEqual(stopped.phase, .stopped, "FAILED is a stop, never a result")

        var other = StudioFlowDynamicsRun(mode: .pattern)
        other.observe(Report(state: "RUNNING", jobName: "pa_pattern_calib_mode"))
        other.observe(Report(state: "RUNNING", jobName: "Benchy"))
        XCTAssertEqual(other.phase, .ended, "another job: no claim")
        other.observe(Report(state: "FINISH", jobName: "pa_pattern_calib_mode"))
        XCTAssertEqual(other.phase, .ended)

        var wrongMode = StudioFlowDynamicsRun(mode: .automatic)
        wrongMode.observe(Report(state: "RUNNING", jobName: "pa_line_calib_mode"))
        XCTAssertEqual(wrongMode.phase, .waiting, "another mode's job isn't this run")

        var legacy = StudioFlowDynamicsRun(mode: .automatic, legacy: true)
        legacy.observe(Report(state: "RUNNING", jobName: "", gcodeFile: "/usr/etc/print/auto_filament_cali_param.gcode"))
        legacy.observe(Report(state: "FINISH", jobName: "", gcodeFile: "/usr/etc/print/auto_filament_cali_param.gcode"))
        XCTAssertEqual(legacy.phase, .finished)
    }

    /// A run never seen printing still ends: FINISH or FAILED with its job
    /// name, once the printer's state has moved on from the one saved just
    /// before sending.
    @MainActor
    func testRunNotSeenPrintingEndsWhenTheReportMovesOnFromTheSavedOne() throws {
        typealias Report = StudioFlowDynamicsRun.Report
        // Refused at the start: straight from IDLE to FAILED with our job name.
        var refused = StudioFlowDynamicsRun(mode: .automatic, baseline: Report(state: "IDLE", jobName: "Benchy", gcodeFile: "benchy.3mf"))
        refused.observe(Report(state: "IDLE", jobName: "Benchy", gcodeFile: "benchy.3mf"))
        XCTAssertEqual(refused.phase, .waiting, "nothing has changed yet")
        refused.observe(Report(state: "FAILED", jobName: "auto_pa_line_calib_mode", gcodeFile: "studio-cal-2.gcode.3mf"))
        XCTAssertEqual(refused.phase, .stopped, "FAILED is a stop, never a result")

        // An earlier calibration's FINISH is the saved report. The same FINISH
        // is no claim, and neither is FINISH with this send's new file while
        // the state never moved: that FINISH is the last print's, merged with
        // a newer field. (This test once asserted .finished here: review N1.)
        let earlier = Report(state: "FINISH", jobName: "auto_pa_line_calib_mode", gcodeFile: "studio-cal-1.gcode.3mf")
        var run = StudioFlowDynamicsRun(mode: .automatic, baseline: earlier, marker: "studio-cal-2")
        run.observe(earlier)
        XCTAssertEqual(run.phase, .waiting, "the earlier run's FINISH is not this run's")
        run.observe(Report(state: "FINISH", jobName: "pa_line_calib_mode", gcodeFile: "studio-cal-2.gcode.3mf"))
        XCTAssertEqual(run.phase, .waiting, "another mode's job isn't this run")
        run.observe(Report(state: "FINISH", jobName: "auto_pa_line_calib_mode", gcodeFile: "studio-cal-2.gcode.3mf"))
        XCTAssertEqual(run.phase, .waiting, "the state is still the saved FINISH: not this run's end")
        XCTAssertFalse(run.stateMoved)

        // Studio closed seconds after sending: the saved record comes back with
        // its report, and the printer has finished meanwhile.
        let suite = "flow-dynamics-baseline-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let started = Date()
        let saved = StudioFlowDynamicsRecord(run: StudioFlowDynamicsRun(mode: .line, baseline: Report(state: "IDLE", jobName: "")),
                                             slots: [slot(0, 0, extruder: 0)], nozzles: [rightStd], plate: .cool, startedAt: started)
        let store = StudioFlowDynamicsRecordStore(defaults: defaults, key: "run")
        store.save(saved)
        var loaded = try XCTUnwrap(store.load(now: started.addingTimeInterval(1200)))
        XCTAssertEqual(loaded.run.baseline, Report(state: "IDLE", jobName: ""), "the saved report survives a relaunch")
        loaded.run.observe(Report(state: "FINISH", jobName: "pa_line_calib_mode"))
        XCTAssertEqual(loaded.run.phase, .finished)

        // Without a saved report (picked up from the report alone) nothing unseen is claimed.
        var unseen = StudioFlowDynamicsRun(mode: .automatic)
        unseen.observe(Report(state: "FAILED", jobName: "auto_pa_line_calib_mode"))
        XCTAssertEqual(unseen.phase, .waiting)
    }

    /// Review N1: the printer shows FINISH for the last print; a push brings
    /// this calibration's job name (and file) before gcode_state leaves
    /// FINISH. Nothing is claimed until the state has moved and the report
    /// names this send's uploaded file.
    func testStaleFinishWithANewJobNameIsNotThisRunsEnd() {
        typealias Report = StudioFlowDynamicsRun.Report
        let benchy = Report(state: "FINISH", jobName: "Benchy", gcodeFile: "native-benchy.gcode.3mf")
        let ours = "auto_pa_line_calib_mode", file = "studio-calibration-1a2b3c4d.gcode.3mf"
        var run = StudioFlowDynamicsRun(mode: .automatic, baseline: benchy, marker: StudioFlowDynamicsRun.marker(uploadedFile: file))
        XCTAssertEqual(run.marker, "studio-calibration-1a2b3c4d")
        run.observe(Report(state: "FINISH", jobName: ours, gcodeFile: "native-benchy.gcode.3mf"))
        XCTAssertEqual(run.phase, .waiting, "the new job name next to the old FINISH")
        run.observe(Report(state: "FINISH", jobName: ours, gcodeFile: file))
        XCTAssertEqual(run.phase, .waiting, "the new file too, the state still the old FINISH")
        XCTAssertTrue(run.needsFullReport, "only a full report after losing sight could settle it now")
        // The printer starts it: FINISH → PREPARE → RUNNING → FINISH with our file.
        run.observe(Report(state: "PREPARE", jobName: ours, gcodeFile: file))
        XCTAssertEqual(run.phase, .preparing)
        XCTAssertTrue(run.stateMoved)
        run.observe(Report(state: "RUNNING", jobName: ours, gcodeFile: file))
        XCTAssertEqual(run.phase, .running)
        run.observe(Report(state: "FINISH", jobName: ours, gcodeFile: file))
        XCTAssertEqual(run.phase, .finished)
        // Printed again after it was over: only its own file starts it over.
        run.observe(Report(state: "PREPARE", jobName: ours, gcodeFile: "studio-calibration-99999999.gcode.3mf"))
        XCTAssertEqual(run.phase, .finished, "another file of the same mode is another run")
        run.observe(Report(state: "PREPARE", jobName: ours, gcodeFile: file))
        XCTAssertEqual(run.phase, .preparing)

        // Moved without being seen printing (IDLE in between), then this file's FINISH: claimed.
        var unseen = StudioFlowDynamicsRun(mode: .automatic, baseline: benchy, marker: "studio-calibration-1a2b3c4d")
        unseen.observe(Report(state: "IDLE", jobName: "Benchy", gcodeFile: "native-benchy.gcode.3mf"))
        XCTAssertEqual(unseen.phase, .waiting)
        unseen.observe(Report(state: "FINISH", jobName: ours, gcodeFile: "native-benchy.gcode.3mf"))
        XCTAssertEqual(unseen.phase, .waiting, "moved, but the file is the last print's")
        unseen.observe(Report(state: "FAILED", jobName: ours, gcodeFile: file))
        XCTAssertEqual(unseen.phase, .stopped, "FAILED with this file: a stop")

        // Seen printing, then FINISH with another file: no claim, the run ended.
        var other = StudioFlowDynamicsRun(mode: .line, baseline: Report(state: "IDLE", jobName: ""), marker: "studio-calibration-1a2b3c4d")
        other.observe(Report(state: "RUNNING", jobName: "pa_line_calib_mode", gcodeFile: file))
        other.observe(Report(state: "FINISH", jobName: "pa_line_calib_mode", gcodeFile: "studio-calibration-99999999.gcode.3mf"))
        XCTAssertEqual(other.phase, .ended)

        // The send's file unknown: nothing is ever claimed.
        var unknown = StudioFlowDynamicsRun(mode: .line, baseline: Report(state: "IDLE", jobName: ""), marker: "")
        unknown.observe(Report(state: "RUNNING", jobName: "pa_line_calib_mode", gcodeFile: file))
        unknown.observe(Report(state: "FINISH", jobName: "pa_line_calib_mode", gcodeFile: file))
        XCTAssertEqual(unknown.phase, .ended)
        XCTAssertFalse(unknown.needsFullReport)

        // A full report (one message) of FINISH with this file settles a run
        // never seen moving; another file's, or another mode's, doesn't.
        var full = StudioFlowDynamicsRun(mode: .automatic, baseline: benchy, marker: "studio-calibration-1a2b3c4d")
        full.observeFullReport(Report(state: "FINISH", jobName: ours, gcodeFile: "native-benchy.gcode.3mf"))
        XCTAssertEqual(full.phase, .waiting)
        full.observeFullReport(Report(state: "FINISH", jobName: "pa_line_calib_mode", gcodeFile: file))
        XCTAssertEqual(full.phase, .waiting)
        full.observeFullReport(Report(state: "FINISH", jobName: ours, gcodeFile: file))
        XCTAssertEqual(full.phase, .finished)
        var legacyFull = StudioFlowDynamicsRun(mode: .automatic, legacy: true,
            baseline: Report(state: "FINISH", jobName: "", gcodeFile: "/usr/etc/print/auto_filament_cali_param.gcode"))
        legacyFull.observeFullReport(Report(state: "FINISH", jobName: "", gcodeFile: "/usr/etc/print/auto_filament_cali_param.gcode"))
        XCTAssertEqual(legacyFull.phase, .waiting, "the legacy test's fixed file proves nothing")
    }

    /// The run's new fields survive a relaunch; a record saved before they existed still reads.
    func testRunRecordReadsOldAndNewFields() throws {
        var run = StudioFlowDynamicsRun(mode: .automatic, baseline: .init(state: "FINISH", jobName: "Benchy"), marker: "studio-calibration-1")
        run.observe(.init(state: "IDLE", jobName: "Benchy"))
        let decoded = try JSONDecoder().decode(StudioFlowDynamicsRun.self, from: JSONEncoder().encode(run))
        XCTAssertEqual(decoded, run)
        XCTAssertTrue(decoded.stateMoved); XCTAssertEqual(decoded.marker, "studio-calibration-1")
        let old = try JSONDecoder().decode(StudioFlowDynamicsRun.self, from: Data(
            #"{"mode":"pa_line","legacy":false,"phase":"waiting","sawRunning":false,"baseline":{"state":"IDLE","jobName":""}}"#.utf8))
        XCTAssertEqual(old.mode, .line); XCTAssertFalse(old.stateMoved); XCTAssertNil(old.marker)
    }

    func testRunResumesFromTheReportAfterARelaunch() {
        typealias Report = StudioFlowDynamicsRun.Report
        let resumed = StudioFlowDynamicsRun.resumed(from: Report(state: "RUNNING", jobName: "auto_pa_line_calib_mode"))
        XCTAssertEqual(resumed?.mode, .automatic); XCTAssertEqual(resumed?.phase, .running)
        XCTAssertEqual(StudioFlowDynamicsRun.resumed(from: Report(state: "PAUSE", jobName: "pa_pattern_calib_mode"))?.mode, .pattern)
        XCTAssertNil(StudioFlowDynamicsRun.resumed(from: Report(state: "FINISH", jobName: "auto_pa_line_calib_mode")),
                     "a finished job seen only now is not resumed: no claim")
        XCTAssertNil(StudioFlowDynamicsRun.resumed(from: Report(state: "RUNNING", jobName: "Benchy")))
        XCTAssertTrue(StudioFlowDynamicsRun.resumed(from: Report(state: "RUNNING", jobName: "",
                                                                 gcodeFile: "auto_filament_cali_param.gcode"))?.legacy == true)
    }

    @MainActor
    func testRecordSurvivesARelaunchAndExpires() throws {
        let suite = "flow-dynamics-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StudioFlowDynamicsRecordStore(defaults: defaults, key: "run")
        var run = StudioFlowDynamicsRun(mode: .automatic)
        run.observe(.init(state: "RUNNING", jobName: "auto_pa_line_calib_mode"))
        let started = Date()
        store.save(.init(run: run, slots: [slot(0, 1, extruder: 0)], nozzles: [rightStd], plate: .texturedPEI, startedAt: started))
        // Relaunch: a new store reads it back, the report then shows FINISH.
        var loaded = try XCTUnwrap(StudioFlowDynamicsRecordStore(defaults: defaults, key: "run").load(now: started.addingTimeInterval(600)))
        XCTAssertTrue(loaded.run.sawRunning)
        loaded.run.observe(.init(state: "FINISH", jobName: "auto_pa_line_calib_mode"))
        XCTAssertEqual(loaded.run.phase, .finished, "seen running before the relaunch: the result is claimed")
        XCTAssertEqual(loaded.slots.map(\.id), ["0-1"])
        XCTAssertNil(store.load(now: started.addingTimeInterval(StudioFlowDynamicsRecord.lifetime + 1)), "a day later it is dropped")
        XCTAssertNil(store.load(now: started), "and stays gone")
    }

    func testFriendlyJobNames() {
        XCTAssertEqual(StudioFlowDynamicsMode.displayJobName("auto_pa_line_calib_mode"), "Flow dynamics calibration")
        XCTAssertEqual(StudioFlowDynamicsMode.displayJobName("pa_pattern_calib_mode"), "Flow dynamics calibration")
        XCTAssertEqual(StudioFlowDynamicsMode.displayJobName("temp_tower_calib_mode"), "Calibration print")
        XCTAssertEqual(StudioFlowDynamicsMode.displayJobName("Benchy"), "Benchy")
        XCTAssertTrue(StudioFlowDynamicsMode.isCalibrationJob("retration_tower_calib_mode"))
        XCTAssertFalse(StudioFlowDynamicsMode.isCalibrationJob("Benchy"))
        XCTAssertFalse(StudioFlowDynamicsMode.isCalibrationJob(nil))
    }

    // MARK: Simulated printer and the one print command

    #if targetEnvironment(simulator)
    /// A transport that hands every command to a simulated H2C (the
    /// "flow-dynamics" fixture) in this process. Synthetic only.
    private final class FixtureTransport: StudioLANTransport {
        let fixture: StudioFilamentUIFixture
        init(fixture: StudioFilamentUIFixture) { self.fixture = fixture }
        var verifiedCertificateChain: [Data]? { [Data("synthetic".utf8)] }
        func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
            event(.connecting); event(.authenticating); event(.subscribed)
            let fixture = fixture
            Task { @MainActor in fixture.attach(event, flowDynamics: true) }
        }
        func disconnect() { let fixture = fixture; Task { @MainActor in fixture.detach() } }
        func requestFullStatus() { let fixture = fixture; Task { @MainActor in fixture.publish() } }
        func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) {
            let fixture = fixture
            Task { @MainActor in completion(fixture.receive(json)) }
        }
    }

    /// What the engine answers for a plan (left nozzle first, request order
    /// within a nozzle), as the UI-test stand-in builds it.
    @MainActor
    private func engineFilaments(_ plan: StudioFlowDynamicsPlan) throws -> [StudioFlowDynamicsEngine.ProjectFilament] {
        let request = try XCTUnwrap(StudioFlowDynamicsEngine.request(for: plan, presets: plan.slots.map(\.filamentName), printer: "H2C"))
        return try XCTUnwrap(StudioFlowDynamicsEngine.projectFilaments(StudioFlowDynamicsUITestFixture.engineAnswer(request), plan: plan))
    }

    /// `report`: fields the simulated printer reports before the wizard opens
    /// (published, and seen in the snapshot, first).
    @MainActor
    private func connectedFlow(projectHasWork: Bool = false, seed: StudioFlowDynamicsRecord? = nil, report: [String: Any] = [:],
                               prepare: @escaping @MainActor (StudioFlowDynamicsPlan) async throws -> StudioFlowDynamicsPrepared)
        async throws -> (StudioFlowDynamicsFlow, FixtureTransport, StudioLANPrinter, UserDefaults, String) {
        StudioFlowDynamicsSimulator.reset(); StudioCalibrationSimulator.reset()
        let transport = FixtureTransport(fixture: StudioFilamentUIFixture())
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                                       makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        XCTAssertTrue(device.connect(name: "Fixture", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "fixture", remember: false))
        let deadline = Date().addingTimeInterval(10)
        while !(device.canSendLocalPrinterCommands && device.snapshot != nil) && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        await settleDeviceIdentityFixture(device)
        XCTAssertTrue(device.canSendLocalPrinterCommands)
        if !report.isEmpty {
            transport.fixture.report.merge(report) { $1 }
            transport.fixture.publish()
            let state = (report["gcode_state"] as? String)?.uppercased()
            let shown = Date().addingTimeInterval(5)
            while state != nil && device.snapshot?.state?.uppercased() != state && Date() < shown { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(device.snapshot?.state?.uppercased(), state ?? device.snapshot?.state?.uppercased())
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flow-ledger-\(UUID().uuidString)")
        let printer = StudioLANPrinter(storageRoot: folder, testUpload: { _, _, _ in
            let name = "studio-calibration-\(UUID().uuidString.prefix(8)).gcode.3mf"
            StudioStorageMemoryBrowser.shared.replace(try PrinterStoragePath(relativePath: name),
                                                      data: Data("synthetic".utf8), modified: Date())
            return name
        })
        let suite = "flow-dynamics-flow-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = StudioFlowDynamicsRecordStore(defaults: defaults, key: "run")
        if let seed { store.save(seed) }
        let flow = StudioFlowDynamicsFlow(device: device, host: .init(prepare: prepare, lanPrinter: printer,
                                                                      projectHasWork: { projectHasWork }),
                                          store: store)
        return (flow, transport, printer, defaults, suite)
    }

    @MainActor
    private func projectFiles(_ transport: FixtureTransport) -> [[String: Any]] {
        transport.fixture.sent.filter { $0["command"] as? String == "project_file" }
    }

    /// Start slices first (no printer contact), then asks. Cancel sends
    /// nothing; Start sends exactly one project_file, never a second.
    @MainActor
    func testCancelSendsNothingAndConfirmSendsExactlyOneProjectFile() async throws {
        let package = try makePackage()
        var prepares = 0
        let (flow, transport, printer, defaults, suite) = try await connectedFlow { plan in
            prepares += 1
            return StudioFlowDynamicsPrepared(package: package, minutes: 14, filaments: try self.engineFilaments(plan))
        }
        defer { defaults.removePersistentDomain(forName: suite); StudioFlowDynamicsSimulator.reset() }
        XCTAssertEqual(flow.methods, [.automatic, .byEye])
        XCTAssertEqual(flow.page, .method)
        flow.method = .automatic
        flow.next()
        XCTAssertEqual(flow.page, .filaments)
        let slots = flow.slots
        flow.toggle(try XCTUnwrap(slots.first { $0.id == "0-1" }))
        flow.toggle(try XCTUnwrap(slots.first { $0.id == "128-0" }))
        XCTAssertNil(flow.filamentsProblem)
        flow.next()
        XCTAssertEqual(flow.page, .ready)
        let sentBefore = transport.fixture.sent.count

        flow.tapStart()
        let ready = Date().addingTimeInterval(5)
        while flow.confirming == nil && Date() < ready { try await Task.sleep(for: .milliseconds(20)) }
        let plan = try XCTUnwrap(flow.confirming, "the confirmation follows the local slice")
        XCTAssertEqual(prepares, 1)
        XCTAssertEqual(flow.preparedMinutes, 14)
        XCTAssertEqual(transport.fixture.sent.count, sentBefore, "slicing sends nothing to the printer")

        // Cancel: the alert goes, nothing is sent.
        flow.confirming = nil
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(projectFiles(transport).isEmpty, "cancel sends nothing")
        XCTAssertEqual(printer.jobs.count, 0)

        // Start again: the same slice is reused, the confirmation asks again.
        flow.tapStart()
        XCTAssertEqual(flow.confirming, plan); XCTAssertEqual(prepares, 1)
        flow.confirmStart(plan)
        let sent = Date().addingTimeInterval(10)
        while flow.page != .running && Date() < sent { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(flow.page, .running, "notice: \(flow.notice?.text ?? "none"); jobs: \(printer.jobs.map { "\($0.state) \($0.reason ?? "")" })")
        XCTAssertEqual(projectFiles(transport).count, 1, "exactly one project_file")
        let command = try XCTUnwrap(projectFiles(transport).first)
        XCTAssertEqual(command["subtask_name"] as? String, "auto_pa_line_calib_mode")
        XCTAssertEqual(command["bed_type"] as? String, "pte")
        // Tapped A2 (right) first, then HT-A (left): the project's filament 1 is HT-A.
        XCTAssertEqual(command["ams_mapping"] as? [Int], [128, 1], "the engine's filament order, not the tap order")
        XCTAssertEqual(command["nozzle_mapping"] as? [Int], [1, 0])
        XCTAssertEqual(printer.jobs.count, 1)

        // A second tap cannot send it again: the run owns the page now.
        flow.confirmStart(plan)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(projectFiles(transport).count, 1, "never a second project_file")

        // The simulated printer runs it to FINISH; the results are read once.
        StudioFlowDynamicsSimulator.stepDelay = .milliseconds(150)
        defer { StudioFlowDynamicsSimulator.stepDelay = .milliseconds(1200) }
        let finished = Date().addingTimeInterval(20)
        while flow.page != .results && Date() < finished {
            flow.reportChanged(flow.device.snapshot)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(flow.page, .results)
        let read = Date().addingTimeInterval(5)
        while flow.rows.isEmpty && Date() < read { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(flow.rows.count, 2)
        XCTAssertEqual(flow.rows.map(\.usable), [true, false], "one measured, one failed")
        XCTAssertEqual(flow.rows.map { $0.slot?.id }, ["128-0", "0-1"], "results follow the print's filament order")
        XCTAssertEqual(flow.rows.map(\.name), ["PETG HF · HT-A · Left", "PLA Matte · A2 · Right"])
        XCTAssertEqual(transport.fixture.sent.filter { $0["command"] as? String == "extrusion_cali_get_result" }.count, 1, "read once at FINISH")

        // Save: one extrusion_cali_set, read back, the slot takes the new result.
        flow.saveAutomatic()
        let saved = Date().addingTimeInterval(8)
        while flow.page != .done && Date() < saved { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(flow.page, .done)
        let sets = transport.fixture.sent.filter { $0["command"] as? String == "extrusion_cali_set" }
        XCTAssertEqual(sets.count, 1)
        XCTAssertEqual((sets.first?["filaments"] as? [[String: Any]])?.count, 1, "only the measured row is saved")
        XCTAssertEqual(flow.saved.count, 1)
        let current = try XCTUnwrap(flow.saved.first)
        XCTAssertNotNil(current.caliIndex)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(flow.current(current).uses, "the report's tray shows the new cali_idx")
    }

    @MainActor
    func testStopIsConfirmedAndEndsAsStopped() async throws {
        let package = try makePackage()
        let (flow, transport, _, defaults, suite) = try await connectedFlow { plan in
            StudioFlowDynamicsPrepared(package: package, minutes: 9, filaments: try self.engineFilaments(plan))
        }
        defer { defaults.removePersistentDomain(forName: suite); StudioFlowDynamicsSimulator.reset() }
        flow.method = .byEye; flow.next()
        flow.toggle(try XCTUnwrap(flow.slots.first { $0.id == "0-0" }))
        flow.next(); flow.tapStart()
        let ready = Date().addingTimeInterval(5)
        while flow.confirming == nil && Date() < ready { try await Task.sleep(for: .milliseconds(20)) }
        flow.confirmStart(try XCTUnwrap(flow.confirming))
        let running = Date().addingTimeInterval(10)
        while flow.run?.phase != .running && Date() < running {
            flow.reportChanged(flow.device.snapshot); try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(flow.run?.phase, .running)
        XCTAssertEqual(projectFiles(transport).first?["subtask_name"] as? String, "pa_line_calib_mode")
        XCTAssertFalse(transport.fixture.sent.contains { $0["command"] as? String == "stop" }, "nothing stops without the confirmation")
        flow.confirmingStop = true
        flow.confirmStop()
        let stopped = Date().addingTimeInterval(8)
        while flow.run?.phase != .stopped && Date() < stopped {
            flow.reportChanged(flow.device.snapshot); try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(flow.run?.phase, .stopped)
        XCTAssertEqual(transport.fixture.sent.filter { $0["command"] as? String == "stop" }.count, 1, "stop sent once")
    }

    /// With objects in the open project, Start asks the Calibration menu's
    /// question before the engine is called; Cancel calls nothing.
    @MainActor
    func testReplacingTheProjectIsAskedBeforeTheEngineAndCancelChangesNothing() async throws {
        let package = try makePackage()
        var prepared: [StudioFlowDynamicsPlan] = []
        let (flow, transport, printer, defaults, suite) = try await connectedFlow(projectHasWork: true) { plan in
            prepared.append(plan)
            return StudioFlowDynamicsPrepared(package: package, minutes: 14, filaments: try self.engineFilaments(plan))
        }
        defer { defaults.removePersistentDomain(forName: suite); StudioFlowDynamicsSimulator.reset() }
        flow.method = .automatic; flow.next()
        flow.toggle(try XCTUnwrap(flow.slots.first { $0.id == "0-1" }))
        flow.next()
        XCTAssertEqual(flow.page, .ready)
        let sentBefore = transport.fixture.sent.count

        flow.tapStart()
        let plan = try XCTUnwrap(flow.replacing, "Replace the current project? comes first")
        XCTAssertNil(flow.confirming)
        XCTAssertFalse(flow.preparing)
        // Cancel (the alert clears its binding): the engine is never called.
        flow.replacing = nil
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(prepared.isEmpty, "Cancel leaves the project as it is")
        XCTAssertNil(flow.confirming)
        XCTAssertEqual(flow.page, .ready)
        XCTAssertEqual(transport.fixture.sent.count, sentBefore, "nothing reaches the printer")

        // Asked again next time; Replace builds the test, then the start question follows.
        flow.tapStart()
        XCTAssertEqual(flow.replacing, plan)
        flow.confirmReplace(plan)
        XCTAssertNil(flow.replacing)
        let ready = Date().addingTimeInterval(5)
        while flow.confirming == nil && Date() < ready { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(flow.confirming, plan)
        XCTAssertEqual(prepared, [plan])

        // The open project is now this wizard's test: another choice doesn't ask again.
        flow.confirming = nil
        XCTAssertTrue(flow.back())
        flow.toggle(try XCTUnwrap(flow.slots.first { $0.id == "128-0" }))
        flow.next(); flow.tapStart()
        XCTAssertNil(flow.replacing)
        let again = Date().addingTimeInterval(5)
        while flow.confirming == nil && Date() < again { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(prepared.count, 2)
        XCTAssertTrue(projectFiles(transport).isEmpty, "nothing was started")
        XCTAssertEqual(printer.jobs.count, 0)
    }

    /// The results page opened again (Back, Close or a relaunch) offers Check
    /// again while reads are left, then Done and Try again.
    @MainActor
    func testReopenedResultsCanReadAgain() async throws {
        var run = StudioFlowDynamicsRun(mode: .automatic, baseline: .init(state: "IDLE", jobName: ""))
        run.observe(.init(state: "FINISH", jobName: "auto_pa_line_calib_mode", gcodeFile: "studio-cal.gcode.3mf"))
        XCTAssertEqual(run.phase, .finished)
        var seed = StudioFlowDynamicsRecord(run: run, slots: [], nozzles: [rightStd], plate: .texturedPEI, startedAt: Date())
        seed.resultReads = 1
        let package = try makePackage()
        let (flow, transport, _, defaults, suite) = try await connectedFlow(seed: seed) { _ in
            StudioFlowDynamicsPrepared(package: package, minutes: 1, filaments: [])
        }
        defer { defaults.removePersistentDomain(forName: suite); StudioFlowDynamicsSimulator.reset() }
        func reads() -> Int { transport.fixture.sent.filter { $0["command"] as? String == "extrusion_cali_get_result" }.count }
        XCTAssertEqual(flow.page, .results)
        XCTAssertTrue(flow.rows.isEmpty)
        XCTAssertTrue(flow.canCheckAgain, "Check again is offered on the reopened page")
        XCTAssertFalse(flow.resultsExhausted)
        XCTAssertEqual(reads(), 0, "reopening alone sends no read")
        // The simulated printer has nothing (it never ran this test): each read comes back empty.
        await flow.readResults()
        XCTAssertEqual(reads(), 1)
        XCTAssertTrue(flow.canCheckAgain)
        await flow.readResults()
        XCTAssertEqual(reads(), 2)
        XCTAssertEqual(flow.resultReadsLeft, 0)
        XCTAssertFalse(flow.canCheckAgain)
        XCTAssertTrue(flow.resultsExhausted, "no reads left: Done and Try again")
        await flow.readResults()
        XCTAssertEqual(reads(), 2, "capped")
    }

    /// Review N1 after a relaunch: the saved run's printer showed FINISH (the
    /// last print) before the start, and shows FINISH with this send's file
    /// now. The state change was missed, so only a full report received after
    /// the wizard came back can settle it: a delta leaves it on Stop waiting.
    /// PREPARE afterwards puts the page back on Running, with Stop.
    /// A calibration print takes minutes: a full report in the run's first minute is more likely the
    /// printer's last job than this run's end, so it never settles the run (review R1, 14 Nov 2026).
    @MainActor
    func testAFullReportInTheRunsFirstMinuteDoesNotEndIt() async throws {
        let file = "studio-calibration-1a2b3c4d.gcode.3mf"
        let benchy = StudioFlowDynamicsRun.Report(state: "FINISH", jobName: "Benchy", gcodeFile: "native-benchy.gcode.3mf")
        let seed = StudioFlowDynamicsRecord(run: StudioFlowDynamicsRun(mode: .automatic, baseline: benchy,
                                                                       marker: StudioFlowDynamicsRun.marker(uploadedFile: file)),
                                            slots: [slot(0, 1, extruder: 0)], nozzles: [rightStd], plate: .texturedPEI, startedAt: Date())
        let package = try makePackage()
        let (flow, _, _, defaults, suite) = try await connectedFlow(seed: seed, report: [
            "msg": 1, "gcode_state": "FINISH", "subtask_name": "auto_pa_line_calib_mode", "gcode_file": file, "print_type": "local"
        ]) { _ in StudioFlowDynamicsPrepared(package: package, minutes: 1, filaments: []) }
        defer { defaults.removePersistentDomain(forName: suite); StudioFlowDynamicsSimulator.reset() }
        let serial = try XCTUnwrap(flow.device.endpoint?.serial)
        let hash = SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02x", $0) }.joined()
        let fields: [StudioPrinterJobReport.Field: String] = [.state: "FINISH", .jobName: "auto_pa_line_calib_mode", .gcodeFile: file]
        let report = StudioPrinterJobReport(messageKind: .full, presentFields: Set(fields.keys), values: fields)
        flow.jobObserved(.init(transportSessionID: flow.device.activitySessionID, printerSerialSHA256: hash,
                               receipt: .init(receivedAt: Date(), receivedUptime: ProcessInfo.processInfo.systemUptime + 1), report: report))
        XCTAssertEqual(flow.run?.phase, .waiting, "a full report in the first minute does not end the run")
    }

    @MainActor
    func testARelaunchedRunEndsOnlyOnAFullReport() async throws {
        let file = "studio-calibration-5e6f7a8b.gcode.3mf"
        let benchy = StudioFlowDynamicsRun.Report(state: "FINISH", jobName: "Benchy", gcodeFile: "native-benchy.gcode.3mf")
        let seed = StudioFlowDynamicsRecord(run: StudioFlowDynamicsRun(mode: .automatic, baseline: benchy,
                                                                       marker: StudioFlowDynamicsRun.marker(uploadedFile: file)),
                                            slots: [slot(0, 1, extruder: 0)], nozzles: [rightStd], plate: .texturedPEI,
                                            startedAt: Date().addingTimeInterval(-120))
        let package = try makePackage()
        // The printer's report: FINISH, this calibration's job and file, sent as a delta (msg 1) from now on.
        let (flow, transport, _, defaults, suite) = try await connectedFlow(seed: seed, report: [
            "msg": 1, "gcode_state": "FINISH", "subtask_name": "auto_pa_line_calib_mode", "gcode_file": file, "print_type": "local"
        ]) { _ in StudioFlowDynamicsPrepared(package: package, minutes: 1, filaments: []) }
        defer { defaults.removePersistentDomain(forName: suite); StudioFlowDynamicsSimulator.reset() }
        XCTAssertEqual(flow.device.snapshot?.gcodeFile, file)
        XCTAssertEqual(flow.page, .running)
        XCTAssertEqual(flow.run?.phase, .waiting, "the merged report alone proves nothing")

        // Delta reports (also the answer to the wizard's request for a full one): still waiting.
        for _ in 0..<3 {
            transport.fixture.publish()
            try await Task.sleep(for: .milliseconds(150))
            flow.reportChanged(flow.device.snapshot)
        }
        XCTAssertEqual(flow.run?.phase, .waiting, "a delta report never settles it")
        XCTAssertEqual(flow.page, .running, "the page stays on Stop waiting")

        // A full report from before the wizard came back, or from another connection, doesn't count either.
        let serial = try XCTUnwrap(flow.device.endpoint?.serial)
        let hash = SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02x", $0) }.joined()
        let fields: [StudioPrinterJobReport.Field: String] = [.state: "FINISH", .jobName: "auto_pa_line_calib_mode", .gcodeFile: file]
        let report = StudioPrinterJobReport(messageKind: .full, presentFields: Set(fields.keys), values: fields)
        let now = ProcessInfo.processInfo.systemUptime
        func observation(session: UUID, printer: String? = nil, uptime: TimeInterval) -> StudioDeviceStore.JobObservation {
            .init(transportSessionID: session, printerSerialSHA256: printer ?? hash, receipt: .init(receivedAt: Date(), receivedUptime: uptime),
                  report: report)
        }
        flow.jobObserved(observation(session: flow.device.activitySessionID, uptime: now - 60))
        XCTAssertEqual(flow.run?.phase, .waiting, "received before the wizard came back")
        flow.jobObserved(observation(session: UUID(), uptime: now + 1))
        XCTAssertEqual(flow.run?.phase, .waiting, "another connection's report")
        flow.jobObserved(observation(session: flow.device.activitySessionID, printer: String(repeating: "0", count: 64), uptime: now + 1))
        XCTAssertEqual(flow.run?.phase, .waiting, "another printer's report")

        // A full report from the printer now: FINISH with this send's file in one message.
        transport.fixture.report["msg"] = 0
        transport.fixture.publish()
        let finished = Date().addingTimeInterval(5)
        while flow.run?.phase != .finished && Date() < finished { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(flow.run?.phase, .finished)
        XCTAssertEqual(flow.page, .results)
        let read = Date().addingTimeInterval(5)
        while (flow.reading || flow.record?.resultReads == 0) && Date() < read { try await Task.sleep(for: .milliseconds(20)) }

        // The printer then prepares this file again: the page follows it, with Stop, and its reads start over.
        transport.fixture.report["gcode_state"] = "PREPARE"
        transport.fixture.publish()
        let preparing = Date().addingTimeInterval(5)
        while flow.run?.phase != .preparing && Date() < preparing {
            flow.reportChanged(flow.device.snapshot); try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(flow.run?.phase, .preparing)
        XCTAssertEqual(flow.page, .running, "Running, where Stop is")
        XCTAssertTrue(flow.rows.isEmpty)
        XCTAssertEqual(flow.resultReadsLeft, StudioFlowDynamicsRecord.maximumResultReads)
    }

    /// Review N2: the print's nozzle_mapping is the hotend the engine planned
    /// (nozzle_pos). With no hotend chosen it must be the slot's own nozzle;
    /// an answer that says otherwise is refused with a plain line, and nothing is sent.
    @MainActor
    func testTheEnginesHotendsMustBeEachSlotsOwnNozzle() async throws {
        let package = try makePackage()
        let plan = StudioFlowDynamicsPlan(mode: .automatic, slots: [slot(0, 1, extruder: 0), slot(128, 0, extruder: 1)],
                                          nozzles: [rightStd, leftStd], plate: .texturedPEI, rack: true)
        func entry(_ filament: Int, _ request: Int, _ extruder: Int, _ hotend: Any?) -> [String: Any] {
            var fields: [String: Any] = ["filament": filament, "request_index": request, "extruder": extruder]
            if let hotend { fields["nozzle_pos"] = hotend }
            return fields
        }
        // Left nozzle (physical 1) first: HT-A, then A2 on the right (physical 0).
        let good: [String: Any] = ["filaments": [entry(1, 0, 0, 1), entry(2, 1, 1, 0)]]
        let filaments = try StudioFlowDynamicsEngine.checkedFilaments(good, plan: plan)
        XCTAssertEqual(filaments.map(\.nozzlePosition), [1, 0])
        let prepared = try StudioFlowDynamicsPrepared(package: package, minutes: 14, calibration: good, plan: plan)
        let request = try XCTUnwrap(plan.lanRequest(prepared))
        XCTAssertEqual(request.nozzleMapping, [1, 0], "from nozzle_pos, in the project's filament order")
        XCTAssertEqual(request.amsMapping, [128, 1])

        let swapped: [String: Any] = ["filaments": [entry(1, 0, 0, 0), entry(2, 1, 1, 0)]]
        XCTAssertNotNil(StudioFlowDynamicsEngine.projectFilaments(swapped, plan: plan), "the list itself is complete")
        XCTAssertThrowsError(try StudioFlowDynamicsPrepared(package: package, minutes: 14, calibration: swapped, plan: plan)) { error in
            XCTAssertEqual((error as? LocalizedError)?.errorDescription,
                           "The test was set up for another hotend than the one HT-A feeds. Nothing was sent.")
        }
        let rackHotend: [String: Any] = ["filaments": [entry(1, 0, 0, 1), entry(2, 1, 1, 0x12)]]
        XCTAssertThrowsError(try StudioFlowDynamicsEngine.checkedFilaments(rackHotend, plan: plan), "a rack hotend nobody chose")
        let malformed: [String: Any] = ["filaments": [entry(1, 0, 0, "1"), entry(2, 1, 1, 0)]]
        XCTAssertNil(StudioFlowDynamicsEngine.projectFilaments(malformed, plan: plan), "nozzle_pos not a number")
        // Even built by hand, a disagreeing answer makes no print request.
        let wrong = StudioFlowDynamicsPrepared(package: package, minutes: 14, filaments: [
            .init(requestIndex: 0, extruder: 0, preset: nil, nozzlePosition: 0), .init(requestIndex: 1, extruder: 1, preset: nil, nozzlePosition: 0)])
        XCTAssertNil(plan.lanRequest(wrong))
        // By eye: calibration.nozzle_pos beside calibration.extruder.
        let byEye = StudioFlowDynamicsPlan(mode: .line, slots: [slot(0, 0, extruder: 0)], nozzles: [rightStd], plate: .cool,
                                           range: .directDrive, rack: true)
        let eye = try StudioFlowDynamicsEngine.checkedFilaments(["mode": "pa_line", "extruder": 1, "nozzle_pos": 0], plan: byEye)
        XCTAssertEqual(eye.map(\.nozzlePosition), [0])
        XCTAssertThrowsError(try StudioFlowDynamicsEngine.checkedFilaments(["mode": "pa_line", "extruder": 1, "nozzle_pos": 1], plan: byEye))

        // In the wizard: the refusal is the bar's line, and nothing reaches the printer.
        let (flow, transport, printer, defaults, suite) = try await connectedFlow { plan in
            let request = try XCTUnwrap(StudioFlowDynamicsEngine.request(for: plan, presets: plan.slots.map(\.filamentName), printer: "H2C"))
            var answer = StudioFlowDynamicsUITestFixture.engineAnswer(request)
            answer["filaments"] = (answer["filaments"] as? [[String: Any]])?.map { var row = $0; row["nozzle_pos"] = 0x10; return row }
            return try StudioFlowDynamicsPrepared(package: package, minutes: 14, calibration: answer, plan: plan)
        }
        defer { defaults.removePersistentDomain(forName: suite); StudioFlowDynamicsSimulator.reset() }
        flow.method = .automatic; flow.next()
        flow.toggle(try XCTUnwrap(flow.slots.first { $0.id == "0-1" }))
        flow.next()
        let sentBefore = transport.fixture.sent.count
        flow.tapStart()
        let refused = Date().addingTimeInterval(5)
        while flow.notice == nil && Date() < refused { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(flow.notice?.text, "The test was set up for another hotend than the one A2 feeds. Nothing was sent.")
        XCTAssertEqual(flow.notice?.failure, true)
        XCTAssertNil(flow.confirming, "no start question")
        XCTAssertEqual(transport.fixture.sent.count, sentBefore, "nothing reaches the printer")
        XCTAssertEqual(printer.jobs.count, 0)
    }

    /// Review N3: the engine replaced the project, then a later step failed.
    /// The open project is the wizard's own test now, so the next Start
    /// doesn't ask to replace it again; a failure before the engine replaced
    /// anything still asks.
    @MainActor
    func testAFailureAfterTheProjectWasReplacedDoesNotAskAgain() async throws {
        let package = try makePackage()
        var outcomes: [StudioFlowDynamicsError?] = [.message("Polyform Slicer has no filament profile for PLA Matte in A2."),
                                                     .replaced("The calibration test couldn't be sliced."), nil]
        var calls = 0
        let (flow, transport, printer, defaults, suite) = try await connectedFlow(projectHasWork: true) { plan in
            calls += 1
            if let failure = outcomes.removeFirst() { throw failure }
            return StudioFlowDynamicsPrepared(package: package, minutes: 14, filaments: try self.engineFilaments(plan))
        }
        defer { defaults.removePersistentDomain(forName: suite); StudioFlowDynamicsSimulator.reset() }
        flow.method = .automatic; flow.next()
        flow.toggle(try XCTUnwrap(flow.slots.first { $0.id == "0-1" }))
        flow.next()
        func settle() async throws {
            let done = Date().addingTimeInterval(5)
            while flow.preparing && Date() < done { try await Task.sleep(for: .milliseconds(20)) }
        }

        // Refused before the engine replaced anything: the project is the owner's still, so it asks again.
        flow.tapStart()
        flow.confirmReplace(try XCTUnwrap(flow.replacing))
        try await settle()
        XCTAssertEqual(flow.notice?.text, "Polyform Slicer has no filament profile for PLA Matte in A2.")
        flow.tapStart()
        let plan = try XCTUnwrap(flow.replacing, "asked again")

        // Replaced, then slicing failed: the next Start goes straight to the engine.
        flow.confirmReplace(plan)
        try await settle()
        XCTAssertEqual(flow.notice?.text, "The calibration test couldn't be sliced.")
        XCTAssertEqual(calls, 2)
        flow.tapStart()
        XCTAssertNil(flow.replacing, "the open project is the wizard's test now")
        let ready = Date().addingTimeInterval(5)
        while flow.confirming == nil && Date() < ready { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(flow.confirming, plan)
        XCTAssertEqual(calls, 3)
        XCTAssertTrue(projectFiles(transport).isEmpty, "nothing was started")
        XCTAssertEqual(printer.jobs.count, 0)
    }

    /// Two results with the same name in one save: refused with a plain line, nothing sent.
    @MainActor
    func testTwoResultsWithOneNameAreNotSaved() async throws {
        var run = StudioFlowDynamicsRun(mode: .automatic, baseline: .init(state: "IDLE", jobName: ""))
        run.observe(.init(state: "FINISH", jobName: "auto_pa_line_calib_mode", gcodeFile: "studio-cal.gcode.3mf"))
        let white = slot(0, 0, extruder: 0), black = slot(0, 1, extruder: 0, filament: "GFA00")
        var seed = StudioFlowDynamicsRecord(run: run, slots: [white, black], nozzles: [rightStd], plate: .texturedPEI, startedAt: Date())
        seed.resultReads = StudioFlowDynamicsRecord.maximumResultReads
        let package = try makePackage()
        let (flow, transport, _, defaults, suite) = try await connectedFlow(seed: seed) { _ in
            StudioFlowDynamicsPrepared(package: package, minutes: 1, filaments: [])
        }
        defer { defaults.removePersistentDomain(forName: suite); StudioFlowDynamicsSimulator.reset() }
        func record(_ slot: StudioFlowDynamicsSlot) -> StudioCalibrationRecord {
            var record = StudioCalibrationRecord()
            record.extruderID = 0; record.trayID = slot.trayIndex; record.amsID = slot.amsID; record.slotID = slot.slotID
            record.filamentID = slot.filamentID; record.flowLetter = "S"; record.diameter = 0.4; record.k = 0.02; record.confidence = 0
            return record
        }
        flow.rows = [.init(record: record(white), slot: white, label: white.label, name: "PLA Basic", kText: "0.020"),
                     .init(record: record(black), slot: black, label: black.label, name: "PLA Basic", kText: "0.021")]
        let before = transport.fixture.sent.count
        flow.saveAutomatic()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(flow.notice?.text, "'PLA Basic' is used twice. Give each result its own name.")
        XCTAssertEqual(transport.fixture.sent.count, before, "nothing is read or saved")
        XCTAssertEqual(flow.page, .results)
    }

    /// A by-eye test started on the printer (no slot known): Save explains why it can't, and sends nothing.
    @MainActor
    func testByEyeRunStartedElsewhereSaysWhyItCantSave() async throws {
        var run = StudioFlowDynamicsRun(mode: .line, baseline: .init(state: "IDLE", jobName: ""))
        run.observe(.init(state: "FINISH", jobName: "pa_line_calib_mode"))
        let seed = StudioFlowDynamicsRecord(run: run, slots: [], nozzles: [], plate: .texturedPEI, startedAt: Date())
        let package = try makePackage()
        let (flow, transport, _, defaults, suite) = try await connectedFlow(seed: seed) { _ in
            StudioFlowDynamicsPrepared(package: package, minutes: 1, filaments: [])
        }
        defer { defaults.removePersistentDomain(forName: suite); StudioFlowDynamicsSimulator.reset() }
        XCTAssertEqual(flow.page, .manual)
        let problem = try XCTUnwrap(flow.manualSaveProblem)
        XCTAssertEqual(problem, "This test wasn't started in Polyform Slicer, so Polyform Slicer can't tell which filament it used. Save the value on the printer.")
        flow.manualKText = "0.025"
        let before = transport.fixture.sent.count
        flow.saveManual()
        XCTAssertEqual(flow.notice?.text, problem)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(transport.fixture.sent.count, before, "nothing is sent")
    }

    /// The UI-test engine stand-in numbers filaments the way the engine does,
    /// which is not the order they were tapped.
    @MainActor
    func testUITestEngineStandInNumbersLeftNozzleFirst() throws {
        let plan = StudioFlowDynamicsPlan(mode: .automatic, slots: [slot(0, 1, extruder: 0), slot(128, 0, extruder: 1)],
                                          nozzles: [rightStd, leftStd], plate: .texturedPEI, rack: true)
        let request = try XCTUnwrap(StudioFlowDynamicsEngine.request(for: plan, presets: ["A", "B"], printer: "H2C"))
        let answer = StudioFlowDynamicsUITestFixture.engineAnswer(request)
        let filaments = try XCTUnwrap(StudioFlowDynamicsEngine.projectFilaments(answer, plan: plan))
        XCTAssertEqual(filaments.map { plan.slots[$0.requestIndex].id }, ["128-0", "0-1"], "tapped 0-1 first")
        XCTAssertEqual(answer["display_title"] as? String, "Flow dynamics calibration")
    }
    #endif
}
