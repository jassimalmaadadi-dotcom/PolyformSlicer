import Foundation
import CoreFoundation
import CryptoKit

// Reported values only. Inventory IDs stay in their own namespaces; none of
// these records grants control capability or represents a selected slice preset.
struct StudioPrinterSlotReference: Equatable, Sendable {
    let amsID: String
    let trayID: String
}

struct StudioPrinterExtruder: Equatable, Sendable {
    let id: Int?
    let side: String?
    var temperature: Double?
    let targetTemperature: Double?
    let currentNozzleID: Int?
    let currentAMS: StudioPrinterSlotReference?
    let rawInfo: String?
    let rawState: String?
    /// Names describe physical device IDs, never slicer logical extruders.
    var sideSource: String?
    /// star: the slot a filament change is moving to.
    var targetAMS: StudioPrinterSlotReference? = nil
    /// stat bits 0...7 while a filament change runs (DevFilamentStep, < 15).
    var step: Int? = nil
    /// filam_bak: auto-refill backup groups, one tray bitmask per group.
    var backupGroups: [UInt64] = []
}

struct StudioPrinterTray: Equatable, Sendable {
    let id: String?
    let amsID: String?
    let material: String?
    let color: String?
    let filamentID: String?
    let presetID: String?
    var remainingPercent: Double?
    var remainingGrams: Double?
    /// A configured filament profile alone is not evidence of a present spool.
    var isPresent: Bool?
    var rawRemainingPercent: Double?
    var rawRemainingGrams: Double?
    /// Derived from tag_uid's nonzero test; the identifier itself is not kept.
    var isBrandFilament: Bool?
    var externalPhysicalExtruderID: Int?
    var side: String?
    /// cols / ctype: every colour of a multi-colour spool; 0 gradient, 1 multi, 2 single.
    var colors: [String] = []
    var colorType: Int? = nil
    var nozzleTempMin: Int? = nil
    var nozzleTempMax: Int? = nil
    /// tray_sub_brands, e.g. "PLA Basic".
    var subBrand: String? = nil
    /// cali_idx: the selected flow-dynamics (K) profile; -1 is the default.
    var caliIndex: Int? = nil
    var kValue: Double? = nil
    /// tray_reading_bits: the AMS is reading this spool's RFID tag now.
    var isReading: Bool? = nil
    var weight: Double? = nil
    /// A Bambu Lab spool's identity for the spool inventory: the SHA-256 of its tray_uuid, made
    /// here as the report is parsed (StudioSpoolMatching.tagDigest). Neither tray_uuid nor
    /// tag_uid is kept in a tray; nil for an untagged spool, an external holder or a zero UUID.
    var tagDigest: String? = nil
    /// "state" bits 5...7 (DevAmsTray::RemainFetchStatus): 1 refreshing, 4 initialising; while
    /// either is reported the amount is not settled yet.
    var remainFetchStatus: Int? = nil
}

struct StudioPrinterAMS: Equatable, Sendable {
    let id: String?
    let typeCode: Int?
    let boundExtruderID: Int?
    let rawInfo: String?
    var temperature: Double?
    var humidityPercent: Double?
    var humidityLevel: Int?
    var remainingDryMinutes: Double?
    let dryingState: Int?
    var trays: [StudioPrinterTray]
    let traysReported: Bool
    var isPresent: Bool?
    var firmware: String?
    var productName: String?
    /// info bits 30...31: 0 coarse estimate; 1 accurate estimate.
    var remainingEstimateVersion: Int?
    var dryingSubstate: Int?
    /// Explicit info or a narrowly supported upstream legacy config default.
    var typeSource: String?
    /// dry_setting while drying (fun2 bit 5): filament type, °C, hours.
    var dryFilament: String? = nil
    var dryTemperature: Int? = nil
    var dryHours: Int? = nil
    /// dry_sf_reason: why drying cannot start now (Bambu's CannotDryReason codes).
    var cannotDryReasons: [Int]? = nil
}

struct StudioPrinterNozzle: Equatable, Sendable {
    /// The entire reported packed ID, not a serial number or a slicer tool ID.
    let id: Int?
    let position: Int?
    let location: String?
    let diameter: Double?
    let type: String?
    let status: Int?
    let filamentID: String?
    let color: String?
    let wear: Double?

    // DevNozzleSystem.cpp s_parse_nozzle_type. Never substitute the desktop's
    // default material/flow when the report contains an unknown future code.
    var materialName: String? {
        switch type {
        case "stainless_steel": return "Stainless Steel"
        case "hardened_steel": return "Hardened Steel"
        case "tungsten_carbide": return "Tungsten Carbide"
        default:
            guard let type, type.count >= 4 else { return nil }
            switch String(type.dropFirst(2).prefix(2)) {
            case "00": return "Stainless Steel"
            case "01": return "Hardened Steel"
            case "05": return "Tungsten Carbide"
            default: return nil
            }
        }
    }

    var flowName: String? {
        guard let type, type.count >= 4,
              !["stainless_steel", "hardened_steel", "tungsten_carbide"].contains(type) else { return nil }
        switch type.dropFirst().first {
        case "S", "A", "X": return "Standard"
        case "H", "E": return "High Flow"
        case "U": return "TPU High Flow"
        case "B": return "E3D High Flow"
        default: return nil
        }
    }

    var isInfoReliable: Bool? {
        guard id != nil, let status, status >= 0 else { return nil }
        return status & 1 == 0
    }

    var conditionName: String? {
        guard id != nil, let status, status >= 0 else { return nil }
        switch (status >> 1) & 3 {
        case 0: return "Normal"
        case 1: return "Abnormal"
        case 2: return "Unknown"
        default: return nil
        }
    }
}

/// Allowlisted get_version metadata. Deliberately excludes module serials,
/// upgrade URLs and identifiers; product labels are not exact hardware IDs.
struct StudioPrinterFirmwareModule: Equatable, Sendable {
    let firmware: String?
    let productName: String?
}

/// Identity-related fields in ONE push_status message, never a merged or
/// fresh-printer proof. Pinned upstream47a13eeb DeviceManager.cpp3177–3260
/// reads job_id as a signed64-bit value and the other identifiers as strings.
/// Zero/local IDs, unknown states and opaque filenames do not prove a new job.
struct StudioPrinterJobReport: Equatable, Sendable {
    enum Field: String, CaseIterable, Hashable, Sendable {
        case jobID = "job_id", taskID = "task_id", gcodeFile = "gcode_file"
        case projectID = "project_id", profileID = "profile_id", subtaskID = "subtask_id"
        case jobName = "subtask_name", state = "gcode_state"
    }
    enum MessageKind: Equatable, Sendable { case full, delta }
    let messageKind: MessageKind
    /// Includes explicit null, empty or malformed values. Absence and an
    /// unusable reported value must remain distinguishable to future tracing.
    let presentFields: Set<Field>
    let values: [Field: String]
    // Only a fresh local print may use this normalized ID. Other commands
    // retain their existing, stricter text-only task identity policy.
    var localSubtaskID: String? = nil
    static func localID(_ value: PrinterJSON?) -> String? {
        guard let raw = value?.integerTokenText, let n = Int32(raw), n > 0, String(n) == raw else { return nil }
        return raw
    }
    subscript(_ field: Field) -> String? { values[field] }

