import Combine
import SwiftUI

// Bambu Studio's Hotends page for the H2C (spec 04: wgtDeviceNozzleRack,
// wgtDeviceNozzleRackUpdate, DevNozzleRack(Ctrl), DevExtderSystem): the two
// toolhead hotends and the active extruder, the induction hotend rack (Row A
// holds positions 1, 3, 5; Row B holds 2, 4, 6) with raise / homing, Read All
// and per-hotend read, and Hotends Info.
//
// Every command here moves hardware: the toolhead and its extruder-switch
// mechanism, or the rack. Each tap asks first, every time, saying what will
// move. One command at a time, never retried, and nothing is called done until
// the printer's report shows it. Physical extruder IDs: 0 = right, 1 = left.
// holder_nozzle_refresh is Bambu's hotend READ (the toolhead picks each hotend
// up to read it and puts it back); it changes no firmware. Never sent:
// nozzle_info_confirm (marks unread hotend data as trusted) and wtm_upgrade
// (hotend firmware). refresh_nozzle belongs to Printer Parts / the error
// dialog and is not offered on the H2C.

// MARK: - Commands

/// One hotend command, by what it does. Extruder IDs are physical (0 right, 1 left).
enum StudioHotendAction: Hashable, Sendable {
    case selectExtruder(Int)
    case raiseRow(StudioHotendReport.RackRow)
    case homeRack
    case readAll
    /// Rack index 0...5 (rack position 1...6).
    case readHotend(rackIndex: Int)
    case retrySwitch
    case quitSwitch
}

/// The exact JSON Bambu Studio publishes (DevCtrl.cpp, DevNozzleRackCtrl.cpp,
/// DeviceManager.cpp command_ams_control). The store adds sequence_id.
enum StudioHotendCommand {
    /// "envelope.command" routes this feature may publish (StudioMQTTCodec.appCommandRoutes).
    static let routes: Set<String> = [
        "print.select_extruder", "print.nozzle_holder_ctrl", "print.holder_nozzle_refresh", "print.ams_control",
    ]
    static let envelope = "print"
    /// Hotend commands in Bambu Studio that this app never sends.
    static let neverSent: Set<String> = ["print.nozzle_info_confirm", "upgrade.wtm_upgrade"]
    /// holder_nozzle_refresh id for "every hotend" (0xFF).
    static let readAllID = 255

    static func fields(_ action: StudioHotendAction) -> [String: Any]? {
        switch action {
        case .selectExtruder(let id):
            // C1: {"print":{"command":"select_extruder","extruder_index":<0|1>}}
            guard id == 0 || id == 1 else { return nil }
            return ["command": "select_extruder", "extruder_index": id]
        case .raiseRow(let row):
            // C6: action 1 raises Row A, 2 raises Row B.
            return ["command": "nozzle_holder_ctrl", "action": row.rawValue]
        case .homeRack:
            return ["command": "nozzle_holder_ctrl", "action": 0]
        case .readAll:
            // C7: id 255 reads every hotend.
            return ["command": "holder_nozzle_refresh", "id": readAllID]
        case .readHotend(let index):
            // C7 per hotend: id = rack index + 16 (0x10...0x15). Never the
            // toolhead row (Bambu's "R" row would send id 15).
            guard (0...5).contains(index) else { return nil }
            return ["command": "holder_nozzle_refresh", "id": index + 16]
        case .retrySwitch:
            // C5 (CtrlRetrySwitching): resume the failed switch.
            return ["command": "ams_control", "param": "resume"]
        case .quitSwitch:
            // C5 (CtrlQuitSwitching): abort it.
            return ["command": "ams_control", "param": "abort"]
        }
    }

    static func route(_ action: StudioHotendAction) -> String? {
        (fields(action)?["command"] as? String).map { envelope + "." + $0 }
    }

    /// The command exists and this feature may publish it.
    static func isRouted(_ action: StudioHotendAction) -> Bool {
        route(action).map { routes.contains($0) } ?? false
    }
}

// MARK: - Report

/// The hotend, extruder and rack fields of the merged push_status report
/// (DevNozzleSystem::ParseV2_0, DevNozzleRack::ParseRackInfoV1_0,
/// DevExtderSystem::ParseV2_0), plus the printer state the rules need.
struct StudioHotendReport: Equatable, Sendable {
    /// DevNozzle: IsEmpty (no entry), IsNormal, IsAbnormal, IsUnknown (stat bits 1-2).
    enum Condition: Equatable, Sendable { case empty, normal, abnormal, unknown }
    /// device.extruder.state bits 12-14 (DevExtderSwitchState).
    enum SwitchState: Int, Equatable, Sendable { case idle = 0, busy = 1, switching = 2, failed = 3 }
    /// device.holder.stat; absent or out of range is unknown (-1).
    enum RackState: Int, Equatable, Sendable {
        case unknown = -1, idle = 0, hotendCentre, toolheadCentre, calibrating, cuttingMaterial,
             unlockingHotend, liftingRack, placingHotend, pickingHotend, lockingHotend
    }
    /// device.holder.pos; absent or out of range is unknown (0).
    enum RackPosition: Int, Equatable, Sendable { case unknown = 0, rowATop = 1, rowBTop = 2, centre = 3 }

    /// The rack's two rows. The raw value is nozzle_holder_ctrl's action.
    enum RackRow: Int, Hashable, Sendable, CaseIterable {
        case a = 1, b = 2
        var title: String { self == .a ? "Row A" : "Row B" }
        /// wgtDeviceNozzleRack: Row A holds rack indices 0, 2, 4; Row B 1, 3, 5.
        var rackIndices: [Int] { self == .a ? [0, 2, 4] : [1, 3, 5] }
        var positions: String { rackIndices.map { String($0 + 1) }.joined(separator: ", ") }
        var raisedPosition: RackPosition { self == .a ? .rowATop : .rowBTop }
        var tag: String { self == .a ? "a" : "b" }
    }

    struct Hotend: Equatable, Sendable, Identifiable {
        let nozzle: StudioPrinterNozzle
        /// p_t: seconds printed with this hotend.
        let printSeconds: Int?

        /// device.nozzle.info[].id: 0 / 1 toolhead (right / left), 16...21 rack positions 1...6.
        var id: Int { nozzle.id ?? -1 }
        var onRack: Bool { id >> 4 == 1 }
        var index: Int { id & 0xF }
        /// A missing stat is 0: normal and reliable (DevNozzleSystem.h).
        var status: Int { nozzle.status ?? 0 }
        var condition: Condition {
            switch (status >> 1) & 3 {
            case 0: return .normal
            case 1: return .abnormal
            case 2: return .unknown
            default: return .unknown
            }
        }
        /// stat bit 0 clear (IsInfoReliable).
        var isReliable: Bool { status & 1 == 0 }
        /// "R", "L" or the rack position "1"..."6".
        var label: String { onRack ? String(index + 1) : (index == 0 ? "R" : "L") }
        /// "%.1f mm" for Bambu's sizes; any other reported size as reported.
        var diameterText: String {
            guard let diameter = nozzle.diameter else { return "Unknown" }
            if [0.2, 0.4, 0.6, 0.8].contains(where: { abs($0 - diameter) < 0.001 }) {
                return String(format: "%.1f mm", diameter)
            }
            // Other sizes as reported, up to three decimals (0.25 stays 0.25).
            return String(format: "%g", (diameter * 1000).rounded() / 1000) + " mm"
        }
        var flowText: String { nozzle.flowName ?? "Unknown" }
        /// GetNozzleTypeStr: the hotend's material.
        var typeText: String { nozzle.materialName ?? "Unknown" }
        var filamentID: String? { nozzle.filamentID.flatMap { $0.isEmpty ? nil : $0 } }
        /// color_m as "#RRGGBB[AA]", or nil.
        var colorHex: String? { nozzle.color.flatMap(StudioPrinterSync.normalizedColor) }
        var wearText: String? { nozzle.wear.map(StudioDevicePresentation.number) }
        var usedTimeText: String? { StudioHotendReport.usedTime(printSeconds) }
        /// The rack tile's first line (wgtDeviceNozzleRackNozzleItem::Update).
        var tileTitle: String {
            switch condition {
            case .empty: return "Empty"
            case .normal: return diameterText
            case .abnormal: return "Error"
            case .unknown: return "Unknown"
            }
        }
        var tileDetail: String? { condition == .normal ? flowText : nil }
    }

    struct ExtruderInfo: Equatable, Sendable {
        /// info bit 3 (HasNozzleInstalled).
        var hotendInstalled: Bool?
        /// info bit 1 (HasFilamentInExt).
        var hasFilament: Bool?
    }

    /// One Hotends Info row: "R", "L", then rack positions "1"..."6".
    struct InfoRow: Equatable, Sendable, Identifiable {
        let id: String
        let title: String
        /// "Right", "Left", "Rack" (or "Toolhead" on a single-extruder printer).
        let shortTitle: String
        let hotend: Hotend?
        let rackIndex: Int?
        /// get_version sw_ver of wtm (R) or wtm/16...21 (rack).
        let version: String?
    }

