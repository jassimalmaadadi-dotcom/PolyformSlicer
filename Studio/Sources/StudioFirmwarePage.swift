import SwiftUI

// Bambu Studio's Firmware Update page (Device → Update: UpgradePanel /
// MachineInfoPanel, spec 11) as a READ-ONLY page: the printer's firmware and
// every module's version, grouped as Bambu groups them, the printer's own
// upgrade_state (progress, "new version available", forced and consistency
// update requests), and a version refresh.
//
// The owner does not allow this app to change printer firmware. The only
// command here is Bambu's read-only version query (info.get_version). Bambu's
// upgrade_confirm, consistency_confirm, start, wtm_upgrade and
// mc_for_ams_firmware_upgrade are never sent; when the printer asks for an
// update, the page says to confirm it on the printer. (holder_nozzle_refresh,
// the hotend rack's "Read All", is a read and lives on the Hotends page.)

enum StudioFirmwareCommand {
    /// "envelope.command" routes this feature may publish (StudioMQTTCodec.appCommandRoutes).
    static let routes: Set<String> = ["info.get_version"]
    /// Bambu's envelope for the version query.
    static let envelope = "info"
    /// DeviceManager.cpp command_get_version: {"info":{"command":"get_version","sequence_id":"<n>"}}.
    /// The store adds sequence_id.
    static func getVersion() -> [String: Any] { ["command": "get_version"] }
    /// Bambu commands from this page and its dialogs that this app never sends
    /// (DevUpgradeCtrl.cpp, DevNozzleRackCtrl.cpp, DevFilaAmsSettingCtrl.cpp).
    static let neverSent: Set<String> = [
        "upgrade.upgrade_confirm", "upgrade.consistency_confirm", "upgrade.start", "upgrade.wtm_upgrade",
        "upgrade.mc_for_ams_firmware_upgrade",
    ]
}

// MARK: - upgrade_state

/// push_status upgrade_state (+ cfg bit 2), decoded as Bambu Studio's
/// DevUpgrade::ParseUpgrade_V1_0 / ParseUpgradeDisplayState do. Read-only.
struct StudioFirmwareUpgradeState: Equatable, Sendable {
    /// DevFirmwareUpgradeState (DevDefs.h): DC = -1 … UpgradingFinished = 3.
    enum Display: Int, Sendable {
        case notReported = -1, unavailable = 0, available = 1, inProgress = 2, finished = 3
    }

    /// One new_ver_list entry: {name, cur_ver, new_ver}.
    struct NewVersion: Equatable, Sendable {
        let name: String
        let current: String
        let target: String
        /// The printer offers a different version for this module.
        var isNewer: Bool { !target.isEmpty && target != current }
    }

    /// upgrade_state was present in the report.
    var isReported = false
    /// DOWNLOADING, FLASHING, UPGRADE_REQUEST, PRE_FLASH_START, PRE_FLASH_SUCCESS,
    /// UPGRADE_SUCCESS, DOWNLOAD_FAIL, FLASH_FAIL, PRE_FLASH_FAIL, UPGRADE_FAIL,
    /// HOTEND_INFO_REFRESHING, VERSIONG_CHECKING (sic), IDLE or empty.
    var status = ""
    /// progress: a numeric string; anything non-numeric is 0 (std::stoi).
    var progress = 0
    var message = ""
    var module = ""
    /// 0 ok, -1 download, -2 verify, -3 flash, -4 printing (DevUpgrade.cpp).
    var errorCode = 0
    /// new_version_state: 0 invalid, 1 new version available, 2 none.
    var newVersionState: Int?
    /// consistency_request: the firmware needs a repair update before printing.
    var consistencyRequest = false
    /// force_upgrade, overridden by cfg bit 2 whenever cfg is reported.
    var forceUpgrade = false
    /// ota_new_version_number, else new_ver_list["ota"].new_ver.
    var otaNewVersion = ""
    /// new_ver_list keyed by module name (a later duplicate wins, as in Bambu's map).
    var newVersions: [String: NewVersion] = [:]
    /// dis_state, or derived from status on firmware without it.
    var display: Display = .notReported
    /// ams_new_version_number (old protocol only; never parsed when cfg/fun/aux/stat are all present).
    var legacyAMSNewVersion: String?

    init() {}

    init(report: [String: PrinterJSON]) {
        if let state = report["upgrade_state"]?.object {
            isReported = true
            status = state["status"]?.text ?? ""
            progress = Self.percent(state["progress"])
            message = state["message"]?.text ?? ""
            module = state["module"]?.text ?? ""
            errorCode = state["err_code"]?.integer ?? 0
            newVersionState = state["new_version_state"]?.integer
            consistencyRequest = state["consistency_request"]?.bool ?? false
            forceUpgrade = state["force_upgrade"]?.bool ?? false
            otaNewVersion = state["ota_new_version_number"]?.text ?? ""
            for case let .object(item) in state["new_ver_list"]?.array ?? [] {
                guard let name = item["name"]?.nonemptyText else { continue }
                let entry = NewVersion(name: name, current: item["cur_ver"]?.text ?? "", target: item["new_ver"]?.text ?? "")
                newVersions[name] = entry
                if name == "ota", otaNewVersion.isEmpty { otaNewVersion = entry.target }
            }
            display = Self.display(state, status: status, newVersionState: newVersionState)
            let newProtocol = ["cfg", "fun", "aux", "stat"].allSatisfy { report[$0] != nil }
            if !newProtocol { legacyAMSNewVersion = state["ams_new_version_number"]?.nonemptyText }
        }
        // DevUpgrade.cpp: cfg bit 2 (when cfg is a non-empty string) overrides
        // force_upgrade. Read as hex nibbles, so a long cfg cannot overflow.
        if let cfg = report["cfg"]?.text, !cfg.isEmpty, let bit = StudioFlagBits.hex(cfg, bit: 2) {
            forceUpgrade = bit
        }
    }

