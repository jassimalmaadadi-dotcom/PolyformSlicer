import Foundation

struct StudioPushRegistration: Decodable, Sendable {
    let installation_id: UUID
    let enabled: Bool
    let configured: Bool
}

/// Prototype controller API v1. These are controller intents, not printer wire commands.
enum StudioControllerCommand: String, Codable, CaseIterable, Sendable {
    case refreshStatus = "refresh_status", jog, home
    case amsDryStart = "ams_dry_start", amsDryStop = "ams_dry_stop", print
    case preparePrint = "prepare_print"
    case setChamberLight = "set_chamber_light"

    var requiresIdleCloudPrinter: Bool { self != .refreshStatus && self != .preparePrint && self != .setChamberLight }
}

enum StudioControllerValue: Codable, Equatable, Sendable {
    case string(String), integer(Int64), number(Double), bool(Bool), object([String: Self]), array([Self]), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int64.self) { self = .integer(i) }
        else if let n = try? c.decode(Double.self), n.isFinite { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([Self].self) { self = .array(a) }
        else { self = .object(try c.decode([String: Self].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .integer(let i): try c.encode(i)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .null: try c.encodeNil()
        }
    }
}

struct StudioControllerHealth: Decodable, Sendable {
    let api_version: Int
    let controller_id: UUID
    let ok: Bool
    var companion_build: StudioCompanionBuild? = nil
}

struct StudioControllerStatus: Decodable, Sendable {
    struct Worker: Decodable, Sendable {
        let connected: Bool
        let heartbeat_age_seconds: Double?
    }
    struct Printer: Decodable, Equatable, Sendable {
        struct Identity: Decodable, Equatable, Sendable {
            let schema_version: Int
            let serial_sha256: String
            let source: String
            var isValid: Bool {
                schema_version == 1 && StudioControllerReviewValidation.digest(serial_sha256)
                    && ["connect_selected_device_ui", "connect_about_ui", "connect_print_review_ui", "lan_authenticated_mqtt"].contains(source)
            }
        }
        let id: String
        let name: String
        let state: String
        let observed_at: Date
        let cloud_connected: Bool?
        let identity: Identity?
        init(id: String, name: String, state: String, observed_at: Date, cloud_connected: Bool?, identity: Identity? = nil) {
            self.id = id; self.name = name; self.state = state; self.observed_at = observed_at
            self.cloud_connected = cloud_connected; self.identity = identity
        }
    }
    struct PrinterModelSubscription: Decodable, Sendable {
        let session_id: UUID
        let printer_serial_sha256: String
        let subscribed_at: Date
        let unqualified_observed: Bool
    }
    struct PrinterModelEvidence: Decodable, Sendable {
        let session_id: UUID
        let printer_serial_sha256: String
        let printer_type: String?
        let product_name: String?
        let observed_at: Date
    }
    var printer_model_subscription: PrinterModelSubscription? = nil
    var printer_model_evidence: PrinterModelEvidence? = nil
    var companion_build: StudioCompanionBuild? = nil
    struct PrinterFleet: Decodable, Sendable {
        struct Member: Decodable, Sendable {
            let id: String
            let primary: Bool
            let print_files_enabled: Bool?
            var host: String? = nil

            /// Legacy addresses remain visible for monitoring only. The
            /// legacy identifier must exactly match the canonical LAN address.
            var recognized: Bool {
                if StudioControllerReviewValidation.digest(id) { return true }
                guard !primary, print_files_enabled != true, let host,
                      StudioFurtherPrinterRegistry.isHomeAddress(host) else { return false }
                return id == "legacy-" + host
            }
        }
        let schema_version: Int
        let printers: [Member]

        func authorizes(_ digest: String, primary: String?) -> Bool {
            guard schema_version == 1, let primary, digest != primary,
                  StudioControllerReviewValidation.digest(primary), StudioControllerReviewValidation.digest(digest),
                  printers.allSatisfy(\.recognized),
                  Set(printers.map(\.id)).count == printers.count,
                  printers.filter(\.primary).map(\.id) == [primary] else { return false }
            return printers.contains { !$0.primary && $0.id == digest && $0.print_files_enabled == true }
        }
    }
    var printer_fleet: PrinterFleet? = nil
    let api_version: Int
    let controller_id: UUID
    let session_id: UUID
    let worker: Worker
    let capabilities: [String: Bool]
    let printer: Printer?
    let supervised_print: StudioControllerSupervisedPrintReadiness?
    let chamber_light: StudioControllerChamberLight?
    let task_control: StudioControllerTaskControlSnapshot?
    let observed_print: StudioControllerObservedPrint?
    let motion_control: StudioControllerMotionStatus?
    let bambu_status: StudioControllerBambuStatus?
    let bridge_print: StudioBridgePrintCapability?
    /// `bridge_print` was sent but couldn't be read: like `lan_print`, that
    /// blocks printing instead of looking like "nothing in flight".
    private(set) var bridgePrintUnreadable = false
    /// Printing through the Mac's own LAN link (POST /v1/lan-prints). Absent on
    /// controllers without it; present but unreadable counts as blocking.
    let lan_print: StudioControllerLanPrintStatus?
    let printer_storage: StudioRemoteStorageStatus?

    init(api_version: Int, controller_id: UUID, session_id: UUID, worker: Worker,
         capabilities: [String: Bool], printer: Printer?, supervised_print: StudioControllerSupervisedPrintReadiness? = nil, chamber_light: StudioControllerChamberLight? = nil, task_control: StudioControllerTaskControlSnapshot? = nil, observed_print: StudioControllerObservedPrint? = nil, motion_control: StudioControllerMotionStatus? = nil, bambu_status: StudioControllerBambuStatus? = nil,
         lan_print: StudioControllerLanPrintStatus? = nil, printer_storage: StudioRemoteStorageStatus? = nil) {
        self.api_version = api_version; self.controller_id = controller_id; self.session_id = session_id
        self.worker = worker; self.capabilities = capabilities; self.printer = printer; self.supervised_print = supervised_print; self.chamber_light = chamber_light
        self.task_control = task_control; self.observed_print = observed_print
        self.motion_control = motion_control
        self.bambu_status = bambu_status
        self.bridge_print = nil
        self.lan_print = lan_print
        self.printer_storage = printer_storage
    }
    private enum CodingKeys: String, CodingKey {
        case api_version, controller_id, session_id, worker, capabilities, printer, companion_build
        case supervised_print, chamber_light, task_control, observed_print, motion_control, bambu_status, bridge_print
        case lan_print, printer_storage, printer_model_subscription, printer_model_evidence, printer_fleet
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        printer_fleet = try? values.decodeIfPresent(PrinterFleet.self, forKey: .printer_fleet)
        printer_model_subscription = try? values.decodeIfPresent(PrinterModelSubscription.self, forKey: .printer_model_subscription)
        printer_model_evidence = try? values.decodeIfPresent(PrinterModelEvidence.self, forKey: .printer_model_evidence)
        companion_build = try values.decodeIfPresent(StudioCompanionBuild.self, forKey: .companion_build)
        api_version = try values.decode(Int.self, forKey: .api_version)
        controller_id = try values.decode(UUID.self, forKey: .controller_id)
        session_id = try values.decode(UUID.self, forKey: .session_id)
        worker = try values.decode(Worker.self, forKey: .worker)
        capabilities = try values.decode([String: Bool].self, forKey: .capabilities)
        printer = try values.decodeIfPresent(Printer.self, forKey: .printer)
        supervised_print = try values.decodeIfPresent(StudioControllerSupervisedPrintReadiness.self, forKey: .supervised_print)
        chamber_light = try values.decodeIfPresent(StudioControllerChamberLight.self, forKey: .chamber_light)
        task_control = try values.decodeIfPresent(StudioControllerTaskControlSnapshot.self, forKey: .task_control)
        observed_print = try values.decodeIfPresent(StudioControllerObservedPrint.self, forKey: .observed_print)
        // Motion is an optional independent feature. Invalid motion evidence
        // disables only movement; existing status/print fields keep their strict decoding.
        motion_control = try? values.decodeIfPresent(StudioControllerMotionStatus.self, forKey: .motion_control)
        // Read-only Bambu link status (Mac bridge). Never admits a command.
        bambu_status = try? values.decodeIfPresent(StudioControllerBambuStatus.self, forKey: .bambu_status)
        // Print jobs through the bridge: present only when the owner enabled it.
        bridge_print = try? values.decodeIfPresent(StudioBridgePrintCapability.self, forKey: .bridge_print)
        bridgePrintUnreadable = bridge_print == nil && values.contains(.bridge_print)
            && (try? values.decodeNil(forKey: .bridge_print)) == false
        // Printing through the Mac's LAN link. Optional and independent: it
        // never changes how the fields above decode. A section that is there
        // but can't be read is kept as "unreadable" so it blocks printing
        // instead of looking like "nothing in flight".
        if values.contains(.lan_print), (try? values.decodeNil(forKey: .lan_print)) == false {
            lan_print = (try? values.decode(StudioControllerLanPrintStatus.self, forKey: .lan_print)) ?? .unreadableSection
        } else {
            lan_print = nil
        }
        printer_storage = try? values.decodeIfPresent(StudioRemoteStorageStatus.self, forKey: .printer_storage)
    }
}

/// Read-only status from the Mac bridge that runs Bambu's own networking
/// library. Informational only: it cannot enable or authorize any action.
struct StudioControllerBambuStatus: Decodable, Equatable, Sendable {
    struct Summary: Decodable, Equatable, Sendable {
        let job_state: String?
        let bed_temp: Double?
        let nozzle_temp: Double?
        /// Print progress the bridge already sends. Optional and lenient: a
        /// malformed value is dropped and never hides the fields above.
        var progress_percent: Double? = nil
        var layer: Int? = nil
        var remaining_minutes: Int? = nil
    }
    let schema_version: Int
    let running: Bool
    let signed_in: Bool?
    let server_connected: Bool
    let plugin_version: String?
    let status_age_seconds: Double?
    let summary: Summary?
    let last_error: String?
    let control_commands: Bool
    var print_supported: Bool? = nil

    /// Plain-English one-line state for the Device page.
    var linkDescription: String {
        guard schema_version == 1 else { return "Bambu link: unsupported version" }
        if !running { return "Bambu link: starting on the computer" }
        if signed_in == false { return "Bambu link: not signed in to Bambu" }
        if !server_connected { return "Bambu link: connecting to Bambu Cloud" }
        guard let age = status_age_seconds else { return "Bambu link: connected, waiting for printer" }
        return age <= 30 ? "Bambu link: connected · printer report \(Int(age.rounded())) s ago"
                         : "Bambu link: connected · no printer report for \(Int(age.rounded())) s"
    }
}

extension StudioControllerBambuStatus.Summary {
    private enum SummaryKeys: String, CodingKey {
        case job_state, bed_temp, nozzle_temp, progress_percent, layer, remaining_minutes
    }
    /// The first three fields decode exactly as before (a wrong type is an
    /// error); the progress fields are read only when they are plain numbers.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: SummaryKeys.self)
        func number(_ key: SummaryKeys) -> Double? {
            guard let value = try? values.decodeIfPresent(Double.self, forKey: key), value.isFinite else { return nil }
            return value
        }
        func whole(_ key: SummaryKeys) -> Int? {
            guard let value = number(key), abs(value) < 1_000_000_000 else { return nil }
            return Int(value.rounded())
        }
        try self.init(job_state: values.decodeIfPresent(String.self, forKey: .job_state),
                      bed_temp: values.decodeIfPresent(Double.self, forKey: .bed_temp),
                      nozzle_temp: values.decodeIfPresent(Double.self, forKey: .nozzle_temp),
                      progress_percent: number(.progress_percent), layer: whole(.layer),
                      remaining_minutes: whole(.remaining_minutes))
    }
}

struct StudioControllerArtifact: Codable, Equatable, Sendable {
    let artifact_id: UUID
    let sha256: String
    let byte_count: Int64
}

/// Reference to the exact motion observation the controller issued for review.
/// No client timestamps or permission flags: the server resolves its original
/// cached observation and independently checks present identity and freshness.
struct StudioControllerMotionReviewReference: Codable, Equatable, Sendable {
    let schema_version: Int
    let provider_id: UUID
    let adapter_session_id: UUID
    let selection_generation: UInt64
    let hardware_generation: UInt64
    let snapshot_id: UUID
    var isValid: Bool {
        // The controller/relay identity contract uses exact JSON-safe integers.
        let limit: UInt64 = 1 << 53
        return schema_version == 1 && selection_generation < limit && hardware_generation < limit
    }

    init(providerID: UUID, adapterSessionID: UUID, selectionGeneration: UInt64, hardwareGeneration: UInt64, snapshotID: UUID) {
        schema_version = 1; provider_id = providerID; adapter_session_id = adapterSessionID
        selection_generation = selectionGeneration; hardware_generation = hardwareGeneration; snapshot_id = snapshotID
    }
    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schema_version, provider_id, adapter_session_id, selection_generation, hardware_generation, snapshot_id
    }
    private struct AnyKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
    init(from decoder: Decoder) throws {
        let all = try decoder.container(keyedBy: AnyKey.self)
        guard Set(all.allKeys.map(\.stringValue)) == Set(CodingKeys.allCases.map(\.rawValue)) else {
            throw StudioControllerError.invalidResponse
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schema_version = try values.decode(Int.self, forKey: .schema_version)
        provider_id = try values.decode(UUID.self, forKey: .provider_id)
        adapter_session_id = try values.decode(UUID.self, forKey: .adapter_session_id)
        selection_generation = try values.decode(UInt64.self, forKey: .selection_generation)
        hardware_generation = try values.decode(UInt64.self, forKey: .hardware_generation)
        snapshot_id = try values.decode(UUID.self, forKey: .snapshot_id)
        guard isValid else { throw StudioControllerError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        guard isValid else { throw StudioControllerError.invalidIntent }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schema_version, forKey: .schema_version)
        // Match the controller's canonical, actually issued reference key.
        try values.encode(provider_id.uuidString.lowercased(), forKey: .provider_id)
        try values.encode(adapter_session_id.uuidString.lowercased(), forKey: .adapter_session_id)
        try values.encode(selection_generation, forKey: .selection_generation)
        try values.encode(hardware_generation, forKey: .hardware_generation)
        try values.encode(snapshot_id.uuidString.lowercased(), forKey: .snapshot_id)
    }
}

struct StudioControllerRequest: Codable, Equatable, Sendable {
    let id: UUID
    let kind: StudioControllerCommand
    let controller_id: UUID
    let session_id: UUID
    let printer_id: String
    let parameters: [String: StudioControllerValue]
    let artifact_id: UUID?
    let print_review: StudioControllerPrintReviewReference?
    let mode: String?
    let dispatch_authorization: StudioControllerDispatchAuthorizationReference?
    let motion_review: StudioControllerMotionReviewReference?

    init(id: UUID, kind: StudioControllerCommand, controller_id: UUID, session_id: UUID,
         printer_id: String, parameters: [String: StudioControllerValue], artifact_id: UUID?,
         print_review: StudioControllerPrintReviewReference? = nil, mode: String? = nil,
         dispatch_authorization: StudioControllerDispatchAuthorizationReference? = nil,
         motion_review: StudioControllerMotionReviewReference? = nil) {
        self.id = id; self.kind = kind; self.controller_id = controller_id; self.session_id = session_id
        self.printer_id = printer_id; self.parameters = parameters; self.artifact_id = artifact_id
        self.print_review = print_review
        self.mode = mode; self.dispatch_authorization = dispatch_authorization
        self.motion_review = motion_review
    }

    var hasValidDispatchMode: Bool {
        if mode == nil && dispatch_authorization == nil { return true }
        return kind == .print && mode == "guarded_dispatch" && dispatch_authorization?.isValid == true
    }
    private var hasValidMotionReview: Bool {
        motion_review == nil || ((kind == .jog || kind == .home) && motion_review?.isValid == true)
    }
    private enum CodingKeys: String, CodingKey {
        case id, kind, controller_id, session_id, printer_id, parameters, artifact_id, print_review, mode, dispatch_authorization, motion_review
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id); kind = try c.decode(StudioControllerCommand.self, forKey: .kind)
        controller_id = try c.decode(UUID.self, forKey: .controller_id); session_id = try c.decode(UUID.self, forKey: .session_id)
        printer_id = try c.decode(String.self, forKey: .printer_id); parameters = try c.decode([String: StudioControllerValue].self, forKey: .parameters)
        artifact_id = try c.decodeIfPresent(UUID.self, forKey: .artifact_id)
        print_review = try c.decodeIfPresent(StudioControllerPrintReviewReference.self, forKey: .print_review)
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
        dispatch_authorization = try c.decodeIfPresent(StudioControllerDispatchAuthorizationReference.self, forKey: .dispatch_authorization)
        motion_review = try c.decodeIfPresent(StudioControllerMotionReviewReference.self, forKey: .motion_review)
        guard hasValidDispatchMode, hasValidMotionReview, !c.contains(.motion_review) || motion_review != nil,
              !(c.contains(.mode) || c.contains(.dispatch_authorization)) ||
                (mode != nil && dispatch_authorization != nil) else { throw StudioControllerError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        guard hasValidDispatchMode, hasValidMotionReview else { throw StudioControllerError.invalidIntent }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(kind, forKey: .kind)
        try c.encode(controller_id, forKey: .controller_id); try c.encode(session_id, forKey: .session_id)
        try c.encode(printer_id, forKey: .printer_id); try c.encode(parameters, forKey: .parameters)
        try c.encodeIfPresent(artifact_id, forKey: .artifact_id); try c.encodeIfPresent(print_review, forKey: .print_review)
        try c.encodeIfPresent(mode, forKey: .mode); try c.encodeIfPresent(dispatch_authorization, forKey: .dispatch_authorization)
        try c.encodeIfPresent(motion_review, forKey: .motion_review)
    }

    var hasFrozenPrintReference: Bool {
        kind == .print && hasValidDispatchMode && artifact_id != nil && print_review?.isValid == true
            && StudioControllerPrintReviewIntent.validParameters(parameters)
    }
}

