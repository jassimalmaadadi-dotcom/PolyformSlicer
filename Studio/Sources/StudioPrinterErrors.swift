import Combine
import SwiftUI
import UIKit

// Pinned English status descriptions are selected by model and serial prefix.
// Only a verified H2C can use the separately qualified action table.

// MARK: - Codes

/// The title Bambu gives a print_error from its level nibble (DeviceErrorDialog::parse_error_level).
enum StudioPrinterErrorLevel: Equatable, Sendable {
    case error, warning, info, unknown

    init(printError: Int) {
        switch (UInt32(truncatingIfNeeded: printError) & 0xF000) >> 12 {
        case 0x4: self = .error
        case 0x8: self = .warning
        case 0xC: self = .info
        default: self = .unknown
        }
    }

    var title: String {
        switch self {
        case .error: return "Error"
        case .warning: return "Warning"
        case .info: return "Info"
        case .unknown: return "Unknown"
        }
    }
}

/// print_error text forms (DevHMSQuery.cpp error_code_to_ecode, MachineObject::get_error_code_str).
enum StudioPrinterErrorCode {
    /// %08X: the dictionary / action-table key and the uiop notice's "err", e.g. 0300800A.
    static func ecode(_ printError: Int) -> String {
        String(format: "%08X", UInt32(truncatingIfNeeded: printError))
    }

    /// Bambu's display form, e.g. 0300-800A; empty for a negative code.
    static func display(_ printError: Int) -> String {
        guard printError >= 0 else { return "" }
        let hex = ecode(printError)
        return String(hex.prefix(4)) + "-" + String(hex.suffix(4))
    }

    /// Bambu reads print_error as a 32-bit int; zero or negative is "no error".
    static func isActive(_ printError: Int?) -> Bool {
        guard let printError else { return false }
        return Int32(truncatingIfNeeded: printError) > 0
    }
}

/// HMS message level (DevHMS.h HMSMessageLevel): code >> 16, 5 and above read as unknown.
enum StudioHMSSeverity: Int, Equatable, Sendable {
    case unknown = 0, fatal = 1, serious = 2, common = 3, info = 4

    var title: String {
        switch self {
        case .fatal: return "Fatal"
        case .serious: return "Serious"
        case .common: return "Common"
        case .info: return "Info"
        case .unknown: return "Unknown"
        }
    }
}

extension StudioPrinterHMS {
    /// attr bits 31-24, 23-16 and 15-8 (DevHMSItem::parse_hms_info).
    var moduleID: Int { Int(attr >> 24) }
    var moduleNumber: Int { Int((attr >> 16) & 0xFF) }
    var partID: Int { Int((attr >> 8) & 0xFF) }
    var severity: StudioHMSSeverity { StudioHMSSeverity(rawValue: Int(code >> 16)) ?? .unknown }

    /// Suppress this exact mainboard notice in the app's alerts.
    var isHiddenFromAlerts: Bool { attr == 0x0500_0200 && code == 0x0003_000A }

    /// DevHMSItem::get_long_error_code, the device_hms key: module, number, part,
    /// reserved, a literal 00, level (5+ written as 00) and message code.
    var longCode: String {
        String(format: "%02X%02X%02X%02X00%02X%04X", attr >> 24, (attr >> 16) & 0xFF, (attr >> 8) & 0xFF,
               attr & 0xFF, UInt32(severity.rawValue), code & 0xFFFF)
    }

    /// The part of the printer, from the module byte (names follow the H2C dictionary's texts).
    var moduleName: String {
        let number = moduleNumber
        func unit(_ name: String) -> String {
            switch number {
            case 0...7: return name + " " + String(Array("ABCDEFGH")[number])
            case 0xFE: return name + ", left extruder path"
            case 0xFF: return name + ", right extruder path"
            default: return name
            }
        }
        switch moduleID {
        case 0x03: return "Motion controller"
        case 0x05: return "Mainboard"
        case 0x07: return unit("AMS")
        case 0x08: return "Toolhead"
        case 0x0C: return "Camera and AI monitoring"
        case 0x10: return "Print file"
        case 0x12: return "AMS slot"
        case 0x18: return unit("AMS-HT")
        case 0x1A: return "Hotend rack"
        default: return String(format: "Module %02X", UInt32(moduleID))
        }
    }

    /// Bambu's wiki page for this notice (HMS.cpp get_hms_wiki_url). Studio adds the
    /// printer serial (&d=); the iPad leaves it out, and the page resolves by code alone.
    var wikiURL: String {
        "https://e.bambulab.com/index.php?e=" + longCode + "&s=device_hms&lang=" + StudioHMSDictionary.language
    }
}

// MARK: - Dictionary

/// The H2C (31B) HMS dictionary and action table, bundled from Bambu Studio's
/// pinned resources/hms. Lookups follow DevHMSQuery.cpp: the UI language block
/// first, then every block; a code listed with an empty text is internal.
struct StudioHMSDictionary: Sendable {
    enum Lookup: Equatable, Sendable {
        case text(String)
        /// Listed with an empty text: Bambu never shows it.
        case internalCode
        /// Not listed (for example newer firmware).
        case unknown
        /// The dictionary could not be read, or does not cover this printer.
        case unavailable
    }

    static let deviceType = "31B"
    /// HMSQueryMgr::hms_language_code for an English UI. Only English is bundled.
    static let language = "en"
    /// DeviceErrorDialog message_containing_retry: always [Retry] [Confirm].
    static let retryConfirmCodes: Set<String> = ["0701-8004", "0701-8005", "0701-8007", "0701-8012", "0702-8012",
                                                  "0703-8012", "07FF-8012", "07FF-8013"]
    /// DeviceErrorDialog s_jump_liveview_error_codes: "View Liveview" is added.
    static let liveViewCodes: Set<String> = ["0300-8003", "0300-8002", "0300-800A"]

    /// The bundled dictionary, read from the app bundle on first use.
    static let bundled = load(from: .main)
    static let unavailable = StudioHMSDictionary(info: nil, actions: nil)

    let isLoaded: Bool
    private(set) var actionsLoaded: Bool
    private var textOnly: Bool
    private let h2c: Bool

    /// A prior model or independently corroborated product can explain an alert,
    /// but cannot enable even the generic retry, live view or close commands.
    fileprivate static let h2cAlertText: Self = {
        var copy = bundled
        copy.actionsLoaded = false
        copy.textOnly = true
        return copy
    }()

    func isPrintCancellation(_ code: Int?) -> Bool {
        guard h2c, code == 0x0300_400C, case .text = lookup(printError: 0x0300_400C) else { return false }
        return true
    }

    let version: String?
    private let errorTexts: [String: String]
    private let errorInternal: Set<String>
    private let hmsTexts: [String: String]
    private let hmsInternal: Set<String>
    private let actionTable: [String: [Int]]
    private let imageTable: [String: String]

    static func load(from bundle: Bundle, prefix: String = deviceType) -> StudioHMSDictionary {
        func file(_ name: String) -> Data? {
            bundle.url(forResource: name, withExtension: "json", subdirectory: "CoreResources/hms")
                .flatMap { try? Data(contentsOf: $0) }
        }
        return StudioHMSDictionary(info: file("hms_" + language + "_" + prefix),
                                   actions: prefix == deviceType ? file("hms_action_" + prefix) : nil,
                                   deviceType: prefix)
    }

    // Lazy per-model caches. Prefixes are verified against the pinned printer profiles.
    private static let textN6 = load(from: .main, prefix: "20P")
    private static let textN7 = load(from: .main, prefix: "22E")
    private static let textN9 = load(from: .main, prefix: "26A")
    private static let textN10 = load(from: .main, prefix: "32X")
    private static let textO1D = load(from: .main, prefix: "094")
    private static let textO1S = load(from: .main, prefix: "093")
    private static let textO1E = load(from: .main, prefix: "239")

    static func forPrinter(serial: String?, model: String?, product: String? = nil) -> StudioHMSDictionary {
        guard let serial, let model, let exact = StudioDevicePresentation.exactModelName(code: model),
              product == nil || product == exact || product == model else { return unavailable }
        let base = model.hasSuffix("-V2") ? String(model.dropLast(3)) : model
        switch (String(serial.prefix(3)).uppercased(), base) {
        case ("31B", "O1C"), ("31B", "O1C2"): return bundled
        case ("20P", "N6"): return textN6
        case ("22E", "N7"): return textN7
        case ("26A", "N9"): return textN9
        case ("32X", "N10"): return textN10
        case ("094", "O1D"): return textO1D
        case ("093", "O1S"): return textO1S
        case ("239", "O1E"): return textO1E
        default: return unavailable
        }
    }

