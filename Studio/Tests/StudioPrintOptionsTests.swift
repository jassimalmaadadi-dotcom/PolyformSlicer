import XCTest
@testable import Studio

/// Print Options (spec 06): the exact command JSON Bambu Studio sends, how
/// each option's value and support are read from the report, and which rows
/// an H2C shows. No printer, no network.
final class StudioPrintOptionsTests: XCTestCase {
    private typealias Command = StudioPrintOptionsCommand

    // MARK: Helpers

    /// A full push_status through the app's reducer, as the store receives it.
    private func snapshot(_ fields: [String: Any], model: String? = "O1C2", state: String = "IDLE") throws -> StudioPrinterSnapshot {
        var report: [String: Any] = ["command": "push_status", "msg": 0, "gcode_state": state]
        if let model { report["printer_type"] = model }
        report.merge(fields) { _, new in new }
        var reducer = StudioPrinterTelemetryReducer()
        return try XCTUnwrap(try reducer.consume(JSONSerialization.data(withJSONObject: ["print": report])))
    }

    private func options(_ fields: [String: Any], model: String? = "O1C2", state: String = "IDLE") throws -> StudioPrintOptionsReport {
        try snapshot(fields, model: model, state: state).printOptions
    }

    /// A hex flag string with the given (bit offset, value) fields set.
    private func hex(_ fields: [(Int, UInt64)]) -> String {
        String(fields.reduce(UInt64(0)) { $0 | ($1.1 << UInt64($1.0)) }, radix: 16)
    }