/// Additional server attestation; the original uncertain job is never rewritten.
struct StudioControllerMotionResolution: Codable, Equatable, Sendable {
    let job_id: UUID
    let printer_id, serial_sha256: String
    let resolved_at: Date
    let evidence_sha256: String
    static let originalError = "motion_worker_result_invalid"
    init(from decoder: Decoder) throws {
        guard case .object(let fields) = try StudioControllerValue(from: decoder),
              Set(fields.keys) == ["schema_version", "kind", "job_id", "printer_id", "serial_sha256", "resolved_at", "original_error", "evidence_sha256"],
              fields["schema_version"] == .integer(1), fields["kind"] == .string("verified_no_input"),
              fields["original_error"] == .string(Self.originalError),
              case .string(let rawID)? = fields["job_id"], let id = UUID(uuidString: rawID), rawID == id.uuidString.lowercased(),
              case .string(let printer)? = fields["printer_id"], StudioControllerReviewValidation.text(printer),
              case .string(let serial)? = fields["serial_sha256"], StudioControllerReviewValidation.digest(serial),
              case .string(let evidence)? = fields["evidence_sha256"], StudioControllerReviewValidation.digest(evidence),
              case .string(let timestamp)? = fields["resolved_at"], let date = StudioControllerReviewValidation.date(timestamp)
        else { throw StudioControllerError.invalidResponse }
        job_id = id; printer_id = printer; serial_sha256 = serial; resolved_at = date; evidence_sha256 = evidence
    }
    func encode(to encoder: Encoder) throws {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try StudioControllerValue.object(["schema_version": .integer(1), "kind": .string("verified_no_input"),
            "job_id": .string(job_id.uuidString.lowercased()), "printer_id": .string(printer_id),
            "serial_sha256": .string(serial_sha256), "resolved_at": .string(f.string(from: resolved_at)),
            "original_error": .string(Self.originalError), "evidence_sha256": .string(evidence_sha256)]).encode(to: encoder)
    }
    func matches(_ job: StudioControllerJob) -> Bool {
        guard job.id == job_id, job.printer_id == printer_id, [.home, .jog].contains(job.kind), job.state == .uncertain,
              job.result == nil, job.error == .object(["code": .string(Self.originalError)]),
              job.artifact_id == nil, job.print_review == nil, job.mode == nil, job.dispatch_authorization == nil,
              job.lamp_acknowledgment == nil, job.print_observation == nil, job.print_resolution == nil, job.recovered_print_result == nil,
              job.expires_at >= job.created_at, resolved_at >= job.created_at, let parameters = job.parameters else { return false }
        if job.kind == .home { return parameters == ["axes": .array([.string("x"), .string("y"), .string("z")])] }
        guard Set(parameters.keys) == ["axis", "distance_mm"], case .string(let axis)? = parameters["axis"],
              ["x", "y", "z"].contains(axis), case .integer(let distance)? = parameters["distance_mm"] else { return false }
        return [-10, -1, 1, 10].contains(distance)
    }
    func matches(_ attempt: StudioControllerAttempt, now: Date) -> Bool {
        guard let job = attempt.job, matches(job), job.matches(attempt.request), job.parameters == attempt.request.parameters,
              attempt.request.motion_review?.isValid == true, attempt.motionSerialSHA256 == serial_sha256,
              attempt.printConfirmation == nil, attempt.guardedPrint == nil,
              now.timeIntervalSince1970.isFinite, resolved_at <= now else { return false }
        return true
    }
}

struct StudioControllerJob: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case accepted, awaitingExecution = "awaiting_execution", running, succeeded, failed, uncertain, delivered
        var isTerminal: Bool { self == .succeeded || self == .failed || self == .uncertain || self == .delivered }
        var title: String {
            switch self {
            case .accepted: return "Accepted by your computer; not carried out"
            case .awaitingExecution: return "Claimed by worker; not yet executed"
            case .running: return "Worker executing command"
            case .succeeded: return "Worker completed command"
            case .failed: return "Command failed"
            case .uncertain: return "Outcome unknown — check printer"
            case .delivered: return "Movement request delivered"
            }
        }
    }
    let id: UUID
    let kind: StudioControllerCommand
    let printer_id: String
    let state: State
    let artifact_id: UUID?
    let parameters: [String: StudioControllerValue]?
    let created_at: Date
    let expires_at: Date
    let result: StudioControllerValue?
    let error: StudioControllerValue?
    let print_review: StudioControllerPrintReviewReference?
    let mode: String?
    let dispatch_authorization: StudioControllerDispatchAuthorizationReference?
    let lamp_acknowledgment: StudioControllerLampAcknowledgment?
    let print_observation, print_resolution: StudioControllerPrintReceipt?
    let recovered_print_result: StudioControllerValue?
    let motion_resolution: StudioControllerMotionResolution?
    var effectivePrintResult: StudioControllerValue? { result ?? recovered_print_result }
    var withoutMotionResolution: Self {
        .init(id: id, kind: kind, printer_id: printer_id, state: state, artifact_id: artifact_id, parameters: parameters,
              created_at: created_at, expires_at: expires_at, result: result, error: error, print_review: print_review,
              mode: mode, dispatch_authorization: dispatch_authorization, lamp_acknowledgment: lamp_acknowledgment,
              print_observation: print_observation, print_resolution: print_resolution, recovered_print_result: recovered_print_result)
    }

    init(id: UUID, kind: StudioControllerCommand, printer_id: String, state: State, artifact_id: UUID?,
         parameters: [String: StudioControllerValue]?, created_at: Date, expires_at: Date,
         result: StudioControllerValue?, error: StudioControllerValue?,
         print_review: StudioControllerPrintReviewReference? = nil, mode: String? = nil,
         dispatch_authorization: StudioControllerDispatchAuthorizationReference? = nil,
         lamp_acknowledgment: StudioControllerLampAcknowledgment? = nil,
         print_observation: StudioControllerPrintReceipt? = nil, print_resolution: StudioControllerPrintReceipt? = nil, recovered_print_result: StudioControllerValue? = nil,
         motion_resolution: StudioControllerMotionResolution? = nil) {
        self.id = id; self.kind = kind; self.printer_id = printer_id; self.state = state
        self.artifact_id = artifact_id; self.parameters = parameters; self.created_at = created_at
        self.expires_at = expires_at; self.result = result; self.error = error; self.print_review = print_review
        self.mode = mode; self.dispatch_authorization = dispatch_authorization; self.lamp_acknowledgment = lamp_acknowledgment
        self.print_observation = print_observation; self.print_resolution = print_resolution; self.recovered_print_result = recovered_print_result
        self.motion_resolution = motion_resolution
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, printer_id, state, artifact_id, parameters, created_at, expires_at, result, error, print_review, mode, dispatch_authorization, lamp_acknowledgment, print_observation, print_resolution, recovered_print_result, motion_resolution
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id); kind = try c.decode(StudioControllerCommand.self, forKey: .kind)
        printer_id = try c.decode(String.self, forKey: .printer_id); state = try c.decode(State.self, forKey: .state)
        artifact_id = try c.decodeIfPresent(UUID.self, forKey: .artifact_id)
        parameters = try c.decodeIfPresent([String: StudioControllerValue].self, forKey: .parameters)
        created_at = try c.decode(Date.self, forKey: .created_at); expires_at = try c.decode(Date.self, forKey: .expires_at)
        result = try c.decodeIfPresent(StudioControllerValue.self, forKey: .result); error = try c.decodeIfPresent(StudioControllerValue.self, forKey: .error)
        print_review = try c.decodeIfPresent(StudioControllerPrintReviewReference.self, forKey: .print_review)
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
        dispatch_authorization = try c.decodeIfPresent(StudioControllerDispatchAuthorizationReference.self, forKey: .dispatch_authorization)
        lamp_acknowledgment = try c.decodeIfPresent(StudioControllerLampAcknowledgment.self, forKey: .lamp_acknowledgment)
        recovered_print_result = try c.decodeIfPresent(StudioControllerValue.self, forKey: .recovered_print_result)
        guard recovered_print_result == nil || (kind == .print && state == .uncertain && result == nil) else { throw StudioControllerError.invalidResponse }
        print_observation = try c.decodeIfPresent(StudioControllerPrintReceipt.self, forKey: .print_observation)
        print_resolution = try c.decodeIfPresent(StudioControllerPrintReceipt.self, forKey: .print_resolution)
        motion_resolution = try c.decodeIfPresent(StudioControllerMotionResolution.self, forKey: .motion_resolution)
        guard !c.contains(.motion_resolution) || motion_resolution?.matches(self) == true else { throw StudioControllerError.invalidResponse }
        guard print_observation == nil || (print_observation?.isResolution == false && print_observation?.matches(self) == true),
              print_resolution == nil || (print_resolution?.isResolution == true && print_resolution?.matches(self) == true)
        else { throw StudioControllerError.invalidResponse }
        guard lamp_acknowledgment == nil || (kind == .setChamberLight && state == .uncertain && artifact_id == nil && print_review == nil && mode == nil && dispatch_authorization == nil),
              hasValidDispatchMode, !(c.contains(.mode) || c.contains(.dispatch_authorization)) ||
                (mode != nil && dispatch_authorization != nil) else { throw StudioControllerError.invalidResponse }
        guard state != .delivered || hasValidMotionDelivery else { throw StudioControllerError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        guard state != .delivered || hasValidMotionDelivery else { throw StudioControllerError.invalidResponse }
        guard motion_resolution == nil || motion_resolution?.matches(self) == true else { throw StudioControllerError.invalidResponse }
        var c = encoder.container(keyedBy:CodingKeys.self)
        try c.encode(id,forKey:.id);try c.encode(kind,forKey:.kind);try c.encode(printer_id,forKey:.printer_id);try c.encode(state,forKey:.state)
        try c.encodeIfPresent(artifact_id,forKey:.artifact_id);try c.encodeIfPresent(parameters,forKey:.parameters)
        if kind == .print || kind == .home || kind == .jog {
            let f = ISO8601DateFormatter();f.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
            try c.encode(f.string(from:created_at),forKey:.created_at);try c.encode(f.string(from:expires_at),forKey:.expires_at)
        } else {
            // Lamp persistence has its own explicit numeric date contract.
            try c.encode(created_at,forKey:.created_at);try c.encode(expires_at,forKey:.expires_at)
        }
        try c.encodeIfPresent(result,forKey:.result);try c.encodeIfPresent(error,forKey:.error)
        try c.encodeIfPresent(print_review,forKey:.print_review);try c.encodeIfPresent(mode,forKey:.mode)
        try c.encodeIfPresent(dispatch_authorization,forKey:.dispatch_authorization);try c.encodeIfPresent(lamp_acknowledgment,forKey:.lamp_acknowledgment)
        try c.encodeIfPresent(print_observation,forKey:.print_observation);try c.encodeIfPresent(print_resolution,forKey:.print_resolution)
        try c.encodeIfPresent(recovered_print_result,forKey:.recovered_print_result)
        try c.encodeIfPresent(motion_resolution,forKey:.motion_resolution)
    }
    var hasValidDispatchMode: Bool {
        if mode == nil && dispatch_authorization == nil { return true }
        return kind == .print && mode == "guarded_dispatch" && dispatch_authorization?.isValid == true
    }

    func matches(_ request: StudioControllerRequest) -> Bool {
        hasValidDispatchMode && request.hasValidDispatchMode && id == request.id && kind == request.kind && printer_id == request.printer_id && artifact_id == request.artifact_id
            && (parameters == nil ? kind != .preparePrint && kind != .setChamberLight && request.print_review == nil : parameters == request.parameters)
            && print_review == request.print_review
            && mode == request.mode && dispatch_authorization == request.dispatch_authorization
    }

    var errorCode: String? {
        guard case .object(let failure)? = error, case .string(let code)? = failure["code"] else { return nil }
        return code
    }
    /// A failed movement job is never dispatched input (failed is only used
    /// before the controller or Mac helper issues any movement input).
    var motionNotSentTitle: String {
        switch errorCode {
        case "motion_studio_home_dialog_open":
            return "Not sent. Bambu Studio on the computer already has an Auto homing confirmation open. Close it there, then try again."
        case "motion_studio_window_obstructed":
            return "Not sent. Another Bambu Studio window or message is open on the computer. Close it, then try again."
        case "motion_context_stale":
            return "Not sent. Printer status was too old. Wait for fresh status, then try again."
        case "motion_mac_permission_required":
            return "Not sent. Polyform Slicer Companion on your computer is missing a macOS permission (Accessibility, Screen Recording or input)."
        case "motion_studio_not_running":
            return "Not sent. Bambu Studio is not running on the computer."
        case "motion_cancelled_before_acceptance":
            return "Not sent. The request was canceled before your computer accepted it."
        default:
            return "Not sent. Your computer could not verify the movement control. No movement input was issued."
        }
    }
    var evidence: String? {
        guard case .object(let result)? = self.result, case .string(let value)? = result["evidence"] else { return nil }
        return value
    }
    var outcomeTitle: String {
        if motion_resolution?.matches(self) == true { return "Not sent. No movement input was issued." }
        if [.home, .jog].contains(kind), state == .delivered {
            return "Movement request delivered. Physical movement has not been verified."
        }
        if [.home, .jog].contains(kind), state == .failed { return motionNotSentTitle }
        if let receipt = print_resolution ?? print_observation, receipt.matches(self) { return receipt.title }
        if kind == .print {
            switch state {
            case .accepted: return "Print intent accepted — Send not confirmed"
            case .awaitingExecution: return "Print claimed — Send not confirmed"
            case .running: return "Worker processing the confirmed print"
            case .succeeded: return "Matched staged task observed printing"
            case .failed: return "Reviewed print was not sent"
            case .uncertain: return "Print outcome unknown — check printer"
            case .delivered: return "Invalid print outcome"
            }
        }
        if kind == .setChamberLight {
            switch state {
            case .accepted, .awaitingExecution: return "Lamp request accepted"
            case .running: return "Setting chamber light"
            case .succeeded: return "Lamp state observed in Studio"
            case .failed: return "Lamp was not changed"
            case .uncertain: return "Lamp outcome unknown — check this request"
            case .delivered: return "Invalid lamp outcome"
            }
        }
        guard kind == .preparePrint else { return state.title }
        switch state {
        case .accepted: return "Preparation accepted — package not yet opened"
        case .awaitingExecution: return "Worker preparing to open package"
        case .running: return "Opening package for review"
        case .succeeded:
            return evidence == "print_review_observed" ? "Print review observed — mapping not verified" : "Package opened in Studio"
        case .failed: return "Preparation failed"
        case .uncertain: return "Package opening outcome unknown — inspect existing attempt"
        case .delivered: return "Invalid preparation outcome"
        }
    }

    /// A delivered motion request proves the qualified official UI received the
    /// complete input sequence. It explicitly does not prove physical movement.
    var hasValidMotionDelivery: Bool {
        typealias V = StudioControllerSupervisedPrintReadiness
        guard state == .delivered, [.home, .jog].contains(kind), error == nil,
              artifact_id == nil, print_review == nil, mode == nil, dispatch_authorization == nil,
              lamp_acknowledgment == nil, print_observation == nil, print_resolution == nil, recovered_print_result == nil, motion_resolution == nil,
              let parameters, case .object(let result)? = result, Set(result.keys) == ["evidence", "details"],
              result["evidence"] == .string("motion_requested"), case .object(let d)? = result["details"],
              Set(d.keys) == ["schemaVersion", "requestID", "printerID", "context", "intent", "qualificationID", "identity",
                              "beforeSnapshotID", "afterSnapshotID", "observedAt", "inputAttempts", "outcome", "physicalOutcome", "selectedSerialSHA256"],
              d["schemaVersion"] == .integer(1), V.uuid(d["requestID"]) == id,
              d["printerID"] == .string(printer_id), V.uuid(d["qualificationID"]) != nil,
              case .string(let serial)? = d["selectedSerialSHA256"], StudioControllerReviewValidation.digest(serial),
              d["outcome"] == .string("requested"), d["physicalOutcome"] == .string("unobserved"),
              let before = V.uuid(d["beforeSnapshotID"]), let after = V.uuid(d["afterSnapshotID"]), before != after,
              let observed = V.date(d["observedAt"]), observed >= created_at.addingTimeInterval(-5), observed <= expires_at,
              case .object(let context)? = d["context"],
              Set(context.keys).subtracting(["homeFlag"]) == ["printerID", "sessionID", "snapshotID", "observedAt", "selectionGeneration", "hardwareGeneration", "idle", "upgrading"],
              context["printerID"] == .string(printer_id), V.uuid(context["sessionID"]) != nil, V.uuid(context["snapshotID"]) != nil,
              let sourceTime = V.date(context["observedAt"]), sourceTime <= observed,
              context["idle"] == .bool(true), context["upgrading"] == .bool(false),
              case .integer(let selection)? = context["selectionGeneration"], (0..<(1 << 53)).contains(selection),
              case .integer(let hardware)? = context["hardwareGeneration"], (0..<(1 << 53)).contains(hardware),
              case .object(let intent)? = d["intent"], case .object(let identity)? = d["identity"],
              Set(identity.keys) == ["processID", "processStartedAt", "windowID", "windowFrame", "applicationVersion"],
              identity["applicationVersion"] == .string("02.08.02.61"),
              case .integer(let pid)? = identity["processID"], (1...Int64(Int32.max)).contains(pid),
              case .integer(let window)? = identity["windowID"], (1...Int64(UInt32.max)).contains(window),
              let started = StudioControllerPrintReceipt.number(identity["processStartedAt"]), started > 0, started <= observed.timeIntervalSince1970,
              case .array(let frame)? = identity["windowFrame"], frame.count == 2,
              case .array(let origin) = frame[0], origin.count == 2, case .array(let size) = frame[1], size.count == 2,
              let x = StudioControllerPrintReceipt.number(origin[0]), let y = StudioControllerPrintReceipt.number(origin[1]),
              let width = StudioControllerPrintReceipt.number(size[0]), let height = StudioControllerPrintReceipt.number(size[1]),
              abs(x) <= 1_000_000, abs(y) <= 1_000_000, (800...4096).contains(width), (600...4096).contains(height)
        else { return false }
        let home: Int64?
        if context["homeFlag"] == nil || context["homeFlag"] == .null { home = nil }
        else if case .integer(let value)? = context["homeFlag"], (0...7).contains(value) { home = value }
        else { return false }
        if kind == .home {
            return parameters == ["axes": .array([.string("x"), .string("y"), .string("z")])] &&
                intent == ["command": .string("home")] && d["inputAttempts"] == .integer(2)
        }
        guard Set(parameters.keys) == ["axis", "distance_mm"], case .string(let axis)? = parameters["axis"],
              let bit = ["x": Int64(1), "y": 2, "z": 4][axis], let home, home & bit == bit,
              case .integer(let distance)? = parameters["distance_mm"], [-10, -1, 1, 10].contains(distance) else { return false }
        return intent == ["command": .string("jog"), "axis": .string(axis), "distanceMM": .integer(distance)] &&
            d["inputAttempts"] == .integer(1)
    }

    func hasValidMotionDelivery(for request: StudioControllerRequest, serialSHA256: String) -> Bool {
        typealias V = StudioControllerSupervisedPrintReadiness
        guard hasValidMotionDelivery, matches(request), StudioControllerReviewValidation.digest(serialSHA256),
              let reference = request.motion_review, reference.isValid,
              case .object(let result)? = result, case .object(let details)? = result["details"],
              details["selectedSerialSHA256"] == .string(serialSHA256), case .object(let context)? = details["context"] else { return false }
        return V.uuid(context["sessionID"]) == reference.adapter_session_id && V.uuid(context["snapshotID"]) == reference.snapshot_id &&
            context["selectionGeneration"] == .integer(Int64(reference.selection_generation)) &&
            context["hardwareGeneration"] == .integer(Int64(reference.hardware_generation))
    }

    /// A successful worker response must prove the operation represented by this
    /// command. Merely observing status never qualifies opening or actuation.
    func hasValidSuccessEvidence(for request: StudioControllerRequest) -> Bool {
        guard state == .succeeded, matches(request), let evidence else { return false }
        switch kind {
        case .refreshStatus: return evidence == "status_observed"
        case .setChamberLight: return hasValidLampOutcome(for: request)
        // Bare evidence cannot resolve a possible Send. Store acceptance also
        // checks the persisted exact owner authorization and review proof.
        case .print: return hasValidSupervisedPrintOutcome(for: request, confirmation: nil)
        case .jog, .home, .amsDryStart, .amsDryStop:
            return ["ui_action_confirmed", "printer_acceptance_confirmed", "printer_execution_observed"].contains(evidence)
        case .preparePrint:
            guard Set(request.parameters.keys) == ["plate_index", "artifact_sha256", "artifact_byte_count"],
                  case .integer(let plate)? = request.parameters["plate_index"], (1...64).contains(plate),
                  case .integer(let count)? = request.parameters["artifact_byte_count"], (1...1_073_741_824).contains(count),
                  case .string(let digest)? = request.parameters["artifact_sha256"], digest.count == 64,
                  digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  ["package_opened", "print_review_observed"].contains(evidence),
                  case .object(let result)? = self.result,
                  Set(result.keys) == ["evidence", "details"],
                  case .object(let details)? = result["details"],
                  Set(details.keys) == ["artifact_id", "artifact_sha256", "artifact_byte_count", "requested_plate_index", "stage_request_id", "printer_id", "send_performed", "review_presented"],
                  case .string(let artifact)? = details["artifact_id"], UUID(uuidString: artifact) == request.artifact_id,
                  case .string(let stage)? = details["stage_request_id"], UUID(uuidString: stage) == request.id,
                  details["printer_id"] == .string(request.printer_id),
                  details["artifact_sha256"] == request.parameters["artifact_sha256"],
                  details["artifact_byte_count"] == request.parameters["artifact_byte_count"],
                  details["requested_plate_index"] == request.parameters["plate_index"],
                  details["send_performed"] == .bool(false),
                  details["review_presented"] == .bool(evidence == "print_review_observed") else { return false }
            return request.artifact_id != nil
        }
    }
}

