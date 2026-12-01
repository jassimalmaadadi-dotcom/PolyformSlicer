import SwiftUI

// Bambu Studio's Device > Calibration dialog and its flow-dynamics (K)
// history window, for the H2C (spec 07 §2.1, §2.2, §2.7; Calibration.cpp,
// CaliHistoryDialog.cpp, DeviceManager.cpp command_start_calibration /
// command_set_pa_calibration / command_delete_pa_calibration, DevCalib.cpp).
// Pure report decoding, gates and the exact command fields come first; the
// SwiftUI sheet follows; the simulated H2C is at the end.
// The flow-dynamics calibration wizard (test prints) is its own set of pages
// (StudioFlowDynamicsWizard.swift); this sheet holds its entry card.

// MARK: - Calibration items

/// One step of Bambu's printer calibration, in Calibration.cpp's order.
/// The raw value is the bit in the "calibration" command's `option`.
enum StudioCalibrationItem: Int, CaseIterable, Identifiable, Comparable, Sendable {
    case microLidar = 0, bedLeveling, vibration, motorNoise, nozzleOffset, highTemperatureBed, clumpingPosition

    var id: Int { rawValue }
    var bit: Int { 1 << rawValue }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Calibration.cpp's option key (also the accessibility suffix).
    var key: String {
        switch self {
        case .microLidar: return "xcam_cali"
        case .bedLeveling: return "bed_leveling"
        case .vibration: return "vibration"
        case .motorNoise: return "motor_noise"
        case .nozzleOffset: return "nozzle_cali"
        case .highTemperatureBed: return "bed_cali"
        case .clumpingPosition: return "clump_pos_cali"
        }
    }

    /// Calibration.cpp's checkbox labels.
    var title: String {
        switch self {
        case .microLidar: return "Micro Lidar calibration"
        case .bedLeveling: return "Auto bed leveling"
        case .vibration: return "Vibration compensation"
        case .motorNoise: return "Motor noise cancellation"
        case .nozzleOffset: return "Nozzle offset calibration"
        case .highTemperatureBed: return "High-temperature bed leveling"
        case .clumpingPosition: return "Nozzle clumping detection calibration"
        }
    }

    /// Minutes the confirmation quotes. Bambu Studio gives no durations; these
    /// are deliberately generous estimates so the owner plans for the longest case.
    var estimatedMinutes: Int {
        switch self {
        case .microLidar, .clumpingPosition: return 5
        case .bedLeveling, .vibration, .motorNoise: return 10
        case .nozzleOffset: return 15
        case .highTemperatureBed: return 20
        }
    }

    /// Every option starts checked except High-temperature Bed Leveling (STUDIO-10091).
    static let defaultSelection: Set<StudioCalibrationItem> = Set(allCases).subtracting([.highTemperatureBed])
}

/// The owner's printer-screen order and timings. Presentation never changes wire bits.
enum StudioPhoneCalibrationOptions {
    struct Option: Identifiable, Sendable {
        let item: StudioCalibrationItem
        let title: String
        let duration: String
        var id: StudioCalibrationItem { item }
    }

    static let options: [Option] = [
        .init(item: .motorNoise, title: "Motor Noise Cancellation", duration: "25 mins"),
        .init(item: .vibration, title: "Vibration Compensation", duration: "4 mins"),
        .init(item: .bedLeveling, title: "Auto Bed Leveling", duration: "30 mins"),
        .init(item: .highTemperatureBed, title: "High-temperature Bed Leveling", duration: "30 mins"),
        .init(item: .nozzleOffset, title: "Nozzle Offset Calibration", duration: "3–15 mins"),
    ]

    /// Capability reports may arrive later. Apply defaults only where the owner has
    /// made no choice, and never select an option the report does not support.
    static func selection(available: [StudioCalibrationItem], choices: [StudioCalibrationItem: Bool]) -> Set<StudioCalibrationItem> {
        let supported = Set(available)
        return Set(options.compactMap { option in
            guard supported.contains(option.item),
                  choices[option.item] ?? StudioCalibrationItem.defaultSelection.contains(option.item) else { return nil }
            return option.item
        })
    }

    static func confirmation(_ items: Set<StudioCalibrationItem>, printerName: String? = nil) -> (title: String, message: String) {
        let steps = options.filter { items.contains($0.item) }
            .map { $0.title + " (" + $0.duration + ")" }.joined(separator: "\n")
        var message = "Clear the build plate. The printer will heat and move."
        if items.contains(.highTemperatureBed) {
            message += " High-temperature bed leveling heats the bed to a high temperature."
        }
        message += "\n\nSteps:\n" + steps
        return (printerName.map { "Start calibration on \($0)?" } ?? "Start calibration?", message)
    }
}

private struct StudioPhoneCalibrationOptionRow: View {
    let option: StudioPhoneCalibrationOptions.Option
    @Binding var isOn: Bool
    let available: Bool
    let locked: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    words.accessibilityHidden(true)
                    toggle.labelsHidden()
                }
            } else {
                toggle
            }
        }
        .padding(.vertical, StudioSpace.x8)
        .studioDisabledReason(available ? nil : "The printer has not reported support for this calibration.")
        .studioErased()
    }

    private var toggle: some View {
        Toggle(isOn: $isOn) { words }
            .tint(StudioColor.accent)
            .frame(minHeight: StudioSize.minimumTarget)
            .disabled(locked)
            .accessibilityLabel(option.title)
            .accessibilityHint(duration)
            .accessibilityIdentifier("calibration.item." + option.item.key)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text(option.title).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
            Text(duration).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var duration: String {
        option.duration + (option.item == .highTemperatureBed ? " · Heats the bed" : "")
    }
}

/// The calibration capability keys Bambu merges in from the printer profile
/// (resources/printers/O1C.json and O1C2.json are identical for these).
struct StudioCalibrationProfile: Equatable, Sendable {
    var aiMonitoring: Bool
    var lidarCalibration: Bool
    /// support_bed_leveling: 0 none, 1 on/off, 2 auto/on/off.
    var bedLeveling: Int
    /// support_motor_noise_cali, before home_flag bit 21 / fun bit 10 override it.
    var motorNoise: Bool
    var nozzleOffset: Bool
    var highTemperatureBed: Bool
    var clumpingPosition: Bool

    static let h2c = StudioCalibrationProfile(aiMonitoring: true, lidarCalibration: false, bedLeveling: 2,
        motorNoise: false, nozzleOffset: true, highTemperatureBed: true, clumpingPosition: false)
    static let models: Set<String> = ["O1C", "O1C2", "O1C2-V2"]
}

// MARK: - Report

/// What the calibration dialog reads from the printer's report
/// (DeviceManager.cpp is_in_printing / is_in_calibration / is_calibration_running).
struct StudioCalibrationReport: Equatable, Sendable {
    struct Step: Equatable, Identifiable, Sendable {
        let index: Int
        let code: Int
        let name: String
        let status: StudioPrinterStageStatus
        var id: Int { index }
    }

    /// An H2C (O1C / O1C2): the only model whose calibration profile this app carries.
    var supported = true
    /// device.type bit 0x1 (DevInfo IsFdmMode; FDM when not reported).
    var fdmMode = true
    var state: String?
    var gcodeFile: String?
    /// stg_cur; nil when missing, negative or 255 (Bambu then holds -1 or 255: "not 0").
    var stage: Int?
    var stageList: [Int] = []
    /// mc_print_stage.
    var printStage: Int?
    var changingFilament = false
    /// support_motor_noise_cali, then home_flag bit 21, then fun bit 10 (last writer wins).
    var motorNoiseSupported = false
    /// fun bit 60: the hotend rack (adds the Nozzle ID column for the right nozzle).
    var rackSupported = false
    var caliVersion: Int?
    /// Extruder 0's mounted nozzle diameter (Bambu's default history diameter).
    var rightNozzleDiameter: Double?

    init() {}

