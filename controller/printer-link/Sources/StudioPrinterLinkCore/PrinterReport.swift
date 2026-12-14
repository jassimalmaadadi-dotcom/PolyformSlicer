import Foundation

/// The printer's `print` report as this session has received it. Bambu sends
/// a full report after pushall and deltas otherwise; objects are merged key by
/// key and arrays replaced, so the latest value of every field is kept.
/// Belongs to one MQTT session: a new session starts empty.
struct PrinterReportState {
    /// StudioLANPrint.swift:85.
    static let idleStates: Set<String> = ["IDLE", "FINISH", "FAILED"]
    static let externalIDs = [254, 255]
    static let a1Models: Set<String> = ["N1", "N2S"]

    private(set) var print: [String: Any] = [:]
    /// Monotonic receipt time of the newest push_status report.
    private(set) var lastReportAt: Double?
    private(set) var reportCount = 0
    /// For each top-level field, the number (1-based reportCount) of the
    /// newest report of this session that carried it. The merged value alone
    /// cannot say whether a field is current evidence or left over.
    private(set) var carriedBy: [String: Int] = [:]
    private(set) var a1FullModel: String?
    private(set) var a1StartReport: (taskID: String, state: WatchState)?
    private(set) var a1FullStatus: (code: String?, count: Int, receipt: Double, idle: Bool)?
    private(set) var h2cVersion: (count: Int, receipt: Double)?
    private(set) var h2cConflict = false
    private(set) var a1VersionModel: String?
    private(set) var a1VersionChecked = false
    private(set) var a1IdentityConflict = false
    private var a1LastExplicitModel: String?
    private(set) var rackFull: (count: Int, receipt: Double, fields: [String: Any])?
    private(set) var lastRackFullCount = 0
    private(set) var rackSeen = false
    private(set) var rackIdle = false
    private var lastRackIdentity: String?
    private var rackConflict = false
    private(set) var feedFull: (count: Int, receipt: Double, fields: [String: Any])?

    mutating func apply(_ report: [String: Any], at receipt: Double) {
        if report["result"] == nil && (report["msg"] == nil || LinkJSON.int(report["msg"]) == 0) {
            // Firmware fields on a full report replace earlier partial progress.
            print.removeValue(forKey: "upgrade_state")
            print.removeValue(forKey: "cfg")
        }
        Self.merge(&print, report)
        lastReportAt = receipt
        reportCount += 1
        for key in report.keys { carriedBy[key] = reportCount }
        a1StartReport = nil
        if report["printer_type"] != nil { h2cConflict = true }
        if h2cVersion != nil && (report["result"] != nil || LinkJSON.int(report["msg"]) == nil ||
            report["fun"] != nil || (report["device"] as? [String: Any])?["holder"] != nil ||
            report["gcode_state"] != nil) { feedFull = nil }
        guard report["result"] == nil else { return }
        let kind = report["msg"] == nil ? 0 : (report["msg"] as? NSNumber).flatMap { Self.integer($0) }
        if kind == 0 || kind == 1 { observeRack(report, full: kind == 0, receipt: receipt) }
        if kind == 0 {
            feedFull = (reportCount, receipt, report)
        } else if kind != 1 || ["printer_type", "ams", "vt_tray", "vir_slot", "nozzle_diameter",
                                "nozzle_type", "flag3"].contains(where: { report[$0] != nil }) ||
                    (report["device"] != nil && ((report["device"] as? [String: Any]).map {
                        $0["nozzle"] != nil || $0["extruder"] != nil
                    } ?? true)) {
            feedFull = nil
        }
        if kind == 0 {
            let code = report["printer_type"] as? String
            a1FullModel = code.flatMap { Self.a1Models.contains($0) ? $0 : nil }
            a1FullStatus = (code, reportCount, receipt, Self.idleStates.contains((report["gcode_state"] as? String ?? "").uppercased()))
        } else if kind == 1, let model = report["printer_type"], model as? String != a1FullModel {
            a1FullModel = nil
        }
        if (kind == 0 || kind == 1), let raw = report["printer_type"] {
            let code = raw as? String
            if code == nil || a1LastExplicitModel.map({ $0 != code }) == true ||
                a1VersionModel.map({ $0 != code }) == true { a1IdentityConflict = true }
            a1LastExplicitModel = code
        }
        guard kind == 0 || kind == 1, let taskID = Self.a1TaskID(report["subtask_id"]) else { return }
        switch (report["gcode_state"] as? String)?.uppercased() {
        case "PREPARE", "SLICING": a1StartReport = (taskID, .preparing)
        case "RUNNING": a1StartReport = (taskID, .printing)
        case "FINISH": a1StartReport = (taskID, .completed)
        case "PAUSE", "FAILED": a1StartReport = (taskID, .attention)
        default: break
        }
    }