    /// The rows' order and state (wgtDeviceNozzleRackPos / UpdateNozzleItems).
    struct RowLayout: Equatable, Sendable {
        enum Status: Equatable, Sendable { case idle, running, notReported }
        let top: RackRow
        let bottom: RackRow
        let raised: RackRow?
        let status: Status
        /// Bambu shows a raise arrow on each row that isn't raised, only while the rack is idle.
        func showsRaise(_ row: RackRow) -> Bool { status == .idle && row != raised }
    }

    // fun bit 60: the printer has a hotend rack.
    var rackSupported = false
    var extruderCount = 0
    /// state bits 4-7; nil while switching (0xF) or not reported.
    var currentExtruder: Int?
    /// state bits 4-7 are 0xF: the extruder is changing.
    var currentIsChanging = false
    var targetExtruder: Int?
    var switchState: SwitchState?
    /// state bit 19.
    var busyLoading = false
    var extruders: [Int: ExtruderInfo] = [:]
    /// Toolhead hotends by physical extruder ID (0 right, 1 left).
    var toolhead: [Int: Hotend] = [:]
    /// Rack hotends by rack index 0...5; a missing index is an empty position.
    var rack: [Int: Hotend] = [:]
    /// device.nozzle.state bits 0-3 (1: refresh_nozzle running), 4-7 reading count, 8-11 reading index.
    var nozzleState = 0
    var readingCount = 0
    var readingIndex = 0
    var rackState: RackState = .unknown
    var rackPosition: RackPosition = .unknown
    /// device.holder.info: -1 unknown, 0 not set up, 1 set up.
    var rackSetup: Int?
    var gcodeState: String?
    /// ams_status bits 8-15 == 1 (FILAMENT_CHANGE).
    var filamentChanging = false
    /// upgrade_state display "in progress" (MachineObject::is_in_upgrading).
    var upgrading = false
    /// device.type bit 0 (new protocol only).
    var fdmMode = true
    var resumeBlockedOnPrinter = false
    /// get_version sw_ver by module name.
    var versions: [String: String] = [:]
    /// Names for residual filament IDs, from the spools that report the same ID.
    var filamentNames: [String: String] = [:]

    init() {}

    init(_ snapshot: StudioPrinterSnapshot) {
        let tree = snapshot.reportTree
        let device = tree["device"]?.object ?? [:]
        rackSupported = snapshot.reportedFlags["fun"].flatMap { StudioFlagBits.hex($0, bit: 60) } == true
        extruderCount = snapshot.physicalExtruderCount ?? snapshot.extruders.count
        if extruderCount <= 1 {
            currentExtruder = 0
        } else if let packed = snapshot.extruderState {
            let current = Int((packed >> 4) & 0xF)
            currentIsChanging = current == 0xF
            currentExtruder = currentIsChanging ? nil : current
            let target = Int((packed >> 8) & 0xF)
            targetExtruder = target == 0xF ? nil : target
            switchState = SwitchState(rawValue: Int((packed >> 12) & 0x7))
            busyLoading = (packed >> 19) & 1 == 1
        }
        for extruder in snapshot.extruders {
            guard let id = extruder.id else { continue }
            let info = extruder.rawInfo.flatMap { UInt64($0) }
            extruders[id] = ExtruderInfo(hotendInstalled: info.map { ($0 >> 3) & 1 == 1 },
                                         hasFilament: info.map { ($0 >> 1) & 1 == 1 })
        }

        let nozzle = device["nozzle"]?.object ?? [:]
        var printTimes: [Int: Int] = [:]
        for case let .object(entry) in nozzle["info"]?.array ?? [] {
            if let id = entry["id"]?.nonnegativeInteger, let seconds = entry["p_t"]?.integer { printTimes[id] = seconds }
        }
        // Later entries replace earlier ones, as in Bambu's maps.
        for item in snapshot.nozzles {
            guard let id = item.id, id <= 0xFF else { continue }
            let hotend = Hotend(nozzle: item, printSeconds: printTimes[id])
            if id >> 4 == 1, (0...5).contains(id & 0xF) { rack[id & 0xF] = hotend }
            else if id == 0 || id == 1 { toolhead[id] = hotend }
        }
        if let state = nozzle["state"] {
            nozzleState = state.bits(0, 4).map { Int($0) } ?? 0
            readingCount = state.bits(4, 4).map { Int($0) } ?? 0
            readingIndex = state.bits(8, 4).map { Int($0) } ?? 0
        }
        let holder = device["holder"]?.object
        let stat = holder?["stat"]?.integer ?? -1
        rackState = RackState(rawValue: (-1...9).contains(stat) ? stat : -1) ?? .unknown
        let position = holder?["pos"]?.integer ?? 0
        rackPosition = RackPosition(rawValue: (0...3).contains(position) ? position : 0) ?? .unknown
        rackSetup = holder?["info"]?.integer

        gcodeState = snapshot.state
        filamentChanging = snapshot.amsStatus.map { ($0 & 0xFF00) >> 8 == 1 } ?? false
        upgrading = StudioFirmwareUpgradeState(report: tree).isUpdating
        fdmMode = snapshot.deviceMode.flatMap { Int($0) }.map { $0 & 1 == 1 } ?? true
        resumeBlockedOnPrinter = snapshot.resumeBlockedOnPrinter
        versions = snapshot.firmwareModules
        let spools = snapshot.ams.flatMap(\.trays) + snapshot.externalSpools
        for hotend in Array(toolhead.values) + Array(rack.values) {
            guard let id = hotend.filamentID, filamentNames[id] == nil,
                  let tray = spools.first(where: { $0.filamentID == id }) else { continue }
            if let name = tray.subBrand ?? tray.material.flatMap({ $0.isEmpty ? nil : $0 }) { filamentNames[id] = name }
        }
    }

    // MARK: Derived state

    static let printingStates: Set<String> = ["RUNNING", "PAUSE", "PREPARE", "SLICING"]
    /// MachineObject::is_in_printing (a paused print counts).
    var isPrinting: Bool { Self.printingStates.contains(gcodeState ?? "") }
    var isPaused: Bool { gcodeState == "PAUSE" }
    /// reading_count > 0: the printer is reading hotends.
    var isReading: Bool { readingCount > 0 }
    /// The rack reports an activity other than idle.
    var rackMoving: Bool { rackState.rawValue > 0 }
    /// Mid-switch: current extruder 0xF, or a busy / switching state.
    var extruderSwitching: Bool { currentIsChanging || switchState == .switching || switchState == .busy }
    /// CtrlCanReadAll rule 3: a rack hotend, or the right toolhead hotend, is reported.
    var hasHotendToRead: Bool { !rack.isEmpty || toolhead[0] != nil }
    /// IsRackMaximumInstalled: the right toolhead and all six positions hold hotends.
    var rackFull: Bool { toolhead[0] != nil && (0...5).allSatisfy { rack[$0] != nil } }

    func condition(rackIndex: Int) -> Condition { rack[rackIndex]?.condition ?? .empty }

    var infoRows: [InfoRow] {
        let dual = extruderCount >= 2 || toolhead[1] != nil
        var rows = [InfoRow(id: "R", title: dual ? "Right toolhead" : "Toolhead", shortTitle: dual ? "Right" : "Toolhead",
                            hotend: toolhead[0], rackIndex: nil, version: versions["wtm"])]
        if dual {
            // Bambu's dialog has no left row and no left firmware module.
            rows.append(InfoRow(id: "L", title: "Left toolhead", shortTitle: "Left", hotend: toolhead[1], rackIndex: nil, version: nil))
        }
        if rackSupported || !rack.isEmpty {
            rows += (0...5).map {
                InfoRow(id: String($0 + 1), title: "Rack position \($0 + 1)", shortTitle: "Rack", hotend: rack[$0], rackIndex: $0,
                        version: versions["wtm/\($0 + 16)"])
            }
        }
        return rows
    }

    var rowLayout: RowLayout {
        if isReading || rackMoving { return RowLayout(top: .a, bottom: .b, raised: nil, status: .running) }
        if rackState == .unknown { return RowLayout(top: .a, bottom: .b, raised: nil, status: .notReported) }
        switch rackPosition {
        case .rowATop: return RowLayout(top: .a, bottom: .b, raised: .a, status: .idle)
        case .rowBTop: return RowLayout(top: .b, bottom: .a, raised: .b, status: .idle)
        case .unknown, .centre: return RowLayout(top: .a, bottom: .b, raised: nil, status: .idle)
        }
    }

    /// Shown for a residual filament ID no spool reports: the ID itself (e.g. a
    /// user preset's "Pf5f54b4") means nothing to the owner.
    static let unknownFilament = "Unknown filament"

    /// "Name" for a residual filament ID, else "Unknown filament".
    func filamentText(_ hotend: Hotend?) -> String? {
        guard let id = hotend?.filamentID else { return nil }
        return filamentNames[id] ?? Self.unknownFilament
    }

    /// Hotends Info "Used Time": under a minute "0 h", under an hour minutes, else whole hours.
    static func usedTime(_ seconds: Int?) -> String? {
        guard let seconds, seconds >= 0 else { return nil }
        if seconds < 60 { return "0 h" }
        if seconds >= 3600 { return "\(seconds / 3600) h" }
        return "\(seconds / 60) min"
    }

    static func sideName(_ extruderID: Int) -> String { extruderID == 1 ? "left" : "right" }
}

// MARK: - Rules

enum StudioHotendGate: Equatable, Sendable {
    case confirm
    case disabled(String)
    var isEnabled: Bool { self == .confirm }
    var reason: String? { if case .disabled(let reason) = self { return reason }; return nil }
}