    /// `info`: hms_<lang>_<type>.json; `actions`: hms_action_<type>.json. A file
    /// without data counts as not loaded (spec 10 §2.2.4 "Ready without data").
    init(info: Data?, actions: Data?, language: String = "en", deviceType: String = "31B") {
        var loaded = false
        var version: String?
        var errors = Intros(), hms = Intros()
        if let info, let root = (try? JSONSerialization.jsonObject(with: info)) as? [String: Any],
           ((root["result"] as? NSNumber)?.intValue ?? 0) == 0, let data = root["data"] as? [String: Any],
           data["device_error"] is [String: Any] || data["device_hms"] is [String: Any] {
            loaded = true
            version = (root["ver"] as? NSNumber)?.stringValue ?? root["ver"] as? String
            errors = Self.intros(data["device_error"], language: language)
            hms = Self.intros(data["device_hms"], language: language)
        }
        var table: [String: [Int]] = [:], images: [String: String] = [:]
        var actionsLoaded = false
        if let actions, let root = (try? JSONSerialization.jsonObject(with: actions)) as? [String: Any],
           ((root["result"] as? NSNumber)?.intValue ?? 0) == 0, let rows = root["data"] as? [Any] {
            actionsLoaded = true
            // HMSQueryMgr::query_action: every row for this printer type or "default"
            // adds its actions; the last matching image wins.
            for case let row as [String: Any] in rows {
                guard let ecode = (row["ecode"] as? String)?.uppercased() else { continue }
                let device = row["device"] as? String ?? ""
                guard device.uppercased() == deviceType.uppercased() || device == "default" else { continue }
                if let ids = row["actions"] as? [Any] {
                    table[ecode, default: []] += ids.compactMap { ($0 as? NSNumber)?.intValue }
                }
                if let image = row["image"] as? String { images[ecode] = image }
            }
        }
        self.h2c = deviceType == Self.deviceType
        self.textOnly = deviceType != Self.deviceType
        self.isLoaded = loaded
        self.version = version
        self.errorTexts = errors.texts; self.errorInternal = errors.internalCodes
        self.hmsTexts = hms.texts; self.hmsInternal = hms.internalCodes
        self.actionsLoaded = actionsLoaded
        self.actionTable = table; self.imageTable = images
    }

    private struct Intros {
        var texts: [String: String] = [:]
        var internalCodes: Set<String> = []
    }

    /// find_error_intro / is_internal_error over one section ({"<lang>": [{ecode, intro}], "ver": N}).
    private static func intros(_ value: Any?, language: String) -> Intros {
        guard let section = value as? [String: Any] else { return Intros() }
        // The first entry with an intro decides within a block.
        func firstMatches(_ items: Any?) -> [String: String] {
            guard let items = items as? [Any] else { return [:] }
            var result: [String: String] = [:]
            for case let item as [String: Any] in items {
                guard let ecode = item["ecode"] as? String, let intro = item["intro"] as? String else { continue }
                let key = ecode.uppercased()
                if result[key] == nil { result[key] = intro }
            }
            return result
        }
        let preferred = section[language].map { firstMatches($0) }
        // nlohmann::json keeps object keys sorted, so Studio scans the blocks in key order.
        let blocks = section.keys.sorted().map { firstMatches(section[$0]) }
        var result = Intros()
        for key in Set(blocks.flatMap(\.keys)) {
            let hits = blocks.compactMap { $0[key] }
            if let text = preferred?[key], !text.isEmpty { result.texts[key] = text }
            else if let text = hits.first(where: { !$0.isEmpty }) { result.texts[key] = text }
            if (preferred?[key] ?? hits.first)?.isEmpty == true { result.internalCodes.insert(key) }
        }
        return result
    }

    // MARK: Lookups

    func lookup(printError: Int) -> Lookup {
        guard isLoaded else { return .unavailable }
        let key = StudioPrinterErrorCode.ecode(printError)
        // Bambu checks "internal" first: such a code never shows a dialog.
        if errorInternal.contains(key) { return .internalCode }
        if let text = errorTexts[key] { return .text(text) }
        return .unknown
    }

    func lookup(hms entry: StudioPrinterHMS) -> Lookup {
        guard isLoaded else { return .unavailable }
        let key = entry.longCode
        if let text = hmsTexts[key] { return .text(text) }
        return hmsInternal.contains(key) ? .internalCode : .unknown
    }

    /// The dictionary text for a print_error, or nil when it is unknown, internal or unavailable.
    func text(forPrintError code: Int) -> String? {
        if case .text(let text) = lookup(printError: code) { return text }
        return nil
    }

    /// The dictionary text for an HMS entry, or nil when it is unknown, internal or unavailable.
    func text(forHMS entry: StudioPrinterHMS) -> String? {
        if case .text(let text) = lookup(hms: entry) { return text }
        return nil
    }

    /// A code Bambu lists with an empty text: no dialog, no inline text, no close notice.
    func isInternal(printError code: Int) -> Bool { lookup(printError: code) == .internalCode }

    /// The action-table ids for a print_error, accumulated over every matching row, in order.
    func tableActions(forPrintError code: Int) -> [Int] {
        guard actionsLoaded else { return [] }
        return actionTable[StudioPrinterErrorCode.ecode(code)] ?? []
    }

    /// The table's illustration file name (images are not bundled).
    func image(forPrintError code: Int) -> String? {
        guard actionsLoaded, let image = imageTable[StudioPrinterErrorCode.ecode(code)], !image.isEmpty else { return nil }
        return image
    }

    /// The buttons Bambu's error dialog shows for a print_error, top to bottom
    /// (DeviceErrorDialog::apply_result): [Retry] [Confirm] for the AMS retry
    /// codes; otherwise the action table (only with a loaded dictionary) plus
    /// "View Liveview" for the AI-monitor codes. Unknown ids and the
    /// "no close button" marker (39) are left out; duplicates keep their first place.
    func actions(forPrintError code: Int) -> [StudioPrinterErrorAction] {
        guard !textOnly else { return [] }
        let display = StudioPrinterErrorCode.display(code)
        var ids: [Int]
        if Self.retryConfirmCodes.contains(display) {
            ids = [StudioPrinterErrorAction.confirmRetry.rawValue, StudioPrinterErrorAction.confirmOK.rawValue]
        } else {
            ids = isLoaded ? tableActions(forPrintError: code) : []
            if Self.liveViewCodes.contains(display) { ids.append(StudioPrinterErrorAction.viewLiveview.rawValue) }
        }
        var seen = Set<StudioPrinterErrorAction>()
        return ids.compactMap(StudioPrinterErrorAction.init(rawValue:))
            .filter { $0 != .removeCloseButton && seen.insert($0).inserted }
    }

    /// False when the table asks Bambu to remove the dialog's close box (action 39).
    func allowsClose(forPrintError code: Int) -> Bool {
        guard isLoaded, !Self.retryConfirmCodes.contains(StudioPrinterErrorCode.display(code)) else { return true }
        return !tableActions(forPrintError: code).contains(StudioPrinterErrorAction.removeCloseButton.rawValue)
    }
}

extension StudioDeviceStore {
    /// Both Direct LAN and Companion deliver the selected printer's authenticated
    /// subscription here. Retained display snapshots never supply catalog evidence.
    var alertDictionary: StudioHMSDictionary {
        guard let snapshot else { return .unavailable }
        return alertDictionary(forCurrentReport: snapshot)
    }

    var visiblePrinterNotices: [StudioHMSNotice] {
        guard let snapshot, !snapshot.hms.isEmpty else { return [] }
        return StudioHMSNotice.notices(snapshot.hms, dictionary: alertDictionary).shown
    }