    /// Stop alone accepts a canonical integer task ID or a zero placeholder
    /// paired with the other positive numeric ID. Inspect the original
    /// tokens before the ordinary job parser's numeric normalization. Never
    /// fill a field from the merged snapshot, a name or an earlier packet.
    func forStop(_ raw: [String: PrinterJSON]) -> Self? {
        guard raw["command"]?.text == "push_status", raw["result"] == nil else { return nil }
        var fields = presentFields, normalized = values
        if fields.contains(.jobID) {
            guard let text = raw["job_id"]?.integerTokenText, let id = Int64(text),
                  id >= 0, String(id) == text, self[.jobID] == text else { return nil }
            if id == 0 {
                // H2C local jobs can report job_id and subtask_id as "0"
                // while the printer assigns a real decimal task_id.
                guard let task = raw["task_id"]?.integerTokenText, let number = Int64(task),
                      number > 0, String(number) == task else { return nil }
                fields.remove(.jobID)
                normalized[.jobID] = nil
            }
        }
        if fields.contains(.taskID) {
            guard let text = raw["task_id"]?.integerTokenText else { return nil }
            if text == "0" {
                guard fields.contains(.jobID) else { return nil }
                fields.remove(.taskID)
                normalized[.taskID] = nil
            } else if let id = Int64(text) {
                guard id > 0, String(id) == text else { return nil }
                normalized[.taskID] = text
            } else {
                // Existing opaque task strings remain valid. Reject numeric
                // overflow, decimal/exponent spellings and unknown sentinels.
                guard self[.taskID] == text, Double(text) == nil,
                      !["unknown", "null", "none", "n/a"].contains(text.lowercased()) else { return nil }
            }
        }
        // A partial zero must never erase a conflicting earlier positive ID
        // and leave that earlier confirmation valid. Require a new binding.
        if fields != presentFields && (self[.gcodeFile] == nil || self[.state] == nil) { return nil }
        return .init(messageKind: messageKind, presentFields: fields, values: normalized)
    }
}

/// A recent, identified task from one authenticated monitor message. This is
/// not proof that an app request caused the task, or permission to operate it.
struct StudioPrinterTaskIdentity: Equatable, Sendable {
    let transportSessionID: UUID
    let printerSerialSHA256: String
    let jobID: String?
    let taskID: String?
    let filename: String
    let state: String
    let receivedAt: Date
    let receivedUptime: TimeInterval

