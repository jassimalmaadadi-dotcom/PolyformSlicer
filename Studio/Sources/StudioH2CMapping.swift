import Foundation
import CoreFoundation

/// Knowledge and absence are deliberately separate. A UI default is never evidence.
enum StudioH2CEvidence<Value: Equatable & Sendable>: Equatable, Sendable {
    case known(Value)
    case unknown(String)
    case missing

    fileprivate func require(_ field: String) throws -> Value {
        switch self {
        case .known(let value): return value
        case .unknown: throw StudioH2CMappingError.unknown(field)
        case .missing: throw StudioH2CMappingError.missing(field)
        }
    }
}

/// All identities are supplied by the caller's reviewed selection and artifact
/// receipts. This module neither hashes a file nor establishes a live session.
struct StudioH2CReviewContext: Equatable, Sendable {
    var deviceKey: String
    var selectionGeneration: UInt64
    var connectionGeneration: UInt64
    var statusGeneration: UInt64
    var inventoryGeneration: UInt64
    var projectRevision: UInt64
    var archiveSHA256: String
    var gcodeSHA256: String
    var sliceSHA256: String
}

enum StudioH2CMappingVersion: Int, Sendable { case filamentV0 = 0, groupV1 = 1 }

/// Slicer namespace: 0=left, 1=right. Physical extruder IDs are reversed.
enum StudioH2CLogicalExtruder: Int, Sendable {
    case left = 0, right = 1
    var physicalExtruderID: Int { self == .left ? 1 : 0 }
}

enum StudioH2CNozzleFlow: String, Sendable {
    case standard = "Standard", highFlow = "High Flow", tpuFlow = "TPU Flow", e3dHighFlow = "E3D High Flow"
}

struct StudioH2CLogicalNozzle: Equatable, Sendable {
    var materialIndex: Int // zero-based completed-slice filament ID
    var groupID: Int       // completed-slice logical nozzle group, NOT a position
    var extruder: StudioH2CLogicalExtruder
    var diameter: Double
    var flow: StudioH2CNozzleFlow
}

struct StudioH2CAMSSlot: Equatable, Sendable {
    var amsID: Int
    var slotID: Int
    var present: StudioH2CEvidence<Bool>
    var boundPhysicalExtruders: StudioH2CEvidence<Set<Int>>
    var filamentID: String
    var color: String
}

struct StudioH2CMaterialAssignment: Equatable, Sendable {
    var materialIndex: Int
    var slot: StudioH2CAMSSlot
}

/// A position from device.nozzle.info[].id, not a serial or slicer nozzle ID.
/// Bounded H2C support: physical extruders 0/1 and rack positions 0x10...0x1f.
struct StudioH2CPhysicalNozzle: Equatable, Sendable {
    var position: Int
    var status: StudioH2CEvidence<Int>
    var diameter: Double
    var flow: StudioH2CEvidence<StudioH2CNozzleFlow>
    var wear: StudioH2CEvidence<Double>
    var filamentID: StudioH2CEvidence<String>
    var color: StudioH2CEvidence<String>
}

struct StudioH2CMappingInputs: Equatable, Sendable {
    var context: StudioH2CReviewContext
    var statusObservedAt: Date
    var inventoryObservedAt: Date
    /// A firmware label alone does not prove command/version support.
    var firmware: StudioH2CEvidence<String>
    var rackSupported: StudioH2CEvidence<Bool> // upstream fun bit 60
    var dynamicMapping: StudioH2CEvidence<Bool> // completed nozzle_group_result
    var trackSwitchInstalled: StudioH2CEvidence<Bool>
    var trackSwitchReady: StudioH2CEvidence<Bool>
    var nozzleSystemIdle: StudioH2CEvidence<Bool>
    var replacementTarget: StudioH2CEvidence<Int?> // device.nozzle.tar_id, including known absence
    var materials: [StudioH2CMaterialAssignment]
    var logicalNozzles: [StudioH2CLogicalNozzle]
    var filamentChangeSequence: [Int]
    var physicalNozzles: StudioH2CEvidence<[StudioH2CPhysicalNozzle]>
    var calibration: Int // upstream integer, no invented UI meaning
    var extrudeCalibrationManualMode: Int
}

enum StudioH2CMappingError: Error, Equatable, LocalizedError {
    case missing(String), unknown(String), invalid(String), unsupported(String)
    case reviewChanged, staleTelemetry, wrongReply, versionMismatch, alreadyConsumed