    mutating func requestH2CVersion() {
        h2cVersion = nil
    }

    mutating func observeH2CVersion(_ info: [String: Any], correlated: Bool, at receipt: Double) {
        guard Self.h2cProduct(info) else {
            h2cConflict = true
            return
        }
        if correlated && !h2cConflict { h2cVersion = (reportCount, receipt) }
    }

    private static func h2cProduct(_ info: [String: Any]) -> Bool {
        guard info["command"] as? String == "get_version",
              info["result"] == nil || info["result"] as? String == "success",
              let modules = info["module"] as? [[String: Any]] else { return false }
        var names = Set<String>()
        for module in modules {
            guard let name = module["name"] as? String, !name.isEmpty, name.utf8.count <= 128,
                  name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                  names.insert(name).inserted else { return false }
            let product = module["product_name"] as? String
            if name == "ota" && product != "Bambu Lab H2C" { return false }
            if name == "ota" || name == "esp32" {
                let project = module["project_name"] as? String
                if module["product_name"] != nil && product != "" && product != "Bambu Lab H2C" ||
                    a1Models.contains(project ?? "") || RackPrintModel(code: project) != nil { return false }
            }
        }
        return names.contains("ota")
    }

    mutating func requestA1Version() {
        a1VersionChecked = false
    }

    mutating func observeA1Version(_ info: [String: Any]) {
        a1VersionChecked = true
        guard let model = Self.versionModel(info),
              a1VersionModel == nil || a1VersionModel == model,
              a1LastExplicitModel == nil || a1LastExplicitModel == model else {
            a1IdentityConflict = true
            return
        }
        a1VersionModel = model
    }

    private static func versionModel(_ info: [String: Any]) -> String? {
        guard info["result"] == nil || info["result"] as? String == "success",
              let modules = info["module"] as? [[String: Any]] else { return nil }
        let ota = modules.filter { $0["name"] as? String == "ota" }
        let boards = modules.filter { $0["name"] as? String == "esp32" }
        guard ota.count == 1, boards.count == 1, boards[0]["hw_ver"] as? String == "AP05" else { return nil }
        let product = ota[0]["product_name"] as? String
        guard ota[0]["product_name"] == nil || product != nil else { return nil }
        let rawProjects = (ota + boards).compactMap { $0["project_name"] }
        let projects = rawProjects.compactMap { $0 as? String }
        guard rawProjects.count == projects.count else { return nil }
        // A1 mini 01.04.00.00 (ha-bambulab #1257) omits the OTA product.
        // Both projects must agree in this single command-session proof.
        if product == nil, projects == ["N1", "N1"] {
            let boardProduct = boards[0]["product_name"] as? String
            guard boards[0]["product_name"] == nil || boardProduct == "" || boardProduct == "Bambu Lab A1 mini" else { return nil }
            return "N1"
        }
        if product == "Bambu Lab A1 mini", projects.allSatisfy({ $0 == "N1" }) { return "N1" }
        if projects == ["N2S", "N2S"], product == nil || product == "Bambu Lab A1" { return "N2S" }
        return nil
    }

    private mutating func observeRack(_ report: [String: Any], full: Bool, receipt: Double) {
        let model = RackPrintModel(code: report["printer_type"] as? String)
        let device = report["device"] as? [String: Any]
        let holder = device?["holder"] as? [String: Any]
        let flags = RackPrintReview.integer(holder?["info2"])
        if model != nil || flags.map({ [2, 4].contains($0 & 30) }) == true { rackSeen = true }
        if report["printer_type"] != nil {
            let identity = model?.rawValue ?? report["printer_type"] as? String
            if let previous = lastRackIdentity, previous != identity { rackConflict = true }
            lastRackIdentity = identity
        }
        if let state = report["gcode_state"] as? String {
            rackIdle = Self.idleStates.contains(state.uppercased())
        } else if full || report["gcode_state"] != nil {
            rackIdle = false
        }
        if full {
            lastRackFullCount = reportCount
            rackFull = model != nil && report["gcode_state"] != nil && !rackConflict
                ? (reportCount, receipt, report) : nil
        } else if rackConflict || report["ams"] != nil || report["device"] != nil &&
                    (device == nil || ["holder", "nozzle", "extruder"].contains(where: { device?[$0] != nil })) {
            rackFull = nil
        }
    }

