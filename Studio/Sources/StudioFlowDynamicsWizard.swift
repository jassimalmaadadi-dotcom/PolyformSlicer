import Combine
import CryptoKit
import PrinterFileTransfer
import SwiftUI

// Bambu Studio's Flow Dynamics calibration wizard (CalibrationWizard*.cpp,
// CalibUtils.cpp, DeviceManager.cpp command_*_pa_calibration*, DevCalib.cpp),
// for the H2C. Device > Calibration > Flow dynamics pushes these pages.
//
// Automatic: the printer prints test lines and measures them. On printers
// with `fun` bit 40 (new auto) the test is a calibration project sliced on
// this iPad and sent like any print (project_file, subtask_name
// "auto_pa_line_calib_mode"); afterwards the printer's measurements are read
// with extrusion_cali_get_result and saved with extrusion_cali_set.
// By eye: the printer prints a numbered line or pattern test
// ("pa_line_calib_mode" / "pa_pattern_calib_mode"); the owner types the best
// value and it is saved the same way.
//
// Safety rules: starting the test print and stopping it are physical; each
// asks for a fresh confirmation and is checked against the newest report
// right before the one command. Saving and choosing a result write the
// printer's table; each is an explicit button, sent once, then read back.
// Reading results is read-only and capped. Closing the sheet never stops the
// printer. Nothing here retries a command.
//
// Pure decoding, gates, the exact command fields and the run state machine
// come first; the SwiftUI pages follow; the simulated printer is at the end.

// MARK: - Modes

enum StudioFlowDynamicsMethod: String, CaseIterable, Identifiable, Sendable {
    case automatic, byEye
    var id: String { rawValue }
    var title: String { self == .automatic ? "Automatic" : "By eye" }
    var detail: String {
        self == .automatic ? "The printer prints test lines and measures them."
                           : "The printer prints a test; you read the best value."
    }
}

/// The calibration print's mode. The raw value is the engine's calibrate mode;
/// `subtaskName` is the job name Bambu gives it (CalibUtils.cpp get_calib_mode_name).
enum StudioFlowDynamicsMode: String, CaseIterable, Codable, Sendable {
    case automatic = "auto_pa_line", line = "pa_line", pattern = "pa_pattern"

    var subtaskName: String { rawValue + "_calib_mode" }
    var isAutomatic: Bool { self == .automatic }

    init?(subtaskName: String?) {
        guard let subtaskName, let mode = Self.allCases.first(where: { $0.subtaskName == subtaskName }) else { return nil }
        self = mode
    }

    /// Every job name Bambu Studio gives a calibration print (CalibUtils.cpp:351-379,
    /// including its "retration" spelling). Skipping objects is off for all of them.
    static let calibrationSubtaskNames: Set<String> = [
        "pa_line_calib_mode", "auto_pa_line_calib_mode", "pa_pattern_calib_mode",
        "flow_rate_coarse_calib_mode", "flow_rate_fine_calib_mode", "temp_tower_calib_mode",
        "vol_speed_tower_calib_mode", "vfa_tower_calib_mode", "retration_tower_calib_mode",
    ]

    static func isCalibrationJob(_ name: String?) -> Bool { name.map(calibrationSubtaskNames.contains) ?? false }

    /// What people read for a job name: calibration prints get a plain title.
    static func displayJobName(_ name: String) -> String {
        if StudioFlowDynamicsMode(subtaskName: name) != nil { return "Flow dynamics calibration" }
        if calibrationSubtaskNames.contains(name) { return "Calibration print" }
        return name
    }

    /// The printer's own legacy automatic test (the firmware makes the G-code;
    /// CalibrationWizardPage.cpp get_obj_calibration_mode).
    static func isLegacyAutomaticFile(_ file: String?) -> Bool { file?.contains("auto_filament_cali") == true }
}

/// The build plates Bambu's calibration offers (PrintConfig curr_bed_type and
/// CalibUtils.cpp MachineBedTypeString).
enum StudioFlowDynamicsPlate: String, CaseIterable, Identifiable, Codable, Sendable {
    case cool = "Cool Plate", engineering = "Engineering Plate", smoothPEI = "High Temp Plate",
         texturedPEI = "Textured PEI Plate", supertack = "Supertack Plate"

    var id: String { rawValue }
    /// The engine's curr_bed_type value.
    var engineValue: String { rawValue }
    var title: String {
        switch self {
        case .cool: return "Cool Plate"
        case .engineering: return "Engineering Plate"
        case .smoothPEI: return "Smooth PEI Plate"
        case .texturedPEI: return "Textured PEI Plate"
        case .supertack: return "SuperTack Plate"
        }
    }
    /// project_file's bed_type for a calibration task.
    var printerCode: String {
        switch self {
        case .cool: return "pc"
        case .engineering: return "ep"
        case .smoothPEI: return "pei"
        case .texturedPEI: return "pte"
        case .supertack: return "suprtack"
        }
    }
}

// MARK: - Capability

/// What the printer's report allows (DeviceManager.cpp fun bits 7, 40, 60;
/// CalibrationWizardStartPage.cpp). Only the H2C is supported here.
struct StudioFlowDynamicsCapability: Equatable, Sendable {
    /// An H2C in 3D mode (StudioCalibrationProfile.models, device.type bit 0).
    var supported = false
    /// fun bit 7: is_support_pa_calibration (Automatic is offered).
    var automatic = false
    /// fun bit 40: IsSupportNewAutoCali (the automatic test is sliced on this iPad).
    var newAutomatic = false
    /// fun bit 60: the hotend rack (Nozzle ID names, nozzle_mapping).
    var rack = false

    init(supported: Bool = false, automatic: Bool = false, newAutomatic: Bool = false, rack: Bool = false) {
        self.supported = supported; self.automatic = automatic; self.newAutomatic = newAutomatic; self.rack = rack
    }

    init(_ snapshot: StudioPrinterSnapshot) {
        let report = StudioCalibrationReport(snapshot)
        supported = report.supported && report.fdmMode
        if let fun = snapshot.reportedFlags["fun"], !fun.isEmpty {
            automatic = StudioFlagBits.hex(fun, bit: 7) == true
            newAutomatic = StudioFlagBits.hex(fun, bit: 40) == true
            rack = StudioFlagBits.hex(fun, bit: 60) == true
        }
    }

    /// The methods the start page offers. Automatic on a printer without new
    /// auto needs the filament values of the printer's own legacy test
    /// (`legacyValuesAvailable`); without them only By eye is offered.
    func methods(legacyValuesAvailable: Bool = false) -> [StudioFlowDynamicsMethod] {
        guard supported else { return [] }
        let auto = automatic && (newAutomatic || legacyValuesAvailable)
        return auto ? [.automatic, .byEye] : [.byEye]
    }
}

// MARK: - Nozzles and slots

/// A mounted nozzle as the wizard needs it (device.nozzle.info, location extruder).
struct StudioFlowDynamicsNozzle: Equatable, Codable, Sendable {
    /// 0 right, 1 left.
    let extruderID: Int
    let diameter: Double?
    /// The nozzle type's flow letter for nozzle_id ("S", "H", "U", "B"), nil when unset.
    let flowLetter: String?
    /// The reported hotend serial, when the report carries one.
    var serial: String = ""

    var flowName: String? {
        switch flowLetter {
        case "S"?: return "Standard"
        case "H"?: return "High Flow"
        case "U"?: return "TPU High Flow"
        case "B"?: return "E3D High Flow"
        default: return nil
        }
    }
    /// The engine contract's nozzle_volume_type (E3D High Flow has none).
    var engineVolumeType: String? {
        switch flowLetter {
        case "S"?: return "Standard"
        case "H"?: return "High Flow"
        case "U"?: return "TPU High Flow"
        default: return nil
        }
    }
    /// _generate_nozzle_id: "H" + flow letter + "00-" + diameter.
    var nozzleIDCode: String { "H" + (flowLetter ?? "S") + "00-" + StudioFilamentCommand.diameterText(diameter ?? 0) }
    var sideName: String { StudioCalibrationHistory.nozzleName(extruderID) }

    /// "0.4 mm · Standard" (the rack's toolhead nozzle is "Nozzle R").
    func headline(rack: Bool) -> String {
        var parts = [diameter.map { String(format: "%.1f mm", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? "Size not set",
                     flowName ?? "Flow not set"]
        if rack && extruderID == 0 { parts.append("Nozzle R") }
        return parts.joined(separator: " · ")
    }

    init(extruderID: Int, diameter: Double?, flowLetter: String?, serial: String = "") {
        self.extruderID = extruderID; self.diameter = diameter; self.flowLetter = flowLetter; self.serial = serial
    }

    init(_ snapshot: StudioPrinterSnapshot, extruderID: Int) {
        let nozzle = snapshot.mountedNozzle(extruderID: extruderID)
        self.extruderID = extruderID
        diameter = nozzle?.diameter.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        flowLetter = nozzle?.flowName.map { name in
            switch name {
            case "High Flow": return "H"
            case "TPU High Flow": return "U"
            case "E3D High Flow": return "B"
            default: return "S"
            }
        }
        serial = Self.reportedSerial(snapshot, extruderID: extruderID)
    }

    private static func reportedSerial(_ snapshot: StudioPrinterSnapshot, extruderID: Int) -> String {
        let rows = snapshot.reportTree["device"]?.object?["nozzle"]?.object?["info"]?.array ?? []
        for row in rows {
            guard let fields = row.object, fields["id"]?.integerTokenText == String(extruderID) else { continue }
            return fields["sn"]?.text ?? ""
        }
        return ""
    }
}

/// One filament slot the wizard can calibrate.
struct StudioFlowDynamicsSlot: Identifiable, Equatable, Codable, Sendable {
    let amsID: Int
    let slotID: Int
    /// 0 right, 1 left.
    let extruderID: Int
    let filamentID: String
    let settingID: String
    let filamentName: String
    /// RRGGBB.
    let color: String
    let material: String

    var slot: StudioFilamentSlot { StudioFilamentSlot(amsID: amsID, slotID: slotID) }
    var id: String { "\(amsID)-\(slotID)" }
    var label: String { slot.displayName() }
    /// The global tray index extrusion_cali_* and ams_mapping use.
    var trayIndex: Int { slot.trayIndex }

    /// Every slot with a filament set, grouped by the nozzle it feeds. Slots
    /// whose nozzle can't be told apart are left out.
    static func inventory(_ snapshot: StudioPrinterSnapshot, names: (String) -> String? = { _ in nil }) -> [StudioFlowDynamicsSlot] {
        var trays: [(StudioFilamentSlot, StudioPrinterTray)] = []
        for unit in snapshot.ams where unit.isPresent != false {
            for tray in unit.trays { if let slot = StudioFilamentSlot(unit: unit, tray: tray) { trays.append((slot, tray)) } }
        }
        for tray in snapshot.externalSpools { if let slot = StudioFilamentSlot(external: tray) { trays.append((slot, tray)) } }
        return trays.compactMap { slot, tray in
            guard tray.isPresent != false, let filamentID = tray.filamentID, !filamentID.isEmpty,
                  let extruder = snapshot.extruderID(for: slot), [0, 1].contains(extruder) else { return nil }
            let name = names(filamentID).flatMap { $0.isEmpty ? nil : $0 } ?? tray.subBrand.flatMap { $0.isEmpty ? nil : $0 }
                ?? tray.material.flatMap { $0.isEmpty ? nil : $0 } ?? filamentID
            let color = String((tray.color ?? "808080").prefix(6)).uppercased()
            return StudioFlowDynamicsSlot(amsID: slot.amsID, slotID: slot.slotID, extruderID: extruder, filamentID: filamentID,
                                          settingID: tray.presetID ?? "", filamentName: name,
                                          color: color.count == 6 ? color : "808080", material: tray.material ?? "")
        }
    }
}

/// Which slots may be calibrated and why not (CalibUtils.cpp:51-54, 1930-2087).
enum StudioFlowDynamicsEligibility {
    /// Automatic refuses TPU 90A / 85A (not_support_auto_pa_cali_filaments).
    static let automaticUnsupportedFilaments: Set<String> = ["GFU03", "GFU04"]
    static let maximumAutomaticSlots = 8

    static func problem(_ slot: StudioFlowDynamicsSlot, nozzle: StudioFlowDynamicsNozzle, method: StudioFlowDynamicsMethod) -> String? {
        guard nozzle.diameter != nil, nozzle.flowName != nil else {
            return "Set the \(nozzle.sideName.lowercased())'s size and flow on the printer first."
        }
        // The engine has no flow type for E3D High Flow nozzles, for either method.
        if nozzle.engineVolumeType == nil { return "Polyform Slicer can't calibrate the E3D High Flow nozzle yet." }
        if method == .automatic {
            if automaticUnsupportedFilaments.contains(slot.filamentID) {
                return "Automatic calibration doesn't support this TPU. Use By eye."
            }
            if let diameter = nozzle.diameter, abs(diameter - 0.2) < 0.001 {
                return "Automatic calibration doesn't support 0.2 mm nozzles. Use By eye."
            }
            // check_tpu_volume_type_before_cali (CalibUtils.cpp:2147-2159).
            if nozzle.flowLetter == "U" { return "Automatic calibration doesn't support the TPU High Flow nozzle. Use By eye." }
        }
        return nil
    }

    /// Why a whole selection can't be calibrated together, or nil.
    static func selectionProblem(_ slots: [StudioFlowDynamicsSlot], nozzles: [Int: StudioFlowDynamicsNozzle],
                                 method: StudioFlowDynamicsMethod) -> String? {
        guard !slots.isEmpty else { return "Choose a filament." }
        if method == .byEye, slots.count != 1 { return "Choose one filament." }
        if slots.count > maximumAutomaticSlots { return "Choose up to \(maximumAutomaticSlots) filaments." }
        let diameters = Set(slots.compactMap { nozzles[$0.extruderID]?.diameter.map { Int(($0 * 100).rounded()) } })
        if diameters.count > 1 { return "Choose filaments on nozzles of the same size." }
        for slot in slots {
            guard let nozzle = nozzles[slot.extruderID] else { return "Set the nozzle on the printer first." }
            if let problem = problem(slot, nozzle: nozzle, method: method) { return problem }
        }
        return nil
    }
}

/// The by-eye test's range (CalibrationWizardPresetPage.cpp:2403-2410, CalibUtils.cpp:327, 2188-2195).
struct StudioFlowDynamicsRange: Equatable, Codable, Sendable {
    var start: Double
    var end: Double
    var step: Double

    static let directDrive = StudioFlowDynamicsRange(start: 0, end: 0.05, step: 0.005)
    /// The H2C bed depth (printable_area 345 × 320 mm).
    static let bedDepth = 320.0

    /// The lines the test prints, rounded up as Bambu counts them (CalibUtils.cpp:2191).
    var lineCount: Int { Int(((end - start) / step - 1e-9).rounded(.up)) + 1 }
    /// The pattern test's steps (the engine allows up to 100).
    static let maximumPatternSteps = 100.0

    static func parse(start: String, end: String, step: String) -> StudioFlowDynamicsRange? {
        func number(_ text: String) -> Double? {
            let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            guard let value = Double(cleaned), value.isFinite else { return nil }
            return value
        }
        guard let start = number(start), let end = number(end), let step = number(step) else { return nil }
        return StudioFlowDynamicsRange(start: start, end: end, step: step)
    }

    /// validate_input_k_value range rules and the line-test depth limit.
    func problem(pattern: StudioFlowDynamicsMode) -> String? {
        guard start >= 0, end <= 2, step >= 0.001, end >= start + step else {
            return "Use a start of 0 or more, an end up to 2, and a step of at least 0.001 that fits between them."
        }
        if pattern == .line, Double(lineCount) > (Self.bedDepth - 10) / 3.5 {
            return "That range has too many lines for the plate. Use a bigger step."
        }
        if pattern == .pattern, (end - start) / step > Self.maximumPatternSteps + 1e-9 {
            return "That range has too many steps for the pattern. Use a bigger step."
        }
        return nil
    }

    static func text(_ value: Double) -> String { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value) }
}

// MARK: - Engine request (contract shared with the engine)

/// The engine's "calibrate" request for this wizard. The engine replaces the
/// open project with the calibration project, which is then sliced and sent
/// like any project.
///
/// Contract (shared with the engine): "extruder" is the slicer's index (0
/// left, 1 right on two-nozzle printers); this side converts from the
/// printer's physical IDs (0 right, 1 left; StudioH2CLogicalExtruder) and the
/// engine does not. Filaments go left nozzle first, in the owner's order
/// within a nozzle. "printer" names the connected printer's preset for its
/// nozzle, so the test is built for that printer, not the open project's.
enum StudioFlowDynamicsEngine {
    struct Filament: Equatable, Sendable {
        /// The filament preset's name in the catalog.
        let preset: String
        /// "#RRGGBB".
        let color: String
        /// The slicer's extruder index (0 left, 1 right).
        let extruder: Int
        /// "Standard" | "High Flow" | "TPU High Flow" | "Hybrid".
        let nozzleVolumeType: String