    static let inProgressStatuses: Set<String> = ["DOWNLOADING", "FLASHING", "UPGRADE_REQUEST", "PRE_FLASH_START", "PRE_FLASH_SUCCESS"]
    static let finishedStatuses: Set<String> = ["UPGRADE_SUCCESS", "DOWNLOAD_FAIL", "FLASH_FAIL", "PRE_FLASH_FAIL", "UPGRADE_FAIL"]
    static let failedStatuses: Set<String> = ["DOWNLOAD_FAIL", "FLASH_FAIL", "PRE_FLASH_FAIL", "UPGRADE_FAIL"]

    private static func display(_ state: [String: PrinterJSON], status: String, newVersionState: Int?) -> Display {
        // A dis_state that is not an integer is read like firmware without it
        // (Bambu Studio would drop the rest of that report instead).
        if let value = state["dis_state"]?.integer { return Display(rawValue: value) ?? .notReported }
        if inProgressStatuses.contains(status) { return .inProgress }
        if finishedStatuses.contains(status) { return .finished }
        return newVersionState == 1 ? .available : .unavailable
    }

    /// std::stoi semantics: leading spaces, optional sign, leading digits; else 0.
    /// A JSON number (Bambu would ignore it) is read as its integer value.
    static func percent(_ value: PrinterJSON?) -> Int {
        guard let value else { return 0 }
        if case .string(let text) = value {
            var rest = Substring(text).drop { $0 == " " || $0 == "\t" || $0 == "\n" }
            var sign = ""
            if let first = rest.first, first == "-" || first == "+" { sign = String(first); rest = rest.dropFirst() }
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, let parsed = Int(sign + String(digits)), let fits = Int32(exactly: parsed) else { return 0 }
            return Int(fits)
        }
        return value.number.flatMap { number -> Int? in number.isFinite && abs(number) < 1e9 ? Int(number) : nil } ?? 0
    }

    /// An update (or Bambu's version check / hotend read) is running.
    var isUpdating: Bool { display == .inProgress }
    /// Every *_FAIL status counts as a failure. (Bambu Studio only checks
    /// UPGRADE_FAIL and would call a FLASH_FAIL "successful".)
    var isFailed: Bool { display == .finished && Self.failedStatuses.contains(status) }
    /// The percent to draw, 0…100.
    var displayPercent: Int { min(100, max(0, progress)) }

    /// MachineInfoPanel::show_status texts; nil when no progress is shown.
    var progressTitle: String? {
        switch display {
        case .inProgress:
            switch status {
            case "HOTEND_INFO_REFRESHING": return "Refreshing hotend information…"
            case "VERSIONG_CHECKING": return "Checking version…"
            default: return "Updating"
            }
        case .finished: return isFailed ? "Updating failed" : "Updating successful"
        case .notReported, .unavailable, .available: return nil
        }
    }

    /// DevUpgrade::GetUpgradeErrCodeStr for a failed update (Bambu has no caller for it).
    var failureDetail: String? {
        guard isFailed else { return nil }
        switch errorCode {
        case 0: return nil
        case -1: return "Downloading failed."
        case -2: return "Verification failed."
        default: return "Update failed."
        }
    }

    // Bambu Studio's texts (UpgradePanel.cpp). The questions are Bambu's own
    // dialog text; here they are answered on the printer, never from Studio.
    static let forcePromptText = "An important update was detected and needs to be run before printing can continue. Do you want to update now? You can also update later from 'Upgrade firmware'."
    static let consistencyPromptText = "The firmware version is abnormal. Repairing and updating are required before printing. Do you want to update now? You can also update later on printer or update next time starting the studio."
    static let confirmElsewhereText = "Confirm it on the printer's screen or in Bambu Handy."
    static let powerWarningTitle = "Do not power off"
    static let powerWarningText = "Do not turn off the power while the printer is updating."
}

// MARK: - Modules

/// One version cell, following UpgradePanel.cpp's text rules.
struct StudioFirmwareVersion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// "-": not reported, or hidden while an update runs.
        case unavailable
        /// "cur(Latest version)".
        case latest
        /// "cur" with no claim either way.
        case plain
        /// "cur->new" with Bambu's green new-version dot.
        case newer(String)
    }
    var current: String
    var kind: Kind

    static let unavailable = StudioFirmwareVersion(current: "", kind: .unavailable)

    var hasNewVersion: Bool { if case .newer = kind { return true }; return false }
    var target: String? { if case .newer(let value) = kind { return value }; return nil }

    /// The label exactly as Bambu Studio writes it (without the Beta suffix:
    /// the module flag, hw_ver and sn are never read).
    var bambuText: String {
        switch kind {
        case .unavailable: return "-"
        case .latest: return current + "(Latest version)"
        case .plain: return current
        case .newer(let target): return current + "->" + target
        }
    }
}

struct StudioFirmwareModuleRow: Identifiable, Equatable, Sendable {
    enum Group: Equatable, Sendable { case printer, ams, accessory, hotend, other }
    /// The get_version module name ("ota", "n3f/0", "wtm/16", ...).
    let id: String
    /// Bambu's display name.
    let name: String
    let group: Group
    let version: StudioFirmwareVersion
}

/// The reported modules grouped like Bambu Studio's Update page: printer
/// (ota), AMS units, accessories, hotends; plus every other module so no
/// reported version is hidden. Serials are never part of this model.
struct StudioFirmwareInventory: Equatable, Sendable {
    var printer: StudioFirmwareModuleRow?
    var ams: [StudioFirmwareModuleRow] = []
    var accessories: [StudioFirmwareModuleRow] = []
    var hotends: [StudioFirmwareModuleRow] = []
    var other: [StudioFirmwareModuleRow] = []

    var rows: [StudioFirmwareModuleRow] { (printer.map { [$0] } ?? []) + ams + accessories + hotends + other }
    var isEmpty: Bool { rows.isEmpty }
    var hasNewVersion: Bool { rows.contains { $0.version.hasNewVersion } }

