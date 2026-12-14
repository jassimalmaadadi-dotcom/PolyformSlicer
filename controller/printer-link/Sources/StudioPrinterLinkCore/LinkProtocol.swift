import Foundation

// NDJSON protocol with the controller (spec section 2). One JSON object per
// line on stdin ("cmd") and stdout ("event"). Unknown or malformed input never
// publishes anything; it is ignored, or ends the named job as not sent.

enum LinkStage: String { case preflight, upload, command }
enum PrintOutcome: String { case sent, refused, unknown }
enum WatchState: String { case preparing, printing, completed, attention, unconfirmed }

struct StartCommand {
    let jobID: String
    let artifactPath: String
    let artifactSHA256: String
    let artifactByteCount: Int
    let plateIndex: Int
    let request: StudioProjectFileRequest
    let rackReview: RackPrintReview?
    let a1VersionModel: String?
    var feedReview: StudioFeedReview? = nil
}

enum LinkCommand {
    case start(StartCommand)
    case storage(StorageCommand)
    case storageRejected(operationID: String)
    /// A start whose job ID is valid but whose body is not: the job ends
    /// not sent, so the controller's `uploading` record cannot linger.
    case startRejected(jobID: String, code: String)
    case send(jobID: String, token: String)
    case nozzleMapping(requestID: String, body: [String: Any])
    case requestRejected(requestID: String, code: String)
    case shutdown
    case invalid

    static let maximumLineBytes = 64 * 1024
    static let maximumArtifactBytes = 1024 * 1024 * 1024
    static let startKeys: Set<String> = ["cmd", "job_id", "artifact_path", "artifact_sha256", "artifact_byte_count",
                                          "plate_index", "project"]
    static let projectKeys: Set<String> = ["task_name", "options", "mapping"]
    static let optionKeys: Set<String> = ["bed_leveling", "flow_calibration", "nozzle_offset_calibration", "timelapse", "use_ams"]
    static let mappingKeys: Set<String> = ["ams_mapping", "ams_mapping2"]
    /// get_auto_nozzle_mapping body fields, the same allow-list as the bridge.
    static let nozzleQueryKeys: Set<String> = ["version", "group_info", "calibration", "extrude_cali_manual_mode",
                                               "filament_seq", "ams_mapping", "fila_info", "nozzle_info"]

    static func parse(_ line: Data) -> LinkCommand {
        guard !line.isEmpty, line.count <= maximumLineBytes,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let name = object["cmd"] as? String else { return .invalid }
        switch name {
        case "storage":
            guard let id = object["operation_id"] as? String, LinkJSON.isUUID(id) else { return .invalid }
            guard let command = StorageCommand.parse(object) else { return .storageRejected(operationID: id) }
            return .storage(command)
        case "start":
            guard let jobID = object["job_id"] as? String, LinkJSON.isUUID(jobID) else { return .invalid }
            guard let command = start(object, jobID: jobID) else { return .startRejected(jobID: jobID, code: "invalid_request") }
            return .start(command)
        case "send":
            guard Set(object.keys) == ["cmd", "job_id", "token"],
                  let jobID = object["job_id"] as? String, LinkJSON.isUUID(jobID),
                  let token = object["token"] as? String, LinkJSON.isHex(token, count: 64) else { return .invalid }
            return .send(jobID: jobID, token: token)
        case "nozzle_mapping":
            guard let requestID = object["request_id"] as? String, LinkJSON.isUUID(requestID) else { return .invalid }
            guard Set(object.keys) == ["cmd", "request_id", "body"], let body = object["body"] as? [String: Any],
                  !body.isEmpty, Set(body.keys).isSubset(of: nozzleQueryKeys),
                  JSONSerialization.isValidJSONObject(body),
                  let encoded = try? JSONSerialization.data(withJSONObject: body), encoded.count <= 32 * 1024 else {
                return .requestRejected(requestID: requestID, code: "invalid_mapping_query")
            }
            return .nozzleMapping(requestID: requestID, body: body)
        case "control", "send_control":
            // Phase 2 hook: printer controls are not built into this helper,
            // and the shared codec's allow-list would refuse them anyway.
            guard let requestID = object["request_id"] as? String, LinkJSON.isUUID(requestID) else { return .invalid }
            return .requestRejected(requestID: requestID, code: "control_unsupported")
        case "shutdown":
            return object.count == 1 ? .shutdown : .invalid
        default:
            return .invalid
        }
    }