        var fields: [String: Any] {
            ["preset": preset, "color": color, "extruder": extruder, "nozzle_volume_type": nozzleVolumeType]
        }
    }

    /// The slicer's extruder index for a physical extruder ID on a two-nozzle
    /// printer: physical 1 (left) is 0, physical 0 (right) is 1.
    static func logicalExtruder(_ physical: Int) -> Int {
        physical == StudioH2CLogicalExtruder.left.physicalExtruderID ? StudioH2CLogicalExtruder.left.rawValue
                                                                     : StudioH2CLogicalExtruder.right.rawValue
    }

    /// Automatic: up to 8 filaments on one plate.
    static func automatic(printer: String, diameter: Double, plate: StudioFlowDynamicsPlate, filaments: [Filament]) -> [String: Any] {
        ["command": "calibrate", "mode": StudioFlowDynamicsMode.automatic.rawValue, "printer": printer, "nozzle_diameter": diameter,
         "plate_type": plate.engineValue, "filaments": filaments.map(\.fields)]
    }

    /// By eye: one filament, pinned to its extruder, with the printed numbers,
    /// on the wizard's plate and nozzle size.
    static func byEye(_ mode: StudioFlowDynamicsMode, printer: String, diameter: Double, plate: StudioFlowDynamicsPlate,
                      range: StudioFlowDynamicsRange, filament: Filament) -> [String: Any] {
        ["command": "calibrate", "mode": mode.rawValue, "printer": printer, "start": range.start, "end": range.end, "step": range.step,
         "pass": 1, "extruder": filament.extruder, "print_numbers": true, "filament": filament.fields,
         "plate_type": plate.engineValue, "nozzle_diameter": diameter]
    }

    /// The request for a plan, with each slot's catalog preset name (plan
    /// order, which is left nozzle first) and the connected printer's preset.
    /// Nil when a nozzle has no engine flow type, a name is missing or the counts differ.
    static func request(for plan: StudioFlowDynamicsPlan, presets: [String], printer: String) -> [String: Any]? {
        guard presets.count == plan.slots.count, !plan.slots.isEmpty, !printer.isEmpty else { return nil }
        var filaments: [Filament] = []
        for (slot, preset) in zip(plan.slots, presets) {
            guard let volume = plan.nozzle(for: slot)?.engineVolumeType, !preset.isEmpty else { return nil }
            filaments.append(Filament(preset: preset, color: "#" + slot.color.uppercased(), extruder: logicalExtruder(slot.extruderID),
                                      nozzleVolumeType: volume))
        }
        if plan.mode.isAutomatic { return automatic(printer: printer, diameter: plan.diameter, plate: plan.plate, filaments: filaments) }
        guard filaments.count == 1, let range = plan.range else { return nil }
        return byEye(plan.mode, printer: printer, diameter: plan.diameter, plate: plan.plate, range: range, filament: filaments[0])
    }

    /// One entry of the answer's calibration.filaments (project filament order).
    struct ProjectFilament: Equatable, Sendable {
        /// Which request filament (plan slot) this project filament is.
        let requestIndex: Int
        /// The slicer's extruder index, when the answer names it.
        let extruder: Int?
        let preset: String?
        /// The hotend the engine planned it on, as the printer numbers it
        /// (nozzle_pos: the nozzle's own hotend is its physical extruder ID,
        /// rack hotend n is 0x10 + n), when the answer names it. The print's
        /// nozzle_mapping is built from it.
        var nozzlePosition: Int? = nil
    }

    /// The project's filaments from the engine's answer ("calibrated" →
    /// "calibration"): calibration.filaments[k] is project filament k + 1 and
    /// names its request filament by request_index, and its hotend by
    /// nozzle_pos. By eye has one filament and may come without the list
    /// (then calibration.extruder and calibration.nozzle_pos). Nil unless
    /// every requested filament appears exactly once, on the nozzle it was
    /// asked for.
    static func projectFilaments(_ calibration: [String: Any]?, plan: StudioFlowDynamicsPlan) -> [ProjectFilament]? {
        let count = plan.slots.count
        guard count > 0, let calibration else { return nil }
        guard let entries = calibration["filaments"] as? [[String: Any]] else {
            guard !plan.mode.isAutomatic, count == 1 else { return nil }
            let extruder = integer(calibration["extruder"])
            if calibration["extruder"] != nil, extruder != logicalExtruder(plan.slots[0].extruderID) { return nil }
            let hotend = integer(calibration["nozzle_pos"])
            if calibration["nozzle_pos"] != nil, hotend == nil { return nil }
            return [ProjectFilament(requestIndex: 0, extruder: extruder, preset: calibration["preset"] as? String, nozzlePosition: hotend)]
        }
        guard entries.count == count else { return nil }
        var result: [ProjectFilament] = []
        for (position, entry) in entries.enumerated() {
            guard let index = integer(entry["request_index"]), (0..<count).contains(index),
                  !result.contains(where: { $0.requestIndex == index }) else { return nil }
            if entry["filament"] != nil, integer(entry["filament"]) != position + 1 { return nil }
            let extruder = integer(entry["extruder"])
            if entry["extruder"] != nil, extruder != logicalExtruder(plan.slots[index].extruderID) { return nil }
            let hotend = integer(entry["nozzle_pos"])
            if entry["nozzle_pos"] != nil, hotend == nil { return nil }
            result.append(ProjectFilament(requestIndex: index, extruder: extruder, preset: entry["preset"] as? String, nozzlePosition: hotend))
        }
        return result
    }

    /// The answer's filaments for a plan, or the plain reason nothing is sent.
    static func checkedFilaments(_ calibration: [String: Any]?, plan: StudioFlowDynamicsPlan) throws -> [ProjectFilament] {
        guard let filaments = projectFilaments(calibration, plan: plan) else {
            throw StudioFlowDynamicsError.message("The calibration test doesn't match the chosen filaments. Nothing was sent.")
        }
        if let problem = hotendProblem(filaments, plan: plan) { throw StudioFlowDynamicsError.message(problem) }
        return filaments
    }

    /// Why the engine's hotends can't be printed, or nil. The wizard chooses
    /// no hotend, so each filament must calibrate on its nozzle's own one:
    /// the slot's physical extruder ID (StudioFlowDynamicsPlan.hotend(for:)).
    static func hotendProblem(_ filaments: [ProjectFilament], plan: StudioFlowDynamicsPlan) -> String? {
        for filament in filaments where plan.slots.indices.contains(filament.requestIndex) {
            let slot = plan.slots[filament.requestIndex]
            if let position = filament.nozzlePosition, position != plan.hotend(for: slot) {
                return "The test was set up for another hotend than the one \(slot.label) feeds. Nothing was sent."
            }
        }
        return nil
    }

    /// A whole JSON number (never a boolean).
    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), abs(double) < 1e9 else { return nil }
        return Int(double)
    }
}

#if targetEnvironment(simulator)
/// UI tests only (simulator, STUDIO_UI_TEST_CALIBRATION_FIXTURE=1 in an
/// isolated test session): a canned calibration file stands in for the
/// engine step, so the wizard can be walked end to end offline. It names
/// nothing real and never reaches a printer outside the test fixture.
enum StudioFlowDynamicsUITestFixture {
    @MainActor
    static func prepared(_ plan: StudioFlowDynamicsPlan,
                         environment: [String: String] = ProcessInfo.processInfo.environment) async throws -> StudioFlowDynamicsPrepared? {
        guard environment["STUDIO_UI_TEST_CALIBRATION_FIXTURE"] == "1",
              environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil else { return nil }
        // The request goes through the real builder; the answer numbers the
        // filaments the way the engine does, which is not the order they were tapped.
        guard let request = StudioFlowDynamicsEngine.request(for: plan, presets: plan.slots.map { "Fixture " + $0.filamentName },
                                                             printer: "Fixture H2C 0.4 nozzle") else {
            throw StudioFlowDynamicsError.message("This nozzle can't be calibrated from Polyform Slicer yet.")
        }
        // The engine and slice take a moment; the alerts before and after never overlap.
        try await Task.sleep(for: .milliseconds(600))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flow-dynamics-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(plan.mode.subtaskName + ".gcode.3mf")
        let bytes = Data(("synthetic calibration project " + plan.mode.subtaskName).utf8)
        try bytes.write(to: file)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let source = String(repeating: "c", count: 40)
        let receipt: [String: Any] = ["schema_version": 1, "structurally_verified": true, "physical_print_qualified": false,
            "revision": 1, "source_sha": source, "archive_sha256": hash, "gcode_sha256": String(repeating: "d", count: 64),
            "path": file.standardizedFileURL.path]
        let package = try StudioPrintPackage(path: file.standardizedFileURL.path, receipt: receipt, expectedRevision: 1, sourceCommit: source)
        return try StudioFlowDynamicsPrepared(package: package, minutes: plan.mode.isAutomatic ? 14 : 9,
                                              calibration: engineAnswer(request), plan: plan)
    }

    /// The engine's calibration answer for a request (DocumentSession.cpp:
    /// left nozzle first, request order within a nozzle; filament k + 1 names
    /// its request_index, and its hotend: with none chosen, the nozzle's own,
    /// physical_extruder_map [1, 0]).
    static func engineAnswer(_ request: [String: Any]) -> [String: Any] {
        let filaments = (request["filaments"] as? [[String: Any]]) ?? ((request["filament"] as? [String: Any]).map { [$0] } ?? [])
        let order = filaments.indices.sorted {
            ((filaments[$0]["extruder"] as? Int) ?? 0, $0) < ((filaments[$1]["extruder"] as? Int) ?? 0, $1)
        }
        let mode = request["mode"] as? String ?? ""
        return ["mode": mode, "title": mode + "_calib_mode", "subtask_name": mode + "_calib_mode",
                "display_title": "Flow dynamics calibration",
                "filaments": order.enumerated().map { position, index -> [String: Any] in
                    let extruder = filaments[index]["extruder"] as? Int ?? 0
                    return ["filament": position + 1, "request_index": index, "extruder": extruder,
                            "preset": filaments[index]["preset"] ?? "",
                            "nozzle_pos": StudioH2CLogicalExtruder(rawValue: extruder)?.physicalExtruderID ?? 0]
                }]
    }
}
#endif

// MARK: - Commands

/// The exact fields Bambu Studio sends (DeviceManager.cpp). The store adds sequence_id.
enum StudioFlowDynamicsCommand {
    /// "envelope.command" routes this wizard adds (StudioMQTTCodec.appCommandRoutes).
    /// extrusion_cali_set and extrusion_cali_get are already the calibration sheet's;
    /// extrusion_cali_sel is a filament route.
    static let routes: Set<String> = ["print.extrusion_cali_get_result", "print.extrusion_cali", "print.extrusion_cali_sel"]

    /// command_get_pa_calibration_result. nil asks for every diameter (Bambu does
    /// that only on a directly connected rack): nozzle_diameter "".
    static func getResult(diameter: Double?) -> [String: Any] {
        ["command": "extrusion_cali_get_result", "nozzle_diameter": diameter.map(StudioFilamentCommand.diameterText) ?? ""]
    }

    /// One row of extrusion_cali_set (PACalibResult as Bambu fills it).
    struct SaveRow: Equatable, Sendable {
        var trayID: Int
        var caliIndex = -1
        var extruderID: Int
        var nozzleIDCode: String
        var diameter: Double
        var amsID = 0
        var slotID = 0
        var filamentID: String
        var settingID: String
        var name: String
        var k: Double
        var n = 0.0
        var nozzlePosition = -1
        var nozzleSN = ""
    }

    /// command_set_pa_calibration. Automatic sends n_coef as std::to_string,
    /// by eye the literal "0.0". cali_idx only when ≥ 0; nozzle_pos and
    /// nozzle_sn only when nozzle_pos ≥ 0. Nil when there is nothing to save.
    static func save(_ rows: [SaveRow], automatic: Bool) -> [String: Any]? {
        guard let first = rows.first else { return nil }
        let filaments: [[String: Any]] = rows.map { row in
            var fields: [String: Any] = ["tray_id": row.trayID, "extruder_id": row.extruderID, "nozzle_id": row.nozzleIDCode,
                "nozzle_diameter": StudioFilamentCommand.diameterText(row.diameter), "ams_id": row.amsID, "slot_id": row.slotID,
                "filament_id": row.filamentID, "setting_id": row.settingID, "name": row.name,
                "k_value": StudioCalibrationCommand.floatText(row.k),
                "n_coef": automatic ? StudioCalibrationCommand.floatText(row.n) : "0.0"]
            if row.caliIndex >= 0 { fields["cali_idx"] = row.caliIndex }
            if row.nozzlePosition >= 0 { fields["nozzle_pos"] = row.nozzlePosition; fields["nozzle_sn"] = row.nozzleSN }
            return fields
        }
        return ["command": "extrusion_cali_set", "nozzle_diameter": StudioFilamentCommand.diameterText(first.diameter),
                "filaments": filaments]
    }

