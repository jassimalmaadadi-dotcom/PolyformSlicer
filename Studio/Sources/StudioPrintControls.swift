import SwiftUI
import UIKit

// Bambu Studio's Device > Status panel controls (spec 05; StatusPanel.cpp,
// DeviceManager.cpp, Widgets/FanControl.cpp, DeviceCore/DevAxis*, DevFan,
// DevLamp*, DevChamberCtrl), sent on this iPad's own LAN session:
// pause / resume / stop, print speed, nozzle / bed / chamber set points,
// chamber light, Air Management, jog / home and extruder feed.
// Pure report decoding, limits, gates and the exact command fields come
// first; the SwiftUI card follows; the simulated H2C is at the end.

// MARK: - Values

/// Bambu's print speed levels (DevDefs.h DevPrintingSpeedLevel) with the
/// names StatusPanel::on_switch_speed shows.
enum StudioPrintControlSpeed: Int, CaseIterable, Identifiable, Sendable {
    case silent = 1, standard, sport, ludicrous
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .silent: return "Silent"
        case .standard: return "Standard"
        case .sport: return "Sport"
        case .ludicrous: return "Ludicrous"
        }
    }
}

enum StudioPrintControlAxis: String, Sendable { case x = "X", y = "Y", z = "Z" }

/// A temperature the panel can set. Nozzle IDs are physical extruders (H2C: 0 right, 1 left).
enum StudioPrintControlHeater: Hashable, Sendable {
    case nozzle(Int), bed, chamber

    func action(_ celsius: Int) -> StudioPrintControlAction {
        switch self {
        case .nozzle(let id): return .nozzleTemperature(extruderID: id, celsius: celsius)
        case .bed: return .bedTemperature(celsius)
        case .chamber: return .chamberTemperature(celsius)
        }
    }
}

/// One owner request. Every case maps to Bambu's exact command(s).
enum StudioPrintControlAction: Equatable, Sendable {
    case pause, resume, stop
    case speed(StudioPrintControlSpeed)
    case nozzleTemperature(extruderID: Int, celsius: Int)
    case bedTemperature(Int)
    case chamberTemperature(Int)
    case chamberLight(on: Bool)
    /// FanControl's ten steps: step × 10 %.
    case fan(partID: Int, step: Int)
    case airDuctMode(Int)
    case coolingFilter(on: Bool)
    /// The distance Bambu passes to DevAxis::Ctrl_Axis: ±1 or ±10 mm (Z−: bed up on CoreXY).
    case jog(StudioPrintControlAxis, millimetres: Int)
    case home
    /// -10 retract (up arrow), +10 extrude (down arrow), on the active extruder.
    case extrude(extruderID: Int, millimetres: Int)
}

/// Presentation gate mirrors the Store's monitor-only exceptions.
/// It supplies a reason; the Store remains the write authority.
enum StudioPrintControlIdentityReason {
    static func reason(_ action: StudioPrintControlAction, identityBlock: String?, existing: String? = nil) -> String? {
        switch action {
        case .pause, .stop, .chamberLight: return existing
        default: return identityBlock ?? existing
        }
    }
}

/// device.airduct as DevFan::ParseV3_0 reads it.
struct StudioPrintControlAirDuct: Equatable, Sendable {
    struct Mode: Equatable, Sendable, Identifiable {
        let id: Int
        /// Part IDs (ctrl >> 4) the owner may set in this mode.
        let controlled: [Int]
        /// Part IDs (off >> 4) forced off in this mode.
        let off: [Int]
    }
    struct Part: Equatable, Sendable {
        /// id bits 0...3: 0 fan, 1 door.
        let type: Int
        /// id bits 4...11 (DevFan.h AIR_FUN): 1 parts, 2 aux, 3 exhaust, 6 heat, 10 aux 1.
        let id: Int
        let function: Int
        /// state bits 0...7: speed in percent.
        let speed: Int
        let rangeStart: Int
        let rangeEnd: Int
    }
    /// FanControlNew::update_mode: in ctrl → adjustable, in off → "Off", otherwise "Auto".
    enum PartStatus: Equatable, Sendable { case adjustable, automatic, off }

    /// modeCur: 0 cooling (filter), 1 heating (internal filter), 2 exhaust, 3 full cooling, 255 init, -1 none.
    var currentMode: Int
    /// subMode in cooling mode: 1 filter on, 0 off (AirDuctData::IsCoolingFilerOn).
    var subMode: Int
    /// Ordered by mode ID like Bambu's std::map; exhaust (2) is never offered.
    var modes: [Mode]
    var parts: [Part]

    var isCooling: Bool { currentMode == 0 }
    var isHeating: Bool { currentMode == 1 }
    var filterOn: Bool { subMode == 1 }

    func status(ofPart id: Int) -> PartStatus {
        guard currentMode >= 0 else { return .adjustable }
        // std::map operator[]: an unreported current mode reads as an empty mode ("Auto").
        let mode = modes.first { $0.id == currentMode }
        if mode?.off.contains(id) == true { return .off }
        return mode?.controlled.contains(id) == true ? .adjustable : .automatic
    }

    init(currentMode: Int, subMode: Int, modes: [Mode], parts: [Part]) {
        self.currentMode = currentMode; self.subMode = subMode; self.modes = modes; self.parts = parts
    }

    /// Series O (H2C) keeps only the first two modeList entries (DevFan.cpp:183-203).
    init?(_ value: PrinterJSON?, seriesO: Bool) {
        guard let duct = value?.object else { return nil }
        var byID: [Int: Mode] = [:]
        for (index, entry) in (duct["modeList"]?.array ?? []).enumerated() {
            if seriesO && index >= 2 { break }
            guard let object = entry.object else { continue }
            let id = object["modeId"]?.integer ?? -1
            if id == 2 { continue } // AIR_DUCT_EXHAUST, STUDIO-12796
            byID[id] = Mode(id: id,
                            controlled: (object["ctrl"]?.array ?? []).compactMap(\.integer).map { $0 >> 4 },
                            off: (object["off"]?.array ?? []).compactMap(\.integer).map { $0 >> 4 })
        }
        let parts: [Part] = (duct["parts"]?.array ?? []).compactMap { entry in
            guard let object = entry.object, let raw = object["id"]?.integer else { return nil }
            let id = UInt32(truncatingIfNeeded: raw)
            let state = UInt32(truncatingIfNeeded: object["state"]?.integer ?? 0)
            let range = UInt32(truncatingIfNeeded: object["range"]?.integer ?? 0)
            return Part(type: Int(id & 0xF), id: Int((id >> 4) & 0xFF), function: object["func"]?.integer ?? 0,
                        speed: Int(state & 0xFF), rangeStart: Int(range & 0xFFFF), rangeEnd: Int(range >> 16))
        }
        self.init(currentMode: duct["modeCur"]?.integer ?? -1, subMode: duct["subMode"]?.integer ?? -1,
                  modes: byID.keys.sorted().compactMap { byID[$0] }, parts: parts)
    }
}

// MARK: - Limits

/// Set-point limits and model facts. For H2C these come from Bambu's printer
/// profile (resources/printers/O1C2.json, O1C.json), which Bambu Studio merges
/// over whatever the printer reports (spec 05 §0.4).
struct StudioPrintControlLimits: Equatable, Sendable {
    var nozzle: ClosedRange<Int>
    /// Bambu's bed field minimum is 20 (StatusPanel.cpp:87); 0 (off) is always accepted.
    var bed: ClosedRange<Int>
    var chamberDisplayed: Bool
    var chamberEditable: Bool
    var chamber: ClosedRange<Int>
    /// support_chamber_temp_switch_heating; nil: never switches.
    var chamberHeatingSwitch: Int?
    var isSeriesO: Bool
    var isCoreXY: Bool
    /// support_aux_fan (also used for the exhaust fan, DevFan.h:133-134).
    var auxFan: Bool

    static let h2cModels: Set<String> = ["O1C", "O1C2", "O1C2-V2"]
    static let h2c = StudioPrintControlLimits(nozzle: 0...350, bed: 20...120, chamberDisplayed: true,
                                              chamberEditable: true, chamber: 0...65, chamberHeatingSwitch: 40,
                                              isSeriesO: true, isCoreXY: true, auxFan: true)

    static func isH2C(_ snapshot: StudioPrinterSnapshot) -> Bool {
        if let model = snapshot.printerModel { return h2cModels.contains(model) }
        return snapshot.productName == "Bambu Lab H2C"
    }

    /// H2C's profile values, or (other printers) the merged report with Bambu's defaults.
    static func forPrinter(_ snapshot: StudioPrinterSnapshot) -> StudioPrintControlLimits {
        let tree = snapshot.reportTree
        func pair(_ key: String) -> ClosedRange<Int>? {
            guard let values = tree[key]?.array?.compactMap(\.integer), values.count >= 2, values[0] <= values[1] else { return nil }
            return values[0]...values[1]
        }
        // Exact pinned model/OTA maxima; live reports may lower, never raise them.
        let nozzleMaximum: [String: Int] = ["BL-P001": 300, "BL-P002": 300, "C11": 300, "C12": 300, "C13": 320, "N1": 300, "N2S": 300, "N6": 300, "N6-V2": 300, "N7": 300, "N7-V2": 300, "N9": 300, "O1C2": 350, "O1C2-V2": 350, "O1D": 350, "O1D-V2": 350, "O1E": 350, "O1E-V2": 350, "O1S": 350, "O1S-V2": 350, "O1C": 350]
        let nozzleProductMaximum: [String: Int] = ["Bambu Lab X1 Carbon": 300, "Bambu Lab X1": 300, "Bambu Lab P1P": 300, "Bambu Lab P1S": 300, "Bambu Lab X1E": 320, "Bambu Lab A1 mini": 300, "Bambu Lab A1": 300, "Bambu Lab X2D": 300, "Bambu Lab P2S": 300, "Bambu Lab A2L": 300, "Bambu Lab H2C": 350, "Bambu Lab H2D": 350, "Bambu Lab H2D Pro": 350, "Bambu Lab H2S": 350]
        let nozzleCode = snapshot.printerModel ?? ""
        let officialNozzleMax = nozzleMaximum[nozzleCode] ?? (nozzleCode.isEmpty ? snapshot.productName.flatMap { nozzleProductMaximum[$0] } : nil) ?? 300
        let reportedNozzle = pair("nozzle_temp_range")
        let nozzleMax = max(0, min(officialNozzleMax, reportedNozzle?.upperBound ?? officialNozzleMax))
        let nozzleMin = max(0, reportedNozzle?.lowerBound ?? (isH2C(snapshot) ? 0 : 20))
        let nozzleRange = nozzleMax < nozzleMin ? 0...0 : nozzleMin...nozzleMax
        if isH2C(snapshot) {
            var limits = h2c
            limits.nozzle = nozzleRange
            let reportedBedMax = [pair("bed_temp_range")?.upperBound, tree["bed_temperature_limit"]?.nonnegativeInteger].compactMap { $0 }.min()
            let bedMax = max(0, min(h2c.bed.upperBound, reportedBedMax ?? h2c.bed.upperBound))
            limits.bed = bedMax < h2c.bed.lowerBound ? 0...0 : h2c.bed.lowerBound...bedMax
            return limits
        }
        // Pinned Bambu printer configs and official heatbed specifications.
        // X1/X1 Carbon: unknown supply voltage uses the lower 220-V maximum.
        // Reported capabilities may lower these limits, never raise them.
        let knownMaximum: [String: Int] = [
            "N1": 80,
            "N2S": 100,
            "N9": 80,
            "C11": 100,
            "C12": 100,
            "C13": 110,
            "BL-P001": 110,
            "BL-P002": 110,
            "N7": 110,
            "N7-V2": 110]
        let knownProductMaximum: [String: Int] = ["Bambu Lab A1 mini": 80, "Bambu Lab A1": 100, "Bambu Lab A2L": 80, "Bambu Lab P1P": 100, "Bambu Lab P1S": 100, "Bambu Lab X1E": 110, "Bambu Lab X1 Carbon": 110, "Bambu Lab X1": 110, "Bambu Lab P2S": 110]
        let code = snapshot.printerModel ?? ""
        let knownBedMax = knownMaximum[code] ?? (code.isEmpty ? snapshot.productName.flatMap { knownProductMaximum[$0] } : nil)
        let reportedBedMax = [pair("bed_temp_range")?.upperBound, tree["bed_temperature_limit"]?.nonnegativeInteger].compactMap { $0 }.min()
        let bedMax = min(knownBedMax ?? 120, reportedBedMax ?? knownBedMax ?? 120)
        let editable = tree["support_chamber_temp_edit"]?.bool ?? false
        let model = snapshot.printerModel ?? ""
        // A2L uses the bed-moving I3 axis convention. Exact OTA fallback is
        // used only when the authenticated report omitted a model code.
        let isA2L = model == "N9" || (model.isEmpty && snapshot.productName == "Bambu Lab A2L")
        return StudioPrintControlLimits(
            nozzle: nozzleRange, bed: bedMax < 20 ? 0...0 : 20...bedMax,
            chamberDisplayed: tree["support_chamber_temp_display"]?.bool ?? tree["support_chamber"]?.bool ?? false,
            chamberEditable: editable, chamber: editable ? (pair("support_chamber_temp_edit_range") ?? 0...60) : 0...60,
            chamberHeatingSwitch: editable ? tree["support_chamber_temp_switch_heating"]?.integer : nil,
            isSeriesO: model.hasPrefix("O1"), isCoreXY: !isA2L && !["N1", "N2S"].contains(model),
            auxFan: tree["support_aux_fan"]?.bool ?? false)
    }

    func range(_ heater: StudioPrintControlHeater) -> ClosedRange<Int> {
        switch heater {
        case .nozzle: return nozzle
        case .bed: return bed
        case .chamber: return chamber
        }
    }

    /// TempInput::CheckIsValidVal (both bounds; 0 turns the heater off).
    func validate(_ heater: StudioPrintControlHeater, _ celsius: Int) -> String? {
        if celsius == 0 { return nil }
        let range = range(heater)
        if celsius > range.upperBound { return "The maximum temperature cannot exceed \(range.upperBound) °C." }
        if celsius < range.lowerBound { return "The minimum temperature should not be less than \(range.lowerBound) °C." }
        return nil
    }
}

// MARK: - Report

/// Everything the panel reads from the merged push_status report.
struct StudioPrintControlReport: Equatable, Sendable {
    struct Nozzle: Equatable, Sendable {
        var temperature: Double?
        var target: Double?
        /// extruder info bit 3 (DevExtder::HasNozzleInstalled); nil when info isn't reported.
        var hotendInstalled: Bool?
    }
    struct Fan: Equatable, Sendable, Identifiable {
        /// Air-duct part ID: set_fan's fan_index and M106's P.
        var id: Int
        /// 0...10 (× 10 %).
        var step: Int
        var status: StudioPrintControlAirDuct.PartStatus
        var name: String { StudioPrintControlNames.part(id) }
    }

    var limits: StudioPrintControlLimits
    var state: String?
    /// job.job_state (DevStatus): 6 pausing, 11 stopping; 10 (finishing) reads as 8.
    var jobState: Int?
    var speedLevel: StudioPrintControlSpeed?
    var speedPercent: Int?
    var chamberLightOn: Bool?
    /// stat bit 36: ask before turning the light off (AI monitoring needs it).
    var lampOffRecheck = false
    /// device.type bit 0; false in laser / cutting mode.
    var fdmMode = true
    /// home_flag as its 32-bit pattern (the H2C reports a negative int32).
    var homeFlag: UInt32?
    /// fun bit 32 back_to_center, bit 38 xyz_ctrl, bit 39 set_bed_temp, bit 46 cooling filter.
    var mqttHoming = false
    var mqttAxis = false
    var mqttBedTemperature = false
    var coolingFilterSupported = false
    /// cfg, fun, aux and stat all reported (MachineObject::check_enable_np).
    var newProtocol = false
    var airDuct: StudioPrintControlAirDuct?
    var fans: [Fan] = []
    /// set_fan (new protocol with an air duct) rather than G-code M106.
    var fansUseAirDuct = false
    var extruderCount = 0
    /// extruder.state bits 4...7; nil while switching (0xF).
    var currentExtruderID: Int?
    var nozzles: [Int: Nozzle] = [:]
    var bedTemperature: Double?
    var bedTarget: Double?
    var chamberTemperature: Double?
    var chamberTarget: Double?
    /// A calibration print (auto_cali_for_user) is running: Bambu resets the job controls.
    var calibrating = false
    var resumeBlockedOnPrinter = false

    init(_ snapshot: StudioPrinterSnapshot) {
        let tree = snapshot.reportTree
        limits = .forPrinter(snapshot)
        state = snapshot.state
        newProtocol = snapshot.usesNewProtocol
        jobState = tree["job"]?.object?["job_state"]?.integer.map { $0 == 10 ? 8 : $0 }
        let cfg = tree["cfg"]?.text
        // DevPrintOptions: spd_lvl, then cfg bits 8...10 win whenever cfg is reported.
        let level = cfg != nil ? Self.hexField(cfg, offset: 8, count: 3) : tree["spd_lvl"]?.integer
        speedLevel = level.flatMap(StudioPrintControlSpeed.init(rawValue:))
        speedPercent = tree["spd_mag"]?.integer
        if newProtocol {
            // parse_new_info: cfg bit 7 overrides lights_report; stat bit 36; device.type.
            chamberLightOn = cfg.flatMap { StudioFlagBits.hex($0, bit: 7) }
            lampOffRecheck = tree["stat"]?.text.flatMap { StudioFlagBits.hex($0, bit: 36) } == true
            fdmMode = snapshot.deviceMode.flatMap { Int($0) }.map { $0 & 1 == 1 } ?? true
        } else {
            chamberLightOn = Self.legacyLight(tree["lights_report"])
        }
        homeFlag = tree["home_flag"]?.integerTokenText.flatMap { Int64($0) }.map { UInt32(truncatingIfNeeded: $0) }
        let fun = tree["fun"]?.text
        mqttHoming = Self.flag(fun, 32)
        mqttAxis = Self.flag(fun, 38)
        mqttBedTemperature = newProtocol && Self.flag(fun, 39)
        coolingFilterSupported = newProtocol && Self.flag(fun, 46)
        airDuct = newProtocol ? StudioPrintControlAirDuct(tree["device"]?.object?["airduct"], seriesO: limits.isSeriesO) : nil
        if let duct = airDuct, !duct.modes.isEmpty {
            // Doors (type 1) are not fans; set_fan is never sent to them.
            fans = duct.parts.filter { $0.type == 0 }.map {
                Fan(id: $0.id, step: min(10, max(0, $0.speed / 10)), status: duct.status(ofPart: $0.id))
            }
            fansUseAirDuct = true
        } else {
            // DevFan::converse_to_duct: Parts, plus Aux and Exhaust (both from support_aux_fan).
            let speeds = Self.legacyFanSpeeds(tree)
            fans = ([1] + (limits.auxFan ? [2, 3] : [])).map {
                Fan(id: $0, step: min(10, Int((Double(speeds[$0] ?? 0) / 25.5).rounded())), status: .adjustable)
            }
            fansUseAirDuct = airDuct != nil
        }
        extruderCount = snapshot.physicalExtruderCount ?? snapshot.extruders.count
        for extruder in snapshot.extruders {
            nozzles[extruder.id ?? 0] = Nozzle(temperature: extruder.temperature, target: extruder.targetTemperature,
                hotendInstalled: extruder.rawInfo.flatMap { UInt64($0) }.map { ($0 >> 3) & 1 == 1 })
        }
        if extruderCount <= 1 {
            currentExtruderID = 0
        } else if let packed = snapshot.extruderState {
            let current = Int((packed >> 4) & 0xF)
            currentExtruderID = current == 0xF ? nil : current
        }
        bedTemperature = snapshot.bedTemperature
        bedTarget = snapshot.bedTargetTemperature
        chamberTemperature = snapshot.chamberTemperature
        chamberTarget = snapshot.chamberTargetTemperature
        let stage = tree["stg_cur"]?.integer ?? 0
        calibrating = (snapshot.gcodeFile ?? "").contains("auto_cali_for_user") && stage != 0
            && Self.printingStates.contains(snapshot.state ?? "")
        resumeBlockedOnPrinter = snapshot.resumeBlockedOnPrinter
    }

    static let printingStates: Set<String> = ["RUNNING", "PAUSE", "PREPARE", "SLICING"]

    /// MachineObject::is_in_printing.
    var isPrinting: Bool { Self.printingStates.contains(state ?? "") }
    var isPaused: Bool { state == "PAUSE" }
    /// Jog, home and extruder buttons are disabled while printing and not paused (StatusPanel.cpp:3603-3607).
    var motionLocked: Bool { isPrinting && !isPaused }

    /// DevAxis::IsAxisAtHome*: a home_flag of 0 (or none) counts as homed.
    func isHomed(_ axis: StudioPrintControlAxis) -> Bool {
        guard let flag = homeFlag, flag != 0 else { return true }
        switch axis {
        case .x: return flag & 1 == 1
        case .y: return (flag >> 1) & 1 == 1
        case .z: return (flag >> 2) & 1 == 1
        }
    }
    /// The report positively says X, Y and Z are homed.
    var allAxesReportedHomed: Bool { (homeFlag ?? 0) & 7 == 7 }

    /// tool_head_display_names (O1C2.json): 0 right, 1 left.
    func nozzleName(_ id: Int) -> String {
        guard extruderCount >= 2 else { return "Nozzle" }
        return id == 1 ? "Left nozzle" : "Right nozzle"
    }

    /// The tile title: "Left" / "Right" on two-nozzle printers (the tile reads as a nozzle already).
    func shortTitle(_ heater: StudioPrintControlHeater) -> String {
        if case .nozzle(let id) = heater, extruderCount >= 2 { return id == 1 ? "Left" : "Right" }
        return title(heater)
    }

    func title(_ heater: StudioPrintControlHeater) -> String {
        switch heater {
        case .nozzle(let id): return nozzleName(id)
        case .bed: return "Bed"
        case .chamber: return "Chamber"
        }
    }

    func reading(_ heater: StudioPrintControlHeater) -> (current: Double?, target: Double?) {
        switch heater {
        case .nozzle(let id): return (nozzles[id]?.temperature, nozzles[id]?.target)
        case .bed: return (bedTemperature, bedTarget)
        case .chamber: return (chamberTemperature, chamberTarget)
        }
    }

    /// The set points this printer offers, left nozzle before right like the printer.
    var heaters: [StudioPrintControlHeater] {
        var list: [StudioPrintControlHeater] = []
        if extruderCount >= 2 {
            list += [1, 0].filter { nozzles[$0] != nil }.map { StudioPrintControlHeater.nozzle($0) }
        } else if nozzles[0] != nil {
            list.append(.nozzle(0))
        }
        list.append(.bed)
        if limits.chamberDisplayed { list.append(.chamber) }
        return list
    }

    static func flag(_ raw: String?, _ bit: Int) -> Bool { raw.flatMap { StudioFlagBits.hex($0, bit: bit) } == true }

    /// Bits offset..<offset+count of a hex flag string of any length.
    static func hexField(_ raw: String?, offset: Int, count: Int) -> Int? {
        guard let raw else { return nil }
        var value = 0
        for index in 0..<count {
            guard let bit = StudioFlagBits.hex(raw, bit: offset + index) else { return nil }
            if bit { value |= 1 << index }
        }
        return value
    }

    /// lights_report[node == "chamber_light"].mode; "flashing" counts as on (DevLamp.h:26).
    static func legacyLight(_ value: PrinterJSON?) -> Bool? {
        guard let entries = value?.array else { return nil }
        for case let .object(entry) in entries where entry["node"]?.text == "chamber_light" {
            switch entry["mode"]?.text {
            case "on", "flashing": return true
            case "off": return false
            default: return nil
            }
        }
        return nil
    }

    /// DevFan::ParseV1_0 on a 0...255 scale: fan_gear bytes, else the 0...15 strings.
    static func legacyFanSpeeds(_ tree: [String: PrinterJSON]) -> [Int: Int] {
        if let gear = tree["fan_gear"]?.unsigned {
            return [1: Int(gear & 0xFF), 2: Int((gear >> 8) & 0xFF), 3: Int((gear >> 16) & 0xFF)]
        }
        func level(_ key: String) -> Int {
            guard let value = tree[key]?.scalarText.flatMap({ Int($0) }) else { return 0 }
            return Int(((Double(value) / 1.5).rounded(.down) * 25.5).rounded())
        }
        return [1: level("cooling_fan_speed"), 2: level("big_fan1_speed"), 3: level("big_fan2_speed")]
    }
}

// MARK: - Names and texts

enum StudioPrintControlNames {
    /// FanControlPopupNew::get_fan_func_name built-ins (H2C has no "fan" naming section).
    static func part(_ id: Int) -> String {
        switch id {
        case 0: return "Hotend"
        case 1: return "Parts"
        case 2: return "Aux"
        case 3: return "Exhaust"
        case 4: return "Nozzle1"
        case 5: return "MC Board"
        case 6: return "Heat"
        default: return "Fan"
        }
    }

    static func mode(_ id: Int) -> String {
        switch id {
        case 0: return "Cooling"
        case 1: return "Heating"
        case 2: return "Exhaust"
        case 3: return "Full Cooling"
        case 255: return "Init"
        default: return "Fan"
        }
    }

    /// The stage's one-line form of `modeDescription`: which materials the mode suits. Empty for
    /// a mode with nothing short to say (the line keeps its height).
    static func modeHint(_ id: Int) -> String {
        switch id {
        case 0: return "For PLA, PETG and TPU"
        case 1: return "For ABS, ASA, PC and PA"
        case 3: return "For PLA and TPU, fully cooled"
        default: return ""
        }
    }