    /// UpgradePanel.cpp ACCESSORY_DISPLAY_STR.
    static let accessoryDisplayNames: [String: String] = [
        "N3F": "AMS 2 PRO", "N3S": "AMS HT", "O2L_PC": "Air Pump", "O2L_10B": "Laser 10W", "O2L_40B": "Laser 40W",
        "O2L_PCM": "Cutting Module", "O2L_ACM": "Active Cutting Module", "O2L_UCM": "Ultrasonic Cutting Module",
        "O2L-LFA": "Rotary Attachment", "O2L-AFP": "Auto Fire Extinguishing System", "O2L-FTS": "Filament Track Switch",
    ]
    /// DeviceManager.cpp get_ams_version: module types that are AMS units.
    static let amsTypes: Set<String> = ["ams", "ams_f1", "n3f", "n3s"]
    /// store_version_info (DevFirmware.h) tests product_name in this order;
    /// "wtm" module names (hotends) are tested between Rotary and Exhaust Fan.
    static let accessoryMarkersBeforeHotends = ["Air Pump", "Laser", "Cutting Module", "Extinguishing System", "Rotary"]
    static let accessoryMarkersAfterHotends = ["Exhaust Fan", "Filament Buffer", "Filament Track"]
    /// MachineInfoPanel card order.
    static let accessoryDisplayOrder = ["Filament Buffer", "Cutting Module", "Laser", "Air Pump", "Extinguishing System",
                                        "Rotary", "Filament Track", "Exhaust Fan"]

    /// Modules from the snapshot (version and product name only).
    init(modules: [String: StudioPrinterFirmwareModule], upgrade: StudioFirmwareUpgradeState) {
        self.init(reported: modules.mapValues(StudioFirmwareReportedModule.init), upgrade: upgrade)
    }

    init(reported modules: [String: StudioFirmwareReportedModule], upgrade: StudioFirmwareUpgradeState) {
        var ams: [(number: Int, row: StudioFirmwareModuleRow)] = []
        var accessories: [(order: Int, row: StudioFirmwareModuleRow)] = []
        var hotends: [(order: Int, row: StudioFirmwareModuleRow)] = []
        for (name, module) in modules {
            switch Self.group(name: name, productName: module.productName) {
            case .printer:
                printer = .init(id: name, name: module.productName ?? "Printer", group: .printer,
                                version: Self.printerVersion(module, upgrade: upgrade))
            case .ams:
                guard let key = Self.amsKey(name) else { continue }
                ams.append((key.number, .init(id: name, name: Self.amsName(name, module: module), group: .ams,
                                               version: Self.amsVersion(name, module: module, upgrade: upgrade))))
            case .accessory:
                let product = module.productName ?? name
                let order = Self.accessoryDisplayOrder.firstIndex { product.contains($0) } ?? Self.accessoryDisplayOrder.count
                accessories.append((order, .init(id: name, name: product, group: .accessory,
                                                 version: Self.listedVersion(name, module: module, upgrade: upgrade))))
            case .hotend:
                let label = Self.hotendLabel(name, productName: module.productName)
                hotends.append((label.order, .init(id: name, name: label.name, group: .hotend,
                                                   version: Self.listedVersion(name, module: module, upgrade: upgrade))))
            case .other:
                other.append(.init(id: name, name: Self.otherName(name, productName: module.productName), group: .other,
                                   version: Self.listedVersion(name, module: module, upgrade: upgrade)))
            }
        }
        // Units of one type in ascending ID order (Bambu's std::map<int>), keyed
        // by the full name so ams/0 and n3f/0 can't hide each other.
        let sortedAMS = ams.sorted { ($0.number, $0.row.id) < ($1.number, $1.row.id) }.map(\.row)
        // Bambu shows product_name verbatim; two units with the same product
        // name get their number added so the rows stay distinguishable.
        let names = Dictionary(grouping: sortedAMS, by: \.name)
        self.ams = sortedAMS.map { row -> StudioFirmwareModuleRow in
            guard names[row.name, default: []].count > 1, let key = Self.amsKey(row.id) else { return row }
            return .init(id: row.id, name: row.name + "-\(key.displayNumber)", group: row.group, version: row.version)
        }
        self.accessories = accessories.sorted { ($0.order, $0.row.name, $0.row.id) < ($1.order, $1.row.name, $1.row.id) }.map(\.row)
        self.hotends = hotends.sorted { ($0.order, $0.row.id) < ($1.order, $1.row.id) }.map(\.row)
        self.other = other.sorted { $0.id < $1.id }
    }

    static func group(name: String, productName: String?) -> StudioFirmwareModuleRow.Group {
        if name == "ota" { return .printer }
        if amsKey(name) != nil { return .ams }
        let product = productName ?? ""
        if accessoryMarkersBeforeHotends.contains(where: { product.contains($0) }) { return .accessory }
        if name.contains("wtm") { return .hotend }
        if accessoryMarkersAfterHotends.contains(where: { product.contains($0) }) { return .accessory }
        return .other
    }

    /// "<type>/<n>" for an AMS type; displayNumber is Bambu's ams_id + 1
    /// (AMS HT units use IDs 128…135).
    static func amsKey(_ name: String) -> (type: String, number: Int, displayNumber: Int)? {
        let parts = name.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, amsTypes.contains(String(parts[0])), let number = Int(parts[1]), number >= 0 else { return nil }
        return (String(parts[0]), number, (number >= 128 ? number - 128 : number) + 1)
    }

    /// product_name, else the upper-cased type through ACCESSORY_DISPLAY_STR plus
    /// "-<ams_id + 1>" ("n3f/0" → "AMS 2 PRO-1", "n3s/128" → "AMS HT-1", "ams/1" → "AMS-2").
    static func amsName(_ name: String, module: StudioFirmwareReportedModule) -> String {
        if let product = module.productName { return product }
        guard let key = amsKey(name) else { return name }
        if key.type == "ams_f1" { return "AMS Lite" }
        let type = key.type.uppercased()
        return (accessoryDisplayNames[type] ?? type) + "-\(key.displayNumber)"
    }