    var fingerprint: String {
        var hash = SHA256()
        for value in [transportSessionID.uuidString.lowercased(), printerSerialSHA256, jobID ?? "", taskID ?? "", filename] {
            let bytes = Data(value.utf8)
            hash.update(data: Data("\(bytes.count):".utf8)); hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    func isFresh(at date: Date, uptime: TimeInterval) -> Bool {
        let wallAge = date.timeIntervalSince(receivedAt), age = uptime - receivedUptime
        return age.isFinite && wallAge.isFinite && receivedUptime.isFinite && receivedUptime >= 0
            && (0..<15).contains(age) && (0..<15).contains(wallAge)
    }
}

struct StudioPrinterTaskTracker {
    private(set) var task: StudioPrinterTaskIdentity?
    mutating func reset() { task = nil }

    mutating func consume(_ report: StudioPrinterJobReport?, session: UUID, serialSHA256: String,
                          receivedAt: Date, receivedUptime: TimeInterval) {
        guard receivedAt.timeIntervalSince1970.isFinite, receivedUptime.isFinite, receivedUptime >= 0,
              serialSHA256.count == 64, serialSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            task = nil; return
        }
        if let old = task {
            if receivedAt < old.receivedAt || receivedUptime < old.receivedUptime { task = nil; return }
            if old.transportSessionID != session || old.printerSerialSHA256 != serialSHA256 { task = nil }
        }
        guard let report else { return } // unrelated traffic never renews age
        typealias Field = StudioPrinterJobReport.Field
        let identityFields: Set<Field> = [.jobID, .taskID, .gcodeFile, .state]
        for field in report.presentFields.intersection(identityFields) {
            guard let value = report[field], Self.valid(value, field: field) else { task = nil; return }
        }
        let job = report[.jobID], opaqueTask = report[.taskID]
        if let filename = report[.gcodeFile], let state = report[.state], job != nil || opaqueTask != nil {
            task = .init(transportSessionID: session, printerSerialSHA256: serialSHA256,
                         jobID: job, taskID: opaqueTask, filename: filename, state: state,
                         receivedAt: receivedAt, receivedUptime: receivedUptime)
            return
        }
        // Never merge identity/state from separate messages. Explicit changes,
        // malformed identity, or an incomplete replacement retire the binding.
        if report.messageKind == .full { task = nil; return }
        guard let old = task else { return }
        if (job != nil && job != old.jobID) || (opaqueTask != nil && opaqueTask != old.taskID)
            || (report[.gcodeFile] != nil && report[.gcodeFile] != old.filename)
            || (report[.state] != nil && report[.state] != old.state) { task = nil }
    }
    private static func valid(_ value: String, field: StudioPrinterJobReport.Field) -> Bool {
        guard !value.isEmpty, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              value == value.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        switch field {
        case .jobID: return Int64(value).map { $0 > 0 && String($0) == value } ?? false
        case .taskID:
            guard value.utf8.count <= 256 else { return false }
            if let numeric = Int64(value) { return numeric > 0 && String(numeric) == value }
            if let sentinel = Double(value), sentinel <= 0 || !sentinel.isFinite { return false }
            return true
        case .gcodeFile: return value.utf8.count <= 1_024
        case .state: return ["IDLE", "PREPARE", "RUNNING", "PAUSE", "FINISH", "FAILED"].contains(value)
        default: return false
        }
    }
}

/// One HMS alert as the printer reports it ({attr, code}).
struct StudioPrinterHMS: Equatable, Sendable {
    let attr: UInt32
    let code: UInt32
    /// Bambu's printed form, e.g. 0300_0100_0001_0007.
    var text: String {
        String(format: "%04X_%04X_%04X_%04X", attr >> 16, attr & 0xFFFF, code >> 16, code & 0xFFFF)
    }
}

extension StudioPrinterSnapshot {
    /// print_error as Bambu Studio shows it: eight hex digits, e.g. 0300-8003.
    static func errorText(_ value: Int) -> String {
        let hex = String(format: "%08X", UInt32(truncatingIfNeeded: value))
        return String(hex.prefix(4)) + "-" + String(hex.suffix(4))
    }
    /// The printer's own error codes, ready to show, or nil when there are none.
    var errorSummary: String? {
        var parts: [String] = []
        if let printError, printError != 0 { parts.append("Error " + Self.errorText(printError)) }
        else if let mcPrintErrorCode, mcPrintErrorCode != 0 { parts.append("Error \(mcPrintErrorCode)") }
        parts += hms.prefix(3).map { "HMS " + $0.text }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

/// DevFilaSwitch: array index 0 is input/output B, index 1 is A.
/// Malformed or missing values remain unknown; no default route is invented.
struct StudioPrinterFilamentSwitch: Equatable, Sendable {
    let inputs: [StudioFilamentSlot?]?
    let outputs: [Int]?
    let calibrationState: Int?

    init(_ value: [String: PrinterJSON]) {
        if let raw = value["in"]?.array, raw.count == 2,
           raw.allSatisfy({ $0.integer.map { $0 == -1 || (0...65535).contains($0) } == true }) {
            inputs = raw.map { item in
                guard let packed = item.integer, packed != -1 else { return nil }
                return StudioFilamentSlot(amsID: (packed >> 8) & 255, slotID: packed & 255)
            }
        } else { inputs = nil }
        if let raw = value["out"]?.array, raw.count == 2,
           raw.allSatisfy({ $0.integer.map { [0, 1, 14].contains($0) } == true }) {
            outputs = raw.compactMap(\.integer)
        } else { outputs = nil }
        calibrationState = value["stat"]?.nonnegativeInteger
    }
}

struct StudioPrinterSnapshot: Equatable, Sendable {
    var printerModel: String?
    var productName: String?
    var firmware: String?
    var printerName: String?
    var jobName: String?
    var state: String?
    /// Current stage code (stg_cur); nil when missing, negative or 255.
    var stage: Int?
    /// Planned stage codes (stg) in order; empty when not reported.
    var stageList: [Int] = []
    /// mc_print_stage, reported as a number or a numeric string.
    var printStage: Int?
    /// Percent (0...100), rather than a normalized fraction.
    var progress: Double?
    var remainingMinutes: Double?
    var currentLayer: Int?
    var totalLayers: Int?
    var bedTemperature: Double?
    var bedTargetTemperature: Double?
    var chamberTemperature: Double?
    var chamberTargetTemperature: Double?
    var extruders: [StudioPrinterExtruder] = []
    var filamentTrackSwitch: StudioPrinterFilamentSwitch?
    var ams: [StudioPrinterAMS] = []
    var nozzles: [StudioPrinterNozzle] = []
    var externalSpools: [StudioPrinterTray] = []
    // Empty reported arrays and unreported inventory are different states.
    var extrudersReported = false
    var amsReported = false
    var nozzlesReported = false
    var externalSpoolsReported = false
    var firmwareModules: [String: String] = [:]
    var firmwareModuleMetadata: [String: StudioPrinterFirmwareModule] = [:]
    var reportedFlags: [String: String] = [:]
    var connectionType: String?
    var deviceMode: String?
    var nozzleRackState: Int?
    var nozzleRackPosition: Int?
    var physicalExtruderCount: Int?
    var sideNamingSource: String?
    var remainingDetectionEnabled: Bool?
    /// The file the printer is working on (gcode_file), e.g. "native-<uuid>.gcode.3mf".
    var gcodeFile: String?
    /// Bambu's print_error (0 = none) and mc_print_error_code, as reported.
    var printError: Int?
    var mcPrintErrorCode: Int?
    /// Active HMS alerts.
    var hms: [StudioPrinterHMS] = []
    /// ams_status: main state in bits 8...15, step in bits 0...7.
    var amsStatus: Int?
    /// ams.cfs: the printer's own filament-change step list, when it sends one.
    var filamentChangeSteps: [Int]?
    /// device.extruder.state, packed (current/target/switch/loading bits).
    var extruderState: UInt64?
    /// AMS settings as last reported (cfg wins over the older flag fields).
    var insertReadEnabled: Bool?
    var powerOnReadEnabled: Bool?
    var autoRefillEnabled: Bool?
    /// cali_version: changes when the printer's flow-dynamics history changes.
    var caliVersion: Int?
    /// job_attr: bits 4...7 are the job kind (above 1: laser/cut, resume only on the printer).
    var jobAttribute: Int?
    /// The whole merged push_status report, for feature code that decodes its
    /// own fields (print options, errors, firmware state...). Read-only data;
    /// it confers no freshness or control authority beyond this snapshot's.
    /// Excluded from snapshot equality: equality compares the decoded state,
    /// so acknowledgement or unknown-field deltas still read as "no change".
    @StudioEqualityIgnored var reportTree: [String: PrinterJSON] = [:]

    fileprivate var hasUsableStatus: Bool {
        state?.isEmpty == false || progress != nil || remainingMinutes != nil ||
        currentLayer != nil || totalLayers != nil || bedTemperature != nil ||
        bedTargetTemperature != nil || chamberTemperature != nil ||
        chamberTargetTemperature != nil || extrudersReported || amsReported ||
        nozzlesReported || externalSpoolsReported
    }
}

extension StudioPrinterSnapshot {
    /// This snapshot without its continuously changing readings: progress,
    /// time left, layer, current temperatures, AMS climate and filament left.
    /// Two reports with equal milestones differ only in such readings.
    /// Anything else (state, stage, errors, HMS, job identity, hardware and
    /// switch state, targets, flags) is a transition: the device store
    /// publishes every one of those even when it batches reports, so
    /// observers that follow each published snapshot still see it.
    var milestone: StudioPrinterSnapshot {
        var value = self
        value.progress = nil; value.remainingMinutes = nil; value.currentLayer = nil
        value.bedTemperature = nil; value.chamberTemperature = nil
        value.extruders = extruders.map { extruder in
            var extruder = extruder
            extruder.temperature = nil
            return extruder
        }
        value.ams = ams.map { unit in
            var unit = unit
            unit.temperature = nil; unit.humidityPercent = nil; unit.humidityLevel = nil; unit.remainingDryMinutes = nil
            unit.trays = unit.trays.map(\.withoutRemaining)
            return unit
        }
        value.externalSpools = externalSpools.map(\.withoutRemaining)
        value.reportTree = [:] // Never compared; dropping it keeps this copy small.
        return value
    }
}

private extension StudioPrinterTray {
    var withoutRemaining: StudioPrinterTray {
        var tray = self
        tray.remainingPercent = nil; tray.remainingGrams = nil
        tray.rawRemainingPercent = nil; tray.rawRemainingGrams = nil
        return tray
    }
}

enum StudioPrinterTelemetryError: Error, Equatable, LocalizedError {
    case messageTooLarge
    case tooDeep
    case malformedJSON
    case invalidEnvelope
    case missingFullStatus
    case unsupportedStatusMessage

    var errorDescription: String? {
        switch self {
        case .messageTooLarge: return "The printer report exceeds the supported message size."
        case .tooDeep: return "The printer report contains too many nested values."
        case .malformedJSON: return "The printer report is not valid JSON."
        case .invalidEnvelope: return "The printer report must be a JSON object."
        case .missingFullStatus: return "Waiting for a full printer status report."
        case .unsupportedStatusMessage: return "The printer sent an unsupported status message type."
        }
    }
}

/// Transport-independent LAN telemetry. Never sends a query, installs a
/// certificate, obtains credentials, or mutates a printer. The caller owns
/// authentication, session identity, timestamps, and any resynchronization.
struct StudioPrinterTelemetryReducer {
    static let maximumMessageBytes = 1_048_576
    static let maximumNestingDepth = 32

    private struct AMSDryingInterlock {
        /// nil marks an ambiguous inventory ID without borrowing a unit's reasons.
        let type: Int?
        let reasons: [Int]?
    }

    private var baseline: [String: PrinterJSON]?
    private var amsDryingInterlocks: [Int: AMSDryingInterlock] = [:]
    private var versions: [String: StudioPrinterFirmwareModule] = [:]
    private(set) var hasFullStatus = false
    /// Metadata-only version replies must not refresh the caller's status age.
    private(set) var acceptedStatusUpdate = false
    /// Current-message instrumentation only; cleared on every consume/reset,
    /// including metadata replies and malformed input. No receipt time, task
    /// correlation, freshness, success or command authority is inferred here.
    private(set) var latestJobReport: StudioPrinterJobReport?
    /// Presence-qualified stage from this accepted packet only, for display.
    private(set) var latestActivityStage: StudioPrinterActivity.StagePatch?
    /// Optional read-model patch from ONE incoming envelope. The caller must
    /// capture a receipt and bind it to the authenticated transport session.
    /// This never comes from baseline/merged snapshot or grants authority.
    private(set) var latestH2CEvent: StudioH2CTelemetryEvent?

    mutating func reset() {
        baseline = nil
        amsDryingInterlocks = [:]
        versions = [:]
        hasFullStatus = false
        acceptedStatusUpdate = false
        latestJobReport = nil
        latestActivityStage = nil
        latestH2CEvent = nil
    }

    mutating func consume(_ data: Data) throws -> StudioPrinterSnapshot? {
        try consume(parsed: Result { try Self.parse(data).tree })
    }

    /// consume(_:) for a message already parsed with parse(_:), so one parse
    /// can feed every reader. A parse failure is rethrown after this message's
    /// results are cleared, exactly as consume(_:) does; it changes no state.
    mutating func consume(parsed: Result<[String: PrinterJSON], Error>) throws -> StudioPrinterSnapshot? {
        acceptedStatusUpdate = false
        latestJobReport = nil
        latestActivityStage = nil
        latestH2CEvent = nil
        let root = try parsed.get()
        let h2cFirmware = Self.h2cFirmware(root)
        var nextVersions = versions
        var hasVersionUpdate = false
        if let info = root["info"]?.object,
           info["command"]?.text == "get_version",
           info["result"]?.text != "fail",
           let modules = info["module"]?.array {
            nextVersions = [:]
            for case let .object(module) in modules {
                if let name = module["name"]?.nonemptyText {
                    nextVersions[name] = StudioPrinterFirmwareModule(
                        firmware: module["sw_ver"]?.nonemptyText,
                        productName: module["product_name"]?.nonemptyText)
                }
            }
            hasVersionUpdate = true
        }

        guard let report = root["print"]?.object,
              report["command"]?.text == "push_status" else {
            versions = nextVersions
            if h2cFirmware.isReported { latestH2CEvent = .init(report: nil, firmware: h2cFirmware) }
            guard hasVersionUpdate, hasFullStatus, let baseline else { return nil }
            return Self.snapshot(baseline, versions: versions, dryingInterlocks: amsDryingInterlocks)
        }

        let kind: Int
        if let message = report["msg"] {
            guard let value = message.integer, value == 0 || value == 1 else {
                throw StudioPrinterTelemetryError.unsupportedStatusMessage
            }
            kind = value
        } else {
            kind = 0 // Pinned Studio treats LAN push_status without msg as full.
        }
        let next: [String: PrinterJSON]
        if kind == 1 {
            guard hasFullStatus, let baseline else {
                throw StudioPrinterTelemetryError.missingFullStatus
            }
            next = Self.merge(baseline, report)
        } else {
            next = report
        }
        // Capture from report, not next: next includes older merged fields.
        // An identity-only full message may be observed here without seeding a
        // usable status baseline or refreshing acceptedStatusUpdate.
        latestJobReport = Self.jobReport(report, kind: kind)
        latestH2CEvent = .init(report: Self.h2cReport(report, kind: kind), firmware: h2cFirmware)
        let previousModel = baseline?["printer_type"]?.nonemptyText
        let reportedModel = next["printer_type"]?.nonemptyText
        let samePrinterModel = previousModel == nil || reportedModel == nil || previousModel == reportedModel
        let dryingInterlocks = Self.updateDryingInterlocks(samePrinterModel ? amsDryingInterlocks : [:],
            report: report, merged: next, isFull: kind == 0)
        let snapshot = Self.snapshot(next, versions: nextVersions, dryingInterlocks: dryingInterlocks)
        // A push_status envelope with only command/msg/model is not useful
        // telemetry. In particular a query acknowledgement never seeds a base.
        guard snapshot.hasUsableStatus else {
            // A query acknowledgement must neither erase an established base
            // nor refresh its status age. Independent version metadata can
            // still be accepted when both envelopes arrive in one message.
            versions = nextVersions
            guard hasVersionUpdate, hasFullStatus, let baseline else { return nil }
            return Self.snapshot(baseline, versions: versions, dryingInterlocks: amsDryingInterlocks)
        }
        latestActivityStage = .init(full: kind == 0, stageReported: report["stg_cur"] != nil,
            stage: report["stg_cur"]?.integer.flatMap { $0 >= 0 && $0 != 255 ? $0 : nil })
        baseline = next
        amsDryingInterlocks = dryingInterlocks
        hasFullStatus = true
        versions = nextVersions
        // A delta may change retained metadata without reporting a current
        // reading. Only usable fields in this message earn freshness; inherited
        // fields must not turn an empty delta or query ACK into a new status.
        acceptedStatusUpdate = kind == 0 || Self.snapshot(report, versions: nextVersions).hasUsableStatus
        return snapshot
    }

    private static func merge(_ base: [String: PrinterJSON], _ delta: [String: PrinterJSON]) -> [String: PrinterJSON] {
        var result = base
        for (key, value) in delta {
            if case let .object(update) = value, case let .object(previous)? = result[key] {
                result[key] = .object(merge(previous, update))
            } else {
                // Arrays, nulls, and changed scalar types replace as a whole.
                result[key] = value
            }
        }
        return result
    }

    /// Keep only drying reason evidence across sparse reports. The status and
    /// inventory arrays still replace wholesale, including the raw H2C evidence.
    private static func updateDryingInterlocks(_ previous: [Int: AMSDryingInterlock],
        report: [String: PrinterJSON], merged: [String: PrinterJSON], isFull: Bool) -> [Int: AMSDryingInterlock] {
        guard remoteDryingReported(merged) else { return [:] }
        let domain = report["ams"]?.object
        var result = previous.filter { id, interlock in
            presence(domain?["ams_exist_bits"], bit: amsPresenceBit(id: String(id), typeCode: interlock.type)) != false
        }
        guard let entries = domain?["ams"]?.array else { return isFull ? [:] : result }
        let identified = entries.compactMap(\.object).compactMap { fields -> (id: Int, fields: [String: PrinterJSON])? in
            guard let id = fields["id"]?.nonnegativeInteger else { return nil }
            return (id, fields)
        }
        let byID = Dictionary(grouping: identified, by: { $0.id })
        if isFull || entries.isEmpty { result = result.filter { byID[$0.key] != nil } }
        for (id, matches) in byID {
            guard matches.count == 1, let fields = matches.first?.fields else {
                result[id] = AMSDryingInterlock(type: nil, reasons: [Int.min])
                continue
            }
            let reportedType = fields["info"]?.text.flatMap { hexBits($0, 0, 4) }.map(Int.init)
            // An explicitly malformed type cannot confirm a clear. An omitted
            // type can update the last confirmed unit without filling its row.
            guard let type = reportedType ?? (fields["info"] == nil ? result[id]?.type : nil) else { continue }
            guard [3, 4].contains(type), let bit = amsPresenceBit(id: String(id), typeCode: type),
                  presence(domain?["ams_exist_bits"], bit: bit) != false else {
                result[id] = nil
                continue
            }
            let prior = result[id].flatMap { $0.type == type ? $0.reasons : nil }
            result[id] = AMSDryingInterlock(type: type, reasons: dryingReasons(fields["dry_sf_reason"], retaining: prior))
        }
        return result
    }

    private static func remoteDryingReported(_ report: [String: PrinterJSON]) -> Bool {
        report["fun2"]?.text.flatMap { hexBits($0, 5, 1) } == 1
    }

    /// Only an explicitly valid list may update a known block. Keep valid
    /// new blockers from a malformed list and mark the unreadable remainder.
    private static func dryingReasons(_ field: PrinterJSON?, retaining prior: [Int]? = nil) -> [Int]? {
        guard let field else { return prior }
        let values = field.array ?? []
        let codes = values.compactMap(\.integer)
        if field.array != nil, codes.count == values.count { return codes }
        var seen = Set<Int>()
        return ((prior ?? []) + codes + [Int.min]).filter { seen.insert($0).inserted }
    }

    // These parsers preserve field presence before display parsing drops null,
    // malformed entries or missing subfields. A reported partial domain replaces
    // its old mapping evidence as a whole; arrays/flags are never borrowed.
    private static func h2cReport(_ report: [String: PrinterJSON], kind: Int) -> StudioH2CReportPatch {
        let ams: StudioH2CDomainPatch<StudioH2CAMSDomain>
        if let value = report["ams"] {
            if let object = value.object {
                ams = .reported(.known(.init(
                    units: h2cArray(object["ams"], field: "AMS inventory") { entry in
                        .init(id: h2cInteger(entry["id"]),
                              typeCode: h2cHexField(entry["info"], offset: 0, count: 4),
                              bindingCode: h2cHexField(entry["info"], offset: 8, count: 4),
                              trays: h2cArray(entry["tray"], field: "AMS trays") { tray in
                                  .init(id: h2cInteger(tray["id"]),
                                        filamentID: h2cText(tray["tray_info_idx"]), color: h2cText(tray["tray_color"]),
                                        presetID: h2cText(tray["setting_id"]), material: h2cText(tray["tray_type"]))
                              })
                    }, unitPresence: h2cHexText(object["ams_exist_bits"]),
                    trayPresence: h2cHexText(object["tray_exist_bits"]))))
            } else { ams = .reported(.unknown("malformed AMS domain")) }
        } else { ams = .unreported }

        let nozzles: StudioH2CDomainPatch<StudioH2CNozzleDomain>
        let extruders: StudioH2CDomainPatch<StudioH2CExtruderDomain>
        if let value = report["device"] {
            if let device = value.object {
                if let value = device["nozzle"] {
                    if let object = value.object {
                        nozzles = .reported(.known(.init(
                            inventory: h2cArray(object["info"], field: "nozzle inventory") { entry in
                                .init(id: h2cInteger(entry["id"]), diameter: h2cNumber(entry["diameter"]),
                                      type: h2cText(entry["type"]), status: h2cInteger(entry["stat"]),
                                      wear: h2cNumber(entry["wear"]), filamentID: h2cText(entry["fila_id"]),
                                      color: h2cText(entry["color_m"]))
                            }, state: h2cInteger(object["state"]), sourceID: h2cInteger(object["src_id"]),
                            targetID: h2cInteger(object["tar_id"]))))
                    } else { nozzles = .reported(.unknown("malformed nozzle domain")) }
                } else { nozzles = .unreported }
                if let value = device["extruder"] {
                    if let object = value.object {
                        let entries = h2cArray(object["info"], field: "extruder identities") { entry in h2cInteger(entry["id"]) }
                        let ids: StudioH2CEvidence<[Int]>
                        switch entries {
                        case .missing: ids = .missing
                        case .unknown(let reason): ids = .unknown(reason)
                        case .known(let values):
                            var known: [Int] = []
                            var unavailable: StudioH2CEvidence<[Int]>?
                            for value in values {
                                switch value {
                                case .known(let id): known.append(id)
                                case .missing: unavailable = .missing
                                case .unknown(let reason): unavailable = .unknown(reason)
                                }
                                if unavailable != nil { break }
                            }
                            ids = unavailable ?? .known(known)
                        }
                        extruders = .reported(.known(.init(count: h2cBits(object["state"], offset: 0, count: 4), ids: ids)))
                    } else { extruders = .reported(.unknown("malformed extruder domain")) }
                } else { extruders = .unreported }
            } else {
                nozzles = .reported(.unknown("malformed device domain"))
                extruders = .reported(.unknown("malformed device domain"))
            }
        } else { nozzles = .unreported; extruders = .unreported }
        let rack: StudioH2CDomainPatch<Bool>
        if let value = report["fun"] {
            let field = h2cHexField(value, offset: 60, count: 1)
            switch field {
            case .known(let bit): rack = .reported(.known(bit == 1))
            case .missing: rack = .reported(.missing)
            case .unknown(let reason): rack = .reported(.unknown(reason))
            }
        } else { rack = .unreported }
        return .init(kind: kind == 0 ? .full : .delta,
                     usableFull: kind == 0 && snapshot(report, versions: [:]).hasUsableStatus,
                     ams: ams, nozzles: nozzles, extruders: extruders, rackSupported: rack)
    }

    private static func h2cFirmware(_ root: [String: PrinterJSON]) -> StudioH2CDomainPatch<String> {
        guard let info = root["info"]?.object, info["command"]?.text == "get_version",
              info["result"]?.text != "fail" else { return .unreported }
        guard let modules = info["module"] else { return .reported(.missing) }
        guard let entries = modules.array, entries.allSatisfy({ $0.object != nil }) else {
            return .reported(.unknown("malformed version modules"))
        }
        let ota = entries.compactMap(\.object).filter { $0["name"]?.text == "ota" }
        guard ota.count <= 1 else { return .reported(.unknown("duplicate OTA module")) }
        guard let module = ota.first else { return .reported(.missing) }
        return .reported(h2cText(module["sw_ver"]))
    }

    private static func h2cArray<T: Equatable & Sendable>(_ value: PrinterJSON?, field: String,
                                    transform: ([String: PrinterJSON]) -> T) -> StudioH2CEvidence<[T]> {
        guard let value else { return .missing }
        guard let entries = value.array, entries.allSatisfy({ $0.object != nil }) else {
            return .unknown("malformed \(field)")
        }
        return .known(entries.compactMap(\.object).map(transform))
    }

    private static func h2cText(_ value: PrinterJSON?) -> StudioH2CEvidence<String> {
        guard let value else { return .missing }
        guard let text = value.text else { return .unknown("malformed text") }
        return .known(text) // A reported empty residual is distinct from absence.
    }

    private static func h2cInteger(_ value: PrinterJSON?) -> StudioH2CEvidence<Int> {
        guard let value else { return .missing }
        guard let text = value.integerTokenText, let integer = Int(text), integer >= 0 else {
            return .unknown("malformed integer")
        }
        return .known(integer)
    }

    private static func h2cNumber(_ value: PrinterJSON?) -> StudioH2CEvidence<Double> {
        guard let value else { return .missing }
        guard let number = value.number else { return .unknown("malformed finite number") }
        return .known(number) // Range/quality policy belongs to existing preflight.
    }

    private static func h2cHexText(_ value: PrinterJSON?) -> StudioH2CEvidence<String> {
        guard let value else { return .missing }
        guard let text = value.text, hexBits(text, 0, 1) != nil else { return .unknown("malformed hex flags") }
        return .known(text)
    }

    private static func h2cHexField(_ value: PrinterJSON?, offset: Int, count: Int) -> StudioH2CEvidence<Int> {
        guard let value else { return .missing }
        guard let text = value.text, let bits = hexBits(text, offset, count) else { return .unknown("malformed packed hex field") }
        return .known(Int(bits))
    }

    private static func h2cBits(_ value: PrinterJSON?, offset: Int, count: Int) -> StudioH2CEvidence<Int> {
        guard let value else { return .missing }
        guard value.integerTokenText.flatMap(UInt64.init) != nil, let bits = value.bits(offset, count) else {
            return .unknown("malformed packed integer field")
        }
        return .known(Int(bits))
    }

    /// One printer message parsed once, within the size and nesting bounds:
    /// Foundation's object (a command reply hands it to its waiter) and the
    /// Sendable tree that the reducer, sync inventory and skip objects share.
    static func parse(_ data: Data) throws -> (object: [String: Any], tree: [String: PrinterJSON]) {
        guard data.count <= maximumMessageBytes else { throw StudioPrinterTelemetryError.messageTooLarge }
        // Bound nesting before Foundation allocates the JSON tree. Delimiters
        // in escaped JSON strings do not count toward structural depth.
        var depth = 0
        var quoted = false
        var escaped = false
        for byte in data {
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
            } else if byte == 34 {
                quoted = true
            } else if byte == 123 || byte == 91 {
                depth += 1
                guard depth <= maximumNestingDepth else { throw StudioPrinterTelemetryError.tooDeep }
            } else if byte == 125 || byte == 93 {
                depth -= 1
            }
        }
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }
        catch { throw StudioPrinterTelemetryError.malformedJSON }
        guard let dictionary = object as? [String: Any] else { throw StudioPrinterTelemetryError.invalidEnvelope }
        return (dictionary, dictionary.mapValues(PrinterJSON.init))
    }