    var errorDescription: String? {
        switch self {
        case .missing(let field): return "Mapping preflight is missing \(field)."
        case .unknown(let field): return "Mapping preflight cannot verify \(field)."
        case .invalid(let field): return "Mapping preflight rejected \(field)."
        case .unsupported(let field): return "Offline mapping does not support \(field)."
        case .reviewChanged: return "The selected printer, inventory, slice, or package changed. Review mapping again."
        case .staleTelemetry: return "Mapping requires fresh status and inventory."
        case .wrongReply: return "The mapping reply does not belong to this request and connection."
        case .versionMismatch: return "The mapping reply uses a different identity namespace."
        case .alreadyConsumed: return "This mapping request has already consumed a reply."
        }
    }
}

/// An inspectable wire-shape candidate. Intentionally contains no network API.
struct StudioH2CMappingRequest: Equatable, Sendable {
    let context: StudioH2CReviewContext
    let version: StudioH2CMappingVersion
    let sequenceID: String
    let json: Data
    fileprivate let inputs: StudioH2CMappingInputs
    fileprivate let nozzlesByWirePosition: [Int: StudioH2CPhysicalNozzle]

    var transportAuthorized: Bool { false }
    var readyToPrint: Bool { false }
    static let unresolvedGates = [
        "Audited live telemetry and completed-slice adapter",
        "Firmware command/version acceptance and success-result contract",
        "Authenticated mapping transport and reviewed physical assignments",
        "Verified package upload and explicit print confirmation"
    ]
}

enum StudioH2CMappingPreflight {
    /// These are local defensive bounds, not claims about printer firmware limits.
    static let maximumTelemetryAge: TimeInterval = 30
    static let maximumReplyBytes = 65_536
    static let maximumLogicalGroupID = 255

