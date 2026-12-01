import XCTest
@testable import Studio

/// AMS / filament setup: report parsing, the exact command fields Bambu
/// Studio sends, and the load/unload/edit gates. No printer, no network.
final class StudioFilamentControlTests: XCTestCase {
    @MainActor
    private func switchReport() throws -> [String: Any] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(StudioFilamentUIFixture.initial.utf8)) as? [String: Any])
        var report = try XCTUnwrap(root["print"] as? [String: Any])
        StudioFilamentUIFixture.seedTrackSwitch(&report)
        return report
    }

    @MainActor
    func testTrackSwitchDestinationsAndExactCommandContract() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let report = try switchReport()
        let snapshot = try XCTUnwrap(try reducer.consume(JSONSerialization.data(withJSONObject: ["print": report])))
        XCTAssertTrue(snapshot.hasFilamentTrackSwitch)
        XCTAssertNil(snapshot.trackSwitchSetupBlock)
        XCTAssertEqual(snapshot.filamentTrackSwitch?.inputs?[0], StudioFilamentSlot(amsID: 0, slotID: 1))
        XCTAssertEqual(snapshot.filamentTrackSwitch?.outputs, [0, 1])
        XCTAssertEqual(snapshot.ams.map { snapshot.trackSwitchPort($0) }, [0, 1])
        let slot = StudioFilamentSlot(amsID: 0, slotID: 0)
        XCTAssertNil(snapshot.loadBlock(for: slot), "Opening the chooser is allowed without sending")
        XCTAssertThrowsError(try StudioFilamentQuickActions.fields(.load, slot: slot, snapshot: snapshot).get())
        for side in [0, 1] {
            let fields = try StudioFilamentQuickActions.fields(.load, slot: slot, snapshot: snapshot, destination: side).get()
            XCTAssertEqual(fields["extruder_id"] as? Int, side)
            XCTAssertEqual(fields["ams_id"] as? Int, 0)
            XCTAssertEqual(fields["target"] as? Int, 0)
            XCTAssertEqual(fields["slot_id"] as? Int, 0)
            XCTAssertEqual(fields["command"] as? String, "ams_change_filament")
            XCTAssertEqual(fields["tar_temp"] as? Int, 210)
        }
        let loaded = StudioFilamentSlot(amsID: 0, slotID: 1)
        XCTAssertEqual(snapshot.extruderID(for: loaded), 0)
        XCTAssertNotNil(snapshot.loadBlock(for: loaded, destination: 0))
        XCTAssertNil(snapshot.loadBlock(for: loaded, destination: 1))
        let unload = try StudioFilamentQuickActions.fields(.unload, slot: loaded, snapshot: snapshot).get()
        XCTAssertEqual(unload["target"] as? Int, 255)
        XCTAssertNil(unload["extruder_id"], "Desktop unload addresses the loaded AMS, not a guessed destination")
        for slot in [StudioFilamentSlot(amsID: 254, slotID: 0), .init(amsID: 255, slotID: 0)] {
            XCTAssertNotNil(snapshot.loadBlock(for: slot, destination: 1))
            XCTAssertNotNil(snapshot.unloadBlock(for: slot))
        }
        XCTAssertThrowsError(try StudioFilamentQuickActions.fields(.load, slot: slot, snapshot: snapshot, destination: 14).get())
    }

    @MainActor
    func testTrackSwitchUnknownSetupAndChangedReportsNeverGuessARoute() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let original = try XCTUnwrap(try reducer.consume(JSONSerialization.data(withJSONObject: ["print": switchReport()])))
        let changed = try XCTUnwrap(try reducer.consume(Data(#"{"print":{"command":"push_status","msg":1,"device":{"fila_switch":{"out":[1,0]}}}}"#.utf8)))
        XCTAssertNotEqual(changed, original, "Topology-only updates must reach SwiftUI")
        XCTAssertNotEqual(changed.trackSwitchRoutingKey, original.trackSwitchRoutingKey)
        XCTAssertEqual(changed.filamentTrackSwitch?.calibrationState, 0, "A partial report preserves previously reported state")
        for value in [["out": [14, 0]], ["out": [0, 0]], ["out": [true, 1]], ["stat": 1], ["stat": NSNull()]] as [[String: Any]] {
            var fresh = StudioPrinterTelemetryReducer()
            _ = try fresh.consume(JSONSerialization.data(withJSONObject: ["print": switchReport()]))
            let snapshot = try XCTUnwrap(try fresh.consume(JSONSerialization.data(withJSONObject: ["print": ["command": "push_status", "msg": 1, "device": ["fila_switch": value]]])))
            XCTAssertNotNil(snapshot.trackSwitchSetupBlock)
            XCTAssertThrowsError(try StudioFilamentQuickActions.fields(.load, slot: .init(amsID: 0, slotID: 0), snapshot: snapshot, destination: 0).get())
        }
        var absent = original; absent.filamentTrackSwitch = nil
        XCTAssertNotNil(absent.loadBlock(for: .init(amsID: 0, slotID: 0), destination: 0))
        var ordinary = try fixtureSnapshot()
        XCTAssertThrowsError(try StudioFilamentQuickActions.fields(.load, slot: .init(amsID: 0, slotID: 0), snapshot: ordinary, destination: 1).get())
        ordinary.reportedFlags["aux"] = "20000000"
        XCTAssertNotNil(ordinary.trackSwitchSetupBlock, "An installation bit alone is not setup evidence")
    }

    @MainActor
    private func fixtureSnapshot() throws -> StudioPrinterSnapshot {
        var reducer = StudioPrinterTelemetryReducer()
        return try XCTUnwrap(try reducer.consume(Data(StudioFilamentUIFixture.initial.utf8)))
    }

    func testDryingBlockReasonsPreservePriorityAndKeepUnknownReasonsBlocking() {
        let stopping = "The printer is blocking a new drying cycle."
        let unknown = "The printer is blocking drying. Check the printer screen for details."
        XCTAssertNil(StudioDryingBlock.messages(nil))
        XCTAssertNil(StudioDryingBlock.messages([]))
        XCTAssertNil(StudioDryingBlock.messages([6]), "Drying in progress alone keeps the normal controls")
        XCTAssertEqual(StudioDryingBlock.messages([9]), [stopping])
        XCTAssertEqual(StudioDryingBlock.messages([99]), [unknown])
        XCTAssertEqual(StudioDryingBlock.messages([0]), ["A task is in progress."])
        XCTAssertEqual(StudioDryingBlock.messages([99, 8, 9, 3, 2, 1, 98, 9]), [
            "The AMS is busy.",
            "Insufficient power: too many AMS units are drying at once.",
            "Insufficient power. Plug in the AMS power adapter.",
            stopping,
            unknown,
        ])
    }

    @MainActor
    func testReportFieldsForFilamentSetup() throws {
        let snapshot = try fixtureSnapshot()
        XCTAssertEqual(snapshot.insertReadEnabled, true)
        XCTAssertEqual(snapshot.powerOnReadEnabled, true)
        XCTAssertEqual(snapshot.remainingDetectionEnabled, true)
        XCTAssertEqual(snapshot.autoRefillEnabled, true, "cfg 0x60003 sets bits 0, 1, 17 and 18")
        XCTAssertEqual(snapshot.caliVersion, 3)
        XCTAssertTrue(snapshot.supportsRemoteDrying)
        XCTAssertTrue(snapshot.supportsMultiColorSetting)
        XCTAssertTrue(snapshot.allowsSlotEditWhilePrinting)
        XCTAssertTrue(snapshot.supportsFilamentChangeAbort)
        XCTAssertTrue(snapshot.usesNewProtocol)
        XCTAssertFalse(snapshot.isChangingFilament)

        let a1 = try XCTUnwrap(snapshot.tray(for: .init(amsID: 0, slotID: 0)))
        XCTAssertEqual(a1.colors, ["FFFFFFFF"])
        XCTAssertEqual(a1.colorType, 2)
        XCTAssertEqual(a1.nozzleTempMin, 190)
        XCTAssertEqual(a1.nozzleTempMax, 230)
        XCTAssertEqual(a1.subBrand, "PLA Basic")
        XCTAssertEqual(a1.caliIndex, -1)
        XCTAssertEqual(a1.isReading, false)
        XCTAssertEqual(snapshot.tray(for: .init(amsID: 0, slotID: 1))?.caliIndex, 2)
        XCTAssertEqual(snapshot.tray(for: .init(amsID: 0, slotID: 3))?.isPresent, false)

        let ht = try XCTUnwrap(snapshot.ams.first { $0.id == "128" })
        XCTAssertEqual(ht.dryingState, 2)
        XCTAssertEqual(ht.dryingSubstate, 1)
        XCTAssertEqual(ht.dryFilament, "PETG")
        XCTAssertEqual(ht.dryTemperature, 65)
        XCTAssertEqual(ht.dryHours, 6)
        XCTAssertEqual(ht.cannotDryReasons, [6])
        XCTAssertEqual(ht.boundExtruderID, 1)
        let idle = try XCTUnwrap(snapshot.ams.first { $0.id == "0" })
        XCTAssertNil(idle.dryTemperature, "-1 means no running setting")

        let right = try XCTUnwrap(snapshot.extruder(0))
        XCTAssertEqual(right.backupGroups, [3])
        XCTAssertNil(right.targetAMS, "0xFFFF is no target")
        XCTAssertEqual(snapshot.loadedSlot(extruderID: 0), .init(amsID: 0, slotID: 1))
        XCTAssertNil(snapshot.loadedSlot(extruderID: 1))
        XCTAssertTrue(snapshot.extruderHasFilament(0))
        XCTAssertFalse(snapshot.extruderHasFilament(1))
        XCTAssertEqual(snapshot.extruderID(for: .init(amsID: 128, slotID: 0)), 1)
        XCTAssertEqual(snapshot.extruderID(for: .init(amsID: 254, slotID: 0)), 1)
        XCTAssertEqual(snapshot.externalSpools.compactMap(StudioFilamentSlot.init(external:)).map { $0.name() }, ["Ext-R", "Ext-L"])
    }

    @MainActor
    func testLoadUnloadAndEditGatesFollowBambuStudio() throws {
        let snapshot = try fixtureSnapshot()
        XCTAssertNil(snapshot.loadBlock(for: .init(amsID: 0, slotID: 0)), "A1 can replace A2 in the right nozzle")
        XCTAssertEqual(snapshot.loadBlock(for: .init(amsID: 0, slotID: 1)), "This slot is already loaded.")
        XCTAssertEqual(snapshot.loadBlock(for: .init(amsID: 0, slotID: 3)), "The selected slot is empty.")
        XCTAssertNotNil(snapshot.loadBlock(for: .init(amsID: 255, slotID: 0)), "An unset external spool needs its filament first")
        XCTAssertNil(snapshot.unloadBlock(for: .init(amsID: 0, slotID: 1)))
        // Both messages name the slot that is actually loaded, so they agree.
        XCTAssertEqual(snapshot.unloadBlock(for: .init(amsID: 0, slotID: 0)),
                       "A2 is loaded in the right nozzle, not this slot. Unload A2 instead.")
        XCTAssertNil(snapshot.slotEditBlock)
        XCTAssertEqual(snapshot.rfidBlock(for: .init(amsID: 0, slotID: 0)),
                       "A2 is loaded in the right nozzle. Unload A2 first, then read this tag.")
        XCTAssertNil(snapshot.rfidBlock(for: .init(amsID: 128, slotID: 0)), "The left nozzle is empty")
        XCTAssertNotNil(snapshot.rfidBlock(for: .init(amsID: 255, slotID: 0)))

        var printing = snapshot
        printing.state = "RUNNING"
        XCTAssertEqual(printing.loadBlock(for: .init(amsID: 0, slotID: 0)), "The printer is busy with a print.")
        var paused = snapshot
        paused.state = "PAUSE"
        XCTAssertEqual(paused.loadBlock(for: .init(amsID: 0, slotID: 0)),
                       "While a print is paused, only external spools can be loaded or unloaded.")
        var busy = snapshot
        busy.extruderState = 2 | (0 << 15) | (1 << 19)
        XCTAssertTrue(busy.isChangingFilament)
        XCTAssertEqual(busy.loadBlock(for: .init(amsID: 0, slotID: 0)), "The printer is already changing filament.")
    }

    @MainActor
    func testFilamentChangeProgressUsesExtruderStepThenAMSStatus() throws {
        var snapshot = try fixtureSnapshot()
        snapshot.extruderState = 2 | (1 << 19)
        snapshot.extruders[0].targetAMS = .init(amsID: "0", trayID: "0")
        snapshot.extruders[0].step = 4
        var progress = try XCTUnwrap(snapshot.filamentChangeProgress())
        XCTAssertEqual(progress.steps, [2, 3, 4, 5, 7], "Filament in the nozzle: cut and pull back first")
        XCTAssertEqual(progress.current, 4)
        XCTAssertFalse(progress.external)
        snapshot.extruders[0].step = nil
        snapshot.amsStatus = (1 << 8) | 0x07
        snapshot.filamentChangeSteps = [2, 5, 6, 7, 99]
        progress = try XCTUnwrap(snapshot.filamentChangeProgress())
        XCTAssertEqual(progress.steps, [2, 5, 6, 7], "The printer's cfs list wins; unknown codes are skipped")
        XCTAssertEqual(progress.current, 7)
    }

    func testCommandFieldsMatchBambuStudio() throws {
        let a3 = StudioFilamentSlot(amsID: 0, slotID: 2)
        let set = try StudioFilamentCommand.setSlot(a3, filamentID: "GFG99", settingID: "GFSG99", type: "PETG",
            color: "f98c36ff", colors: ["f98c36ff", "0acc38ff"], colorType: 1, temperatureMin: 220, temperatureMax: 260, multiColor: true)
        XCTAssertEqual(set["command"] as? String, "ams_filament_setting")
        XCTAssertEqual(set["ams_id"] as? Int, 0); XCTAssertEqual(set["slot_id"] as? Int, 2); XCTAssertEqual(set["tray_id"] as? Int, 2)
        XCTAssertEqual(set["tray_info_idx"] as? String, "GFG99"); XCTAssertEqual(set["setting_id"] as? String, "GFSG99")
        XCTAssertEqual(set["tray_color"] as? String, "F98C36FF")
        XCTAssertEqual(set["cols"] as? [String], ["F98C36FF", "0ACC38FF"]); XCTAssertEqual(set["ctype"] as? Int, 1)
        XCTAssertEqual(set["nozzle_temp_min"] as? Int, 220); XCTAssertEqual(set["nozzle_temp_max"] as? Int, 260)
        let single = try StudioFilamentCommand.setSlot(.init(amsID: 254, slotID: 0), filamentID: "GFU99", settingID: "", type: "TPU",
            color: "0ACC38FF", colors: [], colorType: 2, temperatureMin: 200, temperatureMax: 240, multiColor: false)
        XCTAssertEqual(single["tray_id"] as? Int, 254, "Bambu Studio sends tray_id 254 for both external spools")
        XCTAssertNil(single["cols"]); XCTAssertNil(single["ctype"])
        XCTAssertThrowsError(try StudioFilamentCommand.setSlot(a3, filamentID: "", settingID: "", type: "PLA", color: "FFFFFFFF",
            colors: [], colorType: 2, temperatureMin: 190, temperatureMax: 230, multiColor: false))
        XCTAssertThrowsError(try StudioFilamentCommand.setSlot(a3, filamentID: "GFA00", settingID: "", type: "PLA", color: "white",
            colors: [], colorType: 2, temperatureMin: 190, temperatureMax: 230, multiColor: false))

        let reset = StudioFilamentCommand.resetSlot(a3)
        XCTAssertEqual(reset["tray_color"] as? String, "FFFFFF00"); XCTAssertEqual(reset["tray_type"] as? String, "")
        XCTAssertEqual(reset["nozzle_temp_max"] as? Int, 0)

        let ht = StudioFilamentSlot(amsID: 128, slotID: 0)
        let select = StudioFilamentCommand.selectFlowProfile(ht, caliIndex: 4, filamentID: "GFG02", nozzleDiameter: 0.4)
        XCTAssertEqual(select["command"] as? String, "extrusion_cali_sel")
        XCTAssertEqual(select["tray_id"] as? Int, 128); XCTAssertEqual(select["slot_id"] as? Int, 0)
        XCTAssertEqual(select["cali_idx"] as? Int, 4); XCTAssertEqual(select["nozzle_diameter"] as? String, "0.4")
        XCTAssertEqual(StudioFilamentCommand.selectFlowProfile(.init(amsID: 1, slotID: 2), caliIndex: -1, filamentID: "GFA00",
            nozzleDiameter: 0.4)["tray_id"] as? Int, 6)

        let load = StudioFilamentCommand.load(.init(amsID: 1, slotID: 2), currentTemperature: 220, targetTemperature: 250)
        XCTAssertEqual(load["command"] as? String, "ams_change_filament")
        XCTAssertEqual(load["target"] as? Int, 6); XCTAssertEqual(load["slot_id"] as? Int, 2)
        XCTAssertEqual(load["curr_temp"] as? Int, 220); XCTAssertEqual(load["tar_temp"] as? Int, 250)
        XCTAssertEqual(StudioFilamentCommand.load(ht, currentTemperature: -1, targetTemperature: 245)["target"] as? Int, 128)
        XCTAssertEqual(StudioFilamentCommand.load(.init(amsID: 255, slotID: 0), currentTemperature: -1, targetTemperature: 220)["target"] as? Int, 255)
        let unload = StudioFilamentCommand.unload(.init(amsID: 0, slotID: 1))
        XCTAssertEqual(unload["target"] as? Int, 255); XCTAssertEqual(unload["slot_id"] as? Int, 255)
        XCTAssertEqual(unload["curr_temp"] as? Int, 210); XCTAssertEqual(unload["tar_temp"] as? Int, 210)

        XCTAssertEqual(StudioFilamentCommand.control(.abort)["param"] as? String, "abort")
        XCTAssertEqual(StudioFilamentCommand.readRFID(ht)["ams_id"] as? Int, 128)
        let settings = StudioFilamentCommand.amsSettings(powerOnRead: false, insertRead: true, remainingEstimate: true)
        XCTAssertEqual(settings["ams_id"] as? Int, -1); XCTAssertEqual(settings["startup_read_option"] as? Bool, false)
        XCTAssertEqual(settings["tray_read_option"] as? Bool, true); XCTAssertEqual(settings["calibrate_remain_flag"] as? Bool, true)
        XCTAssertEqual(StudioFilamentCommand.autoRefill(true)["auto_switch_filament"] as? Bool, true)

        let dry = try StudioFilamentCommand.startDrying(amsID: 128, typeCode: 4, filamentType: "PETG", temperature: 80,
                                                        hours: 8, rotateSpools: true, coolingTemperature: 70)
        XCTAssertEqual(dry["mode"] as? Int, 1); XCTAssertEqual(dry["temp"] as? Int, 80); XCTAssertEqual(dry["duration"] as? Int, 8)
        XCTAssertEqual(dry["rotate_tray"] as? Bool, true); XCTAssertEqual(dry["cooling_temp"] as? Int, 70)
        XCTAssertEqual(dry["humidity"] as? Int, 0); XCTAssertEqual(dry["close_power_conflict"] as? Bool, false)
        XCTAssertThrowsError(try StudioFilamentCommand.startDrying(amsID: 0, typeCode: 3, filamentType: "PETG", temperature: 70,
                                                                   hours: 8, rotateSpools: false, coolingTemperature: 50),
                             "AMS 2 Pro stops at 65 °C")
        XCTAssertThrowsError(try StudioFilamentCommand.startDrying(amsID: 0, typeCode: 3, filamentType: "PLA", temperature: 50,
                                                                   hours: 25, rotateSpools: false, coolingTemperature: 50))
        XCTAssertEqual(StudioFilamentCommand.stopDrying(amsID: 128)["mode"] as? Int, 0)
    }

    func testCommandsPassTheCodecAllowlistOnly() throws {
        let fields = StudioFilamentCommand.control(.resume)
        var body = fields; body["sequence_id"] = "30001"
        let json = try JSONSerialization.data(withJSONObject: ["print": body])
        let packet = try StudioMQTTCodec.appPrinterCommand(serial: "01P00A000000001", json: json)
        XCTAssertEqual(packet.first, 0x30, "QoS 0 publish")
        XCTAssertTrue(packet.range(of: Data("device/01P00A000000001/request".utf8)) != nil)
        XCTAssertTrue(packet.suffix(json.count) == json)
        // The shared codec (also compiled by the Mac helper) stays print-only.
        XCTAssertThrowsError(try StudioMQTTCodec.printerCommand(serial: "01P00A000000001", json: json))
        // Never allowed: asking the printer for its access code.
        let other = try JSONSerialization.data(withJSONObject: ["system": ["command": "get_access_code", "sequence_id": "30002"]])
        XCTAssertThrowsError(try StudioMQTTCodec.appPrinterCommand(serial: "01P00A000000001", json: other))
        // A print command framed by either path is byte-identical.
        let print = try JSONSerialization.data(withJSONObject: ["print": ["command": "get_auto_nozzle_mapping", "sequence_id": "30003"]])
        XCTAssertEqual(try StudioMQTTCodec.appPrinterCommand(serial: "01P00A000000001", json: print),
                       try StudioMQTTCodec.printerCommand(serial: "01P00A000000001", json: print))
    }

    func testPrinterRefusalsReadLikeBambuStudio() {
        XCTAssertEqual(StudioFilamentCommandError.refusal(["command": "ams_change_filament", "errno": -2, "soft_temp": 40]),
            .refused("The chamber is too hot for this filament, which may soften it. Wait until the chamber is below 40 °C. You can open the front door or turn on fans to cool it."))
        XCTAssertEqual(StudioFilamentCommandError.refusal(["command": "ams_change_filament", "errno": -4, "soft_temp": 45]),
            .refused("The AMS is too hot for this filament. Wait until the AMS is below 45 °C."))
        XCTAssertEqual(StudioFilamentCommandError.refusal(["command": "ams_filament_setting", "err_code": 0x0502_4001]),
            .refused("The printer refused the command (0502-4001)."))
        XCTAssertNil(StudioFilamentCommandError.refusal(["command": "ams_control", "result": "success"]))
        XCTAssertNotNil(StudioFilamentCommandError.refusal(["command": "ams_control", "result": "fail", "reason": "busy"]))
    }

    @MainActor
    func testFlowProfilesParseAndLabelLikeBambuStudio() throws {
        let profiles = try XCTUnwrap(StudioFlowProfile.parse(reply: ["filaments": StudioFilamentUIFixture.flowProfiles + [
            ["cali_idx": 9, "filament_id": "GFA00", "name": "bad", "k_value": 12, "extruder_id": 0]]]))
        XCTAssertEqual(profiles.count, 4, "k outside 0...10 is dropped")
        XCTAssertEqual(profiles.map(\.label), ["R | PLA Basic HF test", "R | PLA Matte", "3 | PLA Matte rack", "L | PETG HF"])
        XCTAssertEqual(profiles[0].k, 0.018, accuracy: 0.0001)
        XCTAssertEqual(profiles[0].flowName, "High Flow")
        XCTAssertNil(StudioFlowProfile.parse(reply: ["result": "fail", "reason": "no data"]))
    }

    func testFilamentChoicesComeFromSystemPresets() {
        let preset = StudioPreset(name: "Bambu PLA Basic @BBL H2C", alias: "Bambu PLA Basic", compatible: true, system: true,
            filamentVendor: "Bambu Lab", filamentType: "PLA", filamentID: "GFA00", settingID: "GFSA00_10",
            device: ["nozzle_temperature_range_low": "190", "nozzle_temperature_range_high": "230",
                     "default_filament_colour": "\"#FFFFFF\";\"#000000\"",
                     "filament_dev_ams_drying_temperature": "55,65,45,45", "filament_dev_ams_drying_time": "8,6,12,12",
                     "filament_dev_ams_drying_heat_distortion_temperature": "45", "filament_dev_drying_softening_temperature": "50"])
        let duplicate = StudioPreset(name: "Bambu PLA Basic @BBL H2C 0.6 nozzle", alias: "Bambu PLA Basic", compatible: true, system: true,
            filamentType: "PLA", filamentID: "GFA00", device: ["nozzle_temperature_range_low": "190", "nozzle_temperature_range_high": "230"])
        let user = StudioPreset(name: "My PLA", alias: "", compatible: true, system: false, filamentType: "PLA", filamentID: "P1234567",
            device: ["nozzle_temperature_range_low": "200", "nozzle_temperature_range_high": "220"])
        let choices = StudioFilamentChoice.choices(from: [preset, duplicate, user])
        XCTAssertEqual(choices.map(\.filamentID), ["GFA00"], "One per filament_id, system presets only")
        let choice = choices[0]
        XCTAssertEqual(choice.name, "Bambu PLA Basic")
        XCTAssertEqual(choice.temperatureMin, 190); XCTAssertEqual(choice.temperatureMax, 230); XCTAssertEqual(choice.temperatureMidpoint, 210)
        XCTAssertEqual(choice.colors, ["FFFFFFFF", "000000FF"])
        XCTAssertEqual(choice.dryingDefaults(typeCode: 3)?.temperature, 55)
        XCTAssertEqual(choice.dryingDefaults(typeCode: 4)?.hours, 6)
        XCTAssertEqual(choice.heatDistortionTemperature, 45)
    }

    func testInheritedCustomNamesFindTheirBaseWithoutChangingPrinterIdentity() throws {
        let base = StudioPreset(name: "Generic PLA @BBL H2C", alias: "Generic PLA", compatible: true, system: true,
            filamentVendor: "Generic", filamentType: "PLA", filamentID: "GFL99", settingID: "GFSL99",
            device: ["nozzle_temperature_range_low": "190", "nozzle_temperature_range_high": "230"])
        let custom = StudioPreset(name: "My SUNLU PLA", alias: "", compatible: true, system: false,
            filamentVendor: "SUNLU", filamentType: "PLA", filamentID: "GFL99", settingID: "custom-setting",
            inherits: base.name, device: ["nozzle_temperature_range_low": "205", "nozzle_temperature_range_high": "215"],
            origin: .user)
        let incompatible = StudioPreset(name: "Other printer's PLA", alias: "", compatible: false, system: false,
            filamentType: "PLA", filamentID: "GFL99", inherits: base.name, origin: .user)
        let choices = StudioFilamentChoice.choices(from: [custom, incompatible, base])
        let choice = try XCTUnwrap(choices.first)
        XCTAssertEqual(choices.count, 1, "An inherited custom name is not a new firmware filament")
        XCTAssertEqual(choice.projectPresetNames, ["My SUNLU PLA"])
        XCTAssertTrue(choice.matches("sunlu"), "Search finds the owner's custom profile beside its base")
        XCTAssertFalse(choice.matches("Other printer"), "Incompatible profiles never become associations")
        XCTAssertEqual(choice.name, "Generic PLA")
        XCTAssertEqual(choice.settingID, "GFSL99")
        XCTAssertEqual(choice.temperatureMin, 190)
        XCTAssertEqual(choice.temperatureMax, 230)
        let command = try StudioFilamentCommand.setSlot(.init(amsID: 0, slotID: 0), filamentID: choice.filamentID,
            settingID: choice.settingID, type: choice.trayType, color: "FFFFFFFF", colors: [], colorType: 2,
            temperatureMin: choice.temperatureMin, temperatureMax: choice.temperatureMax, multiColor: false)
        XCTAssertEqual(command["tray_info_idx"] as? String, "GFL99")
        XCTAssertEqual(command["setting_id"] as? String, "GFSL99")
        XCTAssertEqual(command["nozzle_temp_min"] as? Int, 190)
    }

    func testDistinctUserRootRequiresPrinterSupportAndKeepsExactIDs() throws {
        let root = StudioPreset(name: "Imported custom PLA", alias: "", compatible: true, system: false,
            filamentVendor: "Owner", filamentType: "PLA", filamentID: "P1234567", settingID: "owner-setting",
            device: ["nozzle_temperature_range_low": "200", "nozzle_temperature_range_high": "220"],
            origin: .user, isRoot: true)
        let incompatible = StudioPreset(name: "X1C-only custom PLA", alias: "", compatible: false, system: false,
            filamentType: "PLA", filamentID: "P2345678", device: root.device, origin: .user, isRoot: true)
        XCTAssertTrue(StudioFilamentChoice.choices(from: [root]).isEmpty)
        let choices = StudioFilamentChoice.choices(from: [root, incompatible], physicalExtruderMap: [1, 0], supportsUserPresets: true)
        let choice = try XCTUnwrap(choices.first)
        XCTAssertEqual(choices.count, 1, "User support never overrides printer compatibility")
        XCTAssertTrue(choice.isUserPreset)
        XCTAssertEqual(choice.filamentID, "P1234567")
        XCTAssertEqual(choice.settingID, "owner-setting")
        XCTAssertEqual(choice.physicalExtruderMap, [1, 0])
    }

    func testUserFilamentCapabilityUsesReportedDesktopFlags() {
        XCTAssertFalse(StudioFilamentPresetSupport.reported(in: [:]))
        XCTAssertFalse(StudioFilamentPresetSupport.reported(in: ["home_flag": "0"]))
        XCTAssertTrue(StudioFilamentPresetSupport.reported(in: ["home_flag": "4194304"]))
        XCTAssertTrue(StudioFilamentPresetSupport.reported(in: ["home_flag": "-2143289344"]))
        XCTAssertTrue(StudioFilamentPresetSupport.reported(in: ["cfg": "0", "fun": "800", "aux": "0", "stat": "0"]))
        XCTAssertFalse(StudioFilamentPresetSupport.reported(in: ["cfg": "0", "fun": "0", "aux": "0", "stat": "0", "home_flag": "4194304"]),
                       "New-protocol support takes precedence over an older flag")
        XCTAssertFalse(StudioFilamentPresetSupport.reported(in: ["cfg": "0", "fun": "invalid", "aux": "0", "stat": "0"]))
    }

    func testUserPresetCannotReplaceBaseIdentityOrIntroduceInvalidTemperatures() throws {
        let base = StudioPreset(name: "Generic PLA", alias: "", compatible: true, system: true,
            filamentType: "PLA", filamentID: "GFL99", settingID: "base-setting",
            device: ["nozzle_temperature_range_low": "190", "nozzle_temperature_range_high": "230"])
        let collision = StudioPreset(name: "Conflicting imported root", alias: "", compatible: true, system: false,
            filamentType: "PLA", filamentID: "GFL99", settingID: "other-setting", device: base.device,
            origin: .user, isRoot: true)
        let invalid = StudioPreset(name: "Invalid temperature", alias: "", compatible: true, system: false,
            filamentType: "PLA", filamentID: "P3456789",
            device: ["nozzle_temperature_range_low": "200", "nozzle_temperature_range_high": "inf"],
            origin: .user, isRoot: true)
        let choices = StudioFilamentChoice.choices(from: [collision, invalid, base], supportsUserPresets: true)
        XCTAssertEqual(choices.count, 1)
        XCTAssertEqual(try XCTUnwrap(choices.first).settingID, "base-setting")
    }

    func testDeviceFilamentProfileUsesReportedPrinterAndNozzleOrFailsClosed() {
        let h2c = StudioPreset(name: "H2C 0.4", alias: "", compatible: true, system: true,
            printerModel: "Bambu Lab H2C", nozzleDiameters: [0.4, 0.4])
        let x1c = StudioPreset(name: "X1C 0.4", alias: "", compatible: true, system: true,
            printerModel: "Bambu Lab X1 Carbon", nozzleDiameters: [0.4])
        let x1c06 = StudioPreset(name: "X1C 0.6", alias: "", compatible: true, system: true,
            printerModel: "Bambu Lab X1 Carbon", nozzleDiameters: [0.6])
        let printers = [h2c, x1c, x1c06]
        func name(_ code: String) -> String? {
            ["O1C2": "Bambu Lab H2C", "BL-P001": "Bambu Lab X1 Carbon"][code]
        }
        func nozzle(_ diameter: Double) -> StudioPrinterNozzle {
            .init(id: nil, position: nil, location: nil, diameter: diameter, type: nil, status: nil,
                  filamentID: nil, color: nil, wear: nil)
        }
        var snapshot = StudioPrinterSnapshot()
        snapshot.printerModel = "BL-P001"
        snapshot.nozzles = [nozzle(0.4)]
        XCTAssertEqual(StudioFilamentPrinterProfile.resolve(snapshot: snapshot, printers: printers, modelNameForCode: name), x1c.name)
        snapshot.nozzles = [nozzle(0.6)]
        XCTAssertEqual(StudioFilamentPrinterProfile.resolve(snapshot: snapshot, printers: printers, modelNameForCode: name), x1c06.name)
        snapshot.printerModel = "future-unknown"
        snapshot.productName = "Bambu Lab H2C"
        XCTAssertNil(StudioFilamentPrinterProfile.resolve(snapshot: snapshot, printers: printers, modelNameForCode: name),
                     "A conflicting OTA name cannot turn an unknown printer into H2C")
        snapshot.printerModel = nil
        snapshot.nozzles = [nozzle(0.4)]
        XCTAssertEqual(StudioFilamentPrinterProfile.resolve(snapshot: snapshot, printers: printers, modelNameForCode: name), h2c.name)
        XCTAssertNil(StudioFilamentPrinterProfile.resolve(snapshot: snapshot, printers: printers + [h2c], modelNameForCode: name),
                     "Ambiguous printer presets must not choose the first one")
        snapshot.nozzles = []
        XCTAssertNil(StudioFilamentPrinterProfile.resolve(snapshot: snapshot, printers: printers, modelNameForCode: name))
        XCTAssertNil(StudioFilamentPrinterProfile.resolve(snapshot: nil, printers: printers, modelNameForCode: name))
    }

    func testBlacklistRulesForH2C() {
        let ams = StudioFilamentSlot(amsID: 0, slotID: 0), ext = StudioFilamentSlot(amsID: 255, slotID: 0)
        XCTAssertTrue(StudioFilamentRules.check(type: "TPU", vendor: "Bambu Lab", name: "Bambu TPU 95A", slot: ams).contains { $0.prohibited })
        XCTAssertFalse(StudioFilamentRules.check(type: "TPU", vendor: "Bambu Lab", name: "Bambu TPU 95A", slot: ext).contains { $0.prohibited })
        XCTAssertTrue(StudioFilamentRules.check(type: "PET-CF", vendor: "Bambu Lab", name: "Bambu PET-CF", slot: ams).contains { $0.prohibited })
        XCTAssertEqual(StudioFilamentRules.check(type: "PLA", vendor: "Bambu Lab", name: "Bambu PLA Basic", slot: ams), [])
        XCTAssertFalse(StudioFilamentRules.check(type: "PA6-CF", vendor: "Generic", name: "Generic PA6-CF", slot: ams).isEmpty)
    }

    @MainActor
    func testPerExtruderPrintabilityAndPromptsFollowBambuStudio() throws {
        var snapshot = try fixtureSnapshot()
        // H2C physical_extruder_map [1, 0]: logical 0 is the left (physical 1) extruder.
        var leftOnly = StudioFilamentChoice(filamentID: "GFU02", settingID: "", name: "Bambu TPU for AMS", vendor: "Bambu Lab",
                                            type: "TPU-AMS", temperatureMin: 220, temperatureMax: 240)
        leftOnly.physicalExtruderMap = [1, 0]; leftOnly.printable = 0b01
        XCTAssertEqual(leftOnly.extruderLevel(physicalID: 1), 0)
        XCTAssertEqual(leftOnly.extruderLevel(physicalID: 0), 1)
        let right = StudioFilamentRules.check(leftOnly, slot: .init(amsID: 0, slotID: 2), snapshot: snapshot)
        XCTAssertEqual(right.first, .init(prohibited: true, text: "Bambu TPU for AMS is not supported by the right extruder."))
        XCTAssertFalse(StudioFilamentRules.check(leftOnly, slot: .init(amsID: 128, slotID: 0), snapshot: snapshot).contains { $0.prohibited })
        var warned = leftOnly; warned.printable = 0b11; warned.extruderCompatibility = 3 << 3
        XCTAssertEqual(warned.extruderLevel(physicalID: 0), 3, "Logical 1 = physical right uses bits 3...5")
        XCTAssertTrue(StudioFilamentRules.check(warned, slot: .init(amsID: 0, slotID: 2), snapshot: snapshot)
            .contains { !$0.prohibited && $0.text.contains("may print less well") })

        XCTAssertNil(snapshot.filamentChangePrompt)
        snapshot.printError = 0x07FE8007
        XCTAssertEqual(snapshot.filamentChangePrompt, .confirmExtruded(extruderID: 1))
        snapshot.printError = 0x07FFC006
        XCTAssertEqual(snapshot.filamentChangePrompt, .feedExternal(extruderID: 0))
        XCTAssertFalse(snapshot.resumeBlockedOnPrinter)
        snapshot.jobAttribute = 2 << 4
        XCTAssertTrue(snapshot.resumeBlockedOnPrinter)

        XCTAssertEqual(snapshot.mountedNozzle(extruderID: 0)?.flowName, "Standard")
        XCTAssertFalse(snapshot.nozzleFlowUnset(for: .init(amsID: 0, slotID: 0)))
        XCTAssertNil(snapshot.loadBlock(for: .init(amsID: 254, slotID: 0)), "Ext-L TPU can load into the empty left nozzle")
        snapshot.reportedFlags["aux"] = "20000000"
        XCTAssertTrue(snapshot.hasFilamentTrackSwitch)
        XCTAssertNotNil(snapshot.loadBlock(for: .init(amsID: 0, slotID: 0)), "Track-switch loads go through the printer")
    }

    func testSupportFilamentTrayTypeAndDryingWithoutStatusBits() {
        let support = StudioPreset(name: "Bambu Support For PLA @BBL H2C", alias: "Bambu Support For PLA", compatible: true,
            system: true, filamentVendor: "Bambu Lab", filamentType: "PLA", filamentID: "GFS02",
            device: ["nozzle_temperature_range_low": "190", "nozzle_temperature_range_high": "240", "tray_type": "PLA-S",
                     "filament_printable": "3", "filament_extruder_compatibility": "0"])
        let choice = StudioFilamentChoice.choices(from: [support], physicalExtruderMap: [1, 0])[0]
        XCTAssertEqual(choice.trayType, "PLA-S", "Bambu sends get_filament_type for support filaments")
        XCTAssertEqual(choice.type, "PLA")
        XCTAssertEqual(choice.extruderLevel(physicalID: 0), 0)
        let unit = StudioPrinterAMS(id: "0", typeCode: 3, boundExtruderID: 0, rawInfo: "3", temperature: 40, humidityPercent: 20,
                                    humidityLevel: nil, remainingDryMinutes: 90, dryingState: nil, trays: [], traysReported: true)
        XCTAssertEqual(StudioDevicePresentation.dryingStatus(unit)?.hasPrefix("Drying"), true,
                       "Without fun2 bit 5 Bambu infers drying from dry_time")
    }

    @MainActor
    func testRawGcodeIsLimitedToTheControlsPanelLines() async throws {
        let store = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), modelHistory: .fixture(session: UUID()))
        do {
            _ = try await store.sendControlCommand(["command": "gcode_line", "param": "G1 X100\n"])
            XCTFail("Arbitrary G-code must be refused")
        } catch { XCTAssertEqual(error as? StudioLANCommandError, .sendFailed) }
        XCTAssertTrue(StudioPrintControlCommand.allowedGcode.contains(StudioPrintControlCommand.homeGcode(printing: false)))
        XCTAssertFalse(StudioPrintControlCommand.allowedGcode.contains("M104 S400\n"))
    }

    func testSlotNamesAndIndices() {
        XCTAssertEqual(StudioFilamentSlot(amsID: 0, slotID: 0).name(), "A1")
        XCTAssertEqual(StudioFilamentSlot(amsID: 3, slotID: 3).name(), "D4")
        XCTAssertEqual(StudioFilamentSlot(amsID: 3, slotID: 3).trayIndex, 15)
        XCTAssertEqual(StudioFilamentSlot(amsID: 129, slotID: 0).name(), "HT-B")
        XCTAssertEqual(StudioFilamentSlot(amsID: 255, slotID: 0).name(externalCount: 1), "Ext")
        XCTAssertEqual(StudioFilamentSlot(amsID: 254, slotID: 0).settingTrayID, 254)
        XCTAssertEqual(StudioFilamentCommand.diameterText(0.4), "0.4")
        XCTAssertEqual(StudioFilamentCommand.diameterText(0.5), "0")
    }

    // MARK: Remaining filament when sending (Bambu Studio's CheckWarningFilamentRemain)

    private func remainSnapshot(grams: [Double?], accurate: Bool = true, detection: Bool? = true) -> StudioPrinterSnapshot {
        var snapshot = StudioPrinterSnapshot()
        let trays = grams.enumerated().map { index, left -> StudioPrinterTray in
            StudioPrinterTray(id: String(index), amsID: "0", material: "PLA", color: "FFFFFFFF", filamentID: "GFA00",
                              presetID: nil, remainingPercent: nil, remainingGrams: left)
        }
        var unit = StudioPrinterAMS(id: "0", typeCode: 1, boundExtruderID: 0, rawInfo: nil, temperature: nil, humidityPercent: nil,
                                    humidityLevel: nil, remainingDryMinutes: nil, dryingState: nil, trays: trays, traysReported: true)
        unit.remainingEstimateVersion = accurate ? 1 : 0
        snapshot.ams = [unit]
        snapshot.remainingDetectionEnabled = detection
        return snapshot
    }

    private func remainFilament(_ index: Int, slot: Int?) -> StudioBridgePrintFilament {
        StudioBridgePrintFilament(index: index, presetName: "PLA", material: "PLA", filamentID: "GFA00", color: "#FFFFFF", extruder: 1,
            slot: slot.map { StudioBridgePrintSlot(amsID: 0, slotID: $0, material: "PLA", color: "#FFFFFF", filamentID: "GFA00", extruder: 1) })
    }

    func testRemainingFilamentCheckFollowsTheDesktopRule() {
        typealias Check = StudioFilamentRemainCheck
        let filaments = [remainFilament(0, slot: 0), remainFilament(1, slot: 1)]
        // Slot A1 has 80 g for 120 g; slot A2 has plenty.
        let short = Check.shortfalls(filaments: filaments, usedGrams: [0: 120, 1: 30], snapshot: remainSnapshot(grams: [80, 900, nil, nil]))
        XCTAssertEqual(short, [.init(slots: [StudioFilamentSlot(amsID: 0, slotID: 0)], filaments: [0], neededGrams: 120, remainingGrams: 80)])
        XCTAssertEqual(Check.caption(short[0]), "This spool may run out: the print needs about 120 g and about 80 g is left.")
        // Within the desktop's 5 % tolerance there is no note.
        XCTAssertTrue(Check.shortfalls(filaments: filaments, usedGrams: [0: 100, 1: 30], snapshot: remainSnapshot(grams: [95, 900])).isEmpty)
        XCTAssertFalse(Check.shortfalls(filaments: filaments, usedGrams: [0: 100, 1: 30], snapshot: remainSnapshot(grams: [94, 900])).isEmpty)
        // Two project filaments on one slot count together.
        let shared = [remainFilament(0, slot: 0), remainFilament(1, slot: 0)]
        XCTAssertEqual(Check.shortfalls(filaments: shared, usedGrams: [0: 60, 1: 60], snapshot: remainSnapshot(grams: [100])).first?.filaments, [0, 1])
        // No accurate amounts, detection off, an unreported spool or an unmapped filament: nothing is claimed.
        XCTAssertTrue(Check.shortfalls(filaments: filaments, usedGrams: [0: 120], snapshot: remainSnapshot(grams: [80, 900], accurate: false)).isEmpty)
        XCTAssertTrue(Check.shortfalls(filaments: filaments, usedGrams: [0: 120], snapshot: remainSnapshot(grams: [80, 900], detection: false)).isEmpty)
        XCTAssertTrue(Check.shortfalls(filaments: filaments, usedGrams: [0: 120], snapshot: remainSnapshot(grams: [80, 900], detection: nil)).isEmpty)
        XCTAssertTrue(Check.shortfalls(filaments: filaments, usedGrams: [0: 120], snapshot: remainSnapshot(grams: [nil, 900])).isEmpty)
        XCTAssertTrue(Check.shortfalls(filaments: [remainFilament(0, slot: nil)], usedGrams: [0: 120], snapshot: remainSnapshot(grams: [80])).isEmpty)
        XCTAssertTrue(Check.shortfalls(filaments: filaments, usedGrams: [0: 120], snapshot: nil).isEmpty)
    }

    func testRemainingFilamentCountsAnAutoRefillGroupTogether() {
        typealias Check = StudioFilamentRemainCheck
        func snapshot(_ grams: [Double?], refill: Bool) -> StudioPrinterSnapshot {
            var result = remainSnapshot(grams: grams)
            result.autoRefillEnabled = refill
            // filam_bak: trays A1 and A2 (bits 0 and 1) back each other up.
            result.extruders = [StudioPrinterExtruder(id: 0, side: nil, temperature: nil, targetTemperature: nil, currentNozzleID: nil,
                                                      currentAMS: nil, rawInfo: nil, rawState: nil, backupGroups: [0b11])]
            return result
        }
        let filaments = [remainFilament(0, slot: 0)]
        // 80 g in A1 and 100 g in its backup cover 120 g.
        XCTAssertTrue(Check.shortfalls(filaments: filaments, usedGrams: [0: 120], snapshot: snapshot([80, 100], refill: true)).isEmpty)
        // Without auto-refill the backup does not count.
        XCTAssertEqual(Check.shortfalls(filaments: filaments, usedGrams: [0: 120], snapshot: snapshot([80, 100], refill: false)).first?.remainingGrams, 80)
        // A group that is still short is named whole.
        let short = Check.shortfalls(filaments: filaments, usedGrams: [0: 300], snapshot: snapshot([80, 100], refill: true))
        XCTAssertEqual(short.first?.slots, [StudioFilamentSlot(amsID: 0, slotID: 0), StudioFilamentSlot(amsID: 0, slotID: 1)])
        XCTAssertEqual(short.first?.remainingGrams, 180)
        XCTAssertEqual(short.first.map(Check.caption),
                       "This spool and its auto-refill spools may run out: the print needs about 300 g and about 180 g is left.")
        // The printer's grams come first; spool weight times percent is the fallback.
        var tray = StudioPrinterTray(id: "0", amsID: "0", material: "PLA", color: nil, filamentID: nil, presetID: nil,
                                     remainingPercent: 45, remainingGrams: nil)
        XCTAssertNil(Check.remainingGrams(tray))
        tray.weight = 1000
        XCTAssertEqual(Check.remainingGrams(tray), 450)
        tray.remainingGrams = 512
        XCTAssertEqual(Check.remainingGrams(tray), 512)
    }

    // MARK: Slot editor: "Done" never throws away a pick (UX backlog batch 10)

    private func editorTray(filamentID: String? = "GFA00", color: String = "FF0000FF", colors: [String] = []) -> StudioPrinterTray {
        var tray = StudioPrinterTray(id: "0", amsID: "0", material: "PLA", color: color, filamentID: filamentID,
                                     presetID: nil, remainingPercent: nil, remainingGrams: nil)
        tray.colors = colors
        return tray
    }

    func testSlotEditorSeesAPickedPresetOrColourAsUnsaved() {
        let tray = editorTray()
        let start = StudioFilamentSlotEdit.initialColors(tray: tray, multiColorAllowed: false)
        XCTAssertEqual(start.colors, ["FF0000FF"]); XCTAssertEqual(start.type, 2)
        func changed(_ choice: String?, _ colors: [String], type: Int = 2, multi: Bool = false) -> Bool {
            StudioFilamentSlotEdit.hasUnsavedChange(tray: tray, choiceID: choice, colors: colors, colorType: type, multiColorAllowed: multi)
        }
        XCTAssertFalse(changed(nil, start.colors), "Nothing picked: a plain Done")
        XCTAssertFalse(changed("GFA00", start.colors), "The slot's own preset")
        XCTAssertFalse(changed("GFA00", ["ff0000"]), "The same colour in another spelling")
        XCTAssertTrue(changed("GFG00", start.colors), "A new filament")
        XCTAssertTrue(changed("GFA00", ["00FF00FF"]), "A new colour")
        XCTAssertFalse(changed(nil, []), "No colour chosen yet")
        let empty = StudioPrinterTray(id: "1", amsID: "0", material: nil, color: nil, filamentID: nil,
                                      presetID: nil, remainingPercent: nil, remainingGrams: nil)
        XCTAssertTrue(StudioFilamentSlotEdit.hasUnsavedChange(tray: empty, choiceID: "GFA00", colors: ["FFFFFFFF"], colorType: 2,
                                                             multiColorAllowed: false), "Setting up an empty slot")
        let multi = editorTray(colors: ["FF0000FF", "0000FFFF"])
        let multiStart = StudioFilamentSlotEdit.initialColors(tray: multi, multiColorAllowed: true)
        XCTAssertEqual(multiStart.colors.count, 2)
        XCTAssertFalse(StudioFilamentSlotEdit.hasUnsavedChange(tray: multi, choiceID: nil, colors: multiStart.colors,
                                                              colorType: multiStart.type, multiColorAllowed: true))
        XCTAssertTrue(StudioFilamentSlotEdit.hasUnsavedChange(tray: multi, choiceID: nil, colors: multiStart.colors,
                                                             colorType: multiStart.type == 0 ? 1 : 0, multiColorAllowed: true),
                      "Gradient versus multi-colour is a change")
    }

    /// The menu bar commands compare by what is available, not by closure
    /// identity, so a workspace redraw doesn't rebuild them (project menu tap).
    func testDocumentCommandsCompareByAvailability() {
        let a = StudioDocumentActions(open: {}, save: nil, prepare: {}, preview: {}, device: {})
        let b = StudioDocumentActions(open: {}, save: nil, prepare: {}, preview: {}, device: {})
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, StudioDocumentActions(open: {}, save: {}, prepare: {}, preview: {}, device: {}))
        XCTAssertNotEqual(a, StudioDocumentActions())
    }

    // MARK: Redesign E2 quick actions

    @MainActor
    func testQuickLoadAndUnloadUseTheSlotSheetChecksAndCommands() throws {
        let snapshot = try fixtureSnapshot()
        // Blocks are the same texts as the slot sheet's (loadBlock / unloadBlock).
        for slot in [StudioFilamentSlot(amsID: 0, slotID: 1), .init(amsID: 0, slotID: 3), .init(amsID: 255, slotID: 0)] {
            guard case .failure(let block) = StudioFilamentQuickActions.fields(.load, slot: slot, snapshot: snapshot) else {
                return XCTFail("\(slot.name()) should not load")
            }
            XCTAssertEqual(block.text, snapshot.loadBlock(for: slot))
        }
        guard case .failure(let unloadBlock) = StudioFilamentQuickActions.fields(.unload, slot: .init(amsID: 0, slotID: 0), snapshot: snapshot) else {
            return XCTFail("A1 is not loaded")
        }
        XCTAssertEqual(unloadBlock.text, snapshot.unloadBlock(for: .init(amsID: 0, slotID: 0)))

        // Commands are StudioFilamentCommand.load / .unload with the sheet's temperature midpoints.
        let a1 = StudioFilamentSlot(amsID: 0, slotID: 0)
        guard case .success(let load) = StudioFilamentQuickActions.fields(.load, slot: a1, snapshot: snapshot) else {
            return XCTFail("A1 loads")
        }
        let temperatures = StudioFilamentQuickActions.loadTemperatures(a1, snapshot: snapshot)
        let expected = StudioFilamentCommand.load(a1, currentTemperature: temperatures.current, targetTemperature: temperatures.target)
        XCTAssertEqual(NSDictionary(dictionary: load), NSDictionary(dictionary: expected))
        XCTAssertEqual(load["command"] as? String, "ams_change_filament")
        XCTAssertEqual(load["target"] as? Int, 0)

        let a2 = StudioFilamentSlot(amsID: 0, slotID: 1)
        guard case .success(let unload) = StudioFilamentQuickActions.fields(.unload, slot: a2, snapshot: snapshot) else {
            return XCTFail("A2 unloads")
        }
        XCTAssertEqual(NSDictionary(dictionary: unload), NSDictionary(dictionary: StudioFilamentCommand.unload(a2)))
        XCTAssertEqual(unload["target"] as? Int, 255)
    }
}