    private static func jobReport(_ report: [String: PrinterJSON], kind: Int) -> StudioPrinterJobReport? {
        let present = Set(StudioPrinterJobReport.Field.allCases.filter { report[$0.rawValue] != nil })
        guard !present.isEmpty else { return nil }
        var values: [StudioPrinterJobReport.Field: String] = [:]
        for field in present {
            guard let value = report[field.rawValue] else { continue }
            if field == .jobID {
                // Never pass through Double: large JSON integers must retain
                // their exact signed64-bit identity. Sentinels stay data only.
                if let text = value.integerTokenText, text.utf8.count <= 20, let number = Int64(text) {
                    values[field] = String(number)
                }
            } else {
                let limit = field == .gcodeFile ? 1_024 : field == .state ? 64 : 256
                if let text = value.nonemptyText, text.utf8.count <= limit,
                   !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                    // Opaque reported label only. Never open or fetch this
                    // string as a file path or URL; do not infer plate identity.
                    values[field] = text
                }
            }
        }
        return .init(messageKind: kind == 0 ? .full : .delta, presentFields: present, values: values,
                     localSubtaskID: report["result"] == nil ? StudioPrinterJobReport.localID(report["subtask_id"]) : nil)
    }

    private static func snapshot(_ report: [String: PrinterJSON], versions: [String: StudioPrinterFirmwareModule],
                                 dryingInterlocks: [Int: AMSDryingInterlock]? = nil) -> StudioPrinterSnapshot {
        var result = StudioPrinterSnapshot()
        result.printerModel = report["printer_type"]?.text
        result.printerName = report["dev_name"]?.text
        result.firmwareModuleMetadata = versions
        result.firmwareModules = versions.compactMapValues(\.firmware)
        result.firmware = versions["ota"]?.firmware
        result.productName = versions["ota"]?.productName
        // Keep the pinned fallback restricted to the models it applies to.
        if result.firmware == nil {
            if ["BL-P001", "BL-P002", "C13"].contains(result.printerModel ?? "") { result.firmware = versions["rv1126"]?.firmware }
            if ["C11", "C12"].contains(result.printerModel ?? "") { result.firmware = versions["esp32"]?.firmware }
        }
        result.jobName = report["subtask_name"]?.text
        result.state = report["gcode_state"]?.text
        // DeviceManager.cpp parses stg, stg_cur and mc_print_stage as ints.
        result.stage = report["stg_cur"]?.integer.flatMap { $0 >= 0 && $0 != 255 ? $0 : nil }
        result.stageList = report["stg"]?.array?.compactMap(\.integer) ?? []
        result.printStage = report["mc_print_stage"]?.integer
        result.gcodeFile = report["gcode_file"]?.text
        result.printError = report["print_error"]?.integer
        result.mcPrintErrorCode = report["mc_print_error_code"]?.integer
        result.hms = (report["hms"]?.array ?? []).compactMap { value in
            guard let entry = value.object, let attr = entry["attr"]?.integer, let code = entry["code"]?.integer else { return nil }
            return StudioPrinterHMS(attr: UInt32(truncatingIfNeeded: attr), code: UInt32(truncatingIfNeeded: code))
        }
        result.progress = report["mc_percent"]?.number(in: 0...100)
        result.remainingMinutes = report["mc_remaining_time"]?.nonnegative
        result.currentLayer = report["layer_num"]?.nonnegativeInteger
        result.totalLayers = report["total_layer_num"]?.nonnegativeInteger
        result.bedTemperature = report["bed_temper"]?.number
        result.bedTargetTemperature = report["bed_target_temper"]?.number
        result.chamberTemperature = report["chamber_temper"]?.number
        result.chamberTargetTemperature = report["ctt"]?.number
        for key in ["cfg", "fun", "fun2", "aux", "stat", "home_flag", "flag3"] {
            result.reportedFlags[key] = report[key]?.scalarText
        }

        let device = report["device"]?.object ?? [:]
        if let trackSwitch = device["fila_switch"]?.object {
            result.filamentTrackSwitch = StudioPrinterFilamentSwitch(trackSwitch)
        }
        result.remainingDetectionEnabled = report["ams"]?.object?["calibrate_remain_flag"]?.bool
        // DeviceManager.cpp parses home_flag, then the ams flags, then cfg; the last one present wins.
        let amsFlags = report["ams"]?.object ?? [:]
        if let home = report["home_flag"]?.bits(0, 64) {
            result.remainingDetectionEnabled = result.remainingDetectionEnabled ?? ((home >> 7) & 1 == 1)
            result.autoRefillEnabled = (home >> 10) & 1 == 1
        }
        result.insertReadEnabled = amsFlags["insert_flag"]?.bool
        result.powerOnReadEnabled = amsFlags["power_on_flag"]?.bool
        if let cfg = report["cfg"]?.text {
            if let bit = hexBits(cfg, 0, 1) { result.insertReadEnabled = bit == 1 }
            if let bit = hexBits(cfg, 1, 1) { result.powerOnReadEnabled = bit == 1 }
            if let bit = hexBits(cfg, 17, 1) { result.remainingDetectionEnabled = bit == 1 }
            if let bit = hexBits(cfg, 18, 1) { result.autoRefillEnabled = bit == 1 }
        }
        result.amsStatus = report["ams_status"]?.integer
        result.filamentChangeSteps = amsFlags["cfs"]?.array.map { $0.compactMap(\.integer) }
        result.extruderState = device["extruder"]?.object?["state"]?.unsigned
        result.caliVersion = report["cali_version"]?.integer
        result.jobAttribute = report["job_attr"]?.integer
        result.reportTree = report
        result.physicalExtruderCount = device["extruder"]?.object?["state"]?.bits(0, 4).map { Int($0) }
        // The model config is authoritative for naming. The exact OTA display
        // label may supply a display-only fallback, but cannot assign a model,
        // grant a capability, or establish dual topology on its own.
        if ["O1C", "O1C2", "O1C2-V2", "O1D", "O1D-V2", "O1E", "O1E-V2"].contains(result.printerModel ?? "") {
            result.sideNamingSource = "printer_type"
        } else if result.printerModel == nil, result.productName == "Bambu Lab H2C", result.physicalExtruderCount == 2 {
            result.sideNamingSource = "ota.product_name + extruder.state"
        }
        result.connectionType = device["connection_type"]?.text
        result.deviceMode = device["type"]?.scalarText
        if let packed = device["bed_temp"] {
            result.bedTemperature = packed.bits(0, 16).map { Double($0) }
            result.bedTargetTemperature = packed.bits(16, 16).map { Double($0) }
        }
        if let packed = device["ctc"]?.object?["info"]?.object?["temp"] {
            result.chamberTemperature = packed.bits(0, 16).map { Double($0) }
            result.chamberTargetTemperature = packed.bits(16, 16).map { Double($0) }
        }

        if let entries = device["extruder"]?.object?["info"]?.array {
            result.extrudersReported = true
            result.extruders = entries.compactMap { value in
                guard let entry = value.object else { return nil }
                let id = entry["id"]?.nonnegativeInteger
                let side = physicalSide(id, namingSource: result.sideNamingSource)
                var slot: StudioPrinterSlotReference?
                if let raw = entry["snow"]?.unsigned, raw <= UInt16.max, raw != UInt16.max {
                    slot = StudioPrinterSlotReference(amsID: String((raw >> 8) & 255), trayID: String(raw & 255))
                }
                var target: StudioPrinterSlotReference?
                if let raw = entry["star"]?.unsigned, raw <= UInt16.max, raw != UInt16.max {
                    target = StudioPrinterSlotReference(amsID: String((raw >> 8) & 255), trayID: String(raw & 255))
                }
                let step = entry["stat"]?.bits(0, 8).map { Int($0) }
                return StudioPrinterExtruder(id: id, side: side,
                    temperature: entry["temp"]?.bits(0, 16).map { Double($0) },
                    targetTemperature: entry["temp"]?.bits(16, 16).map { Double($0) },
                    currentNozzleID: entry["hnow"]?.nonnegativeInteger, currentAMS: slot,
                    rawInfo: entry["info"]?.scalarText, rawState: entry["stat"]?.scalarText,
                    sideSource: side == nil ? nil : result.sideNamingSource,
                    targetAMS: target, step: step.flatMap { $0 < 15 ? $0 : nil },
                    backupGroups: entry["filam_bak"]?.array?.compactMap(\.unsigned) ?? [])
            }
        } else if !device.keys.contains("extruder"),
                  report["nozzle_temper"]?.number != nil || report["nozzle_target_temper"]?.number != nil {
            // Legacy single-nozzle fields have no reported physical extruder ID.
            result.extrudersReported = true
            result.extruders = [StudioPrinterExtruder(id: nil, side: nil,
                temperature: report["nozzle_temper"]?.number, targetTemperature: report["nozzle_target_temper"]?.number,
                currentNozzleID: nil, currentAMS: nil, rawInfo: nil, rawState: nil)]
        }

        if let entries = report["ams"]?.object?["ams"]?.array {
            result.amsReported = true
            let amsReport = report["ams"]?.object ?? [:]
            let remoteDrying = remoteDryingReported(report)
            result.ams = entries.compactMap { value in
                guard let entry = value.object else { return nil }
                let id = entry["id"]?.scalarText
                let raw = entry["info"]?.text
                // DevFilaSystem::ParseAmsInfo supplies legacy defaults only
                // when info is absent. Explicit null, malformed and future
                // codes never fall back to a guessed unit type.
                let explicitType = raw.flatMap { hexBits($0, 0, 4) }.map { Int($0) }
                let legacyType = entry.keys.contains("info") ? nil : legacyAMSType(report)
                let typeCode = explicitType ?? legacyType
                let binding = raw.flatMap { hexBits($0, 8, 4) }.map { Int($0) }
                let trays = entry["tray"]?.array
                let present = presence(amsReport["ams_exist_bits"], bit: amsPresenceBit(id: id, typeCode: typeCode))
                let reasons: [Int]?
                if let dryingInterlocks, let id = id.flatMap(Int.init), let explicitType,
                   [3, 4].contains(explicitType), amsPresenceBit(id: String(id), typeCode: explicitType) != nil {
                    // A retained array can still contain the old row after an
                    // explicit removal. Only current interlock evidence applies.
                    let interlock = dryingInterlocks[id]
                    reasons = interlock?.type == nil || interlock?.type == explicitType ? interlock?.reasons : nil
                } else {
                    reasons = dryingReasons(entry["dry_sf_reason"])
                }
                let modulePrefix: String?
                switch typeCode {
                case 1: modulePrefix = "ams"
                case 3: modulePrefix = "n3f"
                case 4: modulePrefix = "n3s"
                default: modulePrefix = nil
                }
                let module = modulePrefix.flatMap { prefix in id.flatMap { versions["\(prefix)/\($0)"] } }
                return StudioPrinterAMS(id: id, typeCode: typeCode,
                    boundExtruderID: binding == 14 ? nil : binding, rawInfo: raw,
                    temperature: entry["temp"]?.number, humidityPercent: entry["humidity_raw"]?.number(in: 0...100),
                    humidityLevel: entry["humidity"]?.nonnegativeInteger,
                    remainingDryMinutes: entry["dry_time"]?.nonnegative,
                    dryingState: remoteDrying
                        ? raw.flatMap { hexBits($0, 4, 4) }.map { Int($0) } : nil,
                    trays: (trays ?? []).compactMap { value in
                        let trayID = value.object?["id"]?.scalarText
                        let trayPresent = presence(amsReport["tray_exist_bits"],
                            bit: trayPresenceBit(amsID: id, trayID: trayID, typeCode: typeCode))
                        let reading = presence(amsReport["tray_reading_bits"],
                            bit: trayPresenceBit(amsID: id, trayID: trayID, typeCode: typeCode))
                        var parsed = tray(value, amsID: id, isExternal: false,
                            isPresent: present == false ? false : trayPresent,
                            remainingDetectionEnabled: result.remainingDetectionEnabled)
                        parsed?.isReading = reading
                        return parsed
                    }, traysReported: trays != nil,
                    isPresent: present, firmware: module?.firmware, productName: module?.productName,
                    remainingEstimateVersion: raw.flatMap { hexBits($0, 30, 2) }.map { Int($0) },
                    dryingSubstate: remoteDrying ? raw.flatMap { hexBits($0, 22, 2) }.map { Int($0) } : nil,
                    typeSource: explicitType != nil ? "info" : (legacyType != nil ? "legacy printer config" : nil),
                    dryFilament: remoteDrying ? entry["dry_setting"]?.object?["dry_filament"]?.nonemptyText : nil,
                    dryTemperature: remoteDrying ? entry["dry_setting"]?.object?["dry_temperature"]?.integer.flatMap { $0 >= 0 ? $0 : nil } : nil,
                    dryHours: remoteDrying ? entry["dry_setting"]?.object?["dry_duration"]?.integer.flatMap { $0 >= 0 ? $0 : nil } : nil,
                    cannotDryReasons: remoteDrying ? reasons : nil)
            }
        }
        if let entries = device["nozzle"]?.object?["info"]?.array {
            result.nozzlesReported = true
            result.nozzles = entries.compactMap { value in
                guard let entry = value.object else { return nil }
                let id = entry["id"]?.nonnegativeInteger
                // The supported holder/position encoding occupies one byte.
                // Preserve an extended ID but do not alias its low nibbles onto
                // a known physical extruder or rack slot.
                let packedID = id.flatMap { $0 <= 0xff ? $0 : nil }
                let holder = packedID.map { $0 >> 4 }
                let location = holder == 1 ? "rack" : (holder == 0 ? "extruder" : nil)
                return StudioPrinterNozzle(id: id, position: packedID.map { $0 & 15 }, location: location,
                    diameter: entry["diameter"]?.positive, type: entry["type"]?.text,
                    status: entry["stat"]?.integer, filamentID: entry["fila_id"]?.scalarText,
                    color: entry["color_m"]?.text, wear: entry["wear"]?.nonnegative)
            }
        } else if !device.keys.contains("nozzle"),
                  report["nozzle_diameter"]?.number != nil || report["nozzle_type"]?.text != nil {
            result.nozzlesReported = true
            result.nozzles = [StudioPrinterNozzle(id: nil, position: nil, location: nil,
                diameter: report["nozzle_diameter"]?.positive, type: report["nozzle_type"]?.text,
                status: nil, filamentID: nil, color: nil, wear: nil)]
        }
        result.nozzleRackState = device["holder"]?.object?["stat"]?.integer
        result.nozzleRackPosition = device["holder"]?.object?["pos"]?.integer

        if let entries = report["vir_slot"]?.array {
            result.externalSpoolsReported = true
            result.externalSpools = entries.compactMap {
                tray($0, amsID: nil, isExternal: true, namingSource: result.sideNamingSource)
            }
        } else if let entry = report["vt_tray"], entry.object != nil {
            result.externalSpoolsReported = true
            result.externalSpools = [tray(entry, amsID: nil, isExternal: true,
                namingSource: result.sideNamingSource)].compactMap { $0 }
        }
        return result
    }