/// A separate one-use local owner authorization. Metadata review declarations,
/// generic dispatch flags and test-session IDs never supply this authorization.
struct StudioControllerSupervisedPrintReadiness: Codable, Equatable, Sendable {
    let fields: [String: StudioControllerValue]
    init(fields: [String: StudioControllerValue]) throws {
        let required: Set<String> = ["schema_version", "source", "qualified", "readiness_id", "client_instance_id",
            "controller_id", "session_id", "printer_id", "stage_request_id", "print_review", "artifact", "observed_at", "expires_at"]
        guard Set(fields.keys) == required, fields["schema_version"] == .integer(1),
              fields["source"] == .string("owner_supervised_readiness"), case .bool? = fields["qualified"],
              ["readiness_id", "client_instance_id", "controller_id", "session_id", "stage_request_id"].allSatisfy({ Self.uuid(fields[$0]) != nil }),
              case .string(let printer)? = fields["printer_id"], StudioControllerReviewValidation.text(printer),
              case .object(let ref)? = fields["print_review"], Self.reference(ref) != nil,
              case .object(let artifact)? = fields["artifact"], Self.validArtifact(artifact),
              let observed = Self.date(fields["observed_at"]), let expires = Self.date(fields["expires_at"]),
              expires > observed, expires.timeIntervalSince(observed) <= 15 else { throw StudioControllerError.invalidResponse }
        self.fields = fields
    }
    init(from decoder: Decoder) throws { try self.init(fields: decoder.singleValueContainer().decode([String: StudioControllerValue].self)) }
    func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(fields) }
    var readinessID: UUID { Self.uuid(fields["readiness_id"])! }
    var clientInstanceID: UUID { Self.uuid(fields["client_instance_id"])! }
    var stageRequestID: UUID { Self.uuid(fields["stage_request_id"])! }
    var observedAt: Date { Self.date(fields["observed_at"])! }
    var expiresAt: Date { Self.date(fields["expires_at"])! }
    var artifact: [String: StudioControllerValue] { if case .object(let value)? = fields["artifact"] { return value }; return [:] }
    var reference: StudioControllerPrintReviewReference { if case .object(let value)? = fields["print_review"] { return Self.reference(value)! }; fatalError() }
    func isFresh(at now: Date) -> Bool {
        fields["qualified"] == .bool(true) && (-5..<15).contains(now.timeIntervalSince(observedAt)) && now < expiresAt
    }
    func matches(_ intent: StudioControllerPrintReviewIntent, review: StudioControllerPrintReview, stageRequestID: UUID, clientInstanceID: UUID) -> Bool {
        review.matches(intent) && review.reference == reference && (review.pairedClientID == nil || review.pairedClientID == clientInstanceID) &&
            self.clientInstanceID == clientInstanceID && self.stageRequestID == stageRequestID &&
            Self.uuid(fields["controller_id"]) == intent.controller_id && Self.uuid(fields["session_id"]) == intent.session_id &&
            fields["printer_id"] == .string(intent.printer_id) && Self.uuid(artifact["artifact_id"]) == intent.artifact_id &&
            artifact["sha256"] == intent.parameters["artifact_sha256"] && artifact["byte_count"] == intent.parameters["artifact_byte_count"] &&
            artifact["plate_index"] == intent.parameters["plate_index"] && artifact["project_revision"] == intent.parameters["project_revision"] &&
            expiresAt <= review.expiresAt
    }
    fileprivate static func uuid(_ value: StudioControllerValue?) -> UUID? {
        if case .string(let value)? = value { return UUID(uuidString: value) }; return nil
    }
    fileprivate static func date(_ value: StudioControllerValue?) -> Date? {
        if case .string(let value)? = value { return StudioControllerReviewValidation.observationDate(value) }; return nil
    }
    fileprivate static func reference(_ fields: [String: StudioControllerValue]) -> StudioControllerPrintReviewReference? {
        guard Set(fields.keys) == ["schema_version", "review_id", "review_sha256"], fields["schema_version"] == .integer(1),
              let id = uuid(fields["review_id"]), case .string(let digest)? = fields["review_sha256"],
              StudioControllerReviewValidation.digest(digest) else { return nil }
        return .init(reviewID: id, sha256: digest)
    }
    fileprivate static func validArtifact(_ value: [String: StudioControllerValue]) -> Bool {
        guard Set(value.keys) == ["artifact_id", "sha256", "byte_count", "plate_index", "project_revision"], uuid(value["artifact_id"]) != nil else { return false }
        return StudioControllerPrintReviewIntent.validParameters(["artifact_sha256": value["sha256"]!, "artifact_byte_count": value["byte_count"]!,
            "plate_index": value["plate_index"]!, "project_revision": value["project_revision"]!])
    }
}

/// Local persistence only. No extra fields are added to the print POST.
struct StudioControllerPrintConfirmationBinding: Codable, Equatable, Sendable {
    let readiness: StudioControllerSupervisedPrintReadiness
    let review: StudioControllerPrintReview
    func matches(_ request: StudioControllerRequest) -> Bool {
        guard request.hasFrozenPrintReference, request.mode == nil, request.dispatch_authorization == nil, let artifactID = request.artifact_id,
              case .string(let digest)? = review.artifact["sha256"],
              case .integer(let bytes)? = review.artifact["byte_count"],
              case .integer(let plate)? = review.artifact["plate_index"],
              let intent = try? StudioControllerPrintReviewIntent(controllerID: request.controller_id, sessionID: request.session_id,
                printerID: request.printer_id, artifact: .init(artifact_id: artifactID, sha256: digest, byte_count: bytes),
                plateIndex: Int(plate), projectRevision: review.projectRevision)
        else { return false }
        return request.parameters == intent.parameters && request.print_review == review.reference &&
            readiness.matches(intent, review: review, stageRequestID: readiness.stageRequestID, clientInstanceID: readiness.clientInstanceID)
    }
}

extension StudioControllerJob {
    /// Correlated task start only. A successful upload or bare Send enum is
    /// never printer acceptance, and task start never means print completion.
    func hasValidSupervisedPrintOutcome(for request: StudioControllerRequest, confirmation: StudioControllerPrintConfirmationBinding?) -> Bool {
        typealias Validation = StudioControllerSupervisedPrintReadiness
        guard kind == .print, matches(request), request.hasFrozenPrintReference, request.mode == nil, request.dispatch_authorization == nil,
              case .object(let result)? = effectivePrintResult, Set(result.keys) == ["evidence", "details"],
              case .string(let evidence)? = result["evidence"], case .object(let details)? = result["details"],
              Set(details.keys).subtracting(["task_baseline"]) == ["schema_version", "job_id", "readiness_id", "client_instance_id", "controller_id", "session_id",
                "stage_request_id", "print_review", "artifact", "printer_id", "serial_sha256", "adapter", "process_id", "process_started_at",
                "send_attempted", "send_attempted_at", "observed_at", "outcome"], details["schema_version"] == .integer(1),
              Validation.uuid(details["job_id"]) == request.id,
              Validation.uuid(details["controller_id"]) == request.controller_id, Validation.uuid(details["session_id"]) == request.session_id,
              let readinessID = Validation.uuid(details["readiness_id"]), let clientID = Validation.uuid(details["client_instance_id"]),
              let stageID = Validation.uuid(details["stage_request_id"]), details["printer_id"] == .string(request.printer_id),
              case .object(let ref)? = details["print_review"], Validation.reference(ref) == request.print_review,
              case .object(let artifact)? = details["artifact"], Validation.validArtifact(artifact), Validation.uuid(artifact["artifact_id"]) == request.artifact_id,
              artifact["sha256"] == request.parameters["artifact_sha256"], artifact["byte_count"] == request.parameters["artifact_byte_count"],
              artifact["plate_index"] == request.parameters["plate_index"], artifact["project_revision"] == request.parameters["project_revision"],
              case .string(let serial)? = details["serial_sha256"], StudioControllerReviewValidation.digest(serial),
              case .object(let adapter)? = details["adapter"], Set(adapter.keys) == ["id", "version"],
              adapter.values.allSatisfy({ if case .string(let value) = $0 { return StudioControllerReviewValidation.text(value) }; return false }),
              case .integer(let process)? = details["process_id"], (1...Int64(Int32.max)).contains(process),
              case .bool(let attempted)? = details["send_attempted"], let observed = Validation.date(details["observed_at"]),
              observed >= created_at.addingTimeInterval(-5), observed <= expires_at.addingTimeInterval(5),
              case .object(let outcome)? = details["outcome"], Set(outcome.keys) == ["kind", "staged_filename", "task_state", "correlation_id"],
              outcome["staged_filename"] == .string("stage-" + stageID.uuidString.lowercased() + ".gcode.3mf") else { return false }
        let started: Double
        switch details["process_started_at"] {
        case .number(let value)?: started = value
        case .integer(let value)?: started = Double(value)
        default: return false
        }
        guard started.isFinite, started > 0, started <= observed.timeIntervalSince1970 else { return false }
        let sentAt = Validation.date(details["send_attempted_at"])
        if attempted {
            guard let sentAt, sentAt >= created_at.addingTimeInterval(-5), sentAt <= observed else { return false }
        } else if details["send_attempted_at"] != .null { return false }
        if let confirmation {
            guard confirmation.matches(request), confirmation.readiness.readinessID == readinessID,
                  confirmation.readiness.clientInstanceID == clientID, confirmation.readiness.stageRequestID == stageID,
                  case .string(let actualSerial)? = confirmation.review.target["serial"],
                  serial == StudioControllerConfiguration.sha256(Data(actualSerial.utf8)),
                  adapter["id"] == confirmation.review.adapter["id"], adapter["version"] == confirmation.review.adapter["version"] else { return false }
            if let sentAt, sentAt > confirmation.readiness.expiresAt { return false }
        }
        guard StudioControllerPrintReceipt.validBaseline(details["task_baseline"], details: details) else { return false }
        switch state {
        case .succeeded: return false // Task transitions are separate append-only receipts.
        case .uncertain:
            return evidence == "print_dispatch_observed" && attempted && outcome["kind"] == .string("send_outcome_unknown") &&
                outcome["task_state"] == .null && outcome["correlation_id"] == .null
        case .failed:
            return evidence == "print_dispatch_observed" && !attempted && outcome["kind"] == .string("not_sent") &&
                outcome["task_state"] == .null && outcome["correlation_id"] == .null
        default: return false
        }
    }
}

/// All mutating parameters are constructed here. No arbitrary G-code or URLs.
enum StudioControllerIntent: Equatable, Sendable {
    case refreshStatus
    case jog(axis: String, distance: Int)
    case home
    case dryStart(amsID: String, temperature: Int, minutes: Int)
    case dryStop(amsID: String)

    var kind: StudioControllerCommand {
        switch self {
        case .refreshStatus: return .refreshStatus
        case .jog: return .jog
        case .home: return .home
        case .dryStart: return .amsDryStart
        case .dryStop: return .amsDryStop
        }
    }
    func parameters() throws -> [String: StudioControllerValue] {
        switch self {
        case .refreshStatus: return [:]
        case .home: return ["axes": .array([.string("x"), .string("y"), .string("z")])]
        case .jog(let axis, let distance):
            guard ["x", "y", "z"].contains(axis), [-10, -1, 1, 10].contains(distance) else { throw StudioControllerError.invalidIntent }
            return ["axis": .string(axis), "distance_mm": .integer(Int64(distance))]
        case .dryStart(let id, let temperature, let minutes):
            guard validAMSID(id), (40...70).contains(temperature), (30...1440).contains(minutes) else { throw StudioControllerError.invalidIntent }
            return ["ams_id": .string(id), "temperature_c": .integer(Int64(temperature)), "duration_minutes": .integer(Int64(minutes))]
        case .dryStop(let id):
            guard validAMSID(id) else { throw StudioControllerError.invalidIntent }
            return ["ams_id": .string(id)]
        }
    }
    private func validAMSID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
    }
}

enum StudioControllerError: LocalizedError, Equatable {
    case invalidConfiguration, invalidCertificate, credentialsUnavailable, invalidResponse, incompatibleAPI
    case printStoppedNotObserved, printHistoryNeedsReview
    case unavailable, denied, rejected, notFound, invalidIntent, staleStatus, busy, changedArtifact, unresolvedAttempt, printUnqualified, staleReview, printConfirmationNeedsReview
    var errorDescription: String? {
        switch self {
        case .printStoppedNotObserved: return "Connect has not yet reported the previous job stopped. Check the printer or Handy, then check this job again."
        case .printHistoryNeedsReview: return "The previous print needs review before a new one can start. Open Print progress and check its outcome."
        case .invalidConfiguration: return "Enter your computer's HTTPS address, its certificate and the certificate's SHA-256 fingerprint."
        case .invalidCertificate: return "Your computer's certificate, fingerprint, hostname or validity dates could not be verified."
        case .credentialsUnavailable: return "Unlock the iPad or enter your computer's token again."
        case .invalidResponse: return "Your computer returned an answer Polyform Slicer could not use."
        case .incompatibleAPI: return "Polyform Slicer and Polyform Slicer Companion are on versions that don't work together."
        case .unavailable: return "Your computer could not be reached. Refresh to check its status."
        case .denied: return "Your computer rejected the pairing. Check its token."
        case .rejected: return "Your computer rejected the request. Refresh its status and the printer's."
        case .notFound: return "Your computer has no record of this job. Its outcome is unknown."
        case .invalidIntent: return "The requested action is outside the supported limits."
        case .staleStatus: return "Refresh your computer's and the printer's status before sending a command."
        case .busy: return "Wait for your computer to finish what it is doing."
        case .changedArtifact: return "The package or uploaded bytes no longer match the verified slice. Slice again."
        case .printUnqualified: return "Print requires this app's enrollment and a separate owner authorization for the exact saved review. Review alone does not start a print."
        case .staleReview: return "The print review no longer matches this package, session, or fresh observation. Create a new review."
        case .printConfirmationNeedsReview: return "Print confirmation could not be completed. Review the prepared package again before printing."
        case .unresolvedAttempt: return "Resolve the previous command before sending another. An unknown outcome is never retried automatically."
        }
    }
}