extension StudioFilamentControlTests {
    @MainActor
    func testA2LAutomaticUnloadUsesLoadedPrinterMaterialAndRoute() throws {
        for (material, filament, brand, external, allowed) in [("TPU", "GFU90", "TPU 90A", true, false),
            ("TPU", "GFU00", "TPU 95A HF", true, false),
            ("TPU", "GFU99", "", true, false),
            ("TPU", "", "", true, false),
            ("TPU-AMS", "GFU98", "TPU for AMS", true, false),
            ("", "", "", true, false),
            ("PLA", "GFU90", "PLA", true, false),
            ("TPU", "GFU90", "TPU 90A", false, false),
            ("TPU-AMS", "GFU98", "TPU for AMS", false, true),
            ("TPU-AMS", "GFU02", "Generic TPU for AMS", false, true),
            ("PLA", "GFA00", "PLA Basic", true, true)] {
            var reducer = StudioPrinterTelemetryReducer()
            let snapshot = try XCTUnwrap(try reducer.consume(a2lUnloadReport(material: material, filament: filament, subBrand: brand, external: external)))
            let slot = StudioFilamentSlot(amsID: external ? 255 : 0, slotID: 0)
            XCTAssertTrue(snapshot.extruderHasFilament(0)); XCTAssertEqual(snapshot.loadedSlot(extruderID: 0), slot)
            XCTAssertEqual(snapshot.tray(for: slot)?.material, material)
            switch StudioFilamentQuickActions.fields(.unload, slot: slot, snapshot: snapshot) {
            case .success(let fields):
                XCTAssertTrue(allowed, "\(material)/\(filament)/external=\(external) must not produce automatic unload")
                XCTAssertEqual(fields["command"] as? String, "ams_change_filament")
            case .failure(let reason):
                XCTAssertFalse(allowed, reason.text)
                XCTAssertTrue(reason.text.contains("manual"))
            }
        }
    }