    private static func tray(_ value: PrinterJSON, amsID: String?, isExternal: Bool,
                             isPresent: Bool? = nil, remainingDetectionEnabled: Bool? = nil,
                             namingSource: String? = nil) -> StudioPrinterTray? {
        guard let entry = value.object else { return nil }
        let rawPercent = entry["remain"]?.number
        let rawGrams = entry["remain_g"]?.number
        let isBrand = entry["tag_uid"]?.text.map { !$0.isEmpty && $0.contains { $0 != "0" } }
        let infoReady = entry["tray_info_idx"]?.text != nil && entry["tray_type"]?.nonemptyText != nil && entry["tray_color"]?.nonemptyText != nil
        let externalID: Int?
        if isExternal, let id = entry["id"]?.nonnegativeInteger, id <= UInt16.max {
            // DeviceManager::parse_vt_tray accepts both direct and packed IDs.
            // Preserve the actual wire ID; normalize only a recognized external
            // spool identity for physical naming, never a material/rack ID.
            let normalized = id > 255 ? (id >> 8) + (id & 255) : id
            externalID = normalized == 255 ? 0 : (normalized == 254 ? 1 : nil)
        } else { externalID = nil }
        return StudioPrinterTray(id: entry["id"]?.scalarText, amsID: amsID,
            material: entry["tray_type"]?.text, color: entry["tray_color"]?.text,
            filamentID: entry["tray_info_idx"]?.text, presetID: entry["setting_id"]?.text,
            // External profiles report placeholders such as remain=0. Pinned
            // ViewModelDisplayBuilder explicitly excludes them from percentage
            // display. Never turn a stored profile or a zero weight into an
            // assertion that a physical spool is empty.
            // ViewModelDisplayBuilder.cpp requires brand RFID, ready metadata
            // and enabled detection. Missing detector state is unknown, not on.
            remainingPercent: !isExternal && isPresent == true && remainingDetectionEnabled == true && isBrand == true && infoReady
                ? entry["remain"]?.number(in: 0...100) : nil,
            remainingGrams: isPresent != false ? entry["remain_g"]?.positive : nil,
            isPresent: isPresent, rawRemainingPercent: rawPercent, rawRemainingGrams: rawGrams, isBrandFilament: isBrand,
            externalPhysicalExtruderID: externalID, side: physicalSide(externalID, namingSource: namingSource),
            colors: (entry["cols"]?.array?.compactMap(\.nonemptyText)).flatMap { $0.isEmpty ? nil : $0 }
                ?? entry["tray_color"]?.nonemptyText.map { [$0] } ?? [],
            colorType: entry["ctype"]?.integer,
            nozzleTempMin: entry["nozzle_temp_min"]?.integer, nozzleTempMax: entry["nozzle_temp_max"]?.integer,
            subBrand: entry["tray_sub_brands"]?.nonemptyText,
            caliIndex: entry["cali_idx"]?.integer, kValue: entry["k"]?.number,
            weight: entry["tray_weight"]?.positive,
            tagDigest: isExternal ? nil : StudioSpoolMatching.tagDigest(tagUID: entry["tag_uid"]?.text, trayUUID: entry["tray_uuid"]?.text),
            remainFetchStatus: entry["state"]?.integer.map { ($0 >> 5) & 7 })
    }