enum StudioControllerCoding {
    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = f.date(from: text) { return date }
            f.formatOptions = [.withInternetDateTime]
            guard let date = f.date(from: text) else { throw StudioControllerError.invalidResponse }
            return date
        }
        return d
    }
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; e.dateEncodingStrategy = .iso8601; return e
    }
}

/// The controller digest is an opaque immutable binding, not a client signature.
struct StudioControllerPrintReviewReference: Codable, Equatable, Sendable {
    let schema_version: Int
    let review_id: UUID
    let review_sha256: String
    init(reviewID: UUID, sha256: String) {
        schema_version = 1; review_id = reviewID; review_sha256 = sha256
    }
    var isValid: Bool { schema_version == 1 && StudioControllerReviewValidation.digest(review_sha256) }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(schema_version, forKey: .schema_version)
        try c.encode(review_id.uuidString.lowercased(), forKey: .review_id)
        try c.encode(review_sha256, forKey: .review_sha256)
    }
    private enum Keys: String, CodingKey { case schema_version, review_id, review_sha256 }
}

struct StudioControllerPrintReviewContract: Decodable, Sendable {
    let schema_version: Int
    let review_supported: Bool
    let dispatch_qualified: Bool
    let acceptance_qualified: Bool
}

/// One conditional execution permission. It contains no hardware observation,
/// qualification, Cloud state or idle assertion.
struct StudioControllerDispatchAuthorizationReference: Codable, Equatable, Sendable {
    let schema_version: Int
    let authorization_id: UUID
    init(authorizationID: UUID) { schema_version = 1; authorization_id = authorizationID }
    var isValid: Bool { schema_version == 1 }
    init(from decoder: Decoder) throws {
        let fields = try decoder.singleValueContainer().decode([String: StudioControllerValue].self)
        guard Set(fields.keys) == ["schema_version", "authorization_id"], fields["schema_version"] == .integer(1),
              let id = StudioControllerSupervisedPrintReadiness.uuid(fields["authorization_id"]) else { throw StudioControllerError.invalidResponse }
        schema_version = 1; authorization_id = id
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(["schema_version": StudioControllerValue.integer(1), "authorization_id": .string(authorization_id.uuidString.lowercased())])
    }
}

struct StudioControllerDispatchAuthorization: Codable, Equatable, Sendable {
    let fields: [String: StudioControllerValue]
    init(fields: [String: StudioControllerValue]) throws {
        typealias V = StudioControllerSupervisedPrintReadiness
        let required: Set<String> = ["schema_version", "source", "authorization_id", "readiness_id", "client_instance_id",
            "controller_id", "session_id", "printer_id", "stage_request_id", "print_review", "artifact", "issued_at",
            "admission_expires_at", "owner_expires_at", "review_expires_at"]
        let paired = fields["schema_version"] == .integer(2)
        guard Set(fields.keys) == (paired ? required.union(["intended_request_id"]) : required),
              paired ? (fields["source"] == .string("paired_native_dispatch_authorization") && V.uuid(fields["intended_request_id"]) != nil) :
                  (fields["schema_version"] == .integer(1) && fields["source"] == .string("owner_supervised_dispatch_authorization")),
              ["authorization_id", "readiness_id", "client_instance_id", "controller_id", "session_id", "stage_request_id"].allSatisfy({ V.uuid(fields[$0]) != nil }),
              case .string(let printer)? = fields["printer_id"], StudioControllerReviewValidation.text(printer),
              case .object(let ref)? = fields["print_review"], V.reference(ref) != nil,
              case .object(let artifact)? = fields["artifact"], V.validArtifact(artifact),
              let issued = V.date(fields["issued_at"]), let admission = V.date(fields["admission_expires_at"]),
              let owner = V.date(fields["owner_expires_at"]), let review = V.date(fields["review_expires_at"]),
              issued < admission, admission <= issued.addingTimeInterval(15), admission <= owner, admission <= review
        else { throw StudioControllerError.invalidResponse }
        self.fields = fields
    }
    init(from decoder: Decoder) throws { try self.init(fields: decoder.singleValueContainer().decode([String: StudioControllerValue].self)) }
    func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(fields) }
    var intendedRequestID: UUID? { StudioControllerSupervisedPrintReadiness.uuid(fields["intended_request_id"]) }
    var authorizationID: UUID { StudioControllerSupervisedPrintReadiness.uuid(fields["authorization_id"])! }
    var readinessID: UUID { StudioControllerSupervisedPrintReadiness.uuid(fields["readiness_id"])! }
    var clientInstanceID: UUID { StudioControllerSupervisedPrintReadiness.uuid(fields["client_instance_id"])! }
    var stageRequestID: UUID { StudioControllerSupervisedPrintReadiness.uuid(fields["stage_request_id"])! }
    var issuedAt: Date { StudioControllerSupervisedPrintReadiness.date(fields["issued_at"])! }
    var admissionExpiresAt: Date { StudioControllerSupervisedPrintReadiness.date(fields["admission_expires_at"])! }
    var ownerExpiresAt: Date { StudioControllerSupervisedPrintReadiness.date(fields["owner_expires_at"])! }
    var reviewExpiresAt: Date { StudioControllerSupervisedPrintReadiness.date(fields["review_expires_at"])! }
    var reference: StudioControllerDispatchAuthorizationReference { .init(authorizationID: authorizationID) }
    var printReviewReference: StudioControllerPrintReviewReference {
        if case .object(let value)? = fields["print_review"] { return StudioControllerSupervisedPrintReadiness.reference(value)! }; fatalError()
    }
    var artifact: [String: StudioControllerValue] { if case .object(let value)? = fields["artifact"] { return value }; return [:] }
    /// Admission only. The helper must make a separate fresh guarded observation
    /// within its server-issued execution permission before any physical input.
    func isAdmissible(at now: Date) -> Bool {
        (-5..<15).contains(now.timeIntervalSince(issuedAt)) && now < admissionExpiresAt && now < ownerExpiresAt && now < reviewExpiresAt
    }
    func matches(_ intent: StudioControllerPrintReviewIntent, review: StudioControllerPrintReview,
                 stageRequestID: UUID, clientInstanceID: UUID) -> Bool {
        review.matches(intent) && review.reference == printReviewReference && review.artifact == artifact &&
            (review.pairedClientID == nil || review.pairedClientID == clientInstanceID) && self.clientInstanceID == clientInstanceID &&
            self.stageRequestID == stageRequestID &&
            StudioControllerSupervisedPrintReadiness.uuid(fields["controller_id"]) == intent.controller_id &&
            StudioControllerSupervisedPrintReadiness.uuid(fields["session_id"]) == intent.session_id &&
            fields["printer_id"] == .string(intent.printer_id) && fields["review_expires_at"] == review.fields["expires_at"] && issuedAt >= review.createdAt
    }
}

struct StudioControllerPrintAuthorization: Decodable, Equatable, Sendable {
    let review: StudioControllerPrintReview
    let dispatchAuthorization: StudioControllerDispatchAuthorization?
    let authorizationBlocker: String?
    init(review: StudioControllerPrintReview, dispatchAuthorization: StudioControllerDispatchAuthorization?, authorizationBlocker: String?) throws {
        guard (dispatchAuthorization != nil && authorizationBlocker == nil) ||
            (dispatchAuthorization == nil && authorizationBlocker == "owner_supervised_readiness_unavailable") else { throw StudioControllerError.invalidResponse }
        self.review = review; self.dispatchAuthorization = dispatchAuthorization; self.authorizationBlocker = authorizationBlocker
    }
    init(from decoder: Decoder) throws {
        let fields = try decoder.singleValueContainer().decode([String: StudioControllerValue].self)
        guard Set(fields.keys) == ["review", "dispatch_authorization", "authorization_blocker"],
              case .object(let body)? = fields["review"] else { throw StudioControllerError.invalidResponse }
        review = try .init(fields: body)
        switch (fields["dispatch_authorization"], fields["authorization_blocker"]) {
        case (.object(let permission)?, .null?):
            dispatchAuthorization = try .init(fields: permission); authorizationBlocker = nil
        case (.null?, .string("owner_supervised_readiness_unavailable")?):
            dispatchAuthorization = nil; authorizationBlocker = "owner_supervised_readiness_unavailable"
        default: throw StudioControllerError.invalidResponse
        }
    }
}

/// Persist the exact original approval and conditional authorization with the
/// one immutable request. Restart/GET reconciliation cannot mint another grant.
struct StudioControllerGuardedPrintBinding: Codable, Equatable, Sendable {
    let authorization: StudioControllerDispatchAuthorization
    let review: StudioControllerPrintReview
    func matches(_ request: StudioControllerRequest) -> Bool {
        guard request.hasFrozenPrintReference, request.mode == "guarded_dispatch", request.dispatch_authorization == authorization.reference,
              let artifactID = request.artifact_id, case .string(let hash)? = review.artifact["sha256"],
              case .integer(let bytes)? = review.artifact["byte_count"], case .integer(let plate)? = review.artifact["plate_index"],
              let intent = try? StudioControllerPrintReviewIntent(controllerID: request.controller_id, sessionID: request.session_id,
                printerID: request.printer_id, artifact: .init(artifact_id: artifactID, sha256: hash, byte_count: bytes),
                plateIndex: Int(plate), projectRevision: review.projectRevision) else { return false }
        return (authorization.intendedRequestID == nil || authorization.intendedRequestID == request.id) &&
            request.parameters == intent.parameters && request.print_review == review.reference &&
            authorization.matches(intent, review: review, stageRequestID: authorization.stageRequestID, clientInstanceID: authorization.clientInstanceID)
    }
    func frozenPrintRequest(id: UUID, intent: StudioControllerPrintReviewIntent) throws -> StudioControllerRequest {
        guard authorization.intendedRequestID == nil || authorization.intendedRequestID == id,
              authorization.matches(intent, review: review, stageRequestID: authorization.stageRequestID, clientInstanceID: authorization.clientInstanceID)
        else { throw StudioControllerError.staleReview }
        return .init(id: id, kind: .print, controller_id: intent.controller_id, session_id: intent.session_id, printer_id: intent.printer_id,
            parameters: intent.parameters, artifact_id: intent.artifact_id, print_review: review.reference,
            mode: "guarded_dispatch", dispatch_authorization: authorization.reference)
    }
}

extension StudioControllerJob {
    /// Historical controller queue evidence. This proves that the durable
    /// accepted request was never claimed; it is not a hardware observation,
    /// execution permission, or renewal of the consumed approval.
    func hasValidServerDispatchNotStarted(for request: StudioControllerRequest,
                                         binding: StudioControllerGuardedPrintBinding?) -> Bool {
        typealias V = StudioControllerSupervisedPrintReadiness
        guard let binding, binding.matches(request), kind == .print, state == .failed,
              matches(request), case .object(let failure)? = error, Set(failure.keys) == ["code"],
              case .string(let reason)? = failure["code"],
              ["controller_restarted_before_execution", "queue_expired"].contains(reason),
              case .object(let result)? = result, Set(result.keys) == ["evidence", "details"],
              result["evidence"] == .string("server_dispatch_not_started"),
              case .object(let d)? = result["details"],
              Set(d.keys) == ["schema_version", "mode", "source", "job_id", "controller_id", "session_id",
                "client_instance_id", "readiness_id", "printer_id", "stage_request_id", "print_review",
                "dispatch_authorization", "artifact", "previous_state", "dispatch_started", "reason", "recorded_at"],
              d["schema_version"] == .integer(1), d["mode"] == .string("guarded_dispatch"),
              d["source"] == .string("controller_durable_queue"), V.uuid(d["job_id"]) == request.id,
              V.uuid(d["controller_id"]) == request.controller_id, V.uuid(d["session_id"]) == request.session_id,
              V.uuid(d["client_instance_id"]) == binding.authorization.clientInstanceID,
              V.uuid(d["readiness_id"]) == binding.authorization.readinessID,
              V.uuid(d["stage_request_id"]) == binding.authorization.stageRequestID,
              d["printer_id"] == .string(request.printer_id), d["artifact"] == .object(binding.authorization.artifact),
              case .object(let reviewRef)? = d["print_review"], V.reference(reviewRef) == request.print_review,
              case .object(let authorizationRef)? = d["dispatch_authorization"],
              Set(authorizationRef.keys) == ["schema_version", "authorization_id"],
              authorizationRef["schema_version"] == .integer(1),
              V.uuid(authorizationRef["authorization_id"]) == binding.authorization.authorizationID,
              d["previous_state"] == .string("accepted"), d["dispatch_started"] == .bool(false),
              d["reason"] == .string(reason),
              let recorded = V.date(d["recorded_at"]), recorded >= created_at
        else { return false }
        return true
    }

    /// Version two validates admission identity separately from the internal
    /// execution interval and the oldest actual observation before Send.
    func hasValidGuardedPrintOutcome(for request: StudioControllerRequest, binding: StudioControllerGuardedPrintBinding?) -> Bool {
        typealias V = StudioControllerSupervisedPrintReadiness
        guard let binding, binding.matches(request), kind == .print, matches(request),
              case .object(let result)? = effectivePrintResult, Set(result.keys) == ["evidence", "details"],
              case .string(let evidence)? = result["evidence"], case .object(let d)? = result["details"],
              Set(d.keys).subtracting(["task_baseline"]) == ["schema_version", "mode", "job_id", "readiness_id", "client_instance_id", "controller_id", "session_id",
                "stage_request_id", "print_review", "artifact", "printer_id", "serial_sha256", "adapter", "process_id", "process_started_at",
                "send_attempted", "send_attempted_at", "observed_at", "outcome", "dispatch_authorization", "execution_authorization", "dispatch_observed_at"],
              d["schema_version"] == .integer(2), d["mode"] == .string("guarded_dispatch"), V.uuid(d["job_id"]) == request.id,
              V.uuid(d["controller_id"]) == request.controller_id, V.uuid(d["session_id"]) == request.session_id,
              V.uuid(d["readiness_id"]) == binding.authorization.readinessID, V.uuid(d["client_instance_id"]) == binding.authorization.clientInstanceID,
              V.uuid(d["stage_request_id"]) == binding.authorization.stageRequestID, d["printer_id"] == .string(request.printer_id),
              case .object(let ref)? = d["print_review"], V.reference(ref) == request.print_review,
              d["artifact"] == .object(binding.authorization.artifact),
              case .object(let authRef)? = d["dispatch_authorization"], Set(authRef.keys) == ["schema_version", "authorization_id"],
              authRef["schema_version"] == .integer(1), V.uuid(authRef["authorization_id"]) == binding.authorization.authorizationID,
              case .string(let actualSerial)? = binding.review.target["serial"],
              d["serial_sha256"] == .string(StudioControllerConfiguration.sha256(Data(actualSerial.utf8))),
              d["adapter"] == .object(["id": binding.review.adapter["id"]!, "version": binding.review.adapter["version"]!]),
              case .integer(let pid)? = d["process_id"], (1...Int64(Int32.max)).contains(pid),
              case .bool(let attempted)? = d["send_attempted"], let observed = V.date(d["observed_at"]),
              observed >= created_at.addingTimeInterval(-5), observed <= expires_at.addingTimeInterval(5),
              case .object(let outcome)? = d["outcome"], Set(outcome.keys) == ["kind", "staged_filename", "task_state", "correlation_id"],
              outcome["staged_filename"] == .string("stage-" + binding.authorization.stageRequestID.uuidString.lowercased() + ".gcode.3mf")
        else { return false }
        let started: Double
        switch d["process_started_at"] {
        case .number(let value)?: started = value
        case .integer(let value)?: started = Double(value)
        default: return false
        }
        guard started.isFinite, started > 0, started <= observed.timeIntervalSince1970 else { return false }
        let execution: [String: StudioControllerValue]?
        switch d["execution_authorization"] {
        case .null?: execution = nil
        case .object(let value)?:
            guard Set(value.keys) == ["schema_version", "readiness_id", "original_owner_expires_at", "original_review_expires_at", "issued_at", "execution_expires_at"],
                  value["schema_version"] == .integer(1), V.uuid(value["readiness_id"]) == binding.authorization.readinessID,
                  value["original_owner_expires_at"] == binding.authorization.fields["owner_expires_at"],
                  value["original_review_expires_at"] == binding.authorization.fields["review_expires_at"],
                  let issued = V.date(value["issued_at"]), let expires = V.date(value["execution_expires_at"]),
                  issued >= created_at.addingTimeInterval(-5), issued >= binding.authorization.issuedAt,
                  issued < expires, expires <= issued.addingTimeInterval(25),
                  expires <= binding.authorization.ownerExpiresAt, expires <= binding.authorization.reviewExpiresAt else { return false }
            execution = value
        default: return false
        }
        let source = V.date(d["dispatch_observed_at"])
        if d["dispatch_observed_at"] != .null && source == nil { return false }
        if attempted {
            guard let execution, let source, let sent = V.date(d["send_attempted_at"]), let issued = V.date(execution["issued_at"]),
                  let expires = V.date(execution["execution_expires_at"]), issued <= source, source <= sent,
                  (0..<15).contains(sent.timeIntervalSince(source)), sent < expires, sent < binding.authorization.ownerExpiresAt,
                  sent < binding.authorization.reviewExpiresAt, sent <= observed else { return false }
        } else if d["send_attempted_at"] != .null || (source != nil && source! > observed) { return false }
        if outcome["correlation_id"] != .null {
            guard case .string(let value)? = outcome["correlation_id"], StudioControllerReviewValidation.text(value) else { return false }
        }
        guard StudioControllerPrintReceipt.validBaseline(d["task_baseline"], details: d) else { return false }
        switch state {
        case .succeeded: return false // AX delivery alone cannot establish a start.
        case .uncertain:
            return attempted && evidence == "print_dispatch_observed" && outcome["kind"] == .string("send_outcome_unknown") && outcome["task_state"] == .null
        case .failed:
            return !attempted && evidence == "print_dispatch_observed" && outcome["kind"] == .string("not_sent") &&
                outcome["task_state"] == .null && outcome["correlation_id"] == .null
        default: return false
        }
    }
}