    /// Notification observers receive the new report before @Published stores it.
    func alertDictionary(forCurrentReport report: StudioPrinterSnapshot) -> StudioHMSDictionary {
        guard statusIsFresh, let serial = endpoint?.serial,
              let binding = printerSyncObservation()?.binding,
              let inventory = observedPrinterSyncInventory, inventory.binding == binding,
              !inventory.blocksSnapshotFallback else { return .unavailable }
        if let model = report.printerModel {
            guard inventory.modelCode == model else { return .unavailable }
            return .forPrinter(serial: serial, model: model, product: report.productName)
        }

        // A full status can omit printer_type. Only use the original observation
        // on this connection, never the serial prefix, an OTA name or a preset alone.
        guard report.reportTree["printer_type"] == nil,
              serial.uppercased().hasPrefix(StudioHMSDictionary.deviceType),
              modelHistory.state(for: binding.deviceKey) == .clear else { return .unavailable }
        if let code = inventory.modelCode {
            guard StudioDevicePresentation.exactModelName(code: code) == StudioRemotePrintModelProof.h2cProduct,
                  report.productName == nil || report.productName == StudioRemotePrintModelProof.h2cProduct || report.productName == code,
                  let receipt = inventory.identityReceipt else { return .unavailable }
            let now = printReviewBoundary()
            let ages = [now.receivedAt.timeIntervalSince(receipt.receivedAt), now.receivedUptime - receipt.receivedUptime]
            guard ages.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 30 }) else { return .unavailable }
        } else {
            guard report.productName == StudioRemotePrintModelProof.h2cProduct,
                  h2cProductBinding(serial: binding.deviceKey) == binding else { return .unavailable }
        }
        return .h2cAlertText
    }
}

// MARK: - Actions and commands

/// Field sources for the recovery commands (DeviceManager.cpp job_id_, subtask_id_,
/// gcode_state; job_attr for check_resume_condition).
struct StudioPrinterErrorContext: Equatable, Sendable {
    var printError: Int
    var jobID: String
    var subtaskID: String
    var gcodeState: String?
    /// job_attr bits 4-7 above 1 (laser / cut work): Bambu resumes only on the printer.
    var resumeBlocked: Bool

    init(printError: Int, jobID: String = "", subtaskID: String = "", gcodeState: String? = nil,
         resumeBlocked: Bool = false) {
        self.printError = printError; self.jobID = jobID; self.subtaskID = subtaskID
        self.gcodeState = gcodeState; self.resumeBlocked = resumeBlocked
    }

    init(snapshot: StudioPrinterSnapshot, printError: Int) {
        self.init(printError: printError, jobID: Self.jobID(snapshot.reportTree),
                  subtaskID: Self.subtaskID(snapshot.reportTree), gcodeState: snapshot.state,
                  resumeBlocked: snapshot.resumeBlockedOnPrinter)
    }

    /// print.job_id, a number or a string, as text; "" when never reported (DevJsonValParser::get_longlong_val).
    static func jobID(_ report: [String: PrinterJSON]) -> String {
        switch report["job_id"] {
        case .string(let value)?: return value
        case .number(let value, integerToken: let integer)?:
            if integer, let number = Int64(value) { return String(number) }
            if let number = Double(value), number.isFinite, abs(number) < 9.0e18 { return String(Int64(number)) }
            return ""
        default: return ""
        }
    }

    /// print.subtask_id, only when project_id, profile_id and subtask_id are all reported.
    static func subtaskID(_ report: [String: PrinterJSON]) -> String {
        guard report["project_id"] != nil, report["profile_id"] != nil,
              let subtask = report["subtask_id"]?.text else { return "" }
        return subtask
    }
}

/// One button of Bambu's error dialog (DeviceErrorDialog::ActionButton). Labels
/// are Bambu's English strings.
enum StudioPrinterErrorAction: Int, CaseIterable, Sendable {
    case resumePrinting = 2, resumeDefectsAcceptable = 3, resumeProblemSolved = 4, stopPrinting = 5
    case checkAssistant = 6, filamentExtruded = 7, retryFilamentExtruded = 8, finishedContinue = 9
    case loadFilament = 10, ok = 11, filamentLoadedResume = 12, viewLiveview = 13
    case noReminderNextTime = 23, recheck = 24, ignoreDontRemind = 25, ignoreAndResume = 27
    case problemSolvedResume = 28, turnOffFireAlarm = 29, retryProblemSolved = 34, stopDrying = 35
    case cancel = 37, removeCloseButton = 39, proceed = 41, okRack = 49, abort = 51
    case disablePurification = 54, dontRemindMe = 57
    case confirmCancel = 10000, confirmDone = 10001, confirmRetry = 10002, confirmResume = 10003, confirmOK = 10004

    /// What the button does (DeviceErrorDialog::on_button_click).
    enum Effect: Equatable, Sendable {
        case hmsResume, hmsStop, hmsIgnore, idleIgnore, cleanPrintError
        case amsControl(String)
        case refreshNozzle, silenceAlarm, stopDrying, disablePurification, pauseOrResumeTask
        /// Navigation in Bambu Studio: the Assistant tab, the live view, the hotend-rack panel.
        case showAssistant, liveView, hotendRack
        /// Closes the dialog only.
        case close
        /// Proceed / Don't Remind Me replay a stored command reply: command-error dialogs only.
        case storedReply
        /// No-op upstream (Load Filament) or not a button (39).
        case nothing
    }

    var title: String {
        switch self {
        case .resumePrinting: return "Resume Printing"
        case .resumeDefectsAcceptable: return "Resume (defects acceptable)"
        case .resumeProblemSolved: return "Resume (problem solved)"
        case .stopPrinting: return "Stop Printing"
        case .checkAssistant: return "Check Assistant"
        case .filamentExtruded: return "Filament Extruded, Continue"
        case .retryFilamentExtruded: return "Not Extruded Yet, Retry"
        case .finishedContinue: return "Finished, Continue"
        case .loadFilament: return "Load Filament"
        case .ok, .okRack: return "OK"
        case .filamentLoadedResume: return "Filament Loaded, Resume"
        case .viewLiveview: return "View Liveview"
        case .noReminderNextTime: return "No Reminder Next Time"
        case .recheck: return "Recheck"
        case .ignoreDontRemind: return "Ignore. Don't Remind Next Time"
        case .ignoreAndResume: return "Ignore this and Resume"
        case .problemSolvedResume: return "Problem Solved and Resume"
        case .turnOffFireAlarm: return "Got it, Turn off the Fire Alarm."
        case .retryProblemSolved: return "Retry (problem solved)"
        case .stopDrying: return "Stop Drying"
        case .cancel, .confirmCancel: return "Cancel" // Bambu's id 37 reads "Cancle".
        case .removeCloseButton: return ""
        case .proceed: return "Proceed"
        case .abort: return "Abort"
        case .disablePurification: return "Disable Purification for This Print"
        case .dontRemindMe: return "Don't Remind Me"
        case .confirmDone: return "Done"
        case .confirmRetry: return "Retry"
        case .confirmResume: return "Resume"
        case .confirmOK: return "Confirm"
        }
    }

    var effect: Effect {
        switch self {
        case .resumePrinting, .resumeDefectsAcceptable, .resumeProblemSolved, .filamentLoadedResume, .problemSolvedResume:
            return .hmsResume
        case .stopPrinting: return .hmsStop
        case .checkAssistant: return .showAssistant
        case .filamentExtruded, .confirmDone: return .amsControl("done")
        case .retryFilamentExtruded, .finishedContinue, .retryProblemSolved, .confirmRetry: return .amsControl("resume")
        case .abort: return .amsControl("abort")
        case .ok, .confirmOK: return .cleanPrintError
        case .viewLiveview: return .liveView
        case .noReminderNextTime: return .idleIgnore
        case .recheck: return .refreshNozzle
        case .ignoreDontRemind, .ignoreAndResume: return .hmsIgnore
        case .turnOffFireAlarm: return .silenceAlarm
        case .stopDrying: return .stopDrying
        case .disablePurification: return .disablePurification
        case .confirmResume: return .pauseOrResumeTask
        case .okRack: return .hotendRack
        case .cancel, .confirmCancel: return .close
        case .proceed, .dontRemindMe: return .storedReply
        case .loadFilament, .removeCloseButton: return .nothing
        }
    }

    /// Stable accessibility suffix ("errors.action.<identifier>").
    var identifier: String { String(describing: self) }

    /// The exact fields Bambu Studio publishes for this button (spec 10 §2.9);
    /// nil for navigation and no-op buttons. The store adds sequence_id.
    func command(_ context: StudioPrinterErrorContext) -> [String: Any]? {
        let code = context.printError
        switch effect {
        case .hmsResume: return StudioPrinterErrorCommand.hmsResume(printError: code, jobID: context.jobID)
        case .hmsStop: return StudioPrinterErrorCommand.hmsStop(printError: code, jobID: context.jobID)
        case .hmsIgnore: return StudioPrinterErrorCommand.hmsIgnore(printError: code, jobID: context.jobID)
        case .idleIgnore: return StudioPrinterErrorCommand.idleIgnore(printError: code)
        case .cleanPrintError: return StudioPrinterErrorCommand.cleanPrintError(printError: code, subtaskID: context.subtaskID)
        case .amsControl(let param): return StudioPrinterErrorCommand.amsControl(param)
        case .refreshNozzle: return StudioPrinterErrorCommand.refreshNozzle()
        case .silenceAlarm: return StudioPrinterErrorCommand.silenceAlarm()
        case .stopDrying: return StudioPrinterErrorCommand.stopDrying()
        case .disablePurification: return StudioPrinterErrorCommand.disablePurification()
        case .pauseOrResumeTask:
            // DBL_CHECK_RESUME: StatusPanel resumes a paused task, otherwise pauses it.
            return context.gcodeState == "PAUSE" ? StudioPrinterErrorCommand.taskResume() : StudioPrinterErrorCommand.taskPause()
        case .showAssistant, .liveView, .hotendRack, .close, .storedReply, .nothing: return nil
        }
    }