    /// Whether a report after the first `count` reports of this session
    /// carried `field` (0: any report of this session).
    func received(_ field: String, after count: Int) -> Bool { (carriedBy[field] ?? 0) > count }

    private static func merge(_ base: inout [String: Any], _ delta: [String: Any]) {
        for (key, value) in delta {
            if let nested = value as? [String: Any], var existing = base[key] as? [String: Any] {
                merge(&existing, nested)
                base[key] = existing
            } else {
                base[key] = value
            }
        }
    }

    // Field readings as the iPad's snapshot takes them (StudioPrinterTelemetry).
    var gcodeState: String? { print["gcode_state"] as? String }
    var gcodeFile: String? { print["gcode_file"] as? String }
    var jobName: String? { print["subtask_name"] as? String }
    var printError: Int? { Self.integer(print["print_error"]) }

    var isIdle: Bool { gcodeState.map { Self.idleStates.contains($0.uppercased()) } ?? false }

    var firmwareBlocksPrint: Bool {
        let upgrade = print["upgrade_state"] as? [String: Any]
        if print["upgrade_state"] != nil && upgrade == nil { return true }
        for key in ["force_upgrade", "consistency_request"] where upgrade?[key] != nil {
            if LinkJSON.bool(upgrade?[key]) == nil { return true }
        }
        var force = LinkJSON.bool(upgrade?["force_upgrade"]) == true
        if let cfg = print["cfg"] as? String, let digit = cfg.last?.hexDigitValue, cfg.allSatisfy(\.isHexDigit) {
            force = digit & 4 != 0
        }
        return force || LinkJSON.bool(upgrade?["consistency_request"]) == true ||
            Self.integer(upgrade?["dis_state"]) == 2 ||
            ["DOWNLOADING", "FLASHING", "UPGRADE_REQUEST", "PRE_FLASH_START", "PRE_FLASH_SUCCESS"]
                .contains(upgrade?["status"] as? String ?? "")
    }

    func age(at now: Double) -> Double? { lastReportAt.map { max(0, now - $0) } }

    static func integer(_ value: Any?) -> Int? {
        if let text = value as? String { return Int(text) }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
        return number.intValue
    }

    static func a1TaskID(_ value: Any?) -> String? {
        guard let number = integer(value), (1...Int(Int32.max)).contains(number) else { return nil }
        let id = String(number)
        if let raw = value as? String, raw != id { return nil }
        return id
    }

    private static func idText(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.stringValue }
        return nil
    }

    /// Every slot the job uses must exist and be loaded on the printer now:
    /// the rule of bridge_print.check_mapping_against_printer. The Mac route
    /// carries no per-filament type list, so the material comparison (which
    /// that rule applies only when a type is given) does not apply.
    func mappingProblem(_ amsMapping2: [[String: Int]]) -> String? {
        let ams = print["ams"] as? [String: Any]
        var units: [String: [String: Any]] = [:]
        for case let unit as [String: Any] in (ams?["ams"] as? [Any]) ?? [] {
            if let id = Self.idText(unit["id"]) { units[id] = unit }
        }
        // As the bridge's summary: vir_slot (H2C), when present, replaces vt_tray.
        var externals: [[String: Any]] = []
        for key in ["vt_tray", "vir_slot"] where print[key] != nil {
            if let list = print[key] as? [Any] { externals = list.compactMap { $0 as? [String: Any] } }
            else if let single = print[key] as? [String: Any] { externals = [single] }
            else { externals = [] }
        }
        var used = 0
        for slot in amsMapping2 {
            guard let amsID = slot["ams_id"], let slotID = slot["slot_id"] else { return "invalid_mapping" }
            if amsID == 255 && slotID == 255 { continue } // project filament not used on this plate
            used += 1
            let tray: [String: Any]?
            if Self.externalIDs.contains(amsID) {
                tray = externals.first { Self.idText($0["id"]) == String(amsID) }
            } else {
                guard let unit = units[String(amsID)] else { return "mapped_ams_missing" }
                tray = ((unit["tray"] as? [Any]) ?? []).compactMap { $0 as? [String: Any] }
                    .first { Self.idText($0["id"]) == String(slotID) }
            }
            guard let tray, let type = tray["tray_type"] as? String, !type.isEmpty else { return "mapped_slot_empty" }
        }
        return used == 0 ? "no_mapped_filament" : nil
    }
}

