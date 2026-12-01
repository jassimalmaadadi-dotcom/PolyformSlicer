import Foundation
import XCTest
@testable import StudioPrinterLinkCore

/// The helper compiles a byte-for-byte copy of the iPad's StudioProjectFile.
/// These goldens pin the exact bytes both routes send for the same inputs.
final class ProjectFileGoldenTests: XCTestCase {
    static let request = StudioProjectFileRequest(taskName: "Benchy", plateIndex: 2, amsMapping: [0, -1],
        amsMapping2: [["ams_id": 0, "slot_id": 0], ["ams_id": 255, "slot_id": 255]], nozzleMapping: [16],
        useAMS: true, bedLeveling: 2, flowCalibration: 0, nozzleOffsetCalibration: 2, timelapse: false)

    static let golden = #"{"ams_mapping":[0,-1],"ams_mapping2":[{"ams_id":0,"slot_id":0},{"ams_id":255,"slot_id":255}],"#
        + #""auto_bed_leveling":2,"bed_leveling":false,"bed_type":"auto","cfg":"0","command":"project_file","#
        + #""extrude_cali_flag":0,"extrude_cali_manual_mode":0,"file":"native-x.gcode.3mf","flow_cali":false,"#
        + #""layer_inspect":true,"nozzle_mapping":[16],"nozzle_offset_cali":2,"param":"Metadata/plate_2.gcode","#
        + #""profile_id":"0","project_id":"0","subtask_id":"0","subtask_name":"Benchy","task_id":"0","#
        + #""timelapse":false,"url":"ftp:///native-x.gcode.3mf","use_ams":true,"vibration_cali":false}"#

    static func serialized(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
               as: UTF8.self)
    }

    func testFieldsSerializeToTheGoldenString() throws {
        XCTAssertEqual(try Self.serialized(StudioProjectFile.fields(Self.request, file: "native-x.gcode.3mf")), Self.golden)
    }

    func testOptionsOnWithoutNozzleMappingSerializeToTheGoldenString() throws {
        let request = StudioProjectFileRequest(taskName: #"Cube/1 "x""#, plateIndex: 1, amsMapping: [3],
            amsMapping2: [["ams_id": 0, "slot_id": 3]], nozzleMapping: nil, useAMS: false, bedLeveling: 1,
            flowCalibration: 1, nozzleOffsetCalibration: 0, timelapse: true)
        let expected = #"{"ams_mapping":[3],"ams_mapping2":[{"ams_id":0,"slot_id":3}],"auto_bed_leveling":1,"#
            + #""bed_leveling":true,"bed_type":"auto","cfg":"0","command":"project_file","extrude_cali_flag":1,"#
            + #""extrude_cali_manual_mode":0,"file":"f.gcode.3mf","flow_cali":true,"layer_inspect":true,"#
            + #""nozzle_offset_cali":0,"param":"Metadata/plate_1.gcode","profile_id":"0","project_id":"0","#
            + #""subtask_id":"0","subtask_name":"Cube/1 \"x\"","task_id":"0","timelapse":true,"#
            + #""url":"ftp:///f.gcode.3mf","use_ams":false,"vibration_cali":false}"#
        XCTAssertEqual(try Self.serialized(StudioProjectFile.fields(request, file: "f.gcode.3mf")), expected)
        let emptyRack = StudioProjectFileRequest(taskName: "t", plateIndex: 1, amsMapping: [3],
            amsMapping2: [["ams_id": 0, "slot_id": 3]], nozzleMapping: [], useAMS: false, bedLeveling: 1,
            flowCalibration: 1, nozzleOffsetCalibration: 0, timelapse: true)
        XCTAssertNil(StudioProjectFile.fields(emptyRack, file: "f")["nozzle_mapping"], "An empty list is omitted")
    }

    /// A calibration task (the iPad's flow dynamics wizard): the real plate and
    /// Bambu's bed-leveling pair (on, auto_bed_leveling 0). Only these optional
    /// values change the bytes; the goldens above keep their defaults.
    func testCalibrationTaskFieldsSerializeToTheGoldenString() throws {
        var request = StudioProjectFileRequest(taskName: "auto_pa_line_calib_mode", plateIndex: 1, amsMapping: [1, 128],
            amsMapping2: [["ams_id": 0, "slot_id": 1], ["ams_id": 128, "slot_id": 0]], nozzleMapping: [0, 1],
            useAMS: true, bedLeveling: 0, flowCalibration: 1, nozzleOffsetCalibration: 2, timelapse: false)
        XCTAssertNil(request.bedType); XCTAssertNil(request.bedLevelingOn)
        request.bedType = "pte"; request.bedLevelingOn = true
        let expected = #"{"ams_mapping":[1,128],"ams_mapping2":[{"ams_id":0,"slot_id":1},{"ams_id":128,"slot_id":0}],"#
            + #""auto_bed_leveling":0,"bed_leveling":true,"bed_type":"pte","cfg":"0","command":"project_file","#
            + #""extrude_cali_flag":1,"extrude_cali_manual_mode":0,"file":"c.gcode.3mf","flow_cali":true,"#
            + #""layer_inspect":true,"nozzle_mapping":[0,1],"nozzle_offset_cali":2,"param":"Metadata/plate_1.gcode","#
            + #""profile_id":"0","project_id":"0","subtask_id":"0","subtask_name":"auto_pa_line_calib_mode","task_id":"0","#
            + #""timelapse":false,"url":"ftp:///c.gcode.3mf","use_ams":true,"vibration_cali":false}"#
        XCTAssertEqual(try Self.serialized(StudioProjectFile.fields(request, file: "c.gcode.3mf")), expected)
    }

    /// What the helper publishes: {"print": fields + sequence_id}, through the
    /// shared codec's allow-list, QoS 0 to device/<serial>/request.
    func testPublishedFrameWrapsTheGoldenFields() throws {
        let harness = try Harness()
        harness.runToReady()
        harness.go()
        let sequence = try XCTUnwrap(harness.lastProjectFileSequence)
        let fields = Self.golden.replacingOccurrences(of: "native-x.gcode.3mf", with: Fixture.printerFile)
            .replacingOccurrences(of: #""project_id":"0","#, with: #""project_id":"0","sequence_id":"\#(sequence)","#)
        XCTAssertEqual(String(decoding: try XCTUnwrap(harness.channel.publishedJSON().last), as: UTF8.self),
                       #"{"print":"# + fields + "}")
        let frame = try XCTUnwrap(harness.channel.sent.last)
        XCTAssertEqual(frame.first, 0x30, "QoS 0 PUBLISH without retain, as Bambu Studio and the iPad publish")
        XCTAssertEqual(sequence.count, 8)
    }
}