    static func makeOfflineRequest(inputs: StudioH2CMappingInputs,
                                   current: StudioH2CReviewContext,
                                   sequenceID: String, now: Date) throws -> StudioH2CMappingRequest {
        try validateContext(inputs.context, current: current)
        try validateFreshness(inputs, now: now)
        guard !sequenceID.isEmpty, sequenceID.utf8.count <= 20,
              sequenceID.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw StudioH2CMappingError.invalid("sequence ID")
        }
        guard !(try inputs.firmware.require("firmware")).isEmpty else {
            throw StudioH2CMappingError.invalid("firmware")
        }
        guard try inputs.rackSupported.require("rack capability") else {
            throw StudioH2CMappingError.unsupported("a printer without reported rack support")
        }
        guard try inputs.nozzleSystemIdle.require("nozzle system state") else {
            throw StudioH2CMappingError.invalid("busy nozzle system")
        }
        let dynamic = try inputs.dynamicMapping.require("completed slice mapping mode")
        if dynamic {
            guard try inputs.trackSwitchInstalled.require("track switch installation"),
                  try inputs.trackSwitchReady.require("track switch readiness") else {
                throw StudioH2CMappingError.invalid("dynamic mapping track switch")
            }
        }
        let version: StudioH2CMappingVersion = dynamic ? .groupV1 : .filamentV0
        let nozzles = try normalizedInventory(inputs, version: version)
        let materialMap = try validateMaterials(inputs)
        try validateLogicalNozzles(inputs, materialMap: materialMap, version: version)
        var body: [String: Any] = ["command": "get_auto_nozzle_mapping", "sequence_id": sequenceID]
        if version == .groupV1 {
            var seen = Set<Int>()
            body["group_info"] = inputs.logicalNozzles.compactMap { nozzle -> [String: Any]? in
                guard seen.insert(nozzle.groupID).inserted else { return nil }
                return ["id": nozzle.groupID, "ext": nozzle.extruder.rawValue + 1,
                        "dia": nozzle.diameter, "vol": nozzle.flow.rawValue]
            }
            body["version"] = 1
        } else {
            guard (0...Int(Int32.max)).contains(inputs.calibration),
                  (0...1).contains(inputs.extrudeCalibrationManualMode) else {
                throw StudioH2CMappingError.invalid("calibration options")
            }
            guard !inputs.filamentChangeSequence.isEmpty, inputs.filamentChangeSequence.count <= 1_000_000 else {
                throw StudioH2CMappingError.missing("bounded completed filament sequence")
            }
            var first: [Int: Int] = [:]
            for (ordinal, index) in inputs.filamentChangeSequence.enumerated() {
                guard materialMap[index] != nil else { throw StudioH2CMappingError.invalid("sequence material") }
                if first[index + 1] == nil { first[index + 1] = ordinal }
            }
            guard Set(first.keys) == Set(materialMap.keys.map { $0 + 1 }) else {
                throw StudioH2CMappingError.unsupported("unused material assignments")
            }
            body["filament_seq"] = (0...first.keys.max()!).map { first[$0] ?? -1 }
            var ams = Array(repeating: 0xffff, count: 33)
            for assignment in inputs.materials {
                ams[assignment.materialIndex + 1] = (assignment.slot.amsID << 8) | assignment.slot.slotID
            }
            body["ams_mapping"] = ams
            body["fila_info"] = inputs.logicalNozzles.map { nozzle -> [String: Any] in
                let slot = materialMap[nozzle.materialIndex]!
                return ["id": nozzle.materialIndex + 1, "direction": nozzle.extruder.rawValue + 1,
                        "group": nozzle.groupID, "nozzle_d": diameterString(nozzle.diameter),
                        "nozzle_v": nozzle.flow.rawValue, "cate": slot.filamentID, "color": slot.color]
            }
            body["nozzle_info"] = try nozzles.keys.sorted().map { position -> [String: Any] in
                let nozzle = nozzles[position]!
                return ["pos": position, "nozzle_d": diameterString(nozzle.diameter),
                        "nozzle_v": try nozzle.flow.require("nozzle flow").rawValue,
                        "wear": try nozzle.wear.require("nozzle wear"),
                        "cate": try nozzle.filamentID.require("nozzle residual filament"),
                        "color": try nozzle.color.require("nozzle residual color")]
            }
            body["calibration"] = inputs.calibration
            body["extrude_cali_manual_mode"] = inputs.extrudeCalibrationManualMode
        }
        let data = try JSONSerialization.data(withJSONObject: ["print": body], options: [.sortedKeys])
        return StudioH2CMappingRequest(context: current, version: version, sequenceID: sequenceID,
                                      json: data, inputs: inputs, nozzlesByWirePosition: nozzles)
    }

    fileprivate static func validateContext(_ reviewed: StudioH2CReviewContext,
                                            current: StudioH2CReviewContext) throws {
        guard reviewed == current else { throw StudioH2CMappingError.reviewChanged }
        guard !current.deviceKey.isEmpty,
              [current.archiveSHA256, current.gcodeSHA256, current.sliceSHA256].allSatisfy({
                  $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
              }) else { throw StudioH2CMappingError.invalid("review identity or artifact hashes") }
    }

    fileprivate static func validateFreshness(_ inputs: StudioH2CMappingInputs, now: Date) throws {
        guard [inputs.statusObservedAt, inputs.inventoryObservedAt].allSatisfy({
            let age = now.timeIntervalSince($0)
            return age.isFinite && age >= 0 && age <= maximumTelemetryAge
        }) else { throw StudioH2CMappingError.staleTelemetry }
    }

    private static func normalizedInventory(_ inputs: StudioH2CMappingInputs,
                                             version: StudioH2CMappingVersion) throws -> [Int: StudioH2CPhysicalNozzle] {
        let target = try inputs.replacementTarget.require("replacement target or explicit absence")
        if let target, !(0x10...0x1f).contains(target) {
            throw StudioH2CMappingError.unsupported("replacement target outside the bounded rack namespace")
        }
        let inventory = try inputs.physicalNozzles.require("physical nozzle inventory")
        guard !inventory.isEmpty, inventory.count <= 18 else {
            throw StudioH2CMappingError.invalid("physical nozzle inventory extent")
        }
        var result: [Int: StudioH2CPhysicalNozzle] = [:], seen = Set<Int>()
        for nozzle in inventory {
            guard validPosition(nozzle.position), seen.insert(nozzle.position).inserted else {
                throw StudioH2CMappingError.invalid("physical nozzle position")
            }
            let status = try nozzle.status.require("physical nozzle status")
            guard status >= 0, status & 1 == 0, (status >> 1) & 3 == 0 else {
                throw StudioH2CMappingError.invalid("unreliable, abnormal, or unknown nozzle")
            }
            try validateDiameter(nozzle.diameter)
            let flow = try nozzle.flow.require("physical nozzle flow")
            guard supported(flow, version: version) else { throw StudioH2CMappingError.unsupported("physical nozzle flow") }
            let wear = try nozzle.wear.require("physical nozzle wear")
            guard wear.isFinite, wear >= 0 else { throw StudioH2CMappingError.invalid("physical nozzle wear") }
            _ = try nozzle.filamentID.require("nozzle residual filament")
            let color = try nozzle.color.require("nozzle residual color")
            guard color.isEmpty || validColor(color) else { throw StudioH2CMappingError.invalid("nozzle residual color") }
            let wirePosition = nozzle.position == 0 ? target ?? 0 : nozzle.position
            guard result[wirePosition] == nil else { throw StudioH2CMappingError.invalid("replacement position collision") }
            result[wirePosition] = nozzle
        }
        return result
    }

    private static func validateMaterials(_ inputs: StudioH2CMappingInputs) throws -> [Int: StudioH2CAMSSlot] {
        guard (1...32).contains(inputs.materials.count) else { throw StudioH2CMappingError.invalid("material count") }
        var result: [Int: StudioH2CAMSSlot] = [:], slots: [Int: StudioH2CAMSSlot] = [:]
        for material in inputs.materials {
            let slot = material.slot
            guard (0...31).contains(material.materialIndex), result[material.materialIndex] == nil else {
                throw StudioH2CMappingError.invalid("material identity")
            }
            guard (0...253).contains(slot.amsID), (0...255).contains(slot.slotID) else {
                throw StudioH2CMappingError.unsupported("external spool or AMS slot namespace")
            }
            guard try slot.present.require("spool presence") else { throw StudioH2CMappingError.invalid("absent spool") }
            let binding = try slot.boundPhysicalExtruders.require("AMS physical extruder binding")
            guard !binding.isEmpty, binding.isSubset(of: [0, 1]) else { throw StudioH2CMappingError.invalid("AMS binding") }
            guard !slot.filamentID.isEmpty, validColor(slot.color) else { throw StudioH2CMappingError.invalid("filament metadata") }
            let packed = (slot.amsID << 8) | slot.slotID
            if let previous = slots[packed], previous != slot {
                throw StudioH2CMappingError.invalid("conflicting evidence for the same AMS slot")
            }
            slots[packed] = slot
            result[material.materialIndex] = slot
        }
        return result
    }

    private static func validateLogicalNozzles(_ inputs: StudioH2CMappingInputs,
                                               materialMap: [Int: StudioH2CAMSSlot],
                                               version: StudioH2CMappingVersion) throws {
        guard !inputs.logicalNozzles.isEmpty, inputs.logicalNozzles.count <= 256 else {
            throw StudioH2CMappingError.invalid("completed logical nozzle inventory")
        }
        var groups: [Int: StudioH2CLogicalNozzle] = [:], materialIDs = Set<Int>(), pairs = Set<String>()
        for nozzle in inputs.logicalNozzles {
            guard let slot = materialMap[nozzle.materialIndex],
                  (0...maximumLogicalGroupID).contains(nozzle.groupID),
                  pairs.insert("\(nozzle.materialIndex):\(nozzle.groupID)").inserted else {
                throw StudioH2CMappingError.invalid("logical nozzle identity")
            }
            try validateDiameter(nozzle.diameter)
            guard supported(nozzle.flow, version: version) else { throw StudioH2CMappingError.unsupported("logical nozzle flow") }
            guard try slot.boundPhysicalExtruders.require("AMS binding").contains(nozzle.extruder.physicalExtruderID) else {
                throw StudioH2CMappingError.invalid("AMS cannot feed the selected logical extruder")
            }
            if let prior = groups[nozzle.groupID],
               prior.extruder != nozzle.extruder || prior.flow != nozzle.flow || prior.diameter != nozzle.diameter {
                throw StudioH2CMappingError.invalid("conflicting logical group definitions")
            }
            groups[nozzle.groupID] = nozzle
            materialIDs.insert(nozzle.materialIndex)
        }
        guard materialIDs == Set(materialMap.keys) else { throw StudioH2CMappingError.invalid("incomplete material mapping") }
        // V0's response assigns one physical nozzle per filament. Cross-group
        // assignments cannot be represented safely by this bounded adapter.
        if version == .filamentV0, inputs.logicalNozzles.count != materialIDs.count {
            throw StudioH2CMappingError.unsupported("multiple logical nozzles per V0 filament")
        }
    }

    fileprivate static func validPosition(_ value: Int) -> Bool { value == 0 || value == 1 || (0x10...0x1f).contains(value) }
    private static func validColor(_ value: String) -> Bool {
        value.utf8.count == 8 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }
    private static func supported(_ flow: StudioH2CNozzleFlow, version: StudioH2CMappingVersion) -> Bool {
        flow == .standard || flow == .highFlow || (version == .groupV1 && flow == .tpuFlow)
    }
    private static func validateDiameter(_ value: Double) throws {
        guard value.isFinite, value > 0, value <= 2, abs(value * 100 - (value * 100).rounded()) < 0.000_001 else {
            throw StudioH2CMappingError.invalid("diameter outside the bounded two-decimal contract")
        }
    }
    private static func diameterString(_ value: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}