    /// commnad_select_pa_calibration: the slot uses this saved result.
    static func select(_ slot: StudioFilamentSlot, caliIndex: Int, filamentID: String, diameter: Double,
                       nozzlePosition: Int = -1, nozzleSN: String = "") -> [String: Any] {
        var fields: [String: Any] = ["command": "extrusion_cali_sel", "tray_id": slot.trayIndex, "ams_id": slot.amsID,
            "slot_id": slot.isExternal || slot.isHT ? 0 : slot.slotID, "cali_idx": caliIndex, "filament_id": filamentID,
            "nozzle_diameter": StudioFilamentCommand.diameterText(diameter)]
        if nozzlePosition >= 0 { fields["nozzle_pos"] = nozzlePosition; fields["nozzle_sn"] = nozzleSN }
        return fields
    }

    /// The legacy automatic test's filament values (from the filament preset:
    /// nozzle temperature, the plate's bed temperature, max volumetric speed).
    struct LegacyFilament: Equatable, Sendable {
        let slot: StudioFlowDynamicsSlot
        let nozzle: StudioFlowDynamicsNozzle
        let bedTemperature: Int
        let nozzleTemperature: Int
        let maxVolumetricSpeed: Double
    }

    /// command_start_pa_calibration (mode 0): the firmware makes the test itself.
    static func legacyStart(_ filaments: [LegacyFilament]) -> [String: Any]? {
        guard let first = filaments.first else { return nil }
        let diameter = StudioFilamentCommand.diameterText(first.nozzle.diameter ?? 0)
        return ["command": "extrusion_cali", "nozzle_diameter": diameter, "mode": 0,
                "filaments": filaments.map { item -> [String: Any] in
                    ["tray_id": item.slot.trayIndex, "extruder_id": item.slot.extruderID, "bed_temp": item.bedTemperature,
                     "filament_id": item.slot.filamentID, "setting_id": item.slot.settingID, "nozzle_temp": item.nozzleTemperature,
                     "ams_id": item.slot.amsID, "slot_id": item.slot.slot.isExternal || item.slot.slot.isHT ? 0 : item.slot.slotID,
                     "nozzle_id": item.nozzle.nozzleIDCode, "nozzle_diameter": StudioFilamentCommand.diameterText(item.nozzle.diameter ?? 0),
                     "max_volumetric_speed": StudioCalibrationCommand.floatText(item.maxVolumetricSpeed)]
                }]
    }
}

// MARK: - Results

/// An extrusion_cali_get_result reply (DevCalib.cpp ExtrusionCalibGetResultParse).
enum StudioFlowDynamicsResults {
    enum Reply: Equatable {
        case rows([StudioCalibrationRecord])
        /// result "fail" with reason and err_code: no results (yet).
        case failed(reason: String, code: Int)
        /// Not a results reply.
        case unreadable
    }

    /// Rows keep every Bambu field; K outside 0...10 is dropped; a row without a
    /// diameter takes the reply's; on new-auto printers tray_id is recomputed
    /// from ams_id / slot_id.
    static func parse(_ reply: [String: Any], newAutomatic: Bool) -> Reply {
        if reply["result"] as? String == "fail", let reason = reply["reason"] as? String, reply["err_code"] != nil {
            return .failed(reason: reason, code: (reply["err_code"] as? NSNumber)?.intValue
                           ?? (reply["err_code"] as? String).flatMap { Int($0) } ?? 0)
        }
        var reply = reply
        if newAutomatic, let rows = reply["filaments"] as? [[String: Any]] {
            // GetTrayIdByAmsSlotId, for rows that carry a tray_id.
            reply["filaments"] = rows.map { row -> [String: Any] in
                guard row["tray_id"] != nil else { return row }
                var row = row
                let ams = (row["ams_id"] as? NSNumber)?.intValue ?? 0, slot = (row["slot_id"] as? NSNumber)?.intValue ?? 0
                row["tray_id"] = StudioFilamentSlot(amsID: ams, slotID: slot).trayIndex
                return row
            }
        }
        guard let records = StudioCalibrationRecord.parse(reply: reply) else { return .unreadable }
        return .rows(records)
    }

    /// confidence 0 is a result; 1 (uncertain) and 2 (failed) are shown as no result and never saved.
    static func isUsable(_ record: StudioCalibrationRecord) -> Bool { record.confidence == 0 }

    /// A result's default name, short and plain: "PLA Basic · A1 · Right"
    /// ("Rack 3" for a result reported for a hotend on the rack). The slot
    /// keeps names apart within one save; the filament part is shortened so
    /// the name fits the printer's 40 characters (CalibUtils.cpp validate_input_name).
    static func defaultName(filament: String, slotLabel: String, extruderID: Int, rack: Bool = false, nozzlePosition: Int = -1) -> String {
        let nozzle = extruderID == 1 ? "Left" : (rack && nozzlePosition >= 0x10 ? "Rack \((nozzlePosition & 0x0f) + 1)" : "Right")
        let suffix = " · " + slotLabel + " · " + nozzle
        let room = max(0, maximumNameLength - suffix.unicodeScalars.count)
        let whole = Array(filament.trimmingCharacters(in: .whitespaces).unicodeScalars)
        var kept = Array(whole.prefix(room))
        // Shortened between words when it can be.
        if whole.count > room, whole[room] != " ", let space = kept.lastIndex(of: " ") { kept = Array(kept[..<space]) }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: kept)
        let head = String(scalars).trimmingCharacters(in: .whitespaces)
        return head.isEmpty ? String((slotLabel + " · " + nozzle).unicodeScalars.prefix(maximumNameLength)) : head + suffix
    }

    /// The printer's limit for a result's name (code points, as wxString counts).
    static let maximumNameLength = 40

    /// Two rows of one save that the printer would keep only one of (Bambu's
    /// can_save_cali_result: same name and filament, and on two-nozzle
    /// printers the same nozzle and flow). Returns the first such name.
    static func duplicateName(_ rows: [(name: String, filamentID: String, extruderID: Int, nozzleIDCode: String)]) -> String? {
        for (index, row) in rows.enumerated() {
            let clash = rows[..<index].contains { other in
                other.name == row.name && other.filamentID == row.filamentID && other.extruderID == row.extruderID
                    && other.nozzleIDCode == row.nozzleIDCode
            }
            if clash { return row.name }
        }
        return nil
    }
}

// MARK: - Run

/// Follows the calibration print in the printer's report. FINISH is a result
/// and FAILED a stop, claimed only with this run's job name, only after the
/// printer's state moved away from the one it showed just before the start
/// was sent (or the run was seen preparing or printing), and, for a print
/// Studio sent, only when gcode_file names this send's uploaded file. The
/// report is merged from partial updates, so a FINISH left from the last
/// print next to a new job name or file proves nothing (StudioLANStartWatch
/// reads it the same way). Anything else after the run is "ended" with no
/// claim (Bambu: DeviceManager.cpp:2487-2494, CaliPage.cpp:208-233).
/// A state change missed while Studio wasn't watching (a relaunch, the page
/// closed meanwhile) is settled only by a full report: observeFullReport.
struct StudioFlowDynamicsRun: Equatable, Codable, Sendable {
    enum Phase: String, Equatable, Codable, Sendable {
        /// Sent (or maybe sent); the report doesn't show it yet.
        case waiting
        case preparing, running, finished, stopped
        /// The printer moved on without FINISH or FAILED for this run.
        case ended
    }

    struct Report: Equatable, Codable, Sendable {
        var state: String?
        var jobName: String?
        var gcodeFile: String?

        init(state: String?, jobName: String?, gcodeFile: String? = nil) {
            self.state = state?.uppercased(); self.jobName = jobName; self.gcodeFile = gcodeFile
        }
        init(_ snapshot: StudioPrinterSnapshot) {
            self.init(state: snapshot.state, jobName: snapshot.jobName, gcodeFile: snapshot.gcodeFile)
        }
    }

    let mode: StudioFlowDynamicsMode
    /// The printer's own legacy test (extrusion_cali): matched by its file.
    var legacy = false
    private(set) var phase: Phase = .waiting
    private(set) var sawRunning = false
    /// The printer's report just before the start was sent (nil for a run
    /// picked up from the report alone).
    private(set) var baseline: Report?
    /// This send's uploaded file name without its extension (a name used
    /// once): gcode_file must contain it before the run is claimed. Nil when
    /// there is no file to check (the legacy test, a run picked up from the
    /// report alone); empty when the send's file is unknown, so nothing is claimed.
    private(set) var marker: String?
    /// gcode_state has been reported with a value other than the baseline's
    /// since the start was sent, so a FINISH or FAILED seen from then on is new.
    private(set) var stateMoved = false

    init(mode: StudioFlowDynamicsMode, legacy: Bool = false, phase: Phase = .waiting, sawRunning: Bool = false,
         baseline: Report? = nil, marker: String? = nil) {
        self.mode = mode; self.legacy = legacy; self.phase = phase; self.sawRunning = sawRunning; self.baseline = baseline
        self.marker = marker
    }

    /// The marker for an uploaded file name, as StudioLANStartWatch reads it.
    static func marker(uploadedFile: String) -> String { String(uploadedFile.prefix { $0 != "." }) }

    private enum CodingKeys: String, CodingKey { case mode, legacy, phase, sawRunning, baseline, marker, stateMoved }

    /// A record saved before a field existed reads it as unset.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = try values.decode(StudioFlowDynamicsMode.self, forKey: .mode)
        legacy = try values.decodeIfPresent(Bool.self, forKey: .legacy) ?? false
        phase = try values.decodeIfPresent(Phase.self, forKey: .phase) ?? .waiting
        sawRunning = try values.decodeIfPresent(Bool.self, forKey: .sawRunning) ?? false
        baseline = try values.decodeIfPresent(Report.self, forKey: .baseline)
        marker = try values.decodeIfPresent(String.self, forKey: .marker)
        stateMoved = try values.decodeIfPresent(Bool.self, forKey: .stateMoved) ?? false
    }

    static let activeStates: Set<String> = ["PREPARE", "SLICING", "RUNNING", "PAUSE"]

    /// A run picked up from the report alone (the sheet reopened or Studio
    /// relaunched mid-run): only while the calibration job is current.
    static func resumed(from report: Report) -> StudioFlowDynamicsRun? {
        guard let state = report.state, activeStates.contains(state) else { return nil }
        if let mode = StudioFlowDynamicsMode(subtaskName: report.jobName) {
            var run = StudioFlowDynamicsRun(mode: mode)
            run.observe(report)
            return run
        }
        if StudioFlowDynamicsMode.isLegacyAutomaticFile(report.gcodeFile) {
            var run = StudioFlowDynamicsRun(mode: .automatic, legacy: true)
            run.observe(report)
            return run
        }
        return nil
    }

    func matches(_ report: Report) -> Bool {
        legacy ? StudioFlowDynamicsMode.isLegacyAutomaticFile(report.gcodeFile)
               : StudioFlowDynamicsMode(subtaskName: report.jobName) == mode
    }

    var isActive: Bool { [.waiting, .preparing, .running].contains(phase) }
    var isOver: Bool { [.finished, .stopped, .ended].contains(phase) }

    /// gcode_file names this send's file (always true when there is no file to check).
    func hasOurFile(_ report: Report) -> Bool {
        guard let marker else { return true }
        return !marker.isEmpty && (report.gcodeFile ?? "").contains(marker)
    }

    mutating func observe(_ report: Report) {
        guard let state = report.state else { return }
        // An empty state is no move (StudioLANStartWatch ignores it too).
        if let baseline, !state.isEmpty, state != baseline.state { stateMoved = true }
        let ours = matches(report)
        // Preparing or printing with this run's job name (the file may follow
        // later): shown, never a claim. After this run is over, only its own
        // file printed again starts it over.
        if ours, Self.activeStates.contains(state), !isOver || hasOurFile(report) {
            sawRunning = true
            phase = ["PREPARE", "SLICING"].contains(state) ? .preparing : .running
            return
        }
        guard !isOver else { return }
        if ours, state == "FINISH" || state == "FAILED", stateMoved || sawRunning, hasOurFile(report) {
            phase = state == "FINISH" ? .finished : .stopped
            return
        }
        guard sawRunning else { return } // never claim, or end, a run not seen
        // Seen printing, then another job, another file or idle: no claim.
        phase = .ended
    }

    /// A full report (state, job name and file in one message) received after
    /// Studio lost sight of the printer: relaunched, the page reopened on a
    /// saved run, or a new connection since the start was sent. A state change
    /// made meanwhile can't be seen any more, so FINISH or FAILED with this
    /// send's own file in that one message ends the run. Only for a print
    /// Studio sent (it names its file); a merged report never does this.
    mutating func observeFullReport(_ report: Report) {
        observe(report)
        guard !isOver, baseline != nil, let marker, !marker.isEmpty, let state = report.state,
              state == "FINISH" || state == "FAILED", matches(report), hasOurFile(report) else { return }
        phase = state == "FINISH" ? .finished : .stopped
    }

    /// The run waits for a full report to settle it: a print Studio sent,
    /// not seen to move or print yet.
    var needsFullReport: Bool { isActive && !sawRunning && !stateMoved && baseline != nil && !(marker ?? "").isEmpty }
}

/// The calibration in progress, kept across relaunches so the wizard comes
/// back to it (and to its results). Per printer; dropped after a day.
struct StudioFlowDynamicsRecord: Codable, Equatable, Sendable {
    var run: StudioFlowDynamicsRun
    var slots: [StudioFlowDynamicsSlot]
    var nozzles: [StudioFlowDynamicsNozzle]
    var plate: StudioFlowDynamicsPlate
    var startedAt: Date
    /// Result reads sent for this run (capped).
    var resultReads = 0

    static let lifetime: TimeInterval = 24 * 60 * 60
    static let maximumResultReads = 3
}

@MainActor struct StudioFlowDynamicsRecordStore {
    let defaults: UserDefaults
    let key: String