    /// The published JSON with Studio's sorted keys and a fixed sequence ID.
    private func json(_ request: Command.Request?, sequence: String = "20017") throws -> String {
        let request = try XCTUnwrap(request)
        var fields = request.fields
        fields["sequence_id"] = sequence
        let data = try JSONSerialization.data(withJSONObject: [request.envelope: fields],
                                              options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private typealias Entry = StudioPrintOptionsReport.Entry

    // MARK: Commands

    func testXcamControlMatchesBambuStudio() throws {
        XCTAssertEqual(try json(Command.request(.spaghetti, value: 1, sensitivity: .medium)),
            #"{"xcam":{"command":"xcam_control_set","control":true,"enable":true,"halt_print_sensitivity":"medium","module_name":"spaghetti_detector","print_halt":true,"sequence_id":"20017"}}"#)
        XCTAssertEqual(try json(Command.request(.pileup, value: 0, sensitivity: .high)),
            #"{"xcam":{"command":"xcam_control_set","control":false,"enable":false,"halt_print_sensitivity":"high","module_name":"pileup_detector","print_halt":true,"sequence_id":"20017"}}"#,
            "print_halt is always true, also when turning a detector off")
        XCTAssertEqual(try json(Command.request(.clump, value: 1, sensitivity: .low)),
            #"{"xcam":{"command":"xcam_control_set","control":true,"enable":true,"halt_print_sensitivity":"low","module_name":"clump_detector","print_halt":true,"sequence_id":"20017"}}"#)
        XCTAssertEqual(try json(Command.request(.airPrint, value: 1, sensitivity: .high)),
            #"{"xcam":{"command":"xcam_control_set","control":true,"enable":true,"halt_print_sensitivity":"high","module_name":"airprint_detector","print_halt":true,"sequence_id":"20017"}}"#)
        XCTAssertEqual(try json(Command.request(.aiMonitoring, value: 1, sensitivity: .medium)),
            #"{"xcam":{"command":"xcam_control_set","control":true,"enable":true,"halt_print_sensitivity":"medium","module_name":"printing_monitor","print_halt":true,"sequence_id":"20017"}}"#)
        // Checks without a sensitivity send none.
        XCTAssertEqual(try json(Command.request(.foreignObject, value: 0)),
            #"{"xcam":{"command":"xcam_control_set","control":false,"enable":false,"module_name":"fod_check","print_halt":true,"sequence_id":"20017"}}"#)
        XCTAssertEqual(try json(Command.request(.displacement, value: 1)),
            #"{"xcam":{"command":"xcam_control_set","control":true,"enable":true,"module_name":"model_movement_check","print_halt":true,"sequence_id":"20017"}}"#)
        XCTAssertEqual(try json(Command.request(.plateType, value: 1)),
            #"{"xcam":{"command":"xcam_control_set","control":true,"enable":true,"module_name":"buildplate_marker_detector","print_halt":true,"sequence_id":"20017"}}"#)
        XCTAssertEqual(try json(Command.request(.plateMarker, value: 0)),
            #"{"xcam":{"command":"xcam_control_set","control":false,"enable":false,"module_name":"buildplate_marker_detector","print_halt":true,"sequence_id":"20017"}}"#,
            "the marker and type rows are the same printer setting")
        XCTAssertEqual(try json(Command.request(.plateAlign, value: 1)),
            #"{"xcam":{"command":"xcam_control_set","control":true,"enable":true,"module_name":"plate_offset_switch","print_halt":true,"sequence_id":"20017"}}"#)
        XCTAssertEqual(try json(Command.request(.firstLayer, value: 1)),
            #"{"xcam":{"command":"xcam_control_set","control":true,"enable":true,"module_name":"first_layer_inspector","print_halt":true,"sequence_id":"20017"}}"#)
    }

    func testPrintOptionFieldsMatchBambuStudio() throws {
        XCTAssertEqual(try json(Command.request(.autoRecovery, value: 1), sequence: "20019"),
            #"{"print":{"auto_recovery":true,"command":"print_option","option":1,"sequence_id":"20019"}}"#)
        XCTAssertEqual(try json(Command.request(.autoRecovery, value: 0), sequence: "20019"),
            #"{"print":{"auto_recovery":false,"command":"print_option","option":0,"sequence_id":"20019"}}"#)
        XCTAssertEqual(try json(Command.request(.purifyAir, value: 0), sequence: "20018"),
            #"{"print":{"air_purification":0,"command":"print_option","sequence_id":"20018"}}"#)
        XCTAssertEqual(try json(Command.request(.purifyAir, value: 1), sequence: "20018"),
            #"{"print":{"air_purification":1,"command":"print_option","sequence_id":"20018"}}"#)
        XCTAssertEqual(try json(Command.request(.purifyAir, value: 2), sequence: "20018"),
            #"{"print":{"air_purification":2,"command":"print_option","sequence_id":"20018"}}"#)
        XCTAssertEqual(try json(Command.request(.promptSound, value: 1), sequence: "20021"),
            #"{"print":{"command":"print_option","sequence_id":"20021","sound_enable":true}}"#)
        XCTAssertEqual(try json(Command.request(.filamentTangle, value: 1), sequence: "20022"),
            #"{"print":{"command":"print_option","filament_tangle_detect":true,"sequence_id":"20022"}}"#)
        XCTAssertEqual(try json(Command.request(.nozzleBlob, value: 1), sequence: "20023"),
            #"{"print":{"command":"print_option","nozzle_blob_detect":true,"sequence_id":"20023"}}"#)
        XCTAssertEqual(try json(Command.request(.smartNozzleBlob, value: 2), sequence: "20024"),
            #"{"print":{"command":"print_option","nozzle_blob_detect_v2":2,"sequence_id":"20024"}}"#)
        XCTAssertEqual(try json(Command.request(.smartNozzleBlob, value: 0), sequence: "20024"),
            #"{"print":{"command":"print_option","nozzle_blob_detect_v2":0,"sequence_id":"20024"}}"#)
    }

    func testSystemAndCameraFieldsMatchBambuStudio() throws {
        XCTAssertEqual(try json(Command.request(.doorCheck, value: 0), sequence: "20026"),
            #"{"system":{"command":"set_door_stat","config":0,"sequence_id":"20026"}}"#)
        XCTAssertEqual(try json(Command.request(.doorCheck, value: 1), sequence: "20026"),
            #"{"system":{"command":"set_door_stat","config":1,"sequence_id":"20026"}}"#)
        XCTAssertEqual(try json(Command.request(.doorCheck, value: 2), sequence: "20026"),
            #"{"system":{"command":"set_door_stat","config":2,"sequence_id":"20026"}}"#)
        XCTAssertEqual(try json(Command.request(.storeSentFiles, value: 1), sequence: "20020"),
            #"{"system":{"command":"print_cache_set","config":true,"sequence_id":"20020"}}"#)
        XCTAssertEqual(try json(Command.request(.storeSentFiles, value: 0), sequence: "20020"),
            #"{"system":{"command":"print_cache_set","config":false,"sequence_id":"20020"}}"#)
        XCTAssertEqual(try json(Command.request(.snapshot, value: 1), sequence: "20027"),
            #"{"camera":{"command":"ipcam_cap_pic_set","control":"enable","sequence_id":"20027"}}"#)
        XCTAssertEqual(try json(Command.request(.snapshot, value: 0), sequence: "20027"),
            #"{"camera":{"command":"ipcam_cap_pic_set","control":"disable","sequence_id":"20027"}}"#)
        XCTAssertEqual(try json(Command.request(.autoRecord, value: 1), sequence: "20029"),
            #"{"camera":{"command":"ipcam_record_set","control":"enable","sequence_id":"20029"}}"#)
        XCTAssertEqual(try json(Command.request(.autoRecord, value: 0), sequence: "20029"),
            #"{"camera":{"command":"ipcam_record_set","control":"disable","sequence_id":"20029"}}"#)
    }

    func testInvalidValuesAreNeverBuilt() {
        XCTAssertNil(Command.request(.spaghetti, value: 1), "a detector needs a known sensitivity")
        XCTAssertNil(Command.request(.aiMonitoring, value: 0))
        XCTAssertNil(Command.request(.purifyAir, value: 3))
        XCTAssertNil(Command.request(.doorCheck, value: 3), "3 is the report's undefined door state")
        XCTAssertNil(Command.request(.doorCheck, value: -1))
        XCTAssertNil(Command.request(.smartNozzleBlob, value: 3))
        XCTAssertNil(Command.request(.autoRecovery, value: 2))
        XCTAssertNil(Command.request(.snapshot, value: 2), "the report's 2 means on; the command takes 0/1")
    }

    func testEveryCommandIsAllowListedAndFramed() throws {
        var seen = Set<String>()
        for option in StudioPrintOption.allCases {
            for value in 0...2 {
                guard let request = Command.request(option, value: value, sensitivity: .low) else { continue }
                XCTAssertTrue(Command.routes.contains(request.route), request.route)
                XCTAssertTrue(StudioMQTTCodec.appCommandRoutes.contains(request.route), request.route)
                XCTAssertTrue(StudioMQTTCodec.appEnvelopes.contains(request.envelope), request.envelope)
                XCTAssertNil(request.fields["sequence_id"], "the store adds the sequence ID")
                XCTAssertNil(request.fields["auto_switch_filament"], "AMS auto-refill belongs to the AMS settings sheet")
                var fields = request.fields
                fields["sequence_id"] = "20017"
                let payload = try JSONSerialization.data(withJSONObject: [request.envelope: fields], options: [.sortedKeys])
                XCTAssertNoThrow(try StudioMQTTCodec.appPrinterCommand(serial: "STUDIOTEST0001", json: payload), request.route)
                seen.insert(request.route)
            }
        }
        XCTAssertEqual(seen, Command.routes, "every allowed route has a builder and nothing else is sent")
    }

    func testSensitivityCodes() {
        XCTAssertEqual(StudioDetectionSensitivity(xcamCode: 0), .low)
        XCTAssertEqual(StudioDetectionSensitivity(xcamCode: 1), .medium)
        XCTAssertEqual(StudioDetectionSensitivity(xcamCode: 2), .high)
        XCTAssertNil(StudioDetectionSensitivity(xcamCode: 3), "3 keeps the previous value in Bambu Studio")
        XCTAssertNil(StudioDetectionSensitivity(legacyCode: 0), "never_halt is not offered")
        XCTAssertEqual(StudioDetectionSensitivity(legacyCode: 1), .low)
        XCTAssertEqual(StudioDetectionSensitivity(legacyCode: 2), .medium)
        XCTAssertEqual(StudioDetectionSensitivity(legacyCode: 3), .high)
        XCTAssertEqual(StudioDetectionSensitivity.allCases.map(\.title), ["Low", "Medium", "High"])
        XCTAssertEqual(StudioDetectionSensitivity.allCases.map(\.xcamCode), [0, 1, 2])
    }

    func testHoldWindowsAndAccessibilityIdentifiers() {
        for option in StudioPrintOption.allCases {
            XCTAssertEqual(option.holdSeconds, option == .snapshot ? 6 : 3, option.rawValue)
            XCTAssertTrue(option.accessibilityID.hasPrefix("options."), option.accessibilityID)
        }
        XCTAssertEqual(Set(StudioPrintOption.allCases.map(\.accessibilityID)).count, StudioPrintOption.allCases.count)
    }

    // MARK: Report decoding and visibility

    func testH2CWithEveryCapability() throws {
        let xcamCfg = (1 << 7) | (2 << 8) | (1 << 11) | (1 << 13) | (3 << 14) | (1 << 16) | (1 << 20) | (1 << 21)
        let options = try options([
            "cfg": hex([(3, 1), (16, 1), (19, 1), (20, 2), (22, 1), (23, 1), (24, 1), (36, 2), (38, 2), (43, 1)]),
            "fun": hex([(8, 1), (9, 1), (12, 1), (13, 1), (42, 1), (43, 1), (44, 1), (45, 1)]),
            "fun2": hex([(2, 1), (4, 1), (13, 1), (14, 1), (15, 1)]),
            "aux": hex([(12, 1)]), "stat": "0", "home_flag": 0,
            "xcam": ["cfg": xcamCfg, "buildplate_marker_detector": false] as [String: Any],
            "ipcam": ["ipcam_dev": "1", "ipcam_record": "disable"],
            "device": ["airduct": ["parts": [["id": 0x30, "func": 0, "state": 0, "range": 0]]]],
        ])
        XCTAssertEqual(options[.spaghetti], Entry(supported: true, value: 1, sensitivity: .high))
        XCTAssertEqual(options[.pileup], Entry(supported: true, value: 0, sensitivity: .medium))
        XCTAssertEqual(options[.clump], Entry(supported: true, value: 1, sensitivity: nil), "code 3 is not a level")
        XCTAssertEqual(options[.airPrint], Entry(supported: true, value: 1, sensitivity: .low))
        XCTAssertEqual(options[.foreignObject], Entry(supported: true, value: 1))
        XCTAssertEqual(options[.displacement], Entry(supported: true, value: 0))
        XCTAssertTrue(options.showsAIDetections)
        XCTAssertFalse(options.isVisible(.aiMonitoring), "xcam.cfg replaces the legacy AI monitoring row")

        XCTAssertEqual(options.buildPlateLayout, .typeAndAlign(type: true, align: true))
        XCTAssertFalse(options.isVisible(.plateMarker))
        XCTAssertTrue(options.isVisible(.plateType))
        XCTAssertEqual(options[.plateType].value, 0)
        XCTAssertTrue(options.isVisible(.plateAlign))
        XCTAssertEqual(options[.plateAlign].value, 1)
        XCTAssertFalse(options.isVisible(.firstLayer), "support_first_layer_inspect is false on H2C")

        XCTAssertEqual(options[.purifyAir], Entry(supported: true, value: 2))
        XCTAssertTrue(options.hasExhaustFan)
        XCTAssertEqual(options[.autoRecovery], Entry(supported: true, value: 1))
        XCTAssertEqual(options[.storeSentFiles], Entry(supported: true, value: 1))
        XCTAssertFalse(options.isVisible(.promptSound), "the H2C profile hides sounds even when fun bit 8 is set")
        XCTAssertEqual(options[.filamentTangle], Entry(supported: true, value: 1))
        XCTAssertEqual(options[.smartNozzleBlob], Entry(supported: true, value: 1))
        XCTAssertTrue(options[.nozzleBlob].supported)
        XCTAssertFalse(options.isVisible(.nozzleBlob), "the Auto/On/Off mode replaces the on/off switch")
        XCTAssertEqual(options[.doorCheck], Entry(supported: true, value: 2))
        XCTAssertEqual(options[.snapshot], Entry(supported: true, value: 1), "report 2 means on")
        XCTAssertEqual(options[.autoRecord], Entry(supported: true, value: 1), "cfg bit 3 wins over ipcam on the new protocol")
        XCTAssertEqual(options.storageState, 1)
        XCTAssertFalse(options.isPrinting)
        XCTAssertTrue(options.hasVisibleOptions)
    }

    /// The only H2C capture in the repo (controller/bridge/tests/h2c-report-sanitized.json)
    /// has home_flag and none of cfg / fun / fun2 / aux / stat / xcam.
    func testH2CCaptureWithOnlyHomeFlag() throws {
        let options = try options(["home_flag": -1066969960])
        XCTAssertEqual(options[.autoRecovery], Entry(supported: true, value: 1), "home_flag bit 4; the profile shows it")
        XCTAssertEqual(options[.promptSound].value, 1)
        XCTAssertFalse(options.isVisible(.promptSound), "support_prompt_sound: false overrides home_flag bit 18")
        XCTAssertFalse(options.isVisible(.filamentTangle))
        XCTAssertFalse(options.isVisible(.nozzleBlob))
        XCTAssertFalse(options.isVisible(.smartNozzleBlob))
        XCTAssertTrue(options.isVisible(.aiMonitoring))
        XCTAssertNil(options[.aiMonitoring].value, "unreported, never shown as on")
        XCTAssertEqual(options.buildPlateLayout, .marker(detectType: 2))
        XCTAssertNil(options[.plateMarker].value)
        XCTAssertEqual(StudioPrintOptionsText.texts(.plateMarker, options).title, "Build plate detection")
        XCTAssertTrue(options.isVisible(.storeSentFiles))
        XCTAssertNil(options[.storeSentFiles].value, "cfg bit 19 needs cfg + fun + aux + stat")
        for hidden in [StudioPrintOption.doorCheck, .purifyAir, .snapshot, .firstLayer] {
            XCTAssertFalse(options.isVisible(hidden), hidden.rawValue)
        }
        XCTAssertFalse(options.showsAIDetections)
        XCTAssertTrue(options.isVisible(.autoRecord), "the camera is assumed until ipcam_dev says otherwise")
        XCTAssertNil(options[.autoRecord].value)
        XCTAssertEqual(options.storageState, 0)
    }

    func testOtherModelsUseTheirOwnFlags() throws {
        let options = try options(["home_flag": (1 << 17) | (1 << 18) | (1 << 19) | (1 << 25),
                                   "support_auto_recovery_step_loss": false], model: "C12")
        XCTAssertEqual(options[.promptSound], Entry(supported: true, value: 1))
        XCTAssertEqual(options[.filamentTangle], Entry(supported: true, value: 0))
        XCTAssertEqual(options[.nozzleBlob], Entry(supported: true, value: 0))
        XCTAssertTrue(options.isVisible(.nozzleBlob))
        XCTAssertFalse(options.isVisible(.autoRecovery))
        XCTAssertFalse(options.isVisible(.aiMonitoring))
        XCTAssertFalse(options.isVisible(.storeSentFiles))
        XCTAssertEqual(options.buildPlateLayout, .hidden)
    }

    func testH2CIdentifiedByProductNameWithoutPrinterType() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let report: [String: Any] = ["command": "push_status", "msg": 0, "gcode_state": "IDLE", "home_flag": 1 << 18]
        _ = try reducer.consume(JSONSerialization.data(withJSONObject: ["print": report]))
        let version: [String: Any] = ["info": ["command": "get_version",
            "module": [["name": "ota", "sw_ver": "01.00.00.00", "product_name": "Bambu Lab H2C"]]] as [String: Any]]
        let snapshot = try XCTUnwrap(try reducer.consume(JSONSerialization.data(withJSONObject: version)))
        XCTAssertNil(snapshot.printerModel)
        XCTAssertEqual(snapshot.productName, "Bambu Lab H2C")
        XCTAssertFalse(snapshot.printOptions.isVisible(.promptSound))
        XCTAssertTrue(snapshot.printOptions.isVisible(.autoRecovery))
    }

    func testOpenDoorDetection() throws {
        let fields: [String: Any] = ["cfg": hex([(20, 1)]), "fun": hex([(12, 1)]), "aux": "0", "stat": "0"]
        XCTAssertEqual(try options(fields)[.doorCheck], Entry(supported: true, value: 1))
        XCTAssertEqual(try options(fields.merging(["cfg": hex([(20, 3)])]) { _, new in new })[.doorCheck].value, 3,
                       "3 is undefined: on, with no mode chosen")
        XCTAssertFalse(try options(fields, model: "N7").isVisible(.doorCheck), "N6/N7 keep it in Safety Options")
        let old = try options(["cfg": hex([(20, 1)]), "fun": hex([(12, 1)])])
        XCTAssertFalse(old.isVisible(.doorCheck), "needs the new protocol (cfg + fun + aux + stat)")
        XCTAssertNil(old[.doorCheck].value)
        XCTAssertFalse(try options(["cfg": "0", "fun": "0", "aux": "0", "stat": "0"]).isVisible(.doorCheck))
    }

    func testLegacyAIMonitoring() throws {
        XCTAssertEqual(try options(["cfg": hex([(15, 1), (13, 2)])])[.aiMonitoring],
                       Entry(supported: true, value: 1, sensitivity: .medium))
        XCTAssertEqual(try options(["cfg": hex([(15, 1)])])[.aiMonitoring].sensitivity, nil, "0 is never_halt")
        XCTAssertEqual(try options(["xcam": ["printing_monitor": true, "halt_print_sensitivity": "high"] as [String: Any]])[.aiMonitoring],
                       Entry(supported: true, value: 1, sensitivity: .high))
        XCTAssertEqual(try options(["xcam": ["spaghetti_detector": false, "print_halt": true]])[.aiMonitoring],
                       Entry(supported: true, value: 0, sensitivity: .medium), "the oldest protocol")
        XCTAssertFalse(try options(["xcam": ["cfg": 0]]).isVisible(.aiMonitoring))
        XCTAssertFalse(try options(["cfg": hex([(15, 1)])], model: "C12").isVisible(.aiMonitoring),
                       "support_ai_monitoring comes from the printer profile")
    }

    func testRefinedDetectorsNeedTheirFunBits() throws {
        let options = try options(["fun": hex([(43, 1)]), "xcam": ["cfg": 1 << 10]])
        XCTAssertFalse(options.isVisible(.spaghetti))
        XCTAssertTrue(options.isVisible(.pileup))
        XCTAssertEqual(options[.pileup], Entry(supported: true, value: 1, sensitivity: .low))
        XCTAssertFalse(options.isVisible(.foreignObject))
        XCTAssertTrue(options.showsAIDetections)
        let unknown = try self.options(["fun": hex([(42, 1)])])
        XCTAssertTrue(unknown.isVisible(.spaghetti))
        XCTAssertNil(unknown[.spaghetti].value, "no xcam.cfg: not reported")
    }

    /// A "didn't change" / "didn't confirm" message stays only while the
    /// report differs from the value that was sent.
    func testReportSettlesAnOutstandingChange() throws {
        let before = try options(["fun": hex([(42, 1)]), "xcam": ["cfg": (1 << 7) | (1 << 8)],
                                  "cfg": hex([(20, 2)]), "aux": "0", "stat": "0"])
        XCTAssertTrue(before.reports(.spaghetti, value: 1, sensitivity: .medium))
        XCTAssertTrue(before.reports(.spaghetti, value: 1), "no sensitivity sent: only the value counts")
        XCTAssertFalse(before.reports(.spaghetti, value: 1, sensitivity: .high))
        XCTAssertFalse(before.reports(.spaghetti, value: 0, sensitivity: .medium))
        XCTAssertTrue(before.reports(.doorCheck, value: 2))
        XCTAssertFalse(before.reports(.doorCheck, value: 1))
        XCTAssertFalse(before.reports(.snapshot, value: 1), "unreported never settles")
        // The printer applies the change in a later report.
        let after = try options(["fun": hex([(42, 1)]), "xcam": ["cfg": (1 << 7) | (2 << 8)],
                                 "cfg": hex([(20, 1)]), "aux": "0", "stat": "0"])
        XCTAssertTrue(after.reports(.spaghetti, value: 1, sensitivity: .high))
        XCTAssertTrue(after.reports(.doorCheck, value: 1))
    }

    func testSnapshotSupportCodes() throws {
        for raw in UInt64(0)...3 {
            let options = try options(["cfg": hex([(38, raw)])])
            XCTAssertEqual(options.isVisible(.snapshot), raw == 1 || raw == 2, "raw \(raw)")
            if options.isVisible(.snapshot) { XCTAssertEqual(options[.snapshot].value, raw == 2 ? 1 : 0) }
        }
    }

    func testNozzleClumpingModesAreExclusive() throws {
        let legacy = try options(["fun": hex([(13, 1)]), "cfg": hex([(24, 1)])])
        XCTAssertEqual(legacy[.nozzleBlob], Entry(supported: true, value: 1))
        XCTAssertTrue(legacy.isVisible(.nozzleBlob))
        XCTAssertFalse(legacy.isVisible(.smartNozzleBlob))
        let smart = try options(["fun": hex([(13, 1)]), "fun2": hex([(15, 1)]), "cfg": hex([(24, 1), (43, 3)])])
        XCTAssertTrue(smart.isVisible(.smartNozzleBlob))
        XCTAssertEqual(smart[.smartNozzleBlob].value, 3, "an unrecognised mode stays as reported")
        XCTAssertFalse(smart.isVisible(.nozzleBlob))
        XCTAssertTrue(StudioPrintOptionsText.nozzleClumpingDescription(2).hasPrefix("Automatically match"))
        XCTAssertTrue(StudioPrintOptionsText.nozzleClumpingDescription(1).hasPrefix("Detect whether"))
        XCTAssertTrue(StudioPrintOptionsText.nozzleClumpingDescription(0).hasPrefix("After disabling"))
        XCTAssertTrue(StudioPrintOptionsText.nozzleClumpingDescription(nil).hasPrefix("Checks whether filament"))
        XCTAssertEqual(StudioPrintOptionsText.texts(.smartNozzleBlob, smart).subtitle, "Sensor")
        XCTAssertEqual(StudioPrintOptionsText.texts(.clump, smart).subtitle, "Camera", "same title, told apart")
    }

    func testBuildPlateLayouts() throws {
        let marker = try options(["xcam": ["buildplate_marker_detector": true]], model: "C12")
        XCTAssertEqual(marker.buildPlateLayout, .marker(detectType: 1))
        XCTAssertEqual(marker[.plateMarker].value, 1)
        XCTAssertEqual(StudioPrintOptionsText.texts(.plateMarker, marker).title, "Enable detection of build plate position")
        let typed = try options(["xcam": ["buildplate_marker_detector": true],
                                 "support_build_plate_marker_detect_type": 2], model: "C12")
        XCTAssertEqual(StudioPrintOptionsText.texts(.plateMarker, typed).title, "Build plate detection")
        XCTAssertEqual(try options(["xcam": ["first_layer_inspector": true]], model: "C12").buildPlateLayout, .hidden,
                       "an xcam report without the marker key means no marker support")
        let alignOnly = try options(["fun2": hex([(2, 1)])])
        XCTAssertEqual(alignOnly.buildPlateLayout, .typeAndAlign(type: false, align: true))
        XCTAssertFalse(alignOnly.isVisible(.plateType))
        XCTAssertNil(alignOnly[.plateAlign].value)
    }

    func testAutoRecoveryReportOrder() throws {
        XCTAssertEqual(try options(["home_flag": 1 << 4])[.autoRecovery].value, 1)
        XCTAssertEqual(try options(["home_flag": 1 << 4, "cfg": "0"])[.autoRecovery].value, 0, "cfg bit 16 is read last")
        XCTAssertEqual(try options(["home_flag": 0, "auto_recovery": true])[.autoRecovery].value, 1)
        XCTAssertEqual(try options(["home_flag": 0, "option": 1])[.autoRecovery].value, 1)
        XCTAssertNil(try options([:])[.autoRecovery].value)
    }

    func testPurifyAirAndExhaustFan() throws {
        let base: [String: Any] = ["fun2": hex([(4, 1)]), "cfg": hex([(36, 1)]), "fun": "0", "aux": "0", "stat": "0"]
        let internalOnly = try options(base)
        XCTAssertEqual(internalOnly[.purifyAir], Entry(supported: true, value: 1))
        XCTAssertFalse(internalOnly.hasExhaustFan)
        XCTAssertEqual(StudioPrintOptionsText.texts(.purifyAir, internalOnly).caption,
                       "Purifies the chamber air through internal circulation as each print finishes.")
        let aux = try options(base.merging(["device": ["airduct": ["parts": [["id": 0x20, "func": 0, "state": 0, "range": 0]]]]]) { _, new in new })
        XCTAssertFalse(aux.hasExhaustFan)
        let exhaust = try options(base.merging(["device": ["airduct": ["parts": [["id": 0x31, "func": 0, "state": 0, "range": 0]]]]]) { _, new in new })
        XCTAssertTrue(exhaust.hasExhaustFan, "fan id is bits 4-11 of the part id")
        XCTAssertEqual(StudioPrintOptionsText.texts(.purifyAir, exhaust).caption,
                       "Purifies the chamber air as the print finishes, based on the selected mode.")
        XCTAssertTrue(try options(base, state: "RUNNING").isPrinting, "purify air is locked during a task")
        XCTAssertFalse(try options(["cfg": hex([(36, 1)])]).isVisible(.purifyAir), "needs fun2 bit 4")
    }

    func testStorageAndCamera() throws {
        XCTAssertEqual(try options(["sdcard": true]).storageState, 1)
        XCTAssertEqual(try options(["sdcard": true, "home_flag": 2 << 8]).storageState, 2)
        XCTAssertEqual(try options(["home_flag": 0, "cfg": "0", "fun": "0", "stat": "0", "aux": hex([(12, 1)])]).storageState, 1)
        XCTAssertFalse(try options(["ipcam": ["ipcam_dev": "0"]]).isVisible(.autoRecord))
        XCTAssertEqual(try options(["ipcam": ["ipcam_record": "enable"], "cfg": "0"])[.autoRecord].value, 1,
                       "cfg bit 3 only counts on the new protocol")
    }

    func testStringingProneFilamentForTheMountedNozzle() throws {
        func report(filament: String, diameter: Double, mapping: [Int]) -> [String: Any] {
            let tray: [String: Any] = ["id": "0", "tray_info_idx": filament, "tray_type": "PLA"]
            let unit: [String: Any] = ["id": "0", "tray": [tray]]
            let extruder: [String: Any] = ["id": 0, "hnow": 0]
            let nozzle: [String: Any] = ["id": 0, "diameter": diameter]
            let device: [String: Any] = ["extruder": ["info": [extruder]], "nozzle": ["info": [nozzle]]]
            return ["mapping": mapping, "ams": ["ams": [unit]], "device": device]
        }
        XCTAssertTrue(try options(report(filament: "GFA11", diameter: 0.4, mapping: [0x0000, 0xFFFF]), state: "RUNNING")
            .stringingProneFilamentLoaded)
        XCTAssertFalse(try options(report(filament: "GFA11", diameter: 0.2, mapping: [0x0000])).stringingProneFilamentLoaded)
        XCTAssertFalse(try options(report(filament: "GFU90", diameter: 0.6, mapping: [0x0000])).stringingProneFilamentLoaded)
        XCTAssertFalse(try options(report(filament: "GFA11", diameter: 0.4, mapping: [0xFFFF])).stringingProneFilamentLoaded)
        XCTAssertFalse(try options(report(filament: "GFA11", diameter: 0.4, mapping: [])).stringingProneFilamentLoaded)
        XCTAssertTrue(StudioPrintOptionsReport.isStringingProne("GFU00", nozzleDiameter: 0.8))
        XCTAssertFalse(StudioPrintOptionsReport.isStringingProne("GFA00", nozzleDiameter: 0.4))
    }

    // MARK: Test printer

    #if targetEnvironment(simulator)
    @MainActor
    func testTestPrinterAppliesEachCommand() throws {
        let fixture = StudioFilamentUIFixture.shared
        let saved = fixture.report
        defer { fixture.report = saved }
        let initial = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(StudioFilamentUIFixture.initial.utf8)) as? [String: Any])
        fixture.report = try XCTUnwrap(initial["print"] as? [String: Any])

        func send(_ request: Command.Request?) throws -> Bool {
            let request = try XCTUnwrap(request)
            // As received: the published JSON without its sequence ID.
            let fields = try XCTUnwrap(try JSONSerialization.jsonObject(
                with: JSONSerialization.data(withJSONObject: request.fields)) as? [String: Any])
            var reply: [String: Any] = ["result": "success"]
            return StudioFilamentUIFixture.printOptionsFixture(fixture, request.envelope,
                                                               fields["command"] as? String ?? "", fields, &reply)
        }
        func reported() throws -> StudioPrinterSnapshot {
            var reducer = StudioPrinterTelemetryReducer()
            return try XCTUnwrap(try reducer.consume(JSONSerialization.data(withJSONObject: ["print": fixture.report])))
        }

        var reply: [String: Any] = [:]
        XCTAssertFalse(StudioFilamentUIFixture.printOptionsFixture(fixture, "print", "print_option",
            StudioFilamentCommand.autoRefill(false), &reply), "AMS auto-refill is the filament fixture's")
        XCTAssertFalse(StudioFilamentUIFixture.printOptionsFixture(fixture, "print", "ams_user_setting", [:], &reply))
        XCTAssertNil(fixture.report["xcam"], "nothing seeded for commands that are not this feature's")

        XCTAssertTrue(try send(Command.request(.storeSentFiles, value: 1)))
        var options = try reported().printOptions
        XCTAssertEqual(options[.storeSentFiles].value, 1)
        XCTAssertEqual(options[.spaghetti], Entry(supported: true, value: 1, sensitivity: .medium))
        XCTAssertEqual(options[.pileup], Entry(supported: true, value: 1, sensitivity: .high))
        XCTAssertEqual(options[.clump], Entry(supported: true, value: 0, sensitivity: .low))
        XCTAssertEqual(options[.airPrint], Entry(supported: true, value: 1, sensitivity: .medium))
        XCTAssertEqual(options.buildPlateLayout, .typeAndAlign(type: true, align: true))
        XCTAssertEqual(options[.doorCheck], Entry(supported: true, value: 2))
        XCTAssertEqual(options[.purifyAir], Entry(supported: true, value: 1))
        XCTAssertEqual(options[.smartNozzleBlob], Entry(supported: true, value: 2))
        XCTAssertEqual(options[.snapshot], Entry(supported: true, value: 0))
        XCTAssertEqual(options[.autoRecord], Entry(supported: true, value: 1))
        XCTAssertEqual(options[.autoRecovery], Entry(supported: true, value: 1))

        XCTAssertTrue(try send(Command.request(.clump, value: 1, sensitivity: .high)))
        XCTAssertTrue(try send(Command.request(.plateType, value: 0)))
        XCTAssertTrue(try send(Command.request(.plateAlign, value: 0)))
        XCTAssertTrue(try send(Command.request(.foreignObject, value: 0)))
        XCTAssertTrue(try send(Command.request(.doorCheck, value: 1)))
        XCTAssertTrue(try send(Command.request(.purifyAir, value: 0)))
        XCTAssertTrue(try send(Command.request(.smartNozzleBlob, value: 0)))
        XCTAssertTrue(try send(Command.request(.snapshot, value: 1)))
        XCTAssertTrue(try send(Command.request(.autoRecord, value: 0)))
        XCTAssertTrue(try send(Command.request(.autoRecovery, value: 0)))
        let snapshot = try reported()
        options = snapshot.printOptions
        XCTAssertEqual(options[.clump], Entry(supported: true, value: 1, sensitivity: .high))
        XCTAssertEqual(options[.plateType].value, 0)
        XCTAssertEqual(options[.plateAlign].value, 0)
        XCTAssertEqual(options[.foreignObject].value, 0)
        XCTAssertEqual(options[.doorCheck].value, 1)
        XCTAssertEqual(options[.purifyAir].value, 0)
        XCTAssertEqual(options[.smartNozzleBlob].value, 0)
        XCTAssertEqual(options[.snapshot].value, 1)
        XCTAssertEqual(options[.autoRecord].value, 0)
        XCTAssertEqual(options[.autoRecovery].value, 0)
        // The AMS settings bits in the same cfg are untouched.
        XCTAssertEqual(snapshot.insertReadEnabled, true)
        XCTAssertEqual(snapshot.powerOnReadEnabled, true)
        XCTAssertEqual(snapshot.autoRefillEnabled, true)
    }
    #endif
}