    private static func physicalSide(_ id: Int?, namingSource: String?) -> String? {
        guard namingSource != nil else { return nil }
        return id == 0 ? "right" : (id == 1 ? "left" : nil)
    }

    private static func legacyAMSType(_ report: [String: PrinterJSON]) -> Int? {
        // Pinned resources/printers/*.json use_ams_type and
        // DevFilaSystem.cpp:636,662-665. Keep this limited to the established
        // legacy families; display product labels cannot establish capability.
        switch report["printer_type"]?.text {
        case "BL-P001", "BL-P002", "C11", "C12", "C13": return 1
        case "N1", "N2S":
            // is_enable_ams_np defaults false upstream; when flag3 is present,
            // its bit 9 selects the new AMS protocol. Malformed is unknown.
            guard let flag = report["flag3"] else { return 2 }
            guard let newProtocol = flag.bits(9, 1) else { return nil }
            return newProtocol == 0 ? 2 : 1
        default: return nil
        }
    }

    /// DevFilaSystem.cpp ParseAmsInfo/GetTrayId. Reject IDs outside the known
    /// flag domains rather than aliasing a future ID onto an existing unit.
    private static func amsPresenceBit(id: String?, typeCode: Int?) -> Int? {
        guard let id = id.flatMap(Int.init) else { return nil }
        switch typeCode {
        case 1, 2, 3: return (0..<4).contains(id) ? id : nil
        case 4: return (128..<136).contains(id) ? 4 + id - 128 : nil
        case 5: return (16..<32).contains(id) ? 12 : nil
        default: return nil
        }
    }

