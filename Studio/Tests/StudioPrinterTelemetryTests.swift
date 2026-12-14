import Foundation
import XCTest
@testable import Studio

final class StudioPrinterTelemetryTests: XCTestCase {
    func testCurrentJobReportPreservesExactIDsAndExplicitFields() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(#"{"print":{"command":"push_status","msg":0,"job_id":9007199254740993,"task_id":"task-1","gcode_file":"cache/stage-123.gcode.3mf","project_id":"0","profile_id":"2","subtask_id":"0","subtask_name":"Benchy","gcode_state":"RUNNING"}}"#.utf8))
        let report = try XCTUnwrap(reducer.latestJobReport)
        XCTAssertEqual(report.messageKind, .full)
        XCTAssertEqual(report.presentFields, Set(StudioPrinterJobReport.Field.allCases))
        XCTAssertEqual(report[.jobID], "9007199254740993")
        XCTAssertEqual(report[.taskID], "task-1"); XCTAssertEqual(report[.gcodeFile], "cache/stage-123.gcode.3mf")
        XCTAssertEqual(report[.projectID], "0"); XCTAssertEqual(report[.profileID], "2"); XCTAssertEqual(report[.subtaskID], "0")
        XCTAssertEqual(report[.jobName], "Benchy"); XCTAssertEqual(report[.state], "RUNNING")
    }
    func testCurrentJobReportNeverPromotesMergedIdentityToNewObservation() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(#"{"print":{"command":"push_status","msg":0,"job_id":123,"subtask_name":"Old print","gcode_state":"FINISH"}}"#.utf8))
        let snapshot = try XCTUnwrap(reducer.consume(Data(#"{"print":{"command":"push_status","msg":1,"bed_temper":25}}"#.utf8)))
        XCTAssertTrue(reducer.acceptedStatusUpdate)
        XCTAssertEqual(snapshot.jobName, "Old print"); XCTAssertEqual(snapshot.state, "FINISH")
        XCTAssertNil(reducer.latestJobReport, "A temperature delta says nothing new about the retained job.")
    }
    func testCurrentJobReportPartialIdentifiersDoNotInheritOtherFields() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(#"{"print":{"command":"push_status","msg":0,"job_id":123,"task_id":"old","gcode_file":"old.gcode","gcode_state":"RUNNING"}}"#.utf8))
        _ = try reducer.consume(Data(#"{"print":{"command":"push_status","msg":1,"task_id":"new"}}"#.utf8))
        let report = try XCTUnwrap(reducer.latestJobReport)
        XCTAssertEqual(report.messageKind, .delta); XCTAssertEqual(report.presentFields, [.taskID])
        XCTAssertEqual(report.values, [.taskID: "new"])
        XCTAssertNil(report[.jobID]); XCTAssertNil(report[.state]); XCTAssertNil(report[.gcodeFile])
    }
    func testCurrentJobReportKeepsNullAndInvalidPresenceWithoutInventedValues() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}"#.utf8))
        _ = try reducer.consume(Data(#"{"print":{"command":"push_status","msg":1,"job_id":true,"task_id":null,"gcode_file":{},"project_id":99,"profile_id":[],"subtask_id":""}}"#.utf8))
        let report = try XCTUnwrap(reducer.latestJobReport)
        XCTAssertEqual(report.presentFields, [.jobID, .taskID, .gcodeFile, .projectID, .profileID, .subtaskID])
        XCTAssertTrue(report.values.isEmpty); XCTAssertNil(report[.state])
    }
    func testCurrentJobReportRejectsFractionalBooleanAndOutOfRangeIDs() throws {
        for token in ["1.5", "1.0", "1e0", "true", "9223372036854775808", #""9223372036854775808""#, #""123junk""#] {
            var reducer = StudioPrinterTelemetryReducer()
            let wire = "{\"print\":{\"command\":\"push_status\",\"msg\":0,\"gcode_state\":\"IDLE\",\"job_id\":" + token + "}}"
            _ = try reducer.consume(Data(wire.utf8))
            let report = try XCTUnwrap(reducer.latestJobReport)
            XCTAssertTrue(report.presentFields.contains(.jobID)); XCTAssertNil(report[.jobID], token)
        }
        for token in ["-1", "0", "9223372036854775807", #""9007199254740993""#] {
            var reducer = StudioPrinterTelemetryReducer()
            let wire = "{\"print\":{\"command\":\"push_status\",\"msg\":0,\"gcode_state\":\"IDLE\",\"job_id\":" + token + "}}"
            _ = try reducer.consume(Data(wire.utf8))
            XCTAssertEqual(reducer.latestJobReport?[.jobID], token.replacingOccurrences(of: "\"", with: ""))
        }
    }
    func testCurrentJobReportBoundsOpaqueLabelsAndNeverFetchesFilenames() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let fields: [String: Any] = ["command":"push_status", "msg":0, "gcode_state":"IDLE", "task_id":String(repeating:"x",count:257),
            "gcode_file": "folder/../opaque.gcode", "project_id":"bad\nvalue", "profile_id":"unicode-طباعة"]
        _ = try reducer.consume(JSONSerialization.data(withJSONObject: ["print":fields]))
        let report = try XCTUnwrap(reducer.latestJobReport)
        XCTAssertNil(report[.taskID]); XCTAssertNil(report[.projectID]); XCTAssertEqual(report[.profileID], "unicode-طباعة")
        XCTAssertEqual(report[.gcodeFile], "folder/../opaque.gcode", "Opaque report text is never opened, fetched or normalized into a local path.")
    }
    func testCurrentJobReportClearsForVersionRepliesResetAndMalformedInput() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let status = Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","job_id":10}}"#.utf8)
        _ = try reducer.consume(status); XCTAssertNotNil(reducer.latestJobReport)
        _ = try reducer.consume(Data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"synthetic"}]}}"#.utf8))
        XCTAssertNil(reducer.latestJobReport); XCTAssertFalse(reducer.acceptedStatusUpdate)
        _ = try reducer.consume(status)
        XCTAssertThrowsError(try reducer.consume(Data("not-json".utf8))); XCTAssertNil(reducer.latestJobReport)
        _ = try reducer.consume(status); reducer.reset()
        XCTAssertNil(reducer.latestJobReport); XCTAssertFalse(reducer.hasFullStatus)
    }
    func testCurrentJobReportIdentityOnlyDoesNotEstablishUsableStatus() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try reducer.consume(Data(#"{"print":{"command":"push_status","msg":0,"job_id":123,"task_id":"only-identity"}}"#.utf8))
        XCTAssertNil(snapshot); XCTAssertFalse(reducer.hasFullStatus); XCTAssertFalse(reducer.acceptedStatusUpdate)
        XCTAssertEqual(reducer.latestJobReport?[.jobID], "123")
        XCTAssertNil(reducer.latestJobReport?[.state])
        XCTAssertThrowsError(try reducer.consume(Data(#"{"print":{"command":"push_status","msg":1,"job_id":124}}"#.utf8)))
        XCTAssertNil(reducer.latestJobReport, "A rejected delta does not become a new identity observation.")
    }

    private func data(_ text: String) -> Data { Data(text.utf8) }

    func testLegacyMixedNumericFormsPreserveUnitsAndUnknownValues() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"printer_type":"C12","dev_name":"Workshop","gcode_state":"FUTURE_STATE","subtask_name":"Bracket","mc_percent":"25.5","mc_remaining_time":42,"layer_num":"8","total_layer_num":40,"bed_temper":59.5,"bed_target_temper":"60","chamber_temper":30,"ctt":"35","nozzle_temper":209,"nozzle_target_temper":"210","nozzle_type":"hardened_steel","nozzle_diameter":"0.4"}}"#)))
        XCTAssertTrue(reducer.hasFullStatus)
        XCTAssertTrue(reducer.acceptedStatusUpdate)
        XCTAssertEqual(snapshot.printerModel, "C12")
        XCTAssertEqual(snapshot.printerName, "Workshop")
        XCTAssertEqual(snapshot.state, "FUTURE_STATE")
        XCTAssertEqual(snapshot.jobName, "Bracket")
        XCTAssertEqual(snapshot.progress, 25.5)
        XCTAssertEqual(snapshot.remainingMinutes, 42, "The wire value is minutes, not seconds.")
        XCTAssertEqual(snapshot.currentLayer, 8)
        XCTAssertEqual(snapshot.totalLayers, 40)
        XCTAssertEqual(snapshot.bedTemperature, 59.5)
        XCTAssertEqual(snapshot.bedTargetTemperature, 60)
        XCTAssertEqual(snapshot.chamberTemperature, 30)
        XCTAssertEqual(snapshot.chamberTargetTemperature, 35)
        XCTAssertEqual(snapshot.extruders.first?.temperature, 209)
        XCTAssertEqual(snapshot.extruders.first?.targetTemperature, 210)
        XCTAssertNil(snapshot.extruders.first?.id, "Legacy fields do not report a physical ID.")
        XCTAssertEqual(snapshot.nozzles.first?.diameter, 0.4)
        XCTAssertFalse(snapshot.amsReported)
        XCTAssertNil(snapshot.firmware)
    }

    func testDeltaNeedsRealFullStatusAndQueryAcknowledgementsDoNotSeedIt() throws {
        var reducer = StudioPrinterTelemetryReducer()
        XCTAssertNil(try reducer.consume(data(#"{"print":{"command":"get_status","msg":0,"gcode_state":"IDLE"}}"#)))
        XCTAssertNil(try reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","result":"success"}}"#)))
        XCTAssertFalse(reducer.hasFullStatus)
        XCTAssertThrowsError(try reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"mc_percent":10}}"#))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .missingFullStatus)
        }
        XCTAssertFalse(reducer.acceptedStatusUpdate)
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","gcode_state":"IDLE"}}"#)))
        XCTAssertEqual(snapshot.state, "IDLE", "A LAN report without msg is full in pinned Studio.")
        XCTAssertTrue(reducer.hasFullStatus)
    }

    func testDeltaRestoresNestedObjectsReplacesArraysAndRemovesInventory() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING","mc_percent":10,"device":{"extruder":{"state":2,"info":[{"id":0,"temp":14418121},{"id":1,"temp":25}]}},"ams":{"ams":[{"id":"0","tray":[{"id":"0","tray_type":"PLA"}]},{"id":"128","tray":[{"id":"3","tray_type":"PETG"}]}]}}}"#))
        let delta = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"mc_percent":11,"device":{"extruder":{"info":[{"id":1,"temp":30}]}},"ams":{"ams":[{"id":"128","tray":[]}]}}}"#)))
        XCTAssertEqual(delta.state, "RUNNING")
        XCTAssertEqual(delta.progress, 11)
        XCTAssertEqual(delta.extruders.count, 1, "Arrays must replace, not merge by index or ID.")
        XCTAssertEqual(delta.extruders.first?.id, 1)
        XCTAssertEqual(delta.extruders.first?.temperature, 30)
        XCTAssertEqual(delta.ams.map(\.id), ["128"])
        XCTAssertTrue(try XCTUnwrap(delta.ams.first).traysReported)
        XCTAssertTrue(try XCTUnwrap(delta.ams.first).trays.isEmpty)
        let removed = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[]}}}"#)))
        XCTAssertTrue(removed.amsReported)
        XCTAssertTrue(removed.ams.isEmpty)
    }

    func testNewFullReplacesRatherThanMergesOldStatusAndResetClearsMetadata() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.02.00.00"}]}}"#))
        _ = try reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING","mc_percent":88,"printer_type":"O1C2","ams":{"ams":[]}}}"#))
        let fresh = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}"#)))
        XCTAssertNil(fresh.progress)
        XCTAssertNil(fresh.printerModel)
        XCTAssertFalse(fresh.amsReported)
        XCTAssertEqual(fresh.firmware, "01.02.00.00", "Version metadata is separate from full status.")
        reducer.reset()
        XCTAssertFalse(reducer.hasFullStatus)
        XCTAssertFalse(reducer.acceptedStatusUpdate)
        XCTAssertThrowsError(try reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"gcode_state":"IDLE"}}"#)))
        let next = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}"#)))
        XCTAssertNil(next.firmware)
    }

    func testVersionBeforeAndAfterStatusDoesNotPretendToBeFreshStatus() throws {
        var reducer = StudioPrinterTelemetryReducer()
        XCTAssertNil(try reducer.consume(data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"1.0"},{"name":"ams/128","sw_ver":"2.0"}]}}"#)))
        XCTAssertFalse(reducer.hasFullStatus)
        XCTAssertFalse(reducer.acceptedStatusUpdate)
        let status = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING","mc_percent":22}}"#)))
        XCTAssertEqual(status.firmware, "1.0")
        XCTAssertEqual(status.firmwareModules["ams/128"], "2.0")
        let version = try XCTUnwrap(reducer.consume(data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"1.1"}]}}"#)))
        XCTAssertFalse(reducer.acceptedStatusUpdate)
        XCTAssertEqual(version.firmware, "1.1")
        XCTAssertEqual(version.progress, 22)
        XCTAssertNil(version.firmwareModules["ams/128"], "A new module array replaces the previous inventory.")
        XCTAssertNil(try reducer.consume(data(#"{"info":{"command":"get_version","result":"fail","module":[]}}"#)))
        XCTAssertFalse(reducer.acceptedStatusUpdate)
    }

    func testH2CKeepsModelAndDistinctIdentityNamespaces() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C","gcode_state":"IDLE","cfg":"0","fun":"1000000000000000","fun2":"100000000000000000020","aux":"0","stat":"0","device":{"connection_type":"lan","type":0,"bed_temp":3932215,"ctc":{"state":1,"info":{"temp":2949155}},"extruder":{"state":2,"info":[{"id":0,"temp":14418121,"snow":32771,"hnow":17},{"id":1,"temp":25,"snow":65535}]},"nozzle":{"info":[{"id":17,"diameter":0.4,"type":"hardened_steel","stat":7,"fila_id":"GFA00","color_m":"FF0000FF","wear":3},{"id":1,"diameter":0.6,"type":"future_nozzle"}]},"holder":{"stat":2,"pos":1}},"ams":{"ams":[{"id":"128","info":"1000000000000000023","temp":"45.5","humidity":"3","humidity_raw":"27","dry_time":19,"tray":[{"id":"3","tray_type":"PETG","tray_color":"00FF00FF","tray_info_idx":"GFG00","setting_id":"user-preset","remain":-1,"remain_g":"123.5"}]}]},"vir_slot":[{"id":65534,"tray_type":"PLA","tray_color":"FFFFFFFF"}]}}"#)))
        XCTAssertEqual(snapshot.printerModel, "O1C", "Do not rewrite reported O1C to the offline O1C2 profile.")
        XCTAssertEqual(snapshot.extruders.map(\.side), ["right", "left"])
        XCTAssertEqual(snapshot.extruders[0].temperature, 201)
        XCTAssertEqual(snapshot.extruders[0].targetTemperature, 220)
        XCTAssertEqual(snapshot.extruders[0].currentNozzleID, 17)
        XCTAssertEqual(snapshot.extruders[0].currentAMS, StudioPrinterSlotReference(amsID: "128", trayID: "3"))
        XCTAssertNil(snapshot.extruders[1].currentAMS)
        XCTAssertEqual(snapshot.bedTemperature, 55)
        XCTAssertEqual(snapshot.bedTargetTemperature, 60)
        XCTAssertEqual(snapshot.chamberTemperature, 35)
        XCTAssertEqual(snapshot.chamberTargetTemperature, 45)
        XCTAssertEqual(snapshot.nozzles[0].id, 17)
        XCTAssertEqual(snapshot.nozzles[0].position, 1)
        XCTAssertEqual(snapshot.nozzles[0].location, "rack")
        XCTAssertEqual(snapshot.nozzles[1].id, 1)
        XCTAssertEqual(snapshot.nozzles[1].location, "extruder")
        XCTAssertEqual(snapshot.nozzles[1].type, "future_nozzle")
        XCTAssertEqual(snapshot.nozzleRackState, 2)
        XCTAssertEqual(snapshot.nozzleRackPosition, 1)
        XCTAssertEqual(snapshot.ams[0].typeCode, 3)
        XCTAssertEqual(snapshot.ams[0].dryingState, 2)
        XCTAssertEqual(snapshot.ams[0].remainingDryMinutes, 19)
        XCTAssertEqual(snapshot.ams[0].humidityPercent, 27)
        XCTAssertEqual(snapshot.ams[0].trays[0].amsID, "128")
        XCTAssertEqual(snapshot.ams[0].trays[0].id, "3")
        XCTAssertEqual(snapshot.ams[0].trays[0].material, "PETG")
        XCTAssertEqual(snapshot.ams[0].trays[0].color, "00FF00FF")
        XCTAssertNil(snapshot.ams[0].trays[0].remainingPercent)
        XCTAssertEqual(snapshot.ams[0].trays[0].remainingGrams, 123.5)
        XCTAssertEqual(snapshot.externalSpools[0].id, "65534", "Preserve the reported external spool ID.")
        XCTAssertNil(snapshot.externalSpools[0].amsID)
        XCTAssertEqual(snapshot.reportedFlags["fun2"], "100000000000000000020")
    }

    func testFullWidthUnsignedFlagsNeverRoundThroughDouble() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","home_flag":18446744073709551615,"flag3":9007199254740993,"ams":{"ams":[{"id":9007199254740993,"info":"fffffffffffffffffffffffffffffe4"}]}}}"#)))
        XCTAssertEqual(snapshot.reportedFlags["home_flag"], "18446744073709551615")
        XCTAssertEqual(snapshot.reportedFlags["flag3"], "9007199254740993")
        XCTAssertEqual(snapshot.ams[0].id, "9007199254740993")
        XCTAssertEqual(snapshot.ams[0].typeCode, 4)
        XCTAssertNil(snapshot.ams[0].dryingState, "A packed info value alone does not establish remote drying support.")
    }

    func testNullAndBadTypesRemainUnknownAndDoNotBecomeZero() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING","mc_percent":20,"nozzle_temper":200,"nozzle_type":"steel","device":{"extruder":{"info":[{"id":0,"temp":25}]},"nozzle":{"info":[{"id":0,"diameter":0.4}]}}}}"#))
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"mc_percent":null,"mc_remaining_time":false,"bed_temper":"bad","bed_target_temper":true,"layer_num":"8.5","device":{"extruder":null,"nozzle":null},"ams":{"ams":[{"id":null,"info":"invalid","temp":null,"tray":[{"id":null,"remain":-1}]}]}}}"#)))
        XCTAssertNil(snapshot.progress)
        XCTAssertNil(snapshot.remainingMinutes)
        XCTAssertNil(snapshot.bedTemperature)
        XCTAssertNil(snapshot.bedTargetTemperature)
        XCTAssertNil(snapshot.currentLayer)
        XCTAssertFalse(snapshot.extrudersReported, "Explicitly null new data must not revive cached legacy fields.")
        XCTAssertFalse(snapshot.nozzlesReported)
        XCTAssertNil(snapshot.ams[0].id)
        XCTAssertNil(snapshot.ams[0].typeCode)
        XCTAssertNil(snapshot.ams[0].temperature)
        XCTAssertNil(snapshot.ams[0].trays[0].id)
        XCTAssertNil(snapshot.ams[0].trays[0].remainingPercent)
    }

    func testUnknownMessagesAndMalformedInputCannotPoisonBaseline() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","mc_percent":30}}"#))
        XCTAssertNil(try reducer.consume(data(#"{"system":{"command":"unknown","new_field":true}}"#)))
        XCTAssertFalse(reducer.acceptedStatusUpdate)
        XCTAssertThrowsError(try reducer.consume(data("{"))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .malformedJSON)
        }
        XCTAssertThrowsError(try reducer.consume(data("[]"))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .invalidEnvelope)
        }
        XCTAssertThrowsError(try reducer.consume(data(#"{"print":{"command":"push_status","msg":2,"mc_percent":99}}"#))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .unsupportedStatusMessage)
        }
        XCTAssertThrowsError(try reducer.consume(data(#"{"print":{"command":"push_status","msg":true}}"#)))
        let next = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"gcode_state":"RUNNING"}}"#)))
        XCTAssertEqual(next.progress, 30)
    }

    func testBoundsRejectOversizeAndDeepTreesButNotBracesInStrings() throws {
        var reducer = StudioPrinterTelemetryReducer()
        XCTAssertThrowsError(try reducer.consume(Data(repeating: 32, count: StudioPrinterTelemetryReducer.maximumMessageBytes + 1))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .messageTooLarge)
        }
        let nested = String(repeating: "[", count: 33) + "0" + String(repeating: "]", count: 33)
        XCTAssertThrowsError(try reducer.consume(data(nested))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .tooDeep)
        }
        let object: [String: Any] = ["print": ["command": "push_status", "msg": 0, "gcode_state": "IDLE", "subtask_name": String(repeating: "{[\\\"", count: 50)]]
        let encoded = try JSONSerialization.data(withJSONObject: object)
        let snapshot = try XCTUnwrap(reducer.consume(encoded))
        XCTAssertNotNil(snapshot.jobName)
    }

    func testProductMetadataNamesPhysicalSidesWithoutInventingHardwareIdentity() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(data(#"{"print":{"command":"push_status","gcode_state":"IDLE","model_id":"project-not-hardware","device":{"extruder":{"state":32770,"info":[{"id":0,"temp":25},{"id":1,"temp":26}]}},"vir_slot":[{"id":"255","remain":0},{"id":"254","remain":0}]}}"#))
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.02.00.00","product_name":"Bambu Lab H2C"},{"name":"n3f/0","product_name":"AMS 2 Pro (1)","sw_ver":"04.00.22.04"}]}}"#)))
        XCTAssertFalse(reducer.acceptedStatusUpdate, "Metadata must not refresh the age of printer status.")
        XCTAssertNil(snapshot.printerModel, "Product metadata and print.model_id cannot supply the hardware ID.")
        XCTAssertEqual(snapshot.productName, "Bambu Lab H2C")
        XCTAssertEqual(snapshot.physicalExtruderCount, 2)
        XCTAssertEqual(snapshot.sideNamingSource, "ota.product_name + extruder.state")
        XCTAssertEqual(snapshot.extruders.map(\.side), ["right", "left"])
        XCTAssertEqual(snapshot.extruders.first?.sideSource, snapshot.sideNamingSource)
        XCTAssertEqual(snapshot.externalSpools.map(\.externalPhysicalExtruderID), [0, 1])
        XCTAssertEqual(snapshot.externalSpools.map(\.side), ["right", "left"])
        XCTAssertEqual(snapshot.firmwareModuleMetadata["n3f/0"]?.productName, "AMS 2 Pro (1)")
        let replaced = try XCTUnwrap(reducer.consume(data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"1.3","product_name":""}]}}"#)))
        XCTAssertNil(replaced.productName)
        XCTAssertNil(replaced.sideNamingSource)
        XCTAssertEqual(replaced.extruders.map(\.side), [nil, nil])
        XCTAssertNil(replaced.firmwareModuleMetadata["n3f/0"])
    }

    func testDisplayProductCannotSupplyTopologyOrOverrideConflictingHardwareModel() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(data(#"{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab H2C"}]}}"#))
        let unreported = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","device":{"extruder":{"info":[{"id":0},{"id":1}]}}}}"#)))
        XCTAssertNil(unreported.physicalExtruderCount, "Array length alone cannot establish device topology.")
        XCTAssertNil(unreported.extruders[0].side)
        let conflicting = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","printer_type":"FUTURE","device":{"extruder":{"state":2,"info":[{"id":0},{"id":1}]}}}}"#)))
        XCTAssertNil(conflicting.sideNamingSource)
        XCTAssertNil(conflicting.extruders[0].side)
        XCTAssertEqual(conflicting.printerModel, "FUTURE")
    }

    func testPackedHotendTypeStatusAndPositionHaveIndependentMeaning() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","device":{"nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS01","stat":0},{"id":17,"diameter":0.6,"type":"HH05","stat":3},{"id":18,"diameter":0.2,"type":"HS00","stat":4},{"id":19,"diameter":0,"type":"N/A"},{"id":20,"diameter":0.4,"type":"HU01","stat":6},{"id":21,"diameter":0.4,"type":"HB01","stat":1},{"id":32,"diameter":0.4,"type":"HZ99","stat":-1}]}}}}"#)))
        XCTAssertEqual(snapshot.nozzles.map(\.materialName), ["Hardened Steel", "Tungsten Carbide", "Stainless Steel", nil, "Hardened Steel", "Hardened Steel", nil])
        XCTAssertEqual(snapshot.nozzles.map(\.flowName), ["Standard", "High Flow", "Standard", nil, "TPU High Flow", "E3D High Flow", nil])
        XCTAssertEqual(snapshot.nozzles.map(\.isInfoReliable), [true, false, true, nil, true, false, nil])
        XCTAssertEqual(snapshot.nozzles.map(\.conditionName), ["Normal", "Abnormal", "Unknown", nil, nil, "Normal", nil])
        XCTAssertEqual(snapshot.nozzles[1].type, "HH05", "The raw type remains inspectable.")
        XCTAssertEqual(snapshot.nozzles[1].position, 1, "Packed rack ID 17 has low-nibble position 1; display numbering is separate.")
        XCTAssertEqual(snapshot.nozzles[1].location, "rack")
        XCTAssertNil(snapshot.nozzles[3].diameter, "Zero does not describe a usable nozzle diameter.")
        XCTAssertNil(snapshot.nozzles[6].location, "A future location nibble is not an extruder.")
    }

    func testLegacyMaterialDoesNotInventFlowOrReliability() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","nozzle_diameter":"0.4","nozzle_type":"hardened_steel"}}"#)))
        XCTAssertEqual(snapshot.nozzles.first?.materialName, "Hardened Steel")
        XCTAssertNil(snapshot.nozzles.first?.flowName)
        XCTAssertNil(snapshot.nozzles.first?.isInfoReliable)
        XCTAssertNil(snapshot.nozzles.first?.conditionName)
    }

    func testAMSPresenceIsSensorDerivedAndDoesNotUseSavedFilamentIdentity() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(data(#"{"info":{"command":"get_version","module":[{"name":"n3f/0","product_name":"AMS 2 Pro (1)","sw_ver":"04.00.22.04"},{"name":"n3s/128","product_name":"AMS HT (1)","sw_ver":"04.00.21.94"}]}}"#))
        // Synthetic schema preserving report bit domains: units 0 and 128,
        // trays 0/2/3 and HT 0 present; slot 1 retains an old stored profile.
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","ams":{"ams_exist_bits":"11","tray_exist_bits":"1000d","ams":[{"id":"0","info":"10001003","tray":[{"id":"0","remain":29},{"id":"1","tray_type":"PLA","remain":70,"remain_g":700},{"id":"2","remain":100},{"id":"3","remain":59}]},{"id":"128","info":"11002104","tray":[{"id":"0","tray_type":"PETG","remain":-1}]}]}}}"#)))
        XCTAssertEqual(snapshot.ams.map(\.isPresent), [true, true])
        XCTAssertEqual(snapshot.ams[0].trays.map(\.isPresent), [true, false, true, true])
        XCTAssertEqual(snapshot.ams[0].trays.map(\.remainingPercent), [nil, nil, nil, nil], "A report without detector state cannot establish a current remaining estimate.")
        XCTAssertEqual(snapshot.ams[0].trays.map(\.rawRemainingPercent), [29, 70, 100, 59])
        XCTAssertNil(snapshot.remainingDetectionEnabled)
        XCTAssertEqual(snapshot.ams[0].trays[1].rawRemainingPercent, 70)
        XCTAssertEqual(snapshot.ams[0].trays[1].rawRemainingGrams, 700)
        XCTAssertNil(snapshot.ams[0].trays[1].remainingGrams)
        XCTAssertEqual(snapshot.ams[1].trays[0].isPresent, true)
        XCTAssertNil(snapshot.ams[1].trays[0].remainingPercent)
        XCTAssertEqual(snapshot.ams[0].productName, "AMS 2 Pro (1)")
        XCTAssertEqual(snapshot.ams[1].firmware, "04.00.21.94")
        let removed = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams_exist_bits":"10"}}}"#)))
        XCTAssertEqual(removed.ams[0].isPresent, false)
        XCTAssertTrue(removed.ams[0].trays.allSatisfy { $0.isPresent == false && $0.remainingPercent == nil })
    }

    func testMissingMalformedAndFuturePresenceDomainsStayUnknown() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let missing = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","ams":{"ams":[{"id":"0","info":"3","tray":[{"id":"0","tray_type":"PLA"}]}]}}}"#)))
        XCTAssertNil(missing.ams[0].isPresent)
        XCTAssertNil(missing.ams[0].trays[0].isPresent)
        let malformed = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","ams":{"ams_exist_bits":true,"tray_exist_bits":"invalid","ams":[{"id":"0","info":"3","tray":[{"id":"0"}]},{"id":"9007199254740993","info":"3","tray":[{"id":"0"}]},{"id":"128","info":"4","tray":[{"id":"3"}]}]}}}"#)))
        XCTAssertTrue(malformed.ams.allSatisfy { $0.isPresent == nil })
        XCTAssertTrue(malformed.ams.flatMap(\.trays).allSatisfy { $0.isPresent == nil })
        let future = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","ams":{"ams_exist_bits":"ffff","tray_exist_bits":"ffffffff","ams":[{"id":"0","info":"9","tray":[{"id":"0"}]},{"id":"4","info":"3","tray":[{"id":"0"}]}]}}}"#)))
        XCTAssertTrue(future.ams.allSatisfy { $0.isPresent == nil })
        XCTAssertTrue(future.ams.flatMap(\.trays).allSatisfy { $0.isPresent == nil })
    }

    func testExternalSpoolRemainingPlaceholdersNeverBecomePercentOrPresence() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","printer_type":"O1C2","vir_slot":[{"id":"255","tray_type":"PLA","remain":0,"remain_g":0,"tray_weight":"0"},{"id":"254","tray_type":"PETG","remain":70,"remain_g":350},{"id":"65280","remain":100},{"id":"65534","remain":-1}]}}"#)))
        XCTAssertTrue(snapshot.externalSpools.allSatisfy { $0.remainingPercent == nil && $0.isPresent == nil })
        XCTAssertEqual(snapshot.externalSpools.map(\.rawRemainingPercent), [0, 70, 100, -1])
        XCTAssertEqual(snapshot.externalSpools.map(\.remainingGrams), [nil, 350, nil, nil])
        XCTAssertEqual(snapshot.externalSpools.map(\.externalPhysicalExtruderID), [0, 1, 0, nil])
        XCTAssertEqual(snapshot.externalSpools.map(\.id), ["255", "254", "65280", "65534"])
    }

    func testDryingAndRemainingEstimateBitsRequireTheirReportedSchema() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","fun2":"100000000000000000020","ams":{"calibrate_remain_flag":false,"ams":[{"id":"0","info":"40800023","dry_time":19,"tray":[{"id":"0","remain":50,"remain_g":0}]}]}}}"#)))
        XCTAssertEqual(snapshot.ams[0].remainingEstimateVersion, 1)
        XCTAssertEqual(snapshot.ams[0].dryingState, 2)
        XCTAssertEqual(snapshot.ams[0].dryingSubstate, 2)
        XCTAssertEqual(snapshot.ams[0].remainingDryMinutes, 19)
        XCTAssertNil(snapshot.ams[0].trays[0].remainingPercent, "An explicitly disabled estimator is not a current estimate.")
        XCTAssertEqual(snapshot.ams[0].trays[0].rawRemainingPercent, 50)
        let noSupport = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"fun2":"0"}}"#)))
        XCTAssertNil(noSupport.ams[0].dryingState)
        XCTAssertNil(noSupport.ams[0].dryingSubstate)
        XCTAssertEqual(noSupport.ams[0].remainingDryMinutes, 19, "The separately reported minutes are retained, but not a drying assertion.")
    }

    func testDryingInterlockSurvivesSparseSameUnitReportsUntilExplicitClear() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let full = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","fun2":"20","ams":{"ams":[{"id":"0","info":"3","dry_sf_reason":[3]},{"id":"128","info":"4","dry_sf_reason":[9],"tray":[{"id":"0","tray_type":"PLA"}]}]}}}"#)))
        XCTAssertEqual(full.ams.map(\.cannotDryReasons), [[3], [9]])
        let sparse = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"128","temp":"25"}]}}}"#)))
        XCTAssertEqual(sparse.ams.map(\.id), ["128"])
        XCTAssertNil(sparse.ams.first?.typeCode, "Interlock retention does not reconstruct the inventory")
        XCTAssertFalse(try XCTUnwrap(sparse.ams.first).traysReported)

        let sameUnit = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":128,"info":"4"}]}}}"#)))
        XCTAssertEqual(sameUnit.ams.first?.dryingState, 0)
        XCTAssertEqual(sameUnit.ams.first?.cannotDryReasons, [9])
        XCTAssertFalse(try XCTUnwrap(sameUnit.ams.first).traysReported)

        let siblingClear = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"0","info":"3","dry_sf_reason":[]},{"id":"128","info":"4"}]}}}"#)))
        XCTAssertEqual(siblingClear.ams.map(\.cannotDryReasons), [[], [9]])
        let refreshed = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","fun2":"20","ams":{"ams":[{"id":"128","info":"4"}]}}}"#)))
        XCTAssertEqual(refreshed.ams.first?.cannotDryReasons, [9], "Full inventory still needs the printer's explicit reason update")
        let cleared = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"128","info":"4","dry_sf_reason":[]}]}}}"#)))
        XCTAssertEqual(cleared.ams.first?.cannotDryReasons, [])
        XCTAssertNil(StudioDryingBlock.messages(cleared.ams.first?.cannotDryReasons))
    }

    func testMalformedDryingReasonsRemainBlockingAndKeepReportedNewReasons() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let malformed = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","fun2":"20","ams":{"ams":[{"id":"128","info":"4","dry_sf_reason":[6,"bad"]}]}}}"#)))
        XCTAssertEqual(malformed.ams.first?.cannotDryReasons, [6, Int.min])
        XCTAssertNotNil(StudioDryingBlock.messages(malformed.ams.first?.cannotDryReasons))

        let blocked = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"128","info":"4","dry_sf_reason":[9]}]}}}"#)))
        XCTAssertEqual(blocked.ams.first?.cannotDryReasons, [9])
        let mixed = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"128","info":"4","dry_sf_reason":[3,null]}]}}}"#)))
        XCTAssertEqual(mixed.ams.first?.cannotDryReasons, [9, 3, Int.min])
        let scalar = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"128","info":"4","dry_sf_reason":0}]}}}"#)))
        XCTAssertEqual(scalar.ams.first?.cannotDryReasons, [9, 3, Int.min])
        let replacement = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"128","info":"4","dry_sf_reason":[8]}]}}}"#)))
        XCTAssertEqual(replacement.ams.first?.cannotDryReasons, [8])
    }

    func testDryingInterlockRetiresAfterTypeRemovalOrSessionBoundary() throws {
        let blocked = data(#"{"print":{"command":"push_status","printer_type":"O1C2","fun2":"20","ams":{"ams":[{"id":"0","info":"3","dry_sf_reason":[9]}]}}}"#)
        let sparse = data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"0","info":"3"}]}}}"#)
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(blocked)
        let changed = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"0","info":"1"}]}}}"#)))
        XCTAssertEqual(changed.ams.first?.typeCode, 1)
        XCTAssertNil(changed.ams.first?.cannotDryReasons)
        XCTAssertNil(try reducer.consume(sparse)?.ams.first?.cannotDryReasons)

        _ = try reducer.consume(blocked)
        let removed = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams_exist_bits":"0"}}}"#)))
        XCTAssertEqual(removed.ams.first?.isPresent, false)
        let reappeared = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams_exist_bits":"1"}}}"#)))
        XCTAssertEqual(reappeared.ams.first?.isPresent, true)
        XCTAssertNil(reappeared.ams.first?.cannotDryReasons)

        _ = try reducer.consume(blocked)
        reducer.reset()
        let next = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","printer_type":"O1C2","fun2":"20","ams":{"ams":[{"id":"0","info":"3"}]}}}"#)))
        XCTAssertNil(next.ams.first?.cannotDryReasons)
    }

    func testRemainingPercentEligibilityPreservesMeasuredZeroWhenSourceConditionsAreMet() throws {
        var reducer = StudioPrinterTelemetryReducer()
        // Synthetic RFID marker is never retained in the public snapshot.
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","ams":{"ams_exist_bits":"1","tray_exist_bits":"f","calibrate_remain_flag":true,"ams":[{"id":"0","info":"3","tray":[{"id":"0","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"FFFFFFFF","tag_uid":"SYNTHETIC-RFID","remain":0},{"id":"1","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"FFFFFFFF","tag_uid":"0000","remain":50},{"id":"2","tray_type":"PLA","tag_uid":"SYNTHETIC-RFID","remain":75},{"id":"3","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"FFFFFFFF","tag_uid":"SYNTHETIC-RFID","remain":100}]}]}}}"#)))
        XCTAssertEqual(snapshot.remainingDetectionEnabled, true)
        XCTAssertEqual(snapshot.ams[0].trays.map(\.remainingPercent), [0, nil, nil, 100])
        XCTAssertEqual(snapshot.ams[0].trays.map(\.isBrandFilament), [true, false, true, true])
        let disabled = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"calibrate_remain_flag":false}}}"#)))
        XCTAssertEqual(disabled.remainingDetectionEnabled, false)
        XCTAssertTrue(disabled.ams[0].trays.allSatisfy { $0.remainingPercent == nil })
        XCTAssertEqual(disabled.ams[0].trays[0].rawRemainingPercent, 0)
        let null = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"ams":{"calibrate_remain_flag":null}}}"#)))
        XCTAssertNil(null.remainingDetectionEnabled)
        XCTAssertNil(null.ams[0].trays[0].remainingPercent)
    }

    func testUnusableFullAcknowledgementPreservesBaselineWithoutRefreshingStatus() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"printer_type":"C12","gcode_state":"RUNNING","mc_percent":37,"bed_temper":60}}"#))
        XCTAssertNil(try reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"result":"success","printer_type":"FUTURE"}}"#)))
        XCTAssertTrue(reducer.hasFullStatus)
        XCTAssertFalse(reducer.acceptedStatusUpdate)
        XCTAssertNil(try reducer.consume(data(#"{"print":{"command":"push_status","result":"success"}}"#)))
        XCTAssertTrue(reducer.hasFullStatus)
        XCTAssertFalse(reducer.acceptedStatusUpdate)
        let delta = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"mc_percent":38}}"#)))
        XCTAssertTrue(reducer.acceptedStatusUpdate)
        XCTAssertEqual(delta.printerModel, "C12")
        XCTAssertEqual(delta.state, "RUNNING")
        XCTAssertEqual(delta.progress, 38)
        XCTAssertEqual(delta.bedTemperature, 60)
    }

    func testUnusableFullAcknowledgementCanCarryIndependentVersionMetadata() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(data(#"{"print":{"command":"push_status","gcode_state":"IDLE","bed_temper":25}}"#))
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"1.2","product_name":"Bambu Lab H2C"}]},"print":{"command":"push_status","msg":0,"result":"success"}}"#)))
        XCTAssertTrue(reducer.hasFullStatus)
        XCTAssertFalse(reducer.acceptedStatusUpdate)
        XCTAssertEqual(snapshot.firmware, "1.2")
        XCTAssertEqual(snapshot.productName, "Bambu Lab H2C")
        XCTAssertNil(snapshot.printerModel)
        XCTAssertEqual(snapshot.state, "IDLE")
        XCTAssertEqual(snapshot.bedTemperature, 25)
        let delta = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"bed_temper":26}}"#)))
        XCTAssertEqual(delta.state, "IDLE")
        XCTAssertEqual(delta.bedTemperature, 26)
    }

    func testEmptyAndAcknowledgementDeltasPreserveReportsWithoutFreshness() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let baseline = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C","gcode_state":"IDLE","bed_temper":25,"task_id":"previous-task","device":{"nozzle":{"info":[{"id":17,"diameter":0.4,"type":"HS01","stat":0}]}}}}"#)))
        XCTAssertNotNil(reducer.latestJobReport)
        for payload in [
            #"{"print":{"command":"push_status","msg":1}}"#,
            #"{"print":{"command":"push_status","msg":1,"result":"success"}}"#,
            #"{"print":{"command":"push_status","msg":1,"future_field":42}}"#
        ] {
            XCTAssertEqual(try reducer.consume(data(payload)), baseline)
            XCTAssertTrue(reducer.hasFullStatus)
            XCTAssertFalse(reducer.acceptedStatusUpdate)
            XCTAssertNil(reducer.latestJobReport, "An acknowledgement must not repeat the retained job observation.")
        }
        let metadata = try XCTUnwrap(reducer.consume(data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"1.2"}]},"print":{"command":"push_status","msg":1,"result":"success"}}"#)))
        XCTAssertEqual(metadata.firmware, "1.2")
        XCTAssertEqual(metadata.nozzles, baseline.nozzles)
        XCTAssertEqual(metadata.state, baseline.state)
        XCTAssertFalse(reducer.acceptedStatusUpdate)
        XCTAssertNil(reducer.latestJobReport)
        let current = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"bed_temper":26}}"#)))
        XCTAssertEqual(current.bedTemperature, 26)
        XCTAssertEqual(current.state, "IDLE")
        XCTAssertEqual(current.nozzles, baseline.nozzles)
        XCTAssertTrue(reducer.acceptedStatusUpdate)
    }

    func testDeltasClearRetainedFieldsWithoutBorrowingOtherReadingFreshness() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","bed_temper":25,"fun":"1000000000000000","device":{"nozzle":{"info":[{"id":17,"diameter":0.4}]}}}}"#))
        let cleared = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"bed_temper":true,"fun":"0","device":{"nozzle":null}}}"#)))
        XCTAssertEqual(cleared.state, "IDLE")
        XCTAssertNil(cleared.bedTemperature)
        XCTAssertEqual(cleared.reportedFlags["fun"], "0")
        XCTAssertFalse(cleared.nozzlesReported)
        XCTAssertTrue(cleared.nozzles.isEmpty)
        XCTAssertFalse(reducer.acceptedStatusUpdate, "The retained idle state cannot make invalid readings current.")
        let emptyInventory = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"device":{"nozzle":{"info":[]}}}}"#)))
        XCTAssertTrue(emptyInventory.nozzlesReported)
        XCTAssertTrue(emptyInventory.nozzles.isEmpty)
        XCTAssertTrue(reducer.acceptedStatusUpdate, "An explicitly reported empty inventory is usable status evidence.")
    }

    func testExtendedHotendIDsCannotAliasPhysicalToolheadOrRackPositions() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","printer_type":"O1C","device":{"extruder":{"state":2,"info":[{"id":0},{"id":1}]},"nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS01","stat":0},{"id":17,"diameter":0.4,"type":"HS01","stat":0},{"id":256,"diameter":0.6,"type":"HH05","stat":0},{"id":257,"diameter":0.6,"type":"HH05","stat":0},{"id":273,"diameter":0.6,"type":"HH05","stat":0},{"id":65535,"diameter":0.6,"type":"HH05","stat":0}]}}}}"#)))
        XCTAssertEqual(snapshot.nozzles.map(\.id), [0, 17, 256, 257, 273, 65535])
        XCTAssertEqual(snapshot.nozzles[0].location, "extruder")
        XCTAssertEqual(snapshot.nozzles[0].position, 0)
        XCTAssertEqual(snapshot.nozzles[1].location, "rack")
        XCTAssertEqual(snapshot.nozzles[1].position, 1)
        for nozzle in snapshot.nozzles.dropFirst(2) {
            XCTAssertNil(nozzle.location)
            XCTAssertNil(nozzle.position)
            XCTAssertEqual(nozzle.diameter, 0.6, "Unsupported identity does not erase separately reported details.")
            XCTAssertEqual(nozzle.type, "HH05")
            XCTAssertEqual(StudioDevicePresentation.hotendLocation(nozzle, snapshot: snapshot), "Hotend")
        }
        XCTAssertEqual(StudioDevicePresentation.hotendGroups(snapshot).map(\.title), ["Toolhead", "Hotend rack", "Reported hotends"])
    }

    func testKnownLegacyAMSWithoutInfoUsesConfigForSensorPresence() throws {
        for (model, type) in [("C12", 1), ("N2S", 2), ("N1", 2)] {
            var reducer = StudioPrinterTelemetryReducer()
            let report: [String: Any] = ["print": ["command": "push_status", "printer_type": model,
                "ams": ["ams_exist_bits": "1", "tray_exist_bits": "1", "calibrate_remain_flag": true,
                    "ams": [["id": "0", "tray": [
                        ["id": "0", "tray_type": "PLA", "tray_info_idx": "GFA00", "tray_color": "FFFFFFFF", "tag_uid": "SYNTHETIC-RFID", "remain": 0],
                        ["id": "1", "tray_type": "PLA", "tray_color": "FFFFFFFF", "remain": 80]
                    ]]]]]]
            let snapshot = try XCTUnwrap(reducer.consume(JSONSerialization.data(withJSONObject: report)))
            XCTAssertEqual(snapshot.ams[0].typeCode, type, model)
            XCTAssertEqual(snapshot.ams[0].typeSource, "legacy printer config", model)
            XCTAssertEqual(snapshot.ams[0].isPresent, true, model)
            XCTAssertEqual(snapshot.ams[0].trays.map(\.isPresent), [true, false], model)
            XCTAssertEqual(snapshot.ams[0].trays[0].remainingPercent, 0, model)
            XCTAssertNil(snapshot.ams[0].trays[1].remainingPercent, model)
            XCTAssertEqual(snapshot.ams[0].trays[1].material, "PLA", "Retained identity is distinct from absent sensor state.")
        }
    }

    func testLegacyAMSFallbackNeverOverridesMalformedFutureOrUnrecognizedReports() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","printer_type":"C12","ams":{"ams_exist_bits":"f","tray_exist_bits":"ffff","ams":[{"id":"0","info":null,"tray":[{"id":"0"}]},{"id":"1","info":"not-hex","tray":[{"id":"0"}]},{"id":"2","info":"9","tray":[{"id":"0"}]},{"id":"3","info":3,"tray":[{"id":"0"}]}]}}}"#)))
        XCTAssertEqual(snapshot.ams.map(\.typeCode), [nil, nil, 9, nil])
        XCTAssertEqual(snapshot.ams.map(\.typeSource), [nil, nil, "info", nil])
        XCTAssertTrue(snapshot.ams.allSatisfy { $0.isPresent == nil })
        XCTAssertTrue(snapshot.ams.flatMap(\.trays).allSatisfy { $0.isPresent == nil })
        for model in ["FUTURE", "O1C2", ""] {
            let report: [String: Any] = ["print": ["command": "push_status", "printer_type": model,
                "ams": ["ams_exist_bits": "1", "tray_exist_bits": "1", "ams": [["id": "0", "tray": [["id": "0"]]]]]]]
            let unknown = try XCTUnwrap(reducer.consume(JSONSerialization.data(withJSONObject: report)))
            XCTAssertNil(unknown.ams[0].typeCode, model)
            XCTAssertNil(unknown.ams[0].isPresent, model)
            XCTAssertNil(unknown.ams[0].trays[0].isPresent, model)
        }
    }

    func testA1LegacyAMSTypeRespectsReportedNewProtocolFlag() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let modern = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","printer_type":"N2S","flag3":512,"ams":{"ams_exist_bits":"1","tray_exist_bits":"0","ams":[{"id":"0","tray":[{"id":"0","tray_type":"PLA"}]}]}}}"#)))
        XCTAssertEqual(modern.ams[0].typeCode, 1)
        XCTAssertEqual(modern.ams[0].trays[0].isPresent, false)
        let malformed = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"flag3":null}}"#)))
        XCTAssertNil(malformed.ams[0].typeCode)
        XCTAssertNil(malformed.ams[0].trays[0].isPresent)
        let legacy = try XCTUnwrap(reducer.consume(data(#"{"print":{"command":"push_status","msg":1,"flag3":0}}"#)))
        XCTAssertEqual(legacy.ams[0].typeCode, 2)
        XCTAssertEqual(legacy.ams[0].trays[0].isPresent, false)
    }

    func testKnownH2DAndProSubseriesKeepPhysicalSideLabels() throws {
        for model in ["O1D-V2", "O1E-V2"] {
            var reducer = StudioPrinterTelemetryReducer()
            let report: [String: Any] = ["print": ["command": "push_status", "printer_type": model,
                "device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]]]]]
            let snapshot = try XCTUnwrap(reducer.consume(JSONSerialization.data(withJSONObject: report)))
            XCTAssertEqual(snapshot.printerModel, model)
            XCTAssertEqual(snapshot.extruders.map(\.side), ["right", "left"])
            XCTAssertEqual(snapshot.sideNamingSource, "printer_type")
        }
    }
}

final class StudioPrinterTaskTrackerTests: XCTestCase {
    private let session = UUID(), serial = String(repeating: "a", count: 64)
    private let date = Date(timeIntervalSince1970: 1_700_000_000)
    private func report(_ fields: [StudioPrinterJobReport.Field: String], full: Bool = false,
                        invalid: Set<StudioPrinterJobReport.Field> = []) -> StudioPrinterJobReport {
        .init(messageKind: full ? .full : .delta, presentFields: Set(fields.keys).union(invalid), values: fields)
    }
    private var current: [StudioPrinterJobReport.Field: String] {
        [.jobID: "9223372036854775807", .taskID: "opaque-123", .gcodeFile: "stage-unique.gcode.3mf", .state: "RUNNING"]
    }
    private func apply(_ fields: [StudioPrinterJobReport.Field: String], to tracker: inout StudioPrinterTaskTracker, at seconds: Double = 100) {
        tracker.consume(report(fields), session: session, serialSHA256: serial, receivedAt: date.addingTimeInterval(seconds), receivedUptime: seconds)
    }
    func testStopNormalizationRequiresExactPositiveEvidenceWithoutChangingGeneralTracker() throws {
        func tracked(_ ids: String, stop: Bool) throws -> StudioPrinterTaskIdentity? {
            let data = Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"PAUSE","gcode_file":"bracket.gcode","subtask_name":"Bracket","subtask_id":"0",\#(ids)}}"#.utf8)
            var reducer = StudioPrinterTelemetryReducer(), tracker = StudioPrinterTaskTracker()
            _ = try reducer.consume(data)
            let job = try XCTUnwrap(reducer.latestJobReport)
            let raw = try XCTUnwrap(StudioPrinterTelemetryReducer.parse(data).tree["print"]?.object)
            tracker.consume(stop ? job.forStop(raw) : job, session: session, serialSHA256: serial,
                            receivedAt: date, receivedUptime: 100)
            return tracker.task
        }
        for ids in [#""job_id":"0","task_id":"41027""#, #""job_id":0,"task_id":41027"#,
                    #""job_id":"0","task_id":41027"#, #""task_id":41027"#] {
            XCTAssertEqual(try tracked(ids, stop: true)?.taskID, "41027", ids)
            XCTAssertNil(try tracked(ids, stop: false), ids)
        }
        for ids in [#""job_id":9007199254740993,"task_id":"0""#, #""job_id":"9007199254740993","task_id":0"#] {
            XCTAssertEqual(try tracked(ids, stop: true)?.jobID, "9007199254740993")
            XCTAssertNil(try tracked(ids, stop: false))
        }
        for ids in [#""job_id":"0","task_id":"0""#, #""job_id":0,"task_id":"opaque""#,
                    #""job_id":0,"task_id":"0007""#, #""job_id":"00","task_id":"7""#,
                    #""job_id":0,"task_id":1.5"#, #""job_id":-1,"task_id":"7""#,
                    #""job_id":1,"task_id":false"#, #""job_id":1,"task_id":null"#,
                    #""job_id":1,"task_id":"unknown""#, #""task_id":"9223372036854775808""#,
                    #""job_id":1,"task_id":"1e2""#, #""job_id":0"#, #""task_id":"0""#,
                    #""job_id":1,"result":"success""#] {
            XCTAssertNil(try tracked(ids, stop: true), ids)
        }
    }
    func testSingleMessagePreservesExactIntegerIdentityAndStableStateIndependentFingerprint() throws {
        var tracker = StudioPrinterTaskTracker(); apply(current, to: &tracker)
        let running = try XCTUnwrap(tracker.task); XCTAssertEqual(running.jobID, "9223372036854775807")
        apply(current.merging([.state: "PAUSE"], uniquingKeysWith: { _, new in new }), to: &tracker, at: 101)
        XCTAssertEqual(tracker.task?.fingerprint, running.fingerprint); XCTAssertEqual(tracker.task?.state, "PAUSE")
    }
    func testReceiptExpiresOnBothClocksAndFutureOrRollbackCannotBeFresh() throws {
        var tracker = StudioPrinterTaskTracker(); apply(current, to: &tracker)
        let task = try XCTUnwrap(tracker.task)
        XCTAssertTrue(task.isFresh(at: date.addingTimeInterval(114.9), uptime: 114.9))
        for pair in [(115.0,114.0),(114.0,115.0),(99.0,101.0),(101.0,99.0),(Double.nan,101.0)] {
            XCTAssertFalse(task.isFresh(at: date.addingTimeInterval(pair.0), uptime: pair.1))
        }
    }
    func testUnrelatedAndSameIdentityDeltasCannotRenewReceipt() throws {
        var tracker = StudioPrinterTaskTracker(); apply(current, to: &tracker)
        let original = tracker.task
        tracker.consume(nil, session: session, serialSHA256: serial, receivedAt: date.addingTimeInterval(114), receivedUptime: 114)
        apply([.taskID: "opaque-123"], to: &tracker, at: 114)
        XCTAssertEqual(tracker.task, original)
    }
    func testSeparateMessagesNeverConstructIdentity() {
        var tracker = StudioPrinterTaskTracker()
        apply([.jobID: "123", .taskID: "opaque-123"], to: &tracker)
        apply([.gcodeFile: "stage-unique.gcode.3mf", .state: "RUNNING"], to: &tracker, at: 101)
        XCTAssertNil(tracker.task)
    }
    func testPartialChangedIdentityOrStateAndIncompleteFullReportRetireTask() {
        for delta in [[StudioPrinterJobReport.Field.jobID: "124"],[.taskID: "different"],[.gcodeFile: "other"],[.state: "PAUSE"]] {
            var tracker = StudioPrinterTaskTracker(); apply(current, to: &tracker); apply(delta, to: &tracker, at: 101)
            XCTAssertNil(tracker.task)
        }
        var tracker = StudioPrinterTaskTracker(); apply(current, to: &tracker)
        tracker.consume(report([.state: "RUNNING"], full: true), session: session, serialSHA256: serial,
                        receivedAt: date.addingTimeInterval(101), receivedUptime: 101)
        XCTAssertNil(tracker.task)
    }
    func testMalformedOrSentinelIdentityIsNotRescuedByAnotherValidID() {
        for value in ["0", "-1", "0.0", " 123", "123\n"] {
            var tracker = StudioPrinterTaskTracker()
            apply(current.merging([.jobID: value], uniquingKeysWith: { _, new in new }), to: &tracker)
            XCTAssertNil(tracker.task)
        }
        for value in ["0", "-1", "0.0", "", " x"] {
            var tracker = StudioPrinterTaskTracker()
            apply(current.merging([.taskID: value], uniquingKeysWith: { _, new in new }), to: &tracker)
            XCTAssertNil(tracker.task)
        }
        var tracker = StudioPrinterTaskTracker(); apply(current, to: &tracker)
        tracker.consume(report([.state:"RUNNING"], invalid:[.taskID]), session:session, serialSHA256:serial,
                        receivedAt:date.addingTimeInterval(101), receivedUptime:101)
        XCTAssertNil(tracker.task)
    }
    func testClockRollbackAndExplicitResetRetireIdentity() {
        var tracker = StudioPrinterTaskTracker(); apply(current, to: &tracker); apply(current, to: &tracker, at: 99)
        XCTAssertNil(tracker.task)
        apply(current, to: &tracker); tracker.reset(); XCTAssertNil(tracker.task)
    }
    func testDifferentPrinterOrSessionNeverPreservesFingerprint() throws {
        var tracker = StudioPrinterTaskTracker(); apply(current, to: &tracker); let first = try XCTUnwrap(tracker.task)
        tracker.consume(report(current), session:UUID(), serialSHA256:serial, receivedAt:date.addingTimeInterval(101), receivedUptime:101)
        XCTAssertNotEqual(tracker.task?.fingerprint, first.fingerprint)
        tracker.consume(report(current), session:session, serialSHA256:String(repeating:"b",count:64), receivedAt:date.addingTimeInterval(102), receivedUptime:102)
        XCTAssertNotEqual(tracker.task?.fingerprint, first.fingerprint)
    }
}

extension StudioPrinterTelemetryTests {
    /// The device store's pipeline parses each message once and hands the tree
    /// to consume(parsed:). That must reduce exactly as consume(_:) does, for
    /// status, version, acknowledgement, malformed and over-bound messages.
    func testConsumeParsedMatchesConsumeDataForEveryMessageKind() throws {
        let messages: [Data] = [
            Data(#"{"print":{"command":"push_status","msg":1,"mc_percent":3}}"#.utf8),
            Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"RUNNING","job_id":7,"gcode_file":"a.gcode.3mf","mc_percent":1,"stg_cur":2,"device":{"extruder":{"state":2,"info":[{"id":0},{"id":1}]}}}}"#.utf8),
            Data(#"{"print":{"command":"push_status","msg":1,"mc_percent":2,"bed_temper":55,"stg_cur":3}}"#.utf8),
            Data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.02.00.00","product_name":"Bambu Lab H2C"}]}}"#.utf8),
            Data(#"{"print":{"command":"push_status","msg":1,"result":"success"}}"#.utf8),
            Data(#"{"print":{"command":"set_bed_temp","sequence_id":"5","result":"success"}}"#.utf8),
            Data("{broken".utf8),
            Data("[1,2]".utf8),
            Data(#"{"print":{"command":"push_status","msg":7}}"#.utf8),
            Data(String(repeating: "[", count: 40).utf8),
            Data(count: StudioPrinterTelemetryReducer.maximumMessageBytes + 1),
            Data(#"{"print":{"command":"push_status","msg":1,"gcode_state":"PAUSE","ams":{"ams":[]}}}"#.utf8)
        ]
        var byData = StudioPrinterTelemetryReducer(), byTree = StudioPrinterTelemetryReducer()
        for data in messages {
            let label = String(decoding: data.prefix(80), as: UTF8.self)
            let expected = Result { try byData.consume(data) }
            let actual = Result { try byTree.consume(parsed: Result { try StudioPrinterTelemetryReducer.parse(data).tree }) }
            switch (expected, actual) {
            case (.success(let a), .success(let b)):
                XCTAssertEqual(a, b, label); XCTAssertEqual(a?.reportTree, b?.reportTree, label)
            case (.failure(let a), .failure(let b)):
                XCTAssertEqual(a as? StudioPrinterTelemetryError, b as? StudioPrinterTelemetryError, label)
                XCTAssertNotNil(a as? StudioPrinterTelemetryError, label)
            default: XCTFail("consume(parsed:) diverged for \(label)")
            }
            XCTAssertEqual(byData.acceptedStatusUpdate, byTree.acceptedStatusUpdate, label)
            XCTAssertEqual(byData.hasFullStatus, byTree.hasFullStatus, label)
            XCTAssertEqual(byData.latestJobReport, byTree.latestJobReport, label)
            XCTAssertEqual(byData.latestH2CEvent, byTree.latestH2CEvent, label)
            XCTAssertEqual(byData.latestActivityStage?.full, byTree.latestActivityStage?.full, label)
            XCTAssertEqual(byData.latestActivityStage?.stageReported, byTree.latestActivityStage?.stageReported, label)
            XCTAssertEqual(byData.latestActivityStage?.stage, byTree.latestActivityStage?.stage, label)
        }
        XCTAssertEqual(byTree.hasFullStatus, true)
    }

    /// One parse yields both views: Foundation's object for a command reply's
    /// waiter, and the Sendable tree, with exact integers and the old bounds.
    func testParseReturnsTheObjectAndTreeWithinTheBounds() throws {
        let parsed = try StudioPrinterTelemetryReducer.parse(Data(#"{"print":{"command":"x","n":18446744073709551615,"f":1.5}}"#.utf8))
        XCTAssertEqual((parsed.object["print"] as? [String: Any])?["command"] as? String, "x")
        XCTAssertEqual(parsed.tree["print"]?.object?["n"]?.unsigned, UInt64.max)
        XCTAssertEqual(parsed.tree["print"]?.object?["f"]?.number, 1.5)
        XCTAssertThrowsError(try StudioPrinterTelemetryReducer.parse(Data(count: StudioPrinterTelemetryReducer.maximumMessageBytes + 1))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .messageTooLarge)
        }
        XCTAssertThrowsError(try StudioPrinterTelemetryReducer.parse(Data(String(repeating: "{\"a\":", count: 33).utf8))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .tooDeep)
        }
        XCTAssertThrowsError(try StudioPrinterTelemetryReducer.parse(Data("{".utf8))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .malformedJSON)
        }
        XCTAssertThrowsError(try StudioPrinterTelemetryReducer.parse(Data("3".utf8))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .invalidEnvelope)
        }
    }
}

extension StudioPrinterTelemetryTests {
    /// The device store publishes only the newest of several batched reports
    /// when they differ in readings alone, but every transition. The
    /// milestone draws that line: readings are removed, everything else stays.
    func testMilestoneIgnoresReadingsButKeepsEveryTransition() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let base = try XCTUnwrap(reducer.consume(Data("""
        {"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"RUNNING","mc_percent":10,
        "mc_remaining_time":50,"layer_num":3,"total_layer_num":100,"bed_temper":55,"bed_target_temper":60,
        "chamber_temper":30,"stg_cur":0,"print_error":0,
        "device":{"extruder":{"state":2,"info":[{"id":0,"temp":13107400,"stat":0},{"id":1,"temp":0,"stat":0}]},"holder":{"stat":0,"pos":1}},
        "ams":{"ams_exist_bits":"1","tray_exist_bits":"1","ams":[{"id":"0","info":"1003","temp":"25","humidity_raw":"30",
        "humidity":"4","dry_time":0,"tray":[{"id":"0","tray_type":"PLA","tray_color":"FF0000FF","remain":80,"remain_g":500}]}]}}}
        """.utf8)))
        let readings = try XCTUnwrap(reducer.consume(Data("""
        {"print":{"command":"push_status","msg":1,"mc_percent":11,"mc_remaining_time":49,"layer_num":4,"bed_temper":56,
        "chamber_temper":31,"device":{"extruder":{"info":[{"id":0,"temp":13107401,"stat":0},{"id":1,"temp":1,"stat":0}]}},
        "ams":{"ams":[{"id":"0","info":"1003","temp":"26","humidity_raw":"31","humidity":"3","dry_time":0,
        "tray":[{"id":"0","tray_type":"PLA","tray_color":"FF0000FF","remain":79,"remain_g":499}]}]}}}
        """.utf8)))
        XCTAssertNotEqual(base, readings)
        XCTAssertEqual(base.milestone, readings.milestone, "Temperatures, progress, time, layer, AMS climate and filament left are readings")
        XCTAssertEqual(readings.milestone.reportTree, [:])
        let transitions = [
            #"{"print":{"command":"push_status","msg":1,"gcode_state":"PAUSE"}}"#,
            #"{"print":{"command":"push_status","msg":1,"stg_cur":6}}"#,
            #"{"print":{"command":"push_status","msg":1,"print_error":50348044}}"#,
            #"{"print":{"command":"push_status","msg":1,"hms":[{"attr":1,"code":2}]}}"#,
            #"{"print":{"command":"push_status","msg":1,"bed_target_temper":70}}"#,
            #"{"print":{"command":"push_status","msg":1,"device":{"holder":{"stat":6}}}}"#,
            #"{"print":{"command":"push_status","msg":1,"device":{"extruder":{"state":258}}}}"#,
            #"{"print":{"command":"push_status","msg":1,"device":{"extruder":{"info":[{"id":0,"temp":13107401,"stat":3},{"id":1,"temp":1,"stat":0}]}}}}"#,
            #"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"0","info":"1003","temp":"26","humidity_raw":"31","humidity":"3","dry_time":0,"tray":[{"id":"0","tray_type":"PETG","tray_color":"FF0000FF","remain":79,"remain_g":499}]}]}}}"#
        ]
        for text in transitions {
            var copy = reducer
            let changed = try XCTUnwrap(copy.consume(Data(text.utf8)), text)
            XCTAssertNotEqual(readings.milestone, changed.milestone, text)
        }
    }
}