    private static func start(_ object: [String: Any], jobID: String) -> StartCommand? {
        guard Set(object.keys) == startKeys,
              let path = object["artifact_path"] as? String, !path.isEmpty, path.utf8.count <= 4096,
              let sha = object["artifact_sha256"] as? String, LinkJSON.isHex(sha, count: 64),
              let count = LinkJSON.int(object["artifact_byte_count"]), (1...maximumArtifactBytes).contains(count),
              let plate = LinkJSON.int(object["plate_index"]), (1...64).contains(plate),
              let project = object["project"] as? [String: Any],
              [projectKeys, projectKeys.union(["rack_review"]), projectKeys.union(["a1_version_printer_type"]),
               projectKeys.union(["feed_review"]), projectKeys.union(["a1_version_printer_type", "feed_review"])].contains(Set(project.keys)),
              let taskName = project["task_name"] as? String, LinkJSON.isTaskName(taskName),
              let options = project["options"] as? [String: Any], Set(options.keys) == optionKeys,
              let bedLeveling = LinkJSON.int(options["bed_leveling"]), (0...2).contains(bedLeveling),
              let flow = LinkJSON.int(options["flow_calibration"]), (0...2).contains(flow),
              let offset = LinkJSON.int(options["nozzle_offset_calibration"]), (0...2).contains(offset),
              let timelapse = LinkJSON.bool(options["timelapse"]),
              let useAMS = LinkJSON.bool(options["use_ams"]),
              let mapping = project["mapping"] as? [String: Any],
              Set(mapping.keys) == mappingKeys || Set(mapping.keys) == mappingKeys.union(["nozzle_mapping"]),
              let trays = LinkJSON.intArray(mapping["ams_mapping"], range: -1...65_535), (1...64).contains(trays.count),
              let slots = mapping["ams_mapping2"] as? [Any], slots.count == trays.count else { return nil }
        var amsMapping2: [[String: Int]] = []
        for slot in slots {
            guard let entry = slot as? [String: Any], Set(entry.keys) == ["ams_id", "slot_id"],
                  let ams = LinkJSON.int(entry["ams_id"]), (0...255).contains(ams),
                  let tray = LinkJSON.int(entry["slot_id"]), (0...255).contains(tray) else { return nil }
            amsMapping2.append(["ams_id": ams, "slot_id": tray])
        }
        var nozzleMapping: [Int]?
        if let raw = mapping["nozzle_mapping"], !(raw is NSNull) {
            guard let values = LinkJSON.intArray(raw, range: -1...65_535), values.count <= 64 else { return nil }
            nozzleMapping = values
        }
        let request = StudioProjectFileRequest(taskName: taskName, plateIndex: plate, amsMapping: trays,
            amsMapping2: amsMapping2, nozzleMapping: nozzleMapping, useAMS: useAMS, bedLeveling: bedLeveling,
            flowCalibration: flow, nozzleOffsetCalibration: offset, timelapse: timelapse)
        var rackReview: RackPrintReview?
        if let raw = project["rack_review"] {
            guard let review = RackPrintReview(raw, request: request) else { return nil }
            rackReview = review
        }
        var a1VersionModel: String?
        if let raw = project["a1_version_printer_type"] {
            guard let model = raw as? String, PrinterReportState.a1Models.contains(model) else { return nil }
            a1VersionModel = model
        }
        var feedReview: StudioFeedReview?
        if let raw = project["feed_review"] {
            guard let object = raw as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: object),
                  let review = try? JSONDecoder().decode(StudioFeedReview.self, from: data),
                  LinkJSON.int(object["schema_version"]) == review.schema_version,
                  // JSONDecoder ignores unknown keys and collapses explicit nulls.
                  // Require exactly the disjoint shape that the app emits.
                  let encoded = try? JSONEncoder().encode(review),
                  let canonical = try? JSONSerialization.jsonObject(with: encoded) as? NSDictionary,
                  canonical.isEqual(to: object),
                  review.matches(sha: sha, plate: plate, useAMS: useAMS, trays: trays, slots: amsMapping2,
                                 mapping: nozzleMapping),
                  a1VersionModel == nil || review.printer_type == a1VersionModel else { return nil }
            feedReview = review
        }
        return StartCommand(jobID: jobID, artifactPath: path, artifactSHA256: sha, artifactByteCount: count,
                            plateIndex: plate, request: request, rackReview: rackReview, a1VersionModel: a1VersionModel, feedReview: feedReview)
    }
}