    /// The app's store for a printer (UI tests keep their own session's).
    static func application(serial: String?, environment: [String: String] = ProcessInfo.processInfo.environment) -> StudioFlowDynamicsRecordStore? {
        guard let serial, !serial.isEmpty else { return nil }
        let hash = SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02x", $0) }.joined()
        let session = environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:))
        return StudioFlowDynamicsRecordStore(defaults: .standard,
            key: "studio.flowDynamics.run." + hash + (session.map { "." + $0.uuidString } ?? ""))
    }

    func load(now: Date = Date()) -> StudioFlowDynamicsRecord? {
        guard let data = defaults.data(forKey: key),
              let record = try? JSONDecoder().decode(StudioFlowDynamicsRecord.self, from: data) else { return nil }
        guard now.timeIntervalSince(record.startedAt) < StudioFlowDynamicsRecord.lifetime else { clear(); return nil }
        return record
    }

    func save(_ record: StudioFlowDynamicsRecord) {
        if let data = try? JSONEncoder().encode(record) { defaults.set(data, forKey: key) }
    }

    func clear() { defaults.removeObject(forKey: key) }
}

// MARK: - Start

/// What the calibration print is made of, fixed when the owner taps Start.
struct StudioFlowDynamicsPlan: Equatable, Sendable {
    let mode: StudioFlowDynamicsMode
    /// Left nozzle first, in the owner's order within a nozzle: the order the
    /// engine request lists them (and the engine numbers its filaments by).
    let slots: [StudioFlowDynamicsSlot]
    let nozzles: [StudioFlowDynamicsNozzle]
    let plate: StudioFlowDynamicsPlate
    var range: StudioFlowDynamicsRange?
    var rack = false

    init(mode: StudioFlowDynamicsMode, slots: [StudioFlowDynamicsSlot], nozzles: [StudioFlowDynamicsNozzle],
         plate: StudioFlowDynamicsPlate, range: StudioFlowDynamicsRange? = nil, rack: Bool = false) {
        self.mode = mode
        self.slots = slots.enumerated().sorted {
            (StudioFlowDynamicsEngine.logicalExtruder($0.element.extruderID), $0.offset)
                < (StudioFlowDynamicsEngine.logicalExtruder($1.element.extruderID), $1.offset)
        }.map(\.element)
        self.nozzles = nozzles; self.plate = plate; self.range = range; self.rack = rack
    }

    /// StudioLANPrinter.idleStates: the states a print may start from.
    static let idleStates: Set<String> = ["IDLE", "FINISH", "FAILED"]

    var diameter: Double { slots.first.flatMap { slot in nozzles.first { $0.extruderID == slot.extruderID }?.diameter } ?? 0.4 }
    func nozzle(for slot: StudioFlowDynamicsSlot) -> StudioFlowDynamicsNozzle? { nozzles.first { $0.extruderID == slot.extruderID } }

    /// The hotend a slot calibrates on, as the printer numbers it
    /// (nozzle_pos). The wizard doesn't choose hotends, so it is the
    /// nozzle's own: the slot's physical extruder ID (0 right, 1 left), the
    /// engine's default too.
    func hotend(for slot: StudioFlowDynamicsSlot) -> Int { slot.extruderID }

    /// The project_file request for the sliced calibration project
    /// (CalibUtils.cpp send_to_print: 2370-2503 single, 2505-2643 multi).
    /// ams_mapping, ams_mapping2 and nozzle_mapping list the slots in the
    /// project's filament order, from the engine's answer (never tap order);
    /// nozzle_mapping is the hotend the engine planned each one on
    /// (nozzle_pos). bed_leveling true with auto_bed_leveling 0, flow_cali on
    /// only for Automatic, nozzle offset calibration auto (the H2C supports
    /// it), no timelapse, the real plate. Nil when the answer doesn't fit this plan.
    func lanRequest(_ prepared: StudioFlowDynamicsPrepared, printerSerialSHA256: String? = nil) -> StudioLANPrinter.Request? {
        let order = prepared.filaments.map(\.requestIndex)
        guard order.count == slots.count, Set(order) == Set(slots.indices),
              StudioFlowDynamicsEngine.hotendProblem(prepared.filaments, plan: self) == nil else { return nil }
        let ordered = order.map { slots[$0] }
        var request = StudioLANPrinter.Request(package: prepared.package, taskName: mode.subtaskName, plateIndex: 1,
            amsMapping: ordered.map(\.trayIndex),
            amsMapping2: ordered.map { ["ams_id": $0.amsID, "slot_id": $0.slot.isExternal || $0.slot.isHT ? 0 : $0.slotID] },
            // An answer without nozzle_pos (an older engine) planned the nozzle's own hotend.
            nozzleMapping: rack ? prepared.filaments.map { $0.nozzlePosition ?? hotend(for: slots[$0.requestIndex]) } : nil,
            useAMS: ordered.contains { !$0.slot.isExternal },
            bedLeveling: 0, flowCalibration: mode.isAutomatic ? 1 : 0,
            nozzleOffsetCalibration: StudioCalibrationProfile.h2c.nozzleOffset ? 2 : 0, timelapse: false,
            printerSerialSHA256: printerSerialSHA256)
        request.bedType = plate.printerCode
        request.bedLevelingOn = true
        return request
    }

    /// Whether the newest report still matches this plan and allows the
    /// start: idle, the same filament in each slot feeding the same nozzle,
    /// the same nozzles, no firmware update. Returns why not.
    func startProblem(_ snapshot: StudioPrinterSnapshot?, canSend: Bool, identityBlock: String?,
                      names: (String) -> String? = { _ in nil }) -> String? {
        guard canSend, let snapshot else { return "Connect to the printer on the local network to start." }
        if let identityBlock { return identityBlock }
        guard StudioFlowDynamicsCapability(snapshot).supported else {
            return "Flow dynamics calibration is available for the Bambu Lab H2C only."
        }
        let upgrade = snapshot.firmwareUpgradeState
        if upgrade.isUpdating || upgrade.forceUpgrade || upgrade.consistencyRequest { return "The printer is updating its firmware." }
        guard let state = snapshot.state?.uppercased(), Self.idleStates.contains(state) else {
            return "The printer is busy. Start when it is idle."
        }
        if snapshot.isChangingFilament { return "The printer is changing filament." }
        let current = StudioFlowDynamicsSlot.inventory(snapshot, names: names)
        for slot in slots {
            guard let now = current.first(where: { $0.id == slot.id }), now.filamentID == slot.filamentID,
                  now.extruderID == slot.extruderID else {
                return "The filament in \(slot.label) changed. Choose the filaments again."
            }
        }
        for nozzle in nozzles where slots.contains(where: { $0.extruderID == nozzle.extruderID }) {
            let now = StudioFlowDynamicsNozzle(snapshot, extruderID: nozzle.extruderID)
            guard now.diameter == nozzle.diameter, now.flowLetter == nozzle.flowLetter else {
                return "The \(nozzle.sideName.lowercased()) changed. Choose the filaments again."
            }
        }
        return nil
    }

    /// The confirmation's words.
    func confirmation(minutes: Int?) -> (title: String, message: String) {
        let time = minutes.map { " for about \($0) minutes" } ?? ""
        let what = mode == .pattern ? "a test pattern" : "test lines"
        return ("Start flow dynamics calibration?",
                "The printer will heat the bed and nozzles and print \(what)\(time). Clear the build plate.")
    }
}

/// What preparing a plan produced: the verified print file, its time, and
/// the engine's list of the project's filaments (which slot each one is).
struct StudioFlowDynamicsPrepared: Equatable, Sendable {
    let package: StudioPrintPackage
    let minutes: Int?
    /// calibration.filaments from the engine's answer, in project filament order.
    let filaments: [StudioFlowDynamicsEngine.ProjectFilament]

    init(package: StudioPrintPackage, minutes: Int?, filaments: [StudioFlowDynamicsEngine.ProjectFilament]) {
        self.package = package; self.minutes = minutes; self.filaments = filaments
    }

    /// From the engine's calibration answer; throws when it doesn't name every
    /// chosen filament exactly once on its nozzle, or plans one on another
    /// hotend than its nozzle's own (nothing is sent then).
    init(package: StudioPrintPackage, minutes: Int?, calibration: [String: Any]?, plan: StudioFlowDynamicsPlan) throws {
        self.init(package: package, minutes: minutes, filaments: try StudioFlowDynamicsEngine.checkedFilaments(calibration, plan: plan))
    }
}

/// What the wizard needs from the rest of the app. The sheet works without it
/// (the card then explains that calibration starts from the Device page).
struct StudioFlowDynamicsHost {
    /// Builds the calibration project in the engine, slices it on this iPad
    /// and returns the print file. Never contacts the printer. It replaces
    /// the open project, so the wizard asks first when `projectHasWork`.
    var prepare: @MainActor (StudioFlowDynamicsPlan) async throws -> StudioFlowDynamicsPrepared
    /// The direct-print ledger; the calibration print goes through it like any print.
    var lanPrinter: StudioLANPrinter
    /// Whether the open project has objects (the Calibration menu's test for
    /// "Replace the current project?").
    var projectHasWork: @MainActor () -> Bool = { false }
    /// Other ledgers and project state that must not be overtaken (read again right before the command).
    var blockedElsewhere: @MainActor () -> String? = { nil }
    /// Filament values for the printer's own legacy automatic test; nil when unknown.
    var legacyValues: (@MainActor ([StudioFlowDynamicsSlot], StudioFlowDynamicsPlate) async -> [StudioFlowDynamicsCommand.LegacyFilament]?)? = nil
}

enum StudioFlowDynamicsError: LocalizedError, Equatable {
    case message(String)
    /// A step after the engine had replaced the open project failed: the
    /// project is the calibration test now (the wizard doesn't ask again).
    case replaced(String)
    var errorDescription: String? {
        switch self { case .message(let text), .replaced(let text): return text }
    }
    var replacedProject: Bool { if case .replaced = self { return true }; return false }
}

// MARK: - Flow

/// The wizard's state and its few commands. One per open wizard; the
/// printer's report and the saved record bring a run back.
@MainActor final class StudioFlowDynamicsFlow: ObservableObject {
    enum Page: Equatable { case method, filaments, ready, running, results, manual, done }

    struct ResultRow: Identifiable, Equatable {
        let record: StudioCalibrationRecord
        let slot: StudioFlowDynamicsSlot?
        /// The slot's name ("A1", "HT-A"), also for a slot Studio didn't choose.
        let label: String
        var name: String
        var kText: String
        var usable: Bool { StudioFlowDynamicsResults.isUsable(record) }
        var id: String { "\(record.extruderID)-\(record.trayID)-\(record.caliIndex)" }
    }

    struct SavedSlot: Identifiable, Equatable {
        let slot: StudioFlowDynamicsSlot
        let name: String
        let k: Double
        /// The saved row's nozzle size.
        var diameter = 0.4
        /// The saved row in the printer's table, when the read-back found it.
        let caliIndex: Int?
        var id: String { slot.id }
    }

    let device: StudioDeviceStore
    let host: StudioFlowDynamicsHost?
    let names: (String) -> String?
    private let store: StudioFlowDynamicsRecordStore?

    @Published var page: Page = .method
    @Published var method: StudioFlowDynamicsMethod = .automatic
    @Published var pattern: StudioFlowDynamicsMode = .line
    @Published var selection: [String] = []
    @Published var plate: StudioFlowDynamicsPlate = .texturedPEI
    @Published var startText = StudioFlowDynamicsRange.text(StudioFlowDynamicsRange.directDrive.start)
    @Published var endText = StudioFlowDynamicsRange.text(StudioFlowDynamicsRange.directDrive.end)
    @Published var stepText = StudioFlowDynamicsRange.text(StudioFlowDynamicsRange.directDrive.step)
    @Published private(set) var prepared: (plan: StudioFlowDynamicsPlan, result: StudioFlowDynamicsPrepared)?
    @Published private(set) var preparing = false
    @Published private(set) var sending = false
    /// "Replace the current project?", asked before the engine builds the test.
    @Published var replacing: StudioFlowDynamicsPlan?
    @Published var confirming: StudioFlowDynamicsPlan?
    @Published var confirmingStop = false
    @Published private(set) var stopping = false
    @Published private(set) var record: StudioFlowDynamicsRecord?
    @Published var rows: [ResultRow] = []
    @Published private(set) var reading = false
    @Published private(set) var readFailed = false
    @Published var manualName = ""
    @Published var manualKText = ""
    @Published private(set) var saving = false
    @Published private(set) var saved: [SavedSlot] = []
    @Published private(set) var selecting: String?
    /// The one line for the sheet's thin bar.
    @Published var notice: (text: String, failure: Bool)?
    /// The open project is this wizard's own test (the engine built it since
    /// the wizard opened, even when a later step failed): building another
    /// doesn't ask again.
    private var ownsProject = false
    /// The connection the start was sent on, while this wizard has watched
    /// the run since sending it (nil for a run it brought back).
    private var sendSession: UUID?
    /// When this wizard brought back a saved run (system uptime): it didn't
    /// see the reports before then.
    private var resumedAt: TimeInterval?
    private var fullReports: AnyCancellable?

    init(device: StudioDeviceStore, host: StudioFlowDynamicsHost?, names: @escaping (String) -> String? = { _ in nil },
         store: StudioFlowDynamicsRecordStore? = nil) {
        self.device = device; self.host = host; self.names = names
        self.store = store ?? StudioFlowDynamicsRecordStore.application(serial: device.endpoint?.serial)
        let methods = self.methods
        if let first = methods.first { method = first }
        if methods.count < 2 { page = .filaments }
        restore()
        // Every message's own job fields (the snapshot merges them).
        fullReports = device.jobObservations.sink { [weak self] observation in self?.jobObserved(observation) }
    }

    // MARK: Derived

    var capability: StudioFlowDynamicsCapability { device.snapshot.map(StudioFlowDynamicsCapability.init) ?? .init() }
    var methods: [StudioFlowDynamicsMethod] { capability.methods(legacyValuesAvailable: host?.legacyValues != nil) }
    var usesLegacyAutomatic: Bool { method == .automatic && !capability.newAutomatic }
    var mode: StudioFlowDynamicsMode { method == .automatic ? .automatic : pattern }
    var nozzles: [Int: StudioFlowDynamicsNozzle] {
        guard let snapshot = device.snapshot else { return [:] }
        return [0: StudioFlowDynamicsNozzle(snapshot, extruderID: 0), 1: StudioFlowDynamicsNozzle(snapshot, extruderID: 1)]
    }
    var slots: [StudioFlowDynamicsSlot] { device.snapshot.map { StudioFlowDynamicsSlot.inventory($0, names: names) } ?? [] }
    var selectedSlots: [StudioFlowDynamicsSlot] { selection.compactMap { id in slots.first { $0.id == id } } }
    /// The ready page's list: the test's order (left nozzle first).
    var readySlots: [StudioFlowDynamicsSlot] { plan?.slots ?? selectedSlots }
    var range: StudioFlowDynamicsRange? { StudioFlowDynamicsRange.parse(start: startText, end: endText, step: stepText) }