/// Re-observation of the exact approved choices, never a replacement review.
/// A successful metadata check alone supplies no physical authority.
struct StudioControllerPrintReviewRefresh: Decodable, Equatable, Sendable {
    let review: StudioControllerPrintReview
    let supervisedPrint: StudioControllerSupervisedPrintReadiness?
    let readinessBlocker: String?
    init(review: StudioControllerPrintReview, supervisedPrint: StudioControllerSupervisedPrintReadiness?, readinessBlocker: String?) {
        self.review = review; self.supervisedPrint = supervisedPrint; self.readinessBlocker = readinessBlocker
    }
    init(from decoder: Decoder) throws {
        let fields = try decoder.singleValueContainer().decode([String: StudioControllerValue].self)
        guard Set(fields.keys) == ["review", "supervised_print", "readiness_blocker"],
              case .object(let body)? = fields["review"] else { throw StudioControllerError.invalidResponse }
        review = try .init(fields: body)
        switch (fields["supervised_print"], fields["readiness_blocker"]) {
        case (.object(let gate)?, .null?):
            supervisedPrint = try .init(fields: gate); readinessBlocker = nil
        case (.null?, .string("owner_supervised_readiness_unavailable")?):
            supervisedPrint = nil; readinessBlocker = "owner_supervised_readiness_unavailable"
        default: throw StudioControllerError.invalidResponse
        }
    }
}

/// Only intent is supplied by the client. Hardware and qualification are server observations.
struct StudioControllerPrintReviewIntent: Codable, Equatable, Sendable {
    let schema_version: Int
    let controller_id: UUID
    let session_id: UUID
    let printer_id: String
    let artifact_id: UUID
    let parameters: [String: StudioControllerValue]

    init(controllerID: UUID, sessionID: UUID, printerID: String, artifact: StudioControllerArtifact,
         plateIndex: Int, projectRevision: UInt64) throws {
        guard projectRevision <= UInt64(Int64.max), (1...64).contains(plateIndex),
              StudioControllerReviewValidation.text(printerID) else { throw StudioControllerError.invalidIntent }
        schema_version = 1; controller_id = controllerID; session_id = sessionID; printer_id = printerID
        artifact_id = artifact.artifact_id
        parameters = ["plate_index": .integer(Int64(plateIndex)), "artifact_sha256": .string(artifact.sha256),
                      "artifact_byte_count": .integer(artifact.byte_count), "project_revision": .integer(Int64(projectRevision))]
        guard Self.validParameters(parameters) else { throw StudioControllerError.changedArtifact }
    }
    var isValid: Bool {
        schema_version == 1 && StudioControllerReviewValidation.text(printer_id) && Self.validParameters(parameters)
    }
    static func validParameters(_ p: [String: StudioControllerValue]) -> Bool {
        guard Set(p.keys) == ["plate_index", "artifact_sha256", "artifact_byte_count", "project_revision"],
              case .integer(let plate)? = p["plate_index"], (1...64).contains(plate),
              case .integer(let count)? = p["artifact_byte_count"], (1...1_073_741_824).contains(count),
              case .integer(let revision)? = p["project_revision"], revision >= 0,
              case .string(let hash)? = p["artifact_sha256"], StudioControllerReviewValidation.digest(hash) else { return false }
        return true
    }
}

/// Keep explicit nulls and wire timestamp strings unchanged through persistence.
/// Decoding validates the entire versioned shape; no missing hardware facts are filled in.
struct StudioControllerPrintReview: Codable, Equatable, Sendable {
    let fields: [String: StudioControllerValue]

    init(fields: [String: StudioControllerValue]) throws {
        try StudioControllerReviewValidation.validate(fields); self.fields = fields
    }
    init(from decoder: Decoder) throws {
        try self.init(fields: decoder.singleValueContainer().decode([String: StudioControllerValue].self))
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer(); try c.encode(fields)
    }
    var reviewID: UUID { UUID(uuidString: string("review_id"))! }
    var reference: StudioControllerPrintReviewReference { .init(reviewID: reviewID, sha256: string("review_sha256")) }
    var controllerID: UUID { UUID(uuidString: string("controller_id"))! }
    var sessionID: UUID { UUID(uuidString: string("session_id"))! }
    var pairedClientID: UUID? { Self.uuid(fields["paired_client_id"]) }
    var adapter: [String: StudioControllerValue] { object("adapter") }
    var target: [String: StudioControllerValue] { object("target") }
    var artifact: [String: StudioControllerValue] { object("artifact") }
    var options: [String: StudioControllerValue] { object("options") }
    var observation: [String: StudioControllerValue] { object("observation") }
    var mapping: [[String: StudioControllerValue]] {
        guard case .array(let values) = fields["mapping"] else { return [] }
        return values.compactMap { if case .object(let o) = $0 { return o }; return nil }
    }
    var blockers: [String] {
        guard case .array(let values) = fields["blockers"] else { return [] }
        return values.compactMap { if case .string(let s) = $0 { return s }; return nil }
    }
    var createdAt: Date { StudioControllerReviewValidation.date(string("created_at"))! }
    var expiresAt: Date { StudioControllerReviewValidation.date(string("expires_at"))! }
    var projectRevision: UInt64 {
        guard case .integer(let value) = artifact["project_revision"] else { return 0 }; return UInt64(value)
    }
    func matches(_ intent: StudioControllerPrintReviewIntent) -> Bool {
        intent.isValid && controllerID == intent.controller_id && sessionID == intent.session_id
            && target["printer_id"] == .string(intent.printer_id)
            && Self.uuid(artifact["artifact_id"]) == intent.artifact_id
            && artifact["sha256"] == intent.parameters["artifact_sha256"]
            && artifact["byte_count"] == intent.parameters["artifact_byte_count"]
            && artifact["plate_index"] == intent.parameters["plate_index"]
            && artifact["project_revision"] == intent.parameters["project_revision"]
    }
    /// This checks the controller's declared context only. It cannot qualify live hardware or Print.
    func hasFreshDeclaredContext(at now: Date) -> Bool {
        guard blockers.isEmpty, pairedClientID != nil, now < expiresAt,
              (-5...120).contains(now.timeIntervalSince(createdAt)),
              adapter.values.allSatisfy({ $0 != .null }), target.values.allSatisfy({ $0 != .null }),
              options.values.allSatisfy({ $0 != .null && $0 != .string("unknown") }),
              !mapping.isEmpty, observation["qualified"] == .bool(true),
              observation["freshness_method"] != .string("unqualified"),
              ["id", "source", "receipt_id"].allSatisfy({ observation[$0] != .null }),
              let observed = Self.moment(observation["observed_at"]),
              (-5..<15).contains(now.timeIntervalSince(observed)) else { return false }
        if observation["freshness_method"] == .string("vendor_report") {
            guard let report = Self.moment(observation["source_reported_at"]),
                  (-5..<15).contains(now.timeIntervalSince(report)) else { return false }
        }
        for m in mapping {
            guard ["material_type", "nozzle_side", "hotend_identifier", "nozzle_diameter_um", "nozzle_type", "nozzle_generation"].allSatisfy({ m[$0] != .null }) else { return false }
            if options["use_ams"] == .bool(true), !["ams_id", "slot_id", "slot_generation"].allSatisfy({ m[$0] != .null }) { return false }
        }
        return true
    }
    func remainingDeclaredLifetime(at now: Date) -> TimeInterval {
        guard hasFreshDeclaredContext(at: now), let observed = Self.moment(observation["observed_at"]) else { return 0 }
        var deadline = min(expiresAt, min(createdAt.addingTimeInterval(120), observed.addingTimeInterval(15)))
        if observation["freshness_method"] == .string("vendor_report"), let report = Self.moment(observation["source_reported_at"]) {
            deadline = min(deadline, report.addingTimeInterval(15))
        }
        return max(0, deadline.timeIntervalSince(now))
    }
    /// Prepare a future request without submitting it or interpreting acceptance.
    func frozenPrintRequest(id: UUID, intent: StudioControllerPrintReviewIntent) throws -> StudioControllerRequest {
        guard matches(intent) else { throw StudioControllerError.staleReview }
        return .init(id: id, kind: .print, controller_id: intent.controller_id, session_id: intent.session_id,
                     printer_id: intent.printer_id, parameters: intent.parameters, artifact_id: intent.artifact_id,
                     print_review: reference)
    }
    private func string(_ key: String) -> String { if case .string(let s) = fields[key] { return s }; return "" }
    private func object(_ key: String) -> [String: StudioControllerValue] { if case .object(let o) = fields[key] { return o }; return [:] }
    private static func uuid(_ value: StudioControllerValue?) -> UUID? { if case .string(let s) = value { return UUID(uuidString: s) }; return nil }
    private static func moment(_ value: StudioControllerValue?) -> Date? { if case .string(let s) = value { return StudioControllerReviewValidation.observationDate(s) }; return nil }
}

enum StudioControllerReviewValidation {
    static func digest(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func text(_ s: String) -> Bool {
        (1...256).contains(s.utf8.count) && s.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 }
    }
    static func date(_ s: String) -> Date? {
        guard s.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\\.[0-9]{3}Z$", options: .regularExpression) != nil else { return nil }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let d = f.date(from: s), f.string(from: d) == s else { return nil }; return d
    }
    static func observationDate(_ s: String) -> Date? {
        guard s.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})$", options: .regularExpression) != nil else { return nil }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let value = f.date(from: s) { return value }
        f.formatOptions = [.withInternetDateTime]; return f.date(from: s)
    }
    static func validate(_ f: [String: StudioControllerValue]) throws {
        typealias V = StudioControllerValue
        func reject() throws { throw StudioControllerError.invalidResponse }
        func exact(_ value: V?, _ keys: Set<String>) throws -> [String: V] {
            guard case .object(let o) = value, Set(o.keys) == keys else { throw StudioControllerError.invalidResponse }; return o
        }
        func string(_ v: V?, nullable: Bool = false, choices: Set<String>? = nil) throws {
            if nullable, v == .null { return }
            guard case .string(let s) = v, text(s), choices == nil || choices!.contains(s) else { throw StudioControllerError.invalidResponse }
        }
        func uuid(_ v: V?, nullable: Bool = false) throws {
            if nullable, v == .null { return }
            guard case .string(let s) = v, let id = UUID(uuidString: s), id.uuidString.lowercased() == s else { throw StudioControllerError.invalidResponse }
        }
        func moment(_ v: V?, nullable: Bool = false, canonical: Bool = true) throws {
            if nullable, v == .null { return }
            guard case .string(let s) = v, (canonical ? date(s) : observationDate(s)) != nil else { throw StudioControllerError.invalidResponse }
        }
        func integer(_ v: V?, _ bounds: ClosedRange<Int64>, nullable: Bool = false) throws -> Int64? {
            if nullable, v == .null { return nil }
            guard case .integer(let n) = v, bounds.contains(n) else { throw StudioControllerError.invalidResponse }; return n
        }
        guard Set(f.keys) == ["schema_version", "review_id", "review_sha256", "controller_id", "session_id", "paired_client_id", "adapter", "target", "artifact", "mapping", "options", "observation", "created_at", "expires_at", "blockers"], f["schema_version"] == .integer(1),
              case .string(let hash) = f["review_sha256"], digest(hash) else { try reject(); return }
        for key in ["review_id", "controller_id", "session_id"] { try uuid(f[key]) }
        try uuid(f["paired_client_id"], nullable: true)
        try moment(f["created_at"]); try moment(f["expires_at"])
        guard case .string(let c) = f["created_at"], case .string(let e) = f["expires_at"],
              let created = date(c), let expires = date(e), (0...120).contains(expires.timeIntervalSince(created)) else { try reject(); return }
        let adapter = try exact(f["adapter"], ["id", "version", "session_generation"])
        try string(adapter["id"], nullable: true); try string(adapter["version"], nullable: true); try uuid(adapter["session_generation"], nullable: true)
        let target = try exact(f["target"], ["printer_id", "serial", "model", "firmware", "selection_generation", "hardware_generation"])
        try string(target["printer_id"])
        for key in ["serial", "model", "firmware"] { try string(target[key], nullable: true) }
        for key in ["selection_generation", "hardware_generation"] { try uuid(target[key], nullable: true) }
        let artifact = try exact(f["artifact"], ["artifact_id", "sha256", "byte_count", "plate_index", "project_revision"])
        try uuid(artifact["artifact_id"])
        guard case .string(let h) = artifact["sha256"], digest(h) else { try reject(); return }
        _ = try integer(artifact["byte_count"], 1...1_073_741_824); _ = try integer(artifact["plate_index"], 1...64)
        _ = try integer(artifact["project_revision"], 0...Int64.max)
        let options = try exact(f["options"], ["plate_surface", "bed_leveling", "flow_calibration", "nozzle_offset_calibration", "timelapse", "use_ams"])
        try string(options["plate_surface"], nullable: true)
        for key in ["bed_leveling", "flow_calibration", "nozzle_offset_calibration"] { try string(options[key], choices: ["auto", "on", "off", "unknown"]) }
        for key in ["timelapse", "use_ams"] {
            if case .bool = options[key] { } else if options[key] != .null { try reject() }
        }
        let observation = try exact(f["observation"], ["id", "observed_at", "source_reported_at", "source", "qualified", "freshness_method", "receipt_id"])
        try uuid(observation["id"], nullable: true); try uuid(observation["receipt_id"], nullable: true)
        try moment(observation["observed_at"], nullable: true, canonical: false); try moment(observation["source_reported_at"], nullable: true, canonical: false)
        try string(observation["source"], nullable: true)
        guard case .bool = observation["qualified"] else { try reject(); return }
        try string(observation["freshness_method"], choices: ["unqualified", "vendor_report", "qualified_live_ui"])
        guard case .array(let mappings) = f["mapping"], mappings.count <= 64 else { try reject(); return }
        var previous: Int64 = -1
        for value in mappings {
            let m = try exact(value, ["filament_index", "project_filament_group", "ams_id", "slot_id", "material_type", "slot_generation", "nozzle_side", "hotend_identifier", "rack_id", "nozzle_diameter_um", "nozzle_type", "nozzle_generation"])
            let index = try integer(m["filament_index"], 0...63)!
            guard index > previous, m["project_filament_group"] == .integer(index + 1) else { try reject(); return }; previous = index
            for key in ["ams_id", "slot_id", "material_type", "rack_id", "nozzle_type"] { try string(m[key], nullable: true) }
            for key in ["slot_generation", "nozzle_generation"] { try uuid(m[key], nullable: true) }
            try string(m["nozzle_side"], nullable: true, choices: ["right", "left"])
            try string(m["hotend_identifier"], nullable: true, choices: ["R", "L"])
            guard (m["nozzle_side"] == .string("right") && m["hotend_identifier"] == .string("R"))
                    || (m["nozzle_side"] == .string("left") && m["hotend_identifier"] == .string("L"))
                    || (m["nozzle_side"] == .null && m["hotend_identifier"] == .null) else { try reject(); return }
            _ = try integer(m["nozzle_diameter_um"], 100...2000, nullable: true)
        }
        guard case .array(let codes) = f["blockers"], codes.count <= 32 else { try reject(); return }
        let strings = try codes.map { value -> String in
            guard case .string(let code) = value, code.range(of: "^[a-z][a-z0-9_]{0,63}$", options: .regularExpression) != nil else { throw StudioControllerError.invalidResponse }; return code
        }
        guard strings == Array(Set(strings)).sorted() else { try reject(); return }
        guard try StudioControllerCoding.encoder().encode(f).count <= 32_768 else { try reject(); return }
    }
}

/// Public Studio indicator only; no physical illumination or printer acknowledgement claim.
struct StudioControllerChamberLight: Decodable, Equatable, Sendable {
    let schema_version: Int
    let printer_id: String
    let state: String
    let observed_at: Date
    let process_id: Int
    let window_id: Int
    let selected_printer_label_verified: Bool
    let online_verified: Bool
    let name: String?
    init(schema_version: Int, printer_id: String, state: String, observed_at: Date, process_id: Int, window_id: Int,
         selected_printer_label_verified: Bool, online_verified: Bool, name: String? = nil) {
        self.schema_version = schema_version; self.printer_id = printer_id; self.state = state; self.observed_at = observed_at
        self.process_id = process_id; self.window_id = window_id; self.selected_printer_label_verified = selected_printer_label_verified
        self.online_verified = online_verified; self.name = name
    }
    var verifiedName: String? {
        guard isValid, let name, !name.isEmpty, name.utf8.count <= 128,
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return name
    }
    var isValid: Bool {
        schema_version == 1 && !printer_id.isEmpty && printer_id.utf8.count <= 128 && ["on", "off"].contains(state)
            && observed_at.timeIntervalSince1970.isFinite && process_id > 0 && window_id > 0
            && selected_printer_label_verified && online_verified
    }
}

extension StudioControllerJob {
    func hasValidLampOutcome(for request: StudioControllerRequest) -> Bool {
        guard kind == .setChamberLight, matches(request), artifact_id == nil,
              request.print_review == nil, request.mode == nil, request.dispatch_authorization == nil,
              Set(request.parameters.keys) == ["on"], case .bool(let on)? = request.parameters["on"],
              case .object(let result)? = result, Set(result.keys) == ["evidence", "details"],
              case .string("chamber_light_observed")? = result["evidence"], case .object(let d)? = result["details"],
              Set(d.keys) == ["schema_version", "job_id", "printer_id", "desired_state", "initial_state", "state", "observed_at",
                "process_id", "window_id", "input_attempted", "outcome", "selected_printer_label_verified", "online_verified"],
              d["schema_version"] == .integer(1), case .string(let job)? = d["job_id"], UUID(uuidString: job) == id,
              d["printer_id"] == .string(printer_id), d["desired_state"] == .string(on ? "on" : "off"),
              case .string(let first)? = d["initial_state"], ["on", "off"].contains(first),
              case .integer(let pid)? = d["process_id"], pid > 0, case .integer(let wid)? = d["window_id"], wid > 0,
              d["selected_printer_label_verified"] == .bool(true), d["online_verified"] == .bool(true),
              case .bool(let input)? = d["input_attempted"], case .string(let outcome)? = d["outcome"] else { return false }
        if state == .uncertain {
            return input && outcome == "unknown" && (d["state"] == nil || d["state"] == .null)
                && (d["observed_at"] == nil || d["observed_at"] == .null)
        }
        guard state == .succeeded, d["state"] == .string(on ? "on" : "off"),
              case .string(let timestamp)? = d["observed_at"], let observed = StudioControllerReviewValidation.observationDate(timestamp),
              observed >= created_at.addingTimeInterval(-5), observed <= expires_at,
              (input ? outcome == "state_observed" && first != (on ? "on" : "off") : outcome == "already_desired" && first == (on ? "on" : "off"))
        else { return false }
        return true
    }
}