    /// FanControlPopupNew::init_names label_text.
    static func modeDescription(_ id: Int) -> String {
        switch id {
        case 0: return "Cooling mode is suitable for printing PLA/PETG/TPU materials and filters the chamber air."
        case 1: return "Heating mode is suitable for printing ABS/ASA/PC/PA materials and circulates filters the chamber air."
        case 2: return "Exhaust"
        case 3: return "Strong cooling mode is suitable for printing PLA/TPU materials. In this mode, the printouts will be fully cooled."
        case 255: return "Init"
        default: return "The fan controls the temperature during printing to improve print quality. The system automatically adjusts the fan's switch and speed according to different printing materials."
        }
    }

    static func celsius(_ value: Double?) -> String {
        value.map { "\(Int($0.rounded())) °C" } ?? "–"
    }

    static func target(_ value: Double?) -> String {
        guard let value else { return "not reported" }
        return value <= 0 ? "off" : celsius(value)
    }

    static func state(_ state: String?) -> String {
        switch state {
        case "IDLE": return "Idle"
        case "PREPARE": return "Preparing"
        case "SLICING": return "Slicing"
        case "RUNNING": return "Printing"
        case "PAUSE": return "Paused"
        case "FINISH": return "Finished"
        case "FAILED": return "Stopped"
        case .some(let other): return other
        case .none: return "not reported"
        }
    }
}

// MARK: - Gates

/// What tapping a control does now. Like Bambu Studio's Status panel, a tap
/// sends at once; only the questions the desktop itself asks are asked here
/// (auto homing, stopping the print, lights off during a task, fan/filter
/// changes during a print, a chamber target that switches to heating mode).
enum StudioPrintControlGate: Equatable, Sendable {
    /// Bambu Studio's own question first, then send once.
    case confirm
    /// Send at once, as the desktop does.
    case direct
    /// An X / Y / Z move with that axis not homed: offer homing (RecenterDialog).
    case needsHoming
    /// Bambu's warning instead of the command; nothing is sent.
    case notice(title: String, message: String)
    case disabled(String)

    var isDisabled: Bool { if case .disabled = self { return true }; return false }
    var reason: String? { if case .disabled(let reason) = self { return reason }; return nil }
}

enum StudioPrintControlRules {
    static let speedHint = "This only takes effect during printing"
    static let heatFirstText = "Heat the nozzle above 170 °C before loading or unloading filament."
    static let chamberCoolingText = "Chamber temperature cannot be changed in cooling mode while printing."
    static let modeLockedText = "The selected material only supports the current fan mode, and it can't be changed during printing."
    static let lampOffText = "Turning off the light during a print stops AI monitoring, such as spaghetti detection."
    static let fanWhilePrintingText = "Changing fan speed while printing may affect print quality."
    static let filterWhilePrintingText = "Filtering while printing may reduce cooling and affect print quality."
    static let filterTip = "Enabling filtration redirects the right fan to filter gas, which may reduce cooling performance."
    static let recenterText = "Home all axes first so the printer knows where the toolhead is and stays within its limits."
    static let movementLockedText = "Movement is unavailable while printing. Pause the print first."
    /// TEMP_THRESHOLD_ALLOW_E_CTRL (StatusPanel.cpp:79).
    static let extrudeMinimum = 170.0

    static func gate(_ action: StudioPrintControlAction, _ report: StudioPrintControlReport, replacing: StudioPrintControlAction? = nil) -> StudioPrintControlGate {
        switch action {
        case .pause:
            if report.calibrating { return .disabled("Print controls are unavailable during calibration.") }
            if report.jobState == 6 { return .disabled("The printer is pausing.") }
            return report.state == "RUNNING" ? .direct : .disabled("Pause is available while the printer is printing.")
        case .resume:
            if report.calibrating { return .disabled("Print controls are unavailable during calibration.") }
            guard report.state == "PAUSE" else { return .disabled("Resume is available while the print is paused.") }
            // check_resume_condition: job_attr bits 4...7 above 1.
            return report.resumeBlockedOnPrinter ? .disabled(StudioPrinterSnapshot.resumeOnPrinterText) : .direct
        case .stop:
            if report.calibrating { return .disabled("Print controls are unavailable during calibration.") }
            if report.jobState == 11 { return .disabled("The printer is stopping.") }
            return ["RUNNING", "PAUSE"].contains(report.state ?? "")
                ? .confirm : .disabled("Stop is available while a print is running or paused.")
        case .speed(let level):
            guard report.isPrinting else { return .disabled(speedHint + ".") }
            let selected: StudioPrintControlSpeed?
            if case .speed(let requested) = replacing { selected = requested } else { selected = report.speedLevel }
            return selected == level ? .disabled("The print already runs at this speed.") : .direct
        case .nozzleTemperature(let id, let celsius):
            guard let nozzle = report.nozzles[id] else { return .disabled("The \(report.nozzleName(id).lowercased()) is not reported.") }
            if !(nozzle.hotendInstalled ?? (report.extruderCount < 2)) {
                let side = report.extruderCount >= 2 ? (id == 1 ? "Left" : "Right") + " extruder" : "Extruder"
                return .notice(title: "Warning", message: side + " hotend not detected. Cannot set nozzle temperature.")
            }
            return report.limits.validate(.nozzle(id), celsius).map { StudioPrintControlGate.disabled($0) } ?? .direct
        case .bedTemperature(let celsius):
            return report.limits.validate(.bed, celsius).map { StudioPrintControlGate.disabled($0) } ?? .direct
        case .chamberTemperature(let celsius):
            guard report.limits.chamberEditable else { return .disabled("This printer doesn't accept a chamber temperature.") }
            if report.isPrinting, report.airDuct?.isCooling == true {
                return .notice(title: "Warning", message: chamberCoolingText)
            }
            if let reason = report.limits.validate(.chamber, celsius) { return .disabled(reason) }
            // Owner rule: one tap. A target that switches the chamber to heating mode
            // shows an inline note instead of Bambu's question (inlineNote).
            return .direct
        case .chamberLight:
            guard report.fdmMode else { return .disabled("The chamber light is unavailable outside 3D printing mode.") }
            // Owner rule: one tap; turning it off during a print shows an inline note.
            return .direct
        case .fan(let id, let step):
            guard report.fdmMode else { return .disabled("Air management is unavailable outside 3D printing mode.") }
            guard (0...10).contains(step), let fan = report.fans.first(where: { $0.id == id }) else {
                return .disabled("This fan is not reported.")
            }
            switch fan.status {
            case .off: return .disabled("This fan is off in the current mode.")
            case .automatic: return .disabled("The printer controls this fan in the current mode.")
            // Owner rule: one tap; a change during a print shows an inline note.
            // The slider suppresses unchanged targets. A report can still show the value
            // the owner is returning to while an earlier request is pending.
            case .adjustable: return .direct
            }
        case .airDuctMode(let mode):
            guard report.fdmMode, let duct = report.airDuct, duct.modes.contains(where: { $0.id == mode }) else {
                return .disabled("This mode is not reported.")
            }
            let selected: Int
            if case .airDuctMode(let requested) = replacing { selected = requested } else { selected = duct.currentMode }
            if selected == mode { return .disabled("The printer is already in this mode.") }
            return report.isPrinting ? .notice(title: "Warning", message: modeLockedText) : .direct
        case .coolingFilter:
            guard report.fdmMode, report.coolingFilterSupported, report.airDuct?.isCooling == true else {
                return .disabled("Filtration can be set in cooling mode.")
            }
            // Owner rule: one tap; turning it on during a print shows the filter tip inline.
            return .direct
        case .jog(let axis, let millimetres):
            guard [1, 10].contains(abs(millimetres)) else { return .disabled("Moves are 1 or 10 mm.") }
            if report.motionLocked { return .disabled(movementLockedText) }
            // Bambu checks X / Y before sending and Z only after; every axis is checked first here.
            return report.isHomed(axis) ? .direct : .needsHoming
        case .home:
            return report.motionLocked ? .disabled(movementLockedText) : .confirm
        case .extrude(let id, let millimetres):
            guard abs(millimetres) == 10 else { return .disabled("The extruder moves 10 mm at a time.") }
            if report.motionLocked { return .disabled(movementLockedText) }
            guard report.currentExtruderID == id, let temperature = report.nozzles[id]?.temperature,
                  temperature >= extrudeMinimum else { return .notice(title: "Warning", message: heatFirstText) }
            return .direct
        }
    }

    static let lampOffNote = "AI monitoring needs the light. It is off until you turn the light on."
    static let fanNote = "Fan changes during a print can affect quality."
    static let chamberHeatingNote = "The chamber switches to heating mode."

    /// The note shown once under a control instead of a question (owner rule:
    /// only Stop and Home ask). Nil when the action needs no note.
    static func inlineNote(_ action: StudioPrintControlAction, _ report: StudioPrintControlReport) -> String? {
        switch action {
        case .chamberLight(let on): return !on && report.lampOffRecheck ? lampOffNote : nil
        case .fan: return report.isPrinting ? fanNote : nil
        case .coolingFilter(let on): return on && report.isPrinting ? filterTip : nil
        case .chamberTemperature(let celsius):
            guard let threshold = report.limits.chamberHeatingSwitch, celsius >= threshold,
                  report.airDuct?.isHeating != true else { return nil }
            return chamberHeatingNote
        default: return nil
        }
    }
}

// MARK: - Commands

/// One message as Bambu Studio publishes it; the store adds sequence_id.
struct StudioPrintControlMessage {
    let envelope: String
    let fields: [String: Any]
    var route: String { envelope + "." + (fields["command"] as? String ?? "") }
}

/// The exact fields Bambu Studio sends (DeviceManager.cpp, DevAxisCtrl.cpp,
/// DevFan.cpp, DevLampCtrl.cpp, DevChamberCtrl.cpp).
enum StudioPrintControlCommand {
    /// "envelope.command" routes this feature may publish (StudioMQTTCodec.appCommandRoutes).
    static let routes: Set<String> = [
        "print.pause", "print.resume", "print.stop", "print.print_speed", "print.skip_objects",
        "print.set_nozzle_temp", "print.set_bed_temp", "print.set_ctt", "system.ledctrl",
        "print.set_fan", "print.set_airduct", "print.xyz_ctrl", "print.back_to_center",
        "print.set_extrusion_length", "print.gcode_line",
    ]

    // C10-C12: param is always "".
    static func pause() -> [String: Any] { ["command": "pause", "param": ""] }
    static func resume() -> [String: Any] { ["command": "resume", "param": ""] }
    static func stop() -> [String: Any] { ["command": "stop", "param": ""] }

    /// C15: param is the level as a string.
    static func printSpeed(_ level: StudioPrintControlSpeed) -> [String: Any] {
        ["command": "print_speed", "param": String(level.rawValue)]
    }

    /// C28 command_set_nozzle_new: extruder_index 0 right, 1 left.
    static func nozzleTemperature(extruderIndex: Int, celsius: Int) -> [String: Any] {
        ["command": "set_nozzle_temp", "extruder_index": extruderIndex, "target_temp": celsius]
    }
    /// C29 (fun bit 39).
    static func bedTemperature(_ celsius: Int) -> [String: Any] { ["command": "set_bed_temp", "temp": celsius] }
    /// C30 DevChamberCtrl::CtrlSetChamberTemp.
    static func chamberTemperature(_ celsius: Int) -> [String: Any] { ["command": "set_ctt", "ctt_val": celsius] }

    /// C07 DevLamp::CtrlSetChamberLight sends this for chamber_light, then chamber_light2.
    static func chamberLight(on: Bool, node: String) -> [String: Any] {
        ["command": "ledctrl", "led_node": node, "led_mode": on ? "on" : "off", "led_on_time": 500,
         "led_off_time": 500, "loop_times": 1, "interval_time": 1000]
    }

    /// C35 DevFan::command_control_fan_new: speed in percent, steps of 10.
    static func fan(partID: Int, percent: Int) -> [String: Any] {
        ["command": "set_fan", "fan_index": partID, "speed": percent]
    }
    /// C36: submode -1 from the mode buttons, 1 / 0 from the cooling-mode Filter switch.
    static func airDuct(mode: Int, submode: Int = -1) -> [String: Any] {
        ["command": "set_airduct", "modeId": mode, "submode": submode]
    }

    /// C31 DevAxis::Ctrl_Axis (fun bit 38): Y and Z are inverted only on non-CoreXY printers.
    static func jog(_ axis: StudioPrintControlAxis, millimetres: Int, coreXY: Bool) -> [String: Any] {
        var direction = millimetres > 0 ? 1 : -1
        if !coreXY, axis != .x { direction = -direction }
        return ["command": "xyz_ctrl", "axis": axis.rawValue, "dir": direction, "mode": abs(millimetres) >= 10 ? 1 : 0]
    }
    /// C32 DevAxis::Ctrl_GoHome (fun bit 32).
    static func home() -> [String: Any] { ["command": "back_to_center"] }
    /// C33 command_extruder_control (new protocol).
    static func extrude(extruderIndex: Int, millimetres: Int) -> [String: Any] {
        ["command": "set_extrusion_length", "extruder_index": extruderIndex, "length": millimetres]
    }

    /// publish_gcode (no user_id: there is no Bambu account on a LAN-only session).
    static func gcode(_ text: String) -> [String: Any] { ["command": "gcode_line", "param": text] }
    static func bedGcode(_ celsius: Int) -> String { "M140 S\(celsius)\n" }
    static func nozzleGcode(_ celsius: Int) -> String { "M104 S\(celsius)\n" }
    static func homeGcode(printing: Bool) -> String { printing ? "G28 X\n" : "G28 \n" }
    /// DevAxis::Ctrl_Axis G-code path: X / Y at F3000, Z at F900.
    static func jogGcode(_ axis: StudioPrintControlAxis, millimetres: Int, coreXY: Bool) -> String {
        var value = Double(millimetres)
        if !coreXY, axis != .x { value = -value }
        return "M211 S \nM211 X1 Y1 Z1\nM1002 push_ref_mode\nG91 \nG1 " + axis.rawValue + String(format: "%0.1f", value)
            + " F\(axis == .z ? 900 : 3000)\nM1002 pop_ref_mode\nM211 R\n"
    }
    static func extrudeGcode(millimetres: Int) -> String { "M83 \nG0 E" + String(format: "%0.1f", Double(millimetres)) + " F900\n" }
    /// DevFan::command_control_fan: S = floor(step × 25.5); note the space before the newline.
    static func fanGcode(partID: Int, step: Int) -> String { "M106 P\(partID) S\(Int((Double(step) * 25.5).rounded(.down))) \n" }

    /// Every G-code line this panel can build, and nothing else: the store
    /// refuses a gcode_line whose text is not exactly one of these.
    static let allowedGcode: Set<String> = {
        var lines = Set<String>()
        for celsius in 0...120 { lines.insert(bedGcode(celsius)) }
        for celsius in 0...350 { lines.insert(nozzleGcode(celsius)) }
        lines.insert(homeGcode(printing: true)); lines.insert(homeGcode(printing: false))
        for axis in [StudioPrintControlAxis.x, .y, .z] {
            for millimetres in [-10, -1, 1, 10] {
                lines.insert(jogGcode(axis, millimetres: millimetres, coreXY: true))
                lines.insert(jogGcode(axis, millimetres: millimetres, coreXY: false))
            }
        }
        for millimetres in [-10, 10] { lines.insert(extrudeGcode(millimetres: millimetres)) }
        for partID in 1...10 { for step in 0...10 { lines.insert(fanGcode(partID: partID, step: step)) } }
        return lines
    }()

    /// The message(s) Bambu Studio sends for an action, choosing MQTT or its
    /// G-code fallback by the same capability bits.
    static func messages(for action: StudioPrintControlAction, _ report: StudioPrintControlReport) -> [StudioPrintControlMessage] {
        func onPrint(_ fields: [String: Any]) -> StudioPrintControlMessage { StudioPrintControlMessage(envelope: "print", fields: fields) }
        switch action {
        case .pause: return [onPrint(pause())]
        case .resume: return [onPrint(resume())]
        case .stop: return [onPrint(stop())]
        case .speed(let level): return [onPrint(printSpeed(level))]
        case .nozzleTemperature(let id, let celsius):
            // One extruder: TEMP_OF_NORMAL_TYPE uses M104; dual uses set_nozzle_temp.
            return [onPrint(report.extruderCount >= 2 ? nozzleTemperature(extruderIndex: id, celsius: celsius)
                                                     : gcode(nozzleGcode(celsius)))]
        case .bedTemperature(let celsius):
            return [onPrint(report.mqttBedTemperature ? bedTemperature(celsius) : gcode(bedGcode(celsius)))]
        case .chamberTemperature(let celsius): return [onPrint(chamberTemperature(celsius))]
        case .chamberLight(let on):
            return ["chamber_light", "chamber_light2"].map { StudioPrintControlMessage(envelope: "system", fields: chamberLight(on: on, node: $0)) }
        case .fan(let id, let step):
            return [onPrint(report.newProtocol && report.fansUseAirDuct ? fan(partID: id, percent: step * 10)
                                                                       : gcode(fanGcode(partID: id, step: step)))]
        case .airDuctMode(let mode): return [onPrint(airDuct(mode: mode))]
        case .coolingFilter(let on): return [onPrint(airDuct(mode: report.airDuct?.currentMode ?? 0, submode: on ? 1 : 0))]
        case .jog(let axis, let millimetres):
            return [onPrint(report.mqttAxis ? jog(axis, millimetres: millimetres, coreXY: report.limits.isCoreXY)
                                          : gcode(jogGcode(axis, millimetres: millimetres, coreXY: report.limits.isCoreXY)))]
        case .home:
            return [onPrint(report.mqttHoming ? home() : gcode(homeGcode(printing: report.isPrinting)))]
        case .extrude(let id, let millimetres):
            return [onPrint(report.newProtocol ? extrude(extruderIndex: id, millimetres: millimetres)
                                             : gcode(extrudeGcode(millimetres: millimetres)))]
        }
    }

    enum ChamberReply: Equatable { case refused(String), notice(String) }

    /// set_ctt reply errno (DeviceManager.cpp:3017-3036).
    static func chamberReply(_ reply: [String: Any]) -> ChamberReply? {
        let errno = (reply["errno"] as? NSNumber)?.intValue ?? (reply["errno"] as? String).flatMap { Int($0) }
        switch errno {
        case -2:
            return .refused("PLA, PETG or TPU is loaded. The chamber can't be heated, to avoid clogs.")
        case -4:
            return .notice("When you set the chamber temperature below 40 °C, the chamber temperature control will not be activated. And the target chamber temperature will automatically be set to 0 °C.")
        default:
            return nil
        }
    }
}

// MARK: - Confirmations and expectations

/// A confirmation that says what will happen.
struct StudioPrintControlPrompt: Equatable, Sendable {
    let title: String
    let message: String
    let confirm: String
    var cancel = "Cancel"
    var destructive = false
    let tag: String
}

extension StudioPrintControlAction {
    func prompt(_ report: StudioPrintControlReport) -> StudioPrintControlPrompt {
        switch self {
        case .pause:
            return .init(title: "Pause the print?", message: "The printer pauses the current print. You can resume it here or on the printer.",
                         confirm: "Pause", tag: "pause")
        case .resume:
            return .init(title: "Resume the print?", message: "The printer continues the paused print.", confirm: "Resume", tag: "resume")
        case .stop:
            // StatusPanel::on_subtask_abort.
            return .init(title: "Cancel print", message: "Are you sure you want to stop this print?", confirm: "Yes",
                         cancel: "No", destructive: true, tag: "stop")
        case .speed(let level):
            return .init(title: "Switch the print speed to \(level.title)?", message: StudioPrintControlRules.speedHint + ".",
                         confirm: "Switch", tag: "speed")
        case .nozzleTemperature(let id, let celsius):
            let name = report.nozzleName(id).lowercased()
            return Self.heat(name: name, current: report.nozzles[id]?.temperature, celsius: celsius, extra: nil, tag: "nozzle")
        case .bedTemperature(let celsius):
            return Self.heat(name: "bed", current: report.bedTemperature, celsius: celsius, extra: nil, tag: "bed")
        case .chamberTemperature(let celsius):
            var extra: String?
            if let threshold = report.limits.chamberHeatingSwitch, celsius >= threshold, report.airDuct?.isHeating != true {
                extra = "Above \(threshold) °C the fans switch to heating mode."
            }
            return Self.heat(name: "chamber", current: report.chamberTemperature, celsius: celsius, extra: extra, tag: "chamber")
        case .chamberLight(let on):
            return on
                ? .init(title: "Turn on the chamber light?", message: "", confirm: "Turn on", tag: "light")
                : .init(title: "Turn off the chamber light?", message: StudioPrintControlRules.lampOffText,
                        confirm: "Still turn it Off", cancel: "Keep it On", tag: "lightOff")
        case .fan(let id, let step):
            let name = StudioPrintControlNames.part(id)
            let title = step == 0 ? "Turn off the \(name) fan?" : "Set the \(name) fan to \(step * 10) %?"
            return report.isPrinting
                ? .init(title: title, message: StudioPrintControlRules.fanWhilePrintingText, confirm: "Change Anyway", tag: "fan")
                : .init(title: title, message: "", confirm: step == 0 ? "Turn off" : "Set", tag: "fan")
        case .airDuctMode(let mode):
            return .init(title: "Switch to \(StudioPrintControlNames.mode(mode)) mode?",
                         message: StudioPrintControlNames.modeDescription(mode), confirm: "Switch", tag: "airduct")
        case .coolingFilter(let on):
            if !on {
                return .init(title: "Turn off filtration?", message: "Cooling mode continues without filtering the chamber air.",
                             confirm: "Turn off", tag: "filter")
            }
            return report.isPrinting
                ? .init(title: "Turn on filtration?", message: StudioPrintControlRules.filterWhilePrintingText,
                        confirm: "Change Anyway", tag: "filter")
                : .init(title: "Turn on filtration?", message: StudioPrintControlRules.filterTip, confirm: "Turn on", tag: "filter")
        case .jog(let axis, let millimetres):
            let distance = abs(millimetres)
            if axis == .z {
                let up = millimetres < 0
                if report.limits.isCoreXY {
                    return .init(title: up ? "Move the bed up \(distance) mm?" : "Move the bed down \(distance) mm?",
                                 message: up ? "The bed moves towards the nozzle. Make sure nothing on the bed can hit the nozzle."
                                             : "The bed moves away from the nozzle.",
                                 confirm: "Move", tag: "jog")
                }
                return .init(title: "Move Z \(up ? "up" : "down") \(distance) mm?",
                             message: "The toolhead moves right away. Make sure its path is clear.", confirm: "Move", tag: "jog")
            }
            let signed = millimetres > 0 ? "+\(distance)" : "−\(distance)"
            return .init(title: "Move the toolhead \(signed) mm on \(axis.rawValue)?",
                         message: "The toolhead moves right away. Make sure its path is clear.", confirm: "Move", tag: "jog")
        case .home:
            // StatusPanel::on_axis_ctrl_xy event 8.
            return .init(title: "Auto homing", message: "Are you sure you want to trigger auto homing? Every axis moves to its home position.",
                         confirm: "Homing", tag: "home")
        case .extrude(let id, let millimetres):
            let name = report.nozzleName(id).lowercased()
            return millimetres > 0
                ? .init(title: "Extrude 10 mm of filament from the \(name)?",
                        message: "Filament is pushed through the hot nozzle, so molten plastic comes out of it.", confirm: "Extrude", tag: "extrude")
                : .init(title: "Retract 10 mm of filament from the \(name)?",
                        message: "Filament is pulled back up from the hot nozzle.", confirm: "Retract", tag: "retract")
        }
    }

    private static func heat(name: String, current: Double?, celsius: Int, extra: String?, tag: String) -> StudioPrintControlPrompt {
        var message = "It reports " + StudioPrintControlNames.celsius(current) + " now."
        if let extra { message += " " + extra }
        if celsius == 0 { return .init(title: "Turn off the \(name) heater?", message: message, confirm: "Turn off", tag: tag) }
        if let current, Double(celsius) < current {
            return .init(title: "Set the \(name) to \(celsius) °C?", message: message, confirm: "Set", tag: tag)
        }
        return .init(title: "Heat the \(name) to \(celsius) °C?", message: message, confirm: "Heat", tag: tag)
    }
}

/// Whether the latest report shows a requested change. The panel never says
/// the printer did something until this is true.
enum StudioPrintControlExpectation {
    /// met: nil when the printer doesn't report the result (moves, extrusion).
    static func observe(_ action: StudioPrintControlAction, _ report: StudioPrintControlReport) -> (met: Bool?, text: String) {
        func heater(_ name: String, _ current: Double?, _ target: Double?, _ celsius: Int) -> (met: Bool?, text: String) {
            let met = target.map { Int($0.rounded()) == celsius } ?? false
            return (met, name + " " + StudioPrintControlNames.celsius(current) + ", target " + StudioPrintControlNames.target(target))
        }
        let state = StudioPrintControlNames.state(report.state)
        switch action {
        case .pause: return (report.state == "PAUSE", state)
        case .resume: return (report.state == "RUNNING", state)
        case .stop: return (report.state != nil && !report.isPrinting, state)
        case .speed(let level):
            let percent = report.speedPercent.map { " (\($0) %)" } ?? ""
            return (report.speedLevel == level, "Speed " + (report.speedLevel?.title ?? "not reported") + percent)
        case .nozzleTemperature(let id, let celsius):
            return heater(report.nozzleName(id), report.nozzles[id]?.temperature, report.nozzles[id]?.target, celsius)
        case .bedTemperature(let celsius):
            return heater("Bed", report.bedTemperature, report.bedTarget, celsius)
        case .chamberTemperature(let celsius):
            return heater("Chamber", report.chamberTemperature, report.chamberTarget, celsius)
        case .chamberLight(let on):
            let text = report.chamberLightOn.map { $0 ? "on" : "off" } ?? "not reported"
            return (report.chamberLightOn == on, "Chamber light " + text)
        case .fan(let id, let step):
            let fan = report.fans.first { $0.id == id }
            return (fan?.step == step, StudioPrintControlNames.part(id) + " fan " + (fan.map { "\($0.step * 10) %" } ?? "not reported"))
        case .airDuctMode(let mode):
            let current = report.airDuct.map { StudioPrintControlNames.mode($0.currentMode) } ?? "not reported"
            return (report.airDuct?.currentMode == mode, "Air Management mode " + current)
        case .coolingFilter(let on):
            let current = report.airDuct.map { $0.filterOn ? "on" : "off" } ?? "not reported"
            return (report.airDuct?.filterOn == on, "Filtration " + current)
        case .home:
            return (report.allAxesReportedHomed, report.allAxesReportedHomed ? "All axes homed" : "Axes not reported as homed yet")
        case .jog:
            return (nil, "It doesn't report the toolhead position, so check the printer or the camera.")
        case .extrude:
            return (nil, "It doesn't report filament movement, so check the nozzle.")
        }
    }

