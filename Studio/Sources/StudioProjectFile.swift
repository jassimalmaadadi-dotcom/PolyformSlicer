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

/// Evidence for the Companion handoff. This envelope never becomes part of
/// project_file. The iPad and the Mac helper compile this same schema.
struct StudioFeedReview: Codable, Equatable, Sendable {
    struct Feed: Codable, Equatable, Sendable {
        let index: Int
        let ams_id: Int
        let slot_id: Int
        let physical: Int
        let material: String
        let color: String
    }
    struct Tool: Codable, Equatable, Sendable {
        let id: Int
        let diameter_um: Int
    }
    let schema_version: Int
    let printer_serial_sha256: String
    let printer_type: String
    let subscription_id: String
    let artifact_sha256: String
    let plate_index: Int
    let feeds: [Feed]
    let tools: [Tool]
    let nozzle_mapping: [Int]

    func matches(sha: String, plate: Int, useAMS: Bool, trays: [Int], slots: [[String: Int]],
                 mapping: [Int]?) -> Bool {
        guard schema_version == 1, !printer_type.isEmpty, printer_serial_sha256.count == 64,
              UUID(uuidString: subscription_id) != nil, artifact_sha256 == sha, plate_index == plate,
              nozzle_mapping == (mapping ?? []), trays.count == slots.count, !feeds.isEmpty,
              (1...32).contains(tools.count), Set(tools.map(\.id)).count == tools.count,
              tools.allSatisfy({ (0...255).contains($0.id) && (100...1000).contains($0.diameter_um) }),
              Set(nozzle_mapping.filter { $0 >= 0 }).isSubset(of: Set(tools.map(\.id))),
              useAMS == feeds.contains(where: { $0.ams_id < 254 }) else { return false }
        var seen = Set<Int>()
        for f in feeds {
            guard slots.indices.contains(f.index), seen.insert(f.index).inserted,
                  (0...1).contains(f.physical), (0...255).contains(f.ams_id),
                  (0...3).contains(f.slot_id), (1...100).contains(f.material.utf8.count),
                  f.ams_id < 254 || f.slot_id == 0,
                  slots[f.index] == ["ams_id": f.ams_id, "slot_id": f.slot_id],
                  trays[f.index] == (f.ams_id >= 254 ? -1 : (f.ams_id >= 128 ? f.ams_id : f.ams_id * 4) + f.slot_id)
                  else { return false }
        }
        return slots.indices.allSatisfy {
            seen.contains($0) || (trays[$0] == -1 && slots[$0] == ["ams_id": 255, "slot_id": 255])
        }
    }
}