    /// Hotends Info rows: "Right hotend" is the right extruder's hotend (wtm),
    /// "Rack slot 1"…"6" the rack positions (wtm/16…wtm/21). Any other hotend module keeps its name.
    static func hotendLabel(_ name: String, productName: String?) -> (name: String, order: Int) {
        if name == "wtm" { return ("Right hotend", 0) }
        if name.hasPrefix("wtm/"), let number = Int(name.dropFirst(4)), (16...21).contains(number) {
            return ("Rack slot \(number - 15)", number - 15)
        }
        return (productName ?? name, 100)
    }

    static func otherName(_ name: String, productName: String?) -> String {
        if let productName { return productName }
        return name == "ext" ? "Extension Board" : name
    }

    // Version cells. Bambu Studio writes "(Latest version)" whenever it has no
    // newer version; here it is only shown when the printer positively says
    // so (a matching new_ver_list entry, a module sw_new_ver equal to its
    // version, or new_version_state 2 for the printer). Otherwise the version
    // is shown on its own.

    /// MachineInfoPanel::update_version_text (no Beta suffix: see bambuText).
    static func printerVersion(_ module: StudioFirmwareReportedModule?, upgrade: StudioFirmwareUpgradeState) -> StudioFirmwareVersion {
        if upgrade.isUpdating { return .unavailable }
        let current = module?.firmware
        let entry = upgrade.newVersions["ota"]
        if let entry, entry.isNewer {
            return .init(current: entry.current.isEmpty ? (current ?? "-") : entry.current, kind: .newer(entry.target))
        }
        guard let current else { return .unavailable }
        // Old protocol: new_version_state 1 + ota_new_version_number.
        if upgrade.newVersionState == 1, !upgrade.otaNewVersion.isEmpty, upgrade.otaNewVersion != current {
            return .init(current: current, kind: .newer(upgrade.otaNewVersion))
        }
        if let target = module?.newVersion, target != current { return .init(current: current, kind: .newer(target)) }
        let positive = entry != nil || upgrade.newVersionState == 2 || module?.newVersion == current
        return .init(current: current, kind: positive ? .latest : .plain)
    }

    /// MachineInfoPanel::update_ams_ext: the module's own sw_new_ver first, then
    /// new_ver_list matched by the exact module name; Bambu's own key
    /// ("ams/<ams_id>" for every AMS type) is the fallback, used only when that
    /// entry's current version is this unit's.
    static func amsVersion(_ name: String, module: StudioFirmwareReportedModule, upgrade: StudioFirmwareUpgradeState) -> StudioFirmwareVersion {
        if upgrade.isUpdating { return .unavailable }
        guard let current = module.firmware else { return .unavailable }
        if let target = module.newVersion, target != current { return .init(current: current, kind: .newer(target)) }
        if upgrade.newVersions.isEmpty {
            // Old protocol: new_version_state 1 + ams_new_version_number.
            if upgrade.newVersionState == 1, let target = upgrade.legacyAMSNewVersion, target != current {
                return .init(current: current, kind: .newer(target))
            }
            return .init(current: current, kind: module.newVersion == current ? .latest : .plain)
        }
        var entry = upgrade.newVersions[name]
        if entry == nil, let key = amsKey(name) {
            let fallback = key.type == "ams_f1" ? upgrade.newVersions["ams_f1"] : upgrade.newVersions["ams/\(key.displayNumber - 1)"]
            if let fallback, fallback.current.isEmpty || fallback.current == current { entry = fallback }
        }
        guard let entry else { return .init(current: current, kind: module.newVersion == current ? .latest : .plain) }
        let shown = entry.current.isEmpty ? current : entry.current
        return entry.isNewer ? .init(current: shown, kind: .newer(entry.target)) : .init(current: shown, kind: .latest)
    }

    /// Accessories (uiDeviceUpdateVersion), hotends and other modules: the
    /// module's own sw_new_ver, then new_ver_list by exact name.
    static func listedVersion(_ name: String, module: StudioFirmwareReportedModule,
                              upgrade: StudioFirmwareUpgradeState) -> StudioFirmwareVersion {
        guard let current = module.firmware else { return .unavailable }
        if let target = module.newVersion, target != current { return .init(current: current, kind: .newer(target)) }
        if let entry = upgrade.newVersions[name] {
            let shown = entry.current.isEmpty ? current : entry.current
            return entry.isNewer ? .init(current: shown, kind: .newer(entry.target)) : .init(current: shown, kind: .latest)
        }
        return .init(current: current, kind: module.newVersion == current ? .latest : .plain)
    }
}

/// One get_version module as shown on the page. Serials are never kept.
struct StudioFirmwareReportedModule: Equatable, Sendable {
    var firmware: String?
    var productName: String?
    /// sw_new_ver, or new_ver when the module also carries `visible`
    /// (DeviceManager.cpp). Only get_version replies read by this page carry
    /// it; the snapshot's version table does not.
    var newVersion: String?

    init(firmware: String?, productName: String?, newVersion: String? = nil) {
        self.firmware = firmware; self.productName = productName; self.newVersion = newVersion
    }

    init(_ module: StudioPrinterFirmwareModule) { self.init(firmware: module.firmware, productName: module.productName) }

    /// info.module[] of a get_version reply (the info object), or nil when the
    /// reply has no module list. A module without a name is skipped; for a
    /// duplicate name the first entry wins (Bambu's emplace). sn, hw_ver and
    /// flag are not read.
    static func parse(reply: [String: Any]) -> [String: StudioFirmwareReportedModule]? {
        guard case .object(let info) = PrinterJSON(reply), let list = info["module"]?.array else { return nil }
        var result: [String: StudioFirmwareReportedModule] = [:]
        for case let .object(module) in list {
            guard let name = module["name"]?.nonemptyText, result[name] == nil else { continue }
            let newVersion = module["visible"] != nil && module["new_ver"] != nil
                ? module["new_ver"]?.nonemptyText : module["sw_new_ver"]?.nonemptyText
            result[name] = .init(firmware: module["sw_ver"]?.nonemptyText,
                                 productName: module["product_name"]?.nonemptyText, newVersion: newVersion)
        }
        return result
    }