/// A confirmation that says what will move.
struct StudioHotendPrompt: Equatable, Sendable {
    let title: String
    let message: String
    let confirm: String
}

enum StudioHotendRules {
    static let notConnectedText = "Connect to the printer to switch extruders, move the rack or read hotends."
    static let busyText = "Waiting for the printer to answer the last command."
    static let upgradingText = "Not available while the printer is updating."
    static let filamentText = "Not available while filament is loading or unloading."
    static let handsText = "Keep your hands away from the chamber."

    /// What tapping `action` does now. Bambu's rules (StatusPanel::on_nozzle_selected,
    /// DevNozzleRack::CtrlCanReadAll, the Retry / Quit rules), plus: no rack motion
    /// while printing or updating, nothing outside 3D printing mode, and never a
    /// switch to the extruder that is already active.
    static func gate(_ action: StudioHotendAction, _ report: StudioHotendReport,
                     connected: Bool, busy: Bool) -> StudioHotendGate {
        guard StudioHotendCommand.isRouted(action) else { return .disabled("This app doesn't send this command.") }
        guard connected else { return .disabled(notConnectedText) }
        guard !busy else { return .disabled(busyText) }
        switch action {
        case .selectExtruder(let target):
            guard report.extruderCount >= 2 else { return .disabled("This printer has one extruder.") }
            if report.isPrinting && !report.isPaused {
                return .disabled("The printer is busy with a print. Pause it to switch extruders.")
            }
            if report.filamentChanging || report.busyLoading { return .disabled(filamentText) }
            if !report.fdmMode { return .disabled("Extruders can only be switched in 3D printing mode.") }
            if report.upgrading { return .disabled(upgradingText) }
            if report.switchState == .failed { return .disabled("The last extruder switch failed. Retry or quit it first.") }
            if report.extruderSwitching { return .disabled("The extruder is switching.") }
            guard let current = report.currentExtruder else {
                return .disabled("The printer hasn't reported which extruder is active.")
            }
            if current == target {
                return .disabled("The \(StudioHotendReport.sideName(target)) extruder is already active.")
            }
            return .confirm
        case .raiseRow(let row):
            if let reason = rackBlock(report, allowUnknownState: false) { return .disabled(reason) }
            if report.rackPosition == row.raisedPosition { return .disabled("\(row.title) is already raised.") }
            return .confirm
        case .homeRack:
            if let reason = rackBlock(report, allowUnknownState: true) { return .disabled(reason) }
            return .confirm
        case .readAll:
            if let reason = rackBlock(report, allowUnknownState: false) { return .disabled(reason) }
            guard report.hasHotendToRead else { return .disabled("No hotend is reported on the toolhead or the rack.") }
            return .confirm
        case .readHotend(let index):
            if let reason = rackBlock(report, allowUnknownState: false) { return .disabled(reason) }
            guard report.condition(rackIndex: index) == .unknown else {
                return .disabled("Only a hotend the printer reports as Unknown is read on its own. Use Read All.")
            }
            return .confirm
        case .retrySwitch:
            guard report.switchState == .failed else { return .disabled("No failed extruder switch is reported.") }
            if report.resumeBlockedOnPrinter { return .disabled(StudioPrinterSnapshot.resumeOnPrinterText) }
            return .confirm
        case .quitSwitch:
            guard report.switchState == .failed else { return .disabled("No failed extruder switch is reported.") }
            // Bambu shows Quit only when no print is running or paused.
            if report.isPrinting { return .disabled("Quit isn't available during a print. Use Retry, or stop the print first.") }
            return .confirm
        }
    }

    /// CtrlCanReadAll's printer-state rules, also applied to raising and homing.
    private static func rackBlock(_ report: StudioHotendReport, allowUnknownState: Bool) -> String? {
        // The print comes first: it's the reason the owner can act on.
        if report.isPrinting { return "The rack can't be used while a print is running or paused." }
        guard report.rackSupported else { return "This printer doesn't report rack controls." }
        if report.upgrading { return upgradingText }
        if report.filamentChanging || report.busyLoading { return filamentText }
        if !report.fdmMode { return "The rack can only be used in 3D printing mode." }
        if report.isReading { return "The printer is reading the hotends." }
        if report.rackMoving { return "The rack is moving. Wait until it stops." }
        if report.rackState == .unknown && !allowUnknownState { return "The printer hasn't reported what the rack is doing." }
        return nil
    }

    /// Asked on every tap; never remembered.
    static func prompt(_ action: StudioHotendAction, _ report: StudioHotendReport) -> StudioHotendPrompt {
        let parked = "Parked hotends can still be hot."
        switch action {
        case .selectExtruder(let target):
            let side = StudioHotendReport.sideName(target)
            var message = "The toolhead's extruder-switch mechanism will move to make the \(side) extruder active, and filament may be retracted or fed. " + handsText
            if report.isPaused { message += " A print is paused on this printer." }
            return .init(title: "Switch to the \(side) extruder?", message: message, confirm: "Switch")
        case .raiseRow(let row):
            return .init(title: "Raise \(row.title)?",
                         message: "The hotend rack will move to raise \(row.title) (positions \(row.positions)), and the toolhead may move. " + handsText,
                         confirm: "Raise")
        case .homeRack:
            return .init(title: "Home the hotend rack?",
                         message: "The hotend rack and the toolhead will move to their home positions. " + handsText,
                         confirm: "Home")
        case .readAll:
            return .init(title: "Read all hotends?",
                         message: "The toolhead and the hotend rack will move: the toolhead picks up each hotend to read it, then puts it back. It can take a while. " + handsText + " " + parked,
                         confirm: "Read All")
        case .readHotend(let index):
            return .init(title: "Read hotend \(index + 1)?",
                         message: "The toolhead and the hotend rack will move: the toolhead picks up the hotend at rack position \(index + 1) to read it, then puts it back. " + handsText + " " + parked,
                         confirm: "Read")
        case .retrySwitch:
            return .init(title: "Retry the extruder switch?",
                         message: "The printer tries the failed extruder switch again: the toolhead's extruder-switch mechanism will move, and filament may be retracted or fed. " + handsText,
                         confirm: "Retry")
        case .quitSwitch:
            return .init(title: "Quit the extruder switch?",
                         message: "The printer abandons the failed extruder switch. Bambu doesn't document what the toolhead does as it stops, so treat it as moving: the extruder-switch mechanism may move. " + handsText,
                         confirm: "Quit")
        }
    }
}

// MARK: - Outcomes

/// What the report shows about a sent command. Done only when the report shows
/// the result: the active extruder, the raised row, the rack idle again after
/// homing or reading, a retried switch ending on the extruder that was asked for.
/// Quit, and a retry that ends on another extruder, only say what the report
/// shows ("ended"), never success, and only once no switch is running.
enum StudioHotendExpectation {
    /// done: the asked-for result; failed: the switch failed (again); ended: the
    /// switch is no longer failed or running, described neutrally.
    enum Outcome: Equatable, Sendable { case done, failed, ended }
    struct Observation: Equatable, Sendable {
        var started: Bool
        var outcome: Outcome?
    }

    /// `target`: for a retry, the extruder the failed switch was meant to make
    /// active (recorded when Retry was sent); nil when unknown.
    static func observe(_ action: StudioHotendAction, now: StudioHotendReport, started: Bool,
                        target: Int? = nil) -> Observation {
        switch action {
        case .selectExtruder(let target):
            if now.switchState == .failed { return .init(started: true, outcome: .failed) }
            if now.currentExtruder == target && !now.extruderSwitching { return .init(started: true, outcome: .done) }
            return .init(started: started || now.extruderSwitching, outcome: nil)
        case .raiseRow(let row):
            if now.rackState == .idle && !now.isReading && now.rackPosition == row.raisedPosition {
                return .init(started: true, outcome: .done)
            }
            return .init(started: started || now.rackMoving, outcome: nil)
        case .homeRack:
            if now.rackMoving { return .init(started: true, outcome: nil) }
            if started && now.rackState == .idle { return .init(started: true, outcome: .done) }
            return .init(started: started, outcome: nil)
        case .readAll, .readHotend:
            if now.isReading { return .init(started: true, outcome: nil) }
            return .init(started: started, outcome: started ? .done : nil)
        case .retrySwitch, .quitSwitch:
            guard let state = now.switchState, state != .failed else {
                return .init(started: started, outcome: started ? .failed : nil)
            }
            // Left "failed"; nothing is settled while a switch is still running.
            guard switchSettled(now), let current = now.currentExtruder else { return .init(started: true, outcome: nil) }
            if case .retrySwitch = action, let target, current == target { return .init(started: true, outcome: .done) }
            return .init(started: true, outcome: .ended)
        }
    }

    /// Switch state idle and a current extruder reported (not 0xF, not busy or switching).
    private static func switchSettled(_ now: StudioHotendReport) -> Bool {
        now.switchState == .idle && !now.extruderSwitching && now.currentExtruder != nil
    }