    /// How long the card waits for the report before saying it hasn't shown the change.
    static let waitLimit: TimeInterval = 30

    /// The status line for a command the printer answered. Success is only
    /// claimed for a change the report shows now and did not show before the
    /// command (`before`); once shown (`reportedAt`), a later change made
    /// elsewhere is described neutrally rather than as a failure.
    static func status(_ action: StudioPrintControlAction, report: StudioPrintControlReport, before: StudioPrintControlReport?,
                       answeredAt: Date, reportedAt: Date?, now: Date) -> StudioPrintControlStatusLine {
        let observed = observe(action, report)
        if let before, observe(action, before).met == true {
            if case .home = action {
                return .unobservable("The axes were already reported homed before this command, so the report can't confirm this homing. Check the printer or the camera.")
            }
            return .unobservable("It already reported this before the command, so the report can't confirm it. It reports: " + observed.text + ".")
        }
        guard let met = observed.met else { return .unobservable(observed.text) }
        if met { return .reported(observed.text) }
        if let reportedAt { return .reportedEarlier(at: reportedAt, now: observed.text) }
        return now.timeIntervalSince(answeredAt) < waitLimit ? .waiting(observed.text) : .notReported(observed.text)
    }
}

/// What the card says about an answered command.
enum StudioPrintControlStatusLine: Equatable, Sendable {
    /// The report shows the change now (and didn't before the command).
    case reported(String)
    /// The report showed the change at that time; it has changed since (e.g. on the touchscreen).
    case reportedEarlier(at: Date, now: String)
    case waiting(String)
    case notReported(String)
    /// The report can't confirm it (position, filament, or already so before the command).
    case unobservable(String)
}

extension StudioPrintControlHeater {
    /// The editor's starting value: the reported target when it is on; otherwise
    /// the loaded spool's nozzle range midpoint for that extruder (220 °C when
    /// unknown), the bed 60 °C, the chamber 35 °C. Only values within the
    /// printer's limits are offered.
    func suggestedTarget(_ snapshot: StudioPrinterSnapshot) -> Int? {
        let report = StudioPrintControlReport(snapshot)
        if let target = report.reading(self).target, target > 0 { return Int(target.rounded()) }
        var candidates: [Int] = []
        switch self {
        case .nozzle(let id):
            if let slot = snapshot.loadedSlot(extruderID: id), let tray = snapshot.tray(for: slot),
               let low = tray.nozzleTempMin, let high = tray.nozzleTempMax, low > 0, high >= low {
                candidates.append((low + high) / 2)
            }
            candidates.append(220)
        case .bed: candidates.append(60)
        case .chamber: candidates.append(35)
        }
        return candidates.first { report.limits.validate(self, $0) == nil }
    }

    /// The accessibility ID of this heater's tile: controls.temp.nozzle.right / .left
    /// (.nozzle on one extruder), controls.temp.bed, controls.temp.chamber.
    func accessibilityID(extruderCount: Int) -> String {
        switch self {
        case .nozzle(let id):
            return extruderCount >= 2 ? (id == 1 ? "controls.temp.nozzle.left" : "controls.temp.nozzle.right") : "controls.temp.nozzle"
        case .bed: return "controls.temp.bed"
        case .chamber: return "controls.temp.chamber"
        }
    }
}

// MARK: - Sending and status

/// One command's progress, from the confirm button to what the printer reports.
struct StudioPrintControlOutcome: Equatable {
    enum Phase: Equatable { case sending, answered(notice: String?, at: Date), failed(String) }
    let id: UUID
    var action: StudioPrintControlAction
    var phase: Phase
    /// The report when the command was sent: a value it already showed can't confirm the command.
    var before: StudioPrintControlReport? = nil
    /// When the report first showed the change.
    var reportedAt: Date? = nil
    var stopTarget: StudioDeviceStore.StopTarget? = nil
    /// A superseded request used this target too. Matching telemetry cannot
    /// identify which request produced it, even after the local pending expires.
    var hasAmbiguousReport = false
    /// A matching current target at/after the deadline may quietly end the
    /// watch. This does not attribute the report to the ambiguous command.
    private(set) var currentTargetObservedAt: Date? = nil
    var quietResolutionAt: Date? { hasAmbiguousReport ? currentTargetObservedAt : reportedAt }

    func reportStatus(_ report: StudioPrintControlReport, now: Date) -> StudioPrintControlStatusLine? {
        guard case .answered(_, let at) = phase else { return nil }
        if hasAmbiguousReport {
            let observed = StudioPrintControlExpectation.observe(action, report)
            guard let met = observed.met else { return .unobservable(observed.text) }
            if let currentTargetObservedAt {
                return met ? .unobservable(observed.text) : .reportedEarlier(at: currentTargetObservedAt, now: observed.text)
            }
            guard now.timeIntervalSince(at) >= StudioPrintControlExpectation.waitLimit else { return .waiting(observed.text) }
            // At the deadline a matching current value is not a failure, but
            // it is still not proof that this particular request completed.
            return met ? .unobservable(observed.text) : .notReported(observed.text)
        }
        return StudioPrintControlExpectation.status(action, report: report, before: before,
            answeredAt: at, reportedAt: reportedAt, now: now)
    }

    mutating func observeReport(_ report: StudioPrintControlReport, now: Date) {
        guard case .answered(_, let at) = phase else { return }
        if hasAmbiguousReport {
            if currentTargetObservedAt == nil, now.timeIntervalSince(at) >= StudioPrintControlExpectation.waitLimit,
               StudioPrintControlExpectation.observe(action, report).met == true { currentTargetObservedAt = now }
        } else if reportedAt == nil, case .reported? = reportStatus(report, now: now) { reportedAt = now }
    }
}

/// Sends an action's command(s) once, re-checking the newest report first.
/// Never retried; the outcome (and any error) is written to `outcome`.
@MainActor enum StudioPrintControlSender {
    static func send(_ action: StudioPrintControlAction, device: StudioDeviceStore, fallback: StudioPrinterSnapshot,
                     outcome: Binding<StudioPrintControlOutcome?>, replacing: StudioPrintControlAction? = nil,
                     hasAmbiguousReport: Bool = false, expectedStop: StudioDeviceStore.StopTarget? = nil, completion: ((Bool) -> Void)? = nil) {
        let report = StudioPrintControlReport(device.snapshot ?? fallback)
        let id = UUID()
        func fail(_ text: String) {
            completion?(false)
            outcome.wrappedValue = StudioPrintControlOutcome(id: id, action: action, phase: .failed(text), hasAmbiguousReport: hasAmbiguousReport)
        }
        guard device.canSendControlCommands else { return fail(StudioLANCommandError.notConnected.localizedDescription) }
        guard device.controlCommandInFlight == nil else { return fail("Another command is still waiting for the printer. Nothing was sent.") }
        switch StudioPrintControlRules.gate(action, report, replacing: replacing) {
        case .confirm, .direct: break
        case .disabled(let reason): return fail(reason + " Nothing was sent.")
        case .notice(_, let message): return fail(message + " Nothing was sent.")
        case .needsHoming: return fail("Home all axes first. Nothing was sent.")
        }
        outcome.wrappedValue = StudioPrintControlOutcome(id: id, action: action, phase: .sending, before: report, hasAmbiguousReport: hasAmbiguousReport)
        Task { @MainActor in
            do {
                var reply: [String: Any] = [:]
                // The two chamber-light messages go one after the other; a failure stops the rest.
                for message in StudioPrintControlCommand.messages(for: action, report) {
                    if action == .stop {
                        guard let expectedStop else { throw StudioProblem.message("The print changed. Nothing was sent.") }
                        reply = try await device.stopConfirmedPrint(message.fields, expected: expectedStop)
                    } else {
                        reply = try await device.sendControlCommand(message.fields, envelope: message.envelope, timeout: 10)
                    }
                }
                var expected = action
                var notice: String?
                if case .chamberTemperature = action, let answer = StudioPrintControlCommand.chamberReply(reply) {
                    switch answer {
                    case .refused(let text): throw StudioFilamentCommandError.refused(text)
                    case .notice(let text): notice = text; expected = .chamberTemperature(0)
                    }
                }
                completion?(expected == action)
                guard outcome.wrappedValue?.id == id else { return }
                let now = Date()
                var answered = StudioPrintControlOutcome(id: id, action: expected, phase: .answered(notice: notice, at: now),
                    before: report, hasAmbiguousReport: hasAmbiguousReport)
                if action == .stop { answered.stopTarget = expectedStop }
                else if let latest = device.snapshot { answered.observeReport(StudioPrintControlReport(latest), now: now) }
                outcome.wrappedValue = answered
            } catch {
                completion?(false)
                guard outcome.wrappedValue?.id == id else { return }
                outcome.wrappedValue = StudioPrintControlOutcome(id: id, action: action, phase: .failed(error.localizedDescription), before: report, hasAmbiguousReport: hasAmbiguousReport)
            }
        }
    }
}

/// Exceptional command feedback. Routine sending, acknowledgement and success
/// stay silent; internal outcomes still protect busy and report tracking.
struct StudioPrintControlStatusView: View {
    @Binding var outcome: StudioPrintControlOutcome?
    let report: StudioPrintControlReport
    var preservesUnverifiedHome = false
    /// Whether the report shows the change now (records reportedAt the first time).
    private var reportedNow: Bool {
        guard let outcome else { return false }
        if case .reported? = outcome.reportStatus(report, now: Date()) {
            return true
        }
        return false
    }

    /// Routine taps are silent. Only a failed command, a printer notice, or an
    /// expected report that still has not arrived needs an inline message.
    static func requiresAttention(_ outcome: StudioPrintControlOutcome, report: StudioPrintControlReport, now: Date) -> Bool {
        switch outcome.phase {
        case .sending: return false
        case .failed: return true
        case .answered(let notice, _):
            if notice != nil { return true }
            if case .notReported? = outcome.reportStatus(report, now: now) { return true }
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let outcome {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let words = Self.attention(outcome, report: report, now: context.date)
                    // No room is taken: the words go to the thin bar at the bottom.
                    Color.clear.frame(maxWidth: .infinity).frame(height: 0)
                        .studioNotice(words.error, tone: .failure, identifier: "controls.status.error",
                                      dismissIdentifier: "controls.status.dismiss") { self.outcome = nil }
                        .studioNotice(words.notice, tone: .info, identifier: "controls.status.notice",
                                      dismissIdentifier: "controls.status.dismiss") { self.outcome = nil }
                        .studioNotice(words.notReported, tone: .failure, identifier: "controls.status.notReported",
                                      dismissIdentifier: "controls.status.dismiss") { self.outcome = nil }
                        .onChange(of: context.date, initial: true) { _, now in
                            guard var updated = self.outcome, updated.id == outcome.id else { return }
                            updated.observeReport(report, now: now)
                            if updated != self.outcome { self.outcome = updated }
                        }
                }
            }
        }
        .onChange(of: reportedNow, initial: true) { _, reported in
            if reported { outcome?.observeReport(report, now: Date()) }
        }
        // Confirmed success, or a matching current target after the bounded
        // ambiguous watch, retires silently. Failures/notices never auto-clear.
        .task(id: outcome?.quietResolutionAt) {
            guard let current = outcome, Self.clearsItself(current) else { return }
            if preservesUnverifiedHome, current.action == .home,
               current.reportedAt == nil || current.hasAmbiguousReport { return }
            do { try await Task.sleep(for: .seconds(Self.successLingerSeconds)) } catch { return }
            if let latest = outcome, latest.id == current.id, Self.clearsItself(latest) { outcome = nil }
        }
        // A jog, extrude or already-homed Home never gets a confirming report.
        // Retire its quiet outcome too, so its once-a-second timeline stops.
        .task(id: outcome?.id) {
            guard let current = outcome, case .answered(.none, _) = current.phase else { return }
            if preservesUnverifiedHome, current.action == .home { return }
            do { try await Task.sleep(for: .seconds(Self.successLingerSeconds)) } catch { return }
            guard let latest = outcome, latest.id == current.id, case .answered(.none, _) = latest.phase,
                  case .unobservable(_)? = latest.reportStatus(report, now: Date()) else { return }
            outcome = nil
        }
    }

    static let successLingerSeconds: Double = 4

    static func clearsItself(_ outcome: StudioPrintControlOutcome) -> Bool {
        guard outcome.quietResolutionAt != nil, case .answered(let notice, _) = outcome.phase else { return false }
        return notice == nil
    }

    /// What needs saying about a sent command: a failure, the printer's own notice, or a change
    /// the printer never reported. Routine taps give three nils.
    static func attention(_ outcome: StudioPrintControlOutcome, report: StudioPrintControlReport,
                          now: Date) -> (error: String?, notice: String?, notReported: String?) {
        switch outcome.phase {
        case .sending: return (nil, nil, nil)
        case .failed(let text): return (text, nil, nil)
        case .answered(let notice, _):
            var missing: String?
            if case .notReported(let text)? = outcome.reportStatus(report, now: now) {
                missing = "The printer hasn't reported this change. It reports: " + text + "."
            }
            return (nil, notice, missing)
        }
    }
}

// MARK: - Controls presentation

/// Shared by the Device card and standalone controls, without changing either transport.
enum StudioDeviceControlsTab: String, CaseIterable, Identifiable {
    case temperature, motion, fans
    var id: String { rawValue }
    var title: String {
        switch self {
        case .temperature: return "Temperature"
        case .motion: return "Motion"
        case .fans: return "Fans & speed"
        }
    }
}

struct StudioDeviceControlsTabPicker: View {
    @Binding var selection: StudioDeviceControlsTab
    /// Device keeps temperatures always in view, so its picker has Motion and Fans only.
    var tabs: [StudioDeviceControlsTab] = StudioDeviceControlsTab.allCases
    var body: some View {
        StudioSegmented("Controls", selection: $selection,
                        options: tabs.map { ($0, $0.title) },
                        identifierPrefix: "controls.tab")
    }
}

enum StudioPrintControlPresentation {
    /// At or above this, a heater with no target is reported as still hot.
    static let hotWithoutTarget: Double = 50
    static func temperatureStatus(current: Double?, target: Double?, isCurrent: Bool = true) -> String {
        guard let target else { return "Target not reported" }
        guard target > 0 else {
            // A heater that is off can still be dangerously hot; don't just say "Off".
            if isCurrent, let current, current >= hotWithoutTarget { return "Off · still hot, cooling" }
            return "Off"
        }
        let degrees = StudioDevicePresentation.number(target) + "°"
        guard isCurrent, let current else { return "Target " + degrees }
        if current < target - 3 { return "→ " + degrees + " · heating" }
        if current > target + 3 { return "→ " + degrees + " · cooling" }
        return "Target " + degrees
    }

    static func isHeating(current: Double?, target: Double?, isCurrent: Bool = true) -> Bool {
        guard isCurrent, let current, let target, target > 0 else { return false }
        return current < target - 3
    }

    /// Unknown report means no selection; it never implies Standard.
    static func speedSelected(_ level: StudioPrintControlSpeed, reported: StudioPrintControlSpeed?) -> Bool {
        reported == level
    }
}

/// Local requests are separate from decoded telemetry. A scalar report must
/// actually change before it can confirm a request; unrelated reports cannot
/// confirm a reversal whose target still equals the old reported value.
/// Retain unresolved target history: in A→B→A, a matching A may belong to
/// the first request. A new, unique target can still confirm normally.
struct StudioPrintControlPendingValues: Equatable {
    enum Key: Hashable { case lamp, filter, speed, airMode, heater(StudioPrintControlHeater) }
    struct Request: Equatable {
        let key: Key
        let value: Int
        let action: StudioPrintControlAction
        let supersededValues: Set<Int>
        let token = UUID()
        var hasAmbiguousReport: Bool { supersededValues.contains(value) }
    }
    private(set) var requests: [Key: Request] = [:]
    static let timeoutSeconds: Double = 30

    static func target(_ action: StudioPrintControlAction) -> (Key, Int)? {
        switch action {
        case .chamberLight(let on): return (.lamp, on ? 1 : 0)
        case .coolingFilter(let on): return (.filter, on ? 1 : 0)
        case .speed(let level): return (.speed, level.rawValue)
        case .airDuctMode(let mode): return (.airMode, mode)
        case .nozzleTemperature(let id, let target): return (.heater(.nozzle(id)), target)
        case .bedTemperature(let target): return (.heater(.bed), target)
        case .chamberTemperature(let target): return (.heater(.chamber), target)
        default: return nil
        }
    }

    static func reported(_ report: StudioPrintControlReport) -> [Key: Int] {
        var values: [Key: Int] = [:]
        values[.lamp] = report.chamberLightOn.map { $0 ? 1 : 0 }
        values[.filter] = report.airDuct.map { $0.filterOn ? 1 : 0 }
        values[.speed] = report.speedLevel?.rawValue
        values[.airMode] = report.airDuct?.currentMode
        for heater in report.heaters { values[.heater(heater)] = report.reading(heater).target.flatMap(Int.init(exactly:)) }
        return values
    }

    func displayed(_ key: Key, reported: Int?) -> Int? { requests[key]?.value ?? reported }
    func replacing(_ action: StudioPrintControlAction) -> StudioPrintControlAction? {
        Self.target(action).flatMap { requests[$0.0]?.action }
    }
    mutating func request(_ action: StudioPrintControlAction, reported: [Key: Int]) -> Request? {
        guard let (key, value) = Self.target(action), value != displayed(key, reported: reported[key]) else { return nil }
        let superseded = requests[key].map { $0.supersededValues.union([$0.value]) } ?? []
        let request = Request(key: key, value: value, action: action, supersededValues: superseded)
        requests[key] = request
        return request
    }
    mutating func observe(from previous: [Key: Int], to current: [Key: Int]) {
        for (key, request) in requests where !request.hasAmbiguousReport && previous[key] != current[key] && current[key] == request.value {
            requests.removeValue(forKey: key)
        }
    }
    mutating func expire(_ request: Request) {
        if requests[request.key]?.token == request.token { requests.removeValue(forKey: request.key) }
    }
    mutating func reset() { requests = [:] }
}

/// A drag is only a draft. Consuming it on release can yield at most one command.
struct StudioPrintControlFanDraft: Equatable {
    struct Pending: Equatable {
        let step: Int
        let supersededSteps: Set<Int>
        let token = UUID()
        var hasAmbiguousReport: Bool { supersededSteps.contains(step) }
        var timeoutSeconds: Double { hasAmbiguousReport ? StudioPrintControlPendingValues.timeoutSeconds : 5 }
    }
    private var lastReported: Int?
    private(set) var step: Double?
    private(set) var pending: Pending?
    func displayed(reported: Int) -> Double { step ?? Double(pending?.step ?? reported) }
    mutating func update(_ value: Double) { step = min(10, max(0, value)) }
    // Cancelling a drag (including while a command sends) must retain its earlier request.
    mutating func cancel() { step = nil }
    mutating func reset() { step = nil; pending = nil; lastReported = nil }
    mutating func observe(reported: Int) {
        defer { lastReported = reported }
        guard lastReported != reported else { return }
        if pending?.hasAmbiguousReport == false, pending?.step == reported { pending = nil }
    }
    mutating func expire(_ token: UUID) {
        if pending?.token == token { pending = nil }
    }
    mutating func release(reported: Int, enabled: Bool) -> Int? {
        lastReported = reported
        defer { step = nil }
        guard enabled, let step else { return nil }
        let value = Int(step.rounded())
        guard value != (pending?.step ?? reported) else { return nil }
        let superseded = pending.map { $0.supersededSteps.union([$0.step]) } ?? []
        pending = Pending(step: value, supersededSteps: superseded)
        return value
    }
}

private struct StudioPrintControlFanSlider: View {
    let fan: StudioPrintControlReport.Fan
    let reason: String?
    /// The stage's look: name, a hairline slider and the value on one line.
    var stage = false
    let send: (Int, Bool, @escaping (Bool) -> Void) -> Void
    @State private var draft = StudioPrintControlFanDraft()

    private var percent: String {
        "\(Int(draft.displayed(reported: fan.step).rounded()) * 10)%" + (draft.pending != nil && draft.step == nil ? " · Pending" : "")
    }

    private var control: some View {
        StudioPrintControlFanSliderControl(
            value: Binding(get: { draft.displayed(reported: fan.step) }, set: { draft.update($0) }),
            label: fan.name + " fan", identifier: "controls.fan.\(fan.id).slider", reason: reason,
            pending: draft.pending != nil && draft.step == nil, hairline: stage,
            release: {
                if let value = draft.release(reported: fan.step, enabled: reason == nil), let request = draft.pending {
                    send(value, request.hasAmbiguousReport) { accepted in if !accepted { draft.expire(request.token) } }
                }
            }, cancel: { draft.cancel() })
        .frame(minHeight: StudioSize.minimumTarget)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: stage ? 0 : StudioSpace.x4) {
            if stage {
                // The number alone: a request on its way is the dimmed number, spoken as pending.
                let off = draft.displayed(reported: fan.step) < 0.5
                let waiting = draft.pending != nil && draft.step == nil
                StudioStageFanRow(name: fan.name + " fan",
                                  value: off && !waiting ? "Off" : "\(Int(draft.displayed(reported: fan.step).rounded()) * 10)%",
                                  spokenValue: off && !waiting ? "Off" : percent, dim: off || waiting,
                                  valueIdentifier: "controls.fan.\(fan.id).speed") { control }
            } else {
                HStack {
                    Label(fan.name + " fan", systemImage: "fan").studioFont(.rowLabel)
                    Spacer(minLength: StudioSpace.x8)
                    Text(percent)
                        .studioFont(.bodyStrong, monospacedDigits: true)
                        .foregroundStyle(StudioColor.textValue)
                        .accessibilityIdentifier("controls.fan.\(fan.id).speed")
                }
                control
            }
            // The stage says why in the slider's hint; a line here would move the rows below.
            if let reason, !stage {
                Text(reason).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: reason) { _, value in if value != nil { draft.cancel() } }
        .onChange(of: fan.step) { _, value in draft.observe(reported: value) }
        .task(id: draft.pending?.token) {
            guard let request = draft.pending else { return }
            do { try await Task.sleep(for: .seconds(request.timeoutSeconds)) } catch { return }
            guard !Task.isCancelled else { return }
            draft.expire(request.token)
        }
        .onDisappear { draft.reset() }
    }
}

/// The small grey name at the top of a board tile.
struct StudioBoardCaption: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(StudioColor.textSecondary)
            .lineLimit(1).frame(height: 20).accessibilityAddTraits(.isHeader)
    }
}

/// One fan on the stage: name, lane, value. Every fan row is this row, adjustable or not, so the
/// rows share one height, one type size and one right edge, and none of them can shrink its text.
struct StudioStageFanRow<Lane: View>: View {
    static var nameWidth: CGFloat { 96 }
    static var valueWidth: CGFloat { 44 }
    let name: String
    let value: String
    var spokenValue: String? = nil
    let dim: Bool
    let valueIdentifier: String
    @ViewBuilder let lane: Lane

    var body: some View {
        HStack(spacing: StudioSpace.x16) {
            Text(name).font(.system(size: 14)).foregroundStyle(StudioColor.textPrimary)
                .lineLimit(1).frame(width: Self.nameWidth, alignment: .leading)
            lane.frame(maxWidth: .infinity)
            Text(value).font(.system(size: 14, weight: .medium)).monospacedDigit()
                .foregroundStyle(dim ? StudioColor.textTertiary : StudioColor.textPrimary)
                .lineLimit(1).frame(width: Self.valueWidth, alignment: .trailing)
                .contentTransition(.numericText())
                .animation(.easeOut(duration: 0.25), value: value)
                .accessibilityLabel(spokenValue ?? value)
                .accessibilityIdentifier(valueIdentifier)
        }
        .frame(height: StudioSize.minimumTarget)
    }
}