    /// Commands Bambu guards with check_resume_condition (job_attr): they make the printer continue.
    func resumesPrinter(_ context: StudioPrinterErrorContext) -> Bool {
        switch effect {
        case .hmsResume, .hmsIgnore, .idleIgnore: return true
        case .amsControl(let param): return param == "resume"
        case .pauseOrResumeTask: return context.gcodeState == "PAUSE"
        default: return false
        }
    }

    func isBlockedOnPrinter(_ context: StudioPrinterErrorContext) -> Bool {
        context.resumeBlocked && resumesPrinter(context)
    }

    /// The banner is already the printer's question, so its answers send on the
    /// tap, as Bambu Studio's dialog does. Only ending the print (Stop Printing)
    /// and aborting a filament change ask first. The resume check, one-at-a-time
    /// sending and "waiting for the report" stay; nothing is retried.
    var needsConfirmation: Bool {
        effect == .hmsStop || effect == .amsControl("abort")
    }

    var isDestructive: Bool { effect == .hmsStop || effect == .amsControl("abort") }

    struct Confirmation: Equatable {
        let title: String, message: String, confirm: String
    }

    func confirmation(_ context: StudioPrinterErrorContext) -> Confirmation {
        switch effect {
        case .hmsResume where self == .resumeDefectsAcceptable:
            return .init(title: "Resume with the defects?",
                         message: "The printer heats up and continues this print as it is, defects included.",
                         confirm: "Resume")
        case .hmsResume:
            return .init(title: "Resume the print?",
                         message: "The printer heats up and continues printing. Make sure the problem is fixed first.",
                         confirm: "Resume")
        case .hmsStop:
            return .init(title: "Stop the print? This can't be undone.",
                         message: "The printer ends the job, parks the toolhead and turns off its heaters.",
                         confirm: "Stop Printing")
        case .hmsIgnore:
            return .init(title: "Ignore this and resume?",
                         message: "The printer heats up and continues, and won't stop this print for this problem again.",
                         confirm: "Ignore and Resume")
        case .idleIgnore:
            return .init(title: "Don't remind next time?",
                         message: "The printer stops warning about this and may continue what it was doing, including heating and moving.",
                         confirm: "Don't Remind")
        case .amsControl("done"):
            return .init(title: "Continue?",
                         message: "The printer treats the filament as extruded and continues. It may heat, feed and purge.",
                         confirm: "Continue")
        case .amsControl("abort"):
            return .init(title: "Abort this step?",
                         message: "The printer stops this step. Filament may be left partly loaded.",
                         confirm: "Abort")
        case .amsControl:
            let continues = self == .finishedContinue
            return .init(title: continues ? "Continue?" : "Retry?",
                         message: "The printer repeats the step: the AMS may feed filament, the nozzle heats and purges, and the toolhead or hotend rack may move. Clear any problem first.",
                         confirm: continues ? "Continue" : "Retry")
        case .refreshNozzle:
            return .init(title: "Recheck the hotends?",
                         message: "The printer reads its hotends again. The toolhead or hotend rack may move.",
                         confirm: "Recheck")
        case .stopDrying:
            return .init(title: "Stop drying?", message: "The AMS stops heating.", confirm: "Stop Drying")
        case .disablePurification:
            return .init(title: "Turn off air purification?",
                         message: "Fumes won't be filtered for the rest of this print. Avoid this with ABS, ASA and similar materials.",
                         confirm: "Turn Off")
        case .pauseOrResumeTask where context.gcodeState == "PAUSE":
            return .init(title: "Resume the print?", message: "The printer heats up and continues printing.", confirm: "Resume")
        case .pauseOrResumeTask:
            return .init(title: "Pause the print?", message: "The printer pauses this print.", confirm: "Pause")
        default:
            return .init(title: title, message: "", confirm: title)
        }
    }
}

/// The exact commands Bambu Studio's error dialog publishes (DeviceManager.cpp;
/// spec 10 §2.9). Keys match Studio's sorted JSON; the store adds sequence_id.
enum StudioPrinterErrorCommand {
    /// "envelope.command" routes this feature may publish (StudioMQTTCodec.appCommandRoutes).
    static let routes: Set<String> = [
        "print.resume", "print.stop", "print.ignore", "print.idle_ignore", "print.clean_print_error", "system.uiop",
        "print.ams_control", "print.refresh_nozzle", "print.buzzer_ctrl", "print.auto_stop_ams_dry",
        "print.close_air_filt", "print.pause",
    ]

    /// C1 command_hms_resume: "err" is the decimal print_error.
    static func hmsResume(printError: Int, jobID: String) -> [String: Any] {
        ["command": "resume", "err": String(printError), "job_id": jobID, "param": "reserve"]
    }
    /// C2 command_hms_stop.
    static func hmsStop(printError: Int, jobID: String) -> [String: Any] {
        ["command": "stop", "err": String(printError), "job_id": jobID, "param": "reserve"]
    }
    /// C3 command_hms_ignore.
    static func hmsIgnore(printError: Int, jobID: String) -> [String: Any] {
        ["command": "ignore", "err": String(printError), "job_id": jobID, "param": "reserve"]
    }
    /// C4 command_hms_idle_ignore, type 0.
    static func idleIgnore(printError: Int) -> [String: Any] {
        ["command": "idle_ignore", "err": String(printError), "type": 0]
    }
    /// C5 command_clean_print_error: print_error as a number.
    static func cleanPrintError(printError: Int, subtaskID: String) -> [String: Any] {
        ["command": "clean_print_error", "print_error": printError, "subtask_id": subtaskID]
    }
    /// C6 command_clean_print_error_uiop, in the "system" envelope, sent without
    /// waiting for an answer: the dialog was closed. "err" is %08X; source 1 is Studio.
    static func closeNotice(printError: Int) -> [String: Any] {
        ["action": "close", "command": "uiop", "err": StudioPrinterErrorCode.ecode(printError), "name": "print_error",
         "source": 1, "type": "dialog"]
    }
    static let closeNoticeEnvelope = "system"
    /// C7 command_ams_control: resume, done or abort.
    static func amsControl(_ param: String) -> [String: Any] { ["command": "ams_control", "param": param] }
    /// C8 command_refresh_nozzle.
    static func refreshNozzle() -> [String: Any] { ["command": "refresh_nozzle"] }
    /// C9 command_stop_buzzer: silences the alarm only.
    static func silenceAlarm() -> [String: Any] { ["command": "buzzer_ctrl", "mode": 0] }
    /// C10 command_ams_drying_stop.
    static func stopDrying() -> [String: Any] { ["command": "auto_stop_ams_dry"] }
    /// C11 command_purification_disable.
    static func disablePurification() -> [String: Any] { ["command": "close_air_filt"] }
    /// C14 command_task_resume.
    static func taskResume() -> [String: Any] { ["command": "resume", "param": ""] }
    /// C15 command_task_pause.
    static func taskPause() -> [String: Any] { ["command": "pause", "param": ""] }
}

// MARK: - Presentation

/// What the error banner shows for the printer's current print_error, or nil
/// when there is none or Bambu treats the code as internal.
struct StudioPrinterErrorPresentation: Equatable {
    let code: Int
    let ecode: String
    let display: String
    let level: StudioPrinterErrorLevel
    let lookup: StudioHMSDictionary.Lookup
    let actions: [StudioPrinterErrorAction]
    let allowsClose: Bool
    let canRespond: Bool
    let isCancellation: Bool