/// Separate metadata proof: the prior Lamp input remains unconfirmed.
struct StudioControllerLampAcknowledgment: Codable, Equatable, Sendable {
    let schema_version: Int
    let job_id: UUID
    let printer_id: String
    let controller_id: UUID
    let session_id: UUID
    let acknowledged_at: Date
    let state: String
    let observed_at: Date
    let process_id: Int
    let window_id: Int
    let source: String
    let prior_outcome: String
    var isValid: Bool {
        let age = acknowledged_at.timeIntervalSince(observed_at)
        return schema_version == 1 && !printer_id.isEmpty && printer_id.utf8.count <= 128
            && ["on", "off"].contains(state) && process_id > 0 && window_id > 0
            && source == "studio_reported_state" && prior_outcome == "unknown"
            && acknowledged_at.timeIntervalSince1970.isFinite && observed_at.timeIntervalSince1970.isFinite
            && age >= -1 && age < 15
    }
    private enum Keys: String, CodingKey, CaseIterable {
        case schema_version, job_id, printer_id, controller_id, session_id, acknowledged_at, state, observed_at,
             process_id, window_id, source, prior_outcome
    }
    init(schema_version: Int = 1, job_id: UUID, printer_id: String, controller_id: UUID, session_id: UUID,
         acknowledged_at: Date, state: String, observed_at: Date, process_id: Int, window_id: Int,
         source: String = "studio_reported_state", prior_outcome: String = "unknown") {
        self.schema_version = schema_version; self.job_id = job_id; self.printer_id = printer_id
        self.controller_id = controller_id; self.session_id = session_id; self.acknowledged_at = acknowledged_at
        self.state = state; self.observed_at = observed_at; self.process_id = process_id; self.window_id = window_id
        self.source = source; self.prior_outcome = prior_outcome
    }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: StudioControllerLampFieldKey.self)
        guard Set(raw.allKeys.map(\.stringValue)) == Set(Keys.allCases.map(\.rawValue)) else { throw StudioControllerError.invalidResponse }
        let c = try decoder.container(keyedBy: Keys.self)
        schema_version = try c.decode(Int.self, forKey: .schema_version); job_id = try c.decode(UUID.self, forKey: .job_id)
        printer_id = try c.decode(String.self, forKey: .printer_id); controller_id = try c.decode(UUID.self, forKey: .controller_id)
        session_id = try c.decode(UUID.self, forKey: .session_id); acknowledged_at = try c.decode(Date.self, forKey: .acknowledged_at)
        state = try c.decode(String.self, forKey: .state); observed_at = try c.decode(Date.self, forKey: .observed_at)
        process_id = try c.decode(Int.self, forKey: .process_id); window_id = try c.decode(Int.self, forKey: .window_id)
        source = try c.decode(String.self, forKey: .source); prior_outcome = try c.decode(String.self, forKey: .prior_outcome)
        guard isValid else { throw StudioControllerError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(schema_version, forKey: .schema_version); try c.encode(job_id, forKey: .job_id)
        try c.encode(printer_id, forKey: .printer_id); try c.encode(controller_id, forKey: .controller_id)
        try c.encode(session_id, forKey: .session_id); try c.encode(state, forKey: .state)
        if encoder.userInfo[StudioControllerLampPersistence.referenceDateKey] as? Bool == true {
            try c.encode(acknowledged_at, forKey: .acknowledged_at)
            try c.encode(observed_at, forKey: .observed_at)
        } else {
            try c.encode(StudioControllerLampPersistence.timestamp(acknowledged_at), forKey: .acknowledged_at)
            try c.encode(StudioControllerLampPersistence.timestamp(observed_at), forKey: .observed_at)
        }
        try c.encode(process_id, forKey: .process_id); try c.encode(window_id, forKey: .window_id)
        try c.encode(source, forKey: .source); try c.encode(prior_outcome, forKey: .prior_outcome)
    }
}
private struct StudioControllerLampFieldKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}
struct StudioControllerLampAcknowledgmentContext: Codable, Equatable, Sendable {
    let controller_id: UUID
    let session_id: UUID
    let printer_id: String
}
struct StudioControllerLampAcknowledgmentResponse: Decodable, Sendable {
    let job: StudioControllerJob
    let chamber_light: StudioControllerChamberLight
    init(job: StudioControllerJob, chamber_light: StudioControllerChamberLight) {
        self.job = job; self.chamber_light = chamber_light
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: StudioControllerLampFieldKey.self)
        guard Set(c.allKeys.map(\.stringValue)) == ["job", "chamber_light"] else { throw StudioControllerError.invalidResponse }
        job = try c.decode(StudioControllerJob.self, forKey: .init(stringValue: "job")!)
        chamber_light = try c.decode(StudioControllerChamberLight.self, forKey: .init(stringValue: "chamber_light")!)
    }
    func matches(id: UUID, context: StudioControllerLampAcknowledgmentContext) -> Bool {
        guard job.id == id, job.kind == .setChamberLight, job.state == .uncertain,
              let proof = job.lamp_acknowledgment, proof.isValid,
              proof.job_id == id, proof.controller_id == context.controller_id, proof.session_id == context.session_id,
              proof.printer_id == context.printer_id, job.printer_id == context.printer_id, chamber_light.isValid,
              chamber_light.printer_id == proof.printer_id, chamber_light.state == proof.state,
              chamber_light.observed_at == proof.observed_at, chamber_light.process_id == proof.process_id,
              chamber_light.window_id == proof.window_id else { return false }
        return true
    }
}
extension StudioControllerJob {
    var withoutLampAcknowledgment: StudioControllerJob {
        .init(id: id, kind: kind, printer_id: printer_id, state: state, artifact_id: artifact_id, parameters: parameters,
              created_at: created_at, expires_at: expires_at, result: result, error: error,
              print_review: print_review, mode: mode, dispatch_authorization: dispatch_authorization)
    }
    func hasValidLampAcknowledgment(for request: StudioControllerRequest, context: StudioControllerLampAcknowledgmentContext) -> Bool {
        guard kind == .setChamberLight, state == .uncertain, matches(request), artifact_id == nil,
              print_review == nil, mode == nil, dispatch_authorization == nil,
              Set(request.parameters.keys) == ["on"], case .bool? = request.parameters["on"],
              let proof = lamp_acknowledgment, proof.isValid, proof.job_id == id, proof.printer_id == printer_id,
              proof.controller_id == request.controller_id, context.controller_id == request.controller_id,
              context.printer_id == printer_id, proof.session_id == context.session_id,
              proof.acknowledged_at >= created_at.addingTimeInterval(-5),
              result == nil || hasValidLampOutcome(for: request) else { return false }
        return true
    }
}
/// A precise private snapshot is retained only for Lamp acknowledgment. Legacy
/// Print/Prepare codecs are untouched; normal .iso8601 saved dates may lose ms.
private enum StudioControllerLampPersistence {
    static let referenceDateKey = CodingUserInfoKey(rawValue: "lampPrivateReferenceDates")!
    static func timestamp(_ date: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }
    static func value<T: Encodable>(_ value: T) throws -> StudioControllerValue {
        // Foundation Date stores this Double. The new private records retain
        // it exactly; normal/public timestamps and legacy codecs stay ISO.
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .deferredToDate; e.userInfo[referenceDateKey] = true
        return try JSONDecoder().decode(StudioControllerValue.self, from: e.encode(value))
    }
    static func decode<T: Decodable>(_ type: T.Type, value: StudioControllerValue) throws -> T {
        let d = StudioControllerCoding.decoder(); d.dateDecodingStrategy = .deferredToDate
        return try d.decode(type, from: JSONEncoder().encode(value))
    }
    static func attempt(_ value: StudioControllerValue) throws -> StudioControllerAttempt {
        try decode(StudioControllerAttempt.self, value: value)
    }
    static func savedRepresentation(_ attempt: StudioControllerAttempt) -> StudioControllerAttempt? {
        try? StudioControllerCoding.decoder().decode(StudioControllerAttempt.self, from: StudioControllerCoding.encoder().encode(attempt))
    }
}
struct StudioControllerLampAcknowledgmentPending: Codable, Equatable, Sendable {
    let originalAttempt: StudioControllerAttempt
    let context: StudioControllerLampAcknowledgmentContext
    var isValid: Bool {
        originalAttempt.request.kind == .setChamberLight && originalAttempt.job?.state == .uncertain
            && originalAttempt.job?.matches(originalAttempt.request) == true
            && context.controller_id == originalAttempt.request.controller_id
            && context.printer_id == originalAttempt.request.printer_id
    }
    func matches(_ attempt: StudioControllerAttempt) -> Bool {
        isValid && (originalAttempt == attempt || StudioControllerLampPersistence.savedRepresentation(originalAttempt) == attempt)
    }
    private enum Keys: String, CodingKey { case originalAttempt, context }
    init(originalAttempt: StudioControllerAttempt, context: StudioControllerLampAcknowledgmentContext) {
        self.originalAttempt = originalAttempt; self.context = context
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        originalAttempt = try StudioControllerLampPersistence.attempt(c.decode(StudioControllerValue.self, forKey: .originalAttempt))
        context = try c.decode(StudioControllerLampAcknowledgmentContext.self, forKey: .context)
        guard isValid else { throw StudioControllerError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(StudioControllerLampPersistence.value(originalAttempt), forKey: .originalAttempt)
        try c.encode(context, forKey: .context)
    }
}
struct StudioControllerAcknowledgedLampAttempt: Codable, Equatable, Sendable {
    let originalAttempt: StudioControllerAttempt
    let acknowledgment: StudioControllerLampAcknowledgment
    var isValid: Bool {
        guard let job = originalAttempt.job else { return false }
        let withProof = StudioControllerJob(id: job.id, kind: job.kind, printer_id: job.printer_id, state: job.state,
            artifact_id: job.artifact_id, parameters: job.parameters, created_at: job.created_at, expires_at: job.expires_at,
            result: job.result, error: job.error, lamp_acknowledgment: acknowledgment)
        return originalAttempt.printConfirmation == nil && originalAttempt.guardedPrint == nil &&
            withProof.hasValidLampAcknowledgment(for: originalAttempt.request,
                context: .init(controller_id: acknowledgment.controller_id, session_id: acknowledgment.session_id, printer_id: acknowledgment.printer_id))
    }
    private enum Keys: String, CodingKey { case originalAttempt, acknowledgment }
    init(originalAttempt: StudioControllerAttempt, acknowledgment: StudioControllerLampAcknowledgment) {
        self.originalAttempt = originalAttempt; self.acknowledgment = acknowledgment
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        originalAttempt = try StudioControllerLampPersistence.attempt(c.decode(StudioControllerValue.self, forKey: .originalAttempt))
        acknowledgment = try StudioControllerLampPersistence.decode(StudioControllerLampAcknowledgment.self, value: c.decode(StudioControllerValue.self, forKey: .acknowledgment))
        guard isValid else { throw StudioControllerError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(StudioControllerLampPersistence.value(originalAttempt), forKey: .originalAttempt)
        try c.encode(StudioControllerLampPersistence.value(acknowledgment), forKey: .acknowledgment)
    }
}

/// Exact active-task controls use a separate ledger from physical Print starts.
/// No generic button name, movement or protocol payload can enter this contract.
enum StudioControllerTaskAction: String, Codable, CaseIterable, Sendable {
    case pause, resume, stop
    var title: String { switch self { case .pause: "Pause"; case .resume: "Resume"; case .stop: "Stop" } }
    var pendingTitle: String { switch self { case .pause: "Pausing…"; case .resume: "Resuming…"; case .stop: "Stopping…" } }
    var resultState: String { switch self { case .pause: "PAUSE"; case .resume: "RUNNING"; case .stop: "FAILED" } }
    func accepts(_ state: String) -> Bool {
        switch self { case .pause: state == "RUNNING"; case .resume: state == "PAUSE"; case .stop: ["PREPARE", "RUNNING", "PAUSE"].contains(state) }
    }
}

struct StudioControllerTaskObservation: Codable, Equatable, Sendable {
    let fields: [String: StudioControllerValue]
    static let identityKeys: Set<String> = ["printer_id", "serial_sha256", "adapter_session_id", "job_id", "task_id", "filename"]
    init(fields: [String: StudioControllerValue]) throws {
        typealias V = StudioControllerSupervisedPrintReadiness
        let keys = Self.identityKeys.union(["schema_version", "observation_id", "state", "observed_at"])
        guard Set(fields.keys) == keys, fields["schema_version"] == .integer(1),
              V.uuid(fields["observation_id"]) != nil, V.uuid(fields["adapter_session_id"]) != nil,
              case .string(let printer)? = fields["printer_id"], StudioControllerReviewValidation.text(printer),
              case .string(let filename)? = fields["filename"], StudioControllerReviewValidation.text(filename),
              case .string(let hash)? = fields["serial_sha256"], hash.count == 64, hash.allSatisfy({ "0123456789abcdef".contains($0) }),
              case .string(let state)? = fields["state"], ["IDLE", "PREPARE", "RUNNING", "PAUSE", "FINISH", "FAILED"].contains(state),
              V.date(fields["observed_at"]) != nil else { throw StudioControllerError.invalidResponse }
        var hasID = false
        switch fields["job_id"] {
        case .string(let text):
            guard let id = Int64(text), id > 0, String(id) == text else { throw StudioControllerError.invalidResponse }; hasID = true
        case .null?: break
        default: throw StudioControllerError.invalidResponse
        }
        switch fields["task_id"] {
        case .string(let text):
            guard StudioControllerReviewValidation.text(text), text == text.trimmingCharacters(in: .whitespacesAndNewlines),
                  !["unknown", "null", "none"].contains(text.lowercased()),
                  Double(text).map({ $0.isFinite && $0 > 0 }) ?? true else { throw StudioControllerError.invalidResponse }; hasID = true
        case .null?: break
        default: throw StudioControllerError.invalidResponse
        }
        guard hasID else { throw StudioControllerError.invalidResponse }
        self.fields = fields
    }
    init(from decoder: Decoder) throws { try self.init(fields: decoder.singleValueContainer().decode([String: StudioControllerValue].self)) }
    func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(fields) }
    var target: [String: StudioControllerValue] { fields.filter { Self.identityKeys.contains($0.key) } }
    func matchesLAN(_ task: StudioPrinterTaskIdentity) -> Bool {
        fields["serial_sha256"] == .string(task.printerSerialSHA256) &&
            fields["job_id"] == (task.jobID.map(StudioControllerValue.string) ?? .null) &&
            fields["task_id"] == (task.taskID.map(StudioControllerValue.string) ?? .null) && filename == task.filename
    }
    var state: String { if case .string(let s)? = fields["state"] { return s }; return "" }
    var filename: String { if case .string(let s)? = fields["filename"] { return s }; return "" }
    var printerID: String { if case .string(let s)? = fields["printer_id"] { return s }; return "" }
    var observedAt: Date { StudioControllerSupervisedPrintReadiness.date(fields["observed_at"])! }
}

struct StudioControllerTaskControlSnapshot: Decodable, Sendable {
    let task: StudioControllerTaskObservation
    let capabilities: [String: Bool]
    init(from decoder: Decoder) throws {
        let fields = try decoder.singleValueContainer().decode([String: StudioControllerValue].self)
        guard Set(fields.keys) == ["schema_version", "task", "capabilities"], fields["schema_version"] == .integer(1),
              case .object(let body)? = fields["task"], case .object(let caps)? = fields["capabilities"],
              Set(caps.keys) == Set(StudioControllerTaskAction.allCases.map(\.rawValue)) else { throw StudioControllerError.invalidResponse }
        task = try .init(fields: body)
        var parsed: [String: Bool] = [:]
        for action in StudioControllerTaskAction.allCases {
            guard case .bool(let enabled)? = caps[action.rawValue], !enabled || action.accepts(task.state) else { throw StudioControllerError.invalidResponse }
            parsed[action.rawValue] = enabled
        }
        capabilities = parsed
    }
}

struct StudioControllerTaskControlRequest: Codable, Equatable, Sendable {
    let fields: [String: StudioControllerValue]
    init(fields: [String: StudioControllerValue]) throws {
        typealias V = StudioControllerSupervisedPrintReadiness
        guard Set(fields.keys) == ["schema_version", "id", "controller_id", "session_id", "client_instance_id", "action", "task", "confirmed_at", "stop_confirmed"],
              fields["schema_version"] == .integer(1), ["id", "controller_id", "session_id", "client_instance_id"].allSatisfy({ V.uuid(fields[$0]) != nil }),
              case .string(let rawAction)? = fields["action"], let action = StudioControllerTaskAction(rawValue: rawAction),
              fields["stop_confirmed"] == .bool(action == .stop), V.date(fields["confirmed_at"]) != nil,
              case .object(let target)? = fields["task"], Set(target.keys) == StudioControllerTaskObservation.identityKeys else { throw StudioControllerError.invalidResponse }
        // Reuse exact identity validation without pretending these are new facts.
        var proof = target
        proof.merge(["schema_version": .integer(1), "observation_id": fields["id"]!, "observed_at": fields["confirmed_at"]!,
                     "state": .string("IDLE")]) { _, new in new }
        _ = try StudioControllerTaskObservation(fields: proof)
        self.fields = fields
    }
    init(from decoder: Decoder) throws { try self.init(fields: decoder.singleValueContainer().decode([String: StudioControllerValue].self)) }
    func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(fields) }
    var id: UUID { StudioControllerSupervisedPrintReadiness.uuid(fields["id"])! }
    var action: StudioControllerTaskAction { if case .string(let s)? = fields["action"] { return .init(rawValue: s)! }; fatalError() }
    var target: [String: StudioControllerValue] { if case .object(let v)? = fields["task"] { return v }; return [:] }
}