struct ReplyClassification: Equatable {
    let outcome: PrintOutcome
    let errCode: Int
    let reason: String?
}

enum ReplyClassifier {
    /// Identical to StudioLANPrint.swift:194-208: accepted only on an explicit
    /// success with no error code; a refusal is a failure; anything else is
    /// unknown and is never resent.
    static func classify(_ reply: [String: Any]) -> ReplyClassification {
        let result = (reply["result"] as? String)?.lowercased()
        let errorCode = (reply["err_code"] as? NSNumber)?.intValue ?? (reply["err_code"] as? String).flatMap(Int.init) ?? 0
        let reason = reply["reason"] as? String
        if errorCode != 0 || result == "fail" || result == "failed" {
            return ReplyClassification(outcome: .refused, errCode: errorCode, reason: reason)
        }
        guard result == "success" else {
            return ReplyClassification(outcome: .unknown, errCode: errorCode, reason: reason)
        }
        return ReplyClassification(outcome: .sent, errCode: errorCode, reason: reason)
    }
}

/// The printer as the merged report showed it when project_file was
/// published (the publish requires it idle). Evidence must differ from it.
struct WatchBaseline: Equatable {
    let error: Int
    /// gcode_state, uppercased: IDLE, FINISH or FAILED.
    let state: String?
    /// subtask_name (the previous job's name, possibly equal to ours).
    let jobName: String?

    init(error: Int, state: String?, jobName: String? = nil) {
        self.error = error; self.state = state; self.jobName = jobName
    }
}

/// Which reports may count as evidence for the start: those the session that
/// carried the command received after the printer answered it (the answer
/// and push_status share the printer's report topic, so later reports were
/// written after it processed the command), and every report of a later,
/// reconnected session.
struct WatchFence: Equatable {
    let session: UUID
    let reportsAtAnswer: Int

    func after(in session: UUID) -> Int { session == self.session ? reportsAtAnswer : 0 }
}

enum PrintWatch {
    enum Verdict: Equatable { case none, preparing, printing, completed, attention }

    /// The iPad's start-watch rules (StudioLANStartWatch.observe in
    /// StudioLANPrint.swift), judged only on evidence from after the command:
    /// * a field counts only if a report after `after` carried it, so the
    ///   merged report's pre-command values (the previous job's FINISH,
    ///   subtask_name or print_error) never decide anything;
    /// * the job is ours only by the uploaded file's unique marker in
    ///   gcode_file; then a print_error that is new since the publish is
    ///   attention, and once the state moved after the command (`stateMoved`:
    ///   a gcode_state other than the one at publish was carried after the
    ///   fence) PAUSE/FAILED is attention, RUNNING printing, FINISH completed and
    ///   PREPARE/SLICING preparing (once);
    /// * our task name alone (no gcode_file in this session, a name other than
    ///   the previous job's, carried after the command) is only a preparing
    ///   hint and never settles the job either way.
    static func verdict(_ report: PrinterReportState, after: Int, marker: String, taskName: String,
                        baseline: WatchBaseline, stateMoved: Bool, preparingReported: Bool, sawBusy: Bool = false) -> Verdict {
        guard report.reportCount > after, report.received("gcode_state", after: after),
              let state = report.gcodeState?.uppercased() else { return .none }
        let ours = !marker.isEmpty && (report.gcodeFile ?? "").contains(marker)
        let backToIdle = sawBusy && ["IDLE", "FINISH", "FAILED"].contains(state)
        guard ours else {
            // Cancellation during preparation may clear gcode_file before
            // this upload's marker was ever reported. End the start wait as
            // attention, never printing; the durable owner-check fence stays.
            if backToIdle { return .attention }
            if stateMoved, !preparingReported, report.gcodeFile == nil, report.jobName == taskName,
               report.received("subtask_name", after: after), report.jobName != baseline.jobName,
               state == "PREPARE" || state == "SLICING" {
                return .preparing
            }
            return .none
        }
        let newError = report.received("print_error", after: after) && (report.printError ?? 0) != 0 &&
            report.printError != baseline.error
        if newError { return .attention }
        guard stateMoved else { return .none }
        switch state {
        case "PAUSE", "FAILED": return .attention
        case "RUNNING": return .printing
        case "FINISH": return .completed
        case "PREPARE", "SLICING": return preparingReported ? .none : .preparing
        case "IDLE" where backToIdle: return .attention
        default: return .none
        }
    }