    init(_ snapshot: StudioPrinterSnapshot) {
        if let model = snapshot.printerModel { supported = StudioCalibrationProfile.models.contains(model) }
        else { supported = snapshot.productName == "Bambu Lab H2C" }
        fdmMode = snapshot.deviceMode.flatMap { Int($0) }.map { $0 & 1 == 1 } ?? true
        state = snapshot.state
        gcodeFile = snapshot.gcodeFile
        stage = snapshot.stage
        stageList = snapshot.stageList
        printStage = snapshot.printStage
        changingFilament = snapshot.isChangingFilament
        var motorNoise = StudioCalibrationProfile.h2c.motorNoise
        if let raw = snapshot.reportedFlags["home_flag"], let flags = Int64(raw) { motorNoise = (flags >> 21) & 1 == 1 }
        if snapshot.usesNewProtocol, let fun = snapshot.reportedFlags["fun"], !fun.isEmpty {
            if let bit = StudioFlagBits.hex(fun, bit: 10) { motorNoise = bit }
            rackSupported = StudioFlagBits.hex(fun, bit: 60) == true
        }
        motorNoiseSupported = motorNoise
        caliVersion = snapshot.caliVersion
        rightNozzleDiameter = snapshot.mountedNozzle(extruderID: 0)?.diameter
    }

    /// gcode_state PAUSE / RUNNING / SLICING / PREPARE.
    var isInPrinting: Bool { ["PAUSE", "RUNNING", "SLICING", "PREPARE"].contains(state ?? "") }
    /// The printer's own calibration routine is the current file.
    var isCalibrationFile: Bool { gcodeFile?.contains("auto_cali_for_user") == true }
    var isInCalibration: Bool { isCalibrationFile && stage != 0 }
    var isCalibrationRunning: Bool { isInCalibration && isInPrinting }

    /// Calibration.cpp update_cali: which options are shown (hidden ones are also unchecked).
    var visibleItems: [StudioCalibrationItem] {
        let profile = StudioCalibrationProfile.h2c
        return StudioCalibrationItem.allCases.filter { item in
            switch item {
            case .microLidar: return profile.aiMonitoring && profile.lidarCalibration
            case .bedLeveling: return profile.bedLeveling != 0
            case .vibration: return true
            case .motorNoise: return motorNoiseSupported
            case .nozzleOffset: return profile.nozzleOffset
            case .highTemperatureBed: return profile.highTemperatureBed
            case .clumpingPosition: return profile.clumpingPosition
            }
        }
    }

    /// The Calibration Flow list: stg in order, current = first position of stg_cur.
    var steps: [Step] { Self.steps(stageList, current: stage) }

    static func steps(_ list: [Int], current: Int?, allDone: Bool = false) -> [Step] {
        let index = current.flatMap { list.firstIndex(of: $0) }
        return list.enumerated().map { offset, code in
            let status: StudioPrinterStageStatus = allDone ? .done
                : index.map { offset < $0 ? .done : (offset == $0 ? .current : .upcoming) } ?? .upcoming
            return Step(index: offset, code: code, name: StudioPrinterStage.name(code) ?? "Stage \(code)", status: status)
        }
    }
}

/// Bambu's "Completed" latch (parse_state_changed_event), stricter for the
/// iPad: completion is claimed only after this sheet saw the calibration
/// running, then saw mc_print_stage change to 1 with the calibration file still
/// current. A stop (FAILED) is never reported as completed.
struct StudioCalibrationProgress: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case noResult
        case completed
        /// The printer stopped it (gcode_state FAILED).
        case stopped
        /// Running ended without the completion signal (yet).
        case ended
    }
    private(set) var outcome: Outcome = .noResult
    /// The stage plan last seen while running (kept for the finished list).
    private(set) var lastStages: [Int] = []
    private var lastPrintStage: Int?
    private var sawRunning = false
    /// Bambu's calibration_done edge (mc_print_stage changed to 1 with the
    /// calibration file), kept apart from the running test: the edge can arrive
    /// in the last report that still reads as running.
    private var finishedEdge = false

    mutating func observe(_ report: StudioCalibrationReport) {
        let changed = report.printStage != nil && lastPrintStage != nil && report.printStage != lastPrintStage
        if report.printStage != nil { lastPrintStage = report.printStage }
        let running = report.isCalibrationRunning
        if running {
            sawRunning = true
            if !report.stageList.isEmpty { lastStages = report.stageList }
        }
        // parse_state_changed_event: an edge to 1 with the calibration file sets
        // the latch; any other mc_print_stage change clears it.
        if changed { finishedEdge = report.printStage == 1 && report.isCalibrationFile && sawRunning }
        if running { outcome = .noResult; return }
        if finishedEdge && sawRunning {
            outcome = report.state == "FAILED" ? .stopped : .completed
            sawRunning = false; finishedEdge = false
            return
        }
        if sawRunning && outcome == .noResult {
            if report.state == "FAILED" { outcome = .stopped; sawRunning = false } else { outcome = .ended }
        }
        // A new job retires the message (Bambu resets its latch then too).
        if report.isInPrinting && !report.isCalibrationFile { outcome = .noResult; sawRunning = false; finishedEdge = false }
    }

    /// The owner closed the dialog with "Completed", or started again.
    mutating func reset() { outcome = .noResult; sawRunning = false; finishedEdge = false }
}

/// The Start button (Calibration.cpp update_cali + StatusPanel update_cali).
/// Unlike Bambu Studio it stays off during an unrelated print whatever is ticked.
enum StudioCalibrationStart {
    struct Button: Equatable {
        let title: String
        let enabled: Bool
        /// Why it is off, when that isn't obvious from the title.
        var reason: String? = nil
    }

    /// `awaitingReport`: a start the printer accepted, or may have received
    /// (no answer / connection lost), that its report doesn't show yet.
    static func button(_ report: StudioCalibrationReport, selection: Set<StudioCalibrationItem>, completed: Bool,
                       canSend: Bool, commandInFlight: Bool, awaitingReport: Bool = false) -> Button {
        guard report.supported else {
            return Button(title: "Start calibration", enabled: false,
                          reason: "Calibration from this " + StudioDeviceWord.name + " is available for the Bambu Lab H2C only.")
        }
        guard report.fdmMode else {
            return Button(title: "Calibration", enabled: false, reason: "Printer 2D mode does not support 3D calibration")
        }
        if completed { return Button(title: "Completed", enabled: true) }
        if report.isCalibrationRunning { return Button(title: "Calibrating", enabled: false) }
        if report.isInPrinting {
            return Button(title: "Start calibration", enabled: false, reason: "The printer is busy with a print.")
        }
        if report.changingFilament {
            return Button(title: "Start calibration", enabled: false, reason: "The printer is changing filament.")
        }
        if selection.intersection(report.visibleItems).isEmpty { return Button(title: "No step selected", enabled: false) }
        guard canSend else {
            return Button(title: "Start calibration", enabled: false,
                          reason: "Connect to the printer to start a calibration.")
        }
        if commandInFlight {
            return Button(title: "Start calibration", enabled: false,
                          reason: "Another command is still waiting for the printer.")
        }
        if awaitingReport {
            return Button(title: "Start calibration", enabled: false,
                          reason: "The printer may already be starting a calibration. Waiting for its report.")
        }
        return Button(title: "Start calibration", enabled: true)
    }

    /// The explicit confirmation: the steps and how long the printer works.
    static func confirmation(_ items: Set<StudioCalibrationItem>) -> (title: String, message: String) {
        let ordered = items.sorted()
        let minutes = ordered.reduce(0) { $0 + $1.estimatedMinutes }
        let names = ordered.map(\.title)
        let list: String
        switch names.count {
        case 0: list = ""
        case 1: list = names[0]
        default: list = names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
        var message = "Steps: \(list).\n\nThe printer will heat and move for about \(minutes) minutes. Clear the build plate."
        if items.contains(.highTemperatureBed) {
            message += " High-temperature bed leveling heats the bed to a high temperature."
        }
        return ("Start calibration?", message)
    }
}

/// How one sent command ended, for deciding what may be claimed.
enum StudioCalibrationSendResult: Equatable {
    /// The printer answered without refusing.
    case answered
    /// No answer, or the connection dropped after sending: the printer may have it.
    case uncertain(String)
    /// Refused by the printer, or never sent.
    case failed(String)

    init(_ error: Error) {
        switch error as? StudioFilamentCommandError {
        case .unconfirmed?, .connectionLost?, .receivedUnconfirmed?, .notAcknowledged?: self = .uncertain(error.localizedDescription)
        default: self = .failed(error.localizedDescription)
        }
    }
}

// MARK: - Commands

/// The exact fields Bambu Studio sends (DeviceManager.cpp). The store adds sequence_id.
enum StudioCalibrationCommand {
    /// "envelope.command" routes this feature may publish (StudioMQTTCodec.appCommandRoutes).
    /// extrusion_cali_get is also a filament route; it is listed because this sheet sends it.
    static let routes: Set<String> = ["print.calibration", "print.extrusion_cali_get",
                                      "print.extrusion_cali_set", "print.extrusion_cali_del"]