    static func progressText(_ action: StudioHotendAction, now: StudioHotendReport) -> String {
        switch action {
        case .selectExtruder(let target): return "Switching to the \(StudioHotendReport.sideName(target)) extruder…"
        case .raiseRow: return "The rack is moving…"
        case .homeRack: return "The rack is homing…"
        case .readAll, .readHotend:
            return now.readingCount > 0 ? "Reading hotends (\(now.readingIndex)/\(now.readingCount))…" : "Reading hotends…"
        case .retrySwitch: return "The report shows the extruder switching…"
        case .quitSwitch: return "The report still shows the extruder switching…"
        }
    }

    static func doneText(_ action: StudioHotendAction, now: StudioHotendReport, target: Int? = nil) -> String {
        switch action {
        case .selectExtruder(let target):
            return "The printer reports the \(StudioHotendReport.sideName(target)) extruder is active."
        case .raiseRow(let row): return "The printer reports \(row.title) raised."
        case .homeRack: return "The printer reports the rack idle again after homing."
        case .readAll: return "The printer finished reading the hotends. The details below are its latest report."
        case .readHotend(let index):
            let hotend = now.rack[index]
            let result = hotend.map { [$0.tileTitle, $0.tileDetail].compactMap { $0 }.joined(separator: " ") } ?? "Empty"
            return "The printer finished reading hotend \(index + 1). It now reports: \(result)."
        case .retrySwitch:
            let side = StudioHotendReport.sideName(target ?? now.currentExtruder ?? 0)
            return "The printer reports the switch finished: the \(side) extruder is active."
        case .quitSwitch: return endedText(action, now: now, target: target)
        }
    }

    /// Neutral: what the report shows once no switch is failed or running.
    static func endedText(_ action: StudioHotendAction, now: StudioHotendReport, target: Int? = nil) -> String {
        let active = now.currentExtruder.map { "It reports the \(StudioHotendReport.sideName($0)) extruder active" }
            ?? "It doesn't report which extruder is active"
        switch action {
        case .retrySwitch:
            if let target, let current = now.currentExtruder, current != target {
                return "The printer's report no longer shows the switch running, but the \(StudioHotendReport.sideName(current)) extruder is active, not the \(StudioHotendReport.sideName(target)) one it was switching to."
            }
            return "The printer's report no longer shows the switch running. " + active + "."
        default:
            return "The printer's report no longer shows a failed or running switch. " + active + "."
        }
    }

    static let failedText = "The printer reports the extruder switch failed."
    static let notShownText = "Not reported yet. Check the printer or camera before trying again."
}

/// The hotend command sent from this page and what the printer's report has
/// shown since. One at a time; kept while the page is closed.
@MainActor final class StudioHotendActivity: ObservableObject {
    static let shared = StudioHotendActivity()
    /// How long to wait for the report to show a command starting.
    static let waitLimit: TimeInterval = 30
    static let answerTimeout: TimeInterval = 10

    struct Attempt: Equatable {
        enum Phase: Equatable { case sending, answered, unconfirmed(String), failed(String) }
        let id: UUID
        let action: StudioHotendAction
        let printer: String?
        var phase: Phase = .sending
        /// The report showed the command taking effect.
        var started = false
        var outcome: StudioHotendExpectation.Outcome?
        /// waitLimit passed with no sign of the command in the report.
        var expired = false
        /// Retry: the extruder the failed switch was meant to make active, recorded at send.
        var switchTarget: Int? = nil
    }

    enum Tone: Equatable { case progress, success, neutral, warning, failure }

    @Published private(set) var attempt: Attempt?
    private var watching: [ObjectIdentifier: AnyCancellable] = [:]

    func current(printer: String?) -> Attempt? {
        guard let attempt, attempt.printer == printer else { return nil }
        return attempt
    }

    /// New commands wait while one is sent, and until the report shows it starting (or waitLimit passes).
    func isWaiting(printer: String?) -> Bool {
        guard let attempt = current(printer: printer), attempt.outcome == nil else { return false }
        switch attempt.phase {
        case .sending: return true
        case .failed: return false
        case .answered, .unconfirmed: return !attempt.started && !attempt.expired
        }
    }

    func dismiss() { attempt = nil }

    /// Re-checks the rules against the newest report, then sends once.
    func send(_ action: StudioHotendAction, device: StudioDeviceStore) {
        let printer = device.endpoint?.serial
        guard let snapshot = device.snapshot else { return }
        let report = StudioHotendReport(snapshot)
        let gate = StudioHotendRules.gate(action, report, connected: device.canSendControlCommands,
                                          busy: device.controlCommandInFlight != nil || isWaiting(printer: printer))
        guard gate.isEnabled else {
            attempt = Attempt(id: UUID(), action: action, printer: printer,
                              phase: .failed(gate.reason ?? "This can't be sent to the printer now."))
            return
        }
        let id = UUID()
        var next = Attempt(id: id, action: action, printer: printer)
        if case .retrySwitch = action {
            // The side the owner asked for here, else the failed switch's reported target.
            if let previous = current(printer: printer), case .selectExtruder(let asked) = previous.action {
                next.switchTarget = asked
            } else {
                next.switchTarget = report.targetExtruder
            }
        }
        attempt = next
        watch(device)
        Task {
            var phase: Attempt.Phase = .answered
            do {
                guard let fields = StudioHotendCommand.fields(action) else { throw StudioLANCommandError.sendFailed }
                _ = try await device.sendControlCommand(fields, envelope: StudioHotendCommand.envelope,
                                                        timeout: Self.answerTimeout, awaitReply: true)
            } catch let error as StudioFilamentCommandError {
                switch error {
                case .unconfirmed, .connectionLost, .receivedUnconfirmed, .notAcknowledged:
                    // The printer may have it: keep watching its report.
                    phase = .unconfirmed(error.errorDescription ?? "The printer didn't confirm this command.")
                case .busy, .refused:
                    phase = .failed(error.errorDescription ?? "The printer refused the command.")
                }
            } catch {
                phase = .failed(error.localizedDescription)
            }
            update(id) { $0.phase = phase }
            if case .failed = phase { return }
            observe(device.snapshot, printer: printer)
            try? await Task.sleep(for: .seconds(Self.waitLimit))
            update(id) { if !$0.started && $0.outcome == nil { $0.expired = true } }
        }
    }

    /// Follows every report of this store, also while the page is closed.
    private func watch(_ device: StudioDeviceStore) {
        let key = ObjectIdentifier(device)
        guard watching[key] == nil else { return }
        watching[key] = device.$snapshot.sink { [weak self, weak device] snapshot in
            self?.observe(snapshot, printer: device?.endpoint?.serial)
        }
    }

    func observe(_ snapshot: StudioPrinterSnapshot?, printer: String?) {
        guard var value = attempt, value.printer == printer, value.outcome == nil, let snapshot else { return }
        if case .failed = value.phase { return }
        let seen = StudioHotendExpectation.observe(value.action, now: StudioHotendReport(snapshot), started: value.started,
                                                   target: value.switchTarget)
        value.started = value.started || seen.started
        value.outcome = seen.outcome
        if value != attempt { attempt = value }
    }

    private func update(_ id: UUID, _ change: (inout Attempt) -> Void) {
        guard var value = attempt, value.id == id else { return }
        change(&value)
        if value != attempt { attempt = value }
    }

    /// The status line for an attempt against the current report.
    static func status(_ attempt: Attempt, now: StudioHotendReport) -> (text: String, tone: Tone) {
        if case .failed(let text) = attempt.phase { return (text, .failure) }
        switch attempt.outcome {
        case .done: return (StudioHotendExpectation.doneText(attempt.action, now: now, target: attempt.switchTarget), .success)
        case .failed: return (StudioHotendExpectation.failedText, .failure)
        case .ended: return (StudioHotendExpectation.endedText(attempt.action, now: now, target: attempt.switchTarget), .neutral)
        case nil: break
        }
        if attempt.phase == .sending { return ("Sending to the printer…", .progress) }
        if attempt.started { return (StudioHotendExpectation.progressText(attempt.action, now: now), .progress) }
        if attempt.expired { return (StudioHotendExpectation.notShownText, .warning) }
        if case .unconfirmed(let text) = attempt.phase { return (text + " Watching the printer's report…", .warning) }
        return ("The printer has the command. Waiting for its report…", .progress)
    }
}

// MARK: - Page

struct StudioHotendsPage: View {
    @ObservedObject var device: StudioDeviceStore
    let snapshot: StudioPrinterSnapshot
    var displayOnly = false
    @ObservedObject private var activity = StudioHotendActivity.shared
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 13
    @ScaledMetric(relativeTo: .subheadline) private var valueSize: CGFloat = 15
    @ScaledMetric(relativeTo: .body) private var rackTileHeight: CGFloat = 136
    @ScaledMetric(relativeTo: .body) private var toolheadTileHeight: CGFloat = 184
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var labelFont: Font { .system(size: labelSize) }
    private var valueFont: Font { .system(size: valueSize) }
    private var printer: String? { device.endpoint?.serial }