    func problem(for slot: StudioFlowDynamicsSlot) -> String? {
        guard let nozzle = nozzles[slot.extruderID] else { return "Set the nozzle on the printer first." }
        return StudioFlowDynamicsEligibility.problem(slot, nozzle: nozzle, method: method)
    }

    var filamentsProblem: String? {
        if let problem = StudioFlowDynamicsEligibility.selectionProblem(selectedSlots, nozzles: nozzles, method: method) { return problem }
        if method == .byEye {
            guard let range else { return "Type the start, end and step." }
            return range.problem(pattern: pattern)
        }
        return nil
    }

    var plan: StudioFlowDynamicsPlan? {
        guard filamentsProblem == nil else { return nil }
        let used = Set(selectedSlots.map(\.extruderID))
        return StudioFlowDynamicsPlan(mode: mode, slots: selectedSlots,
                                      nozzles: nozzles.values.filter { used.contains($0.extruderID) }.sorted { $0.extruderID < $1.extruderID },
                                      plate: plate, range: method == .byEye ? range : nil, rack: capability.rack)
    }

    var run: StudioFlowDynamicsRun? { record?.run }
    var canSendLocal: Bool { device.canSendLocalPrinterCommands && device.identityChangeBlock == nil }

    // MARK: Navigation

    func next() {
        switch page {
        case .method: selection = []; page = .filaments
        case .filaments:
            if let problem = filamentsProblem { show(problem, failure: false); return }
            prepared = nil; page = .ready
        default: break
        }
    }

    /// Back within the set-up pages; nil when the wizard itself should close.
    func back() -> Bool {
        switch page {
        case .filaments where methods.count > 1: page = .method; return true
        case .ready: prepared = nil; page = .filaments; return true
        default: return false
        }
    }

    func toggle(_ slot: StudioFlowDynamicsSlot) {
        if let problem = problem(for: slot) { show(problem, failure: false); return }
        if let index = selection.firstIndex(of: slot.id) { selection.remove(at: index); return }
        if method == .byEye { selection = [slot.id]; return }
        guard selection.count < StudioFlowDynamicsEligibility.maximumAutomaticSlots else {
            show("Choose up to \(StudioFlowDynamicsEligibility.maximumAutomaticSlots) filaments.", failure: false); return
        }
        selection.append(slot.id)
    }

    func show(_ text: String, failure: Bool = true) { notice = (text, failure) }

    // MARK: Start

    /// Start calibration: slices the test on this iPad (no printer contact),
    /// then asks. Building the test replaces the open project, so when it has
    /// objects the Calibration menu's question comes first, before the engine
    /// is called. The automatic legacy test needs no slice.
    func tapStart() {
        guard !preparing, !sending, replacing == nil, let plan else { return }
        if let problem = plan.startProblem(device.snapshot, canSend: canSendLocal, identityBlock: device.identityChangeBlock, names: names) {
            show(problem); return
        }
        if usesLegacyAutomatic { confirming = plan; return }
        guard let host else { show("Open Device on this iPad to start a calibration."); return }
        if let prepared, prepared.plan == plan { confirming = plan; return }
        if !ownsProject, host.projectHasWork() { replacing = plan; return }
        prepare(plan, host: host)
    }

    /// "Replace": the engine builds the test now. Cancel only clears `replacing`.
    func confirmReplace(_ confirmed: StudioFlowDynamicsPlan) {
        replacing = nil
        guard !preparing, !sending, let host, let plan, plan == confirmed else { return }
        prepare(plan, host: host)
    }

    private func prepare(_ plan: StudioFlowDynamicsPlan, host: StudioFlowDynamicsHost) {
        preparing = true
        Task { @MainActor in
            defer { preparing = false }
            do {
                let result = try await host.prepare(plan)
                ownsProject = true
                guard page == .ready, self.plan == plan else { return }
                prepared = (plan, result)
                confirming = plan
            } catch {
                // The engine replaced the project before a later step failed: it is this wizard's test now.
                if (error as? StudioFlowDynamicsError)?.replacedProject == true { ownsProject = true }
                show((error as? LocalizedError)?.errorDescription ?? "The calibration test couldn't be prepared.")
            }
        }
    }

    var preparedMinutes: Int? { prepared.flatMap { $0.plan == plan ? $0.result.minutes : nil } }

    /// The confirmed start: checked again against the newest report, then the
    /// one print command through the direct-print ledger (never resent).
    func confirmStart(_ confirmed: StudioFlowDynamicsPlan) {
        confirming = nil
        guard !sending, let current = plan, current == confirmed else {
            show("The choices changed. Nothing was sent. Review them and start again."); return
        }
        if let problem = confirmed.startProblem(device.snapshot, canSend: canSendLocal, identityBlock: device.identityChangeBlock, names: names) {
            show(problem + " Nothing was sent."); return
        }
        if usesLegacyAutomatic { startLegacy(confirmed); return }
        let serialHash = device.endpoint.map { SHA256.hash(data: Data($0.serial.utf8)).map { String(format: "%02x", $0) }.joined() }
        guard let host, let prepared, prepared.plan == confirmed,
              let request = confirmed.lanRequest(prepared.result, printerSerialSHA256: serialHash) else {
            show("The test file isn't ready. Nothing was sent."); return
        }
        // The report as it is just before sending: the run's end is told apart from it.
        let baseline = device.snapshot.map(StudioFlowDynamicsRun.Report.init)
        let session = device.activitySessionID
        sending = true
        Task { @MainActor in
            defer { sending = false }
            var jobID: UUID?
            do {
                try await host.lanPrinter.start(request, device: device, blockedElsewhere: {
                    if let problem = confirmed.startProblem(self.device.snapshot, canSend: self.canSendLocal,
                                                            identityBlock: self.device.identityChangeBlock, names: self.names) {
                        return problem
                    }
                    return host.blockedElsewhere()
                }, created: { jobID = $0 })
            } catch {
                show((error as? LocalizedError)?.errorDescription ?? "The calibration couldn't be sent."); return
            }
            let job = jobID.flatMap { id in host.lanPrinter.jobs.first { $0.id == id } }
            switch job?.state {
            case .failed?, nil:
                show(job?.reason ?? "The calibration wasn't sent."); return
            case .uncertain?:
                show(job?.reason ?? "The printer didn't confirm the calibration. Check the printer's screen.", failure: false)
            default: break
            }
            // Only a report naming this send's uploaded file can end the run (empty when unknown: no claim).
            begin(confirmed, baseline: baseline, marker: job?.remoteFile.map(StudioFlowDynamicsRun.marker(uploadedFile:)) ?? "",
                  session: session)
        }
    }

    private func startLegacy(_ plan: StudioFlowDynamicsPlan) {
        guard let values = host?.legacyValues else { show("This printer's automatic test isn't available. Use By eye."); return }
        sending = true
        Task { @MainActor in
            defer { sending = false }
            guard let filaments = await values(plan.slots, plan.plate), filaments.count == plan.slots.count,
                  let fields = StudioFlowDynamicsCommand.legacyStart(filaments) else {
                show("The filament settings for the test couldn't be read. Nothing was sent."); return
            }
            // Checked again after the read: the report may have changed meanwhile.
            if let problem = plan.startProblem(device.snapshot, canSend: canSendLocal, identityBlock: device.identityChangeBlock, names: names) {
                show(problem + " Nothing was sent."); return
            }
            let baseline = device.snapshot.map(StudioFlowDynamicsRun.Report.init)
            let session = device.activitySessionID
            do {
                _ = try await device.sendControlCommand(fields, envelope: "print", timeout: 10)
            } catch {
                switch StudioCalibrationSendResult(error) {
                case .failed(let text): show(text); return
                case .uncertain(let text): show(text, failure: false)
                case .answered: break
                }
            }
            // The printer's own test has a fixed file name: matched by it, no marker.
            begin(plan, legacy: true, baseline: baseline, marker: nil, session: session)
        }
    }

    private func begin(_ plan: StudioFlowDynamicsPlan, legacy: Bool = false, baseline: StudioFlowDynamicsRun.Report?,
                       marker: String?, session: UUID) {
        let record = StudioFlowDynamicsRecord(run: StudioFlowDynamicsRun(mode: plan.mode, legacy: legacy, baseline: baseline, marker: marker),
                                              slots: plan.slots, nozzles: plan.nozzles, plate: plan.plate, startedAt: Date())
        self.record = record
        store?.save(record)
        // Watched from the send on: a full report settles it only after a new connection.
        sendSession = session; resumedAt = nil
        rows = []; saved = []; readFailed = false
        page = .running
        reportChanged(device.snapshot)
    }

    // MARK: Run

    /// Brings back a run from the saved record or from the report alone.
    private func restore() {
        let report = device.snapshot.map(StudioFlowDynamicsRun.Report.init)
        if var saved = store?.load() {
            if let report { saved.run.observe(report) }
            record = saved; store?.save(saved)
            // The reports since the start may have been missed (a relaunch, the page closed meanwhile).
            resumedAt = ProcessInfo.processInfo.systemUptime
            // A run that may have ended unseen waits for a full report: ask for one (a read).
            if saved.run.needsFullReport { device.refreshInventoryForSync() }
        } else if let report, let run = StudioFlowDynamicsRun.resumed(from: report) {
            let record = StudioFlowDynamicsRecord(run: run, slots: [], nozzles: [], plate: plate, startedAt: Date())
            self.record = record; store?.save(record)
        }
        guard let record else { return }
        switch record.run.phase {
        case .waiting, .preparing, .running, .stopped, .ended: page = .running
        case .finished: page = record.run.mode.isAutomatic ? .results : .manual; prepareResults()
        }
    }

    func reportChanged(_ snapshot: StudioPrinterSnapshot?) {
        guard let snapshot, var current = record else { return }
        current.run.observe(.init(snapshot))
        apply(current)
    }

    /// One printer message's own job fields. Only a full report counts, from
    /// the connection Studio has now, for this printer, and only after the
    /// wizard lost sight of the run: brought back (received after that), or
    /// a new connection since the start was sent. It can end a run whose
    /// state change was missed (StudioFlowDynamicsRun.observeFullReport).
    func jobObserved(_ observation: StudioDeviceStore.JobObservation?) {
        guard let observation, observation.report.messageKind == .full, let current = record, current.run.needsFullReport,
              observation.transportSessionID == device.activitySessionID, let serial = device.endpoint?.serial,
              observation.printerSerialSHA256 == SHA256.hash(data: Data(serial.utf8)).map({ String(format: "%02x", $0) }).joined()
        else { return }
        let sinceResume = resumedAt.map { observation.receipt.receivedUptime > $0 } ?? false
        let newConnection = sendSession.map { $0 != observation.transportSessionID } ?? false
        guard sinceResume || newConnection else { return }
        // A calibration print takes minutes: a full report in its first minute is more likely the
        // printer's last job than this one's end.
        guard Date().timeIntervalSince(current.startedAt) >= 60 else { return }
        var next = current
        next.run.observeFullReport(.init(state: observation.report[.state], jobName: observation.report[.jobName],
                                         gcodeFile: observation.report[.gcodeFile]))
        apply(next)
    }

    /// Keeps the newer run and moves the page with it.
    private func apply(_ current: StudioFlowDynamicsRecord) {
        guard let previous = record, current != previous else { return }
        var current = current
        let before = previous.run.phase
        let restarted = previous.run.isOver && current.run.isActive
        // Printed again after it was over: a new run, with its own result reads.
        if restarted { current.resultReads = 0 }
        record = current; store?.save(current)
        guard current.run.phase != before else { return }
        if current.run.phase == .finished, page == .running {
            page = current.run.mode.isAutomatic ? .results : .manual
            prepareResults()
        } else if [.preparing, .running].contains(current.run.phase), [.results, .manual].contains(page) {
            // Preparing or printing again: the page follows it, with Stop.
            rows = []; readFailed = false
            page = .running
        }
    }

    /// The results page as it opens: the first read goes by itself; a page
    /// opened again (Back, Close, a relaunch) offers Check again while reads are left.
    private func prepareResults() {
        guard let record else { return }
        if record.run.mode.isAutomatic {
            guard rows.isEmpty, !reading else { return }
            if record.resultReads == 0 { Task { await readResults() } }
            else { readFailed = true }
        } else if manualName.isEmpty, let slot = record.slots.first {
            manualName = StudioFlowDynamicsResults.defaultName(filament: slot.filamentName, slotLabel: slot.label,
                                                               extruderID: slot.extruderID)
        }
    }

    /// Stop: confirmed, re-checked against the newest report, sent once.
    func confirmStop() {
        confirmingStop = false
        guard let snapshot = device.snapshot, let run = record?.run, run.matches(.init(snapshot)),
              let state = snapshot.state?.uppercased(), ["RUNNING", "PAUSE", "PREPARE"].contains(state) else {
            show("The calibration isn't running. Nothing was sent."); return
        }
        guard device.canSendControlCommands, device.identityChangeBlock == nil else {
            show("Connect to the printer to stop the calibration."); return
        }
        stopping = true
        Task { @MainActor in
            defer { stopping = false }
            do { _ = try await device.sendControlCommand(StudioPrintControlCommand.stop(), envelope: "print", timeout: 10) }
            catch {
                switch StudioCalibrationSendResult(error) {
                case .failed(let text): show(text)
                case .uncertain(let text): show(text, failure: false)
                case .answered: break
                }
            }
        }
    }

    /// The wizard is finished with this run (Done, Try again).
    func closeRun() {
        store?.clear(); record = nil; rows = []; saved = []; prepared = nil
        sendSession = nil; resumedAt = nil
        manualName = ""; manualKText = ""; selection = []
        page = methods.count > 1 ? .method : .filaments
    }

    // MARK: Results

    var resultReadsLeft: Int { max(0, StudioFlowDynamicsRecord.maximumResultReads - (record?.resultReads ?? 0)) }
    var allFailed: Bool { !rows.isEmpty && !rows.contains(where: \.usable) }
    /// Check again is offered: a read came back empty (or the page was
    /// opened again) and reads are left.
    var canCheckAgain: Bool { readFailed && rows.isEmpty && !reading && resultReadsLeft > 0 }
    /// No results and no reads left: the page offers only Done.
    var resultsExhausted: Bool { rows.isEmpty && !reading && resultReadsLeft == 0 }

    /// Why the by-eye value can't be saved here, or nil. A test started on the
    /// printer or in another app doesn't say which slot it used.
    var manualSaveProblem: String? {
        guard let record, record.run.phase == .finished, !record.run.mode.isAutomatic else { return nil }
        guard let slot = record.slots.first, record.nozzles.contains(where: { $0.extruderID == slot.extruderID }) else {
            return "This test wasn't started in Polyform Slicer, so Polyform Slicer can't tell which filament it used. Save the value on the printer."
        }
        return nil
    }