    /// command_start_calibration: one integer bitmask, nothing else (H2C never
    /// takes the old X1 gcode_file fallback). Nil when nothing is selected.
    static func start(_ items: Set<StudioCalibrationItem>) -> [String: Any]? {
        guard !items.isEmpty else { return nil }
        return ["command": "calibration", "option": option(items)]
    }

    static func option(_ items: Set<StudioCalibrationItem>) -> Int { items.reduce(0) { $0 | $1.bit } }

    /// The whole flow-dynamics table (H2C: one full-table request, filament_id "").
    static func fetchHistory() -> [String: Any] { StudioFilamentCommand.fetchFlowProfiles() }

    /// CaliHistoryDialog Edit → command_set_pa_calibration(is_auto_cali: true):
    /// the record with the new name and K, tray_id -1, the record's n_coef.
    static func edit(_ record: StudioCalibrationRecord, name: String, k: Double) -> [String: Any] {
        let diameter = StudioFilamentCommand.diameterText(record.diameter)
        var row: [String: Any] = ["tray_id": -1, "extruder_id": record.extruderID, "nozzle_id": record.nozzleIDCode,
            "nozzle_diameter": diameter, "ams_id": record.amsID, "slot_id": record.slotID,
            "filament_id": record.filamentID, "setting_id": record.settingID, "name": name,
            "k_value": floatText(k), "n_coef": floatText(record.n)]
        if record.caliIndex >= 0 { row["cali_idx"] = record.caliIndex }
        if record.nozzlePosition >= 0 { row["nozzle_pos"] = record.nozzlePosition; row["nozzle_sn"] = record.nozzleSN }
        return ["command": "extrusion_cali_set", "nozzle_diameter": diameter, "filaments": [row]]
    }

    /// command_delete_pa_calibration. Bambu's history window leaves extruder_id
    /// at 0 and the nozzle flow uninitialised; this sends the record's own
    /// extruder and nozzle ID instead (spec 07 §2.7 / §4.4).
    static func delete(_ record: StudioCalibrationRecord) -> [String: Any] {
        var fields: [String: Any] = ["command": "extrusion_cali_del", "extruder_id": record.extruderID,
            "nozzle_id": record.nozzleIDCode, "filament_id": record.filamentID, "cali_idx": record.caliIndex,
            "nozzle_diameter": StudioFilamentCommand.diameterText(record.diameter)]
        if record.nozzlePosition >= 0 { fields["nozzle_pos"] = record.nozzlePosition; fields["nozzle_sn"] = record.nozzleSN }
        return fields
    }

    /// std::to_string(float) under the C locale: six decimals, ".".
    static func floatText(_ value: Double) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), Double(Float(value)))
    }
}

// MARK: - Flow-dynamics history

/// One row of the printer's flow-dynamics table, with every field Bambu keeps
/// (DevCalib.cpp from_json PACalibResult) so an edit can send it back intact.
struct StudioCalibrationRecord: Equatable, Identifiable, Sendable {
    var extruderID = 0
    /// nozzle_id's second letter: S standard, H high flow, U TPU high flow, B E3D high flow.
    var flowLetter: Character = "S"
    var trayID = 0
    var amsID = 0
    var slotID = 0
    var caliIndex = -1
    /// 0 right toolhead, 1 left, 0x10... rack holders, -1 none.
    var nozzlePosition = -1
    var diameter = 0.4
    var nozzleSN = ""
    var filamentID = ""
    var settingID = ""
    var name = ""
    var k = 0.0
    var n = 0.0
    var confidence = 0

    var id: String { "\(extruderID):\(nozzlePosition):\(caliIndex):\(filamentID)" }
    /// The accessibility suffix for this row.
    var tag: String { "\(extruderID)-\(caliIndex)-\(max(nozzlePosition, -1))" }

    /// _generate_nozzle_id: "H" + flow letter + "00-" + diameter.
    var nozzleIDCode: String { "H" + String(flowLetter) + "00-" + StudioFilamentCommand.diameterText(diameter) }

    /// get_nozzle_volume_type_name.
    var flowName: String {
        switch flowLetter {
        case "H": return "High Flow"
        case "U": return "TPU High Flow"
        case "B": return "E3D High Flow"
        default: return "Standard"
        }
    }

    /// nozzle_id_code_to_string: R, the rack holder number, else N/A.
    var nozzleIDLabel: String {
        if nozzlePosition == 0 { return "R" }
        if nozzlePosition >= 0x10 { return String(nozzlePosition - 0x10 + 1) }
        return "N/A"
    }

    var kText: String { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), k) }

    /// DevCalib.cpp convert_to_nozzle_type (fewer than 8 characters or an unknown letter: standard).
    static func letter(forNozzleID nozzleID: String) -> Character {
        guard nozzleID.utf8.count >= 8, let letter = nozzleID.dropFirst().first, "SHUB".contains(letter) else { return "S" }
        return letter
    }

    /// An extrusion_cali_get reply. Nil when it carries no table or is a
    /// refusal ("result": "fail"). Numbers may arrive as numbers or strings;
    /// rows with K outside 0...10 are dropped; a row without a diameter takes the reply's.
    static func parse(reply: [String: Any]) -> [StudioCalibrationRecord]? {
        if reply["result"] as? String == "fail" { return nil }
        guard let rows = reply["filaments"] as? [[String: Any]] else { return nil }
        let envelopeDiameter = number(reply["nozzle_diameter"])
        return rows.compactMap { row in
            guard let k = number(row["k_value"]), k >= 0, k <= 10 else { return nil }
            var record = StudioCalibrationRecord()
            record.extruderID = integer(row["extruder_id"]) ?? 0
            record.flowLetter = letter(forNozzleID: row["nozzle_id"] as? String ?? "HS00-0.4")
            record.trayID = integer(row["tray_id"]) ?? 0
            record.amsID = integer(row["ams_id"]) ?? 0
            record.slotID = integer(row["slot_id"]) ?? 0
            record.caliIndex = integer(row["cali_idx"]) ?? -1
            record.nozzlePosition = integer(row["nozzle_pos"]) ?? -1
            record.diameter = number(row["nozzle_diameter"]) ?? envelopeDiameter ?? 0.4
            record.nozzleSN = row["nozzle_sn"] as? String ?? ""
            record.filamentID = row["filament_id"] as? String ?? ""
            record.settingID = row["setting_id"] as? String ?? ""
            record.name = row["name"] as? String ?? ""
            record.k = k
            record.n = number(row["n_coef"]) ?? 0
            record.confidence = integer(row["confidence"]) ?? 0
            return record
        }
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
            return value.doubleValue.isFinite ? value.doubleValue : nil
        }
        if let value = value as? String, let number = Double(value.trimmingCharacters(in: .whitespaces)), number.isFinite {
            return number
        }
        return nil
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() { return value.intValue }
        if let value = value as? String { return Int(value.trimmingCharacters(in: .whitespaces)) }
        return nil
    }
}

/// The history window's rules (CaliHistoryDialog.cpp, CalibUtils.cpp validate_input_*).
enum StudioCalibrationHistory {
    static let diameters: [Double] = [0.2, 0.4, 0.6, 0.8]

    enum EditError: LocalizedError, Equatable {
        case nameTooLong, nameEmpty, invalidK, duplicateName(String)
        var errorDescription: String? {
            switch self {
            case .nameTooLong: return "The name cannot exceed 40 characters."
            case .nameEmpty: return "The name cannot be empty."
            case .invalidK: return "K must be 0–2."
            case .duplicateName(let name):
                return "'\(name)' is already used for this filament and nozzle. Choose another name."
            }
        }
    }

    /// The rows for one nozzle (PaHistoryFilter: diameter and, on two-nozzle
    /// printers, extruder), sorted by name ignoring case.
    static func rows(_ records: [StudioCalibrationRecord], extruderID: Int, diameter: Double) -> [StudioCalibrationRecord] {
        records.filter { abs($0.diameter - diameter) < 0.001 && $0.extruderID == extruderID }
            .sorted { ($0.name.lowercased(), $0.caliIndex) < ($1.name.lowercased(), $1.caliIndex) }
    }