    /// name → version, for telling whether a reply changed anything.
    static func versions(_ modules: [String: StudioFirmwareReportedModule]) -> [String: String] {
        modules.mapValues { $0.firmware ?? "" }
    }
}

// MARK: - Version queries

/// Bambu's read-only version query (info.get_version) for the Update page:
/// once when the page opens (at most every 30 s per printer), when the
/// report's online.version changes, when an update finishes, and on Refresh.
/// One query at a time, never retried. The reply is read here (the store
/// hands command replies to their sender), so the page shows the module list
/// from the newest reply until the snapshot's own version table changes.
@MainActor final class StudioFirmwareVersionStore: ObservableObject {
    static let shared = StudioFirmwareVersionStore()
    static let openQueryInterval: TimeInterval = 30
    static let answerTimeout: TimeInterval = 10

    enum Status: Equatable, Sendable {
        case idle, asking, updated, unchanged, noAnswer, failed(String)
        var text: String? {
            switch self {
            case .idle: return nil
            case .asking: return "Asking the printer for its versions…"
            case .updated: return "Versions updated."
            case .unchanged: return "No change. The printer reported the same versions."
            case .noAnswer: return "The printer hasn't answered yet."
            case .failed(let text): return text
            }
        }
    }

    /// The newest get_version reply read here, with the snapshot's version
    /// table when it arrived: once the snapshot's table differs, it is newer.
    struct Record: Equatable, Sendable {
        var modules: [String: StudioFirmwareReportedModule]
        var snapshotBaseline: [String: StudioPrinterFirmwareModule]
    }

    @Published private(set) var records: [String: Record] = [:]
    @Published private(set) var statuses: [String: Status] = [:]
    private var lastQuery: [String: Date] = [:]
    private var lastOnlineVersion: [String: Int] = [:]
    private var lastDisplay: [String: StudioFirmwareUpgradeState.Display] = [:]
    private var wanted: Set<String> = []
    private var sentVersions: [String: [String: String]] = [:]

    func status(_ printer: String?) -> Status { printer.flatMap { statuses[$0] } ?? .idle }
    func wantsQuery(_ printer: String) -> Bool { wanted.contains(printer) }

    /// The modules to show: the newest reply read here while the snapshot's
    /// table is unchanged since, else the snapshot's table.
    func modules(printer: String?, snapshot: StudioPrinterSnapshot) -> [String: StudioFirmwareReportedModule] {
        if let printer, let record = records[printer], record.snapshotBaseline == snapshot.firmwareModuleMetadata {
            return record.modules
        }
        return snapshot.firmwareModuleMetadata.mapValues(StudioFirmwareReportedModule.init)
    }

    /// The page opened: one query unless one was sent in the last 30 s.
    func pageAppeared(printer: String, now: Date = Date()) {
        if let last = lastQuery[printer], now.timeIntervalSince(last) < Self.openQueryInterval { return }
        wanted.insert(printer)
    }

    /// Report facts while the page is shown. A changed online.version (the
    /// printer bumps it on module hot-plug) or an update reaching "finished"
    /// asks for a query (DeviceManager.cpp, DevUpgrade.cpp). The first value
    /// seen is only recorded. A late answer that reaches the snapshot after
    /// "hasn't answered" still counts as updated.
    func observe(printer: String, onlineVersion: Int?, display: StudioFirmwareUpgradeState.Display,
                 shown: [String: StudioFirmwareReportedModule]) {
        if let onlineVersion {
            if let last = lastOnlineVersion[printer], last != onlineVersion { wanted.insert(printer) }
            lastOnlineVersion[printer] = onlineVersion
        }
        if display == .finished, let last = lastDisplay[printer], last != .finished { wanted.insert(printer) }
        lastDisplay[printer] = display
        if statuses[printer] == .noAnswer, let sent = sentVersions[printer],
           StudioFirmwareReportedModule.versions(shown) != sent {
            statuses[printer] = .updated
        }
    }

    /// Sends a wanted query once the connection is free.
    func sendWantedQuery(device: StudioDeviceStore, printer: String, shown: [String: StudioFirmwareReportedModule]) {
        guard wanted.contains(printer) else { return }
        query(device: device, printer: printer, shown: shown, automatic: true)
    }

    func canQuery(device: StudioDeviceStore, printer: String?) -> Bool {
        guard let printer else { return false }
        return device.canSendControlCommands && device.controlCommandInFlight == nil && statuses[printer] != .asking
    }

    /// Sends get_version once and reads the reply (never retried).
    func query(device: StudioDeviceStore, printer: String, shown: [String: StudioFirmwareReportedModule], automatic: Bool) {
        guard canQuery(device: device, printer: printer) else { return }
        noteQuerySent(printer: printer, shown: shown)
        let before = sentVersions[printer] ?? [:]
        Task {
            let result: Result<[String: Any], Error>
            do {
                result = .success(try await device.sendControlCommand(
                    StudioFirmwareCommand.getVersion(), envelope: StudioFirmwareCommand.envelope,
                    timeout: Self.answerTimeout, awaitReply: true))
            } catch { result = .failure(error) }
            complete(printer: printer, result: result, sentVersions: before,
                     snapshotBaseline: device.snapshot?.firmwareModuleMetadata ?? [:], automatic: automatic)
        }
    }

    func noteQuerySent(printer: String, shown: [String: StudioFirmwareReportedModule], at date: Date = Date()) {
        wanted.remove(printer)
        lastQuery[printer] = date
        sentVersions[printer] = StudioFirmwareReportedModule.versions(shown)
        statuses[printer] = .asking
    }