    /// extrusion_cali_get_result (read-only), at FINISH and on Check again (capped).
    func readResults() async {
        guard var current = record, current.run.phase == .finished, !reading, resultReadsLeft > 0 else { return }
        guard device.canSendControlCommands else { readFailed = true; show("Connect to the printer to read the results."); return }
        reading = true
        defer { reading = false }
        current.resultReads += 1; record = current; store?.save(current)
        let diameter = current.nozzles.first?.diameter ?? device.snapshot?.mountedNozzle(extruderID: 0)?.diameter ?? 0.4
        do {
            let reply = try await device.sendControlCommand(StudioFlowDynamicsCommand.getResult(diameter: diameter), envelope: "print", timeout: 15)
            // The run may have started again while the reply was on its way: its rows are not this run's.
            guard record?.run.phase == .finished, record?.startedAt == current.startedAt else { return }
            switch StudioFlowDynamicsResults.parse(reply, newAutomatic: capability.newAutomatic) {
            case .rows(let records):
                readFailed = false
                rows = records.map { record in resultRow(record, slots: current.slots) }
                if rows.isEmpty { readFailed = true; show("The printer has no results yet.", failure: false) }
            case .failed:
                readFailed = true; show("The printer has no results yet.", failure: false)
            case .unreadable:
                readFailed = true; show("The printer's results couldn't be read.")
            }
        } catch {
            // A refusal ("fail" with err_code) arrives as an error from the store.
            readFailed = true
            show((error as? LocalizedError)?.errorDescription ?? "The printer's results couldn't be read.", failure: false)
        }
    }

    private func resultRow(_ record: StudioCalibrationRecord, slots: [StudioFlowDynamicsSlot]) -> ResultRow {
        let slot = slots.first { $0.trayIndex == record.trayID && $0.extruderID == record.extruderID }
            ?? self.slots.first { $0.trayIndex == record.trayID && $0.extruderID == record.extruderID }
        let filament = slot?.filamentName ?? names(record.filamentID) ?? record.filamentID
        let label = slot?.label ?? StudioFilamentSlot(amsID: record.amsID, slotID: record.slotID).displayName()
        let name = StudioFlowDynamicsResults.defaultName(filament: filament, slotLabel: label, extruderID: record.extruderID,
                                                         rack: capability.rack, nozzlePosition: record.nozzlePosition)
        return ResultRow(record: record, slot: slot, label: label, name: name, kText: record.kText)
    }

    /// Save to printer: one extrusion_cali_set for every usable row, then a read-back.
    func saveAutomatic() {
        guard !saving, let current = record else { return }
        let usable = rows.filter(\.usable)
        guard !usable.isEmpty else { return }
        // The printer would keep only one of two same-named results.
        if let name = StudioFlowDynamicsResults.duplicateName(usable.map {
            ($0.name, $0.record.filamentID, $0.record.extruderID, $0.record.nozzleIDCode)
        }) {
            show("'\(name)' is used twice. Give each result its own name."); return
        }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            let table = await readTable()
            var saveRows: [StudioFlowDynamicsCommand.SaveRow] = []
            for row in usable {
                var record = row.record
                record.caliIndex = -1
                switch StudioCalibrationHistory.validateEdit(record, name: row.name, kText: row.kText, history: table ?? []) {
                case .failure(let failure):
                    let text = failure.errorDescription ?? "Check the name and value."
                    show(row.label + ": " + text)
                    return
                case .success(let value):
                    saveRows.append(.init(trayID: row.record.trayID, extruderID: row.record.extruderID, nozzleIDCode: row.record.nozzleIDCode,
                        diameter: row.record.diameter, amsID: row.record.amsID, slotID: row.record.slotID,
                        filamentID: row.record.filamentID, settingID: row.record.settingID, name: value.name, k: value.k, n: row.record.n,
                        nozzlePosition: row.record.nozzlePosition, nozzleSN: row.record.nozzleSN))
                }
            }
            guard let fields = StudioFlowDynamicsCommand.save(saveRows, automatic: true) else { return }
            await send(fields, rows: saveRows, slots: usable.map { $0.slot }, record: current)
        }
    }

    /// By eye: the typed value for the one slot, saved like Bambu's manual result.
    func saveManual() {
        guard !saving, let current = record else { return }
        if let problem = manualSaveProblem { show(problem, failure: false); return }
        guard let slot = current.slots.first, let nozzle = current.nozzles.first(where: { $0.extruderID == slot.extruderID }) else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            let table = await readTable()
            var probe = StudioCalibrationRecord()
            probe.extruderID = slot.extruderID; probe.filamentID = slot.filamentID
            probe.flowLetter = Character(nozzle.flowLetter ?? "S"); probe.diameter = nozzle.diameter ?? 0.4; probe.caliIndex = -2
            switch StudioCalibrationHistory.validateEdit(probe, name: manualName, kText: manualKText, history: table ?? []) {
            case .failure(let failure): show(failure.errorDescription ?? "Check the name and value."); return
            case .success(let value):
                // Bambu's manual result: the slot's tray, ams_id / slot_id left at 0, n_coef "0.0".
                let row = StudioFlowDynamicsCommand.SaveRow(trayID: slot.trayIndex, extruderID: slot.extruderID,
                    nozzleIDCode: nozzle.nozzleIDCode, diameter: nozzle.diameter ?? 0.4, filamentID: slot.filamentID,
                    settingID: slot.settingID, name: value.name, k: value.k,
                    nozzlePosition: capability.rack ? slot.extruderID : -1, nozzleSN: capability.rack ? nozzle.serial : "")
                guard let fields = StudioFlowDynamicsCommand.save([row], automatic: false) else { return }
                await send(fields, rows: [row], slots: [slot], record: current)
            }
        }
    }

    private func send(_ fields: [String: Any], rows saveRows: [StudioFlowDynamicsCommand.SaveRow],
                      slots: [StudioFlowDynamicsSlot?], record current: StudioFlowDynamicsRecord) async {
        let result: StudioCalibrationSendResult
        do { _ = try await device.sendControlCommand(fields, envelope: "print", timeout: 10); result = .answered }
        catch { result = StudioCalibrationSendResult(error) }
        if case .failed(let text) = result { show(text); return }
        // Read the table back (a read, never a resend).
        let table = await readTable()
        var done: [SavedSlot] = []
        for (index, row) in saveRows.enumerated() {
            guard let slot = slots.indices.contains(index) ? slots[index] : nil else { continue }
            let shown = table?.first { item in
                item.name == row.name && item.filamentID == row.filamentID && item.extruderID == row.extruderID &&
                StudioCalibrationCommand.floatText(item.k) == StudioCalibrationCommand.floatText(row.k)
            }
            done.append(SavedSlot(slot: slot, name: row.name, k: row.k, diameter: row.diameter, caliIndex: shown?.caliIndex))
        }
        saved = done
        if table == nil { show("Saved, but the printer's table couldn't be read back. Refresh Saved results to check.", failure: false) }
        else if done.contains(where: { $0.caliIndex == nil }) { show("The printer answered, but its table doesn't show every result yet.", failure: false) }
        else if case .uncertain = result { show("The printer didn't confirm the save, but its table shows it.", failure: false) }
        page = .done
        _ = try? await device.refreshFlowProfiles()
    }

    private func readTable() async -> [StudioCalibrationRecord]? {
        guard let reply = try? await device.sendControlCommand(StudioCalibrationCommand.fetchHistory(), envelope: "print", timeout: 15) else { return nil }
        return StudioCalibrationRecord.parse(reply: reply)
    }

    /// The K a slot uses now, from the report (tray cali_idx and k).
    func current(_ saved: SavedSlot) -> (uses: Bool, k: Double?) {
        let tray = device.snapshot?.tray(for: saved.slot.slot)
        let uses = saved.caliIndex.map { tray?.caliIndex == $0 } ?? false
        return (uses, tray?.kValue)
    }

    /// Use for A1: extrusion_cali_sel, sent once; the report then shows the choice.
    func use(_ saved: SavedSlot) {
        guard selecting == nil, let index = saved.caliIndex, let record else { return }
        let nozzle = record.nozzles.first { $0.extruderID == saved.slot.extruderID }
        let fields = StudioFlowDynamicsCommand.select(saved.slot.slot, caliIndex: index, filamentID: saved.slot.filamentID,
            diameter: nozzle?.diameter ?? saved.diameter, nozzlePosition: capability.rack ? saved.slot.extruderID : -1,
            nozzleSN: capability.rack ? (nozzle?.serial ?? "") : "")
        selecting = saved.id
        Task { @MainActor in
            defer { selecting = nil }
            do { _ = try await device.sendControlCommand(fields, envelope: "print", timeout: 10) }
            catch {
                switch StudioCalibrationSendResult(error) {
                case .failed(let text): show(text)
                case .uncertain(let text): show(text, failure: false)
                case .answered: break
                }
            }
        }
    }

    func finish() {
        closeRun()
        Task { _ = try? await device.refreshFlowProfiles() }
    }
}

// MARK: - Pages

/// Device > Calibration > Flow dynamics. Fixed page size with the footer
/// pinned, so nothing moves between pages or for a notice.
struct StudioFlowDynamicsWizard: View {
    @StateObject private var flow: StudioFlowDynamicsFlow
    /// Observed so the pages follow the printer's reports.
    @ObservedObject private var device: StudioDeviceStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(device: StudioDeviceStore, host: StudioFlowDynamicsHost?, names: @escaping (String) -> String? = { _ in nil }) {
        _flow = StateObject(wrappedValue: StudioFlowDynamicsFlow(device: device, host: host, names: names))
        self.device = device
    }