    /// A gcode_state carried after `after` that differs from the one at
    /// publish: the printer moved after the command (sticky per job).
    static func stateMoved(_ report: PrinterReportState, after: Int, baseline: WatchBaseline) -> Bool {
        guard report.received("gcode_state", after: after), let state = report.gcodeState?.uppercased() else { return false }
        return state != baseline.state
    }

    /// StudioLANPrint.swift:212.
    static func marker(forPrinterFile file: String) -> String { String(file.prefix { $0 != "." }) }
}

extension StudioFeedReview {
    /// Normalize the installed positions to their wire IDs. An active
    /// replacement target cannot alias another installed nozzle.
    func h2cToolTypes(in report: [String: Any]) -> [String]? {
        typealias Record = [String: Any]
        guard let nozzle = (report["device"] as? Record)?["nozzle"] as? Record,
              let items = nozzle["info"] as? [Record] else { return nil }
        let target = RackPrintReview.integer(nozzle["tar_id"])
        guard nozzle["tar_id"] == nil || (16...31).contains(target ?? -1) else { return nil }
        var seen = Set<Int>(), wires: [Int: Record] = [:]
        for item in items {
            guard let actual = RackPrintReview.integer(item["id"]), actual == 0 || actual == 1 || (16...31).contains(actual),
                  seen.insert(actual).inserted else { return nil }
            let size = (item["diameter"] as? String).flatMap(Double.init) ?? (item["diameter"] as? NSNumber)?.doubleValue
            if item["type"] as? String == "N/A" && size == 0 && LinkJSON.bool(item["diameter"]) == nil { continue }
            let wire = actual == 0 ? target ?? 0 : actual
            guard wires.updateValue(item, forKey: wire) == nil else { return nil }
        }
        var result: [String] = []
        for tool in tools {
            guard let entry = wires[tool.id], RackPrintReview.integer(entry["id"]) == (tool.actual_id ?? tool.id),
                  let type = entry["type"] as? String, Tool.supportedType(type),
                  tool.nozzle_type == nil || tool.nozzle_type == type else { return nil }
            result.append(type)
        }
        return result
    }

    /// Require the H2C dual footprint independently of the OTA product name.
    private static func h2cTopology(_ report: [String: Any]) -> Bool {
        typealias Record = [String: Any]
        guard report["printer_type"] == nil, LinkJSON.int(report["msg"]) == 0,
              report["result"] == nil, let fun = report["fun"] as? String, fun.utf8.count == 16,
              let flags = UInt64(fun, radix: 16), flags & (1 << 60) != 0,
              let device = report["device"] as? Record,
              let extruder = device["extruder"] as? Record,
              let state = RackPrintReview.integer(extruder["state"]), state & 15 == 2,
              let identities = extruder["info"] as? [Record], identities.count == 2,
              Set(identities.compactMap({ RackPrintReview.integer($0["id"]) })) == [0, 1],
              let nozzle = device["nozzle"] as? Record, let items = nozzle["info"] as? [Record],
              (1...18).contains(items.count) else { return false }
        if let raw = device["holder"] {
            // Keep unsigned decimal fields in step with native_server.h2c_topology.
            func unsigned(_ value: Any) -> Int? {
                if let text = value as? String {
                    guard (1...19).contains(text.utf8.count),
                          text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                }
                return RackPrintReview.integer(value)
            }
            guard let holder = raw as? Record else { return false }
            if let status = holder["stat"], unsigned(status) != 0 { return false }
            // DevNozzleRack V1: info2 bits 1...4 must identify AB. Only
            // legacy AB reports use the calibration flag alone.
            if let value = holder["info2"] {
                guard let flags = unsigned(value), flags & 30 == 0 else { return false }
            } else {
                guard let info = LinkJSON.int(holder["info"]), info == 0 || info == 1 else { return false }
            }
        }
        var seen = Set<Int>(), installed = false
        for item in items {
            guard let id = RackPrintReview.integer(item["id"]), id == 0 || id == 1 || (16...31).contains(id),
                  seen.insert(id).inserted, let type = item["type"] as? String, !type.isEmpty,
                  type == type.trimmingCharacters(in: .whitespacesAndNewlines), type.utf8.count <= 128,
                  LinkJSON.bool(item["diameter"]) == nil,
                  let size = (item["diameter"] as? String).flatMap(Double.init) ??
                             (item["diameter"] as? NSNumber)?.doubleValue else { return false }
            if size == 0 && type == "N/A" { continue }
            guard (0.1...1.0).contains(size), type != "N/A",
                  RackPrintReview.integer(item["stat"]) != nil else { return false }
            installed = true
        }
        return installed
    }