    private static func trayPresenceBit(amsID: String?, trayID: String?, typeCode: Int?) -> Int? {
        guard let ams = amsID.flatMap(Int.init), let tray = trayID.flatMap(Int.init) else { return nil }
        switch typeCode {
        case 1, 2, 3:
            return (0..<4).contains(ams) && (0..<4).contains(tray) ? ams * 4 + tray : nil
        case 4:
            return (128..<136).contains(ams) && tray == 0 ? 16 + ams - 128 : nil
        case 5:
            return (16..<32).contains(ams) && (0..<4).contains(tray) ? 24 + tray : nil
        default: return nil
        }
    }

    private static func presence(_ flags: PrinterJSON?, bit: Int?) -> Bool? {
        guard let raw = flags?.text, let bit, let value = hexBits(raw, bit, 1) else { return nil }
        return value == 1
    }

    /// Hex flags can grow beyond 64 bits (fun2); inspect nibbles directly and
    /// never round a numeric identifier/flag through Double.
    private static func hexBits(_ raw: String, _ offset: Int, _ count: Int) -> UInt64? {
        let digits = Array(raw.utf8)
        guard !digits.isEmpty, offset >= 0, count > 0, count <= 64 else { return nil }
        let nibbles: [UInt8] = digits.compactMap { byte in
            switch byte {
            case 48...57: return byte - 48
            case 65...70: return byte - 55
            case 97...102: return byte - 87
            default: return nil
            }
        }
        guard nibbles.count == digits.count else { return nil }
        var value: UInt64 = 0
        for bit in 0..<count {
            let source = offset + bit
            let nibble = source / 4
            if nibble < nibbles.count, nibbles[nibbles.count - 1 - nibble] & (1 << (source % 4)) != 0 {
                value |= 1 << bit
            }
        }
        return value
    }
}