    /// The reply (or failure). "Versions updated" only when the reply's
    /// versions differ from those shown when the query was sent. Automatic
    /// queries stay quiet unless versions changed or the printer didn't answer.
    func complete(printer: String, result: Result<[String: Any], Error>, sentVersions before: [String: String],
                  snapshotBaseline: [String: StudioPrinterFirmwareModule], automatic: Bool) {
        let outcome: Status
        switch result {
        case .success(let reply):
            if let modules = StudioFirmwareReportedModule.parse(reply: reply) {
                records[printer] = Record(modules: modules, snapshotBaseline: snapshotBaseline)
                outcome = StudioFirmwareReportedModule.versions(modules) != before ? .updated : .unchanged
            } else {
                outcome = .failed("The printer didn't send its version list.")
            }
        case .failure(let error):
            if let error = error as? StudioFilamentCommandError, error == .busy {
                // Another command was waiting; ask again once it is done.
                if automatic { wanted.insert(printer) }
                outcome = .failed("Another printer command is still waiting for an answer. Try again in a moment.")
            } else if let error = error as? StudioFilamentCommandError, error == .unconfirmed || error == .receivedUnconfirmed {
                outcome = .noAnswer
            } else {
                outcome = .failed(error.localizedDescription)
            }
        }
        switch (automatic, outcome) {
        case (true, .unchanged), (true, .failed): statuses[printer] = .idle
        default: statuses[printer] = outcome
        }
    }
}

extension StudioPrinterSnapshot {
    /// upgrade_state and cfg bit 2 from the merged report.
    var firmwareUpgradeState: StudioFirmwareUpgradeState { .init(report: reportTree) }
    /// Every reported module, grouped like Bambu Studio's Update page.
    var firmwareInventory: StudioFirmwareInventory { .init(modules: firmwareModuleMetadata, upgrade: firmwareUpgradeState) }
    /// print.online.version: the printer bumps it when modules change.
    var firmwareOnlineVersion: Int? { reportTree["online"]?.object?["version"]?.integer }
    /// fun bit 60: the printer has a hotend rack ("Hotends on Rack").
    var firmwareReportsHotendRack: Bool {
        reportedFlags["fun"].flatMap { StudioFlagBits.hex($0, bit: 60) } == true
    }
    /// Bambu's model label ("Bambu Lab H2C").
    var firmwareModelName: String {
        if let productName { return productName }
        if ["O1C", "O1C2", "O1C2-V2"].contains(printerModel ?? "") { return "Bambu Lab H2C" }
        return "Unknown"
    }
}

// MARK: - Page

struct StudioFirmwarePage: View {
    @ObservedObject var device: StudioDeviceStore
    let snapshot: StudioPrinterSnapshot
    var displayOnly = false
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 13
    @ScaledMetric(relativeTo: .subheadline) private var valueSize: CGFloat = 15
    @ObservedObject private var versions = StudioFirmwareVersionStore.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// What starts an automatic version query (only values derived from the
    /// report: StudioPrinterSnapshot's equality ignores reportTree).
    private struct QueryTrigger: Equatable {
        let onlineVersion: Int?
        let display: StudioFirmwareUpgradeState.Display
        let ready: Bool
        let versions: [String: StudioPrinterFirmwareModule]
    }

    private var labelFont: Font { .system(size: labelSize) }
    private var valueFont: Font { .system(size: valueSize) }

    var body: some View {
        let upgrade = snapshot.firmwareUpgradeState
        let inventory = StudioFirmwareInventory(reported: versions.modules(printer: printer, snapshot: snapshot), upgrade: upgrade)
        VStack(alignment: .leading, spacing: 12) {
            printerSection(upgrade, inventory: inventory)
            if let title = upgrade.progressTitle { progressSection(upgrade, title: title) }
            if !upgrade.isUpdating {
                if upgrade.forceUpgrade {
                    prompt(StudioFirmwareUpgradeState.forcePromptText, id: "firmware.prompt.force")
                }
                if upgrade.consistencyRequest {
                    prompt(StudioFirmwareUpgradeState.consistencyPromptText, id: "firmware.prompt.consistency")
                }
                if inventory.hasNewVersion || upgrade.display == .available { availableNote }
            }
            LazyVGrid(columns: dynamicTypeSize.isAccessibilitySize ? [GridItem(.flexible())] :
                        [GridItem(.adaptive(minimum: 500), spacing: StudioSpace.x16, alignment: .top)],
                      alignment: .leading, spacing: StudioSpace.x16) {
                if !inventory.ams.isEmpty {
                    moduleSection("AMS", rows: inventory.ams, id: "firmware.ams", upgrade: upgrade)
                }
                if !inventory.accessories.isEmpty {
                    moduleSection("Accessories", rows: inventory.accessories, id: "firmware.accessories", upgrade: upgrade)
                }
                if !inventory.hotends.isEmpty || snapshot.firmwareReportsHotendRack {
                    moduleSection("Hotends", rows: inventory.hotends, id: "firmware.hotends", upgrade: upgrade,
                                  empty: "The printer hasn't reported hotend versions.")
                }
            }
            if !inventory.other.isEmpty {
                section {
                    DisclosureGroup("Other components") {
                        ForEach(inventory.other) { row in
                            versionRow(row.name, version: row.version, upgrade: upgrade, id: Self.rowID(row.id))
                        }
                    }
                    .studioFont(.sectionTitle)
                    .accessibilityIdentifier("firmware.other")
                }
            }
            if upgrade.isUpdating || (!inventory.hasNewVersion && upgrade.display != .available) {
                Text("Install firmware updates on the printer’s screen or in Bambu Handy.")
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("firmware.note")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("firmware.page")
        .frame(maxWidth: .infinity, alignment: .leading)
        // Bambu reads versions when the page is shown and when the printer changes.
        .onAppear { pageShown() }
        .onChange(of: printer) { pageShown() }
        .onChange(of: trigger) { queryIfWanted() }
    }

    /// The printer this page is about (in-memory key only; never shown).
    private var printer: String? { device.endpoint?.serial }

    private var trigger: QueryTrigger {
        QueryTrigger(onlineVersion: snapshot.firmwareOnlineVersion,
                     display: snapshot.firmwareUpgradeState.display,
                     ready: device.canSendControlCommands && device.controlCommandInFlight == nil,
                     versions: snapshot.firmwareModuleMetadata)
    }

    private func pageShown() {
        guard !displayOnly else { return }
        if let printer { versions.pageAppeared(printer: printer) }
        queryIfWanted()
    }

    private func queryIfWanted() {
        guard !displayOnly, let printer else { return }
        let shown = versions.modules(printer: printer, snapshot: snapshot)
        versions.observe(printer: printer, onlineVersion: snapshot.firmwareOnlineVersion,
                         display: snapshot.firmwareUpgradeState.display, shown: shown)
        versions.sendWantedQuery(device: device, printer: printer, shown: shown)
    }

    // MARK: Printer

    private func printerSection(_ upgrade: StudioFirmwareUpgradeState, inventory: StudioFirmwareInventory) -> some View {
        section {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(printerTitle).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("firmware.printer.name")
                Spacer(minLength: 8)
                let state = stateText(upgrade)
                Text(state).font(.caption.weight(.semibold))
                    .foregroundStyle(state == "Updating" ? StudioColor.warning : StudioColor.textSecondary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(StudioColor.raised, in: Capsule())
                    .accessibilityLabel("Printer state")
                    .accessibilityValue(state)
                    .accessibilityIdentifier("firmware.printer.state")
            }
            let fields = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x12))
                : AnyLayout(HStackLayout(alignment: .top, spacing: StudioSpace.x20))
            fields {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Model").font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    Text(snapshot.firmwareModelName).font(valueFont)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Model")
                .accessibilityValue(snapshot.firmwareModelName)
                .accessibilityIdentifier("firmware.printer.model")
                let version = inventory.printer?.version ?? .unavailable
                VStack(alignment: .leading, spacing: 4) {
                    Text("Version").font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    versionValue(version)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Version")
                .accessibilityValue(spokenVersion(version, upgrade: upgrade))
                .accessibilityIdentifier("firmware.printer.version")
            }
            if inventory.isEmpty {
                Text("The printer has not reported firmware versions yet.")
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("firmware.empty")
            }
            Divider()
            refreshControls
        }
        .accessibilityIdentifier("firmware.printer")
    }