/// SwiftUI's Slider keeps a 31-point native accessibility frame inside a
/// taller wrapper. Size the native control itself to the 44-point target.
private struct StudioPrintControlFanSliderControl: UIViewRepresentable {
    @Binding var value: Double
    let label: String
    let identifier: String
    let reason: String?
    let pending: Bool
    /// A two-point track and a small knob, for the stage's quiet rows.
    var hairline = false
    let release: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    private static func track(_ color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 5, height: 2)).image { _ in
            color.setFill()
            UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: 5, height: 2), cornerRadius: 1).fill()
        }.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 2, bottom: 0, right: 2))
    }
    private static func knob() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 22, height: 22)).image { context in
            let circle = CGRect(x: 4, y: 4, width: 14, height: 14)
            context.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 2.5, color: UIColor.black.withAlphaComponent(0.22).cgColor)
            UIColor.white.setFill()
            UIBezierPath(ovalIn: circle).fill()
            context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
            UIColor.black.withAlphaComponent(0.14).setStroke()
            UIBezierPath(ovalIn: circle.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
    }

    func makeUIView(context: Context) -> StudioPrintControlNativeFanSlider {
        let slider = StudioPrintControlNativeFanSlider(frame: .zero)
        slider.minimumValue = 0; slider.maximumValue = 10; slider.isContinuous = true
        slider.isAccessibilityElement = true
        slider.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.released(_:)), for: [.touchUpInside, .touchUpOutside])
        slider.addTarget(context.coordinator, action: #selector(Coordinator.cancelled(_:)), for: .touchCancel)
        slider.adjust = { [weak coordinator = context.coordinator] slider, delta in
            coordinator?.adjust(slider, by: delta)
        }
        return slider
    }

    func updateUIView(_ slider: StudioPrintControlNativeFanSlider, context: Context) {
        context.coordinator.parent = self
        slider.isEnabled = reason == nil
        slider.value = Float(value)
        slider.tintColor = UIColor(StudioColor.accent)
        if hairline {
            let traits = slider.traitCollection
            slider.setMinimumTrackImage(Self.track(UIColor(StudioColor.textPrimary).resolvedColor(with: traits)), for: .normal)
            slider.setMaximumTrackImage(Self.track(UIColor(StudioColor.control).resolvedColor(with: traits)), for: .normal)
            if slider.thumbImage(for: .normal) == nil {
                let knob = Self.knob()
                slider.setThumbImage(knob, for: .normal); slider.setThumbImage(knob, for: .highlighted)
            }
        }
        slider.accessibilityLabel = label
        slider.accessibilityIdentifier = identifier
        slider.accessibilityValue = "\(Int(value.rounded()) * 10) percent" + (pending ? ", pending" : "")
        slider.accessibilityHint = reason
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: StudioPrintControlNativeFanSlider, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 180, height: StudioSize.minimumTarget)
    }

    @MainActor final class Coordinator: NSObject {
        var parent: StudioPrintControlFanSliderControl
        init(_ parent: StudioPrintControlFanSliderControl) { self.parent = parent }

        @objc func changed(_ slider: UISlider) {
            let step = slider.value.rounded()
            slider.value = step
            slider.accessibilityValue = "\(Int(step) * 10) percent"
            parent.value = Double(step)
        }
        @objc func released(_ slider: UISlider) {
            guard parent.reason == nil else { parent.cancel(); return }
            changed(slider)
            parent.release()
        }
        @objc func cancelled(_ slider: UISlider) { parent.cancel() }

        func adjust(_ slider: UISlider, by delta: Int) {
            guard slider.isEnabled, parent.reason == nil else { return }
            slider.value = min(slider.maximumValue, max(slider.minimumValue, slider.value + Float(delta)))
            changed(slider)
            // A completed accessibility adjustment is one discrete release.
            parent.release()
        }
    }
}

private final class StudioPrintControlNativeFanSlider: UISlider {
    var adjust: ((StudioPrintControlNativeFanSlider, Int) -> Void)?
    override var intrinsicContentSize: CGSize {
        CGSize(width: super.intrinsicContentSize.width, height: StudioSize.minimumTarget)
    }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        isEnabled && bounds.contains(point)
    }
    override func accessibilityIncrement() { adjust?(self, 1) }
    override func accessibilityDecrement() { adjust?(self, -1) }
}

/// A compact reading stays visible while its target is drafted below the grid.
private struct StudioPhoneControlTile<Icon: View>: View {
    let title: String
    var compactTitle: String? = nil
    let reading: String
    let detail: String?
    let identifier: String
    let spoken: String
    let hint: String
    let blocked: String?
    let selected: Bool
    let select: (() -> Void)?
    let icon: Icon