    /// The diameter the window opens with: extruder 0's, else 0.4 mm.
    static func defaultDiameter(_ reported: Double?) -> Double {
        guard let reported else { return 0.4 }
        return diameters.first { abs($0 - reported) < 0.001 } ?? 0.4
    }

    /// EditCalibrationHistoryDialog::on_save. Returns the name and K to send.
    static func validateEdit(_ record: StudioCalibrationRecord, name: String, kText: String,
                             history: [StudioCalibrationRecord]) -> Result<(name: String, k: Double), EditError> {
        // wxString length counts code points; only plain spaces are removed for the empty test.
        if name.unicodeScalars.count > 40 { return .failure(.nameTooLong) }
        if name.replacingOccurrences(of: " ", with: "").isEmpty { return .failure(.nameEmpty) }
        let text = kText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let k = Double(text), k.isFinite, k > 0, k < 2 else { return .failure(.invalidK) }
        if name != record.name {
            let clash = history.contains { item in
                item.id != record.id && item.name == name && item.filamentID == record.filamentID
                    && item.extruderID == record.extruderID && item.flowLetter == record.flowLetter
                    && abs(item.diameter - record.diameter) < 0.001
            }
            if clash { return .failure(.duplicateName(name)) }
        }
        return .success((name, k))
    }

    /// Whether a read-back table shows exactly the edit that was sent (name, and
    /// K as the six-decimal text on the wire).
    static func tableShows(_ table: [StudioCalibrationRecord]?, edit record: StudioCalibrationRecord,
                           name: String, k: Double) -> Bool {
        guard let shown = table?.first(where: { $0.id == record.id }) else { return false }
        return shown.name == name && StudioCalibrationCommand.floatText(shown.k) == StudioCalibrationCommand.floatText(k)
    }

    /// Whether a read-back table no longer lists the deleted record.
    static func tableShows(_ table: [StudioCalibrationRecord]?, deleted record: StudioCalibrationRecord) -> Bool {
        guard let table else { return false }
        return !table.contains { $0.id == record.id }
    }

    enum Verdict: Equatable { case done(String), warning(String), error(String) }

    /// What to tell the owner after an edit/delete and its read-back. A refusal
    /// (or a command never sent) is a failure whatever the table shows.
    static func verdict(_ send: StudioCalibrationSendResult, read: Bool, shows: Bool, done: String, notShown: String) -> Verdict {
        switch send {
        case .failed(let text): return .error(text)
        case .answered:
            if !read { return .warning("The printer answered, but its table couldn't be read back. Refresh to check.") }
            return shows ? .done(done) : .warning(notShown)
        case .uncertain(let text):
            return read && shows ? .done(done + " The printer didn't confirm the command itself.") : .warning(text)
        }
    }

    /// H2C tool_head_display_names.
    static func nozzleName(_ extruderID: Int) -> String { extruderID == 1 ? "Left nozzle" : "Right nozzle" }
    static func extruderName(_ extruderID: Int) -> String { extruderID == 1 ? "Left extruder" : "Right extruder" }
}

// MARK: - Sheet