    static let pageHeight: CGFloat = 600

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                content
                    .padding(StudioSpace.x20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            Rectangle().fill(StudioColor.divider).frame(height: 0.5)
            footer
                .padding(.horizontal, StudioSpace.x20).padding(.vertical, StudioSpace.x12)
                .frame(maxWidth: .infinity)
                .background(StudioColor.surface)
        }
        // One size for every page (the sheet never resizes between pages); it
        // fills a taller sheet so the footer stays on its bottom edge.
        .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? nil : Self.pageHeight,
               idealHeight: Self.pageHeight, maxHeight: .infinity)
        .background(StudioColor.window)
        .navigationTitle("Flow dynamics")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    if !flow.back() { dismiss() }
                } label: { Label("Back", systemImage: "chevron.backward").labelStyle(.titleAndIcon) }
                .disabled(flow.preparing || flow.sending)
                .accessibilityIdentifier("flow.back")
            }
        }
        .onChange(of: device.snapshot) { _, snapshot in flow.reportChanged(snapshot) }
        .studioNotice(flow.notice?.text, tone: flow.notice?.failure == true ? .failure : .info,
                      identifier: "flow.notice", dismiss: { flow.notice = nil })
        .modifier(StudioFlowDynamicsReplaceAlert(flow: flow))
        .alert(flow.confirming.map { $0.confirmation(minutes: flow.preparedMinutes).title } ?? "",
               isPresented: Binding(get: { flow.confirming != nil }, set: { if !$0 { flow.confirming = nil } }),
               presenting: flow.confirming) { plan in
            Button("Start") { flow.confirmStart(plan) }.accessibilityIdentifier("flow.confirm.start")
            Button("Cancel", role: .cancel) {}.accessibilityIdentifier("flow.confirm.cancel")
        } message: { plan in
            Text(plan.confirmation(minutes: flow.preparedMinutes).message)
        }
        .alert("Stop the calibration?", isPresented: $flow.confirmingStop) {
            Button("Stop", role: .destructive) { flow.confirmStop() }.accessibilityIdentifier("flow.confirm.stop")
            Button("Keep printing", role: .cancel) {}.accessibilityIdentifier("flow.confirm.keep")
        } message: {
            Text("The printer stops the test now. Nothing is saved.")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("flow.wizard")
    }

    @ViewBuilder private var content: some View {
        switch flow.page {
        case .method: methodPage
        case .filaments: filamentsPage
        case .ready: readyPage
        case .running: runningPage
        case .results: resultsPage
        case .manual: manualPage
        case .done: donePage
        }
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: StudioSpace.x12) {
            switch flow.page {
            case .method:
                Spacer(minLength: 0)
                primary("Next", id: "flow.next", enabled: true) { flow.next() }
            case .filaments:
                Spacer(minLength: 0)
                primary("Next", id: "flow.next", enabled: flow.filamentsProblem == nil) { flow.next() }
            case .ready:
                Spacer(minLength: 0)
                primary("Start calibration", id: "flow.start", enabled: !flow.preparing && !flow.sending && flow.plan != nil,
                        busy: flow.preparing || flow.sending) { flow.tapStart() }
            case .running:
                if flow.run?.isOver == true {
                    Spacer(minLength: 0)
                    secondary("Done", id: "flow.done") { flow.closeRun(); dismiss() }
                } else if flow.run?.phase == .waiting {
                    // Stops this iPad waiting; it sends nothing to the printer.
                    Button("Stop waiting") { flow.closeRun() }
                        .buttonStyle(.studioQuiet)
                        .disabled(flow.sending)
                        .accessibilityIdentifier("flow.forget")
                    Spacer(minLength: 0)
                    secondary("Close", id: "flow.close") { dismiss() }
                } else {
                    Button("Stop") { flow.confirmingStop = true }
                        .buttonStyle(.studioQuiet)
                        .disabled(flow.stopping)
                        .accessibilityIdentifier("flow.stop")
                    Spacer(minLength: 0)
                    secondary("Close", id: "flow.close") { dismiss() }
                }
            case .results:
                StudioFlowDynamicsResultsFooter(flow: flow, close: { flow.closeRun(); dismiss() })
            case .manual:
                Spacer(minLength: 0)
                primary("Save to printer", id: "flow.save",
                        enabled: !flow.saving && !flow.manualKText.isEmpty && flow.manualSaveProblem == nil,
                        busy: flow.saving) { flow.saveManual() }
            case .done:
                Spacer(minLength: 0)
                secondary("Done", id: "flow.finish") { flow.finish(); dismiss() }
            }
        }
        .frame(minHeight: StudioSize.minimumTarget)
    }

    // MARK: P1 Method

    private var methodPage: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            heading("How should the printer calibrate?", detail: "Flow dynamics tunes how each filament flows, for cleaner corners and walls.")
            VStack(spacing: 0) {
                ForEach(Array(flow.methods.enumerated()), id: \.element) { index, method in
                    if index > 0 { divider }
                    Button { flow.method = method } label: {
                        HStack(spacing: StudioSpace.x12) {
                            Image(systemName: flow.method == method ? "largecircle.fill.circle" : "circle")
                                .font(.title3)
                                .foregroundStyle(flow.method == method ? StudioColor.accent : StudioColor.textTertiary)
                            VStack(alignment: .leading, spacing: StudioSpace.x2) {
                                Text(method.title).studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                                Text(method.detail).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, StudioSpace.x12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(flow.method == method ? .isSelected : [])
                    .accessibilityIdentifier("flow.method." + method.rawValue)
                }
            }
            .padding(.horizontal, StudioSpace.x16)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        }
    }

    // MARK: P2 Filaments

    private var filamentsPage: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            heading(flow.method == .automatic ? "Choose filaments" : "Choose a filament",
                    detail: flow.method == .automatic ? "Up to 8, on nozzles of the same size." : "The test prints with this filament.")
            let columns = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x12))
                : AnyLayout(HStackLayout(alignment: .top, spacing: StudioSpace.x12))
            columns {
                nozzleColumn(1)
                nozzleColumn(0)
            }
            VStack(spacing: 0) {
                StudioMenuValue("Plate", selection: $flow.plate,
                                options: StudioFlowDynamicsPlate.allCases.map { (value: $0, label: $0.title) },
                                identifier: "flow.plate")
                    .frame(minHeight: StudioSize.minimumTarget)
                if flow.method == .byEye {
                    divider
                    StudioSegmented("Test", selection: $flow.pattern,
                                    options: [(value: .line, label: "Line"), (value: .pattern, label: "Pattern")],
                                    identifierPrefix: "flow.pattern")
                        .padding(.vertical, StudioSpace.x8)
                        .accessibilityIdentifier("flow.pattern")
                    divider
                    HStack(spacing: StudioSpace.x12) {
                        numberField("Start", text: $flow.startText, id: "flow.range.start")
                        numberField("End", text: $flow.endText, id: "flow.range.end")
                        numberField("Step", text: $flow.stepText, id: "flow.range.step")
                    }
                    .padding(.vertical, StudioSpace.x8)
                }
            }
            .padding(.horizontal, StudioSpace.x16)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        }
    }

    private func nozzleColumn(_ extruderID: Int) -> some View {
        let nozzle = flow.nozzles[extruderID]
        let slots = flow.slots.filter { $0.extruderID == extruderID }
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: StudioSpace.x2) {
                Text(StudioCalibrationHistory.nozzleName(extruderID)).studioFont(.sectionHeader).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityAddTraits(.isHeader)
                Text(nozzle?.headline(rack: flow.capability.rack) ?? "Not reported")
                    .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            }
            .padding(.vertical, StudioSpace.x8)
            if slots.isEmpty {
                Text("No filament set").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    .frame(minHeight: StudioSize.minimumTarget, alignment: .leading)
            }
            ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                if index > 0 { divider }
                slotRow(slot)
            }
        }
        .padding(.horizontal, StudioSpace.x16).padding(.bottom, StudioSpace.x4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("flow.nozzle.\(extruderID)")
    }

    private func slotRow(_ slot: StudioFlowDynamicsSlot) -> some View {
        let selected = flow.selection.contains(slot.id)
        let problem = flow.problem(for: slot)
        return Button { flow.toggle(slot) } label: {
            HStack(spacing: StudioSpace.x12) {
                chip(slot.color)
                VStack(alignment: .leading, spacing: StudioSpace.x2) {
                    Text(slot.filamentName).studioFont(.body)
                        .foregroundStyle(problem == nil ? StudioColor.textPrimary : StudioColor.textDisabled)
                        .lineLimit(1)
                    Text(slot.label).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                }
                Spacer(minLength: StudioSpace.x8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? StudioColor.accent : (problem == nil ? StudioColor.textTertiary : StudioColor.textDisabled))
            }
            .frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(slot.label), \(slot.filamentName)")
        .accessibilityValue(problem ?? (selected ? "Selected" : "Not selected"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("flow.slot." + slot.id)
    }

    // MARK: P3 Ready

    private var readyPage: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            HStack(alignment: .center, spacing: StudioSpace.x20) {
                StudioFlowDynamicsPicture(mode: flow.mode, colors: flow.readySlots.map(\.color))
                    .frame(width: 180, height: 130)
                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                    Text("Clear the plate.").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                    Text("Use the \(flow.plate.title).").studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    Text("The test opens as a new project.").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                }
            }
            VStack(spacing: 0) {
                ForEach(Array(flow.readySlots.enumerated()), id: \.element.id) { index, slot in
                    if index > 0 { divider }
                    HStack(spacing: StudioSpace.x12) {
                        chip(slot.color)
                        Text(slot.filamentName).studioFont(.body).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                        Spacer(minLength: StudioSpace.x8)
                        Text(slot.label + " · " + StudioCalibrationHistory.nozzleName(slot.extruderID))
                            .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    }
                    .frame(minHeight: StudioSize.minimumTarget)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("flow.summary." + slot.id)
                }
                divider
                HStack {
                    Text("Time").studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                    Spacer()
                    // Same height before and after the slice: no shift.
                    Text(flow.preparedMinutes.map { "About \($0) min" } ?? "–")
                        .studioFont(.value).foregroundStyle(StudioColor.textValue)
                }
                .frame(minHeight: StudioSize.minimumTarget)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("flow.summary.time")
                if let range = flow.plan?.range {
                    divider
                    HStack {
                        Text("Range").studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                        Spacer()
                        Text("\(StudioFlowDynamicsRange.text(range.start)) to \(StudioFlowDynamicsRange.text(range.end)), step \(StudioFlowDynamicsRange.text(range.step))")
                            .studioFont(.value).foregroundStyle(StudioColor.textValue)
                    }
                    .frame(minHeight: StudioSize.minimumTarget)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("flow.summary.range")
                }
            }
            .padding(.horizontal, StudioSpace.x16)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        }
    }

    // MARK: P4 Running

    private var runningPage: some View {
        let snapshot = flow.device.snapshot
        let phase = flow.run?.phase ?? .waiting
        let current = flow.run.map { run in snapshot.map { run.matches(.init($0)) } ?? false } ?? false
        let percent = current ? Int(((snapshot?.progress ?? 0)).rounded()) : (phase == .finished ? 100 : 0)
        return VStack(alignment: .center, spacing: StudioSpace.x20) {
            HStack(spacing: StudioSpace.x32) {
                StudioFlowDynamicsPicture(mode: flow.run?.mode ?? flow.mode, colors: (flow.record?.slots ?? []).map(\.color))
                    .frame(width: 180, height: 130)
                ZStack {
                    Circle().stroke(StudioColor.raised, lineWidth: 8)
                    Circle().trim(from: 0, to: CGFloat(min(max(percent, 0), 100)) / 100)
                        .stroke(StudioColor.accent, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(percent)%").studioFont(.heroValue, monospacedDigits: true).foregroundStyle(StudioColor.textPrimary)
                }
                .frame(width: 120, height: 120)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Progress")
                .accessibilityValue("\(percent) percent")
                .accessibilityIdentifier("flow.progress")
            }
            .frame(maxWidth: .infinity)
            VStack(spacing: StudioSpace.x4) {
                Text(runTitle(phase)).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                    .accessibilityIdentifier("flow.run.title")
                Text(runDetail(phase, snapshot: current ? snapshot : nil)).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("flow.run.detail")
            }
            .frame(maxWidth: .infinity)
            Text("You can close this; the printer keeps going.")
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .frame(maxWidth: .infinity)
                .opacity(flow.run?.isActive == true ? 1 : 0)
        }
        .padding(.top, StudioSpace.x24)
    }

    private func runTitle(_ phase: StudioFlowDynamicsRun.Phase) -> String {
        switch phase {
        case .waiting: return "Starting"
        case .preparing: return "Getting ready"
        case .running: return "Calibrating"
        case .finished: return "Finished"
        case .stopped: return "Stopped"
        case .ended: return "No longer running"
        }
    }

    private func runDetail(_ phase: StudioFlowDynamicsRun.Phase, snapshot: StudioPrinterSnapshot?) -> String {
        switch phase {
        case .waiting: return "Waiting for the printer."
        case .stopped: return "The test stopped before it finished."
        case .ended: return "Check the printer's screen."
        case .finished: return "Reading the results."
        case .preparing, .running:
            var parts: [String] = []
            if let stage = snapshot?.stage, let name = StudioPrinterStage.name(stage), stage != 0 { parts.append(name) }
            if let minutes = snapshot?.remainingMinutes, minutes > 0 { parts.append("\(Int(minutes.rounded())) min left") }
            return parts.isEmpty ? (phase == .preparing ? "Heating and leveling." : "Printing the test.") : parts.joined(separator: " · ")
        }
    }

    // MARK: P5a Results

    private var resultsPage: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            if flow.allFailed {
                heading("No usable result.", detail: "The printer couldn't measure these filaments. Check the plate and try again.")
            } else if flow.resultsExhausted {
                heading("No results to save.", detail: "The printer didn't send results for this test. Try again.")
            } else {
                heading("Results", detail: "Name each result and save it to the printer.")
            }
            VStack(spacing: 0) {
                if flow.rows.isEmpty {
                    HStack(spacing: StudioSpace.x8) {
                        if flow.reading { ProgressView().controlSize(.small) }
                        Text(flow.reading ? "Reading the results" : (flow.resultsExhausted ? "No results" : "No results yet"))
                            .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    }
                    .frame(minHeight: StudioSize.minimumTarget)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("flow.results.empty")
                }
                ForEach(Array(flow.rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { divider }
                    resultRow(index)
                }
            }
            .padding(.horizontal, StudioSpace.x16)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        }
    }

    private func resultRow(_ index: Int) -> some View {
        let row = flow.rows[index]
        return HStack(spacing: StudioSpace.x12) {
            chip(row.slot?.color ?? "808080")
            VStack(alignment: .leading, spacing: StudioSpace.x2) {
                Text(row.label).studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                Text(StudioCalibrationHistory.nozzleName(row.record.extruderID)).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            }
            .frame(width: 110, alignment: .leading)
            if row.usable {
                TextField("Name", text: Binding(get: { flow.rows.indices.contains(index) ? flow.rows[index].name : "" },
                                                set: { if flow.rows.indices.contains(index) { flow.rows[index].name = $0 } }))
                    .studioFont(.body).foregroundStyle(StudioColor.textValue)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(.horizontal, StudioSpace.x8).frame(minHeight: 36)
                    .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                    .accessibilityLabel("Name for \(row.label)")
                    .accessibilityIdentifier("flow.result.name.\(index)")
                TextField("Value", text: Binding(get: { flow.rows.indices.contains(index) ? flow.rows[index].kText : "" },
                                                 set: { if flow.rows.indices.contains(index) { flow.rows[index].kText = $0 } }))
                    .studioFont(.value).foregroundStyle(StudioColor.textValue)
                    .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                    .padding(.horizontal, StudioSpace.x8).frame(width: 90).frame(minHeight: 36)
                    .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                    .accessibilityLabel("Result for \(row.label)")
                    .accessibilityIdentifier("flow.result.k.\(index)")
            } else {
                Text("No result").studioFont(.body).foregroundStyle(StudioColor.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityIdentifier("flow.result.failed.\(index)")
            }
        }
        .frame(minHeight: 52)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("flow.result.\(index)")
    }

    // MARK: P5b By eye

    private var manualPage: some View {
        let mode = flow.run?.mode ?? flow.pattern
        return VStack(alignment: .leading, spacing: StudioSpace.x16) {
            HStack(alignment: .center, spacing: StudioSpace.x20) {
                StudioFlowDynamicsPicture(mode: mode, colors: (flow.record?.slots ?? []).map(\.color), guide: true)
                    .frame(width: 180, height: 130)
                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                    Text("Find the best one.").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                    Text(mode == .pattern ? "Pick the corner that is sharpest, with no gaps or bulges. Type the number printed next to it."
                                          : "Pick the line that is most even from end to end. Type the number printed next to it.")
                        .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(spacing: 0) {
                HStack(spacing: StudioSpace.x12) {
                    Text("Name").studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                    Spacer(minLength: StudioSpace.x12)
                    TextField("Name", text: $flow.manualName)
                        .studioFont(.body).foregroundStyle(StudioColor.textValue)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .frame(maxWidth: 280)
                        .accessibilityIdentifier("flow.manual.name")
                }
                .frame(minHeight: StudioSize.minimumTarget)
                divider
                HStack(spacing: StudioSpace.x12) {
                    Text("Best value").studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                    Spacer(minLength: StudioSpace.x12)
                    TextField("0.000", text: $flow.manualKText)
                        .studioFont(.value).foregroundStyle(StudioColor.textValue)
                        .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                        .frame(maxWidth: 140)
                        .accessibilityLabel("Best value")
                        .accessibilityIdentifier("flow.manual.k")
                }
                .frame(minHeight: StudioSize.minimumTarget)
            }
            .padding(.horizontal, StudioSpace.x16)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            if let problem = flow.manualSaveProblem {
                // Why Save to printer is off (a test started on the printer or in another app).
                Label(problem, systemImage: "info.circle")
                    .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("flow.manual.problem")
            }
        }
    }

    // MARK: P6 Done

    private var donePage: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            heading("Saved to the printer.",
                    detail: flow.saved.allSatisfy { flow.current($0).uses } ? "Each filament uses its new result."
                                                                           : "To switch a filament to its new result, tap its Use button.")
            VStack(spacing: 0) {
                ForEach(Array(flow.saved.enumerated()), id: \.element.id) { index, saved in
                    if index > 0 { divider }
                    let current = flow.current(saved)
                    HStack(spacing: StudioSpace.x12) {
                        chip(saved.slot.color)
                        VStack(alignment: .leading, spacing: StudioSpace.x2) {
                            Text(saved.slot.label + " · " + saved.slot.filamentName).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                                .lineLimit(1)
                            Text(saved.name).studioFont(.caption).foregroundStyle(StudioColor.textTertiary).lineLimit(1)
                        }
                        Spacer(minLength: StudioSpace.x8)
                        if current.uses {
                            Text(StudioCalibrationCommand.floatText(current.k ?? saved.k).prefix(5))
                                .studioFont(.value).foregroundStyle(StudioColor.textValue)
                                .accessibilityIdentifier("flow.done.k." + saved.slot.id)
                        } else {
                            Button("Use for \(saved.slot.label)") { flow.use(saved) }
                                .buttonStyle(.studioSecondary)
                                .disabled(flow.selecting != nil || saved.caliIndex == nil)
                                .accessibilityIdentifier("flow.use." + saved.slot.id)
                        }
                    }
                    .frame(minHeight: 52)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("flow.done.row." + saved.slot.id)
                }
            }
            .padding(.horizontal, StudioSpace.x16)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        }
    }

    // MARK: Pieces

    private func heading(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text(title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary).accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("flow.heading")
            Text(detail).studioFont(.body).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func numberField(_ title: String, text: Binding<String>, id: String) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text(title).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            TextField(title, text: text)
                .studioFont(.value).foregroundStyle(StudioColor.textValue)
                .keyboardType(.decimalPad)
                .padding(.horizontal, StudioSpace.x8).frame(minHeight: 36)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                .accessibilityLabel(title)
                .accessibilityIdentifier(id)
        }
        .frame(maxWidth: .infinity)
    }

    private func chip(_ hex: String) -> some View {
        let rgb = UInt32(hex.prefix(6), radix: 16) ?? 0x808080
        return Circle()
            .fill(Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255))
            .overlay(Circle().stroke(StudioColor.swatchEdge, lineWidth: 1))
            .frame(width: 18, height: 18)
            .accessibilityHidden(true)
    }

    private var divider: some View { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }

    private func primary(_ title: String, id: String, enabled: Bool, busy: Bool = false, action: @escaping () -> Void) -> some View {
        StudioFlowDynamicsPrimaryButton(title: title, id: id, enabled: enabled, busy: busy, action: action)
    }

    private func secondary(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.studioSecondary).accessibilityIdentifier(id)
    }
}