struct StudioControllerTaskControlJob: Codable, Equatable, Sendable {
    let fields: [String: StudioControllerValue]
    let request: StudioControllerTaskControlRequest
    var state: String { if case .string(let v)? = fields["state"] { return v }; return "" }
    var isTerminal: Bool { state == "succeeded" || state == "failed" }
    init(fields: [String: StudioControllerValue]) throws {
        guard Set(fields.keys) == ["request", "state", "input_started_at", "result", "error"], case .object(let body)? = fields["request"],
              case .string(let state)? = fields["state"], ["accepted", "running", "succeeded", "failed", "uncertain"].contains(state) else { throw StudioControllerError.invalidResponse }
        request = try .init(fields: body)
        let started: Double?
        switch fields["input_started_at"] { case .number(let n)?: started = n; case .integer(let n)?: started = Double(n); case .null?: started = nil; default: throw StudioControllerError.invalidResponse }
        if let started { guard started.isFinite, started > 0 else { throw StudioControllerError.invalidResponse } }
        if state == "succeeded" {
            guard let started, case .object(let result)? = fields["result"] else { throw StudioControllerError.invalidResponse }
            let observed = try StudioControllerTaskObservation(fields: result)
            guard observed.target == request.target, observed.state == request.action.resultState,
                  observed.observedAt.timeIntervalSince1970 > started, fields["error"] == .null else { throw StudioControllerError.invalidResponse }
        } else {
            guard fields["result"] == .null else { throw StudioControllerError.invalidResponse }
            if ["running", "uncertain"].contains(state), started == nil { throw StudioControllerError.invalidResponse }
            if ["accepted", "failed"].contains(state), started != nil { throw StudioControllerError.invalidResponse }
            if case .string(let code)? = fields["error"] { guard StudioControllerReviewValidation.text(code) else { throw StudioControllerError.invalidResponse } }
            else if fields["error"] != .null { throw StudioControllerError.invalidResponse }
        }
        self.fields = fields
    }
    init(from decoder: Decoder) throws { try self.init(fields: decoder.singleValueContainer().decode([String: StudioControllerValue].self)) }
    func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(fields) }
}

struct StudioControllerTaskControlAttempt: Codable, Sendable {
    let request: StudioControllerTaskControlRequest
    var job: StudioControllerTaskControlJob?
    var isUnresolved: Bool { job?.isTerminal != true }
}

/// Public Connect UI evidence. These IDs identify our observations; none is a
/// Bambu task ID, and these records never authorize a printer command.
struct StudioControllerPrintReceipt: Codable, Equatable, Sendable {
    let fields: [String: StudioControllerValue]
    init(from decoder: Decoder) throws { fields = try decoder.singleValueContainer().decode([String: StudioControllerValue].self) }
    init(fields: [String: StudioControllerValue]) { self.fields = fields }
    func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(fields) }
    var receiptID: UUID? { StudioControllerSupervisedPrintReadiness.uuid(fields["receipt_id"]) }
    var clientInstanceID: UUID? { StudioControllerSupervisedPrintReadiness.uuid(fields["client_instance_id"]) }
    var isResolution: Bool { [.string("owner_acknowledged_unknown"), .string("connect_terminal_after_start")].contains(fields["kind"]) }
    var phase: String? {
        guard case .object(let last)? = fields["last"], case .string(let phase)? = last["phase"] else { return nil }; return phase
    }
    var title: String {
        if fields["kind"] == .string("owner_acknowledged_unknown") { return "Previous print acknowledged — original send outcome unknown" }
        switch phase {
        case "printing": return "Print started — reported by Connect"
        case "preparing": return "Printer is preparing — reported by Connect"
        case "paused": return "Print paused — reported by Connect"
        case "finished": return "Print finished — reported by Connect"
        case "failed": return "Print failed — reported by Connect"
        case "cancelled": return "Print canceled — reported by Connect"
        default: return "Print status unavailable"
        }
    }
    static func validSnapshot(_ s: [String: StudioControllerValue]) -> Bool {
        typealias V = StudioControllerSupervisedPrintReadiness
        guard Set(s.keys) == ["schema_version","observation_id","serial_sha256","process_id","process_started_at","observed_at","staged_filename","phase"],
              s["schema_version"] == .integer(1), V.uuid(s["observation_id"]) != nil,
              case .string(let digest)? = s["serial_sha256"], StudioControllerReviewValidation.digest(digest),
              case .integer(let pid)? = s["process_id"], (1...Int64(Int32.max)).contains(pid),
              let date = V.date(s["observed_at"]), let start = number(s["process_started_at"]), start > 0, start <= date.timeIntervalSince1970,
              case .string(let name)? = s["staged_filename"], !name.isEmpty, name.utf8.count <= 192,
              !name.contains("/"), !name.contains("\\"), !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              case .string(let phase)? = s["phase"], ["preparing","printing","paused","finished","failed","cancelled"].contains(phase)
        else { return false }; return true
    }
    static func number(_ v: StudioControllerValue?) -> Double? {
        switch v { case .integer(let i)?: return Double(i); case .number(let n)?: return n.isFinite ? n : nil; default: return nil }
    }
    static func validBaseline(_ value: StudioControllerValue?, details d: [String: StudioControllerValue]) -> Bool {
        guard let value else { return true } // Old unknown outcomes remain readable.
        typealias V = StudioControllerSupervisedPrintReadiness
        guard case .object(let b) = value, validSnapshot(b),
              b["serial_sha256"] == d["serial_sha256"], b["process_id"] == d["process_id"],
              number(b["process_started_at"]) == number(d["process_started_at"]),
              case .string(let phase)? = b["phase"], ["failed","finished","cancelled"].contains(phase),
              case .object(let outcome)? = d["outcome"], b["staged_filename"] != outcome["staged_filename"],
              let time = V.date(b["observed_at"]) else { return false }
        if d["send_attempted"] == .bool(true) {
            guard let sent = V.date(d["send_attempted_at"]), (0...30).contains(sent.timeIntervalSince(time)) else { return false }
        }
        return true
    }
    /// A missing result cannot prove Send. Only an explicit owner receipt may
    /// use the original saved authorization/review as an identity binding.
    func matchesHistoricalBinding(_ job: StudioControllerJob, attempt: StudioControllerAttempt) -> Bool {
        guard matches(job), job.effectivePrintResult == nil,
              fields["kind"] == .string("owner_acknowledged_unknown"),
              let binding = attempt.guardedPrint, attempt.printConfirmation == nil,
              binding.matches(attempt.request), job.matches(attempt.request),
              ["controller_id","client_instance_id","stage_request_id","artifact","print_review"].allSatisfy({ fields[$0] == binding.authorization.fields[$0] }),
              case .string(let serial)? = binding.review.target["serial"],
              case .object(let last)? = fields["last"],
              last["serial_sha256"] == .string(StudioControllerConfiguration.sha256(Data(serial.utf8))) else { return false }
        return true
    }
    private func identityContext(_ job: StudioControllerJob) -> [String: StudioControllerValue]? {
        if case .object(let result)? = job.effectivePrintResult, case .object(let details)? = result["details"] { return details }
        // Structural wire validation only. The store additionally checks this
        // against its persisted original request and guarded review binding.
        typealias V = StudioControllerSupervisedPrintReadiness
        guard job.effectivePrintResult == nil, fields["kind"] == .string("owner_acknowledged_unknown"),
              job.mode == "guarded_dispatch", job.dispatch_authorization?.isValid == true,
              ["controller_id","client_instance_id","stage_request_id"].allSatisfy({ V.uuid(fields[$0]) != nil }),
              case .object(let ref)? = fields["print_review"], V.reference(ref) == job.print_review,
              case .object(let artifact)? = fields["artifact"], V.validArtifact(artifact),
              case .object(let last)? = fields["last"], Self.validSnapshot(last) else { return nil }
        return fields.merging(["serial_sha256":last["serial_sha256"]!]) { _, new in new }
    }
    func matches(_ job: StudioControllerJob) -> Bool {
        typealias V = StudioControllerSupervisedPrintReadiness
        let common: Set<String> = ["schema_version","receipt_id","job_id","controller_id","printer_id","job_fingerprint","stage_request_id","artifact","print_review","client_instance_id","historical_outcome","source","recorded_at","first","last","kind"]
        var specific: Set<String> = fields["kind"] == .string("owner_acknowledged_unknown") ? ["previous_job_stopped","no_retry_confirmed"]
            : fields["kind"] == .string("connect_terminal_after_start") ? ["started_observation"] : ["baseline"]
        if fields["kind"] == .string("connect_task_transition"), fields["initial_start"] != nil { specific.insert("initial_start") }
        guard Set(fields.keys) == common.union(specific),
              fields["schema_version"] == .integer(1), V.uuid(fields["receipt_id"]) != nil,
              job.kind == .print, job.state == .uncertain, V.uuid(fields["job_id"]) == job.id,
              fields["printer_id"] == .string(job.printer_id), fields["source"] == .string("connect_device_ui"),
              fields["historical_outcome"] == .string("unknown"),
              case .string(let hash)? = fields["job_fingerprint"], StudioControllerReviewValidation.digest(hash),
              let d = identityContext(job),
              ["controller_id","client_instance_id","stage_request_id","artifact","print_review"].allSatisfy({ fields[$0] == d[$0] }),
              case .object(let artifact)? = fields["artifact"], V.uuid(artifact["artifact_id"]) == job.artifact_id,
              case .object(let first)? = fields["first"], case .object(let last)? = fields["last"],
              Self.validSnapshot(first), Self.validSnapshot(last),
              first["serial_sha256"] == d["serial_sha256"], last["serial_sha256"] == d["serial_sha256"],
              ["process_id","process_started_at","staged_filename","phase"].allSatisfy({ first[$0] == last[$0] }),
              let stage = V.uuid(fields["stage_request_id"]),
              last["staged_filename"] == .string("stage-" + stage.uuidString.lowercased() + ".gcode.3mf"),
              let recorded = V.date(fields["recorded_at"]), let t1 = V.date(first["observed_at"]), let t2 = V.date(last["observed_at"]),
              t2 >= t1, (0...15).contains(recorded.timeIntervalSince(t2)) else { return false }
        if fields["kind"] == .string("owner_acknowledged_unknown") {
            return fields["previous_job_stopped"] == .bool(true) && fields["no_retry_confirmed"] == .bool(true)
                && ["failed","finished","cancelled"].contains(phase ?? "") && first == last
        }
        if fields["kind"] == .string("connect_terminal_after_start") {
            guard case .object(let start)? = fields["started_observation"], start["kind"] == .string("connect_task_transition"),
                  ["failed","finished","cancelled"].contains(phase ?? ""),
                  first["observation_id"] != last["observation_id"], (1...15).contains(t2.timeIntervalSince(t1)),
                  let startedAt = V.date(start["recorded_at"]), t1 > startedAt,
                  first["process_id"] == d["process_id"], Self.number(first["process_started_at"]) == Self.number(d["process_started_at"])
            else { return false }
            let receipt = Self(fields: start)
            return receipt.phase == "printing" && receipt.matches(job)
        }
        guard fields["kind"] == .string("connect_task_transition"),
              fields["baseline"] == d["task_baseline"], Self.validBaseline(fields["baseline"], details: d),
              d["send_attempted"] == .bool(true), let sent = V.date(d["send_attempted_at"]),
              first["process_id"] == d["process_id"], Self.number(first["process_started_at"]) == Self.number(d["process_started_at"]),
              first["observation_id"] != last["observation_id"], (1...15).contains(t2.timeIntervalSince(t1)),
              t1 > sent, (0...604800).contains(t2.timeIntervalSince(sent)) else { return false }
        if t2.timeIntervalSince(sent) > 3600 {
            guard case .object(let initial)? = fields["initial_start"], initial["kind"] == .string("connect_task_transition"),
                  initial["initial_start"] == nil, let startedAt = V.date(initial["recorded_at"]), startedAt < t1 else { return false }
            let receipt = Self(fields: initial)
            return receipt.phase == "printing" && receipt.matches(job)
        }
        return fields["initial_start"] == nil
    }
}

struct StudioControllerPrintAcknowledgment: Codable, Equatable, Sendable {
    let schema_version: Int
    let acknowledgment_id, controller_id, session_id, client_instance_id: UUID
    let printer_id: String
    let previous_job_stopped, no_retry_confirmed: Bool
    init(controllerID: UUID, sessionID: UUID, clientID: UUID, printerID: String) {
        schema_version = 1; acknowledgment_id = UUID(); controller_id = controllerID; session_id = sessionID
        client_instance_id = clientID; printer_id = printerID; previous_job_stopped = true; no_retry_confirmed = true
    }
}

/// Fresh controller display. These UUIDs are our own request identifiers and
/// must never become Bambu job/task IDs or authorize a printer control.
struct StudioControllerObservedPrint: Decodable, Equatable, Sendable {
    let fields: [String: StudioControllerValue]
    init(fields: [String: StudioControllerValue]) throws {
        typealias V = StudioControllerSupervisedPrintReadiness
        guard Set(fields.keys) == ["schema_version","source","controller_id","session_id","printer_id","controller_request_id","stage_request_id","observation"],
              fields["schema_version"] == .integer(1), fields["source"] == .string("connect_device_ui"),
              ["controller_id","session_id","controller_request_id","stage_request_id"].allSatisfy({ V.uuid(fields[$0]) != nil }),
              case .string(let printer)? = fields["printer_id"], StudioControllerReviewValidation.text(printer),
              case .object(let sample)? = fields["observation"], StudioControllerPrintReceipt.validSnapshot(sample),
              let stage = V.uuid(fields["stage_request_id"]),
              sample["staged_filename"] == .string("stage-" + stage.uuidString.lowercased() + ".gcode.3mf")
        else { throw StudioControllerError.invalidResponse }
        self.fields = fields
    }
    init(from decoder: Decoder) throws { try self.init(fields: decoder.singleValueContainer().decode([String: StudioControllerValue].self)) }
    var observation: [String: StudioControllerValue] { if case .object(let sample)? = fields["observation"] { return sample }; return [:] }
    var observedAt: Date { StudioControllerSupervisedPrintReadiness.date(observation["observed_at"])! }
    var phaseTitle: String {
        switch observation["phase"] {
        case .string("preparing"): return "Preparing"
        case .string("printing"): return "Printing"
        case .string("paused"): return "Paused"
        case .string("finished"): return "Finished"
        case .string("failed"): return "Failed"
        case .string("cancelled"): return "Canceled"
        default: return "Status unavailable"
        }
    }
}

// MARK: - Printing through the Mac's LAN link (/v1/lan-prints)

/// A retained movement that the owner may review. This is evidence only;
/// acknowledging it never schedules or repeats the old printer command.
struct StudioControllerMotionReview: Decodable, Equatable, Sendable {
    enum Kind: String, Decodable, Sendable { case home, jog }
    let job_id: UUID
    let kind: Kind
    let created_at: Date
    let printer_serial_sha256: String
    let record_sha256: String
    let binding_sha256: String
    var isValid: Bool {
        created_at.timeIntervalSince1970.isFinite &&
        [printer_serial_sha256, record_sha256, binding_sha256].allSatisfy(StudioControllerReviewValidation.digest)
    }
    var actionName: String { kind == .home ? "Home" : "move" }
}

struct StudioControllerPrintAdmissionBlocker: Decodable, Equatable, Sendable {
    let code: String
    let motion_review: StudioControllerMotionReview?
    static let unreadable = Self(code: "unreadable", motion_review: nil)
    var review: StudioControllerMotionReview? {
        guard code == "printer_action_unresolved", motion_review?.isValid == true else { return nil }
        return motion_review
    }
    private enum CodingKeys: String, CodingKey { case code, motion_review }
    init(code: String, motion_review: StudioControllerMotionReview?) {
        self.code = code; self.motion_review = motion_review
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        code = try values.decode(String.self, forKey: .code)
        guard !code.isEmpty, code.utf8.count <= 128 else { throw StudioControllerError.invalidResponse }
        motion_review = try values.decodeIfPresent(StudioControllerMotionReview.self, forKey: .motion_review)
        guard motion_review == nil || motion_review?.isValid == true else { throw StudioControllerError.invalidResponse }
    }
}

/// Frozen at presentation and checked again on the explicit confirmation tap.
struct StudioControllerMotionReviewContext: Equatable, Identifiable, Sendable {
    let controllerID: UUID
    let sessionID: UUID
    let review: StudioControllerMotionReview
    var id: String { sessionID.uuidString + review.binding_sha256 }
}

struct StudioControllerMotionAcknowledgment: Encodable, Sendable {
    let schema_version = 1
    let acknowledgment_id: UUID
    let controller_id: UUID
    let session_id: UUID
    let client_instance_id: UUID
    let printer_serial_sha256: String
    let record_sha256: String
    let binding_sha256: String
    let previous_motion_finished = true
    let no_motion_pending = true
    let no_retry_confirmed = true
    let context: StudioControllerMotionReviewContext
    private enum CodingKeys: String, CodingKey {
        case schema_version, acknowledgment_id, controller_id, session_id, client_instance_id
        case printer_serial_sha256, record_sha256, binding_sha256
        case previous_motion_finished, no_motion_pending, no_retry_confirmed
    }
    init(context: StudioControllerMotionReviewContext, clientInstanceID: UUID, acknowledgmentID: UUID = UUID()) {
        self.context = context; acknowledgment_id = acknowledgmentID
        controller_id = context.controllerID; session_id = context.sessionID; client_instance_id = clientInstanceID
        printer_serial_sha256 = context.review.printer_serial_sha256
        record_sha256 = context.review.record_sha256; binding_sha256 = context.review.binding_sha256
    }
}