    private func a2lUnloadReport(material: String, filament: String, subBrand: String, external: Bool) throws -> Data {
        let tray: [String: Any] = ["id": external ? "255" : "0", "tray_type": material,
            "tray_info_idx": filament, "tray_sub_brands": subBrand, "tray_color": "FFFFFFFF",
            "nozzle_temp_min": "220", "nozzle_temp_max": "250"]
        let report: [String: Any] = ["command":"push_status", "msg":0, "printer_type":"N9", "gcode_state":"IDLE",
            "cfg":"0", "fun":"c000000000", "aux":"0", "stat":"0", "ams_status":0, "bed_temper":25,
            "device":["extruder":["state":0,"info":[["id":0,"info":2,"snow":external ? 65280 : 0,"star":65535,"temp":25,"hnow":0]]]],
            "ams":["ams_exist_bits":"1","tray_exist_bits":"1","ams":[["id":"0","info":"40000003","tray":external ? [] : [tray]]]],
            "vir_slot":external ? [tray] : []]
        return try JSONSerialization.data(withJSONObject: ["print":report])
    }

}


extension StudioFilamentControlTests {
    @MainActor
    func testA2LUnloadRejectsNoncanonicalAndContradictoryPrinterMaterial() throws {
        for (material, filament, brand, external, nozzle, unit, type, allowed) in [("   ", "", "", true, "", 0, 3, false),
            (" TPU ", "", "", true, "", 0, 3, false),
            ("UNKNOWN", "", "", true, "", 0, 3, false),
            ("ELASTIC_FUTURE", "", "", true, "", 0, 3, false),
            ("PLA", "gfu90", "", true, "", 0, 3, false),
            ("PLA", " GFU00 ", "", true, "", 0, 3, false),
            ("PLA", "GFA00", "TPU 90A", true, "", 0, 3, false),
            ("PLA", "GFA00", "PLA Basic", true, "GFU90", 0, 3, false),
            ("TPU-AMS", "GFU98", "", false, "GFU90", 0, 3, false),
            ("TPU-AMS", "GFU98", "", false, "", 128, 3, false),
            ("TPU-AMS", "GFU98", "", false, "", 0, 4, false),
            ("TPU-AMS", "GFU98", "", false, "", 0, 15, false),
            ("PLA", "GFA00", "PLA Basic", true, "", 0, 3, true),
            ("PETG", "GFG00", "PETG", true, "", 0, 3, true),
            ("ABS", "GFB00", "ABS", false, "", 0, 3, true),
            ("TPU-AMS", "GFU98", "", false, "", 0, 3, true),
            ("TPU-AMS", "GFU02", "", false, "", 128, 4, true)] {
            var reducer = StudioPrinterTelemetryReducer()
            let snapshot = try XCTUnwrap(try reducer.consume(a2lReviewedUnloadReport(material: material, filament: filament, brand: brand, external: external, nozzleFilament: nozzle, unitID: unit, unitType: type)))
            let slot = StudioFilamentSlot(amsID: external ? 255 : unit, slotID: 0)
            XCTAssertTrue(snapshot.extruderHasFilament(0)); XCTAssertEqual(snapshot.loadedSlot(extruderID: 0), slot)
            switch StudioFilamentQuickActions.fields(.unload, slot: slot, snapshot: snapshot) {
            case .success: XCTAssertTrue(allowed, "Unidentified/contradictory reported material or route must not authorize automatic unload")
            case .failure(let reason): XCTAssertFalse(allowed, reason.text)
            }
        }
    }