    init?(printError: Int?, dictionary: StudioHMSDictionary) {
        guard let printError, StudioPrinterErrorCode.isActive(printError) else { return nil }
        let lookup = dictionary.lookup(printError: printError)
        guard lookup != .internalCode else { return nil }
        code = printError
        ecode = StudioPrinterErrorCode.ecode(printError)
        display = StudioPrinterErrorCode.display(printError)
        isCancellation = dictionary.isPrintCancellation(printError)
        level = isCancellation ? .info : StudioPrinterErrorLevel(printError: printError)
        self.lookup = lookup
        // Generic retry codes alone cannot establish that an action applies
        // to this printer. An unverified warning is always read-only.
        if case .text = lookup {
            canRespond = dictionary.actionsLoaded
            actions = dictionary.actions(forPrintError: printError)
            allowsClose = dictionary.allowsClose(forPrintError: printError)
        } else {
            canRespond = false
            actions = []
            allowsClose = true
        }
    }

    /// Describe only the severity encoded in the report when the model or
    /// firmware meaning is unknown. Do not guess a cause from another family.
    var message: String {
        if isCancellation { return "Print cancelled" }
        switch lookup {
        case .text(let text): return text
        case .unknown, .internalCode, .unavailable:
            switch level {
            case .warning: return "The printer reported a warning. Check its screen before continuing the print."
            case .error: return "The printer reported an error. Check its screen before trying again."
            case .info, .unknown: return "The printer reported a notice. Check its screen for instructions."
            }
        }
    }

    /// Shown when Studio has no text for the code.
    var hint: String? {
        if case .text = lookup { return nil }
        return "There’s no verified description for this model and firmware. Copy the code for support."
    }

    /// Buttons the banner renders. Live view and the hotend rack become hints;
    /// Load Filament (a no-op upstream) and Proceed / Don't Remind Me (which
    /// need a stored command reply, not a print_error) are left out.
    var buttons: [StudioPrinterErrorAction] { actions.filter { !Self.notButtons.contains($0) } }
    private static let notButtons: Set<StudioPrinterErrorAction> = [.viewLiveview, .loadFilament, .proceed, .dontRemindMe,
                                                                   .removeCloseButton]
}

/// One row of the Assistant (HMS) list.
struct StudioHMSNotice: Equatable, Identifiable {
    /// Position in the printer's report (the printer may list one code twice).
    let id: Int
    let entry: StudioPrinterHMS
    let lookup: StudioHMSDictionary.Lookup

    var longCode: String { entry.longCode }
    var text: String {
        switch lookup {
        case .text(let text): return text
        case .unknown, .internalCode: return "Polyform Slicer has no description for this notice yet. Check the printer's screen or Bambu's help page."
        case .unavailable: return "Check the printer’s screen for instructions. This code has no verified description for this model."
        }
    }

    /// The printer's notices in report order. Count entries Bambu marks internal.
    /// Show unknown codes with a fallback description.
    static func notices(_ hms: [StudioPrinterHMS], dictionary: StudioHMSDictionary) -> (shown: [StudioHMSNotice], hidden: Int) {
        var shown: [StudioHMSNotice] = [], hidden = 0
        for (index, entry) in hms.enumerated() where !entry.isHiddenFromAlerts {
            let lookup = dictionary.lookup(hms: entry)
            if lookup == .internalCode { hidden += 1; continue }
            shown.append(StudioHMSNotice(id: index, entry: entry, lookup: lookup))
        }
        return (shown, hidden)
    }
}

private extension StudioPrinterErrorLevel {
    var symbol: String {
        switch self {
        case .error: return "xmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        case .unknown: return "questionmark.circle.fill"
        }
    }
    var tint: Color {
        switch self {
        case .error: return StudioColor.dangerText
        case .warning: return StudioColor.warning
        case .info: return StudioColor.textSecondary
        case .unknown: return StudioColor.textTertiary
        }
    }
}

private extension StudioHMSSeverity {
    /// Desktop's HMSPanel uses red, orange and green (lv1–lv3). Studio's tokens
    /// keep contrast in light, dark and Increase Contrast, and a notice is never
    /// green, which reads as "all good"; the severity stays in the text.
    var tint: Color? {
        switch self {
        case .fatal: return StudioColor.danger
        case .serious, .common: return StudioColor.warning
        case .info, .unknown: return nil
        }
    }
    var symbol: String {
        switch self {
        case .fatal: return "exclamationmark.octagon.fill"
        case .serious: return "exclamationmark.triangle.fill"
        case .common: return "exclamationmark.circle.fill"
        case .info, .unknown: return "info.circle"
        }
    }
}

// MARK: - Error occurrences

/// One printer error from the report where it appears until the report clears
/// or changes it. Closing the banner closes this occurrence only: the same code
/// raised again later (after 0 or another code) is a new occurrence and shows in full.
@MainActor final class StudioPrinterErrorOccurrences: ObservableObject {
    static let shared = StudioPrinterErrorOccurrences()

    struct Occurrence: Equatable, Sendable {
        let code: Int
        let firstSeen: Date
        /// Printer serial, code and first-seen time.
        let id: String
    }

    /// The current occurrence per printer serial.
    private var current: [String: Occurrence] = [:]
    /// Occurrences the owner closed (Bambu's close box, Cancel, OK, or a button that was accepted).
    @Published private(set) var closed: Set<String> = []
    private var watching: [ObjectIdentifier: AnyCancellable] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) { self.now = now }

    /// The occurrence of `code` on this printer: unchanged while the printer keeps reporting it.
    /// Safe during a view update (it publishes nothing).
    func occurrence(serial: String, code: Int) -> Occurrence {
        if let existing = current[serial], existing.code == code { return existing }
        let date = now()
        let occurrence = Occurrence(code: code, firstSeen: date,
            id: serial + "#" + StudioPrinterErrorCode.ecode(code) + "@" + String(date.timeIntervalSince1970))
        current[serial] = occurrence
        return occurrence
    }

    /// Follows every report of this store, also while no banner is on screen, so
    /// an error that clears and comes back (A, 0, A or A, B, A) is a new occurrence.
    func watch(_ device: StudioDeviceStore) {
        let id = ObjectIdentifier(device)
        guard watching[id] == nil else { return }
        watching[id] = device.$snapshot.sink { [weak self, weak device] snapshot in
            self?.observe(serial: device?.endpoint?.serial ?? "", printError: snapshot?.printError)
        }
    }

    /// One report's print_error for a printer.
    func observe(serial: String, printError: Int?) {
        let previous = current[serial]
        if let printError, StudioPrinterErrorCode.isActive(printError) {
            if occurrence(serial: serial, code: printError) != previous, let previous { forget(previous.id) }
        } else if let previous {
            current.removeValue(forKey: serial)
            forget(previous.id)
        }
    }

    func isClosed(_ id: String) -> Bool { closed.contains(id) }
    func close(_ id: String) { if !closed.contains(id) { closed.insert(id) } }
    func reopen(_ id: String) { if closed.contains(id) { closed.remove(id) } }
    private func forget(_ id: String) { if closed.contains(id) { closed.remove(id) } }
}

// MARK: - Error banner

/// The printer's own error (print_error), shown at the top of the Device page:
/// Bambu's dialog text, level and buttons from the H2C action table. Buttons
/// that move, heat, feed or continue the printer open a confirmation each time;
/// one command at a time, never retried. Nothing here says a command worked:
/// the banner goes away only when the printer's report clears or changes the code.
struct StudioPrinterErrorBanner: View {
    @ObservedObject var device: StudioDeviceStore
    /// Whether the filament-change card is on screen to answer the printer's
    /// 07FF/07FE-8007 and -C006 prompts itself (the Status tab with a current report).
    var filamentCardShown: Bool = true
    /// The Assistant page is on screen, so "Open Assistant" isn't offered.
    var assistantShown: Bool = false
    /// Takes the owner to the camera, Assistant or Hotends (Bambu's View Liveview,
    /// Check Assistant and hotend-rack buttons). Without it the old inline list shows.
    var open: ((StudioPrinterErrorAction.Effect) -> Void)? = nil
    @ObservedObject private var occurrences = StudioPrinterErrorOccurrences.shared
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 13
    @ScaledMetric(relativeTo: .subheadline) private var valueSize: CGFloat = 15
    /// The action whose confirmation is open. Cleared on cancel, on confirm and
    /// whenever the code or its context changes, so an approval never carries over.
    @State private var pending: StudioPrinterErrorAction?
    @State private var working: StudioPrinterErrorAction?
    @State private var failure: String?
    @State private var sent: Sent?
    @State private var stillReported = false
    @State private var showsDetails = false
    /// The occurrence on screen now; a reply that arrives after it changed edits nothing.
    @State private var shownKey: String?

    private struct Sent: Equatable {
        let key: String
        let title: String
        let at: Date
    }

    private var labelFont: Font { .system(size: labelSize) }
    private var valueFont: Font { .system(size: valueSize) }
    private var canSend: Bool { device.canSendControlCommands && device.controlCommandInFlight == nil }

