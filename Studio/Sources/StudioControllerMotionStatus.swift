import Foundation

/// Optional controller-owned motion evidence. This is neither a LAN snapshot
/// merger nor a motion permission: each direction also needs its advertised
/// controller capability and the existing reviewed-action/Store admission.
struct StudioControllerMotionStatus: Decodable, Equatable, Sendable {
    let schema_version: Int
    let printer_id: String
    let serial_sha256: String
    let adapter_session_id: UUID
    let provider_id: UUID
    let selection_generation: UInt64
    let hardware_generation: UInt64
    let revision: UInt64
    let snapshot_id: UUID
    let observed_at: Date
    /// Already normalized by the trusted source. Raw firmware flags are not
    /// accepted here; unknown homing remains nil and may qualify Home only.
    let home_flags: Int?
    let idle: Bool?
    let upgrading: Bool?
    let actions: [String: Bool]

    static let jogActionKeys = Set(["x", "y", "z"].flatMap { axis in
        ["Minus1", "Plus1", "Minus10", "Plus10"].map { axis + $0 }
    })
    static let actionKeys = jogActionKeys.union(["home"])
    var isValid: Bool {
        schema_version == 1 && !printer_id.isEmpty && printer_id.utf8.count <= 128 &&
            printer_id == printer_id.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !printer_id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
            serial_sha256.utf8.count == 64 && serial_sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) &&
            observed_at.timeIntervalSince1970.isFinite && observed_at.timeIntervalSince1970 >= 0 &&
            (home_flags.map { (0...7).contains($0) } ?? true) && Set(actions.keys).isSubset(of: Self.actionKeys)
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schema_version, printer_id, serial_sha256, adapter_session_id, provider_id
        case selection_generation, hardware_generation, revision, snapshot_id, observed_at
        case home_flags, idle, upgrading, actions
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
        printer_id = try values.decode(String.self, forKey: .printer_id)
        serial_sha256 = try values.decode(String.self, forKey: .serial_sha256)
        adapter_session_id = try values.decode(UUID.self, forKey: .adapter_session_id)
        provider_id = try values.decode(UUID.self, forKey: .provider_id)
        // Decode as UInt64 directly, never through Double or Int64. All source
        // generations and the exact report revision retain their full precision.
        selection_generation = try values.decode(UInt64.self, forKey: .selection_generation)
        hardware_generation = try values.decode(UInt64.self, forKey: .hardware_generation)
        revision = try values.decode(UInt64.self, forKey: .revision)
        snapshot_id = try values.decode(UUID.self, forKey: .snapshot_id)
        let stamp = try values.decode(String.self, forKey: .observed_at)
        guard let date = Self.observationDate(stamp) else { throw StudioControllerError.invalidResponse }
        observed_at = date
        home_flags = try values.decodeIfPresent(Int.self, forKey: .home_flags)
        idle = try values.decodeIfPresent(Bool.self, forKey: .idle)
        upgrading = try values.decodeIfPresent(Bool.self, forKey: .upgrading)
        actions = try values.decode([String: Bool].self, forKey: .actions)
        guard isValid else { throw StudioControllerError.invalidResponse }
    }
    private static func observationDate(_ text: String) -> Date? {
        guard text.utf8.count <= 40,
              text.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})$", options: .regularExpression) != nil else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// Capture once at HTTP receipt, using the binding belonging to that GET.
    /// The Store must retain this receipt for repeated identical snapshot_id,
    /// reject changed fields under the same snapshot_id, and clear it on missing
    /// or malformed motion evidence or a transport/selection lifetime change.
    func receipt(binding: StudioDeviceControlModels.PrinterBinding, receivedAt: Date,
                 receivedUptime: TimeInterval) -> Receipt? {
        // The iPad's clock may run a little behind the Mac's; a fresh snapshot
        // then has a small negative age. Accept up to 2 s of skew as age 0 (the
        // status freshness check allows 5 s); larger skew still fails closed.
        let rawAge = receivedAt.timeIntervalSince(observed_at)
        let sourceAge = (-2...0).contains(rawAge) ? 0 : rawAge
        guard isValid, printer_id == binding.printerID, serial_sha256 == binding.serialSHA256,
              receivedAt.timeIntervalSince1970.isFinite, receivedUptime.isFinite, receivedUptime >= 0,
              sourceAge.isFinite, (0...15).contains(sourceAge), receivedUptime >= sourceAge else { return nil }
        return Receipt(status: self, binding: binding, receivedAt: receivedAt, receivedUptime: receivedUptime, sourceAge: sourceAge)
    }

    struct Receipt: Equatable, Sendable {
        let status: StudioControllerMotionStatus
        let binding: StudioDeviceControlModels.PrinterBinding
        let receivedAt: Date
        let receivedUptime: TimeInterval
        private let sourceAge: TimeInterval
        fileprivate init(status: StudioControllerMotionStatus, binding: StudioDeviceControlModels.PrinterBinding,
                         receivedAt: Date, receivedUptime: TimeInterval, sourceAge: TimeInterval) {
            self.status = status; self.binding = binding; self.receivedAt = receivedAt
            self.receivedUptime = receivedUptime; self.sourceAge = sourceAge
        }

        func project(binding currentBinding: StudioDeviceControlModels.PrinterBinding, now: Date,
                     uptime: TimeInterval, capabilities: [String: Bool]) -> StudioDeviceControlModels.MotionSnapshot? {
            guard currentBinding == binding, status.isValid, uptime.isFinite, uptime >= receivedUptime,
                  now.timeIntervalSince1970.isFinite, now >= receivedAt,
                  let idle = status.idle, let upgrading = status.upgrading else { return nil }
            // HTTP latency is already in sourceAge. Subsequent local time is
            // monotonic; a wall-clock adjustment must never extend the lease.
            let age = max(sourceAge + uptime - receivedUptime, now.timeIntervalSince(status.observed_at))
            guard age.isFinite, (0...15).contains(age), uptime >= age else { return nil }
            let qualified = Set(status.actions.compactMap { key, value in
                value && StudioControllerMotionStatus.jogActionKeys.contains(key) ? key : nil
            })
            // Keep the original source-time anchor immutable. Recomputing it
            // from today's maximum age makes ordinary wall/uptime sampling
            // jitter look like an older observation during review validation.
            // The independent age gate above still rejects either clock's expiry.
            let observation = StudioDeviceControlModels.Observation(binding: binding, revision: status.revision,
                                                                     capturedUptime: receivedUptime - sourceAge)
            guard (try? observation.validate(now: uptime)) != nil else { return nil }
            return .init(observation: observation, hardwareGeneration: status.hardware_generation,
                idle: idle, upgrading: upgrading, homeFlags: status.home_flags,
                jogAvailable: capabilities["jog"] == true && !qualified.isEmpty,
                homeAvailable: capabilities["home"] == true && status.actions["home"] == true,
                sourceIdentity: .init(adapterSessionID: status.adapter_session_id, providerID: status.provider_id,
                                      selectionGeneration: status.selection_generation),
                qualifiedJogActions: qualified, sourceSnapshotID: status.snapshot_id)
        }
    }
}