    private var face: some View {
        let compact = compactTitle != nil
        return VStack(spacing: compact ? 2 : 3) {
            icon.frame(minHeight: 25).accessibilityHidden(true)
            Text(compactTitle ?? title)
                .studioPhoneFont(compact ? 12 : 14, relativeTo: .subheadline, weight: .semibold)
                .lineLimit(compact ? 1 : nil).minimumScaleFactor(compact ? 0.85 : 1)
            Text(reading).studioPhoneFont(compact ? 17 : 20, relativeTo: .title3, weight: .semibold)
                .monospacedDigit().foregroundStyle(StudioColor.textValue)
                .lineLimit(compact ? 1 : nil).minimumScaleFactor(compact ? 0.85 : 1)
            if let detail {
                Text(detail).studioPhoneFont(compact ? 11 : 12, relativeTo: .caption)
                    .foregroundStyle(StudioColor.textSecondary)
                    .lineLimit(compact ? 1 : nil).minimumScaleFactor(compact ? 0.85 : 1)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, StudioSpace.x4)
        .padding(.vertical, compact ? StudioSpace.x4 : StudioSpace.x8)
        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
        .contentShape(Rectangle())
    }

    var body: some View {
        Group {
            if let select {
                Button(action: select) { face }
                    .buttonStyle(.plain)
                    .studioDisabledReason(blocked)
                    .accessibilityAddTraits(selected ? .isSelected : [])
            } else {
                face.accessibilityElement(children: .ignore)
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue(spoken)
        .accessibilityHint(blocked ?? (selected ? "Uses the slider below" : hint))
        .accessibilityIdentifier(identifier)
        .foregroundStyle(StudioColor.textPrimary)
        .background(selected ? StudioColor.accentSurface : .clear,
                    in: RoundedRectangle(cornerRadius: StudioRadius.control))
    }
}

private struct StudioPhoneTargetEditor: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let title: String
    let prefix: String
    let unit: String
    let range: ClosedRange<Int>
    let step: Int
    let value: Int
    let canAdjust: Bool
    let canApply: Bool
    let select: (Int) -> Void
    let nudge: (Int) -> Void
    let apply: () -> Void

    private var target: String { value == 0 && range.lowerBound > 0 ? "Off" : "\(value)" + unit }
    private var setTitle: String { value == 0 ? "Set off" : "Set \(target)" }

    private var adjustment: some View {
        let compact = typeSize <= .xLarge
        let layout = compact
            ? AnyLayout(HStackLayout(spacing: StudioSpace.x4))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
        return layout {
            Text(title).studioPhoneFont(15, relativeTo: .subheadline, weight: .semibold)
                .lineLimit(compact ? 1 : nil).minimumScaleFactor(compact ? 0.85 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(prefix + ".title")
            HStack(spacing: StudioSpace.x4) {
                stepButton(-1)
                Text(target).studioPhoneFont(compact ? 24 : 28, relativeTo: .title2, weight: .semibold)
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                    .frame(minWidth: 76, maxWidth: compact ? 84 : .infinity)
                    .accessibilityIdentifier(prefix + ".draft")
                stepButton(1)
            }
        }
        .foregroundStyle(StudioColor.textPrimary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Divider().accessibilityHidden(true)
            adjustment

            StudioPhoneTargetScale(label: title, identifier: prefix + ".scale", unit: unit,
                                   range: range, step: step, value: value, enabled: canAdjust,
                                   select: select, nudge: nudge)
                .frame(height: StudioSize.minimumTarget)
            scaleLabels
                .padding(.top, -StudioSpace.x4)
                .allowsHitTesting(false)
            HStack {
                Button { select(0) } label: {
                    Label("Off", systemImage: "power")
                        .studioPhoneFont(14, relativeTo: .subheadline, weight: .medium)
                        .padding(.horizontal, StudioSpace.x12)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(StudioColor.control, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canAdjust || value == 0)
                .accessibilityHint("Select Off, then tap Set")
                .accessibilityIdentifier(prefix + ".off")

                Spacer(minLength: StudioSpace.x4)
                Button(action: apply) {
                    Text(setTitle).studioPhoneFont(14, relativeTo: .subheadline, weight: .semibold)
                        .foregroundStyle(canApply ? StudioColor.onAccent : StudioColor.accentText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, StudioSpace.x16).padding(.vertical, StudioSpace.x4)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(canApply ? StudioColor.accentFill : StudioColor.accentSurface, in: Capsule())
                }
                .buttonStyle(.plain).disabled(!canApply)
                .accessibilityLabel(setTitle + ", " + title)
                .accessibilityIdentifier(prefix + ".apply")
            }
            .padding(.top, StudioSpace.x4)
        }
        .padding(.horizontal, StudioSpace.x12)
        .padding(.bottom, StudioSpace.x8)
    }

    private var scaleLabels: some View {
        let span = range.upperBound - range.lowerBound
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text("\(range.lowerBound)" + unit)
                .accessibilityIdentifier(prefix + ".minimum")
                .frame(maxWidth: .infinity, alignment: .leading)
            if span > 0, span.isMultiple(of: step * 2) {
                Text("\(range.lowerBound + span / 2)" + unit)
                    .accessibilityIdentifier(prefix + ".midpoint")
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            Text("\(range.upperBound)" + unit)
                .accessibilityIdentifier(prefix + ".maximum")
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .studioPhoneFont(12, relativeTo: .caption)
        .lineLimit(1).minimumScaleFactor(0.75)
        .monospacedDigit().foregroundStyle(StudioColor.textSecondary)
        .environment(\.layoutDirection, .leftToRight)
    }

    private func stepButton(_ direction: Int) -> some View {
        let decreasing = direction < 0
        let buttonSize: CGFloat = typeSize.isAccessibilitySize ? 44 : 32
        return Button { nudge(direction) } label: {
            Image(systemName: decreasing ? "minus" : "plus")
                .font(typeSize.isAccessibilitySize ? .body.weight(.semibold) : .system(size: 13, weight: .semibold))
                .frame(width: buttonSize, height: buttonSize)
                .background(StudioColor.control, in: RoundedRectangle(cornerRadius: StudioRadius.control))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canAdjust || (decreasing ? value <= 0 : value >= range.upperBound))
        .accessibilityLabel((decreasing ? "Decrease " : "Increase ") + title)
        .accessibilityIdentifier(prefix + (decreasing ? ".decrease" : ".increase"))
    }
}

private struct StudioPhoneTargetScale: UIViewRepresentable {
    let label: String
    let identifier: String
    let unit: String
    let range: ClosedRange<Int>
    let step: Int
    let value: Int
    let enabled: Bool
    let select: (Int) -> Void
    let nudge: (Int) -> Void

    func makeUIView(context: Context) -> StudioPhoneScaleTrack {
        StudioPhoneScaleTrack(frame: .zero)
    }

    func updateUIView(_ track: StudioPhoneScaleTrack, context: Context) {
        let slider = track.slider
        let span = range.upperBound - range.lowerBound
        slider.value = span == 0 ? 0 : Float(max(0, min(span, value - range.lowerBound))) / Float(span)
        let heaterOff = value == 0 && range.lowerBound > 0
        slider.minimumTrackTintColor = UIColor(heaterOff ? StudioColor.raised : StudioColor.accentFill)
        slider.maximumTrackTintColor = UIColor(StudioColor.raised)
        slider.thumbTintColor = heaterOff ? UIColor(StudioColor.textSecondary) : nil
        slider.accessibilityIdentifier = identifier
        slider.accessibilityLabel = label + " target"
        slider.accessibilityValue = heaterOff ? "Off" : "\(value)" + unit
        slider.accessibilityHint = "Adjust from \(range.lowerBound) to \(range.upperBound)" + unit
        slider.isEnabled = enabled && range.upperBound > 0
        track.isUserInteractionEnabled = slider.isEnabled
        slider.nudge = nudge
        track.jump = { fraction in
            let offset = (fraction * CGFloat(span) / CGFloat(step)).rounded() * CGFloat(step)
            select(range.lowerBound + min(span, Int(exactly: offset) ?? span))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: StudioPhoneScaleTrack, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 180, height: StudioSize.minimumTarget)
    }
}

/// Let the entire track choose a draft and leave vertical drags to the page.
private final class StudioPhoneScaleTrack: UIView, UIGestureRecognizerDelegate {
    let slider = StudioPhoneScaleSlider(frame: .zero)
    var jump: ((CGFloat) -> Void)?
    private var scrollOrigin: CGFloat?
    private var horizontalDrag: Bool?

    private var enclosingScrollView: UIScrollView? {
        var ancestor = superview
        while let view = ancestor {
            if let scrollView = view as? UIScrollView { return scrollView }
            ancestor = view.superview
        }
        return nil
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        slider.isUserInteractionEnabled = false
        slider.isAccessibilityElement = true
        slider.semanticContentAttribute = .forceLeftToRight
        addSubview(slider)
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        swipe.delegate = self
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.require(toFail: swipe)
        addGestureRecognizer(tap)
        addGestureRecognizer(swipe)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        slider.frame = bounds
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        slider.isEnabled
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        // The track gets first refusal over horizontal paging. Vertical drags
        // that the track receives still go to the card's own scroll view.
        guard let scroll = other.view as? UIScrollView,
              other === scroll.panGestureRecognizer, isDescendant(of: scroll) else { return false }
        return scroll.contentSize.width > scroll.bounds.width + 1
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        jumpTo(gesture.location(in: slider).x)
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        defer {
            if [.ended, .cancelled, .failed].contains(gesture.state) {
                scrollOrigin = nil
                horizontalDrag = nil
            }
        }
        guard [.began, .changed, .ended].contains(gesture.state) else { return }
        let scrollView = enclosingScrollView
        if horizontalDrag == nil {
            // UIKit can report zero translation when recognition begins.
            // Wait for movement before choosing which control owns the drag.
            let distance = gesture.translation(in: self)
            guard max(abs(distance.x), abs(distance.y)) >= 5 else { return }
            let horizontal = abs(distance.x) > abs(distance.y)
            horizontalDrag = horizontal
            if !horizontal { scrollOrigin = scrollView?.contentOffset.y }
        }
        if let origin = scrollOrigin, let scrollView {
            // When the track owns the gesture, forward vertical movement to the page.
            // Measure in its fixed viewport so scrolling does not change the drag delta.
            let offset = origin - gesture.translation(in: scrollView).y
            let minimum = -scrollView.adjustedContentInset.top
            let maximum = max(minimum, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            scrollView.contentOffset.y = max(minimum, min(maximum, offset))
        } else if horizontalDrag == true {
            jumpTo(gesture.location(in: slider).x)
        }
    }

    private func jumpTo(_ x: CGFloat) {
        guard slider.isEnabled else { return }
        let track = slider.trackRect(forBounds: slider.bounds)
        let minimum = slider.thumbRect(forBounds: slider.bounds, trackRect: track, value: slider.minimumValue).midX
        let maximum = slider.thumbRect(forBounds: slider.bounds, trackRect: track, value: slider.maximumValue).midX
        guard maximum != minimum else { return }
        jump?(max(0, min(1, (x - minimum) / (maximum - minimum))))
    }
}

private final class StudioPhoneScaleSlider: UISlider {
    var nudge: ((Int) -> Void)?
    override func accessibilityIncrement() { if isEnabled { nudge?(1) } }
    override func accessibilityDecrement() { if isEnabled { nudge?(-1) } }
}

// MARK: - Panel

/// The "Control" card on the Device page (Bambu's Status panel controls),
/// shown only on this iPad's own connection. Owner rule: every control sends
/// on one tap; only Home asks once. Bambu's warnings (hotend missing, chamber
/// in cooling mode, mode locked) still replace the command. Results show
/// directly under the row that sent them, from the printer's next reports.
struct StudioPrintControlPanel: View {
    @ObservedObject var device: StudioDeviceStore
    let snapshot: StudioPrinterSnapshot
    /// Without this iPad's own connection: the reported temperatures only, nothing to tap.
    var readOnly = false
    /// Explicit presentation-only mode: retained reports never authorize a control.
    var displayOnly = false
    /// The hairline above this section (calm Device sections); off when it heads its column.
    var divider = false
    /// An enclosing Device card owns its title and picker when this is supplied.
    var tab: StudioDeviceControlsTab? = nil
    /// Temperatures as one row of short tiles (Device keeps them above the tabs).
    var compactTemperatures = false
    /// The stage layout's look (owner's pick, 10 Nov 2026): thin numerals,
    /// the heat dial, hairline sliders. The rules and the sending are the same.
    var stage = false
    /// One tile of the Device board (owner's pick, 13 Nov 2026): the stage's controls and rules,
    /// laid out for a tile that draws its own caption line.
    var board = false
    var boardTemperatureEditing: ((Bool) -> Void)? = nil
    /// The iPhone's Printer tab uses heater tiles, the movement pad and fan dials.
    var phone = false
    /// Draws the print speed menu on its own in the print area.
    var speedMenuOnly = false
    /// Which part of the fans page to draw. With nothing printing the Device
    /// screen shows the light as its own row and keeps the fans behind one line.
    enum FansPart { case all, light, air }
    var fansPart: FansPart = .all
    @State private var selectedTab: StudioDeviceControlsTab = .temperature
    @ScaledMetric(relativeTo: .title) private var temperatureValueSize: CGFloat = 30
    @ScaledMetric(relativeTo: .footnote) private var stepPickerWidth: CGFloat = 180
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Device's fixed footer shares the exact existing control outcome.
    var activityOutcome: Binding<StudioPrintControlOutcome?>? = nil
    @State private var localOutcome: StudioPrintControlOutcome?
    private var outcomeBinding: Binding<StudioPrintControlOutcome?> { activityOutcome ?? $localOutcome }
    private var outcome: StudioPrintControlOutcome? {
        get { outcomeBinding.wrappedValue }
        nonmutating set { outcomeBinding.wrappedValue = newValue }
    }
    @State private var outcomeRow: Row = .temperature
    @State private var editing: StudioPrintControlHeater?
    @State private var draft = ""
    @State private var draftSelection: TextSelection?
    @FocusState private var draftFocused: Bool
    /// The focusing tap's caret can land after the select-all; until then the
    /// whole number is taken back (as StudioNumericField does).
    @State private var keepWholeDraftUntil = Date.distantPast
    @State private var confirmingHome = false
    @State private var homeAnchor: String?
    @State private var warning: (row: Row, message: String)?
    /// StudioPrintControlRules.inlineNote for the last control sent; the next tap clears it.
    @State private var note: (row: Row, message: String)?
    @State private var jogStep = 10
    @State private var pendingValues = StudioPrintControlPendingValues()
    /// Stage look: the heater whose number has the keyboard.
    @State private var heatFocus: StudioPrintControlHeater?
    /// Return was pressed on a number the printer cannot take: keep typing.
    @State private var keepHeatOpen = false
    /// An explicit selection and draft belong to the current phone printer session.
    @State private var phoneHeater: StudioPrintControlHeater?
    @State private var phoneHeaterDraft: Int?
    @State private var fanEditing: Int?
    @State private var phoneFanDraft = StudioPrintControlFanDraft()
    @State private var phoneEditSession: UUID?

    enum Row: Equatable { case light, temperature, speed, fans, motion, extruder }

    private var busy: Bool { device.controlCommandInFlight != nil }
    private func identityReason(_ action: StudioPrintControlAction, existing: String? = nil) -> String? {
        StudioPrintControlIdentityReason.reason(action, identityBlock: device.identityChangeBlock, existing: existing)
    }
    /// The newest report at the moment of a tap.
    private var liveReport: StudioPrintControlReport { StudioPrintControlReport(device.snapshot ?? snapshot) }

    /// controls.jog.xPlus10, controls.jog.yMinus1, controls.jog.bedUp10 (Z− raises the bed), controls.jog.bedDown1.
    static func jogIdentifier(_ axis: StudioPrintControlAxis, _ millimetres: Int) -> String {
        let size = abs(millimetres)
        switch axis {
        case .z: return "controls.jog." + (millimetres < 0 ? "bedUp" : "bedDown") + "\(size)"
        case .x, .y: return "controls.jog." + axis.rawValue.lowercased() + (millimetres > 0 ? "Plus" : "Minus") + "\(size)"
        }
    }

    var body: some View {
        let report = liveReport
        Group {
            if speedMenuOnly {
                speedMenu(report)
                    .disabled(phone && (displayOnly || readOnly || !device.canSendControlCommands || busy || !report.isPrinting))
                    .studioErased()
            } else if displayOnly, let tab, tab != .temperature {
                content(tab, StudioPrintControlReport(snapshot))
                    .disabled(true)
                    .opacity(0.65)
                    .accessibilityHint("Waiting for the printer's latest report.")
            } else if device.canSendControlCommands && !readOnly {
                if let tab {
                    content(tab, report)
                } else {
                    StudioDeviceSection(divider: divider, header: { StudioDeviceSectionTitle("Controls") }) {
                        VStack(alignment: .leading, spacing: StudioSpace.x16) {
                            StudioDeviceControlsTabPicker(selection: $selectedTab)
                            content(selectedTab, report)
                        }
                    }
                    .accessibilityIdentifier("controls.card")
                }
            } else if readOnly, tab == nil || tab == .temperature {
                if tab != nil {
                    let readings = VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        content(.temperature, report)
                    }
                    if phone {
                        readings.accessibilityElement(children: .contain)
                            .accessibilityIdentifier("controls.temperatures.readOnly")
                    } else {
                        readings.accessibilityIdentifier("controls.temperatures.readOnly")
                    }
                } else {
                    StudioDeviceSection(divider: divider, header: {
                        StudioDeviceSectionTitle("Temperatures")
                    }) { temperatures(report) }
                    .accessibilityIdentifier("controls.temperatures.readOnly")
                }
            }
        }
        // A question opened in one printer state must not send in another.
        .onChange(of: snapshot.state) { confirmingHome = false }
        .onChange(of: report.jobState) { confirmingHome = false }
        .onChange(of: tab) {
            confirmingHome = false
            if phone { resetPhoneEditor() }
        }
        .onChange(of: device.activitySessionID) {
            if phone { resetPhoneEditor(); pendingValues.reset() }
        }
        .onChange(of: selectedTab) { confirmingHome = false }
        .onChange(of: StudioPrintControlPendingValues.reported(report)) { previous, current in
            pendingValues.observe(from: previous, to: current)
        }
        .onChange(of: device.canSendControlCommands) { _, connected in
            if !connected {
                confirmingHome = false; editing = nil; heatFocus = nil; pendingValues.reset()
                if phone { resetPhoneEditor() }
            }
        }
        .onChange(of: device.identityChangeBlock) { _, block in
            if block != nil {
                confirmingHome = false; editing = nil
                if phone { resetPhoneEditor() }
            }
        }
        .onDisappear { confirmingHome = false; pendingValues.reset(); if phone { resetPhoneEditor() } }
        // Warnings, notes and failed commands are said in the thin bar at the bottom of the
        // window. None of this is in the layout, so no row or panel moves.
        .studioNotice(warning?.message, tone: .failure, identifier: "controls.notice.message") { warning = nil }
        .studioNotice(note?.message, tone: .info, identifier: "controls.note") { note = nil }
        .overlay(alignment: .bottom) {
            if outcomeBinding.wrappedValue != nil {
                StudioPrintControlStatusView(outcome: outcomeBinding, report: liveReport,
                                             preservesUnverifiedHome: activityOutcome != nil)
            }
        }
        // The Home question floats over the panel's lower edge: asking it moves nothing
        // (owner, 12 Nov 2026).
        .overlay(alignment: .bottom) {
            if confirmingHome {
                StudioDeviceConfirmRow("Home all axes? The toolhead and bed will move.", cancelTitle: "Cancel", confirmTitle: "Home",
                                       destructive: false, cancelID: "controls.cancel.home", confirmID: "controls.confirm.home",
                                       cancel: { confirmingHome = false },
                                       confirm: { confirmingHome = false; send(.home, row: .motion) })
                    .disabled(busy)
                    .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
                    .padding(StudioSpace.x8)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: confirmingHome)
        #if targetEnvironment(simulator)
        .overlay(alignment: .bottomLeading) { controlFixtureEvidence }
        #endif
    }

    #if targetEnvironment(simulator)
    /// Transport evidence; the explicit ControlCard hold reuses this visible probe to release telemetry.
    /// No user printer or ordinary app session exposes this probe.
    @ViewBuilder private var controlFixtureEvidence: some View {
        let environment = ProcessInfo.processInfo.environment
        // One probe per page: the always-visible temperature row has none.
        if !compactTemperatures, environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil,
           environment["STUDIO_UI_TEST_DEVICE_FIXTURE"] == "filament" {
            let commands = StudioFilamentUIFixture.shared.sent.filter { fields in
                fields["command"] as? String == "set_fan" ||
                    (fields["command"] as? String == "gcode_line" && (fields["param"] as? String)?.hasPrefix("M106 P") == true)
            }
            let heaterCount = StudioFilamentUIFixture.shared.sent.filter { fields in
                switch fields["command"] as? String {
                case "set_bed_temp", "set_nozzle_temp", "set_ctt": return true
                case "gcode_line":
                    let code = fields["param"] as? String ?? ""
                    return code.hasPrefix("M104 ") || code.hasPrefix("M140 ")
                default: return false
                }
            }.count
            let jogCount = StudioFilamentUIFixture.shared.sent.filter { fields in
                let command = fields["command"] as? String
                if command == "xyz_ctrl" || command == "back_to_center" { return true }
                guard command == "gcode_line", let code = fields["param"] as? String else { return false }
                return code.hasPrefix("G28 ") || code.contains("M1002 push_ref_mode")
            }.count
            let evidence: [String: Any] = ["transport": "synthetic", "fan_command_count": commands.count,
                "heater_target_command_count": heaterCount,
                "bed_target_command_count": StudioFilamentUIFixture.shared.sent.filter {
                    $0["command"] as? String == "set_bed_temp" ||
                        ($0["command"] as? String == "gcode_line" && ($0["param"] as? String)?.hasPrefix("M140 ") == true)
                }.count,
                "reported_bed_target": liveReport.reading(.bed).target.map { Int($0.rounded()) } ?? -1,
                "jog_command_count": jogCount,
                "last_fan_command": commands.last ?? [:],
                "reported_parts_fan_step": liveReport.fans.first(where: { $0.id == 1 })?.step ?? -1,
                "lamp_commands": StudioFilamentUIFixture.shared.sent.filter { $0["command"] as? String == "ledctrl" },
                "reported_lamp_on": liveReport.chamberLightOn as Any,
                "pending_lamp": pendingValues.requests[.lamp] != nil,
                "pending_speed": pendingValues.requests[.speed] != nil,
                "reported_speed": liveReport.speedLevel?.rawValue ?? -1,
                "speed_commands": StudioFilamentUIFixture.shared.sent.filter { $0["command"] as? String == "print_speed" }]
            let value = (try? JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let label = Text("Synthetic control evidence").font(.system(size: 8)).foregroundStyle(StudioColor.textMuted)
                // The iPhone's tiles sit right above it: there the probe is read, not seen.
                .opacity(phone ? 0.02 : 1)
            if StudioFilamentUIFixture.shared.canReleaseHeldFanReport {
                // Overlay size never participates in the card layout. The original text stays
                // at the same bottom edge; only its explicit test action gets a 44 pt target.
                Button { StudioFilamentUIFixture.shared.releaseHeldFanReport() } label: {
                    label.frame(minHeight: 44, alignment: .bottomLeading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("controls.fixture.evidence").accessibilityValue(value)
            } else {
                label.accessibilityIdentifier("controls.fixture.evidence").accessibilityValue(value)
                    .allowsHitTesting(false)
            }
        }
    }
    #endif

    /// Each look ends its type here (studioErased): spelled as one type, the three looks of the
    /// three pages nest deep enough to matter on the iPad's main-thread stack (build 124.9).
    private func content(_ tab: StudioDeviceControlsTab, _ report: StudioPrintControlReport) -> AnyView {
        switch tab {
        case .temperature:
            if phone { return phoneTemperatures(report).studioErased() }
            if board { return boardTemperatures(report).studioErased() }
            return (stage || compactTemperatures) ? stageTemperatures(report).studioErased() : temperatures(report).studioErased()
        case .motion:
            if phone { return phoneMovement(report).studioErased() }
            if board { return boardMovement(report).studioErased() }
            return stage ? stageMovement(report).studioErased() : movement(report).studioErased()
        case .fans:
            if phone { return phoneFans(report).studioErased() }
            return VStack(alignment: .leading, spacing: stage ? 0 : StudioSpace.x16) {
                if fansPart != .light, report.fdmMode && (!report.fans.isEmpty || report.airDuct != nil) { fanControls(report) }
                // The stage keeps speed beside Pause and Stop.
                if !stage { speedControls(report) }
                if fansPart != .air {
                    lampControl(report)
                    rowFooter(.light, report)
                }
            }
            .studioErased()
        }
    }

    private func lampControl(_ report: StudioPrintControlReport) -> some View {
        HStack(spacing: StudioSpace.x8) {
            if stage {
                Text("Chamber light").font(.system(size: 14)).foregroundStyle(StudioColor.textPrimary)
            } else {
                Label("Chamber light", systemImage: "lightbulb").studioFont(.rowLabel)
            }
            Spacer(minLength: StudioSpace.x8)
            let shown = pendingValues.displayed(.lamp, reported: report.chamberLightOn.map { $0 ? 1 : 0 }) == 1
            let gate = StudioPrintControlRules.gate(.chamberLight(on: !shown), report)
            StudioSwitch("Chamber light", isOn: Binding(
                get: { shown },
                set: { tap(.chamberLight(on: $0), row: .light) }),
                identifier: "controls.light.toggle",
                reason: report.chamberLightOn == nil ? "The printer hasn't reported its light." : (busy ? "Waiting for the printer." : gate.reason))
                .accessibilityHint(pendingValues.requests[.lamp] == nil ? "" : "Requested change pending")
        }
        .frame(minHeight: StudioSize.minimumTarget)
    }

    // MARK: Results and notes

    /// Nothing opens under a row any more: warnings, notes and failed commands are said in the
    /// thin bar at the bottom (see `body`), so the rows never move.
    @ViewBuilder private func rowFooter(_ row: Row, _ report: StudioPrintControlReport) -> some View { EmptyView() }

    // MARK: Temperatures

    private func temperatures(_ report: StudioPrintControlReport) -> some View {
        let heaters = report.heaters
        let columns = min(2, max(1, heaters.count))
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: StudioSpace.tileGap), count: columns),
                      spacing: StudioSpace.tileGap) {
                ForEach(heaters, id: \.self) { heater in temperatureTile(heater, report) }
            }
            // The tiles' pencils already say they open a target editor in the row.
            if !readOnly && !compactTemperatures {
                Text("Tap a tile to set a target.").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("controls.temp.caption")
            }
            if let editing { temperatureEditor(editing, report) }
            rowFooter(.temperature, report)
        }
    }

    private func temperatureTile(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> some View {
        let reading = report.reading(heater)
        let requested = readOnly ? nil : pendingValues.requests[.heater(heater)]
        let status = requested.map { "Target " + String($0.value) + "° · Pending" }
            ?? StudioPrintControlPresentation.temperatureStatus(current: reading.current, target: reading.target, isCurrent: device.statusIsFresh)
        let heating = StudioPrintControlPresentation.isHeating(current: reading.current, target: reading.target, isCurrent: device.statusIsFresh)
        let title = report.title(heater)
        return StudioTile(selected: editing == heater, height: compactTemperatures ? 104 : 128,
                          identifier: heater.accessibilityID(extruderCount: report.extruderCount),
                          action: readOnly ? nil : { open(heater) }) {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                HStack(spacing: StudioSpace.x4) {
                    Text(title).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !readOnly {
                        StudioSymbol("pencil", size: 12, color: StudioColor.textSecondary).accessibilityHidden(true)
                    }
                }
                Text(reading.current.map { StudioDevicePresentation.number($0) + "°" } ?? "–")
                    .font(.system(size: compactTemperatures ? temperatureValueSize * 0.8 : temperatureValueSize,
                                  weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundStyle(StudioColor.textPrimary)
                    .lineLimit(1).minimumScaleFactor(0.75)
                Text(status).studioFont(.caption, monospacedDigits: true)
                    .lineLimit(compactTemperatures ? 2 : nil).minimumScaleFactor(compactTemperatures ? 0.85 : 1)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(heating ? StudioColor.accentText : StudioColor.textSecondary)
            }
            .padding(.vertical, compactTemperatures ? StudioSpace.x8 : StudioSpace.x12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityLabel(title)
        .accessibilityValue((device.phase == .connected ? "Current " : "Reported ") + (reading.current.map { StudioDevicePresentation.number($0) + " degrees" } ?? "not reported")
                            + ", " + status)
        .studioDisabledReason(readOnly ? nil : identityReason(heater.action(0)))
        .accessibilityHint(readOnly ? "" : "Set this temperature")
        .help(readOnly ? "" : "Set target temperature")
        .hoverEffect(.highlight)
    }

    // MARK: Temperatures, stage look

    /// One line of thin numerals. Tap one and type its target; Return (or the
    /// keypad's Done) sends it, 0 turns the heater off. A tap elsewhere or Esc
    /// leaves it as it was (owner, 11 Nov 2026: "I want to just type the temp").
    private func stageTemperatures(_ report: StudioPrintControlReport) -> some View {
        let heaters = report.heaters
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            ViewThatFits(in: .horizontal) {
                temperatureDiagram(report)
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(heaters.enumerated()), id: \.element) { index, heater in
                        if index > 0 {
                            Rectangle().fill(StudioColor.divider).frame(width: 1).padding(.trailing, StudioSpace.x12)
                                .accessibilityHidden(true)
                        }
                        stageReading(heater, report)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if let editing { stageTypingNote(editing, report) }
            rowFooter(.temperature, report)
        }
    }

    /// Why this heater cannot be set right now, if it cannot.
    private func stageBlock(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> (text: String, notice: Bool)? {
        switch StudioPrintControlRules.gate(heater.action(0), report) {
        case .notice(_, let message): return (message, true)
        case .disabled(let reason): return (reason, false)
        default: return nil
        }
    }

    private func stageDraftError(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> String? {
        let text = draft.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        guard let value = Int(text), value >= 0 else { return "Enter a whole number of degrees." }
        return report.limits.validate(heater, value)
    }

    private static func anyHot(_ report: StudioPrintControlReport) -> Bool {
        report.heaters.contains { heater in
            let reading = report.reading(heater)
            return (reading.target ?? 0) > 0 || (reading.current ?? 0) >= StudioPrintControlPresentation.hotWithoutTarget
        }
    }

    private func stageReading(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> some View {
        let reading = report.reading(heater)
        let requested = readOnly ? nil : pendingValues.requests[.heater(heater)]
        let fresh = device.statusIsFresh
        let status = requested.map { "Target " + String($0.value) + "° · Pending" }
            ?? StudioPrintControlPresentation.temperatureStatus(current: reading.current, target: reading.target, isCurrent: fresh)
        let detail: String = {
            if let requested { return "to " + String(requested.value) + "° · pending" }
            guard let target = reading.target else { return "not reported" }
            return target > 0 ? "of " + StudioDevicePresentation.number(target) : "Off"
        }()
        let hot = fresh && ((reading.target ?? 0) > 0 || (reading.current ?? 0) >= StudioPrintControlPresentation.hotWithoutTarget)
        let title = report.title(heater)
        let typing = editing == heater && stageBlock(heater, report) == nil
        return Group {
            if typing {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).studioFont(.caption).foregroundStyle(StudioColor.textSecondary).lineLimit(1).minimumScaleFactor(0.8)
                    heatField(heater, report)
                    Text("now " + (reading.current.map { StudioDevicePresentation.number($0) + "°" } ?? "–"))
                        .studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textSecondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, StudioSpace.x4)
            } else {
                Button {
                    guard !readOnly else { return }
                    open(heater)
                    if editing == heater { heatFocus = heater }
                } label: {
                    // A cold heater steps back only beside a hot one. With everything
                    // off the four readings are the page's content, not grey filler.
                    StudioThinReading(label: title, value: reading.current.map { StudioDevicePresentation.number($0) + "°" } ?? "–",
                                      detail: detail, hot: hot, dim: !hot && (!fresh || Self.anyHot(report)))
                        .padding(.vertical, StudioSpace.x4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .accessibilityValue((device.phase == .connected ? "Current " : "Reported ") + (reading.current.map { StudioDevicePresentation.number($0) + " degrees" } ?? "not reported")
                                    + ", " + status)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(readOnly ? "" : "Type a target temperature")
                .studioDisabledReason(readOnly ? nil : identityReason(heater.action(0)))
                .accessibilityIdentifier(heater.accessibilityID(extruderCount: report.extruderCount))
            }
        }
    }

    /// The number being typed: Return (or the keypad's Done) sends it, a tap elsewhere leaves it.
    private func heatField(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> some View {
        let title = report.title(heater)
        let range = report.limits.range(heater)
        return HStack(spacing: 1) {
            StudioNumericField(text: $draft, title: title + " target", identifier: "controls.temp.field", integer: true,
                               contextIdentity: heater.accessibilityID(extruderCount: report.extruderCount), minimumHeight: 32,
                               isFocused: Binding(get: { heatFocus == heater }, set: { focused in
                                   if focused { heatFocus = heater; return }
                                   guard heatFocus == heater else { return }
                                   heatFocus = nil
                                   // Return with a value the printer cannot take keeps the field open.
                                   if keepHeatOpen { keepHeatOpen = false } else if editing == heater { editing = nil }
                               }),
                               onStep: { multiple in adjust(Int(multiple), range: range) },
                               onReturn: { _ in
                                   if stageDraftError(heater, liveReport) == nil, !draft.trimmingCharacters(in: .whitespaces).isEmpty {
                                       submit(heater)
                                   } else {
                                       keepHeatOpen = true
                                       DispatchQueue.main.async { if editing == heater { heatFocus = heater } }
                                   }
                               })
                .frame(width: 44, height: 32)
            Text("°").font(.system(size: 20, weight: .light)).foregroundStyle(StudioColor.textSecondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, StudioSpace.x8)
        .background(StudioColor.accentSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioColor.accent, lineWidth: 1.5))
    }

    // MARK: Temperatures, board look

    /// The board's Temperature tile: two by two, a thin numeral with its target beside it. Tap a
    /// number and type; the line beside the caption says how, or why not.
    private func boardTemperatures(_ report: StudioPrintControlReport) -> some View {
        let heaters = report.heaters
        let rows = stride(from: 0, to: heaters.count, by: 2).map { Array(heaters[$0..<min($0 + 2, heaters.count)]) }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: StudioSpace.x12) {
                StudioBoardCaption("Temperature")
                Spacer(minLength: StudioSpace.x8)
                if let editing {
                    stageTypingNote(editing, report).lineLimit(1)
                } else if !readOnly {
                    Text("Tap a part to set it").font(.system(size: 13)).foregroundStyle(StudioColor.textTertiary).lineLimit(1)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 20)
            ViewThatFits(in: .horizontal) {
                temperatureDiagram(report)
                boardTemperatureRows(rows, report)
            }
            .padding(.top, StudioSpace.x8)
        }
        .onChange(of: editing != nil) { _, active in
            if !active { boardTemperatureEditing?(false) }
        }
    }

    private func boardTemperatureRows(_ rows: [[StudioPrintControlHeater]], _ report: StudioPrintControlReport) -> some View {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Rectangle().fill(StudioColor.divider).frame(height: 1).accessibilityHidden(true) }
                    HStack(spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.element) { column, heater in
                            if column > 0 {
                                Rectangle().fill(StudioColor.divider).frame(width: 1).padding(.trailing, StudioSpace.x24)
                                    .accessibilityHidden(true)
                            }
                            boardReading(heater, report)
                        }
                        if row.count == 1 { Color.clear.frame(maxWidth: .infinity) }
                    }
                    .frame(maxHeight: .infinity)
                }
            }
    }

    private func temperatureDiagram(_ report: StudioPrintControlReport) -> some View {
        let left: StudioPrintControlHeater? = report.heaters.contains(.nozzle(1)) ? .nozzle(1) : nil
        let right: StudioPrintControlHeater? = report.heaters.contains(.nozzle(0)) ? .nozzle(0) : nil
        let chamber: StudioPrintControlHeater? = report.heaters.contains(.chamber) ? .chamber : nil
        let single = report.extruderCount < 2
        return HStack(spacing: StudioSpace.x8) {
            VStack(spacing: StudioSpace.x8) {
                temperatureDiagramSlot(single ? right : left, report)
                temperatureDiagramSlot(.bed, report)
            }
            StudioPrinterTemperatureOutline(leftNozzle: left != nil, rightNozzle: right != nil,
                                           singleNozzle: single, hasChamber: chamber != nil,
                                           canEdit: !readOnly) { heater in
                open(heater)
                if editing == heater { heatFocus = heater }
            }
                .frame(minWidth: 82, idealWidth: 124, maxWidth: 160).frame(height: 124)
            VStack(spacing: StudioSpace.x8) {
                temperatureDiagramSlot(single ? nil : right, report)
                temperatureDiagramSlot(chamber, report)
            }
        }
        .frame(minWidth: 276, maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("controls.temperature.diagram")
    }

    @ViewBuilder private func temperatureDiagramSlot(_ heater: StudioPrintControlHeater?, _ report: StudioPrintControlReport) -> some View {
        if let heater {
            temperatureDiagramReading(heater, report)
        } else {
            Color.clear.frame(minWidth: 86, maxWidth: 140).frame(height: 57).accessibilityHidden(true)
        }
    }

    private func temperatureDiagramReading(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> some View {
        let reading = report.reading(heater)
        let fresh = device.statusIsFresh
        let title = report.title(heater)
        let current = reading.current.map { StudioDevicePresentation.number($0) + "°" } ?? "–"
        let status = (readOnly ? nil : pendingValues.requests[.heater(heater)]).map { "Target " + String($0.value) + "° · Pending" }
            ?? StudioPrintControlPresentation.temperatureStatus(current: reading.current, target: reading.target, isCurrent: fresh)
        let hot = StudioPrintControlPresentation.isHeating(current: reading.current, target: reading.target, isCurrent: fresh)
        return Group {
            if editing == heater && stageBlock(heater, report) == nil {
                heatField(heater, report)
            } else {
                Button {
                    open(heater)
                    if editing == heater { heatFocus = heater }
                } label: {
                    VStack(spacing: 2) {
                        Text(title).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                        Text(current).font(.system(size: 21, weight: .semibold, design: .rounded))
                            .monospacedDigit().foregroundStyle(hot ? StudioColor.accentText : StudioColor.textPrimary)
                        Text(status).font(.system(size: 9, weight: .medium)).foregroundStyle(StudioColor.textTertiary)
                    }
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity, minHeight: 57)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue("\(current), \(status)")
                .accessibilityHint(readOnly ? "" : "Type a target temperature")
                .studioDisabledReason(readOnly ? "Temperature is read-only." : identityReason(heater.action(0)))
                .accessibilityIdentifier(heater.accessibilityID(extruderCount: report.extruderCount))
            }
        }
        .frame(minWidth: 86, idealWidth: 100, maxWidth: 140).frame(height: 57)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field))
    }

    private func boardReading(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> some View {
        let reading = report.reading(heater)
        let requested = readOnly ? nil : pendingValues.requests[.heater(heater)]
        let fresh = device.statusIsFresh
        let status = requested.map { "Target " + String($0.value) + "° · Pending" }
            ?? StudioPrintControlPresentation.temperatureStatus(current: reading.current, target: reading.target, isCurrent: fresh)
        // Beside the number: what it is heading for. Nothing when the printer names no target.
        let goal: String = {
            if let requested { return "to " + String(requested.value) }
            guard let target = reading.target else { return "" }
            return target > 0 ? "of " + StudioDevicePresentation.number(target) : "Off"
        }()
        let hot = fresh && ((reading.target ?? 0) > 0 || (reading.current ?? 0) >= StudioPrintControlPresentation.hotWithoutTarget)
        let title = report.title(heater)
        let typing = editing == heater && stageBlock(heater, report) == nil
        return VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 13.5)).foregroundStyle(StudioColor.textSecondary).lineLimit(1)
                .accessibilityHidden(true)
            if typing {
                HStack(alignment: .center, spacing: StudioSpace.x12) {
                    heatField(heater, report)
                    Text("now " + (reading.current.map { StudioDevicePresentation.number($0) + "°" } ?? "–"))
                        .font(.system(size: 14)).monospacedDigit().foregroundStyle(StudioColor.textSecondary).lineLimit(1)
                }
                .frame(height: 50, alignment: .leading)
            } else {
                Button {
                    guard !readOnly else { return }
                    open(heater)
                    if editing == heater { heatFocus = heater }
                } label: {
                    HStack(alignment: .lastTextBaseline, spacing: 5) {
                        Text(reading.current.map { StudioDevicePresentation.number($0) + "°" } ?? "–")
                            .font(.system(size: 44, weight: .thin)).monospacedDigit().lineLimit(1)
                            .foregroundStyle(fresh ? StudioColor.textPrimary : StudioColor.textTertiary)
                            // A new reading rolls in; the number does not blink from one value to the next.
                            .contentTransition(.numericText())
                            .animation(.easeOut(duration: 0.3), value: reading.current)
                        if hot {
                            Circle().fill(StudioColor.warning).frame(width: 7, height: 7).alignmentGuide(.lastTextBaseline) { $0[.bottom] + 24 }
                        }
                        Text(goal).font(.system(size: 14.5)).monospacedDigit().foregroundStyle(StudioColor.textTertiary).lineLimit(1)
                            .padding(.leading, 3)
                    }
                    .frame(height: 50, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .accessibilityValue((device.phase == .connected ? "Current " : "Reported ") + (reading.current.map { StudioDevicePresentation.number($0) + " degrees" } ?? "not reported")
                                    + ", " + status)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(readOnly ? "" : "Type a target temperature")
                .studioDisabledReason(readOnly ? nil : identityReason(heater.action(0)))
                .accessibilityIdentifier(heater.accessibilityID(extruderCount: report.extruderCount))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Under the line while one heater is being typed: why it cannot be set,
    /// what is wrong with the number, or how to send it.
    @ViewBuilder private func stageTypingNote(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> some View {
        let range = report.limits.range(heater)
        if let blocked = stageBlock(heater, report) {
            HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x12) {
                Text(blocked.text).studioFont(.footnote)
                    .foregroundStyle(blocked.notice ? StudioColor.dangerText : StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(blocked.notice ? "controls.notice.message" : "controls.temp.unavailable")
                Spacer(minLength: 0)
                Button("Close") { editing = nil }
                    .buttonStyle(.plain).font(.system(size: 14, weight: .medium)).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("controls.temp.close")
            }
        } else if let error = stageDraftError(heater, report) {
            Text(error).studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("controls.temp.error")
        } else {
            Text("Return sets it · 0 turns it off · up to " + String(range.upperBound) + "°")
                .studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textTertiary)
                .accessibilityIdentifier("controls.temp.hint")
        }
    }

    // MARK: Speed, stage look

    /// "Speed Standard ⌄" beside Pause and Stop. The same rule as the page's
    /// four buttons: a level is sent on its tap, and only while printing.
    private func speedMenu(_ report: StudioPrintControlReport) -> some View {
        let shown = pendingValues.displayed(.speed, reported: report.speedLevel?.rawValue).flatMap(StudioPrintControlSpeed.init(rawValue:))
        return Menu {
            ForEach(StudioPrintControlSpeed.allCases) { level in
                let reason = busy ? "Waiting for the printer." : (shown == level ? nil
                    : identityReason(.speed(level), existing: StudioPrintControlRules.gate(.speed(level), report, replacing: pendingValues.replacing(.speed(level))).reason))
                Button { if shown != level { tap(.speed(level), row: .speed) } } label: {
                    if shown == level { Label(level.title, systemImage: "checkmark") } else { Text(level.title) }
                }
                .disabled(reason != nil)
            }
        } label: {
            if board {
                // A capsule on the buttons' line, the same height as Pause and Stop.
                HStack(spacing: StudioSpace.x8) {
                    StudioSymbol("gauge.with.needle", size: 16, color: StudioColor.textPrimary)
                    Text(shown?.title ?? "Speed").font(.system(size: 16, weight: .medium)).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                    StudioSymbol("chevron.down", size: 11, color: StudioColor.textTertiary)
                }
                .padding(.horizontal, StudioSpace.x16).frame(height: 52)
                .background(StudioColor.control, in: Capsule()).contentShape(Capsule())
            } else if phone {
                HStack(spacing: StudioSpace.x4) {
                    StudioSymbol("gauge.with.needle", size: 17, color: StudioColor.textSecondary)
                        .accessibilityHidden(true)
                    if dynamicTypeSize.isAccessibilitySize {
                        Text("Print speed").foregroundStyle(StudioColor.textPrimary)
                        Spacer(minLength: StudioSpace.x4)
                        Text(shown?.title ?? "—").fontWeight(.medium)
                    } else {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Speed").fontWeight(.medium)
                            if let shown {
                                Text(shown.title).font(.caption2).foregroundStyle(StudioColor.textSecondary)
                            }
                        }
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    }
                    StudioSymbol("chevron.down", size: 11, color: StudioColor.textTertiary)
                        .accessibilityHidden(true)
                }
                .studioPhoneFont(14, relativeTo: .body)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? StudioSpace.x12 : StudioSpace.x4)
                .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? StudioSpace.x8 : 0)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(StudioColor.control, in: Capsule())
                .contentShape(Capsule())
            } else {
                HStack(spacing: StudioSpace.x8) {
                    Text("Speed").foregroundStyle(StudioColor.textSecondary)
                    Text(shown?.title ?? "–").fontWeight(.medium).foregroundStyle(StudioColor.textPrimary)
                    StudioSymbol("chevron.down", size: 11, color: StudioColor.textTertiary)
                }
                .font(.system(size: 14))
                .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
            }
        }
        .accessibilityLabel(phone ? "Print speed" : "Speed")
        .accessibilityValue(shown?.title ?? "Not reported")
        .accessibilityIdentifier("controls.speed.menu")
    }

    private func open(_ heater: StudioPrintControlHeater) {
        guard identityReason(heater.action(0)) == nil else { return }
        if editing == heater { editing = nil; return }
        if editing == nil { boardTemperatureEditing?(true) }
        editing = heater
        draftSelection = nil
        draft = (pendingValues.requests[.heater(heater)]?.value ?? heater.suggestedTarget(device.snapshot ?? snapshot)).map(String.init) ?? ""
    }

    /// The inline editor that replaced the half-screen sheet: − value + and Set.
    private func temperatureEditor(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> some View {
        let title = report.title(heater)
        let range = report.limits.range(heater)
        let value = Int(draft.trimmingCharacters(in: .whitespaces))
        let error: String? = draft.trimmingCharacters(in: .whitespaces).isEmpty ? nil
            : (value.map { $0 < 0 ? "Enter a whole number of degrees." : report.limits.validate(heater, $0) } ?? "Enter a whole number of degrees.")
        let reading = report.reading(heater)
        let rangeText = range.lowerBound > 0 ? "0 (off) or \(range.lowerBound)–\(range.upperBound) °C"
                                             : "\(range.lowerBound)–\(range.upperBound) °C (0 turns it off)"
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            switch StudioPrintControlRules.gate(heater.action(0), report) {
            case .notice(_, let message):
                HStack(alignment: .top) {
                    Text(message).studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("controls.notice.message")
                    Spacer(minLength: StudioSpace.x8)
                    closeEditorButton
                }
            case .disabled(let reason):
                HStack(alignment: .top) {
                    Text(reason).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("controls.temp.unavailable")
                    Spacer(minLength: StudioSpace.x8)
                    closeEditorButton
                }
            default:
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: StudioSpace.x12) { editorControls(heater, title: title, value: value, error: error, range: range) }
                    VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        editorControls(heater, title: title, value: value, error: error, range: range)
                    }
                }
                Text("Now " + StudioPrintControlNames.celsius(reading.current) + " · target " + StudioPrintControlNames.target(reading.target)
                     + " · " + rangeText)
                    .studioFont(.caption).foregroundStyle(StudioColor.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("controls.temp.reported")
                if let error {
                    Text(error).studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("controls.temp.error")
                }
            }
        }
        .padding(StudioSpace.x12)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("controls.temp.editor")
    }

    @ViewBuilder private func editorControls(_ heater: StudioPrintControlHeater, title: String, value: Int?,
                                             error: String?, range: ClosedRange<Int>) -> some View {
        Text(title + " target").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        StudioValueField(title: title + " target", unit: "°C", identifier: "controls.temp",
                         canDecrement: (value ?? 1) > 0, canIncrement: (value ?? 0) < range.upperBound,
                         onDecrement: { adjust(-5, range: range) }, onIncrement: { adjust(5, range: range) },
                         accessibilityValue: draft.isEmpty ? "empty" : draft + " degrees", error: nil) {
            TextField("°C", text: $draft, selection: $draftSelection)
                .keyboardType(.numberPad)
                .focused($draftFocused)
                .onSubmit { submit(heater) }
                // Focusing selects the whole number, so typing 215 replaces 210
                // instead of appending to it.
                .onChange(of: draftFocused) { _, focused in
                    keepWholeDraftUntil = focused ? Date().addingTimeInterval(0.8) : .distantPast
                    if focused { DispatchQueue.main.async { selectWholeDraft() } }
                }
                .onChange(of: draftSelection) { _, selection in
                    if selection?.isInsertion == true, Date() < keepWholeDraftUntil { selectWholeDraft() }
                }
                .onChange(of: draft) { keepWholeDraftUntil = .distantPast }
                .accessibilityIdentifier("controls.temp.field")
        }
        .fixedSize()
        Button(value == 0 ? "Turn off" : "Set") { submit(heater) }
            .buttonStyle(.studioPrimary)
        .keyboardShortcut(.defaultAction)
        .disabled(value == nil || error != nil || busy)
        .accessibilityIdentifier("controls.temp.set")
        closeEditorButton
    }

    private var closeEditorButton: some View {
        StudioIconButton("Close", symbol: "xmark", tint: StudioColor.textSecondary, identifier: "controls.temp.close") { editing = nil }
    }

    private func selectWholeDraft() {
        guard draftFocused, !draft.isEmpty else { return }
        draftSelection = TextSelection(range: draft.startIndex..<draft.endIndex)
    }

    /// ±5 °C, skipping the gap between off and the minimum.
    private func adjust(_ delta: Int, range: ClosedRange<Int>) {
        let base = Int(draft.trimmingCharacters(in: .whitespaces)) ?? 0
        var next = min(range.upperBound, max(0, base + delta))
        if next > 0 && next < range.lowerBound { next = delta > 0 ? range.lowerBound : 0 }
        draft = String(next)
    }

    /// Within range it sends at once; out of range the error shows and nothing is sent.
    private func submit(_ heater: StudioPrintControlHeater) {
        guard let value = Int(draft.trimmingCharacters(in: .whitespaces)), value >= 0,
              liveReport.limits.validate(heater, value) == nil, !busy else { return }
        tap(heater.action(value), row: .temperature)
        editing = nil
    }

    // MARK: Speed

    private func speedControls(_ report: StudioPrintControlReport) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Speed").studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.textSecondary)
                Spacer(minLength: StudioSpace.x8)
                // Shown only once the printer reports a speed (no stray "–").
                if let percent = report.speedPercent {
                    Text("\(percent) %")
                        .studioFont(.footnote, monospacedDigits: true).foregroundStyle(StudioColor.textValue)
                        .accessibilityLabel("Reported speed")
                        .accessibilityIdentifier("controls.speed.value")
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: dynamicTypeSize.isAccessibilitySize ? 2 : 4), spacing: 3) {
                ForEach(StudioPrintControlSpeed.allCases) { level in
                    let selected = pendingValues.displayed(.speed, reported: report.speedLevel?.rawValue) == level.rawValue
                    let reason = busy ? "Waiting for the printer." : (selected ? nil : identityReason(.speed(level), existing: StudioPrintControlRules.gate(.speed(level), report, replacing: pendingValues.replacing(.speed(level))).reason))
                    Button { if !selected { tap(.speed(level), row: .speed) } } label: {
                        Text(level.title).studioFont(.footnote, weight: selected ? .semibold : .regular)
                            .foregroundStyle(selected ? StudioColor.segmentSelectedText : (reason != nil ? StudioColor.textDisabled : StudioColor.textPrimary))
                            .lineLimit(2).multilineTextAlignment(.center)
                            .padding(.horizontal, StudioSpace.x4).padding(.vertical, StudioSpace.x8)
                            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                            .background(selected ? StudioColor.segmentSelected : .clear, in: RoundedRectangle(cornerRadius: StudioRadius.control))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("controls.speed." + String(describing: level))
                    .accessibilityHint(selected && pendingValues.requests[.speed] != nil ? "Requested change pending" : "")
                    .studioDisabledReason(reason)
                }
            }
            .padding(3)
            .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Speed")
            if !report.isPrinting {
                Text(StudioPrintControlRules.speedHint + ".").studioFont(.caption).foregroundStyle(StudioColor.textMuted)
                    .accessibilityIdentifier("controls.speed.hint")
            }
            rowFooter(.speed, report)
        }
    }

    // MARK: Fans and air

    private func fanControls(_ report: StudioPrintControlReport) -> AnyView {
        if board { return boardFanControls(report).studioErased() }
        return stage ? stageFanControls(report).studioErased() : plainFanControls(report).studioErased()
    }

    /// The stage's air block. Every row is one line of the same height and type, and the same
    /// rows stand in every air mode: switching mode changes words and values, never the layout
    /// (owner, 12 Nov 2026, after a video of this block jumping between Cooling and Heating).
    private func stageFanControls(_ report: StudioPrintControlReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let duct = report.airDuct, !duct.modes.isEmpty {
                let shown = pendingValues.displayed(.airMode, reported: duct.currentMode) ?? duct.currentMode
                HStack(spacing: StudioSpace.x16) {
                    Text("Air mode").font(.system(size: 14)).foregroundStyle(StudioColor.textPrimary)
                        .lineLimit(1).frame(width: StudioStageFanRow<EmptyView>.nameWidth, alignment: .leading)
                        .accessibilityIdentifier("controls.air")
                    airModePicker(duct, shown: shown, height: 30)
                }
                .frame(height: StudioSize.minimumTarget)
                // One line under the choice. Its words change with the mode; its height does not.
                airModeHint(shown)
                    .frame(maxWidth: .infinity, alignment: .leading).frame(height: 18, alignment: .top)
                    .padding(.leading, StudioStageFanRow<EmptyView>.nameWidth + StudioSpace.x16)
                if report.coolingFilterSupported { filterRow(duct, report) }
            }
            fanRows(report)
            rowFooter(.fans, report)
        }
    }

    /// The board's Air tile: the mode and the filter on the left, one row per fan on the right.
    /// The same rows in every mode, so switching mode moves nothing.
    private func boardFanControls(_ report: StudioPrintControlReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            StudioBoardCaption("Air").accessibilityIdentifier("controls.air")
            HStack(alignment: .top, spacing: 0) {
                if let duct = report.airDuct, !duct.modes.isEmpty {
                    let shown = pendingValues.displayed(.airMode, reported: duct.currentMode) ?? duct.currentMode
                    VStack(alignment: .leading, spacing: 0) {
                        airModePicker(duct, shown: shown, height: 34)
                        airModeHint(shown).frame(height: 24, alignment: .bottom).padding(.leading, 2)
                        Spacer(minLength: 0)
                        if report.coolingFilterSupported { filterRow(duct, report) }
                    }
                    .frame(width: 196)
                    .padding(.trailing, StudioSpace.x24)
                    Rectangle().fill(StudioColor.divider).frame(width: 1).accessibilityHidden(true)
                        .padding(.trailing, StudioSpace.x24)
                }
                // Four fans fill the tile; a printer with more scrolls inside it.
                ViewThatFits(in: .vertical) {
                    VStack(spacing: 0) { fanRows(report) }
                    ScrollView { VStack(spacing: 0) { fanRows(report) } }
                }
            }
            .padding(.top, StudioSpace.x8)
        }
    }

    private func airModePicker(_ duct: StudioPrintControlAirDuct, shown: Int, height: CGFloat) -> some View {
        StudioSegmented("Air mode", selection: Binding(
            get: { shown },
            set: { mode in if mode != shown { tap(.airDuctMode(mode), row: .fans) } }),
            options: duct.modes.map { ($0.id, StudioPrintControlNames.mode($0.id)) }, height: height,
            identifierPrefix: "controls.fan.mode", isEnabled: { mode in !busy && identityReason(.airDuctMode(mode)) == nil },
            reason: { mode in busy ? "Waiting for the printer." : (identityReason(.airDuctMode(mode)) ?? "") })
            .accessibilityHint(pendingValues.requests[.airMode] == nil ? "" : "Requested change pending")
    }

    private func airModeHint(_ shown: Int) -> some View {
        Text(StudioPrintControlNames.modeHint(shown)).font(.system(size: 12)).foregroundStyle(StudioColor.textTertiary)
            .lineLimit(1)
            .accessibilityLabel(StudioPrintControlNames.modeDescription(shown))
            .accessibilityIdentifier("controls.fan.modeDescription")
    }

    /// Always here; outside Cooling the printer runs the filter and the switch is dimmed.
    private func filterRow(_ duct: StudioPrintControlAirDuct, _ report: StudioPrintControlReport) -> some View {
        let filterOn = pendingValues.displayed(.filter, reported: duct.filterOn ? 1 : 0) == 1
        return HStack(spacing: StudioSpace.x16) {
            Text("Filter").font(.system(size: 14)).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
            Spacer(minLength: StudioSpace.x8)
            StudioSwitch("Filter", isOn: Binding(get: { filterOn }, set: { tap(.coolingFilter(on: $0), row: .fans) }),
                         identifier: "controls.fan.filter",
                         reason: busy ? "Waiting for the printer."
                             : identityReason(.coolingFilter(on: !filterOn),
                                              existing: StudioPrintControlRules.gate(.coolingFilter(on: !filterOn), report).reason))
                .accessibilityHint(pendingValues.requests[.filter] == nil ? StudioPrintControlRules.filterTip : "Requested change pending")
        }
        .frame(height: StudioSize.minimumTarget)
        .help(StudioPrintControlRules.filterTip)
    }

    /// One row per fan, adjustable or not: the same height, type and right edge.
    @ViewBuilder private func fanRows(_ report: StudioPrintControlReport) -> some View {
        ForEach(report.fans) { fan in
            if fan.status == .adjustable {
                let nextStep = fan.step < 10 ? fan.step + 1 : fan.step - 1
                let reason = busy ? "Waiting for the printer." : identityReason(.fan(partID: fan.id, step: nextStep), existing: StudioPrintControlRules.gate(.fan(partID: fan.id, step: nextStep), report).reason)
                StudioPrintControlFanSlider(fan: fan, reason: reason, stage: true) { step, ambiguous, completion in
                    tap(.fan(partID: fan.id, step: step), row: .fans, hasAmbiguousReport: ambiguous, completion: completion)
                }
            } else {
                // The same row with an idle lane: the printer runs this fan in the current mode.
                StudioStageFanRow(name: fan.name + " fan", value: fan.status == .off ? "Off" : "Auto", dim: true,
                                  valueIdentifier: "controls.fan.\(fan.id).status") {
                    Capsule().fill(StudioColor.control).frame(height: 2).padding(.horizontal, 2).opacity(0.6)
                        .accessibilityHidden(true)
                }
                .help(fan.status == .off ? "Off in the current air mode." : "The printer adjusts this fan automatically.")
            }
        }
    }

    private func plainFanControls(_ report: StudioPrintControlReport) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            if let duct = report.airDuct, !duct.modes.isEmpty {
                Text(report.limits.isSeriesO ? "Air management" : "Air mode").studioFont(.footnote, weight: .semibold)
                    .foregroundStyle(StudioColor.textSecondary).accessibilityIdentifier("controls.air")
                StudioSegmented("Air mode", selection: Binding(
                    get: { pendingValues.displayed(.airMode, reported: duct.currentMode) ?? duct.currentMode },
                    set: { mode in if mode != pendingValues.displayed(.airMode, reported: duct.currentMode) { tap(.airDuctMode(mode), row: .fans) } }),
                    options: duct.modes.map { ($0.id, StudioPrintControlNames.mode($0.id)) },
                    identifierPrefix: "controls.fan.mode", isEnabled: { mode in !busy && identityReason(.airDuctMode(mode)) == nil }, reason: { mode in busy ? "Waiting for the printer." : (identityReason(.airDuctMode(mode)) ?? "") })
                    .accessibilityHint(pendingValues.requests[.airMode] == nil ? "" : "Requested change pending")
                Text(StudioPrintControlNames.modeDescription(pendingValues.displayed(.airMode, reported: duct.currentMode) ?? duct.currentMode)).studioFont(.caption)
                    .foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("controls.fan.modeDescription")
                if duct.isCooling && report.coolingFilterSupported {
                    HStack(spacing: StudioSpace.x8) {
                        VStack(alignment: .leading, spacing: StudioSpace.x2) {
                            Text("Filter").studioFont(.rowLabel)
                            Text(StudioPrintControlRules.filterTip).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: StudioSpace.x8)
                        StudioSwitch("Filter", isOn: Binding(get: { pendingValues.displayed(.filter, reported: duct.filterOn ? 1 : 0) == 1 }, set: { tap(.coolingFilter(on: $0), row: .fans) }),
                                     identifier: "controls.fan.filter",
                                     reason: busy ? "Waiting for the printer." : identityReason(.coolingFilter(on: pendingValues.displayed(.filter, reported: duct.filterOn ? 1 : 0) != 1), existing: StudioPrintControlRules.gate(.coolingFilter(on: pendingValues.displayed(.filter, reported: duct.filterOn ? 1 : 0) != 1), report).reason))
                            .accessibilityHint(pendingValues.requests[.filter] == nil ? "" : "Requested change pending")
                    }
                }
            }
            ForEach(report.fans) { fan in
                if fan.status == .adjustable {
                    let nextStep = fan.step < 10 ? fan.step + 1 : fan.step - 1
                    let reason = busy ? "Waiting for the printer." : identityReason(.fan(partID: fan.id, step: nextStep), existing: StudioPrintControlRules.gate(.fan(partID: fan.id, step: nextStep), report).reason)
                    StudioPrintControlFanSlider(fan: fan, reason: reason) { step, ambiguous, completion in
                        tap(.fan(partID: fan.id, step: step), row: .fans, hasAmbiguousReport: ambiguous, completion: completion)
                    }
                } else {
                    VStack(alignment: .leading, spacing: StudioSpace.x4) {
                        HStack {
                            Label(fan.name + " fan", systemImage: "fan").studioFont(.rowLabel)
                            Spacer(minLength: StudioSpace.x8)
                            Text(fan.status == .off ? "Off" : "Auto").studioFont(.bodyStrong)
                                .accessibilityIdentifier("controls.fan.\(fan.id).status")
                        }
                        Text(fan.status == .off ? "Off in the current air mode." : "The printer adjusts this fan automatically.")
                            .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, StudioSpace.x8)
                }
            }
            rowFooter(.fans, report)
        }
    }