    private var printerTitle: String { device.endpoint?.displayName ?? snapshot.firmwareModelName }

    /// The real state (spec §4.7) rather than Bambu's caption suffixes.
    private func stateText(_ upgrade: StudioFirmwareUpgradeState) -> String {
        if !device.statusIsFresh { return device.phase == .stale ? "Status is out of date" : "Offline" }
        if upgrade.isUpdating { return "Updating" }
        // MachineObject::can_abort.
        if ["PAUSE", "RUNNING", "SLICING", "PREPARE"].contains(snapshot.state ?? "") { return "Printing" }
        return "Idle"
    }

    // MARK: Refresh (info.get_version, read-only)

    private var canRefresh: Bool { versions.canQuery(device: device, printer: printer) }

    @ViewBuilder private var refreshControls: some View {
        let status = versions.status(printer)
        HStack(alignment: .center, spacing: 12) {
            Button {
                guard let printer else { return }
                versions.query(device: device, printer: printer,
                               shown: versions.modules(printer: printer, snapshot: snapshot), automatic: false)
            } label: {
                Label("Refresh versions", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.studioSecondary)
            .disabled(!canRefresh)
            .accessibilityIdentifier("firmware.refresh")
            if status == .asking {
                ProgressView().controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        Group {
            if let text = status.text {
                if case .failed = status {
                    Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.dangerText)
                } else {
                    Text(text).foregroundStyle(StudioColor.textSecondary)
                }
            } else if !device.canSendControlCommands {
                Text("Connect to the printer to refresh versions.")
                    .foregroundStyle(StudioColor.textSecondary)
            }
        }
        .font(labelFont)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("firmware.refresh.status")
    }

    // MARK: Progress and printer requests

    private func progressSection(_ upgrade: StudioFirmwareUpgradeState, title: String) -> some View {
        section {
            Text("Firmware update").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary).accessibilityAddTraits(.isHeader)
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(valueFont.weight(.semibold))
                    .foregroundStyle(upgrade.isFailed ? StudioColor.dangerText : StudioColor.textPrimary)
                    .accessibilityIdentifier("firmware.progress.title")
                Spacer(minLength: 8)
                Text("\(upgrade.displayPercent)%").font(valueFont.monospacedDigit())
                    .accessibilityIdentifier("firmware.progress.percent")
            }
            ProgressView(value: Double(upgrade.displayPercent), total: 100)
                // Live progress keeps the green (calm spec).
                .tint(upgrade.isFailed ? StudioColor.warning : StudioColor.accent)
                .accessibilityLabel(title)
                .accessibilityValue("\(upgrade.displayPercent) percent")
                .accessibilityIdentifier("firmware.progress.bar")
            if let detail = upgrade.failureDetail {
                Text(detail).font(labelFont).foregroundStyle(StudioColor.dangerText)
                    .accessibilityIdentifier("firmware.progress.detail")
            }
            if upgrade.isUpdating {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(StudioFirmwareUpgradeState.powerWarningTitle).font(valueFont.weight(.semibold))
                        Text(StudioFirmwareUpgradeState.powerWarningText).font(labelFont)
                    }
                } icon: {
                    Image(systemName: "bolt.trianglebadge.exclamationmark.fill")
                        .foregroundStyle(StudioColor.warning)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioColor.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("firmware.progress.powerWarning")
            }
        }
        .accessibilityIdentifier("firmware.progress")
    }

    /// Bambu's force / consistency pop-up text, answered on the printer only.
    private func prompt(_ text: String, id: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 6) {
                Text("Update firmware").font(valueFont.weight(.semibold))
                Text(text).font(labelFont)
                Text(StudioFirmwareUpgradeState.confirmElsewhereText).font(labelFont.weight(.semibold))
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.warning)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.warning.opacity(0.09), in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    private var availableNote: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text("A firmware update is available.").font(valueFont.weight(.semibold))
                Text("Polyform Slicer doesn't install firmware. Update from the printer's screen or in Bambu Handy.").font(labelFont)
            }
        } icon: {
            Image(systemName: "arrow.down.circle").foregroundStyle(StudioColor.textSecondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(StudioSpace.x16).frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("firmware.available")
    }

    // MARK: Modules

    private func moduleSection(_ title: String, rows: [StudioFirmwareModuleRow], id: String,
                               upgrade: StudioFirmwareUpgradeState, note: String? = nil, empty: String? = nil) -> some View {
        section {
            Text(title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary).accessibilityAddTraits(.isHeader)
            if let note {
                Text(note).font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if rows.isEmpty, let empty {
                Text(empty).font(labelFont).foregroundStyle(StudioColor.textSecondary)
            }
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider() }
                versionRow(row.name, version: row.version, upgrade: upgrade, id: Self.rowID(row.id))
            }
        }
        .accessibilityIdentifier(id)
    }

    /// "firmware.module.<name>" with "/" as "." (e.g. firmware.module.n3f.0).
    static func rowID(_ module: String) -> String {
        "firmware.module." + module.replacingOccurrences(of: "/", with: ".")
    }

    private func versionRow(_ title: String, version: StudioFirmwareVersion, upgrade: StudioFirmwareUpgradeState,
                            id: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(title).font(valueFont.weight(.medium)).fixedSize(horizontal: true, vertical: true)
                Spacer(minLength: 12)
                versionValue(version).fixedSize(horizontal: true, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(valueFont.weight(.medium))
                versionValue(version)
            }
        }
        .frame(minHeight: 32)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(spokenVersion(version, upgrade: upgrade))
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private func versionValue(_ version: StudioFirmwareVersion) -> some View {
        switch version.kind {
        case .unavailable:
            Text("-").font(valueFont).foregroundStyle(StudioColor.textSecondary)
        case .plain:
            Text(version.current).font(valueFont.monospacedDigit())
        case .latest:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(version.current).font(valueFont.monospacedDigit())
                Text("Latest version").font(labelFont).foregroundStyle(StudioColor.textSecondary)
            }
        case .newer(let target):
            VStack(alignment: .trailing, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(version.current).font(valueFont.monospacedDigit())
                    Image(systemName: "arrow.right").font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    Text(target).font(valueFont.monospacedDigit().weight(.semibold))
                }
                HStack(spacing: 5) {
                    Circle().fill(StudioColor.textPrimary).frame(width: 7, height: 7)
                    Text("New version available").font(labelFont.weight(.semibold)).foregroundStyle(StudioColor.textPrimary)
                }
            }
        }
    }

    private func spokenVersion(_ version: StudioFirmwareVersion, upgrade: StudioFirmwareUpgradeState) -> String {
        switch version.kind {
        case .unavailable: return upgrade.isUpdating ? "Hidden while updating" : "Not reported"
        case .plain: return version.current
        case .latest: return version.current + ", latest version"
        case .newer(let target): return version.current + ", New version available: " + target
        }
    }

    /// Match the grouped surfaces used by the main Device page.
    private func section<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        StudioCard(header: { EmptyView() }) {
            VStack(alignment: .leading, spacing: StudioSpace.x12) { content() }
        }
    }
}