    var body: some View {
        if let snapshot = device.snapshot,
           // The filament-change card, when on screen, asks the printer's own question during a change.
           !(filamentCardShown && snapshot.filamentChangePrompt != nil && snapshot.isChangingFilament),
           let model = StudioPrinterErrorPresentation(printError: snapshot.printError,
                dictionary: device.alertDictionary) {
            let occurrence = occurrences.occurrence(serial: device.endpoint?.serial ?? "", code: model.code)
            let key = occurrence.id
            let context = StudioPrinterErrorContext(snapshot: snapshot, printError: model.code)
            VStack(alignment: .leading, spacing: 0) {
                if occurrences.isClosed(key) {
                    collapsed(model, key: key)
                } else {
                    expanded(model, key: key, firstSeen: occurrence.firstSeen, context: context, snapshot: snapshot)
                }
            }
            .onAppear { occurrences.watch(device) }
            .onChange(of: key, initial: true) { reset(); shownKey = key }
            .onChange(of: context) { pending = nil }
            // A closed occurrence stays closed; a new occurrence of the code shows in full.
            .onDisappear { reset(); shownKey = nil }
            .task(id: sent) {
                guard let sent else { return }
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                if self.sent == sent { stillReported = true }
            }
            .sensoryFeedback(.error, trigger: key)
        }
    }

    private func reset() {
        pending = nil; failure = nil; sent = nil; stillReported = false; showsDetails = false
    }

    // MARK: Expanded (Bambu's dialog)

    private func expanded(_ model: StudioPrinterErrorPresentation, key: String, firstSeen: Date,
                          context: StudioPrinterErrorContext, snapshot: StudioPrinterSnapshot) -> some View {
        // On the Assistant page itself, "Open Assistant" would go nowhere.
        let buttons = model.buttons.filter { !(assistantShown && $0 == .checkAssistant) }
        let hasCommands = buttons.contains { $0.command(context) != nil }
        let primary = buttons.firstIndex(where: { !$0.isDestructive })
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: model.level.symbol).foregroundStyle(model.level.tint).accessibilityHidden(true)
                Text(model.level.title).font(valueFont.weight(.semibold))
                    .accessibilityIdentifier("errors.title")
                Text(model.display).font(labelFont.monospaced()).foregroundStyle(StudioColor.textSecondary)
                    .textSelection(.enabled)
                    .accessibilityLabel("Code " + model.display)
                    .accessibilityIdentifier("errors.code")
                Spacer(minLength: 8)
                Text(firstSeen, format: .dateTime.hour().minute()).font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityLabel("Reported at " + firstSeen.formatted(date: .omitted, time: .shortened))
                if model.allowsClose {
                    Button { close(model, key: key) } label: {
                        Image(systemName: "xmark").font(labelFont.weight(.semibold))
                            .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(StudioColor.textSecondary)
                    .help("Close")
                    .accessibilityLabel("Close")
                    .accessibilityIdentifier("errors.dismiss")
                }
            }
            Text(model.message).font(valueFont)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier("errors.message")
            if let hint = model.hint {
                Text(hint).font(labelFont.weight(.medium)).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("errors.checkScreen")
                StudioCopyPrinterCode(code: model.display)
            }
            hints(model)
            if !buttons.isEmpty {
                StudioErrorButtonFlow(spacing: 8) {
                    ForEach(Array(buttons.enumerated()), id: \.element) { index, action in
                        button(action, prominent: index == primary, model: model, key: key, context: context)
                    }
                }
            }
            if context.resumeBlocked, buttons.contains(where: { $0.resumesPrinter(context) }) {
                // check_resume_condition: job_attr bits 4-7 above 1.
                Text(StudioPrinterSnapshot.resumeOnPrinterText)
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("errors.resumeBlocked")
            }
            if showsDetails { details(snapshot) }
            feedback(key: key)
            if hasCommands, !device.canSendControlCommands {
                Text("Connect to the printer to act on this error from the " + StudioDeviceWord.name + ".")
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("errors.unavailable")
            } else if !device.statusIsFresh {
                Text("The printer's status is out of date, so this error may already have changed.")
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("errors.stale")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(model.level.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous).strokeBorder(model.level.tint.opacity(0.45)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("errors.banner")
    }

    @ViewBuilder private func hints(_ model: StudioPrinterErrorPresentation) -> some View {
        if let open, model.actions.contains(.viewLiveview) || model.actions.contains(.okRack) {
            // Real buttons that go there, instead of "check the camera / Hotends".
            HStack(spacing: StudioSpace.x8) {
                if model.actions.contains(.viewLiveview) {
                    navigationButton("Show camera", symbol: "video", id: "errors.showCamera") { open(.liveView) }
                }
                if model.actions.contains(.okRack) {
                    navigationButton("Open Hotends", symbol: "square.stack.3d.up", id: "errors.openHotends") { open(.hotendRack) }
                }
            }
        } else if model.actions.contains(.viewLiveview) {
            Label("Check the camera on the Status page before you resume.", systemImage: "video")
                .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("errors.liveViewHint")
        }
        if open == nil, model.actions.contains(.okRack) {
            Label("Check the hotend rack in Hotends on the Status page.", systemImage: "square.stack.3d.up")
                .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("errors.rackHint")
        }
        if model.actions.contains(.turnOffFireAlarm) {
            Label("Turning off the alarm only silences the printer's buzzer. It doesn't put out a fire or clear this error. Check the printer in person.",
                  systemImage: "flame")
                .font(labelFont.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("errors.fireNote")
        }
    }

    private func navigationButton(_ title: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).studioFont(.footnote, weight: .semibold)
                .foregroundStyle(StudioColor.textPrimary)
                .padding(.horizontal, StudioSpace.x12)
                .frame(minHeight: StudioSize.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: .neutral, radius: StudioRadius.control))
        .accessibilityIdentifier(id)
    }

    private func buttonTitle(_ action: StudioPrinterErrorAction) -> String {
        switch action {
        case .checkAssistant: return open != nil ? "Open Assistant" : (showsDetails ? "Hide Assistant" : action.title)
        case .viewLiveview: return "Show camera"
        default: return action.title
        }
    }

    private func button(_ action: StudioPrinterErrorAction, prominent: Bool, model: StudioPrinterErrorPresentation,
                        key: String, context: StudioPrinterErrorContext) -> some View {
        let command = action.command(context)
        let sends = command != nil
        let identityBlock = command.flatMap { StudioPrinterIdentityPolicy.permitsWhileMonitoring(envelope: "print", fields: $0) ? nil : device.identityChangeBlock }
        let disabled = sends && (!canSend || working != nil || action.isBlockedOnPrinter(context) || identityBlock != nil)
        let label = Text(buttonTitle(action))
        // Capsules: the one recovery action green, the rest neutral; a destructive
        // one keeps red text (its red fill is for the confirmation).
        return Group {
            if action.isDestructive {
                Button(role: .destructive) { tap(action, model: model, key: key, context: context) } label: {
                    label.foregroundStyle(disabled ? StudioColor.textDisabled : StudioColor.dangerText)
                }
                .buttonStyle(.studioSecondary)
            } else if prominent {
                Button { tap(action, model: model, key: key, context: context) } label: { label }
                    .buttonStyle(.studioPrimary)
            } else {
                Button { tap(action, model: model, key: key, context: context) } label: { label }
                    .buttonStyle(.studioSecondary)
            }
        }
        .disabled(disabled)
        .studioDisabledReason(identityBlock)
        .accessibilityIdentifier("errors.action." + action.identifier)
        .popover(isPresented: presenting(action), attachmentAnchor: .rect(.bounds)) {
            confirmation(action, model: model, key: key, context: context)
        }
    }

    private func tap(_ action: StudioPrinterErrorAction, model: StudioPrinterErrorPresentation, key: String,
                     context: StudioPrinterErrorContext) {
        switch action.effect {
        case .showAssistant: if let open { open(.showAssistant) } else { showsDetails.toggle() }
        case .close, .hotendRack: close(model, key: key)
        case .liveView: open?(.liveView)
        case .storedReply, .nothing: break
        default:
            if action.needsConfirmation { pending = action } else { send(action, model: model, key: key, context: context) }
        }
    }

    /// Whether the confirmation for `action` is open. Dismissing it clears the request.
    private func presenting(_ action: StudioPrinterErrorAction) -> Binding<Bool> {
        Binding(get: { pending == action },
                set: { if !$0, pending == action { pending = nil } })
    }

