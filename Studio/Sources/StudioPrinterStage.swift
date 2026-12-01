import Foundation

/// Where a planned stage sits relative to the printer's current stage.
enum StudioPrinterStageStatus: Equatable, Sendable { case done, current, upcoming }

/// Bambu's stage codes (stg / stg_cur), named as DeviceManager.cpp
/// get_stage_string does, with tidied capitalisation.
enum StudioPrinterStage {
    private static let names: [String] = [
        "Printing",                                            // 0
        "Auto bed leveling",
        "Heatbed preheating",
        "Vibration compensation",
        "Changing filament",
        "M400 pause",                                          // 5
        "Paused (filament ran out)",
        "Heating nozzle",
        "Calibrating dynamic flow",
        "Scanning bed surface",
        "Inspecting first layer",                              // 10
        "Identifying build plate type",
        "Calibrating Micro Lidar",
        "Homing toolhead",
        "Cleaning nozzle tip",
        "Checking extruder temperature",                       // 15
        "Paused by the user",
        "Pause (front cover fall off)",
        "Calibrating the Micro Lidar",
        "Calibrating flow ratio",
        "Pause (nozzle temperature malfunction)",              // 20
        "Pause (heatbed temperature malfunction)",
        "Filament unloading",
        "Pause (step loss)",
        "Filament loading",
        "Motor noise cancellation",                            // 25
        "Pause (AMS offline)",
        "Pause (low speed of the heatbreak fan)",
        "Pause (chamber temperature control problem)",
        "Cooling chamber",
        "Pause (G-code inserted by user)",                     // 30
        "Motor noise showoff",
        "Pause (nozzle clumping)",
        "Pause (cutter error)",
        "Pause (first layer error)",
        "Pause (nozzle clog)",                                 // 35
        "Measuring motion precision",
        "Enhancing motion precision",
        "Measure motion accuracy",
        "Nozzle offset calibration",
        "High-temperature auto bed leveling",                  // 40
        "Auto check: quick release lever",
        "Auto check: door and upper cover",
        "Laser calibration",
        "Auto check: platform",
        "Confirming BirdsEye camera location",                 // 45
        "Calibrating BirdsEye camera",
        "Auto bed leveling: phase 1",
        "Auto bed leveling: phase 2",
        "Heating chamber",
        "Adjusting heatbed temperature",                       // 50
        "Printing calibration lines",
        "Auto check: material",
        "Live View camera calibration",
        "Waiting for heatbed to reach target temperature",
        "Auto check: material position",                       // 55
        "Cutting module offset calibration",
        "Measuring surface",
        "Thermal preconditioning for first layer optimization",
        "Homing blade holder",
        "Calibrating camera offset",                           // 60
        "Calibrating blade holder position",
        "Hotend pick and place test",
        "Waiting for the chamber temperature to equalize",
        "Preparing hotend",
        "Calibrating the detection position of nozzle clumping", // 65
        "Purifying the chamber air",
        "Measuring rotary attachment",
        "The toolhead moves above the purge chute",
        "Cooling down the nozzle",
        "The toolhead moves to the center of the heatbed",     // 70
        "Active arc fitting",
        "Hotend type detection",
        "Build plate alignment detection",
        "Heatbed surface foreign object detection",
        "Heatbed underside foreign object detection",          // 75
        "Pre-extrusion before printing",
        "Preparing AMS",                                       // 77
    ]

    /// Codes whose Bambu text starts with "Pause"/"Paused".
    private static let pauses: Set<Int> = [6, 16, 17, 20, 21, 23, 26, 27, 28, 30, 32, 33, 34, 35]

    /// Bambu's text for a stage code, or nil for an unknown code.
    static func name(_ code: Int) -> String? {
        names.indices.contains(code) ? names[code] : nil
    }

    /// Whether the stage means the print is paused.
    static func isPause(_ code: Int) -> Bool { pauses.contains(code) }
}

extension StudioPrinterSnapshot {
    /// The planned preparation steps with done/current/upcoming state, from stg + stg_cur (empty when not reported).
    /// Positions follow the first match, as get_curr_stage_idx does. With no
    /// match every step is upcoming (Bambu ticks nothing).
    var stageSteps: [(code: Int, name: String, status: StudioPrinterStageStatus)] {
        let index = stage.flatMap { current in stageList.firstIndex(of: current) }
        return stageList.enumerated().map { offset, code in
            let status: StudioPrinterStageStatus = index.map { offset < $0 ? .done : (offset == $0 ? .current : .upcoming) } ?? .upcoming
            return (code: code, name: StudioPrinterStage.name(code) ?? "Stage \(code)", status: status)
        }
    }

    /// The current activity sentence, e.g. "Auto bed leveling", or nil.
    /// Like Bambu's get_curr_stage, only while a stage plan is reported. Some
    /// firmware leaves stg_cur at 0 when idle, so "Printing" needs a RUNNING
    /// job; a finished or failed job has no current activity.
    var activity: String? {
        guard let stage, !stageList.isEmpty, state != "FINISH", state != "FAILED" else { return nil }
        if stage == 0, state != "RUNNING" { return nil }
        return StudioPrinterStage.name(stage)
    }

    /// The tray a slot reference points at (AMS unit id + tray id; external spools 254/255), or nil.
    func tray(for slot: StudioPrinterSlotReference) -> StudioPrinterTray? {
        if slot.amsID == "254" || slot.amsID == "255" {
            // vir_slot IDs are 254/255; DevExtruderSystem maps 255 to the
            // main (right) extruder and 254 to the deputy (left) one.
            let physical = slot.amsID == "255" ? 0 : 1
            return externalSpools.first { Self.sameID($0.id, slot.amsID) }
                ?? externalSpools.first { $0.externalPhysicalExtruderID == physical }
        }
        guard let unit = ams.first(where: { Self.sameID($0.id, slot.amsID) }) else { return nil }
        return unit.trays.first { Self.sameID($0.id, slot.trayID) }
    }

    /// Short slot label: "A1".."D4" for AMS 0-3, "HT-A".. for 128+, "Ext" for 254/255.
    static func slotLabel(_ slot: StudioPrinterSlotReference) -> String {
        if slot.amsID == "254" || slot.amsID == "255" { return "Ext" }
        guard let amsID = Int(slot.amsID), let trayID = Int(slot.trayID) else { return "Slot" }
        if (0...3).contains(amsID), (0...3).contains(trayID) {
            return String(UnicodeScalar(65 + amsID)!) + String(trayID + 1)
        }
        if (128...152).contains(amsID) { return "HT-" + String(UnicodeScalar(65 + amsID - 128)!) }
        return "AMS \(amsID) · \(trayID + 1)"
    }

    /// Reported IDs are decimal strings; compare numerically when both parse.
    private static func sameID(_ reported: String?, _ wanted: String) -> Bool {
        guard let reported else { return false }
        if let lhs = Int(reported), let rhs = Int(wanted) { return lhs == rhs }
        return reported == wanted
    }
}