// MARK: - Test printer

#if targetEnvironment(simulator)
extension StudioFilamentUIFixture {
    /// Test-printer behaviour for this feature's commands; false = not handled.
    /// info.get_version answers with the module list the way an H2C does (the
    /// reply also carries serials, which the app never keeps). The first query
    /// after attach also adds an upgrade_state offering a new AMS 2 Pro version.
    static let firmwareFixture: FeatureHandler = { fixture, envelope, name, _, reply in
        guard envelope == StudioFirmwareCommand.envelope, name == "get_version" else { return false }
        reply["module"] = StudioFilamentUIFixture.firmwareFixtureModules()
        if fixture.report["upgrade_state"] == nil {
            fixture.report["upgrade_state"] = [
                "status": "IDLE", "progress": "0", "message": "", "module": "", "err_code": 0,
                "new_version_state": 1, "consistency_request": false, "force_upgrade": false,
                "ota_new_version_number": "", "dis_state": 1,
                "new_ver_list": [["name": "n3f/0", "cur_ver": "04.00.00.00", "new_ver": "04.00.01.00"]],
            ] as [String: Any]
            fixture.publish()
        }
        return true
    }

    /// Synthetic get_version modules: the same OTA and AMS versions as the
    /// fixture's connect-time version report, plus boards and hotends.
    private static func firmwareFixtureModules() -> [[String: Any]] {
        func module(_ name: String, _ product: String, _ version: String, _ hardware: String, new: String = "") -> [String: Any] {
            ["name": name, "product_name": product, "sw_ver": version, "sw_new_ver": new, "hw_ver": hardware,
             "sn": "SYNTHETIC-" + name.uppercased().replacingOccurrences(of: "/", with: "-"), "flag": 3]
        }
        return [
            module("ota", "Bambu Lab H2C", "01.02.00.00", "OTA"),
            module("n3f/0", "", "04.00.00.00", "N3F05", new: "04.00.01.00"),
            module("n3s/128", "", "04.00.00.00", "N3S05", new: "04.00.00.00"),
            module("mc", "", "00.00.41.08", "MC07"),
            module("th", "", "00.00.12.03", "TH09"),
            module("wtm", "", "00.00.06.12", "WTM03"),
            module("wtm/16", "", "00.00.06.12", "WTM03"),
            module("wtm/18", "", "00.00.06.10", "WTM03"),
        ]
    }
}
#endif
