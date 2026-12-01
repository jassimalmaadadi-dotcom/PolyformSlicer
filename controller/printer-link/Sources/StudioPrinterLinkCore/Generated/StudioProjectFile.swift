import Foundation

/// Bambu's local `project_file` print command, field for field as Bambu
/// Studio's print task sends it (verified against the open-source GUI and
/// pybambu; the first H2C print accepted url "ftp:///<file>" from the USB
/// stick). Pure Foundation on purpose: the Mac printer-link helper compiles a
/// byte-for-byte copy, so the iPad and the Mac send the identical command.
struct StudioProjectFileRequest: Equatable, Sendable {
    let taskName: String
    let plateIndex: Int
    let amsMapping: [Int]
    let amsMapping2: [[String: Int]]
    let nozzleMapping: [Int]?
    let useAMS: Bool
    /// Bambu's option encoding: 0 off, 1 on, 2 auto.
    let bedLeveling: Int
    let flowCalibration: Int
    let nozzleOffsetCalibration: Int
    let timelapse: Bool
    /// A calibration task's plate ("pc", "ep", "pei", "pte", "suprtack");
    /// nil keeps an ordinary print's "auto".
    var bedType: String? = nil
    /// A calibration task's bed_leveling boolean (Bambu sends true with
    /// auto_bed_leveling 0); nil keeps an ordinary print's "on" test.
    var bedLevelingOn: Bool? = nil
}

enum StudioProjectFile {
    /// The command's fields; the sender adds sequence_id.
    static func fields(_ request: StudioProjectFileRequest, file: String) -> [String: Any] {
        var fields: [String: Any] = [
            "command": "project_file",
            "param": "Metadata/plate_\(request.plateIndex).gcode",
            "url": "ftp:///" + file,
            "file": file,
            "subtask_name": request.taskName,
            "project_id": "0", "profile_id": "0", "task_id": "0", "subtask_id": "0",
            "bed_type": request.bedType ?? "auto",
            // The booleans mean "On"; Auto travels in the integer fields, as
            // Bambu Studio sends them (0 off, 1 on, 2 auto).
            "bed_leveling": request.bedLevelingOn ?? (request.bedLeveling == 1),
            "flow_cali": request.flowCalibration == 1,
            "vibration_cali": false,
            "layer_inspect": true,
            "timelapse": request.timelapse,
            "use_ams": request.useAMS,
            "ams_mapping": request.amsMapping,
            "ams_mapping2": request.amsMapping2,
            "auto_bed_leveling": request.bedLeveling,
            "extrude_cali_flag": request.flowCalibration,
            "extrude_cali_manual_mode": 0,
            "nozzle_offset_cali": request.nozzleOffsetCalibration,
            "cfg": "0",
        ]
        if let mapping = request.nozzleMapping, !mapping.isEmpty { fields["nozzle_mapping"] = mapping }
        return fields
    }
}