struct StudioH2CMappingReply: Equatable, Sendable {
    enum Disposition: Equatable, Sendable {
        case rejectedByPrinter
        /// Pinned code tests fail/failed, but does not define an affirmative
        /// success token. Even "success" is retained without granting readiness.
        case unconfirmedResult
    }
    let disposition: Disposition
    let result: String
    let reason: String?
    let errorNumber: Int?
    let mappingType: String?
    let version: StudioH2CMappingVersion
    let versionWasExplicit: Bool
    let assignments: [Int: Int] // V0 material index OR V1 group ID -> physical wire position
    var readyToPrint: Bool { false }
}

/// Single-use correlation includes out-of-band authenticated device/session
/// context. A matching JSON sequence alone is insufficient. Bad/unrelated
/// replies do not consume the pending request; a correlated failure does.
struct StudioH2CMappingReplyCorrelator: Sendable {
    let request: StudioH2CMappingRequest
    private(set) var consumed = false

    mutating func consume(_ data: Data, current: StudioH2CReviewContext,
                          now: Date) throws -> StudioH2CMappingReply {
        guard !consumed else { throw StudioH2CMappingError.alreadyConsumed }
        try StudioH2CMappingPreflight.validateContext(request.context, current: current)
        try StudioH2CMappingPreflight.validateFreshness(request.inputs, now: now)
        guard data.count <= StudioH2CMappingPreflight.maximumReplyBytes else { throw StudioH2CMappingError.invalid("reply size") }
        guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let body = envelope["print"] as? [String: Any],
              body["command"] as? String == "get_auto_nozzle_mapping",
              body["sequence_id"] as? String == request.sequenceID else { throw StudioH2CMappingError.wrongReply }
        // Missing version is upstream's explicit V0 default. A V1 response
        // without version is never allowed to cross the namespace boundary.
        let rawVersion: Int
        if let value = body["version"] {
            guard let value = Self.integer(value) else { throw StudioH2CMappingError.invalid("reply version") }
            rawVersion = value
        } else { rawVersion = 0 }
        guard let version = StudioH2CMappingVersion(rawValue: rawVersion), version == request.version else {
            throw StudioH2CMappingError.versionMismatch
        }
        guard let result = body["result"] as? String, !result.isEmpty else { throw StudioH2CMappingError.missing("reply result") }
        let errno: Int?
        if let value = body["errno"] {
            guard let value = Self.integer(value) else { throw StudioH2CMappingError.invalid("reply errno") }
            errno = value
        } else { errno = nil }
        for key in ["reason", "type"] where body[key] != nil && !(body[key] is String) {
            throw StudioH2CMappingError.invalid("reply \(key)")
        }
        let rejected = result == "fail" || result == "failed" || (errno != nil && errno != 0)
        var assignments: [Int: Int] = [:]
        if !rejected {
            guard let values = body["mapping"] as? [Any], !values.isEmpty, values.count <= 256 else {
                throw StudioH2CMappingError.invalid("reply mapping extent")
            }
            // Validate every member's type, including unused entries. Sentinel
            // semantics outside required indices remain uninterpreted.
            let mapping = try values.map { value -> Int in
                guard let integer = Self.integer(value) else { throw StudioH2CMappingError.invalid("reply mapping value") }
                return integer
            }
            for logical in request.inputs.logicalNozzles {
                let index = version == .filamentV0 ? logical.materialIndex : logical.groupID
                guard index < mapping.count,
                      let physical = request.nozzlesByWirePosition[mapping[index]],
                      physical.diameter == logical.diameter,
                      try physical.flow.require("mapped nozzle flow") == logical.flow,
                      (physical.position == 1 ? 1 : 0) == logical.extruder.physicalExtruderID else {
                    throw StudioH2CMappingError.invalid("missing or incompatible physical assignment")
                }
                assignments[index] = mapping[index]
            }
        }
        consumed = true
        return StudioH2CMappingReply(disposition: rejected ? .rejectedByPrinter : .unconfirmedResult,
                                    result: result, reason: body["reason"] as? String, errorNumber: errno,
                                    mappingType: body["type"] as? String, version: version,
                                    versionWasExplicit: body["version"] != nil, assignments: assignments)
    }

    private static func integer(_ value: Any) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !String(cString: number.objCType).contains("f"),
              !String(cString: number.objCType).contains("d") else { return nil }
        return Int(number.stringValue)
    }
}