    private func confirmation(_ action: StudioPrinterErrorAction, model: StudioPrinterErrorPresentation, key: String,
                              context: StudioPrinterErrorContext) -> some View {
        let text = action.confirmation(context)
        let blocked = !canSend || working != nil || action.isBlockedOnPrinter(context)
        return VStack(alignment: .leading, spacing: 16) {
            Text(text.title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.display + " · " + model.message)
                .font(.footnote).foregroundStyle(StudioColor.textSecondary).lineLimit(3)
            Text(text.message)
                .font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if action.isBlockedOnPrinter(context) {
                Text(StudioPrinterSnapshot.resumeOnPrinterText).font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Button("Cancel", role: .cancel) { pending = nil }
                    .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, fullWidth: true)).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("errors.cancel." + action.identifier)
                Button(text.confirm, role: action.isDestructive ? .destructive : nil) {
                    pending = nil
                    send(action, model: model, key: key, context: context)
                }
                .buttonStyle(StudioCapsuleButtonStyle(kind: action.isDestructive ? .destructive : .primary, fullWidth: true))
                .disabled(blocked)
                .accessibilityIdentifier("errors.confirm." + action.identifier)
            }
        }
        .padding(20).frame(width: 380)
        .presentationCompactAdaptation(.popover)
    }

    /// One recovery command on this iPad's own session, then Bambu's close notice
    /// (uiop, fire-and-forget) once the printer accepted it. Errors stay inline.
    private func send(_ action: StudioPrinterErrorAction, model: StudioPrinterErrorPresentation, key: String,
                      context: StudioPrinterErrorContext) {
        guard let fields = action.command(context) else { return }
        if !StudioPrinterIdentityPolicy.permitsWhileMonitoring(envelope: "print", fields: fields), let block = device.identityChangeBlock { failure = block; return }
        if action.isBlockedOnPrinter(context) { failure = StudioPrinterSnapshot.resumeOnPrinterText; return }
        guard canSend, working == nil else {
            failure = device.canSendControlCommands ? "Another printer command is still waiting for an answer."
                : StudioLANCommandError.notConnected.localizedDescription
            return
        }
        failure = nil; sent = nil; stillReported = false; working = action
        let code = model.code, allowsClose = model.allowsClose
        Task {
            do {
                guard let fields = action.command(context) else { working = nil; return }
                _ = try await device.sendControlCommand(fields, envelope: "print")
            } catch {
                working = nil
                if shownKey == key { failure = error.localizedDescription }
                return
            }
            working = nil
            if shownKey == key { sent = Sent(key: key, title: action.title, at: Date()) }
            // Bambu closes its dialog after every button, which tells the printer (C6).
            _ = try? await device.sendControlCommand(StudioPrinterErrorCommand.closeNotice(printError: code),
                envelope: StudioPrinterErrorCommand.closeNoticeEnvelope, awaitReply: false)
            if allowsClose, shownKey == key { occurrences.close(key) }
        }
    }

    /// Bambu's close box, Cancel and the rack "OK": close the dialog and send the
    /// close notice. The error stays listed as a one-line notice until it clears.
    private func close(_ model: StudioPrinterErrorPresentation, key: String) {
        pending = nil; showsDetails = false
        occurrences.close(key)
        guard model.canRespond, canSend, working == nil else { return }
        let code = model.code
        Task {
            _ = try? await device.sendControlCommand(StudioPrinterErrorCommand.closeNotice(printError: code),
                envelope: StudioPrinterErrorCommand.closeNoticeEnvelope, awaitReply: false)
        }
    }

    @ViewBuilder private func feedback(key: String) -> some View {
        if let working {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Sending “" + working.title + "”…")
            }
            .font(labelFont).foregroundStyle(StudioColor.textSecondary)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("errors.sending")
        } else if let sent, sent.key == key {
            if stillReported {
                Label("The printer still reports this error. Check the printer's screen.", systemImage: "exclamationmark.circle")
                    .font(labelFont.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("errors.stillReported")
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Sent “" + sent.title + "”. Waiting for the printer's report…")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("errors.sent")
            }
        }
        if let failure {
            Label(failure, systemImage: "exclamationmark.triangle.fill")
                .font(labelFont).foregroundStyle(StudioColor.dangerText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("errors.failure")
        }
    }

    /// "Check Assistant": the printer's HMS notices, inline.
    private func details(_ snapshot: StudioPrinterSnapshot) -> some View {
        let notices = StudioHMSNotice.notices(snapshot.hms,
            dictionary: device.alertDictionary)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Assistant").font(labelFont.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
            if notices.shown.isEmpty {
                Text("The printer reports no other notices.").font(labelFont).foregroundStyle(StudioColor.textSecondary)
            }
            ForEach(notices.shown) { notice in
                StudioHMSNoticeRow(notice: notice, compact: true)
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("errors.details")
    }

    // MARK: Collapsed (Bambu's inline task-card error)

    private func collapsed(_ model: StudioPrinterErrorPresentation, key: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: model.level.symbol).foregroundStyle(model.level.tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.level.title + " " + model.display).font(labelFont.weight(.semibold))
                Text(model.message).font(labelFont).foregroundStyle(StudioColor.textSecondary).lineLimit(2)
                feedback(key: key)
            }
            Spacer(minLength: 8)
            Button("Show") { occurrences.reopen(key) }
                .buttonStyle(.studioSecondary)
                .accessibilityIdentifier("errors.expand")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(model.level.tint.opacity(0.06), in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous).strokeBorder(model.level.tint.opacity(0.3)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("errors.collapsed")
    }
}

/// Buttons in rows that wrap, like Bambu's stacked dialog buttons on a wide screen.
private struct StudioErrorButtonFlow: Layout {
    var spacing: CGFloat = 8

    private func measure(_ view: LayoutSubview, width: CGFloat) -> CGSize {
        let ideal = view.sizeThatFits(.unspecified)
        guard width.isFinite, ideal.width > width else { return ideal }
        return view.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = measure(view, width: width)
            if x > 0, x + size.width > width { x = 0; y += row + spacing; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for view in subviews {
            let size = measure(view, width: bounds.width)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: size.width, height: size.height))
            x += size.width + spacing
            row = max(row, size.height)
        }
    }
}

// MARK: - Assistant (HMS)

/// One HMS notice: severity icon, dictionary text, level, part and code, and the
/// Bambu wiki address as text (nothing is opened or fetched).
private struct StudioHMSNoticeRow: View {
    let notice: StudioHMSNotice
    var compact = false
    var copy: ((String) -> Void)?
    var copied = false
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 13
    @ScaledMetric(relativeTo: .subheadline) private var valueSize: CGFloat = 15