enum LinkEvent {
    case started(version: String, credentialAvailable: Bool)
    case storageResult(operationID: String, outcome: String, result: [String: Any]?, error: String?)
    case uploadProgress(jobID: String, confirmedBytes: Int)
    case ready(jobID: String, token: String, printerFile: String, reportAgeMS: Int)
    case notSent(jobID: String, stage: LinkStage, code: String)
    case result(jobID: String, outcome: PrintOutcome, errCode: Int?, reason: String?)
    case watch(jobID: String, state: WatchState)
    /// Reply to the read-only hotend query, shaped like the bridge's event.
    case nozzleMapping(requestID: String, reply: [String: Any])
    case error(code: String, requestID: String?)

    var object: [String: Any] {
        switch self {
        case .storageResult(let id, let outcome, let result, let error):
            return ["event": "storage_result", "operation_id": id, "outcome": outcome,
                    "result": result.map { $0 as Any } ?? NSNull(), "error": error.map { $0 as Any } ?? NSNull()]
        case .started(let version, let available):
            return ["event": "started", "version": version, "credential": available ? "ok" : "unavailable"]
        case .uploadProgress(let job, let bytes):
            return ["event": "upload_progress", "job_id": job, "confirmed_bytes": bytes]
        case .ready(let job, let token, let file, let age):
            return ["event": "ready", "job_id": job, "token": token, "printer_file": file, "report_age_ms": age]
        case .notSent(let job, let stage, let code):
            return ["event": "not_sent", "job_id": job, "stage": stage.rawValue, "code": code]
        case .result(let job, let outcome, let code, let reason):
            return ["event": "result", "job_id": job, "outcome": outcome.rawValue,
                    "err_code": code.map { $0 as Any } ?? NSNull(), "reason": reason.map { $0 as Any } ?? NSNull()]
        case .watch(let job, let state):
            return ["event": "watch", "job_id": job, "state": state.rawValue]
        case .nozzleMapping(let request, let reply):
            return ["event": "nozzle_mapping", "request_id": request, "reply": reply]
        case .error(let code, let request):
            var value: [String: Any] = ["event": "error", "code": code]
            if let request { value["request_id"] = request }
            return value
        }
    }

    static let maximumLineBytes = 256 * 1024

    /// One NDJSON line. An event that cannot be encoded within the bound is
    /// replaced by a fixed error (never truncated).
    func line() -> Data {
        let value = object
        if JSONSerialization.isValidJSONObject(value),
           var data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
           data.count < Self.maximumLineBytes {
            data.append(0x0a)
            return data
        }
        var fallback: [String: Any] = ["event": "error", "code": "event_unencodable"]
        if case .nozzleMapping(let request, _) = self { fallback["request_id"] = request }
        if case .storageResult(let id, _, _, _) = self {
            fallback = ["event": "storage_result", "operation_id": id, "outcome": "uncertain", "result": NSNull(), "error": "storage_event_unencodable"]
        }
        var data = (try? JSONSerialization.data(withJSONObject: fallback, options: [.sortedKeys])) ?? Data()
        data.append(0x0a)
        return data
    }
}

enum LinkJSON {
    static func isUUID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if [8, 13, 18, 23].contains(index) { guard byte == 45 else { return false } }
            else { guard (48...57).contains(byte) || (97...102).contains(byte) else { return false } }
        }
        return true
    }

    static func isHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func isTaskName(_ value: String) -> Bool {
        (1...100).contains(value.count) && value.utf8.count <= 400 &&
            !value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    /// A JSON integer: not a boolean and not a floating-point literal.
    static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
        return number.intValue
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func intArray(_ value: Any?, range: ClosedRange<Int>) -> [Int]? {
        guard let items = value as? [Any] else { return nil }
        var result: [Int] = []
        for item in items {
            guard let number = int(item), range.contains(number) else { return nil }
            result.append(number)
        }
        return result
    }

    /// Bounded printable text for the printer's own reason strings.
    static func sanitized(_ value: String?) -> String? {
        guard let value else { return nil }
        let printable = String(String.UnicodeScalarView(value.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 }))
        let bounded = String(printable.prefix(200))
        return bounded.isEmpty ? nil : bounded
    }
}