/// An immutable, Sendable JSON tree. Foundation numbers retain their decimal
/// representation, including unsigned 64-bit values, instead of Double casts.
/// A stored value that never makes its container unequal (see reportTree).
@propertyWrapper struct StudioEqualityIgnored<Value: Sendable>: Equatable, Sendable {
    var wrappedValue: Value
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

/// Feature code reads report fields it owns through StudioPrinterSnapshot.reportTree.
indirect enum PrinterJSON: Sendable, Equatable {
    case object([String: PrinterJSON]), array([PrinterJSON]), string(String), number(String, integerToken: Bool), boolean(Bool), null

    init(_ value: Any) {
        if let object = value as? [String: Any] { self = .object(object.mapValues(Self.init)) }
        else if let array = value as? [Any] { self = .array(array.map(Self.init)) }
        else if let string = value as? String { self = .string(string) }
        else if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { self = .boolean(number.boolValue) }
            else { self = .number(number.stringValue, integerToken: !["f", "d"].contains(String(cString: number.objCType))) }
        } else { self = .null }
    }

    var object: [String: PrinterJSON]? { if case let .object(value) = self { return value }; return nil }
    var array: [PrinterJSON]? { if case let .array(value) = self { return value }; return nil }
    var text: String? { if case let .string(value) = self { return value }; return nil }
    var nonemptyText: String? { guard let value = text, !value.isEmpty else { return nil }; return value }
    var bool: Bool? { if case let .boolean(value) = self { return value }; return nil }
    var scalarText: String? {
        switch self { case let .string(value), let .number(value, _): return value; default: return nil }
    }
    var integerTokenText: String? {
        switch self {
        case let .string(value), let .number(value, true): return value
        default: return nil
        }
    }
    var number: Double? {
        guard let text = scalarText, let number = Double(text), number.isFinite else { return nil }
        return number
    }
    func number(in range: ClosedRange<Double>) -> Double? {
        guard let value = number, range.contains(value) else { return nil }; return value
    }
    var integer: Int? { scalarText.flatMap(Int.init) }
    var unsigned: UInt64? { scalarText.flatMap(UInt64.init) }
    var nonnegative: Double? { guard let value = number, value >= 0 else { return nil }; return value }
    var positive: Double? { guard let value = number, value > 0 else { return nil }; return value }
    var nonnegativeInteger: Int? { guard let value = integer, value >= 0 else { return nil }; return value }
    func bits(_ offset: Int, _ count: Int) -> UInt64? {
        guard let value = unsigned else { return nil }
        return (value >> offset) & (count == 64 ? UInt64.max : (UInt64(1) << count) - 1)
    }
}