    // MARK: Movement

    private func movement(_ report: StudioPrintControlReport) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: StudioSpace.x8) { movementTitle; stepPicker }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        movementTitle
                        Spacer(minLength: StudioSpace.x8)
                        stepPicker
                    }
                    VStack(alignment: .leading, spacing: StudioSpace.x8) { movementTitle; stepPicker }
                }
            }
            Text(report.motionLocked ? StudioPrintControlRules.movementLockedText : homedText(report))
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(report.motionLocked ? "controls.motion.locked" : "controls.motion.homed")
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: StudioSpace.x16) {
                    xyPad(report)
                    bedColumn(report)
                    extruderColumn(report)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: StudioSpace.x20) {
                        xyPad(report)
                        Spacer(minLength: 0)
                        bedColumn(report)
                        Spacer(minLength: 0)
                        extruderColumn(report)
                    }
                    VStack(alignment: .leading, spacing: StudioSpace.x12) {
                        HStack(spacing: StudioSpace.x20) { xyPad(report); bedColumn(report) }
                        extruderColumn(report)
                    }
                }
            }
            rowFooter(.motion, report)
            rowFooter(.extruder, report)
        }
    }

    // MARK: Movement, stage look

    /// One calm pad: four arrows around Home, the bed beside it and the step
    /// as two words. Every arrow keeps its command, its rule and its identifier.
    private func stageMovement(_ report: StudioPrintControlReport) -> some View {
        func reason(_ axis: StudioPrintControlAxis, _ millimetres: Int) -> String? {
            busy ? "Waiting for the printer."
                : identityReason(.jog(axis, millimetres: millimetres), existing: StudioPrintControlRules.gate(.jog(axis, millimetres: millimetres), report).reason)
        }
        func jog(_ direction: StudioJogPad.Direction) -> (axis: StudioPrintControlAxis, millimetres: Int) {
            switch direction {
            case .back: return (.y, jogStep)
            case .forward: return (.y, -jogStep)
            case .left: return (.x, -jogStep)
            case .right: return (.x, jogStep)
            }
        }
        return VStack(alignment: .leading, spacing: StudioSpace.x12) {
            HStack(alignment: .center, spacing: StudioSpace.x20) {
                StudioJogPad(move: { direction in let step = jog(direction); tap(.jog(step.axis, millimetres: step.millimetres), row: .motion) },
                             home: { tap(.home, row: .motion) },
                             reason: { direction in let step = jog(direction); return reason(step.axis, step.millimetres) },
                             homeReason: busy ? "Waiting for the printer." : identityReason(.home, existing: StudioPrintControlRules.gate(.home, report).reason),
                             identifier: { direction in let step = jog(direction); return Self.jogIdentifier(step.axis, step.millimetres) },
                             homeIdentifier: "controls.jog.home")
                StudioBedRail(raise: { tap(.jog(.z, millimetres: -jogStep), row: .motion) },
                              lower: { tap(.jog(.z, millimetres: jogStep), row: .motion) },
                              raiseReason: reason(.z, -jogStep), lowerReason: reason(.z, jogStep),
                              raiseIdentifier: Self.jogIdentifier(.z, -jogStep), lowerIdentifier: Self.jogIdentifier(.z, jogStep),
                              title: report.limits.isCoreXY ? "Bed" : "Z")
                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                    ForEach([1, 10], id: \.self) { step in
                        Button { jogStep = step } label: {
                            HStack(spacing: StudioSpace.x8) {
                                Circle().fill(jogStep == step ? StudioColor.textPrimary : Color.clear).frame(width: 7, height: 7)
                                    .overlay(Circle().strokeBorder(jogStep == step ? Color.clear : StudioColor.textTertiary, lineWidth: 1.5))
                                Text("\(step) mm").font(.system(size: 14, weight: jogStep == step ? .semibold : .regular)).monospacedDigit()
                                    .foregroundStyle(jogStep == step ? StudioColor.textPrimary : StudioColor.textSecondary)
                            }
                            .frame(minHeight: 36).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(jogStep == step ? .isSelected : [])
                        .accessibilityIdentifier("controls.jog.step.\(step)")
                    }
                    Text("per tap").studioFont(.caption).foregroundStyle(StudioColor.textTertiary).padding(.leading, 15)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Step")
                .accessibilityIdentifier("controls.jog.step")
                Spacer(minLength: 0)
            }
            Text(report.motionLocked ? StudioPrintControlRules.movementLockedText : homedText(report))
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(report.motionLocked ? "controls.motion.locked" : "controls.motion.homed")
            rowFooter(.motion, report)
            Rectangle().fill(StudioColor.divider).frame(height: 1).accessibilityHidden(true)
            stageExtruder(report)
            rowFooter(.extruder, report)
        }
    }

    /// The board's Move tile: the pad, the bed and the step. Locked while a print runs (dimmed, and
    /// the caption says when it comes back). Extrude and Retract sit behind one small menu.
    private func boardMovement(_ report: StudioPrintControlReport) -> some View {
        func reason(_ axis: StudioPrintControlAxis, _ millimetres: Int) -> String? {
            busy ? "Waiting for the printer."
                : identityReason(.jog(axis, millimetres: millimetres), existing: StudioPrintControlRules.gate(.jog(axis, millimetres: millimetres), report).reason)
        }
        func jog(_ direction: StudioJogPad.Direction) -> (axis: StudioPrintControlAxis, millimetres: Int) {
            switch direction {
            case .back: return (.y, jogStep)
            case .forward: return (.y, -jogStep)
            case .left: return (.x, -jogStep)
            case .right: return (.x, jogStep)
            }
        }
        let current = report.currentExtruderID ?? -1
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: StudioSpace.x8) {
                StudioBoardCaption("Move").accessibilityIdentifier("controls.motion")
                Spacer(minLength: StudioSpace.x8)
                if report.motionLocked {
                    Label("After the print", systemImage: "lock").font(.system(size: 13)).foregroundStyle(StudioColor.textTertiary)
                        .lineLimit(1)
                        .accessibilityLabel(StudioPrintControlRules.movementLockedText)
                        .accessibilityIdentifier("controls.motion.locked")
                } else {
                    Menu {
                        ForEach([10, -10], id: \.self) { millimetres in
                            let action = StudioPrintControlAction.extrude(extruderID: current, millimetres: millimetres)
                            let blocked = busy ? "Waiting for the printer." : identityReason(action, existing: StudioPrintControlRules.gate(action, report).reason)
                            Button((millimetres > 0 ? "Extrude" : "Retract") + " 10 mm") { tap(action, row: .extruder) }
                                .disabled(blocked != nil)
                                .accessibilityIdentifier(millimetres > 0 ? "controls.extruder.extrude" : "controls.extruder.retract")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Extruder").font(.system(size: 13, weight: .medium)).foregroundStyle(StudioColor.textSecondary)
                            StudioSymbol("chevron.down", size: 10, color: StudioColor.textTertiary)
                        }
                        .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                    }
                    .frame(height: 20)
                    .accessibilityLabel("Extrude or retract filament")
                    .accessibilityIdentifier("controls.extruder.menu")
                }
            }
            .frame(height: 20)
            // 150 + 56 + 50 and two 8 pt gaps: exactly the tile's three columns. Anything wider
            // made this tile, and with it every row of the board, reach past the right margin.
            HStack(alignment: .center, spacing: StudioSpace.x8) {
                StudioJogPad(move: { direction in let step = jog(direction); tap(.jog(step.axis, millimetres: step.millimetres), row: .motion) },
                             home: { tap(.home, row: .motion) },
                             reason: { direction in let step = jog(direction); return reason(step.axis, step.millimetres) },
                             homeReason: busy ? "Waiting for the printer." : identityReason(.home, existing: StudioPrintControlRules.gate(.home, report).reason),
                             identifier: { direction in let step = jog(direction); return Self.jogIdentifier(step.axis, step.millimetres) },
                             homeIdentifier: "controls.jog.home", size: 150)
                StudioBedRail(raise: { tap(.jog(.z, millimetres: -jogStep), row: .motion) },
                              lower: { tap(.jog(.z, millimetres: jogStep), row: .motion) },
                              raiseReason: reason(.z, -jogStep), lowerReason: reason(.z, jogStep),
                              raiseIdentifier: Self.jogIdentifier(.z, -jogStep), lowerIdentifier: Self.jogIdentifier(.z, jogStep),
                              title: report.limits.isCoreXY ? "Bed" : "Z", height: 150)
                VStack(spacing: StudioSpace.x4) {
                    ForEach([1, 10], id: \.self) { step in
                        Button { jogStep = step } label: {
                            Text("\(step) mm").font(.system(size: 13, weight: jogStep == step ? .semibold : .regular)).monospacedDigit()
                                .foregroundStyle(jogStep == step ? StudioColor.surface : StudioColor.textSecondary)
                                .lineLimit(1).fixedSize()
                                .frame(width: 50, height: 30)
                                .background(jogStep == step ? StudioColor.textPrimary : Color.clear, in: Capsule())
                                .frame(height: 40).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(jogStep == step ? .isSelected : [])
                        .accessibilityIdentifier("controls.jog.step.\(step)")
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Step")
                .accessibilityIdentifier("controls.jog.step")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(report.motionLocked ? 0.35 : 1)
            .accessibilityValue(report.motionLocked ? "" : homedText(report))
        }
    }

    /// The active nozzle with Extrude and Retract as plain words.
    private func stageExtruder(_ report: StudioPrintControlReport) -> some View {
        let current = report.currentExtruderID ?? -1
        let name = report.extruderCount >= 2 ? (report.currentExtruderID.map { $0 == 1 ? "Left nozzle" : "Right nozzle" } ?? "Switching") : "Nozzle"
        let temperature = report.currentExtruderID.flatMap { report.nozzles[$0]?.temperature }
        return HStack(alignment: .center, spacing: StudioSpace.x24) {
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 14, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
                Text("active · " + StudioPrintControlNames.celsius(temperature)).studioFont(.caption, monospacedDigits: true)
                    .foregroundStyle(StudioColor.textSecondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("controls.extruder.active")
            Spacer(minLength: 0)
            ForEach([10, -10], id: \.self) { millimetres in
                let action = StudioPrintControlAction.extrude(extruderID: current, millimetres: millimetres)
                let blocked = busy ? "Waiting for the printer." : identityReason(action, existing: StudioPrintControlRules.gate(action, report).reason)
                Button { tap(action, row: .extruder) } label: {
                    Text(millimetres > 0 ? "Extrude" : "Retract").font(.system(size: 14, weight: .medium))
                        .foregroundStyle(blocked == nil ? StudioColor.textPrimary : StudioColor.textDisabled)
                        .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel((millimetres > 0 ? "Extrude" : "Retract") + " 10 millimeters of filament")
                .accessibilityIdentifier(millimetres > 0 ? "controls.extruder.extrude" : "controls.extruder.retract")
                .studioDisabledReason(blocked)
            }
            Text("10 mm").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
        }
    }

    private var movementTitle: some View {
        Text("Movement").studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.textSecondary)
            .accessibilityAddTraits(.isHeader).accessibilityIdentifier("controls.motion")
    }

    private var stepPicker: some View {
        StudioSegmented("Step", selection: $jogStep, options: [(1, "1 mm"), (10, "10 mm")],
                        identifierPrefix: "controls.jog.step")
            .frame(maxWidth: stepPickerWidth, alignment: .leading).accessibilityIdentifier("controls.jog.step")
    }

    private func homedText(_ report: StudioPrintControlReport) -> String {
        guard let flag = report.homeFlag, flag != 0 else { return "The printer doesn't report homing, so moves are allowed." }
        let homed = [StudioPrintControlAxis.x, .y, .z].filter { report.isHomed($0) }.map(\.rawValue)
        if homed.count == 3 { return "Homed: X, Y and Z." }
        return homed.isEmpty ? "No axis is homed. Home before moving." : "Homed: " + homed.joined(separator: ", ") + ". Home before moving the others."
    }

    /// Direction keys surround Home; every physical target retains its existing command and identifier.
    private func xyPad(_ report: StudioPrintControlReport) -> some View {
        ZStack {
            Circle().fill(StudioColor.raised)
            Circle().strokeBorder(StudioColor.panelBorder, lineWidth: 1)
            Circle().fill(StudioColor.surface).frame(width: 100, height: 100)
            VStack {
                jogButton(.y, jogStep, "↑", report)
                Spacer()
                jogButton(.y, -jogStep, "↓", report)
            }.padding(.vertical, 8)
            HStack {
                jogButton(.x, -jogStep, "←", report)
                Spacer()
                jogButton(.x, jogStep, "→", report)
            }.padding(.horizontal, 8)
            padButton(id: "controls.jog.home", label: "Home all axes", disabledReason: busy ? "Waiting for the printer." : identityReason(.home, existing: StudioPrintControlRules.gate(.home, report).reason)) {
                tap(.home, row: .motion)
            } content: { StudioSymbol("house", size: 22) }
        }
        .frame(width: 220, height: 220)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Toolhead X and Y")
    }

    private func jogButton(_ axis: StudioPrintControlAxis, _ millimetres: Int, _ title: String,
                           _ report: StudioPrintControlReport) -> some View {
        let spoken = "Move \(axis.rawValue) \(millimetres > 0 ? "plus" : "minus") \(abs(millimetres)) millimeters"
        let gate = StudioPrintControlRules.gate(.jog(axis, millimetres: millimetres), report)
        return padButton(id: Self.jogIdentifier(axis, millimetres), label: spoken,
                         disabledReason: busy ? "Waiting for the printer." : identityReason(.jog(axis, millimetres: millimetres), existing: gate.reason)) {
            tap(.jog(axis, millimetres: millimetres), row: .motion)
        } content: {
            Image(systemName: axis == .x ? (millimetres > 0 ? "arrow.right" : "arrow.left")
                  : (millimetres > 0 ? "arrow.up" : "arrow.down"))
                .font(.system(size: 20, weight: .semibold))
        }
    }

    private func padButton<Content: View>(id: String, label: String, disabledReason: String?, width: CGFloat = 48, textControl: Bool = false,
                                          action: @escaping () -> Void, @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            // Grey while unavailable (for example while printing), like every other
            // disabled control, so the pad doesn't look usable next to its reason.
            content().foregroundStyle(disabledReason == nil ? AnyShapeStyle(.tint) : AnyShapeStyle(StudioColor.textDisabled))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, textControl ? StudioSpace.x8 : 0)
                .padding(.vertical, textControl ? StudioSpace.x8 : 0)
                .frame(minWidth: width, maxWidth: textControl && dynamicTypeSize.isAccessibilitySize ? .infinity : nil,
                       minHeight: StudioSize.minimumTarget)
                .contentShape(Rectangle())
        }
        // Distinct key faces remain legible on the pad, including in dark mode.
        .buttonStyle(StudioPressStyle(fill: .surface, radius: StudioRadius.control,
                                     border: StudioColor.fieldBorder, borderWidth: 1))
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
        .studioDisabledReason(disabledReason)
    }

    /// StatusPanel Z buttons: up = Z− (on CoreXY the bed rises towards the nozzle).
    private func bedColumn(_ report: StudioPrintControlReport) -> some View {
        let name = report.limits.isCoreXY ? "Bed" : "Z"
        return VStack(spacing: StudioSpace.x4) {
            ForEach([-jogStep, jogStep], id: \.self) { millimetres in
                let gate = StudioPrintControlRules.gate(.jog(.z, millimetres: millimetres), report)
                padButton(id: Self.jogIdentifier(.z, millimetres),
                          label: "Move the \(name.lowercased()) \(millimetres < 0 ? "up" : "down") \(abs(millimetres)) millimeters",
                          disabledReason: busy ? "Waiting for the printer." : identityReason(.jog(.z, millimetres: millimetres), existing: gate.reason), width: 72, textControl: true) {
                    tap(.jog(.z, millimetres: millimetres), row: .motion)
                } content: {
                    Text(name + (millimetres < 0 ? " ↑" : " ↓")).studioFont(.rowLabel)
                }
            }
        }
    }

    /// Studio can't switch the active extruder: a read-only label plus Extrude and Retract.
    private func extruderColumn(_ report: StudioPrintControlReport) -> some View {
        let current = report.currentExtruderID ?? -1
        let name: String
        if report.extruderCount >= 2 {
            name = report.currentExtruderID.map { $0 == 1 ? "Left nozzle" : "Right nozzle" } ?? "Switching"
        } else {
            name = "Nozzle"
        }
        let temperature = report.currentExtruderID.flatMap { report.nozzles[$0]?.temperature }
        return VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text("Active: " + name + " · " + StudioPrintControlNames.celsius(temperature))
                .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("controls.extruder.active")
            ForEach([10, -10], id: \.self) { millimetres in
                let gate = StudioPrintControlRules.gate(.extrude(extruderID: current, millimetres: millimetres), report)
                padButton(id: millimetres > 0 ? "controls.extruder.extrude" : "controls.extruder.retract",
                          label: (millimetres > 0 ? "Extrude" : "Retract") + " 10 millimeters of filament",
                          disabledReason: busy ? "Waiting for the printer." : identityReason(.extrude(extruderID: current, millimetres: millimetres), existing: gate.reason), width: 140, textControl: true) {
                    tap(.extrude(extruderID: current, millimetres: millimetres), row: .extruder)
                } content: {
                    Text((millimetres > 0 ? "Extrude" : "Retract") + " 10 mm").studioFont(.rowLabel)
                }
            }
        }
    }

    // MARK: Sending

    private func tap(_ action: StudioPrintControlAction, row: Row, hasAmbiguousReport: Bool = false,
                     completion: ((Bool) -> Void)? = nil) {
        guard !displayOnly, device.canSendControlCommands, device.snapshot != nil,
              identityReason(action) == nil else { completion?(false); return }
        let report = liveReport
        warning = nil
        note = nil
        switch StudioPrintControlRules.gate(action, report, replacing: pendingValues.replacing(action)) {
        case .confirm:
            if action == .home { confirmingHome = true } else { send(action, row: row, hasAmbiguousReport: hasAmbiguousReport, completion: completion) }
        case .direct:
            send(action, row: row, hasAmbiguousReport: hasAmbiguousReport, completion: completion)
        case .needsHoming:
            confirmingHome = true
            warning = (row, StudioPrintControlRules.recenterText)
            completion?(false)
        case .notice(_, let message):
            warning = (row, message)
            completion?(false)
        case .disabled:
            completion?(false)
        }
    }

    // MARK: Phone look

    private var compactPhoneControls: Bool { dynamicTypeSize <= .xLarge }

    private func phoneControlColumns(_ itemCount: Int) -> Int {
        if compactPhoneControls { return max(1, min(itemCount, 4)) }
        return dynamicTypeSize.isAccessibilitySize ? 1 : 2
    }

    /// Keep the few reported controls mounted together, including their accessibility elements.
    private func phoneControlGrid<Item, ID: Hashable, Cell: View>(_ items: [Item], id: KeyPath<Item, ID>,
                                                                 columns: Int, spacing: CGFloat,
                                                                 @ViewBuilder cell: @escaping (Item) -> Cell) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: spacing, verticalSpacing: StudioSpace.x8) {
            ForEach(Array(stride(from: 0, to: items.count, by: columns)), id: \.self) { start in
                let end = min(start + columns, items.count)
                GridRow(alignment: .top) {
                    ForEach(items[start..<end], id: id) { item in
                        cell(item).frame(minWidth: 0, maxWidth: .infinity)
                    }
                    ForEach(end..<(start + columns), id: \.self) { _ in
                        Color.clear.frame(minWidth: 0, maxWidth: .infinity).frame(height: 0)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
    }

    private var phoneEditIsCurrent: Bool { phoneEditSession == device.activitySessionID }

    private func resetPhoneEditor() {
        phoneHeater = nil
        phoneHeaterDraft = nil
        fanEditing = nil
        phoneFanDraft.reset()
        phoneEditSession = nil
    }

    private func phoneTemperatures(_ report: StudioPrintControlReport) -> some View {
        let selected = selectedPhoneHeater(report)
        return VStack(spacing: StudioSpace.x4) {
            phoneControlGrid(report.heaters, id: \.self, columns: phoneControlColumns(report.heaters.count),
                             spacing: StudioSpace.x4) { heater in
                phoneReading(heater, report, selected: heater == selected)
            }
            .padding(StudioSpace.x4)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("controls.heater.readings")
            if let heater = selected {
                phoneHeaterEditor(heater, report)
            }
        }
        .background(StudioColor.control.opacity(0.50), in: RoundedRectangle(cornerRadius: StudioRadius.control))
        .onChange(of: report.heaters) { _, heaters in
            if let phoneHeater, !heaters.contains(phoneHeater) { resetPhoneEditor() }
        }
    }

    private func selectedPhoneHeater(_ report: StudioPrintControlReport) -> StudioPrintControlHeater? {
        if phoneEditIsCurrent, let phoneHeater, report.heaters.contains(phoneHeater) { return phoneHeater }
        return report.heaters.first
    }

    private func selectPhoneHeater(_ heater: StudioPrintControlHeater) {
        guard !phoneEditIsCurrent || phoneHeater != heater else { return }
        resetPhoneEditor()
        phoneHeater = heater
        phoneEditSession = device.activitySessionID
    }

    private var phoneControlsAvailable: Bool {
        !readOnly && !displayOnly && device.statusIsFresh && device.canSendControlCommands
    }

    private func canAdjustPhoneHeater(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> Bool {
        phoneControlsAvailable && !busy && selectedPhoneHeater(report) == heater &&
            stageBlock(heater, report) == nil && identityReason(heater.action(0)) == nil
    }

    private func phoneHeaterValue(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport,
                                 target: Int?) -> Int {
        let draft = phoneEditIsCurrent && phoneHeater == heater ? phoneHeaterDraft : nil
        let value = draft ?? target ?? heater.suggestedTarget(device.snapshot ?? snapshot) ?? 0
        let range = phoneHeaterRange(heater, report)
        return value <= 0 ? 0 : min(range.upperBound, max(range.lowerBound, value))
    }

    private func phoneHeaterTarget(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> Int? {
        let reported = report.reading(heater).target.flatMap { Int(exactly: $0.rounded()) }
        return pendingValues.displayed(.heater(heater), reported: reported)
    }

    private func draftPhoneHeater(_ heater: StudioPrintControlHeater, target: Int, report: StudioPrintControlReport) {
        guard canAdjustPhoneHeater(heater, report), report.limits.validate(heater, target) == nil else { return }
        selectPhoneHeater(heater)
        phoneHeaterDraft = target
    }

    private func phoneHeaterEditor(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> some View {
        let requested = phoneHeaterTarget(heater, report)
        let value = phoneHeaterValue(heater, report, target: requested)
        let canAdjust = canAdjustPhoneHeater(heater, report)
        return StudioPhoneTargetEditor(
            title: report.title(heater), prefix: "controls.heater", unit: " °C", range: phoneHeaterRange(heater, report),
            step: 1, value: value, canAdjust: canAdjust,
            canApply: canAdjust && value != requested && report.limits.validate(heater, value) == nil,
            select: { draftPhoneHeater(heater, target: $0, report: liveReport) },
            nudge: { direction in
                let latest = liveReport
                let range = phoneHeaterRange(heater, latest)
                let current = phoneHeaterValue(heater, latest, target: phoneHeaterTarget(heater, latest))
                let next = min(range.upperBound, max(0, current + direction))
                let target = next > 0 && next < range.lowerBound ? (direction > 0 ? range.lowerBound : 0) : next
                draftPhoneHeater(heater, target: target, report: latest)
            },
            apply: {
                let latest = liveReport
                let target = phoneHeaterTarget(heater, latest)
                let value = phoneHeaterValue(heater, latest, target: target)
                guard canAdjustPhoneHeater(heater, latest), latest.limits.validate(heater, value) == nil,
                      value != target else { return }
                phoneHeaterDraft = nil
                tap(heater.action(value), row: .temperature)
            })
    }

    private func phoneHeaterRange(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport) -> ClosedRange<Int> {
        let range = report.limits.range(heater)
        return max(0, range.lowerBound)...max(0, range.upperBound)
    }

    private func phoneReading(_ heater: StudioPrintControlHeater, _ report: StudioPrintControlReport,
                              selected: Bool) -> some View {
        let compact = compactPhoneControls
        let reading = report.reading(heater)
        let requested = readOnly ? nil : pendingValues.requests[.heater(heater)]
        let current = reading.current.map { StudioDevicePresentation.number($0.rounded()) + " °C" } ?? "—"
        let heaterBlock = stageBlock(heater, report)
        let readingStatus = requested.map { "Target " + String($0.value) + "° · Pending" }
            ?? StudioPrintControlPresentation.temperatureStatus(current: reading.current, target: reading.target, isCurrent: device.statusIsFresh)
        let title = report.title(heater)
        let detail: String = {
            if let requested { return compact ? "\(requested.value)° …" : "Target \(requested.value)° · Pending" }
            if heater == .chamber, heaterBlock?.notice == true { return compact ? "Locked" : "Mode locked" }
            guard let target = reading.target else { return "Target —" }
            return target > 0 ? (compact ? "To " : "Target ") + StudioDevicePresentation.number(target) + "°"
                : (compact ? "Off" : "Target off")
        }()
        let blocked = !phoneControlsAvailable ? "Connect to the printer to set a temperature."
            : identityReason(heater.action(0), existing: heaterBlock?.notice == false ? heaterBlock?.text : nil)
        let heating = device.statusIsFresh && (reading.target ?? 0) > 0
        return StudioPhoneControlTile(
            title: title, compactTitle: compact ? report.shortTitle(heater) : nil, reading: current, detail: detail,
            identifier: heater.accessibilityID(extruderCount: report.extruderCount),
            spoken: (device.statusIsFresh ? "Current " : "Reported ") + current + ", " + readingStatus,
            hint: heaterBlock?.text ?? "Adjust the target temperature", blocked: blocked, selected: selected,
            select: {
                guard phoneControlsAvailable, liveReport.heaters.contains(heater) else { return }
                if let reason = stageBlock(heater, liveReport) { warning = (.temperature, reason.text); return }
                if let reason = identityReason(heater.action(0)) { warning = (.temperature, reason); return }
                selectPhoneHeater(heater)
            },
            icon: phoneHeaterIcon(heater, color: selected || heating ? StudioColor.accentIcon : StudioColor.textSecondary))
    }

    @ViewBuilder private func phoneHeaterIcon(_ heater: StudioPrintControlHeater, color: Color) -> some View {
        switch heater {
        case .nozzle:
            Path { outline in
                outline.move(to: CGPoint(x: 9, y: 3))
                outline.addLines([CGPoint(x: 9, y: 8), CGPoint(x: 5, y: 8), CGPoint(x: 5, y: 14),
                                  CGPoint(x: 8, y: 14), CGPoint(x: 11, y: 21), CGPoint(x: 13, y: 21),
                                  CGPoint(x: 16, y: 14), CGPoint(x: 19, y: 14), CGPoint(x: 19, y: 8),
                                  CGPoint(x: 15, y: 8), CGPoint(x: 15, y: 3)])
                outline.closeSubpath()
                outline.move(to: CGPoint(x: 8, y: 14))
                outline.addLine(to: CGPoint(x: 16, y: 14))
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
            .frame(width: 24, height: 24)
        case .bed:
            StudioSymbol("square.3.layers.3d", size: 23, color: color)
        case .chamber:
            StudioSymbol("cube", size: 23, color: color)
        }
    }

    /// The pad, the bed beside it, and the step under them. Locked (dimmed) while a print runs.
    private func phoneMovement(_ report: StudioPrintControlReport) -> some View {
        func reason(_ axis: StudioPrintControlAxis, _ millimetres: Int) -> String? {
            busy ? "Waiting for the printer."
                : identityReason(.jog(axis, millimetres: millimetres), existing: StudioPrintControlRules.gate(.jog(axis, millimetres: millimetres), report).reason)
        }
        func jog(_ direction: StudioJogPad.Direction) -> (axis: StudioPrintControlAxis, millimetres: Int) {
            switch direction {
            case .back: return (.y, jogStep)
            case .forward: return (.y, -jogStep)
            case .left: return (.x, -jogStep)
            case .right: return (.x, jogStep)
            }
        }
        let current = report.currentExtruderID ?? -1
        return VStack(spacing: StudioSpace.x16) {
            let movementLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: StudioSpace.x12))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 0))
            movementLayout {
                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                StudioJogPad(move: { direction in let step = jog(direction); tap(.jog(step.axis, millimetres: step.millimetres), row: .motion) },
                             home: { tap(.home, row: .motion) },
                             reason: { direction in let step = jog(direction); return reason(step.axis, step.millimetres) },
                             homeReason: busy ? "Waiting for the printer." : identityReason(.home, existing: StudioPrintControlRules.gate(.home, report).reason),
                             identifier: { direction in let step = jog(direction); return Self.jogIdentifier(step.axis, step.millimetres) },
                             homeIdentifier: "controls.jog.home", size: 176)
                if dynamicTypeSize.isAccessibilitySize {
                    phoneBedButtons(report, raiseReason: reason(.z, -jogStep), lowerReason: reason(.z, jogStep))
                } else {
                    Spacer(minLength: StudioSpace.x16)
                    StudioBedRail(raise: { tap(.jog(.z, millimetres: -jogStep), row: .motion) },
                              lower: { tap(.jog(.z, millimetres: jogStep), row: .motion) },
                              raiseReason: reason(.z, -jogStep), lowerReason: reason(.z, jogStep),
                              raiseIdentifier: Self.jogIdentifier(.z, -jogStep), lowerIdentifier: Self.jogIdentifier(.z, jogStep),
                              title: report.limits.isCoreXY ? "Bed" : "Z", height: 176)
                    Spacer(minLength: 0)
                }
            }
            let stepLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x8))
                : AnyLayout(HStackLayout(spacing: 6))
            stepLayout {
                ForEach([1, 10], id: \.self) { step in
                    Button { jogStep = step } label: {
                        Text("\(step) mm").studioPhoneFont(14, relativeTo: .body, weight: .semibold).monospacedDigit()
                            .foregroundStyle(jogStep == step ? StudioColor.surface : StudioColor.textSecondary)
                            .padding(.horizontal, 14).frame(minHeight: 32)
                            .background(jogStep == step ? StudioColor.textPrimary : StudioColor.raised, in: Capsule())
                            .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(jogStep == step ? .isSelected : [])
                    .accessibilityIdentifier("controls.jog.step.\(step)")
                }
                Menu {
                    ForEach([10, -10], id: \.self) { millimetres in
                        let action = StudioPrintControlAction.extrude(extruderID: current, millimetres: millimetres)
                        let blocked = busy ? "Waiting for the printer." : identityReason(action, existing: StudioPrintControlRules.gate(action, report).reason)
                        Button((millimetres > 0 ? "Extrude" : "Retract") + " 10 mm") { tap(action, row: .extruder) }
                            .disabled(blocked != nil)
                            .accessibilityIdentifier(millimetres > 0 ? "controls.extruder.extrude" : "controls.extruder.retract")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("Extrude / retract").studioPhoneFont(14, relativeTo: .body, weight: .semibold)
                        Image(systemName: "chevron.down").studioPhoneFont(10, relativeTo: .caption, weight: .semibold)
                    }
                    .foregroundStyle(StudioColor.textSecondary)
                    .padding(.horizontal, 14).frame(minHeight: 32)
                    .background(StudioColor.raised, in: Capsule())
                    .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                }
                .accessibilityLabel("Extrude or retract filament")
                .accessibilityIdentifier("controls.extruder.menu")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("controls.jog.step")
        }
        .padding(.top, StudioSpace.x4)
        .frame(maxWidth: .infinity)
        .opacity(report.motionLocked ? 0.35 : 1)
        .accessibilityValue(report.motionLocked ? StudioPrintControlRules.movementLockedText : homedText(report))
        .onAppear {
            let saved = UserDefaults.standard.integer(forKey: StudioPhoneSection.jogStepKey)
            if [1, 10].contains(saved) { jogStep = saved }
        }
        .onChange(of: jogStep) { _, step in UserDefaults.standard.set(step, forKey: StudioPhoneSection.jogStepKey) }
        .studioErased()
    }

    /// Large text has a full-width bed label; the two arrows keep the same guarded actions.
    private func phoneBedButtons(_ report: StudioPrintControlReport, raiseReason: String?, lowerReason: String?) -> some View {
        let title = report.limits.isCoreXY ? "Bed" : "Z"
        return VStack(spacing: StudioSpace.x8) {
            Text(title).studioPhoneFont(12, relativeTo: .caption).foregroundStyle(StudioColor.textSecondary)
            HStack(spacing: StudioSpace.x12) {
                phoneBedButton("Move the " + title.lowercased() + " up", symbol: "chevron.up", millimetres: -jogStep, reason: raiseReason)
                phoneBedButton("Move the " + title.lowercased() + " down", symbol: "chevron.down", millimetres: jogStep, reason: lowerReason)
            }
        }
        .studioErased()
    }

    private func phoneBedButton(_ title: String, symbol: String, millimetres: Int, reason: String?) -> some View {
        Button { tap(.jog(.z, millimetres: millimetres), row: .motion) } label: {
            Image(systemName: symbol).font(.system(size: 20, weight: .semibold))
                .foregroundStyle(reason == nil ? StudioColor.textPrimary : StudioColor.textDisabled)
                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .studioDisabledReason(reason)
        .accessibilityLabel(title)
        .accessibilityIdentifier(Self.jogIdentifier(.z, millimetres))
    }

    /// The air mode (where the printer has one), each fan with its percentage, and the light.
    /// The phone shares one target scale between the fan icons.
    private func phoneFans(_ report: StudioPrintControlReport) -> some View {
        let selected = selectedPhoneFan(report)
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            if report.fdmMode {
                VStack(spacing: StudioSpace.x4) {
                    phoneControlGrid(report.fans, id: \.id, columns: phoneControlColumns(report.fans.count),
                                     spacing: StudioSpace.x4) { fan in
                        phoneFanTile(fan, report, selected: fan.id == selected?.id)
                    }
                    .padding(StudioSpace.x4)
                    if let selected {
                        phoneFanEditor(selected, report)
                    }
                }
                .background(StudioColor.control.opacity(0.50), in: RoundedRectangle(cornerRadius: StudioRadius.control))
                if let duct = report.airDuct, !duct.modes.isEmpty {
                    Divider().accessibilityHidden(true)
                    phoneAirControls(duct, report)
                }
            }
        }
        .onChange(of: report.airDuct?.currentMode) { phoneFanDraft.reset() }
        .onChange(of: selected) { previous, current in
            if let current, previous?.id == current.id, current.status == .adjustable {
                phoneFanDraft.observe(reported: current.step)
            } else {
                phoneFanDraft.reset()
                if previous?.id == fanEditing, current?.id != fanEditing { fanEditing = nil }
            }
        }
        .task(id: phoneFanDraft.pending?.token) {
            guard let request = phoneFanDraft.pending else { return }
            do { try await Task.sleep(for: .seconds(request.timeoutSeconds)) } catch { return }
            phoneFanDraft.expire(request.token)
        }
    }

    private func phoneAirControls(_ duct: StudioPrintControlAirDuct, _ report: StudioPrintControlReport) -> some View {
        let shown = pendingValues.displayed(.airMode, reported: duct.currentMode) ?? duct.currentMode
        let layout = dynamicTypeSize > .xxLarge || duct.modes.count > 2
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
            : AnyLayout(HStackLayout(alignment: .top, spacing: StudioSpace.x12))
        return layout {
            VStack(alignment: .leading, spacing: StudioSpace.x2) {
                StudioSegmented("Air mode", selection: Binding(
                    get: { shown },
                    set: { mode in
                        guard mode != shown else { return }
                        phoneFanDraft.reset()
                        tap(.airDuctMode(mode), row: .fans)
                    }),
                    options: duct.modes.map { ($0.id, StudioPrintControlNames.mode($0.id)) },
                    height: 32, identifierPrefix: "controls.fan.mode",
                    isEnabled: { mode in mode == shown || phoneAirModeBlock(mode, report) == nil },
                    reason: { mode in phoneAirModeBlock(mode, report) })
                    .accessibilityHint(pendingValues.requests[.airMode] == nil ? "" : "Requested change pending")
                Text(report.isPrinting ? "Mode locked during print" : StudioPrintControlNames.modeHint(shown))
                    .studioPhoneFont(12, relativeTo: .caption).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(report.isPrinting ? "Mode locked during print" : StudioPrintControlNames.modeDescription(shown))
                    .accessibilityIdentifier("controls.fan.modeDescription")
            }
            if duct.isCooling && report.coolingFilterSupported {
                phoneFilterRow(duct, report)
            }
        }
    }

    private func phoneAirModeBlock(_ mode: Int, _ report: StudioPrintControlReport) -> String? {
        if busy { return "Waiting for the printer." }
        let action = StudioPrintControlAction.airDuctMode(mode)
        let gate = StudioPrintControlRules.gate(action, report, replacing: pendingValues.replacing(action))
        if case .notice(_, let message) = gate { return message }
        return identityReason(action, existing: gate.reason)
    }

    private func phoneFilterRow(_ duct: StudioPrintControlAirDuct, _ report: StudioPrintControlReport) -> some View {
        let filterOn = pendingValues.displayed(.filter, reported: duct.filterOn ? 1 : 0) == 1
        let action = StudioPrintControlAction.coolingFilter(on: !filterOn)
        return HStack(spacing: StudioSpace.x4) {
            Text("Air filter").studioPhoneFont(13, relativeTo: .body).foregroundStyle(StudioColor.textPrimary)
            StudioSwitch("Air filter", isOn: Binding(get: { filterOn }, set: { tap(.coolingFilter(on: $0), row: .fans) }),
                         identifier: "controls.fan.filter",
                         reason: busy || pendingValues.requests[.airMode] != nil ? "Waiting for the printer."
                             : identityReason(action, existing: StudioPrintControlRules.gate(action, report).reason))
                .accessibilityHint(pendingValues.requests[.filter] == nil ? StudioPrintControlRules.filterTip : "Requested change pending")
        }
        .frame(minHeight: StudioSize.minimumTarget)
        .help(StudioPrintControlRules.filterTip)
    }

    private func phoneFanTitle(_ fan: StudioPrintControlReport.Fan) -> String {
        switch fan.id {
        case 1: return "Part cooling"
        case 2: return "Auxiliary"
        case 6: return "Heat circulation"
        default: return fan.name
        }
    }

    private func phoneFanBlock(_ fan: StudioPrintControlReport.Fan, _ report: StudioPrintControlReport) -> String? {
        if busy || pendingValues.requests[.airMode] != nil { return "Waiting for the printer." }
        let action = StudioPrintControlAction.fan(partID: fan.id, step: fan.step)
        return identityReason(action, existing: StudioPrintControlRules.gate(action, report).reason)
    }

    private func phoneFanTile(_ fan: StudioPrintControlReport.Fan, _ report: StudioPrintControlReport,
                              selected: Bool) -> some View {
        let title = phoneFanTitle(fan)
        let shortTitle: String = switch fan.id {
        case 1: "Part"
        case 2: "Aux"
        case 6: "Circulation"
        default: title
        }
        let adjustable = fan.status == .adjustable
        let blocked = !phoneControlsAvailable ? "Connect to the printer to set a fan speed." : phoneFanBlock(fan, report)
        let running = device.statusIsFresh && fan.status != .off && fan.step > 0
        let reading = adjustable ? "\(fan.step * 10)%" : (fan.status == .off ? "Off" : "Auto")
        let symbol: String = switch fan.id {
        case 1: "fanblades.fill"
        case 2: "fan.fill"
        default: "fanblades"
        }
        let hint = adjustable ? "Adjust the fan speed" : (fan.status == .off ? "Off in the current air mode." : "The printer adjusts this fan automatically.")
        return StudioPhoneControlTile(
            title: title, compactTitle: compactPhoneControls ? shortTitle : nil,
            reading: reading, detail: nil, identifier: "controls.fan.\(fan.id).status",
            spoken: adjustable ? "\(fan.step * 10) percent" : reading, hint: hint, blocked: blocked,
            selected: selected, select: adjustable ? {
                guard phoneControlsAvailable, let actual = liveReport.fans.first(where: { $0.id == fan.id }),
                      actual.status == .adjustable, phoneFanBlock(actual, liveReport) == nil else { return }
                selectPhoneFan(actual.id)
            } : nil,
            icon: StudioSymbol(symbol, size: 24, color: selected || running ? StudioColor.accentIcon : StudioColor.textSecondary))
    }

    private func selectedPhoneFan(_ report: StudioPrintControlReport) -> StudioPrintControlReport.Fan? {
        if phoneEditIsCurrent, let fanEditing, let fan = report.fans.first(where: { $0.id == fanEditing }) { return fan }
        return report.fans.first(where: { $0.status == .adjustable }) ?? report.fans.first
    }

    private func selectPhoneFan(_ id: Int) {
        guard !phoneEditIsCurrent || fanEditing != id else { return }
        resetPhoneEditor()
        fanEditing = id
        phoneEditSession = device.activitySessionID
    }

    private func canAdjustPhoneFan(_ fan: StudioPrintControlReport.Fan, _ report: StudioPrintControlReport) -> Bool {
        phoneControlsAvailable && fan.status == .adjustable && phoneFanBlock(fan, report) == nil
    }

    private func phoneFanValue(_ fan: StudioPrintControlReport.Fan) -> Int {
        guard phoneEditIsCurrent, fanEditing == fan.id else { return fan.step * 10 }
        return Int(phoneFanDraft.displayed(reported: fan.step).rounded()) * 10
    }

    private func draftPhoneFan(_ id: Int, target: (StudioPrintControlReport.Fan) -> Int) {
        let latest = liveReport
        guard let fan = selectedPhoneFan(latest), fan.id == id, canAdjustPhoneFan(fan, latest) else { return }
        let percent = target(fan)
        selectPhoneFan(id)
        phoneFanDraft.update(Double(percent) / 10)
    }

    private func phoneFanEditor(_ fan: StudioPrintControlReport.Fan, _ report: StudioPrintControlReport) -> some View {
        let value = phoneFanValue(fan)
        let canAdjust = canAdjustPhoneFan(fan, report)
        let applied = (phoneFanDraft.pending?.step ?? fan.step) * 10
        return StudioPhoneTargetEditor(
            title: phoneFanTitle(fan), prefix: "controls.fan", unit: "%", range: 0...100, step: 10, value: value,
            canAdjust: canAdjust, canApply: canAdjust && value != applied,
            select: { percent in draftPhoneFan(fan.id) { _ in percent } },
            nudge: { direction in draftPhoneFan(fan.id) { phoneFanValue($0) + direction * 10 } },
            apply: {
                let latest = liveReport
                guard let actual = selectedPhoneFan(latest), actual.id == fan.id, canAdjustPhoneFan(actual, latest),
                      phoneEditIsCurrent, fanEditing == actual.id,
                      let step = phoneFanDraft.release(reported: actual.step, enabled: true),
                      let request = phoneFanDraft.pending else { return }
                tap(.fan(partID: actual.id, step: step), row: .fans, hasAmbiguousReport: request.hasAmbiguousReport) {
                    if !$0 { phoneFanDraft.expire(request.token) }
                }
            })
    }

    private func send(_ action: StudioPrintControlAction, row: Row, hasAmbiguousReport: Bool = false,
                      completion: ((Bool) -> Void)? = nil) {
        guard !displayOnly, device.canSendControlCommands, device.snapshot != nil,
              identityReason(action) == nil else { completion?(false); return }
        let replacing = pendingValues.replacing(action)
        let request = pendingValues.request(action, reported: StudioPrintControlPendingValues.reported(liveReport))
        if StudioPrintControlPendingValues.target(action) != nil, request == nil { return }
        outcomeRow = row
        // The note that replaced Bambu's question; the filter tip already sits beside its switch.
        let inlineNote = StudioPrintControlRules.inlineNote(action, liveReport)
        let sentNote = inlineNote == StudioPrintControlRules.filterTip ? nil : inlineNote
        note = sentNote.map { (row: row, message: $0) }
        StudioPrintControlSender.send(action, device: device, fallback: snapshot, outcome: outcomeBinding,
                                      replacing: replacing, hasAmbiguousReport: request?.hasAmbiguousReport ?? hasAmbiguousReport) { accepted in
            if !accepted, let request { pendingValues.expire(request) }
            // Nothing changed on the printer, so the note no longer applies.
            if !accepted, let sentNote, note?.message == sentNote { note = nil }
            completion?(accepted)
        }
        if let request {
            Task { @MainActor in
                do { try await Task.sleep(for: .seconds(StudioPrintControlPendingValues.timeoutSeconds)) } catch { return }
                pendingValues.expire(request)
            }
        }
    }

}

/// StudioConfirmRow with the Device page's kept identifiers (e.g. controls.confirm.home,
/// device.job.confirmStop): the same look, Cancel as the default (Esc).
struct StudioDeviceConfirmRow: View {
    let message: String
    let cancelTitle: String
    let confirmTitle: String
    let destructive: Bool
    let cancelID: String
    let confirmID: String
    let cancel: () -> Void
    let confirm: () -> Void
    @AccessibilityFocusState private var messageFocused: Bool
    /// Keyboard focus moves to Cancel so Esc reaches this row, not a focused tab bar.
    @FocusState private var cancelFocused: Bool

    init(_ message: String, cancelTitle: String, confirmTitle: String, destructive: Bool,
         cancelID: String, confirmID: String, cancel: @escaping () -> Void, confirm: @escaping () -> Void) {
        self.message = message
        self.cancelTitle = cancelTitle
        self.confirmTitle = confirmTitle
        self.destructive = destructive
        self.cancelID = cancelID
        self.confirmID = confirmID
        self.cancel = cancel
        self.confirm = confirm
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: StudioSpace.x12) { messageText; Spacer(minLength: 0); buttons }
            VStack(alignment: .leading, spacing: StudioSpace.x12) { messageText; HStack(spacing: StudioSpace.x8) { buttons } }
        }
        .padding(StudioSpace.x16)
        .background(destructive ? StudioColor.dangerSurface : StudioColor.raised, in: shape)
        .overlay(shape.strokeBorder(destructive ? StudioColor.dangerBorder : StudioColor.panelBorder, lineWidth: destructive ? 1 : 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .onKeyPress(.escape) { cancel(); return .handled }
        .studioEscapeDismisses(cancel)
        .onAppear { messageFocused = true; cancelFocused = true }
    }

    private var messageText: some View {
        Text(message).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityFocused($messageFocused)
    }

    @ViewBuilder private var buttons: some View {
        // Capsules, as in StudioConfirmRow: neutral Cancel, then the confirm.
        Button(cancelTitle, action: cancel)
            .buttonStyle(.studioSecondary)
        // Esc cancels (Cancel is the default), as the old popover did.
        .keyboardShortcut(.escape, modifiers: [])
        .focusable()
        .focused($cancelFocused)
        .onKeyPress(.escape) { cancel(); return .handled }
        .accessibilityIdentifier(cancelID)
        Button(confirmTitle, action: confirm)
            .buttonStyle(StudioCapsuleButtonStyle(kind: destructive ? .destructive : .primary))
            .accessibilityIdentifier(confirmID)
    }
}

// MARK: - Simulated printer

#if targetEnvironment(simulator)
extension StudioFilamentUIFixture {
    /// Test-printer behaviour for this feature's commands; false = not handled.
    static let printControlFixture: FeatureHandler = { fixture, envelope, command, fields, reply in
        StudioPrintControlSimulator.handle(fixture, envelope: envelope, command: command, fields: fields, reply: &reply)
    }
}

/// How the simulated H2C answers this panel: its report changes the way a
/// printer's would (job state, set points, speed level, light, fans, homing),
/// then temperatures move towards their targets. Synthetic values only.
@MainActor enum StudioPrintControlSimulator {
    private static var thermal: Task<Void, Never>?

    static func handle(_ fixture: StudioFilamentUIFixture, envelope: String, command: String,
                       fields: [String: Any], reply: inout [String: Any]) -> Bool {
        guard StudioPrintControlCommand.routes.contains(envelope + "." + command) else { return false }
        var report = fixture.report
        var heats = false
        let state = report["gcode_state"] as? String ?? "IDLE"
        func refuse(_ reason: String) { reply["result"] = "fail"; reply["reason"] = reason }
        switch command {
        case "pause", "resume", "stop":
            // The error dialog's resume / stop carry err, job_id and param "reserve".
            guard fields["param"] as? String == "", fields["err"] == nil else { return false }
            switch command {
            case "pause":
                if state == "RUNNING" { report["gcode_state"] = "PAUSE" } else { refuse("The printer is not printing.") }
            case "resume":
                if state == "PAUSE" { report["gcode_state"] = "RUNNING" } else { refuse("The print is not paused.") }
            default:
                if ["RUNNING", "PAUSE", "PREPARE"].contains(state) { report["gcode_state"] = "FAILED" }
                else { refuse("The printer is not printing.") }
            }
        case "print_speed":
            guard let level = (fields["param"] as? String).flatMap({ Int($0) }), (1...4).contains(level) else {
                refuse("Unknown speed level."); break
            }
            report["spd_lvl"] = level
            report["spd_mag"] = [50, 100, 124, 166][level - 1]
            setCFG(&report, offset: 8, count: 3, value: level)
        case "set_nozzle_temp":
            guard let id = int(fields["extruder_index"]), let target = int(fields["target_temp"]) else { refuse("Missing values."); break }
            editExtruder(&report, id: id) { $0["temp"] = (int($0["temp"]) ?? 0) & 0xFFFF | (target << 16) }
            heats = true
        case "set_bed_temp":
            guard let target = int(fields["temp"]) else { refuse("Missing values."); break }
            setBedTarget(&report, target); heats = true
        case "set_ctt":
            guard let value = int(fields["ctt_val"]) else { refuse("Missing values."); break }
            // Below 40 °C the printer does not control the chamber and sets the target to 0.
            if value > 0 && value < 40 { reply["errno"] = -4 }
            let target = value > 0 && value < 40 ? 0 : value
            setChamberTarget(&report, target)
            if target >= 40 { editAirDuct(&report) { $0["modeCur"] = 1 } }
            heats = true
        case "ledctrl":
            guard envelope == "system", let node = fields["led_node"] as? String,
                  let mode = fields["led_mode"] as? String, mode == "on" || mode == "off" else { refuse("Unknown light."); break }
            var lights = report["lights_report"] as? [[String: Any]] ?? []
            if let index = lights.firstIndex(where: { $0["node"] as? String == node }) { lights[index]["mode"] = mode }
            else { lights.append(["node": node, "mode": mode]) }
            report["lights_report"] = lights
            if node == "chamber_light" { setCFG(&report, offset: 7, count: 1, value: mode == "on" ? 1 : 0) }
        case "set_fan":
            guard let index = int(fields["fan_index"]), let speed = int(fields["speed"]),
                  editAirDuct(&report, { duct in
                      var parts = duct["parts"] as? [[String: Any]] ?? []
                      for part in parts.indices where ((int(parts[part]["id"]) ?? 0) >> 4) & 0xFF == index {
                          parts[part]["state"] = (int(parts[part]["state"]) ?? 0) & ~0xFF | min(100, max(0, speed))
                      }
                      duct["parts"] = parts
                  }) else { refuse("No air duct is reported."); break }
        case "set_airduct":
            guard let mode = int(fields["modeId"]), editAirDuct(&report, { duct in
                duct["modeCur"] = mode
                if let submode = int(fields["submode"]), submode >= 0 { duct["subMode"] = submode }
            }) else { refuse("No air duct is reported."); break }
        case "back_to_center":
            report["home_flag"] = (int(report["home_flag"]) ?? 0) | 7
        case "xyz_ctrl", "set_extrusion_length":
            break // Accepted; position and filament movement are not reported.
        case "gcode_line":
            guard let param = fields["param"] as? String, let applied = applyGcode(param, &report) else { return false }
            heats = applied
        default:
            return false
        }
        fixture.report = report
        if heats && reply["result"] as? String != "fail" { startThermal(fixture) }
        return true
    }

    private static func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }

    private static func setCFG(_ report: inout [String: Any], offset: Int, count: Int, value: Int) {
        var cfg = UInt64(report["cfg"] as? String ?? "0", radix: 16) ?? 0
        let mask = ((UInt64(1) << UInt64(count)) - 1) << UInt64(offset)
        cfg = (cfg & ~mask) | ((UInt64(value) << UInt64(offset)) & mask)
        report["cfg"] = String(cfg, radix: 16)
    }

    private static func editExtruder(_ report: inout [String: Any], id: Int, _ edit: (inout [String: Any]) -> Void) {
        var device = report["device"] as? [String: Any] ?? [:]
        var extruder = device["extruder"] as? [String: Any] ?? [:]
        var info = extruder["info"] as? [[String: Any]] ?? []
        guard let index = info.firstIndex(where: { int($0["id"]) == id }) else { return }
        edit(&info[index])
        extruder["info"] = info; device["extruder"] = extruder; report["device"] = device
    }

    @discardableResult
    private static func editAirDuct(_ report: inout [String: Any], _ edit: (inout [String: Any]) -> Void) -> Bool {
        var device = report["device"] as? [String: Any] ?? [:]
        guard var duct = device["airduct"] as? [String: Any] else { return false }
        edit(&duct)
        device["airduct"] = duct; report["device"] = device
        return true
    }

    private static func setBedTarget(_ report: inout [String: Any], _ target: Int) {
        var device = report["device"] as? [String: Any] ?? [:]
        if let packed = int(device["bed_temp"]) {
            device["bed_temp"] = packed & 0xFFFF | (target << 16); report["device"] = device
        } else {
            report["bed_target_temper"] = target
        }
    }

    private static func setChamberTarget(_ report: inout [String: Any], _ target: Int) {
        var device = report["device"] as? [String: Any] ?? [:]
        if var ctc = device["ctc"] as? [String: Any], var info = ctc["info"] as? [String: Any], let packed = int(info["temp"]) {
            info["temp"] = packed & 0xFFFF | (target << 16)
            ctc["info"] = info; device["ctc"] = ctc; report["device"] = device
        } else {
            report["ctt"] = target
        }
    }

    /// The G-code fallbacks this panel sends; nil for anything else. Returns whether a heater changed.
    private static func applyGcode(_ text: String, _ report: inout [String: Any]) -> Bool? {
        if text.contains("M1002 push_ref_mode") || text.hasPrefix("M83 \nG0 E") { return false }
        var heats = false
        for line in text.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
            if line.hasPrefix("M140 S"), let target = Int(line.dropFirst(6)) {
                setBedTarget(&report, target); heats = true
            } else if line.hasPrefix("M104 S"), let target = Int(line.dropFirst(6)) {
                editExtruder(&report, id: 0) { $0["temp"] = (int($0["temp"]) ?? 0) & 0xFFFF | (target << 16) }
                heats = true
            } else if line.hasPrefix("G28") {
                report["home_flag"] = (int(report["home_flag"]) ?? 0) | (line == "G28 X" ? 1 : 7)
            } else if line.hasPrefix("M106 P") {
                let parts = line.dropFirst(6).split(separator: " ")
                guard parts.count == 2, let fan = Int(parts[0]), (1...3).contains(fan), parts[1].hasPrefix("S"),
                      let value = Int(parts[1].dropFirst()) else { return nil }
                let shift = (fan - 1) * 8
                let gear = int(report["fan_gear"]) ?? 0
                report["fan_gear"] = gear & ~(0xFF << shift) | (min(255, max(0, value)) << shift)
            } else {
                return nil
            }
        }
        return heats
    }

    private static func startThermal(_ fixture: StudioFilamentUIFixture) {
        thermal?.cancel()
        thermal = Task { @MainActor in
            for _ in 0..<120 {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                var report = fixture.report
                guard stepTemperatures(&report) else { return }
                fixture.report = report
                fixture.publish()
            }
        }
    }

    /// Half a second of heating or cooling towards each target (room temperature when off).
    /// False once everything has settled.
    static func stepTemperatures(_ report: inout [String: Any]) -> Bool {
        var moved = false
        func approach(_ current: Int, _ target: Int, room: Int, rate: Int) -> Int {
            let goal = target > 0 ? target : room
            guard current != goal else { return current }
            moved = true
            return current < goal ? min(goal, current + rate) : max(goal, current - rate)
        }
        var device = report["device"] as? [String: Any] ?? [:]
        if var extruder = device["extruder"] as? [String: Any], var info = extruder["info"] as? [[String: Any]] {
            for index in info.indices {
                let packed = int(info[index]["temp"]) ?? 0
                let target = (packed >> 16) & 0xFFFF
                info[index]["temp"] = approach(packed & 0xFFFF, target, room: 26, rate: 15) | (target << 16)
            }
            extruder["info"] = info; device["extruder"] = extruder
        }
        if let packed = int(device["bed_temp"]) {
            let target = (packed >> 16) & 0xFFFF
            device["bed_temp"] = approach(packed & 0xFFFF, target, room: 24, rate: 4) | (target << 16)
        } else if let current = int(report["bed_temper"]) {
            report["bed_temper"] = approach(current, int(report["bed_target_temper"]) ?? 0, room: 24, rate: 4)
        }
        if var ctc = device["ctc"] as? [String: Any], var info = ctc["info"] as? [String: Any], let packed = int(info["temp"]) {
            let target = (packed >> 16) & 0xFFFF
            info["temp"] = approach(packed & 0xFFFF, target, room: 26, rate: 1) | (target << 16)
            ctc["info"] = info; device["ctc"] = ctc
        } else if let current = int(report["chamber_temper"]) {
            report["chamber_temper"] = approach(current, int(report["ctt"]) ?? 0, room: 26, rate: 1)
        }
        if report["device"] != nil { report["device"] = device }
        return moved
    }
}
#endif