/// Device > Calibration: the printer calibration steps and the printer's
/// saved flow-dynamics (K) profiles. Starting a calibration always asks for a
/// fresh confirmation; deleting a profile asks too. Every command is sent once
/// and never retried; results are claimed only from the printer's reports.
struct StudioCalibrationSheet: View {
    @ObservedObject var device: StudioDeviceStore
    /// Optional filament catalogue, for profile names (Bambu shows the preset alias).
    var filamentChoices: (() async -> [StudioFilamentChoice])? = nil
    /// What the flow dynamics wizard needs from the app (engine, slice, print ledger).
    var flowDynamics: StudioFlowDynamicsHost? = nil
    /// False when an enclosing navigation stack supplies the back button.
    var showsDone = true
    /// The phone keeps only the printer's general calibration, without filament tools or requests.
    var generalOnly = false
    /// Said under Flow dynamics where its test print cannot be made (the iPhone has no slicer).
    var flowDynamicsNote: String? = nil
    var embeddedNavigation = false
    var openConnectionSetup: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.isPresented) private var isPresented
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var selection = StudioCalibrationItem.defaultSelection
    @State private var phoneChoices: [StudioCalibrationItem: Bool] = [:]
    @State private var progress = StudioCalibrationProgress()
    @State private var startPrompt: StartPrompt?
    @State private var startSend: StartSend?
    @State private var waitedTooLong = false

    @State private var records: [StudioCalibrationRecord]?
    @State private var loadedVersion: Int?
    @State private var historyLoading = false
    @State private var historyError: String?
    @State private var historyAction: String?
    @State private var historyMessage: Message?
    @State private var historyExtruder = 1
    @State private var historyDiameter = 0.4
    @State private var editing: StudioCalibrationRecord?
    @State private var deleting: StudioCalibrationRecord?
    @State private var filamentNames: [String: String] = [:]
    @State private var showsFlowDynamics = false

    private struct StartPrompt: Identifiable {
        let id = UUID()
        let items: Set<StudioCalibrationItem>
    }
    private struct StartSend: Equatable {
        /// uncertain: no answer or the connection dropped; the printer may have it.
        enum Phase: Equatable { case sending, accepted, uncertain(String), failed(String) }
        let id = UUID()
        var phase: Phase
    }
    private struct Message: Equatable {
        enum Tone { case done, waiting, warning, error }
        let text: String
        var tone: Tone = .done

        var needsAttention: Bool { tone == .warning || tone == .error }
        var noticeTone: StudioInlineStatus.Tone {
            switch tone {
            case .done: return .success
            case .waiting: return .working
            case .warning, .error: return .failure
            }
        }
    }

    private static let acceptTimeout: Duration = .seconds(30)

    private var report: StudioCalibrationReport? { device.snapshot.map(StudioCalibrationReport.init) }
    /// The accepted start command whose calibration the report hasn't shown yet.
    private var acceptedID: UUID? {
        switch startSend?.phase {
        case .accepted?, .uncertain?: return startSend?.id
        default: return nil
        }
    }
    private var busy: Bool { device.controlCommandInFlight != nil }

    var body: some View {
        let notice = phoneNotice
        Group {
            if embeddedNavigation {
                navigationContent
            } else {
                NavigationStack { navigationContent }
            }
        }
        // Neutral tint: green is only Start, the sheet's one primary action.
        .tint(StudioColor.textPrimary)
        .studioNotice(notice?.text, tone: notice?.noticeTone ?? .info, identifier: "phone.calibration.notice")
        // The wizard's failures and notices: one thin bar over the sheet's bottom edge.
        .studioNoticeBar(presented: isPresented)
        .presentationBackground(StudioColor.window)
        // As tall as its content asks for (up to the window), so the history is in view without scrolling.
        .frame(idealWidth: 640, idealHeight: 760)
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .task { await prepare() }
        .task(id: acceptedID) { await watchAcceptance() }
        .onChange(of: device.snapshot, initial: true) { _, snapshot in reportChanged(snapshot) }
        .onChange(of: report?.visibleItems) { _, visible in
            if let visible { reconcileSelection(visible) }
        }
        .onChange(of: device.canSendControlCommands) { _, canSend in
            if !generalOnly, canSend, records == nil, !historyLoading { Task { await loadHistory() } }
        }
        .onChange(of: report?.caliVersion) { _, version in
            // Bambu re-reads the table whenever cali_version changes.
            guard !generalOnly, records != nil, version != loadedVersion, !historyLoading, historyAction == nil, !busy else { return }
            Task { await loadHistory() }
        }
    }

    @ViewBuilder private var navigationContent: some View {
        if generalOnly {
            calibrationContent.studioErased()
        } else {
            calibrationContent
                .navigationDestination(isPresented: $showsFlowDynamics) {
                    StudioFlowDynamicsWizard(device: device, host: flowDynamics, names: { filamentNames[$0] })
                }
                .sheet(item: $editing) { record in
                    StudioCalibrationEditSheet(record: record, filament: filamentName(record.filamentID),
                        showsNozzleID: report?.rackSupported == true && record.extruderID == 0,
                        validate: { name, kText in
                            StudioCalibrationHistory.validateEdit(record, name: name, kText: kText, history: records ?? [])
                        },
                        save: { name, k in editing = nil; save(record, name: name, k: k) })
                }
                .studioErased()
        }
    }

    private var calibrationSections: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            if generalOnly, let name = device.endpoint?.displayName {
                Label(name, systemImage: "printer")
                    .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("calibration.printer")
            }
            if let connectionAction, let openConnectionSetup {
                VStack(alignment: .leading, spacing: StudioSpace.x16) {
                    Text(connectionAction.message).studioFont(.body)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(connectionAction.title, action: openConnectionSetup)
                        .buttonStyle(.studioPrimary)
                        .accessibilityIdentifier("calibration.connect")
                }
                .padding(StudioSpace.x16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile))
            }
            if showsDone, let note = statusNote {
                Label(note, systemImage: "info.circle")
                    .studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(StudioSpace.x16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioColor.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
                    .accessibilityIdentifier("calibration.status")
            }
            if let report {
                calibrationCard(report)
                if !generalOnly {
                    flowDynamicsCard
                    historyCard(report)
                }
            }
        }
        .padding(StudioSpace.x20)
        .frame(maxWidth: 680, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var calibrationScroll: some View {
        if generalOnly {
            // The phone has one card. Put the page ID on its real scroll view so
            // a redundant single-child group cannot replace the card's own ID.
            ScrollView { calibrationSections }
                .accessibilityIdentifier("calibration.sheet")
                .studioErased()
        } else {
            ScrollView {
                calibrationSections
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("calibration.sheet")
            }
            .studioErased()
        }
    }

    private var calibrationContent: some View {
        calibrationScroll
        .background(StudioColor.window)
        .navigationTitle("Calibration")
        // Use the large title on the phone's Tools page.
        .navigationBarTitleDisplayMode(showsDone ? .inline : .large)
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("calibration.close")
                }
            }
        }
        .alert(startPrompt.map { confirmation($0.items).title } ?? "",
               isPresented: Binding(get: { startPrompt != nil }, set: { if !$0 { startPrompt = nil } }),
               presenting: startPrompt) { prompt in
            Button("Start calibration") { start(prompt) }.accessibilityIdentifier("calibration.confirm.start")
            Button("Cancel", role: .cancel) {}.accessibilityIdentifier("calibration.confirm.cancel")
        } message: { prompt in
            Text(confirmation(prompt.items).message)
        }
        .studioErased()
    }

    private var statusNote: String? {
        guard let report else { return "Waiting for the printer's report." }
        if !report.supported {
            return generalOnly ? "Calibration isn’t available for this printer yet."
                : "Calibration from this " + StudioDeviceWord.name + " is available for the Bambu Lab H2C only."
        }
        if !device.canSendControlCommands {
            return generalOnly ? "Connect to the printer to calibrate." : "Connect to the printer to calibrate or change flow dynamics profiles."
        }
        return device.identityChangeBlock
    }

    private var connectionAction: (title: String, message: String)? {
        guard generalOnly, openConnectionSetup != nil else { return nil }
        if device.endpoint == nil && report == nil {
            return ("Set up printer", "Set up a printer to calibrate it.")
        }
        if !device.statusIsFresh && (report == nil || report?.supported == true) {
            return ("Connection", "Connect to your printer to calibrate it.")
        }
        return nil
    }

    /// The tab uses the same facts and gates as the sheet, without inserting status rows.
    private var phoneNotice: Message? {
        guard !showsDone else { return nil }
        let command = report.flatMap(startMessage)
        if let command, command.needsAttention { return command }
        if !generalOnly, let historyMessage, historyMessage.needsAttention {
            return historyMessage
        }
        if connectionAction != nil { return nil }
        if let statusNote { return .init(text: statusNote, tone: .warning) }
        if !generalOnly, let historyError, !historyLoading {
            return .init(text: historyError, tone: .error)
        }
        if let command, command.tone == .waiting {
            let text = startSend?.phase == .accepted ? "Waiting for calibration to start…" : command.text
            return .init(text: text, tone: .waiting)
        }
        if let report, let reason = startButton(report).reason {
            return .init(text: reason, tone: .warning)
        }
        if !generalOnly, historyLoading {
            return .init(text: "Reading saved results…", tone: .waiting)
        }
        return nil
    }

    // MARK: Calibration

    private func confirmation(_ items: Set<StudioCalibrationItem>) -> (title: String, message: String) {
        generalOnly ? StudioPhoneCalibrationOptions.confirmation(items, printerName: device.endpoint?.displayName)
            : StudioCalibrationStart.confirmation(items)
    }

    private func reconcileSelection(_ visible: [StudioCalibrationItem]) {
        if generalOnly {
            selection = StudioPhoneCalibrationOptions.selection(available: visible, choices: phoneChoices)
        } else {
            // iPad: a hidden option stays unchecked when it comes back.
            selection.formIntersection(visible)
        }
    }

    private func startButton(_ report: StudioCalibrationReport) -> StudioCalibrationStart.Button {
        StudioCalibrationStart.button(report, selection: selection, completed: progress.outcome == .completed,
            canSend: device.canSendControlCommands && device.identityChangeBlock == nil, commandInFlight: busy || startSend?.phase == .sending,
            awaitingReport: acceptedID != nil && !waitedTooLong)
    }

    private func calibrationCard(_ report: StudioCalibrationReport) -> some View {
        let button = startButton(report)
        let locked = report.isCalibrationRunning || startSend?.phase == .sending || !report.fdmMode
        return card(showsDone ? "Calibration step selection" : "Calibrate", id: "calibration.items") {
            calibrationItems(report, locked: locked)
            if !generalOnly {
                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                    Text("Calibration program").studioFont(.sectionHeader).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityAddTraits(.isHeader)
                    Text("Checks the printer and tunes it.")
                        .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            flowList(report)
            HStack(spacing: StudioSpace.x12) {
                // Bambu's "Completed" state closes the sheet; its label reads "Done".
                // Start is the sheet's one primary (green); Done after completion is neutral.
                Button(button.title == "Completed" ? (generalOnly ? "Clear result" : "Done") : button.title) {
                    tapStart(button, report: report)
                }
                    .buttonStyle(StudioCapsuleButtonStyle(kind: button.title == "Completed" ? .secondary : .primary))
                    .disabled(!button.enabled)
                    .accessibilityIdentifier("calibration.start")
                if report.isCalibrationRunning || startSend?.phase == .sending { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
            }
            if showsDone, let reason = button.reason {
                Text(reason).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("calibration.startReason")
            }
            if showsDone, let message = startMessage(report) { messageView(message, id: "calibration.message") }
        }
    }

    private func calibrationItems(_ report: StudioCalibrationReport, locked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if generalOnly {
                if report.supported {
                    ForEach(Array(StudioPhoneCalibrationOptions.options.enumerated()), id: \.element.id) { index, option in
                        if index > 0 { divider }
                        phoneCalibrationToggle(option, report: report, locked: locked)
                    }
                }
            } else {
                ForEach(Array(report.visibleItems.enumerated()), id: \.element) { index, item in
                    if index > 0 { divider }
                    calibrationToggle(item, locked: locked)
                }
            }
        }
        .studioErased()
    }

    private func phoneCalibrationToggle(_ option: StudioPhoneCalibrationOptions.Option,
                                        report: StudioCalibrationReport, locked: Bool) -> some View {
        let available = report.supported && report.visibleItems.contains(option.item)
        let binding = Binding(get: { available && selection.contains(option.item) }, set: { on in
            guard available, !locked else { return }
            phoneChoices[option.item] = on
            reconcileSelection(report.visibleItems)
        })
        return StudioPhoneCalibrationOptionRow(option: option, isOn: binding, available: available, locked: locked)
            .studioErased()
    }

    private func calibrationToggle(_ item: StudioCalibrationItem, locked: Bool) -> some View {
        let toggle = Toggle(item.title, isOn: Binding(get: { selection.contains(item) },
                                                    set: { on in if on { selection.insert(item) } else { selection.remove(item) } }))
            .studioFont(.body).foregroundStyle(StudioColor.textPrimary)
            .tint(StudioColor.accent)
            .frame(minHeight: StudioSize.minimumTarget)
            .disabled(locked)
            .accessibilityIdentifier("calibration.item." + item.key)
        return Group {
            if !showsDone && dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    Text(item.title).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityHidden(true)
                    toggle.labelsHidden()
                }
                .padding(.vertical, StudioSpace.x8)
            } else {
                toggle
            }
        }
        .studioErased()
    }

    @ViewBuilder private func flowList(_ report: StudioCalibrationReport) -> some View {
        let steps: [StudioCalibrationReport.Step] = report.isCalibrationRunning ? report.steps
            : (progress.outcome == .completed ? StudioCalibrationReport.steps(progress.lastStages, current: nil, allDone: true) : [])
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                Text("Calibration steps").studioFont(.sectionHeader).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityAddTraits(.isHeader)
                ForEach(steps) { step in
                    HStack(spacing: StudioSpace.x12) {
                        Group {
                            switch step.status {
                            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.textSecondary)
                            case .current: ProgressView().controlSize(.small)
                            case .upcoming: Image(systemName: "circle").foregroundStyle(StudioColor.textDisabled)
                            }
                        }
                        .frame(width: 20)
                        Text(step.name).studioFont(.body, weight: step.status == .current ? .semibold : .regular)
                            .foregroundStyle(step.status == .upcoming ? StudioColor.textTertiary : StudioColor.textPrimary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(step.status == .done ? "Done" : (step.status == .current ? "In progress" : "Not started"))
                    .accessibilityIdentifier("calibration.flow.step.\(step.index)")
                }
            }
            .padding(StudioSpace.x12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("calibration.flow")
        }
    }

    private func startMessage(_ report: StudioCalibrationReport) -> Message? {
        switch progress.outcome {
        case .completed: return Message(text: "The printer reports the calibration finished.")
        case .stopped: return Message(text: "The printer reports the calibration stopped before it finished.", tone: .warning)
        case .ended:
            return Message(text: "The printer no longer reports the calibration as running. Check the printer for the result.", tone: .warning)
        case .noResult: break
        }
        guard let startSend else { return nil }
        switch startSend.phase {
        case .sending: return Message(text: "Waiting for the printer to answer…", tone: .waiting)
        case .failed(let text): return Message(text: text, tone: .error)
        case .accepted:
            if report.isCalibrationRunning { return nil }
            return waitedTooLong
                ? Message(text: "Sent, but no calibration is reported yet. Check the printer before trying again.", tone: .warning)
                : Message(text: "The printer accepted the command. Waiting for it to report the calibration…", tone: .waiting)
        case .uncertain(let text):
            if report.isCalibrationRunning { return nil }
            return waitedTooLong
                ? Message(text: text + " The printer hasn't reported a calibration.", tone: .warning)
                : Message(text: text + " The printer may have it, so Start stays off for up to 30 seconds.", tone: .warning)
        }
    }

    private func tapStart(_ button: StudioCalibrationStart.Button, report: StudioCalibrationReport) {
        if button.title == "Completed" {
            progress.reset()
            if showsDone { dismiss() }
            return
        }
        guard button.enabled else { return }
        // A fresh confirmation on every tap, listing exactly what will run.
        startPrompt = StartPrompt(items: selection.intersection(report.visibleItems))
    }

    private func start(_ prompt: StartPrompt) {
        startPrompt = nil
        guard let snapshot = device.snapshot else { return }
        // Re-check against the newest report: the printer may have changed while the alert was up.
        let report = StudioCalibrationReport(snapshot)
        let items = selection.intersection(report.visibleItems)
        guard items == prompt.items else {
            startSend = StartSend(phase: .failed("The available steps changed. Nothing was sent. Review the steps and try again."))
            return
        }
        let button = StudioCalibrationStart.button(report, selection: items, completed: false,
            canSend: device.canSendControlCommands && device.identityChangeBlock == nil, commandInFlight: busy || startSend?.phase == .sending,
            awaitingReport: acceptedID != nil && !waitedTooLong)
        guard button.enabled, let fields = StudioCalibrationCommand.start(items) else {
            startSend = StartSend(phase: .failed((button.reason ?? "The calibration can't start now.") + " Nothing was sent."))
            return
        }
        progress.reset()
        waitedTooLong = false
        let send = StartSend(phase: .sending)
        startSend = send
        Task { @MainActor in
            do {
                _ = try await device.sendControlCommand(fields, envelope: "print", timeout: 10)
                guard startSend?.id == send.id else { return }
                startSend?.phase = .accepted
            } catch {
                guard startSend?.id == send.id else { return }
                switch StudioCalibrationSendResult(error) {
                case .uncertain(let text): startSend?.phase = .uncertain(text)
                case .failed(let text): startSend?.phase = .failed(text)
                case .answered: startSend?.phase = .accepted
                }
            }
        }
    }

    private func watchAcceptance() async {
        waitedTooLong = false
        guard acceptedID != nil else { return }
        try? await Task.sleep(for: Self.acceptTimeout)
        guard !Task.isCancelled, acceptedID != nil else { return }
        waitedTooLong = true
    }

    private func reportChanged(_ snapshot: StudioPrinterSnapshot?) {
        guard let snapshot else { return }
        let report = StudioCalibrationReport(snapshot)
        progress.observe(report)
        // The report now speaks for the command; an earlier "unconfirmed" no longer applies.
        if report.isCalibrationRunning, let phase = startSend?.phase, phase != .sending { startSend = nil }
        // A confirmation opened in one printer state must not send in another.
        if startPrompt != nil, report.isInPrinting || !report.fdmMode { startPrompt = nil }
    }

    // MARK: Flow dynamics

    /// The wizard's entry: Bambu's Flow Dynamics calibration (test print, then results).
    @ViewBuilder private var flowDynamicsCard: some View {
        let capability = device.snapshot.map(StudioFlowDynamicsCapability.init) ?? .init()
        let available = flowDynamics != nil && !capability.methods(legacyValuesAvailable: flowDynamics?.legacyValues != nil).isEmpty
        let report = device.snapshot.map(StudioFlowDynamicsRun.Report.init)
        let running = report.flatMap(StudioFlowDynamicsRun.resumed(from:)) != nil
            || StudioFlowDynamicsRecordStore.application(serial: device.endpoint?.serial)?.load() != nil
        if showsDone || available || running {
            card("Flow dynamics", id: "calibration.flow") {
                HStack(alignment: .center, spacing: StudioSpace.x12) {
                    Text("Tunes how each filament flows.")
                        .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: StudioSpace.x12)
                    Button(running ? "Show progress" : "Calibrate…") { showsFlowDynamics = true }
                        .buttonStyle(.studioSecondary)
                        .disabled(!available && !running)
                        .accessibilityIdentifier("calibration.flow.open")
                }
                if let flowDynamicsNote, !available, !running {
                    Text(flowDynamicsNote).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("calibration.flow.note")
                }
            }
            .studioErased()
        }
    }

    // MARK: Flow dynamics history

    private func historyCard(_ report: StudioCalibrationReport) -> some View {
        let rows = StudioCalibrationHistory.rows(records ?? [], extruderID: historyExtruder, diameter: historyDiameter)
        let showsNozzleID = report.rackSupported && historyExtruder == 0
        let actionsOff = busy || historyLoading || historyAction != nil || !device.canSendControlCommands || device.identityChangeBlock != nil
        let filterLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x12))
            : AnyLayout(HStackLayout(spacing: StudioSpace.x12))
        return card("Saved results", id: "calibration.history") {
            // Segments: calibration.history.extruder.1 (left) / .0 (right).
            StudioSegmented("Nozzle", selection: $historyExtruder,
                            options: [(value: 1, label: StudioCalibrationHistory.nozzleName(1)),
                                      (value: 0, label: StudioCalibrationHistory.nozzleName(0))],
                            identifierPrefix: "calibration.history.extruder")
            .accessibilityIdentifier("calibration.history.extruder")
            filterLayout {
                StudioMenuValue("Nozzle diameter", selection: $historyDiameter,
                                options: StudioCalibrationHistory.diameters.map {
                                    (value: $0, label: String(format: "%.1f mm", locale: Locale(identifier: "en_US_POSIX"), $0))
                                },
                                identifier: "calibration.history.diameter")
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await loadHistory() } }
                    .buttonStyle(.studioSecondary)
                    .disabled(actionsOff)
                    .accessibilityIdentifier("calibration.history.refresh")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("calibration.history.filters")
            historyTips(rows)
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, record in
                if index > 0 { divider }
                historyRow(record, showsNozzleID: showsNozzleID, actionsOff: actionsOff)
            }
            if showsDone, let historyMessage { messageView(historyMessage, id: "calibration.history.message") }
        }
        .alert("Delete this flow dynamics profile?",
               isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { record in
            Button("Delete", role: .destructive) { delete(record) }.accessibilityIdentifier("calibration.confirm.delete")
            Button("Cancel", role: .cancel) {}.accessibilityIdentifier("calibration.confirm.deleteCancel")
        } message: { record in
            Text("\"\(record.name)\" (\(filamentName(record.filamentID)), \(StudioCalibrationHistory.nozzleName(record.extruderID).lowercased()), K \(record.kText)) will be removed from the printer. This can't be undone.")
        }
    }

    @ViewBuilder private func historyTips(_ rows: [StudioCalibrationRecord]) -> some View {
        Group {
            if !showsDone {
                if rows.isEmpty {
                    Text(records == nil ? "Saved results will appear here." : "No saved results for this nozzle.")
                }
            } else if historyLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading saved profiles from the printer…")
                }
            } else if let historyError {
                Label(historyError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.dangerText)
            } else if records == nil {
                Text("The printer's profiles haven't been read yet.")
            } else if rows.isEmpty {
                Text("No saved profiles for this nozzle yet.")
            }
        }
        .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("calibration.history.tips")
    }

    private func historyRow(_ record: StudioCalibrationRecord, showsNozzleID: Bool, actionsOff: Bool) -> some View {
        var details = [filamentName(record.filamentID)]
        if showsNozzleID { details.append("Nozzle ID " + record.nozzleIDLabel) }
        details.append(record.flowName)
        let identity = VStack(alignment: .leading, spacing: StudioSpace.x2) {
            Text(record.name.isEmpty ? "Unnamed" : record.name).studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
            Text(details.joined(separator: " · ")).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
        }
        .fixedSize(horizontal: false, vertical: true)
        let factor = Text("K " + record.kText).studioFont(.value).foregroundStyle(StudioColor.textValue)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("calibration.history.k." + record.tag)
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    identity
                    factor
                    HStack(spacing: StudioSpace.x12) {
                        historyRowActions(record, actionsOff: actionsOff)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .center, spacing: StudioSpace.x12) {
                    identity
                    Spacer(minLength: StudioSpace.x8)
                    factor
                    historyRowActions(record, actionsOff: actionsOff)
                }
            }
        }
        .frame(minHeight: StudioSize.minimumTarget)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calibration.history.row." + record.tag)
    }

    @ViewBuilder private func historyRowActions(_ record: StudioCalibrationRecord, actionsOff: Bool) -> some View {
        Button("Edit") { historyMessage = nil; editing = record }
            .buttonStyle(.studioSecondary)
            .disabled(actionsOff)
            .accessibilityIdentifier("calibration.history.edit." + record.tag)
        // The confirmation alert carries the destructive weight; the row stays quiet.
        Button("Delete", role: .destructive) { historyMessage = nil; deleting = record }
            .buttonStyle(.studioQuiet)
            .disabled(actionsOff)
            .accessibilityIdentifier("calibration.history.delete." + record.tag)
    }

    private func filamentName(_ id: String) -> String {
        if let name = filamentNames[id], !name.isEmpty { return name }
        // A spool in the printer with this filament names it (RFID sub-brand).
        let trays = (device.snapshot?.ams.flatMap(\.trays) ?? []) + (device.snapshot?.externalSpools ?? [])
        if let name = trays.first(where: { $0.filamentID == id })?.subBrand, !name.isEmpty { return name }
        return id.isEmpty ? "Unknown filament" : id
    }

    private func prepare() async {
        if let report { reconcileSelection(report.visibleItems) }
        guard !generalOnly else { return }
        historyDiameter = StudioCalibrationHistory.defaultDiameter(report?.rightNozzleDiameter)
        if device.canSendControlCommands { await loadHistory() }
        if let filamentChoices {
            let choices = await filamentChoices()
            filamentNames = Dictionary(choices.map { ($0.filamentID, $0.name) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// One read of the printer's table (no motion). Returns whether it arrived.
    @discardableResult private func loadHistory() async -> Bool {
        guard !generalOnly else { return false }
        guard device.canSendControlCommands else {
            historyError = "Connect to the printer to read its profiles."; return false
        }
        historyLoading = true
        defer { historyLoading = false }
        let version = device.snapshot?.caliVersion
        do {
            let reply = try await device.sendControlCommand(StudioCalibrationCommand.fetchHistory(), envelope: "print", timeout: 15)
            guard let parsed = StudioCalibrationRecord.parse(reply: reply) else {
                historyError = "The printer could not return its flow dynamics history."; return false
            }
            records = parsed; loadedVersion = version; historyError = nil
            return true
        } catch {
            historyError = error.localizedDescription
            return false
        }
    }

    private func save(_ record: StudioCalibrationRecord, name: String, k: Double) {
        guard !generalOnly, historyAction == nil else { return }
        historyAction = "edit"
        historyMessage = nil
        let fields = StudioCalibrationCommand.edit(record, name: name, k: k)
        Task { @MainActor in
            defer { historyAction = nil }
            let send = await sendOnce(fields)
            // Read the table back (a read, never a resend) and report what it shows.
            let read = await loadHistory()
            let shows = read && StudioCalibrationHistory.tableShows(records, edit: record, name: name, k: k)
            await showVerdict(StudioCalibrationHistory.verdict(send, read: read, shows: shows,
                done: "The printer's table shows the new name and K.",
                notShown: "The printer answered, but its table doesn't show the change yet."), synced: shows)
        }
    }

    private func delete(_ record: StudioCalibrationRecord) {
        deleting = nil
        guard !generalOnly, historyAction == nil else { return }
        historyAction = "delete"
        historyMessage = nil
        let fields = StudioCalibrationCommand.delete(record)
        Task { @MainActor in
            defer { historyAction = nil }
            let send = await sendOnce(fields)
            let read = await loadHistory()
            let shows = read && StudioCalibrationHistory.tableShows(records, deleted: record)
            await showVerdict(StudioCalibrationHistory.verdict(send, read: read, shows: shows,
                done: "The printer's table no longer lists \"\(record.name)\".",
                notShown: "The printer answered, but its table still lists this profile."), synced: shows)
        }
    }

    /// Sends a history command once (never retried) and classifies how it ended.
    private func sendOnce(_ fields: [String: Any]) async -> StudioCalibrationSendResult {
        guard !generalOnly else { return .failed("Filament calibration is unavailable here.") }
        do { _ = try await device.sendControlCommand(fields, envelope: "print", timeout: 10); return .answered }
        catch { return StudioCalibrationSendResult(error) }
    }

    private func showVerdict(_ verdict: StudioCalibrationHistory.Verdict, synced shows: Bool) async {
        guard !generalOnly else { return }
        switch verdict {
        case .done(let text): historyMessage = Message(text: text)
        case .warning(let text): historyMessage = Message(text: text, tone: .warning)
        case .error(let text): historyMessage = Message(text: text, tone: .error)
        }
        // Keep the store's table (the slot sheet's K choices) in step with a change the table shows.
        if shows { _ = try? await device.refreshFlowProfiles() }
    }

    // MARK: Pieces

    private func card<Content: View>(_ title: String, id: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            Text(title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(StudioSpace.x16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    private var divider: some View {
        Rectangle().fill(StudioColor.divider).frame(height: 0.5)
    }

    private func messageView(_ message: Message, id: String) -> some View {
        let symbol: String
        let color: Color
        switch message.tone {
        case .done: symbol = "checkmark.circle.fill"; color = StudioColor.textPrimary
        case .waiting: symbol = "clock"; color = StudioColor.textSecondary
        case .warning: symbol = "exclamationmark.circle"; color = StudioColor.warning
        case .error: symbol = "exclamationmark.triangle.fill"; color = StudioColor.dangerText
        }
        return Label(message.text, systemImage: symbol)
            .studioFont(.body).foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(id)
    }
}

/// EditCalibrationHistoryDialog: Name and Factor K are editable; the rest is shown.
private struct StudioCalibrationEditSheet: View {
    let record: StudioCalibrationRecord
    let filament: String
    let showsNozzleID: Bool
    let validate: @MainActor (String, String) -> Result<(name: String, k: Double), StudioCalibrationHistory.EditError>
    let save: @MainActor (String, Double) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var name = ""
    @State private var kText = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .foregroundStyle(StudioColor.textValue)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("calibration.edit.name")
                    row("Filament", filament)
                    row("Extruder", StudioCalibrationHistory.extruderName(record.extruderID))
                    if showsNozzleID { row("Nozzle ID", record.nozzleIDLabel) }
                    row("Nozzle flow", record.flowName)
                    HStack {
                        Text("Factor K")
                        Spacer(minLength: StudioSpace.x12)
                        TextField("Factor K", text: $kText)
                            .studioFont(.value).foregroundStyle(StudioColor.textValue)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 140)
                            .accessibilityIdentifier("calibration.edit.k")
                    }
                } footer: {
                    if let error {
                        Text(error).studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                            .accessibilityIdentifier("calibration.edit.error")
                    }
                }
                .studioFormRow()
            }
            .studioFormSheet()
            .navigationTitle("Edit flow dynamics profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                        .buttonStyle(.studioQuiet)
                        .accessibilityIdentifier("calibration.edit.cancel")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    // The sheet's one primary action.
                    Button("Save") {
                        switch validate(name, kText) {
                        case .success(let value): save(value.name, value.k)
                        case .failure(let failure): error = failure.localizedDescription
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                    .accessibilityIdentifier("calibration.edit.save")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .toolbarBackground(StudioColor.surface, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .onAppear { name = record.name; kText = record.kText }
        }
        .tint(StudioColor.textPrimary)
        .frame(idealWidth: 560, idealHeight: dynamicTypeSize.isAccessibilitySize ? 760
            : 440 + (showsNozzleID ? 48 : 0) + (error == nil ? 0 : 64))
        .presentationSizing(.form.fitted(horizontal: true, vertical: true))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calibration.edit.sheet")
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            Text(value).studioFont(.value).foregroundStyle(StudioColor.textValue).multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Simulated H2C

#if targetEnvironment(simulator)
extension StudioFilamentUIFixture {
    /// Test-printer behaviour for this feature's commands; false = not handled.
    static let calibrationFixture: FeatureHandler = { fixture, envelope, name, fields, reply in
        StudioCalibrationSimulator.handle(fixture, envelope: envelope, command: name, fields: fields, reply: &reply)
    }
}

/// How the simulated H2C answers this sheet: "calibration" runs the selected
/// stages (PREPARE → RUNNING through an stg list → IDLE with mc_print_stage 1),
/// and extrusion_cali_set / _del edit its own copy of the filament fixture's
/// flow-dynamics table, which it then also serves to extrusion_cali_get.
/// Synthetic values only.
@MainActor enum StudioCalibrationSimulator {
    private static var run: Task<Void, Never>?
    /// The edited table; nil until the first set/del (the filament fixture answers until then).
    private(set) static var profiles: [[String: Any]]?
    static let calibrationFile = "/usr/etc/print/auto_cali_for_user_param.gcode"
    static var stepDelay: Duration = .milliseconds(1500)

    static func reset() { run?.cancel(); run = nil; profiles = nil }

    static func handle(_ fixture: StudioFilamentUIFixture, envelope: String, command: String,
                       fields: [String: Any], reply: inout [String: Any]) -> Bool {
        guard StudioCalibrationCommand.routes.contains(envelope + "." + command) else { return false }
        func refuse(_ reason: String) { reply["result"] = "fail"; reply["reason"] = reason }
        switch command {
        case "calibration":
            let state = fixture.report["gcode_state"] as? String ?? "IDLE"
            guard let option = fields["option"] as? Int, (1...127).contains(option), fields.count == 2 else {
                refuse("invalid option"); return true
            }
            guard !["RUNNING", "PAUSE", "PREPARE", "SLICING"].contains(state) else { refuse("printer is busy"); return true }
            start(fixture, stages: plannedStages(option: option))
        case "extrusion_cali_get":
            // Before any edit the filament fixture answers with its own table.
            guard var table = profiles else { return false }
            if let diameter = fields["nozzle_diameter"] as? String {
                table = table.filter { ($0["nozzle_diameter"] as? String ?? "0.4") == diameter }
            }
            reply["filaments"] = table
            reply["nozzle_diameter"] = fields["nozzle_diameter"] as? String ?? "0.4"
        case "extrusion_cali_set":
            guard let rows = fields["filaments"] as? [[String: Any]], !rows.isEmpty,
                  fields["nozzle_diameter"] is String else { refuse("invalid param"); return true }
            var table = profiles ?? StudioFilamentUIFixture.flowProfiles
            for row in rows {
                guard let text = row["k_value"] as? String, let k = Double(text), k > 0, k < 2,
                      let name = row["name"] as? String, let filament = row["filament_id"] as? String,
                      let extruder = row["extruder_id"] as? Int else { refuse("invalid param"); return true }
                if let index = row["cali_idx"] as? Int {
                    guard let at = table.firstIndex(where: { matches($0, index: index, extruder: extruder, filament: filament) }) else {
                        refuse("cali_idx not found"); return true
                    }
                    table[at]["name"] = name; table[at]["k_value"] = text
                    if let n = row["n_coef"] { table[at]["n_coef"] = n }
                } else {
                    var added = row
                    added["cali_idx"] = (table.compactMap { $0["cali_idx"] as? Int }.max() ?? 0) + 1
                    added.removeValue(forKey: "tray_id")
                    table.append(added)
                }
            }
            profiles = table
            bumpVersion(fixture)
        case "extrusion_cali_del":
            guard let index = fields["cali_idx"] as? Int, let filament = fields["filament_id"] as? String,
                  let extruder = fields["extruder_id"] as? Int else { refuse("invalid param"); return true }
            var table = profiles ?? StudioFilamentUIFixture.flowProfiles
            guard let at = table.firstIndex(where: { matches($0, index: index, extruder: extruder, filament: filament) }) else {
                refuse("cali_idx not found"); return true
            }
            table.remove(at: at)
            profiles = table
            bumpVersion(fixture)
        default:
            return false
        }
        return true
    }

    /// A plausible stage plan per selected option (homing first). Synthetic.
    static func plannedStages(option: Int) -> [Int] {
        var stages = [13]
        if option & StudioCalibrationItem.bedLeveling.bit != 0 { stages += [2, 1] }
        if option & StudioCalibrationItem.vibration.bit != 0 { stages += [3] }
        if option & StudioCalibrationItem.motorNoise.bit != 0 { stages += [25] }
        if option & StudioCalibrationItem.nozzleOffset.bit != 0 { stages += [7, 14, 39] }
        if option & StudioCalibrationItem.highTemperatureBed.bit != 0 { stages += [54, 40] }
        if option & StudioCalibrationItem.microLidar.bit != 0 { stages += [12] }
        if option & StudioCalibrationItem.clumpingPosition.bit != 0 { stages += [65] }
        var seen = Set<Int>()
        return stages.filter { seen.insert($0).inserted }
    }

    private static func matches(_ row: [String: Any], index: Int, extruder: Int, filament: String) -> Bool {
        row["cali_idx"] as? Int == index && (row["extruder_id"] as? Int ?? 0) == extruder && row["filament_id"] as? String == filament
    }

    private static func bumpVersion(_ fixture: StudioFilamentUIFixture) {
        fixture.report["cali_version"] = (fixture.report["cali_version"] as? Int ?? 0) + 1
        fixture.publish()
    }

    private static func start(_ fixture: StudioFilamentUIFixture, stages: [Int]) {
        run?.cancel()
        fixture.report["gcode_state"] = "PREPARE"
        fixture.report["gcode_file"] = calibrationFile
        fixture.report["print_type"] = "system"
        fixture.report["mc_print_stage"] = 2
        fixture.report["mc_percent"] = 0
        fixture.report["stg"] = stages
        fixture.report["stg_cur"] = stages.first ?? 0
        // The reply's publish() carries this first report.
        run = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard fixture.report["gcode_state"] as? String == "PREPARE" else { return }
            fixture.report["gcode_state"] = "RUNNING"; fixture.publish()
            var index = 0
            while index < stages.count {
                do { try await Task.sleep(for: stepDelay) } catch { return }
                let state = fixture.report["gcode_state"] as? String
                if state == "PAUSE" { continue }
                // A stop (print controls set FAILED) ends the run where it is.
                guard state == "RUNNING" else { return }
                index += 1
                if index < stages.count {
                    fixture.report["stg_cur"] = stages[index]
                    fixture.report["mc_percent"] = index * 100 / stages.count
                    fixture.publish()
                }
            }
            fixture.report["gcode_state"] = "IDLE"
            fixture.report["mc_print_stage"] = 1
            fixture.report["mc_percent"] = 100
            fixture.report["stg_cur"] = 0
            fixture.report["stg"] = [Int]()
            fixture.report["print_type"] = "idle"
            fixture.publish()
        }
    }
}
#endif