struct StudioControllerMotionAcknowledgmentResponse: Decodable, Sendable {
    struct Resolution: Decodable, Sendable {
        let schema_version: Int
        let acknowledgment_id: UUID
        let job_id: UUID
        let kind: StudioControllerMotionReview.Kind
        let printer_serial_sha256: String
        let record_sha256: String
        let binding_sha256: String
        let resolved_at: Date
    }
    let resolution: Resolution
    func matches(_ request: StudioControllerMotionAcknowledgment) -> Bool {
        let r = resolution, review = request.context.review
        return r.schema_version == 1 && r.acknowledgment_id == request.acknowledgment_id &&
            r.job_id == review.job_id && r.kind == review.kind && r.resolved_at.timeIntervalSince1970.isFinite &&
            r.printer_serial_sha256 == request.printer_serial_sha256 && r.record_sha256 == request.record_sha256 &&
            r.binding_sha256 == request.binding_sha256
    }
}

/// `/v1/status.lan_print`: whether the Mac can print over its own LAN link
/// now, and what (if anything) it is still handling. Read only to decide the
/// route and the print gate; it never authorizes a print by itself.
struct StudioControllerLanPrintStatus: Equatable, Sendable {
    let enabled: Bool
    /// ready | unavailable | credential_unavailable | starting (others: not ready).
    let helper: String
    /// Any non-null value blocks, even one that isn't a well-formed UUID.
    let blocking_job_id: String?
    let blocking_state: String?
    let active: StudioLanPrintJob?
    /// The printer the Mac's printer link drives: the lowercase SHA-256 of
    /// its serial. nil when the Mac doesn't say (an older controller, or the
    /// link is off); the Mac route then can't check it is the same printer
    /// this iPad matched the filaments against, so it isn't offered.
    var printer_serial_sha256: String? = nil
    /// The section was present but not in the agreed shape.
    var unreadable = false
    var admission_blocker: StudioControllerPrintAdmissionBlocker? = nil
    var max_package_bytes: Int? = nil
    var feed_review: Int? = nil
    var rack_print_review: Int? = nil
    var rack_printer_model: String? = nil
    var a1_version_printer_type: String? = nil
    // This capability also attests current, independently verified H2C evidence.
    // Absence, a malformed field or an unrecognized version never enables v2.
    var h2c_product_review: Int? = nil
    var h2c_tool_review: Int? = nil
    var maximumPackageBytes: Int {
        [30 * 1_048_576, 512 * 1_048_576].contains(max_package_bytes ?? 0) ? max_package_bytes! : 30 * 1_048_576
    }

    static let unreadableSection = StudioControllerLanPrintStatus(enabled: false, helper: "unavailable", blocking_job_id: nil,
                                                                  blocking_state: nil, active: nil, unreadable: true)

    var helperReady: Bool { !unreadable && enabled && helper == "ready" }
    /// The Mac has a print in flight or one the owner still has to check.
    var blocks: Bool { unreadable || blocking_job_id != nil || admission_blocker != nil }
    /// A pre-print review can block a future print without a current print job.
    var onlyNeedsPreprintReview: Bool {
        !unreadable && blocking_job_id == nil && active == nil && admission_blocker?.code == "printer_action_unresolved"
    }
    var blockingJobID: UUID? { blocking_job_id.flatMap(UUID.init(uuidString:)) }
}

extension StudioControllerLanPrintStatus: Decodable {
    private enum Keys: String, CodingKey { case enabled, helper, blocking_job_id, blocking_state, active, printer_serial_sha256, max_package_bytes, admission_blocker, feed_review, rack_print_review, rack_printer_model, a1_version_printer_type, h2c_product_review, h2c_tool_review }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        let enabled = try? values.decode(Bool.self, forKey: .enabled)
        let helper = try? values.decode(String.self, forKey: .helper)
        var blocking: String?
        // blocking_job_id must be there, as null or an ID: a section without
        // it can't say "nothing in flight", so it is unreadable and blocks.
        var malformed = enabled == nil || helper == nil || !values.contains(.blocking_job_id)
        if values.contains(.blocking_job_id), (try? values.decodeNil(forKey: .blocking_job_id)) == false {
            blocking = try? values.decode(String.self, forKey: .blocking_job_id)
            if blocking == nil { blocking = "unreadable"; malformed = true }
        }
        // Optional; when present it must be a digest, never a guess.
        var printer: String?
        if values.contains(.printer_serial_sha256), (try? values.decodeNil(forKey: .printer_serial_sha256)) == false {
            printer = try? values.decode(String.self, forKey: .printer_serial_sha256)
            if !(printer.map(StudioControllerReviewValidation.digest) ?? false) { printer = nil; malformed = true }
        }
        // An older controller can omit this additive field. Any present
        // non-null malformed blocker is retained and blocks all print routes.
        var admission: StudioControllerPrintAdmissionBlocker?
        if values.contains(.admission_blocker), (try? values.decodeNil(forKey: .admission_blocker)) != true {
            admission = (try? values.decode(StudioControllerPrintAdmissionBlocker.self, forKey: .admission_blocker)) ?? .unreadable
        }
        self.init(enabled: enabled ?? false, helper: helper ?? "unavailable", blocking_job_id: blocking,
                  blocking_state: try? values.decodeIfPresent(String.self, forKey: .blocking_state),
                  active: try? values.decodeIfPresent(StudioLanPrintJob.self, forKey: .active),
                  printer_serial_sha256: printer, unreadable: malformed, admission_blocker: admission, max_package_bytes: try? values.decodeIfPresent(Int.self, forKey: .max_package_bytes),
                  feed_review: try? values.decodeIfPresent(Int.self, forKey: .feed_review),
                  rack_print_review: try? values.decodeIfPresent(Int.self, forKey: .rack_print_review),
                  rack_printer_model: try? values.decodeIfPresent(String.self, forKey: .rack_printer_model),
                  a1_version_printer_type: try? values.decodeIfPresent(String.self, forKey: .a1_version_printer_type),
                  h2c_product_review: try? values.decodeIfPresent(Int.self, forKey: .h2c_product_review),
                  h2c_tool_review: values.contains(.h2c_tool_review) ? ((try? values.decode(Int.self, forKey: .h2c_tool_review)) ?? -1) : nil)
    }
}

/// The Mac's record of one print (`{"job": Job}`), shaped like the bridge
/// job. Only the ID and state are required; the rest is read when present.
struct StudioLanPrintJob: Equatable, Sendable {
    let job_id: UUID
    /// uploading, sending, sent, printing, attention, unconfirmed, failed or
    /// uncertain. Anything else is treated as uncertain by the iPad.
    let state: String
    let stage: String?
    let upload_bytes: Int?
    let total_bytes: Int?
    let printer_file: String?
    let error: String?
    /// Missing reads as false: an unknown acknowledgement keeps blocking.
    let acknowledged: Bool
}

extension StudioLanPrintJob: Decodable {
    private enum Keys: String, CodingKey {
        case job_id, state, stage, upload_bytes, total_bytes, printer_file, error, acknowledged
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        let state = try values.decode(String.self, forKey: .state)
        guard (1...64).contains(state.utf8.count) else { throw StudioControllerError.invalidResponse }
        try self.init(job_id: values.decode(UUID.self, forKey: .job_id), state: state,
                  stage: try? values.decodeIfPresent(String.self, forKey: .stage),
                  upload_bytes: try? values.decodeIfPresent(Int.self, forKey: .upload_bytes),
                  total_bytes: try? values.decodeIfPresent(Int.self, forKey: .total_bytes),
                  printer_file: try? values.decodeIfPresent(String.self, forKey: .printer_file),
                  error: try? values.decodeIfPresent(String.self, forKey: .error),
                  acknowledged: (try? values.decodeIfPresent(Bool.self, forKey: .acknowledged)) ?? false)
    }
}

/// One `POST /v1/lan-prints` body. The Mac sets url, file and sequence_id
/// itself and builds the identical `project_file` (StudioProjectFile).
struct StudioLanPrintSubmission: Equatable, Sendable {
    let jobID: UUID
    let controllerID: UUID
    let sessionID: UUID
    let artifactID: UUID
    let artifactSHA256: String
    let artifactByteCount: Int64
    let plateIndex: Int
    let taskName: String
    /// Bambu's option encoding: 0 off, 1 on, 2 auto.
    let bedLeveling: Int
    let flowCalibration: Int
    let nozzleOffsetCalibration: Int
    let timelapse: Bool
    let useAMS: Bool
    let amsMapping: [Int]
    let amsMapping2: [[String: Int]]
    let nozzleMapping: [Int]?
    var rackReview: StudioRackPrintReview? = nil
    var feedReview: StudioFeedReview? = nil

    /// The exact request keys. Throws `.notSent` for anything outside the
    /// controller's limits, so a request that can't be valid never leaves.
    func body() throws -> [String: Any] {
        let hex = artifactSHA256.utf8.count == 64 &&
            artifactSHA256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        let nameLength = taskName.unicodeScalars.count
        guard hex, (1...1_073_741_824).contains(artifactByteCount), (1...64).contains(plateIndex),
              (1...100).contains(nameLength), !taskName.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              [bedLeveling, flowCalibration, nozzleOffsetCalibration].allSatisfy({ (0...2).contains($0) }),
              !amsMapping.isEmpty, amsMapping.count <= 64, amsMapping2.count == amsMapping.count,
              amsMapping2.allSatisfy({ Set($0.keys) == ["ams_id", "slot_id"] }),
              (nozzleMapping?.count ?? 0) <= 64 else { throw StudioLanPrintFailure.notSent }
        var mapping: [String: Any] = ["ams_mapping": amsMapping, "ams_mapping2": amsMapping2]
        if let nozzleMapping, !nozzleMapping.isEmpty { mapping["nozzle_mapping"] = nozzleMapping }
        let options: [String: Any] = ["bed_leveling": bedLeveling, "flow_calibration": flowCalibration,
                                      "nozzle_offset_calibration": nozzleOffsetCalibration, "timelapse": timelapse,
                                      "use_ams": useAMS]
        var body: [String: Any] = ["job_id": jobID.uuidString.lowercased(), "controller_id": controllerID.uuidString.lowercased(),
                "session_id": sessionID.uuidString.lowercased(), "artifact_id": artifactID.uuidString.lowercased(),
                "artifact_sha256": artifactSHA256, "artifact_byte_count": artifactByteCount, "plate_index": plateIndex,
                "task_name": taskName, "options": options, "mapping": mapping]
        if let feedReview {
            guard rackReview == nil,
                  feedReview.matches(sha: artifactSHA256, plate: plateIndex, useAMS: useAMS, trays: amsMapping,
                                     slots: amsMapping2, mapping: nozzleMapping) else { throw StudioLanPrintFailure.notSent }
            body["feed_review"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(feedReview))
        }
        if let rackReview {
            guard rackReview.archiveSHA256 == artifactSHA256, rackReview.plate == plateIndex,
                  StudioControllerReviewValidation.digest(rackReview.binding.deviceKey),
                  rackReview.feeds.allSatisfy({ (0.1...1.0).contains($0.nozzleDiameter) }),
                  rackReview.matches(mapping.merging(["command": "project_file", "param": "Metadata/plate_\(plateIndex).gcode",
                                                     "use_ams": useAMS], uniquingKeysWith: { _, value in value })) else {
                throw StudioLanPrintFailure.notSent
            }
            body["rack_review"] = [
                "printer_model": rackReview.printer.model, "printer_serial_sha256": rackReview.binding.deviceKey,
                "feeds": rackReview.feeds.map { feed -> [String: Any] in
                    ["ams_id": feed.spool.amsID, "slot_id": feed.spool.trayID, "material": feed.spool.material,
                     "color": feed.spool.color, "filament_id": feed.spool.filamentID, "preset_id": feed.spool.presetID,
                     "nozzle_diameter_um": Int((feed.nozzleDiameter * 1000).rounded()), "nozzle_flow": feed.nozzleFlow]
                }
            ]
        }
        return body
    }
}

/// The Mac's answer to the one POST: its job record, and whether this POST
/// created it (false: the same ID and body were already recorded).
struct StudioLanPrintReceipt: Equatable, Sendable {
    let job: StudioLanPrintJob
    let created: Bool
}

/// `POST /v1/lan-prints/{id}/void`: only `voided` proves the Mac will never
/// accept that job ID; a job means the POST did arrive after all.
enum StudioLanPrintVoidOutcome: Equatable, Sendable {
    case voided
    case job(StudioLanPrintJob)
}

/// How a /v1/lan-prints call ended without the expected answer. Anything not
/// listed here (lost connection, timeout, unreadable reply) is an unknown
/// outcome for a POST.
enum StudioLanPrintFailure: LocalizedError, Equatable {
    /// Refused on this iPad before sending; nothing reached the Mac.
    case notSent
    /// The controller refused before recording anything (4xx with its code).
    case refused(status: Int, code: String?)
    /// The controller failed while handling it (5xx): unknown for a POST.
    case serverError(status: Int, code: String?)

    var code: String? {
        switch self {
        case .notSent: return nil
        case .refused(_, let code), .serverError(_, let code): return code
        }
    }

    var errorDescription: String? {
        switch self {
        case .notSent: return "The request couldn't be built, so nothing was sent to your computer."
        case .refused(let status, let code):
            if status == 401 || status == 403 { return "Your computer rejected Polyform Slicer's pairing. Pair with your computer again." }
            return StudioLanPrintFailure.describe(code) ?? "Your computer refused the request."
        case .serverError(_, let code):
            return StudioLanPrintFailure.describe(code) ?? "Your computer couldn't finish the request."
        }
    }

    /// Plain English for the controller's error codes (spec §3).
    static func describe(_ code: String?) -> String? {
        switch code {
        case "print_job_in_progress": return "Your computer is already handling another print."
        case "printer_action_unresolved": return "A previous printer action on your computer needs checking first."
        case "lan_print_disabled": return "Printing through your computer is turned off on the computer."
        case "printer_link_unavailable": return "The printer link on your computer isn't running."
        case "credential_unavailable": return "Your computer doesn't have the printer's access code yet."
        case "artifact_missing": return "Your computer couldn't find the uploaded print file."
        case "plate_not_in_artifact": return "The print file doesn't contain this plate. Slice the plate again."
        case "rack_review_unavailable": return "Refresh the printer, then review the hotends and filament assignments again."
        case "feed_review_changed": return "The printer connection or feed review changed. Refresh the printer and check the filament and nozzle again."
        case "controller_changed": return "Polyform Slicer Companion on your computer restarted before the print was handed over."
        case "job_voided": return "This print was already marked as not sent."
        case "job_id_conflict": return "Your computer already has a different print with this ID."
        case "job_still_sending": return "Your computer is still sending this print. Wait for its result."
        case "invalid_request": return "Your computer rejected the print request as invalid."
        case "mapping_timeout": return "the printer didn't answer your computer in time"
        case "mapping_rate_limited": return "Your computer asked the printer very recently. Try again in a few seconds."
        case "not_found": return "Your computer has no record of this print."
        default: return nil
        }
    }
}

/// `POST /v1/lan-prints/nozzle-mapping`: the printer's answer to the
/// read-only `get_auto_nozzle_mapping`, asked by the Mac on its LAN session.
struct StudioLanNozzleMapping: Decodable, Sendable {
    let request_id: UUID
    let reply: [String: StudioControllerValue]?

    /// The reply in the shape the direct route reads.
    var replyFields: [String: Any] {
        var fields: [String: Any] = [:]
        if case .string(let result)? = reply?["result"] { fields["result"] = result }
        if case .string(let reason)? = reply?["reason"] { fields["reason"] = reason }
        // Only absent keys qualify for the direct route's legacy defaults.
        // Keep malformed values present so the shared mapping check rejects them.
        for key in ["version", "errno"] {
            guard let value = reply?[key] else { continue }
            if case .integer(let number) = value, let exact = Int32(exactly: number) {
                fields[key] = NSNumber(value: exact)
            } else {
                fields[key] = NSNull()
            }
        }
        if case .array(let items)? = reply?["mapping"] {
            let numbers = items.compactMap { item -> NSNumber? in
                guard case .integer(let value) = item, (-1_000_000...1_000_000).contains(value) else { return nil }
                return NSNumber(value: Int(value))
            }
            if numbers.count == items.count { fields["mapping"] = numbers }
        }
        return fields
    }
}

struct StudioCompanionBuild: Codable, Equatable, Sendable {
    let build_id: String
    let version: String
    let client_min: Int
    let client_max: Int
    let remote_protocol: Int
    let data_read_min: Int
    let data_read_max: Int
    let data_write: Int

    var isValid: Bool {
        StudioControllerReviewValidation.digest(build_id) && !version.isEmpty && version.utf8.count <= 64 &&
        client_min > 0 && client_min <= client_max && remote_protocol > 0 &&
        data_read_min > 0 && data_read_min <= data_write && data_write <= data_read_max
    }
    var supportsThisApp: Bool { isValid && client_min <= 2 && client_max >= 2 }
    var displayName: String { "Companion \(version) (\(build_id.prefix(12)))" }
}

enum StudioCompanionCompatibilityError: LocalizedError {
    case updateRequired
    case changedDuringConnection
    var errorDescription: String? {
        switch self {
        case .updateRequired: return "Update Polyform Slicer Companion on your computer, then reconnect. Use Companion's staged update tool to verify the update and keep the previous version available."
        case .changedDuringConnection: return "Companion changed while connecting. Reconnect after its update completes."
        }
    }
}

enum StudioCompanionCompatibility {
    /// `protectedPairing` is true for a v3 pairing, which requires a released v3
    /// Companion. The original pairing keeps working away from home with the
    /// Companion it was made for (which reports no build) and with a newer one,
    /// until the owner pairs again; that is what lets the app, the Mac and the
    /// relay be updated on different days.
    static func validate(health: StudioCompanionBuild?, status: StudioCompanionBuild?, remote: Bool,
                         protectedPairing: Bool = true) throws {
        guard health == status else { throw StudioCompanionCompatibilityError.changedDuringConnection }
        let requiresV3 = remote && protectedPairing
        guard let build = health else {
            if requiresV3 { throw StudioCompanionCompatibilityError.updateRequired }
            return // Qualified legacy API v1 remains usable at home and over the original pairing.
        }
        guard build.supportsThisApp, !requiresV3 || (build.remote_protocol == 3 && build.version != "development") else {
            throw StudioCompanionCompatibilityError.updateRequired
        }
    }
}