/// The front of the printer is a fixed map. The adjacent readings are the
/// accessible controls; the same supported parts can be tapped on the drawing.
private struct StudioPrinterTemperatureOutline: View {
    let leftNozzle: Bool
    let rightNozzle: Bool
    let singleNozzle: Bool
    let hasChamber: Bool
    let canEdit: Bool
    let open: (StudioPrintControlHeater) -> Void

    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                let edge = StudioColor.textTertiary
                let frame = CGRect(x: size.width * 0.12, y: 8, width: size.width * 0.76, height: size.height - 16)
                let corner = Path(roundedRect: frame, cornerRadius: 9)
                context.stroke(corner, with: .color(edge), lineWidth: 1.25)
                context.stroke(line([(0.21, 0.32), (0.79, 0.32)], in: size), with: .color(edge), lineWidth: 1.25)
                context.stroke(line([(0.26, 0.75), (0.32, 0.68), (0.68, 0.68), (0.74, 0.75), (0.26, 0.75)], in: size),
                               with: .color(edge), lineWidth: 1.25)
                if leftNozzle { context.stroke(nozzle(at: 0.37, size: size), with: .color(edge), lineWidth: 1.5) }
                if rightNozzle { context.stroke(nozzle(at: singleNozzle ? 0.50 : 0.63, size: size), with: .color(edge), lineWidth: 1.5) }
                if hasChamber { context.stroke(line([(0.79, 0.55), (0.79, 0.71)], in: size), with: .color(edge), lineWidth: 3) }
            }
            .contentShape(Rectangle())
            .onTapGesture { point in
                guard let heater = heater(at: point, in: geometry.size) else { return }
                open(heater)
            }
        }
        .allowsHitTesting(canEdit)
        .accessibilityHidden(true)
    }

    private func heater(at point: CGPoint, in size: CGSize) -> StudioPrintControlHeater? {
        guard size.width > 0, size.height > 0 else { return nil }
        let x = point.x / size.width, y = point.y / size.height
        if (0.22...0.78).contains(x) && (0.27...0.51).contains(y) {
            if singleNozzle { return rightNozzle ? .nozzle(0) : nil }
            if x < 0.5, leftNozzle { return .nozzle(1) }
            if x >= 0.5, rightNozzle { return .nozzle(0) }
            return nil
        }
        if (0.24...0.76).contains(x) && (0.62...0.81).contains(y) { return .bed }
        return hasChamber && (0.74...0.88).contains(x) && (0.51...0.76).contains(y) ? .chamber : nil
    }

    private func nozzle(at x: CGFloat, size: CGSize) -> Path {
        line([(x - 0.055, 0.32), (x - 0.055, 0.45), (x, 0.5), (x + 0.055, 0.45), (x + 0.055, 0.32)], in: size)
    }

    private func line(_ points: [(CGFloat, CGFloat)], in size: CGSize) -> Path {
        Path { path in
            guard let first = points.first else { return }
            path.move(to: CGPoint(x: first.0 * size.width, y: first.1 * size.height))
            for point in points.dropFirst() {
                path.addLine(to: CGPoint(x: point.0 * size.width, y: point.1 * size.height))
            }
        }
    }
}