    private func a2lReviewedUnloadReport(material: String, filament: String, brand: String, external: Bool, nozzleFilament: String, unitID: Int, unitType: Int) throws -> Data {
        let bytes = try a2lUnloadReport(material: material, filament: filament, subBrand: brand, external: external)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var report = try XCTUnwrap(root["print"] as? [String: Any])
        var device = try XCTUnwrap(report["device"] as? [String: Any])
        var extruder = try XCTUnwrap(device["extruder"] as? [String: Any])
        var entries = try XCTUnwrap(extruder["info"] as? [[String: Any]])
        entries[0]["snow"] = external ? 65280 : (unitID << 8)
        extruder["info"] = entries; device["extruder"] = extruder
        if !nozzleFilament.isEmpty { device["nozzle"] = ["info":[["id":0,"diameter":0.4,"type":"HS00","fila_id":nozzleFilament]]] }
        report["device"] = device
        var ams = try XCTUnwrap(report["ams"] as? [String: Any])
        var units = try XCTUnwrap(ams["ams"] as? [[String: Any]])
        units[0]["id"] = String(unitID); units[0]["info"] = String(format: "%08x", 0x40000000 | unitType)
        ams["ams"] = units
        ams["ams_exist_bits"] = unitID == 128 ? "10" : "1"
        ams["tray_exist_bits"] = unitID == 128 ? "10000" : "1"
        report["ams"] = ams; root["print"] = report
        return try JSONSerialization.data(withJSONObject: root)
    }

}