    /// Use one post-request full status. A later relevant delta revokes it.
    func agrees(with report: [String: Any], versionModel: String?) -> Bool {
        typealias Record = [String: Any]
        func unique(_ raw: Any?, _ wanted: Int) -> Record? {
            guard let items = raw as? [Record] else { return nil }
            let matching = items.filter { PrinterReportState.integer($0["id"]) == wanted }
            return matching.count == 1 ? matching[0] : nil
        }
        func bit(_ raw: Any?, _ position: Int) -> Bool {
            guard let text = raw as? String, let mask = UInt64(text, radix: 16) else { return false }
            return mask & (1 << position) != 0
        }
        let dual = isH2CProductReview || ["O1C", "O1D", "O1E", "N6"].contains { printer_type?.hasPrefix($0) == true }
        if isH2CProductReview {
            guard versionModel == nil, Self.h2cTopology(report) else { return false }
        } else {
            guard let printer_type,
                  (report["printer_type"] == nil ? versionModel : report["printer_type"] as? String) == printer_type else { return false }
        }
        guard let state = report["gcode_state"] as? String, PrinterReportState.idleStates.contains(state.uppercased()) else { return false }
        for feed in feeds {
            let amsID = feed.ams_id, slot = feed.slot_id
            let tray: Record
            if amsID >= 254 {
                let source = report["vir_slot"] ?? report["vt_tray"]
                let holders = (source as? [Record]) ?? (source as? Record).map { [$0] } ?? []
                guard !dual, holders.count == 1, let external = unique(holders, amsID) else { return false }
                tray = external
            } else {
                guard let ams = report["ams"] as? Record, let unit = unique(ams["ams"], amsID),
                      let item = unique(unit["tray"], slot), let color = item["tray_color"] as? String,
                      (color.hasPrefix("#") ? color : "#" + color).uppercased() == feed.color else { return false }
                let positions: (Int, Int)
                switch amsID {
                case 0...3: positions = (amsID, amsID * 4 + slot)
                case 128...135 where slot == 0: positions = (4 + amsID - 128, 16 + amsID - 128)
                case 16...31: positions = (12, 24 + slot)
                default: return false
                }
                guard bit(ams["ams_exist_bits"], positions.0), bit(ams["tray_exist_bits"], positions.1) else { return false }
                if unit["info"] != nil {
                    guard let info = unit["info"] as? String, let value = UInt64(info, radix: 16),
                          Int((value >> 8) & 15) == feed.physical else { return false }
                    if isH2CProductReview {
                        guard (amsID < 4 && (1...3).contains(value & 15)) ||
                              ((128...135).contains(amsID) && value & 15 == 4) else { return false }
                    }
                } else if dual { return false }
                tray = item
            }
            guard tray["tray_type"] as? String == feed.material else { return false }
        }
        let device = report["device"] as? Record
        guard report["device"] == nil || device != nil else { return false }
        for tool in tools {
            let raw: Any?
            if let nozzle = device?["nozzle"] {
                guard let entry = unique((nozzle as? Record)?["info"], tool.actual_id ?? tool.id),
                      let status = PrinterReportState.integer(entry["stat"]), status >= 0, status & 7 == 0 else { return false }
                raw = entry["diameter"]
            } else {
                guard tools.count == 1, !dual, tool.id == 0 else { return false }
                raw = report["nozzle_diameter"]
            }
            let diameter: Double?
            if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                diameter = number.doubleValue
            } else {
                diameter = (raw as? String).flatMap(Double.init)
            }
            guard let diameter, diameter * 1000 == Double(tool.diameter_um) else { return false }
        }
        return true
    }
}