    var body: some View {
        let severity = notice.entry.severity
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let tint = severity.tint {
                    Image(systemName: severity.symbol).foregroundStyle(tint)
                } else {
                    Image(systemName: severity.symbol).foregroundStyle(StudioColor.textSecondary)
                }
            }
            .font(.system(size: valueSize)).frame(width: 20)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(notice.text).font(.system(size: compact ? labelSize : valueSize))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("assistant.row." + notice.longCode + ".text")
                Text(severity.title + " · " + notice.entry.moduleName + " · " + notice.entry.text)
                    .font(.system(size: labelSize).monospacedDigit()).foregroundStyle(StudioColor.textSecondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("assistant.row." + notice.longCode + ".code")
                if notice.lookup == .unknown || notice.lookup == .unavailable {
                    StudioCopyPrinterCode(code: notice.entry.text)
                }
                if !compact, let url = URL(string: notice.entry.wikiURL) {
                    // Opens Safari only when tapped; Copy link stays in the menu.
                    Link(destination: url) {
                        Label(copied ? "Link copied" : "Open help page", systemImage: "safari")
                            .font(.system(size: labelSize, weight: .semibold))
                            .frame(minHeight: StudioSize.minimumTarget)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(StudioColor.textPrimary)
                    .help(notice.entry.wikiURL)
                    .contextMenu {
                        if let copy {
                            Button("Copy link", systemImage: "doc.on.doc") { copy(notice.entry.wikiURL) }
                                .accessibilityIdentifier("assistant.row." + notice.longCode + ".copy")
                        }
                    }
                    .accessibilityIdentifier("assistant.row." + notice.longCode + ".wiki")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(severity.title + ": " + notice.text)
        .accessibilityIdentifier("assistant.row." + notice.longCode)
    }
}

/// The Assistant page shown on the Device rail (Bambu's "Assistant(HMS)" tab):
/// the HMS notices the printer reports now, in its order. There is no command
/// to acknowledge them; they disappear when the printer stops reporting them.
struct StudioAssistantPage: View {
    @ObservedObject var device: StudioDeviceStore
    var displayOnlySnapshot: StudioPrinterSnapshot? = nil
    /// The phone sheet already supplies its plain-language title.
    var compact = false
    @State private var copiedURL: String?
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 13

    private var labelFont: Font { .system(size: labelSize) }
    /// HMSPanel::show_status clears the list while disconnected or connecting.
    private var reportAvailable: Bool { displayOnlySnapshot != nil || device.phase == .connected || device.phase == .stale }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                if !compact {
                HStack(alignment: .firstTextBaseline) {
                    StudioDeviceSectionTitle("Assistant")
                    Text("HMS").font(labelFont.weight(.semibold)).foregroundStyle(StudioColor.textTertiary)
                    Spacer(minLength: 0)
                }
                Text(displayOnlySnapshot == nil ? "Health notices the printer reports now. They clear when it stops reporting them." : "Last reported health notices. These may have changed.")
                    .font(labelFont).foregroundStyle(StudioColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                content
            }
            // A calm section on the page ground, as on Status (no bordered card).
            .padding(.vertical, StudioSpace.x4).frame(maxWidth: .infinity, alignment: .leading)
            if displayOnlySnapshot == nil { fixtureControls }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("assistant.page")
    }

    @ViewBuilder private var content: some View {
        if let snapshot = device.snapshot ?? displayOnlySnapshot, reportAvailable {
            let notices = StudioHMSNotice.notices(snapshot.hms,
                dictionary: device.alertDictionary)
            if notices.shown.isEmpty {
                // The compact sheet already presents the active print warning above this list.
                if !compact || !StudioPrinterErrorCode.isActive(snapshot.printError) {
                    let current = displayOnlySnapshot == nil && device.statusIsFresh
                    Label(current ? "No health notices reported." : "No health notices in the last report.",
                          systemImage: current ? "list.bullet" : "clock")
                        .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("assistant.empty")
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(notices.shown) { notice in
                        if notice.id != notices.shown.first?.id { Divider().padding(.vertical, 10) }
                        StudioHMSNoticeRow(notice: notice, copy: { copy($0) }, copied: copiedURL == notice.entry.wikiURL)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("assistant.list")
            }
            if notices.hidden > 0 && !compact {
                Text(notices.hidden == 1 ? "1 internal printer notice isn't shown."
                     : "\(notices.hidden) internal printer notices aren't shown.")
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("assistant.hidden")
            }
            if !compact && (device.phase == .stale || displayOnlySnapshot != nil) {
                Text("The printer's status is out of date, so these notices may have changed.")
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("assistant.stale")
            }
        } else {
            Text("Notices appear while the printer is connected.")
                .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("assistant.unavailable")
        }
    }

    private func copy(_ url: String) {
        UIPasteboard.general.string = url
        copiedURL = url
    }

    /// Simulator test printer only ("filament" device fixture): raise or clear a
    /// print_error with a matching HMS notice (StudioFilamentUIFixture.injectError).
    @ViewBuilder private var fixtureControls: some View {
        #if targetEnvironment(simulator)
        if StudioDeviceUIFixture.activeName == "filament" {
            VStack(alignment: .leading, spacing: 8) {
                Text("Test printer: simulate a printer error").font(labelFont.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
                StudioErrorButtonFlow(spacing: 8) {
                    ForEach(StudioFilamentUIFixture.injectableErrors, id: \.code) { item in
                        Button(item.title) { StudioFilamentUIFixture.injectError(item.code) }
                            .buttonStyle(.studioSecondary)
                            .accessibilityIdentifier(item.code == 0 ? "assistant.fixture.clear"
                                : "assistant.fixture.inject." + StudioPrinterErrorCode.ecode(item.code))
                    }
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("assistant.fixture")
        }
        #endif
    }
}

// MARK: - Test printer

#if targetEnvironment(simulator)
extension StudioFilamentUIFixture {
    /// Test-printer behaviour for this feature's commands; false = not handled.
    /// The fixture replies (result "success") and then publishes its report, so
    /// a cleared print_error arrives right after the reply. ams_control and
    /// auto_stop_ams_dry are left to the filament fixture; a task pause / resume
    /// without "err" is left to the print-control fixture.
    static let printerErrorsFixture: FeatureHandler = { fixture, envelope, name, fields, _ in
        switch (envelope, name) {
        case ("system", "uiop"):
            // The error dialog was closed; the printer's report does not change.
            return fields["name"] as? String == "print_error"
        case ("print", "resume"), ("print", "ignore"), ("print", "stop"):
            guard fields["err"] != nil else { return false }
            StudioFilamentUIFixture.clearSimulatedError(fixture)
            if name == "stop" { fixture.report["gcode_state"] = "FAILED" }
            else if fixture.report["gcode_state"] as? String == "PAUSE" { fixture.report["gcode_state"] = "RUNNING" }
            return true
        case ("print", "idle_ignore"), ("print", "clean_print_error"), ("print", "refresh_nozzle"),
             ("print", "close_air_filt"):
            StudioFilamentUIFixture.clearSimulatedError(fixture)
            return true
        case ("print", "buzzer_ctrl"):
            // Silencing the alarm does not clear the fire error.
            return true
        default:
            return false
        }
    }

    private static func clearSimulatedError(_ fixture: StudioFilamentUIFixture) {
        fixture.report["print_error"] = 0
        fixture.report["hms"] = [[String: Any]]()
    }

    /// Codes the Assistant page's test-printer buttons raise (0 clears).
    static let injectableErrors: [(title: String, code: Int)] = [
        ("Fire alarm", 0x0300_8044), ("Pile-up", 0x0300_800A), ("Spaghetti", 0x0300_8003),
        ("Rack homing", 0x0700_8036), ("AMS drying", 0x0502_C010), ("Hotend switch", 0x0502_4017),
        ("AMS mapping", 0x07FF_8012), ("Unknown code", 0x0300_FFFF), ("Internal code", 0x0C00_8002), ("Clear", 0),
    ]

    /// Simulator UI tests: raises `code` as the test printer's print_error with a
    /// related HMS notice and publishes the report (0 clears both). From a UI
    /// test, launch with STUDIO_UI_TEST_DEVICE_FIXTURE=filament, open Device →
    /// Assistant (device.tab.assistant) and tap assistant.fixture.inject.<ECODE>
    /// (e.g. assistant.fixture.inject.0300800A) or assistant.fixture.clear.
    static func injectError(_ code: Int) {
        let fixture = shared
        fixture.report["print_error"] = code
        if code > 0 {
            let notice = relatedNotice(code)
            fixture.report["hms"] = [["attr": Int(notice.attr), "code": Int(notice.code)]]
        } else {
            fixture.report["hms"] = [[String: Any]]()
        }
        fixture.publish()
    }

    /// An H2C dictionary notice that goes with each simulated error.
    private static func relatedNotice(_ code: Int) -> (attr: UInt32, code: UInt32) {
        // AI-monitor errors pair with the matching AI notice (hms_en_31B device_hms).
        switch UInt32(truncatingIfNeeded: code) {
        case 0x0300_800A: return (0x0C00_0300, 0x0003_0006) // Purged filament may have piled up
        case 0x0300_8003: return (0x0C00_0300, 0x0003_0008) // Possible spaghetti defects
        default: break
        }
        switch UInt32(truncatingIfNeeded: code) >> 16 {
        case 0x0300: return (0x0300_A500, 0x0001_0001) // Flame sensor 1 abnormal (fatal)
        case 0x0700: return (0x1A00_2100, 0x0001_0002) // Rack power loss (fatal)
        case 0x0502: return (0x1800_9300, 0x0002_0003) // AMS-HT A fan (serious)
        case 0x0C00: return (0x0500_0300, 0x0002_0012) // Internal (hidden)
        default: return (0x0700_F400, 0x0002_0001) // Hotend matching (serious)
        }
    }
}
#endif


/// Only a formatted public printer code reaches the pasteboard, on explicit tap.
struct StudioCopyPrinterCode: View {
    let code: String
    @State private var copied: String?
    var body: some View {
        Button {
            UIPasteboard.general.string = code
            copied = code
        } label: {
            Label(copied == code ? "Code copied" : "Copy code", systemImage: copied == code ? "checkmark" : "doc.on.doc")
                .studioFont(.footnote)
                .frame(minHeight: StudioSize.minimumTarget)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Copy printer code " + code)
        .accessibilityValue(copied == code ? "Copied" : "")
        .accessibilityIdentifier("errors.copyCode." + code)
    }
}