/// The page's one green button; a spinner replaces the title while busy (same size).
private struct StudioFlowDynamicsPrimaryButton: View {
    let title: String
    let id: String
    let enabled: Bool
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(busy ? 0 : 1)
                if busy { ProgressView().controlSize(.small).tint(StudioColor.onAccent) }
            }
        }
        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary))
        .disabled(!enabled)
        .accessibilityLabel(title)
        .accessibilityValue(busy ? "In progress" : "")
        .accessibilityIdentifier(id)
    }
}

/// The Calibration menu's question (StudioCalibrationTestsSheet), asked
/// before the engine builds the test. Cancel changes nothing.
private struct StudioFlowDynamicsReplaceAlert: ViewModifier {
    @ObservedObject var flow: StudioFlowDynamicsFlow

    func body(content: Content) -> some View {
        content.alert("Replace the current project?",
                      isPresented: Binding(get: { flow.replacing != nil }, set: { if !$0 { flow.replacing = nil } }),
                      presenting: flow.replacing) { plan in
            Button("Replace", role: .destructive) { flow.confirmReplace(plan) }.accessibilityIdentifier("flow.replace.confirm")
            Button("Cancel", role: .cancel) {}.accessibilityIdentifier("flow.replace.cancel")
        } message: { _ in
            Text("The test opens as a new project. Save your work first if you want to keep it.")
        }
    }
}

/// The automatic results page's footer: Save (with Check again while reads
/// are left), or Done and Try again when nothing can be saved.
private struct StudioFlowDynamicsResultsFooter: View {
    @ObservedObject var flow: StudioFlowDynamicsFlow
    let close: () -> Void

    var body: some View {
        HStack(spacing: StudioSpace.x12) {
            if flow.allFailed || flow.resultsExhausted {
                Button("Done", action: close).buttonStyle(.studioSecondary).accessibilityIdentifier("flow.done")
                Spacer(minLength: 0)
                StudioFlowDynamicsPrimaryButton(title: "Try again", id: "flow.tryAgain", enabled: true) { flow.closeRun() }
            } else {
                Button("Check again") { Task { await flow.readResults() } }
                    .buttonStyle(.studioQuiet)
                    .disabled(!flow.canCheckAgain)
                    .opacity(flow.readFailed && flow.rows.isEmpty ? 1 : 0)
                    .accessibilityHidden(!(flow.readFailed && flow.rows.isEmpty))
                    .accessibilityIdentifier("flow.checkAgain")
                Spacer(minLength: 0)
                StudioFlowDynamicsPrimaryButton(title: "Save to printer", id: "flow.save",
                                                enabled: !flow.saving && flow.rows.contains(where: \.usable),
                                                busy: flow.saving) { flow.saveAutomatic() }
            }
        }
    }
}

/// A small drawing of the test on the plate: lines (automatic, line test) or
/// the pattern of corners, in the filaments' colours. `guide` marks the best one.
struct StudioFlowDynamicsPicture: View {
    let mode: StudioFlowDynamicsMode
    let colors: [String]
    var guide = false

    var body: some View {
        Canvas { context, size in
            let plate = CGRect(origin: .zero, size: size).insetBy(dx: 4, dy: 4)
            context.fill(Path(roundedRect: plate, cornerRadius: 10), with: .color(StudioColor.raised))
            context.stroke(Path(roundedRect: plate, cornerRadius: 10), with: .color(StudioColor.divider), lineWidth: 1)
            let palette = colors.isEmpty ? ["9AA0A6"] : colors
            func color(_ index: Int) -> Color {
                let rgb = UInt32(palette[index % palette.count].prefix(6), radix: 16) ?? 0x9AA0A6
                return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
            }
            let inner = plate.insetBy(dx: 18, dy: 16)
            switch mode {
            case .pattern:
                let count = 6
                let width = inner.width / CGFloat(count)
                for index in 0..<count {
                    var path = Path()
                    let x = inner.minX + CGFloat(index) * width + width * 0.2
                    path.move(to: CGPoint(x: x, y: inner.minY + 8))
                    path.addLine(to: CGPoint(x: x + width * 0.5, y: inner.midY))
                    path.addLine(to: CGPoint(x: x, y: inner.maxY - 8))
                    context.stroke(path, with: .color(color(0)), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: index == 3 ? .miter : .round))
                    if guide && index == 3 {
                        context.stroke(Path(ellipseIn: CGRect(x: x - 6, y: inner.midY - 14, width: width * 0.5 + 14, height: 28)),
                                       with: .color(StudioColor.accent), lineWidth: 2)
                    }
                }
            case .automatic, .line:
                let groups = mode == .automatic ? max(1, min(palette.count, 8)) : 1
                let lines = mode == .automatic ? 3 : 7
                let rows = groups * lines
                let gap = inner.height / CGFloat(max(rows, 1))
                for row in 0..<rows {
                    let y = inner.minY + gap * (CGFloat(row) + 0.5)
                    var path = Path()
                    path.move(to: CGPoint(x: inner.minX, y: y))
                    path.addLine(to: CGPoint(x: inner.maxX - (mode == .line ? 22 : 0), y: y))
                    let width = max(1.5, min(3, gap * 0.45))
                    // A hairline edge keeps very dark or very light filaments visible on the plate.
                    context.stroke(path, with: .color(StudioColor.swatchEdge), style: StrokeStyle(lineWidth: width + 1, lineCap: .round))
                    context.stroke(path, with: .color(color(row / lines)), style: StrokeStyle(lineWidth: width, lineCap: .round))
                    if mode == .line {
                        context.fill(Path(roundedRect: CGRect(x: inner.maxX - 14, y: y - 2, width: 10, height: 4), cornerRadius: 1),
                                     with: .color(StudioColor.textTertiary))
                    }
                    if guide && mode == .line && row == 3 {
                        context.stroke(Path(roundedRect: CGRect(x: inner.minX - 6, y: y - gap * 0.5, width: inner.width + 12, height: gap),
                                            cornerRadius: gap * 0.5), with: .color(StudioColor.accent), lineWidth: 2)
                    }
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel(mode == .pattern ? "Test pattern on the plate" : "Test lines on the plate")
        .accessibilityIdentifier("flow.picture")
    }
}

// MARK: - Simulated H2C

#if targetEnvironment(simulator)
extension StudioFilamentUIFixture {
    /// Test-printer behaviour for the wizard's commands; false = not handled.
    static let flowDynamicsFixture: FeatureHandler = { fixture, envelope, name, fields, reply in
        StudioFlowDynamicsSimulator.handle(fixture, envelope: envelope, command: name, fields: fields, reply: &reply)
    }
}

/// How the simulated H2C ("flow-dynamics" fixture) answers the wizard. A
/// project_file with a calibration job name, for a file on the in-memory USB
/// stick, runs PREPARE → RUNNING (stages, progress) → FINISH; a stop turns it
/// FAILED. extrusion_cali_get_result serves synthetic rows for the
/// calibrated slots (the first measured, the rest failed) after FINISH and
/// fails with an error code before. extrusion_cali_set with tray_id ≥ 0 adds
/// the rows to the table and sets that tray's k and cali_idx. The legacy
/// extrusion_cali runs the same way. Synthetic values only.
@MainActor enum StudioFlowDynamicsSimulator {
    private static var run: Task<Void, Never>?
    /// The slots of the last calibration print (ams_mapping2 order) and its extruders.
    private(set) static var calibrated: [(amsID: Int, slotID: Int, extruderID: Int)] = []
    private(set) static var finished = false
    static var stepDelay: Duration = .milliseconds(1200)
    static let stages = [2, 1, 3, 13, 14]

    static func reset() { run?.cancel(); run = nil; calibrated = []; finished = false }

    static func handle(_ fixture: StudioFilamentUIFixture, envelope: String, command: String,
                       fields: [String: Any], reply: inout [String: Any]) -> Bool {
        guard envelope == "print" else { return false }
        func refuse(_ reason: String, code: Int = 0) { reply["result"] = "fail"; reply["reason"] = reason; if code != 0 { reply["err_code"] = code } }
        switch command {
        case "project_file":
            guard fixture.flowDynamics, StudioFlowDynamicsMode.isCalibrationJob(fields["subtask_name"] as? String),
                  let file = fields["file"] as? String, fields["url"] as? String == "ftp:///" + file,
                  let path = try? PrinterStoragePath(relativePath: file),
                  StudioStorageMemoryBrowser.shared.contains(path) else { return false }
            let state = fixture.report["gcode_state"] as? String ?? "IDLE"
            guard StudioLANPrinter.idleStates.contains(state) else { refuse("printer is busy"); return true }
            calibrated = ((fields["ams_mapping2"] as? [[String: Any]]) ?? []).map { slot in
                let ams = slot["ams_id"] as? Int ?? 0
                let extruder = ams == 254 ? 1 : (ams == 255 ? 0 : fixture.boundExtruder(amsID: ams) ?? 0)
                return (ams, slot["slot_id"] as? Int ?? 0, extruder)
            }
            start(fixture, file: file, name: fields["subtask_name"] as? String ?? "")
        case "extrusion_cali":
            guard fixture.flowDynamics else { return false }
            guard let rows = fields["filaments"] as? [[String: Any]], !rows.isEmpty, fields["mode"] as? Int == 0 else {
                refuse("invalid param"); return true
            }
            calibrated = rows.map { ($0["ams_id"] as? Int ?? 0, $0["slot_id"] as? Int ?? 0, $0["extruder_id"] as? Int ?? 0) }
            start(fixture, file: "/usr/etc/print/auto_filament_cali_param.gcode", name: "")
        case "extrusion_cali_get_result":
            guard fixture.flowDynamics else { return false }
            guard finished else { refuse("no result", code: 0x0300_8040); return true }
            reply["nozzle_diameter"] = fields["nozzle_diameter"] as? String ?? "0.4"
            reply["filaments"] = calibrated.enumerated().map { index, slot -> [String: Any] in
                let filament = fixture.trayField(amsID: slot.amsID, slotID: slot.slotID, "tray_info_idx") as? String ?? ""
                let setting = fixture.trayField(amsID: slot.amsID, slotID: slot.slotID, "setting_id") as? String ?? ""
                var row: [String: Any] = ["extruder_id": slot.extruderID, "nozzle_id": "HS00-0.4", "ams_id": slot.amsID,
                    "slot_id": slot.slotID, "tray_id": 0, "cali_idx": -1, "filament_id": filament, "setting_id": setting,
                    "name": "", "k_value": index == 0 ? "0.021000" : "0.000000", "n_coef": "1.300000",
                    "confidence": index == 0 ? 0 : 2]
                if slot.extruderID == 0 { row["nozzle_pos"] = 0; row["nozzle_sn"] = "" }
                return row
            }
        case "extrusion_cali_set":
            guard let rows = fields["filaments"] as? [[String: Any]], rows.contains(where: { ($0["tray_id"] as? Int ?? -1) >= 0 }) else {
                return false // the history sheet's edits (tray_id -1) stay with StudioCalibrationSimulator
            }
            guard StudioCalibrationSimulator.handle(fixture, envelope: envelope, command: command, fields: fields, reply: &reply),
                  reply["result"] as? String == "success" else { return true }
            let table = StudioCalibrationSimulator.profiles ?? []
            for row in rows {
                guard let tray = row["tray_id"] as? Int, tray >= 0, let name = row["name"] as? String,
                      let extruder = row["extruder_id"] as? Int, let filament = row["filament_id"] as? String,
                      let text = row["k_value"] as? String, let k = Double(text),
                      let added = table.last(where: { $0["name"] as? String == name && $0["extruder_id"] as? Int == extruder
                                                     && $0["filament_id"] as? String == filament }) else { continue }
                // DevCalib.cpp ExtrusionCalibSetParse: the reply's tray takes the new K.
                fixture.updateTray(globalIndex: tray) { $0["k"] = k; $0["cali_idx"] = added["cali_idx"] }
                reply["tray_id"] = tray; reply["k_value"] = k
            }
            fixture.publish()
        default:
            return false
        }
        return true
    }

    private static func start(_ fixture: StudioFilamentUIFixture, file: String, name: String) {
        run?.cancel(); finished = false
        fixture.report["gcode_state"] = "PREPARE"
        fixture.report["gcode_file"] = file
        fixture.report["subtask_name"] = name
        fixture.report["print_type"] = "local"
        fixture.report["mc_percent"] = 0
        fixture.report["mc_remaining_time"] = 14
        fixture.report["stg"] = stages
        fixture.report["stg_cur"] = stages[0]
        // The reply's publish() carries this first report.
        run = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard fixture.report["gcode_state"] as? String == "PREPARE", fixture.report["gcode_file"] as? String == file else { return }
            fixture.report["gcode_state"] = "RUNNING"; fixture.publish()
            var index = 0
            while index < stages.count {
                do { try await Task.sleep(for: stepDelay) } catch { return }
                let state = fixture.report["gcode_state"] as? String
                if state == "PAUSE" { continue }
                // A stop (print controls set FAILED) ends the run where it is.
                guard state == "RUNNING", fixture.report["gcode_file"] as? String == file else { return }
                index += 1
                fixture.report["mc_percent"] = min(99, index * 100 / stages.count)
                fixture.report["mc_remaining_time"] = max(1, 14 - index * 3)
                if index < stages.count { fixture.report["stg_cur"] = stages[index] }
                fixture.publish()
            }
            fixture.report["gcode_state"] = "FINISH"
            fixture.report["mc_percent"] = 100
            fixture.report["mc_remaining_time"] = 0
            fixture.report["stg_cur"] = 0
            fixture.report["stg"] = [Int]()
            finished = true
            fixture.publish()
        }
    }
}
#endif