    var body: some View {
        let report = StudioHotendReport(snapshot)
        VStack(alignment: .leading, spacing: 12) {
            if let notice = notice(report) {
                Label(notice, systemImage: "info.circle")
                    .font(labelFont).fixedSize(horizontal: false, vertical: true)
                    .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioColor.warning.opacity(0.09), in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                    .accessibilityIdentifier("hotends.notice")
            }
            if let attempt = activity.current(printer: printer) { activityLine(attempt, report: report) }
            if dynamicTypeSize.isAccessibilitySize {
                toolheadCard(report)
                rackCard(report)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: StudioSpace.x16) {
                        toolheadCard(report).frame(width: 360)
                        rackCard(report).frame(minWidth: 520, idealWidth: 600, maxWidth: .infinity)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        toolheadCard(report)
                        rackCard(report)
                    }
                }
            }
            infoCard(report)
            Text("As reported by the printer.")
                .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("hotends.note")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hotends.page")
        .onAppear { if !displayOnly { activity.observe(device.snapshot, printer: printer) } }
    }

    // MARK: Rules for this view

    private func gate(_ action: StudioHotendAction, _ report: StudioHotendReport) -> StudioHotendGate {
        if let block = device.identityChangeBlock { return .disabled(block) }
        return StudioHotendRules.gate(action, report, connected: device.canSendControlCommands,
                               busy: device.controlCommandInFlight != nil || activity.isWaiting(printer: printer))
    }

    /// Like Bambu Studio's toolhead and rack panel, a tap sends once; the
    /// result is shown from the printer's reports.
    private func request(_ action: StudioHotendAction, _ report: StudioHotendReport) {
        guard !displayOnly, device.canSendControlCommands, device.snapshot != nil,
              gate(action, report).isEnabled else { return }
        activity.send(action, device: device)
    }

    private func notice(_ report: StudioHotendReport) -> String? {
        if !device.statusIsFresh { return "Last known hotends. Reconnect to update and use these controls." }
        if !device.canSendControlCommands { return StudioHotendRules.notConnectedText }
        if let block = device.identityChangeBlock { return block }
        if report.upgrading { return "The printer is updating. Hotend controls are unavailable until it finishes." }
        if report.isPaused { return "Print paused: you can switch extruders, but the rack is locked until the print ends." }
        if report.isPrinting { return "Pause the print to switch extruders. The rack can't be moved or read until the print ends." }
        return nil
    }

    // MARK: Activity

    private func activityLine(_ attempt: StudioHotendActivity.Attempt, report: StudioHotendReport) -> some View {
        let status = StudioHotendActivity.status(attempt, now: report)
        let tint: Color
        switch status.tone {
        case .progress: tint = StudioColor.textSecondary
        case .success: tint = StudioColor.textSecondary
        case .neutral: tint = StudioColor.textSecondary
        case .warning: tint = StudioColor.warning
        case .failure: tint = StudioColor.danger
        }
        return HStack(alignment: .top, spacing: 10) {
            Group {
                switch status.tone {
                case .progress: ProgressView().controlSize(.small)
                case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.textSecondary)
                case .neutral: Image(systemName: "info.circle.fill").foregroundStyle(StudioColor.textSecondary)
                case .warning: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(StudioColor.warning)
                case .failure: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.dangerText)
                }
            }
            .accessibilityHidden(true)
            Text(status.text).font(labelFont).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("hotends.activity")
            if status.tone != .progress {
                Button { activity.dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.studioQuiet)
                    .accessibilityLabel("Dismiss")
                    .accessibilityIdentifier("hotends.activity.dismiss")
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
    }

    // MARK: Toolhead

    private func toolheadCard(_ report: StudioHotendReport) -> some View {
        card("Toolhead", id: "hotends.toolhead") {
            if report.extruderCount >= 2 {
                HStack(alignment: .top, spacing: StudioSpace.x8) {
                    toolheadTile(1, report)
                    toolheadTile(0, report)
                }
                .fixedSize(horizontal: false, vertical: true)
                extruderSwitch(report)
            } else {
                toolheadTile(0, report)
            }
        }
    }

    private func toolheadTile(_ extruderID: Int, _ report: StudioHotendReport) -> some View {
        let hotend = report.toolhead[extruderID]
        let condition = hotend?.condition ?? .empty
        let active = report.extruderCount >= 2 && report.currentExtruder == extruderID
        let side = report.extruderCount >= 2 ? (extruderID == 1 ? "Left" : "Right") : "Hotend"
        let filament = report.filamentText(hotend)
        return VStack(spacing: 6) {
            HStack(spacing: 6) {
                Text(side).font(labelFont.weight(.semibold))
                Spacer(minLength: 4)
                if active {
                    Text("Active").font(.caption2.weight(.semibold)).foregroundStyle(StudioColor.textPrimary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(StudioColor.control, in: Capsule())
                }
            }
            HotendGlyph(condition: condition, tint: swatch(hotend), size: 56)
            Text(hotend?.tileTitle ?? "Empty").font(valueFont.weight(.medium))
                .foregroundStyle(condition == .abnormal ? StudioColor.dangerText : StudioColor.textPrimary)
                .monospacedDigit()
            Text(hotend?.tileDetail ?? " ").font(labelFont).foregroundStyle(StudioColor.textSecondary)
            if let filament { filamentLabel(filament, color: swatch(hotend)) }
            if hotend != nil && !(hotend?.isReliable ?? true) {
                Text("Not confirmed").font(.caption2).foregroundStyle(StudioColor.warning)
            }
            if extruderID == 0 && report.rackSupported {
                Text("Swaps with the rack").font(.caption2).foregroundStyle(StudioColor.textSecondary)
            }
        }
        .padding(StudioSpace.x12)
        .frame(maxWidth: .infinity, minHeight: toolheadTileHeight, maxHeight: .infinity, alignment: .top)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous)
            .strokeBorder(active ? StudioColor.textPrimary : Color.clear, lineWidth: 1.5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(side + " toolhead hotend")
        .accessibilityValue(spoken(hotend, report: report) + (active ? ", active extruder" : ""))
        .accessibilityIdentifier(extruderID == 1 ? "hotends.toolhead.left" : "hotends.toolhead.right")
    }

    /// Bambu's Left / Right switch; the active side is highlighted.
    @ViewBuilder private func extruderSwitch(_ report: StudioHotendReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Active extruder").font(labelFont.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
            HStack(spacing: 4) {
                extruderButton(1, report)
                extruderButton(0, report)
            }
            .padding(3)
            .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
            if report.switchState == .failed {
                let retryGate = gate(.retrySwitch, report)
                Label("Switching failed", systemImage: "exclamationmark.triangle.fill")
                    .font(labelFont.weight(.semibold)).foregroundStyle(StudioColor.dangerText)
                    .accessibilityIdentifier("hotends.extruder.status")
                HStack(spacing: 8) {
                    Button { request(.retrySwitch, report) } label: { Label("Retry", systemImage: "arrow.clockwise") }
                        .buttonStyle(.studioSecondary)
                        .disabled(!retryGate.isEnabled)
                        .accessibilityIdentifier("hotends.extruder.retry")
                    // Bambu shows Quit only when no print is running or paused.
                    if !report.isPrinting {
                        Button { request(.quitSwitch, report) } label: { Label("Quit", systemImage: "xmark") }
                            .buttonStyle(.studioSecondary)
                            .disabled(!gate(.quitSwitch, report).isEnabled)
                            .accessibilityIdentifier("hotends.extruder.quit")
                    }
                }
                if let reason = retryGate.reason, device.canSendControlCommands {
                    reasonText(reason, id: "hotends.extruder.reason")
                }
            } else if report.extruderSwitching {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Switching…").font(labelFont)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("hotends.extruder.status")
            } else if let reason = switchReason(report) {
                reasonText(reason, id: "hotends.extruder.reason")
            }
        }
    }

    /// Why the inactive side can't be chosen now (nothing when it can). "Connect
    /// first" is the page notice, so it isn't repeated here.
    private func switchReason(_ report: StudioHotendReport) -> String? {
        guard device.canSendControlCommands else { return nil }
        guard let current = report.currentExtruder else { return gate(.selectExtruder(0), report).reason }
        return gate(.selectExtruder(current == 0 ? 1 : 0), report).reason
    }

    private func extruderButton(_ extruderID: Int, _ report: StudioHotendReport) -> some View {
        let active = report.currentExtruder == extruderID
        let enabled = gate(.selectExtruder(extruderID), report).isEnabled
        let title = extruderID == 1 ? "Left" : "Right"
        return Button {
            guard !active else { return }
            request(.selectExtruder(extruderID), report)
        } label: {
            Text(title).font(labelFont.weight(.semibold))
                // The light pill, as in StudioSegmented (neutral selection).
                .foregroundStyle(active ? StudioColor.segmentSelectedText : (enabled ? StudioColor.textPrimary : StudioColor.textDisabled))
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(active ? StudioColor.segmentSelected : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!active && !enabled)
        .accessibilityLabel(title + " extruder")
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier(extruderID == 1 ? "hotends.extruder.left" : "hotends.extruder.right")
    }

    // MARK: Rack

    private func rackCard(_ report: StudioHotendReport) -> some View {
        card("Induction Hotend Rack", id: "hotends.rack", actions: {
            if report.rackSupported || !report.rack.isEmpty { rackActionButtons(report) }
        }) {
            if !report.rackSupported && report.rack.isEmpty {
                Text("This printer doesn't report an induction hotend rack.")
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("hotends.rack.unsupported")
            } else {
                if report.isReading {
                    readingView(report)
                } else {
                    let layout = report.rowLayout
                    rackRow(layout.top, layout: layout, report: report)
                    Divider()
                    rackRow(layout.bottom, layout: layout, report: report)
                }
                rackControlReason(report)
                rackNotes(report)
            }
        }
    }

    private func readingView(_ report: StudioHotendReport) -> some View {
        VStack(spacing: 8) {
            ProgressView()
            Text("Reading (\(report.readingIndex)/\(report.readingCount))…").font(valueFont.weight(.medium)).monospacedDigit()
            Text("Working…").font(labelFont).foregroundStyle(StudioColor.textSecondary)
        }
        .frame(maxWidth: .infinity, minHeight: 150)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("hotends.rack.reading")
    }

    @ViewBuilder private func rackRow(_ row: StudioHotendReport.RackRow, layout: StudioHotendReport.RowLayout,
                                      report: StudioHotendReport) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                rowHeader(row, layout: layout, report: report)
                rowTiles(row, report: report)
            }
        } else {
            HStack(alignment: .center, spacing: 10) {
                rowHeader(row, layout: layout, report: report).frame(width: 100, alignment: .leading)
                rowTiles(row, report: report)
            }
        }
    }

    /// "Row A" (with "Raised" under it when raised), "Raised" / "Running…", and Bambu's raise arrow.
    private func rowHeader(_ row: StudioHotendReport.RackRow, layout: StudioHotendReport.RowLayout,
                           report: StudioHotendReport) -> some View {
        let raised = layout.raised == row
        let status: String? = layout.status == .running ? "Running…" : (raised ? "Raised" : nil)
        return VStack(alignment: .leading, spacing: 4) {
            Text(row.title).font(valueFont.weight(.semibold))
                .foregroundStyle(StudioColor.textPrimary)
                .accessibilityIdentifier("hotends.rack.row." + row.tag)
            if let status { Text(status).font(labelFont).foregroundStyle(StudioColor.textSecondary) }
            if layout.showsRaise(row) {
                Button { request(.raiseRow(row), report) } label: { Label("Raise", systemImage: "arrow.up") }
                    .buttonStyle(.studioSecondary)
                    .disabled(!gate(.raiseRow(row), report).isEnabled)
                    .accessibilityLabel("Raise " + row.title)
                    .accessibilityIdentifier("hotends.rack.raise." + row.tag)
            }
        }
    }

    private func rowTiles(_ row: StudioHotendReport.RackRow, report: StudioHotendReport) -> some View {
        HStack(alignment: .top, spacing: StudioSpace.x8) {
            ForEach(row.rackIndices, id: \.self) { index in
                rackTile(index, report: report)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func rackTile(_ index: Int, report: StudioHotendReport) -> some View {
        let hotend = report.rack[index]
        let condition = hotend?.condition ?? .empty
        return VStack(spacing: 4) {
            Text("\(index + 1)").font(.caption.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
            HotendGlyph(condition: condition, tint: swatch(hotend), size: 32)
            Text(hotend?.tileTitle ?? "Empty").font(labelFont.weight(.medium))
                .foregroundStyle(condition == .abnormal ? StudioColor.dangerText : (condition == .empty ? StudioColor.textSecondary : StudioColor.textPrimary))
                .lineLimit(1).minimumScaleFactor(0.75).monospacedDigit()
            if let detail = hotend?.tileDetail ?? (condition == .abnormal ? "Needs a firmware update" : nil) {
                Text(detail).font(.caption2)
                    .foregroundStyle(condition == .abnormal ? StudioColor.dangerText : .secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
            // An unknown hotend reads right here (the same gated, once-only read as the table's).
            if condition == .unknown, StudioHotendCommand.isRouted(.readHotend(rackIndex: index)) {
                let read = gate(.readHotend(rackIndex: index), report)
                Button { request(.readHotend(rackIndex: index), report) } label: {
                    Text("Read").font(labelFont.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressStyle(fill: .neutral, radius: StudioRadius.control))
                .help(read.reason ?? "The toolhead picks it up from the rack to read it.")
                .accessibilityLabel("Read hotend \(index + 1)")
                .accessibilityIdentifier("hotends.rack.read.\(index + 1)")
                .studioDisabledReason(read.reason)
            }
        }
        .padding(.vertical, 8).padding(.horizontal, 4)
        .frame(minWidth: 70, maxWidth: .infinity, minHeight: rackTileHeight, maxHeight: .infinity, alignment: .top)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous)
            .strokeBorder(condition == .abnormal ? StudioColor.dangerText : StudioColor.panelBorder))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Rack position \(index + 1)")
        .accessibilityValue(spoken(hotend, report: report))
        .accessibilityIdentifier("hotends.rack.slot.\(index + 1)")
    }

    @ViewBuilder private func rackActionButtons(_ report: StudioHotendReport) -> some View {
        let home = gate(.homeRack, report)
        let readAll = gate(.readAll, report)
        let routedRead = StudioHotendCommand.isRouted(.readAll)
        HStack(spacing: 10) {
            Button { request(.homeRack, report) } label: { Label("Home rack", systemImage: "house") }
                .buttonStyle(.studioSecondary)
                .disabled(!home.isEnabled)
                .accessibilityIdentifier("hotends.rack.home")
            if routedRead {
                Button { request(.readAll, report) } label: { Label("Read All", systemImage: "arrow.clockwise") }
                    .buttonStyle(.studioSecondary)
                    .disabled(!readAll.isEnabled)
                    .accessibilityIdentifier("hotends.rack.readAll")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private func rackControlReason(_ report: StudioHotendReport) -> some View {
        let home = gate(.homeRack, report)
        let readAll = gate(.readAll, report)
        let routedRead = StudioHotendCommand.isRouted(.readAll)
        // Report-state reasons only; "connect first" is the page notice.
        if device.canSendControlCommands, let reason = (routedRead ? readAll.reason : nil) ?? home.reason,
           reason != StudioHotendRules.busyText || activity.current(printer: printer) == nil {
            reasonText(reason, id: "hotends.rack.reason")
        }
    }

    @ViewBuilder private func rackNotes(_ report: StudioHotendReport) -> some View {
        if report.rackSetup == 0 {
            note("The hotend rack isn't set up. Complete the hotend rack setup on the printer.",
                 symbol: "wrench.and.screwdriver", id: "hotends.rack.setup")
        }
        if report.rack.values.contains(where: { $0.condition == .abnormal }) || report.toolhead[0]?.condition == .abnormal {
            note("This hotend has an error and can't be used. A printer firmware update usually fixes it. Update from the printer's screen or Bambu Handy.",
                 symbol: "exclamationmark.triangle", id: "hotends.rack.abnormal")
        }
        if report.rack.values.contains(where: { $0.condition == .unknown || !$0.isReliable }) {
            note("Some hotend details aren't confirmed by the printer. Read All has the printer read them again.",
                 symbol: "questionmark.circle", id: "hotends.rack.unconfirmed")
        }
        if report.rackFull {
            note("The toolhead and hotend rack are full. Remove at least one hotend before printing.",
                 symbol: "tray.full", id: "hotends.rack.full")
        }
    }

    // MARK: Hotends Info

    /// Hotend, Filament, Size, Flow, Type, Wear, Used, Version, Status.
    private static let columns: [CGFloat] = [96, 150, 66, 100, 120, 46, 62, 92, 112]

    private func infoCard(_ report: StudioHotendReport) -> some View {
        card("Hotends Info", id: "hotends.info") {
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    infoTable(report)
                    infoList(report)
                }
                reasonText("Wear is the printer's own wear reading for each hotend; Used is its print time.",
                           id: "hotends.info.wearHint")
            }
        }
    }

    private func infoTable(_ report: StudioHotendReport) -> some View {
        let widths = Self.columns
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(Array(["Hotend", "Filament", "Size", "Flow", "Type", "Wear", "Used", "Version", "Status"].enumerated()),
                        id: \.offset) { index, title in
                    Text(title).font(labelFont.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
                        .frame(minWidth: widths[index], maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x8)
            .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
            .accessibilityElement(children: .ignore)
            .accessibilityHidden(true)
            ForEach(report.infoRows) { row in
                Divider()
                let values = infoValues(row, report: report)
                HStack(alignment: .center, spacing: 8) {
                    rowTitle(row).frame(minWidth: widths[0], maxWidth: .infinity, alignment: .leading)
                    filamentCell(row, report: report).frame(minWidth: widths[1], maxWidth: .infinity, alignment: .leading)
                    cell(values.size, width: widths[2])
                    cell(values.flow, width: widths[3])
                    cell(values.type, width: widths[4])
                    cell(values.wear, width: widths[5])
                    cell(values.used, width: widths[6])
                    cell(values.version, width: widths[7])
                    statusCell(row, report: report).frame(minWidth: widths[8], maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x4)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(row.title)
                .accessibilityIdentifier("hotends.info.row." + row.id)
            }
        }
    }

    private func infoList(_ report: StudioHotendReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(report.infoRows) { row in
                if row.id != "R" { Divider() }
                let values = infoValues(row, report: report)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        rowTitle(row)
                        Spacer(minLength: 8)
                        statusCell(row, report: report)
                    }
                    Text([values.size, values.flow, values.type].filter { $0 != "—" }.joined(separator: " · "))
                        .font(valueFont).monospacedDigit()
                    filamentCell(row, report: report)
                    Text("Wear \(values.wear) · Used \(values.used) · Version \(values.version)")
                        .font(labelFont).foregroundStyle(StudioColor.textSecondary).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(row.title)
                .accessibilityIdentifier("hotends.info.row." + row.id)
            }
        }
    }

    private struct InfoValues {
        var size = "—", flow = "—", type = "—", wear = "—", used = "—", version = "—"
    }

    /// Bambu's Hotends Info: an empty position shows only "Empty"; an unknown
    /// hotend shows type "Unknown" and dashes; others show everything reported.
    private func infoValues(_ row: StudioHotendReport.InfoRow, report: StudioHotendReport) -> InfoValues {
        var values = InfoValues()
        guard let hotend = row.hotend else { values.size = "Empty"; return values }
        if hotend.condition == .unknown { values.type = "Unknown"; return values }
        values.size = hotend.diameterText
        values.flow = hotend.flowText
        values.type = hotend.typeText
        values.wear = hotend.wearText ?? "—"
        values.used = hotend.usedTimeText ?? "—"
        values.version = row.version ?? "—"
        return values
    }

    private func rowTitle(_ row: StudioHotendReport.InfoRow) -> some View {
        HStack(spacing: 6) {
            Text(row.id).font(.caption.weight(.bold)).monospacedDigit()
                .frame(minWidth: 22, minHeight: 22)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.chip, style: .continuous))
            Text(row.shortTitle).font(valueFont).foregroundStyle(StudioColor.textSecondary)
        }
    }

    @ViewBuilder private func filamentCell(_ row: StudioHotendReport.InfoRow, report: StudioHotendReport) -> some View {
        if let hotend = row.hotend, hotend.condition != .unknown, let text = report.filamentText(hotend) {
            filamentLabel(text, color: swatch(hotend))
        } else {
            Text("—").font(valueFont).foregroundStyle(StudioColor.textSecondary)
        }
    }

    @ViewBuilder private func statusCell(_ row: StudioHotendReport.InfoRow, report: StudioHotendReport) -> some View {
        if let hotend = row.hotend {
            switch hotend.condition {
            case .unknown:
                if let index = row.rackIndex, StudioHotendCommand.isRouted(.readHotend(rackIndex: index)) {
                    let read = gate(.readHotend(rackIndex: index), report)
                    Button { request(.readHotend(rackIndex: index), report) } label: {
                        Label("Read", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.studioSecondary)
                    .disabled(!read.isEnabled)
                    .accessibilityLabel("Read hotend \(index + 1)")
                    .accessibilityHint("Unknown. " + (read.reason ?? "The toolhead picks it up from the rack to read it."))
                    .accessibilityIdentifier("hotends.info.read.\(index + 1)")
                } else {
                    Text("Unknown").font(valueFont).foregroundStyle(StudioColor.warning)
                }
            case .abnormal:
                Label("Error", systemImage: "exclamationmark.triangle.fill")
                    .font(valueFont.weight(.medium)).foregroundStyle(StudioColor.dangerText)
            case .normal:
                Text(hotend.isReliable ? "Normal" : "Not confirmed").font(valueFont)
                    .foregroundStyle(hotend.isReliable ? StudioColor.textPrimary : StudioColor.warning)
            case .empty:
                Text("Empty").font(valueFont).foregroundStyle(StudioColor.textSecondary)
            }
        } else {
            Text("Empty").font(valueFont).foregroundStyle(StudioColor.textSecondary)
        }
    }

    private func cell(_ text: String, width: CGFloat) -> some View {
        Text(text).font(valueFont).monospacedDigit()
            .foregroundStyle(text == "—" ? StudioColor.textSecondary : StudioColor.textPrimary)
            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: width, maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Shared pieces

    /// Scoped Hotends surfaces keep the report groups together on either theme.
    private func card<Content: View>(_ title: String, id: String, @ViewBuilder content: () -> Content) -> some View {
        card(title, id: id, actions: { EmptyView() }, content: content)
    }

    private func card<Actions: View, Content: View>(_ title: String, id: String,
        @ViewBuilder actions: () -> Actions, @ViewBuilder content: () -> Content) -> some View {
        StudioDeviceSection(divider: false, header: {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: StudioSpace.x12) {
                    StudioDeviceSectionTitle(title).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: StudioSpace.x8)
                    actions()
                }
                VStack(alignment: .leading, spacing: StudioSpace.x12) { StudioDeviceSectionTitle(title); actions() }
            }
        }) { content() }
        .padding(StudioSpace.x16)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous)
            .strokeBorder(StudioColor.panelBorder, lineWidth: 0.5))
        .accessibilityIdentifier(id)
    }

    private func reasonText(_ text: String, id: String) -> some View {
        Text(text).font(labelFont).foregroundStyle(StudioColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(id)
    }

    private func note(_ text: String, symbol: String, id: String) -> some View {
        Label(text, systemImage: symbol)
            .font(labelFont).foregroundStyle(StudioColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(id)
    }

    private func filamentLabel(_ text: String, color: Color?) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color ?? StudioColor.textSecondary.opacity(0.18))
                .overlay(Circle().strokeBorder(StudioColor.fieldBorder, lineWidth: 0.5))
                .frame(width: 10, height: 10)
                .accessibilityHidden(true)
            Text(text).font(labelFont).lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    private func swatch(_ hotend: StudioHotendReport.Hotend?) -> Color? {
        hotend?.colorHex.flatMap(StudioMaterialColors.Value.init(hex:))?.color
    }

    private func spoken(_ hotend: StudioHotendReport.Hotend?, report: StudioHotendReport) -> String {
        guard let hotend else { return "Empty" }
        var parts = [hotend.tileTitle]
        if let detail = hotend.tileDetail { parts.append(detail) }
        if hotend.condition == .normal && !hotend.isReliable { parts.append("not confirmed") }
        if let filament = report.filamentText(hotend) {
            parts.append(filament == StudioHotendReport.unknownFilament ? "unknown filament" : "filament " + filament)
        }
        return parts.joined(separator: ", ")
    }
}

/// A hotend drawn as a heater block and nozzle tip, tinted with its last filament.
private struct HotendGlyph: View {
    let condition: StudioHotendReport.Condition
    let tint: Color?
    let size: CGFloat

    var body: some View {
        ZStack {
            if condition == .empty {
                VStack(spacing: 0) {
                    RoundedRectangle(cornerRadius: size * 0.1, style: .continuous)
                        .stroke(StudioColor.fieldBorder, style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                        .frame(width: size * 0.62, height: size * 0.56)
                    NozzleTip()
                        .stroke(StudioColor.fieldBorder, style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                        .frame(width: size * 0.34, height: size * 0.3)
                }
            } else {
                VStack(spacing: 0) {
                    RoundedRectangle(cornerRadius: size * 0.1, style: .continuous)
                        .fill(blockColor)
                        .overlay(RoundedRectangle(cornerRadius: size * 0.1, style: .continuous)
                            .strokeBorder(condition == .abnormal ? StudioColor.dangerText : StudioColor.fieldBorder,
                                          lineWidth: 1))
                        .frame(width: size * 0.62, height: size * 0.56)
                    NozzleTip()
                        .fill(Color(white: 0.6))
                        .frame(width: size * 0.34, height: size * 0.3)
                }
                if condition == .unknown {
                    Image(systemName: "questionmark").font(.system(size: size * 0.26, weight: .bold))
                        .foregroundStyle(StudioColor.textSecondary).offset(y: -size * 0.14)
                } else if condition == .abnormal {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: size * 0.24))
                        .foregroundStyle(StudioColor.dangerText).offset(y: -size * 0.14)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var blockColor: Color {
        switch condition {
        case .normal: return tint ?? StudioColor.raised
        case .abnormal: return StudioColor.danger.opacity(0.14)
        case .unknown, .empty: return StudioColor.raised
        }
    }
}

private struct NozzleTip: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX + rect.width * 0.16, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX - rect.width * 0.16, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Test printer

#if targetEnvironment(simulator)
extension StudioFilamentUIFixture {
    /// Test-printer behaviour for this feature's commands; false = not handled.
    static let hotendsFixture: FeatureHandler = { fixture, envelope, name, fields, reply in
        StudioHotendSimulator.handle(fixture, envelope: envelope, command: name, fields: fields, reply: &reply)
    }

    /// Adds the H2C's rack to the test printer's report: hotends at rack
    /// positions 1-6 (one Unknown, one not confirmed, one in Error, position 6
    /// empty), residual filament on the toolhead hotends, and an idle rack with
    /// Row A raised. Call from attach() once the report is loaded.
    static func seedHotends(_ report: inout [String: Any]) { StudioHotendSimulator.seed(&report) }
}

/// How the simulated H2C answers the Hotends page: the extruder switch, rack
/// moves and hotend reads change its report step by step, as a printer's
/// would. The first extruder switch after seeding ends in "Switching failed"
/// so Retry and Quit can be exercised; Retry then completes it. Synthetic
/// values only.
@MainActor enum StudioHotendSimulator {
    private static var motion: Task<Void, Never>?
    private static var failNextSwitch = true
    private static var failedSwitch: (from: Int, to: Int)?
    /// HMS 05024019: "The device is busy and cannot perform hotend rack tasks at this moment."
    static let rackBusyCode = 0x0502_4019

    static func seed(_ report: inout [String: Any]) {
        motion?.cancel(); motion = nil
        failNextSwitch = true; failedSwitch = nil
        var device = report["device"] as? [String: Any] ?? [:]
        var nozzle = device["nozzle"] as? [String: Any] ?? [:]
        var list = nozzle["info"] as? [[String: Any]] ?? []
        func upsert(_ id: Int, _ values: [String: Any]) {
            if let index = list.firstIndex(where: { int($0["id"]) == id }) {
                list[index].merge(values) { _, new in new }
            } else {
                var entry: [String: Any] = ["id": id]
                entry.merge(values) { _, new in new }
                list.append(entry)
            }
        }
        upsert(0, ["fila_id": "GFA00", "color_m": "FFFFFFFF", "p_t": 412_200])
        upsert(1, ["fila_id": "GFG02", "color_m": "2850E0FF", "p_t": 98_100])
        upsert(16, ["diameter": 0.4, "type": "HH00", "stat": 0, "wear": 0, "fila_id": "GFA01", "color_m": "161616FF", "p_t": 72_000])
        upsert(17, ["diameter": 0.6, "type": "HS01", "stat": 4, "wear": 0])
        upsert(18, ["diameter": 0.4, "type": "HS00", "stat": 1, "wear": 0, "fila_id": "GFG99", "color_m": "F98C36FF", "p_t": 2_400])
        upsert(19, ["diameter": 0.2, "type": "HS00", "stat": 0, "wear": 0, "p_t": 40])
        upsert(20, ["diameter": 0.8, "type": "HH01", "stat": 2, "wear": 5, "p_t": 9_000])
        // Rack position 6 (id 21) is not reported: an empty position.
        list.removeAll { int($0["id"]) == 21 }
        nozzle["info"] = list.sorted { (int($0["id"]) ?? 0) < (int($1["id"]) ?? 0) }
        nozzle["state"] = 0
        device["nozzle"] = nozzle
        device["holder"] = ["stat": 0, "pos": 1, "info": 1] as [String: Any]
        report["device"] = device
    }

    static func handle(_ fixture: StudioFilamentUIFixture, envelope: String, command: String,
                       fields: [String: Any], reply: inout [String: Any]) -> Bool {
        guard envelope == "print",
              ["select_extruder", "nozzle_holder_ctrl", "holder_nozzle_refresh", "ams_control"].contains(command) else { return false }
        if command == "ams_control" { return switchControl(fixture, param: fields["param"] as? String) }
        if (fixture.report["device"] as? [String: Any])?["holder"] == nil { seed(&fixture.report) }
        func refuse(_ reason: String) { reply["result"] = "fail"; reply["reason"] = reason }
        func rackBusy() { reply["result"] = "fail"; reply["err_code"] = rackBusyCode }
        let state = fixture.report["gcode_state"] as? String ?? "IDLE"
        let printing = ["RUNNING", "PAUSE", "PREPARE", "SLICING"].contains(state)
        switch command {
        case "select_extruder":
            guard let target = int(fields["extruder_index"]), target == 0 || target == 1 else { refuse("Unknown extruder."); break }
            guard !printing || state == "PAUSE" else { refuse("The printer is busy on other print job"); break }
            let current = (extruderState(fixture) >> 4) & 0xF
            guard current != target, current != 0xF else { break }
            setExtruderState(fixture, current: 0xF, target: target, switchState: 2)
            run {
                try await Task.sleep(for: .seconds(2))
                if Self.failNextSwitch {
                    Self.failNextSwitch = false
                    Self.failedSwitch = (from: current, to: target)
                    Self.setExtruderState(fixture, current: current, target: target, switchState: 3)
                } else {
                    Self.setExtruderState(fixture, current: target, target: target, switchState: 0)
                }
                fixture.publish()
            }
        case "nozzle_holder_ctrl":
            guard let action = int(fields["action"]), (0...2).contains(action) else { refuse("Unknown rack action."); break }
            guard !printing, readingCount(fixture) == 0, holderStat(fixture) == 0 else { rackBusy(); break }
            editHolder(fixture) { $0["stat"] = action == 0 ? 3 : 6 }
            run {
                try await Task.sleep(for: .milliseconds(1500))
                Self.editHolder(fixture) { $0["stat"] = 0; $0["pos"] = action == 0 ? 1 : action }
                fixture.publish()
            }
        case "holder_nozzle_refresh":
            guard let id = int(fields["id"]), id == StudioHotendCommand.readAllID || (16...21).contains(id) else {
                refuse("Unknown hotend."); break
            }
            guard !printing, readingCount(fixture) == 0, holderStat(fixture) == 0 else { rackBusy(); break }
            let present = Set(nozzles(fixture).compactMap { int($0["id"]) })
            let targets = id == StudioHotendCommand.readAllID
                ? present.filter { $0 == 0 || (16...21).contains($0) }.sorted()
                : (present.contains(id) ? [id] : [])
            guard !targets.isEmpty else { refuse("No hotend at this position."); break }
            setReading(fixture, count: targets.count, index: 1)
            editHolder(fixture) { $0["stat"] = 8 }
            run {
                for (offset, target) in targets.enumerated() {
                    Self.setReading(fixture, count: targets.count, index: offset + 1)
                    Self.editHolder(fixture) { $0["stat"] = 8 }
                    fixture.publish()
                    try await Task.sleep(for: .milliseconds(1200))
                    Self.markRead(fixture, id: target)
                    Self.editHolder(fixture) { $0["stat"] = 7 }
                    fixture.publish()
                    try await Task.sleep(for: .milliseconds(600))
                }
                Self.setReading(fixture, count: 0, index: 0)
                Self.editHolder(fixture) { $0["stat"] = 0 }
                fixture.publish()
            }
        default:
            return false
        }
        return true
    }

    /// ams_control resume / abort answer the failed switch this simulator made; anything else goes to the filament fixture.
    private static func switchControl(_ fixture: StudioFilamentUIFixture, param: String?) -> Bool {
        guard let failed = failedSwitch, (extruderState(fixture) >> 12) & 0x7 == 3 else { return false }
        switch param {
        case "resume":
            failedSwitch = nil
            setExtruderState(fixture, current: 0xF, target: failed.to, switchState: 2)
            run {
                try await Task.sleep(for: .seconds(2))
                Self.setExtruderState(fixture, current: failed.to, target: failed.to, switchState: 0)
                fixture.publish()
            }
        case "abort":
            failedSwitch = nil
            setExtruderState(fixture, current: failed.from, target: failed.from, switchState: 0)
        default:
            return false
        }
        return true
    }

    private static func run(_ body: @escaping @MainActor () async throws -> Void) {
        motion?.cancel()
        motion = Task { @MainActor in try? await body() }
    }

    private static func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }

    private static func edit(_ fixture: StudioFilamentUIFixture, _ key: String, _ change: (inout [String: Any]) -> Void) {
        var device = fixture.report["device"] as? [String: Any] ?? [:]
        var part = device[key] as? [String: Any] ?? [:]
        change(&part)
        device[key] = part
        fixture.report["device"] = device
    }

    private static func editHolder(_ fixture: StudioFilamentUIFixture, _ change: (inout [String: Any]) -> Void) {
        edit(fixture, "holder", change)
    }

    private static func extruderState(_ fixture: StudioFilamentUIFixture) -> Int {
        int(((fixture.report["device"] as? [String: Any])?["extruder"] as? [String: Any])?["state"]) ?? 2
    }

    private static func setExtruderState(_ fixture: StudioFilamentUIFixture, current: Int, target: Int, switchState: Int) {
        edit(fixture, "extruder") { extruder in
            let old = int(extruder["state"]) ?? 2
            let kept = old & ~((0xF << 4) | (0xF << 8) | (0x7 << 12))
            extruder["state"] = kept | (current << 4) | (target << 8) | (switchState << 12)
        }
    }

    private static func holderStat(_ fixture: StudioFilamentUIFixture) -> Int {
        int(((fixture.report["device"] as? [String: Any])?["holder"] as? [String: Any])?["stat"]) ?? -1
    }

    private static func nozzles(_ fixture: StudioFilamentUIFixture) -> [[String: Any]] {
        ((fixture.report["device"] as? [String: Any])?["nozzle"] as? [String: Any])?["info"] as? [[String: Any]] ?? []
    }

    private static func readingCount(_ fixture: StudioFilamentUIFixture) -> Int {
        let state = int(((fixture.report["device"] as? [String: Any])?["nozzle"] as? [String: Any])?["state"]) ?? 0
        return (state >> 4) & 0xF
    }

    private static func setReading(_ fixture: StudioFilamentUIFixture, count: Int, index: Int) {
        edit(fixture, "nozzle") { $0["state"] = (count << 4) | (index << 8) }
    }

    /// A read confirms the hotend: Unknown becomes a known standard 0.4 mm hotend,
    /// "not confirmed" becomes confirmed. An abnormal hotend stays in Error.
    private static func markRead(_ fixture: StudioFilamentUIFixture, id: Int) {
        edit(fixture, "nozzle") { nozzle in
            var list = nozzle["info"] as? [[String: Any]] ?? []
            guard let index = list.firstIndex(where: { int($0["id"]) == id }) else { return }
            let stat = int(list[index]["stat"]) ?? 0
            if (stat >> 1) & 3 == 2 {
                list[index]["stat"] = 0
                list[index]["diameter"] = 0.4
                list[index]["type"] = "HS00"
            } else {
                list[index]["stat"] = stat & ~1
            }
            nozzle["info"] = list
        }
    }
}
#endif
