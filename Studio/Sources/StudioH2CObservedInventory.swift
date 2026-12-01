import Foundation

/// Presence describes this message, rather than the merged display snapshot.
enum StudioH2CDomainPatch<Value: Equatable & Sendable>: Equatable, Sendable {
    case unreported
    case reported(StudioH2CEvidence<Value>)
    var isReported: Bool { if case .reported = self { return true }; return false }
}

struct StudioH2CNozzleReport: Equatable, Sendable {
    var id: StudioH2CEvidence<Int>
    var diameter: StudioH2CEvidence<Double>
    var type: StudioH2CEvidence<String>
    var status: StudioH2CEvidence<Int>
    var wear: StudioH2CEvidence<Double>
    var filamentID: StudioH2CEvidence<String>
    var color: StudioH2CEvidence<String>
}

struct StudioH2CNozzleDomain: Equatable, Sendable {
    var inventory: StudioH2CEvidence<[StudioH2CNozzleReport]>
    // Retained raw values only. No idle or absence/sentinel meaning is guessed.
    var state: StudioH2CEvidence<Int>
    var sourceID: StudioH2CEvidence<Int>
    var targetID: StudioH2CEvidence<Int>
}

struct StudioH2CTrayReport: Equatable, Sendable {
    var id: StudioH2CEvidence<Int>
    var filamentID: StudioH2CEvidence<String>
    var color: StudioH2CEvidence<String>
    var presetID: StudioH2CEvidence<String> = .missing
    var material: StudioH2CEvidence<String> = .missing
}

struct StudioH2CAMSUnitReport: Equatable, Sendable {
    var id: StudioH2CEvidence<Int>
    var typeCode: StudioH2CEvidence<Int>
    var bindingCode: StudioH2CEvidence<Int>
    var trays: StudioH2CEvidence<[StudioH2CTrayReport]>
}

struct StudioH2CAMSDomain: Equatable, Sendable {
    var units: StudioH2CEvidence<[StudioH2CAMSUnitReport]>
    var unitPresence: StudioH2CEvidence<String>
    var trayPresence: StudioH2CEvidence<String>
}

struct StudioH2CExtruderDomain: Equatable, Sendable {
    var count: StudioH2CEvidence<Int>
    var ids: StudioH2CEvidence<[Int]>
}

struct StudioH2CReportPatch: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case full, delta }
    var kind: Kind
    var usableFull: Bool
    var ams: StudioH2CDomainPatch<StudioH2CAMSDomain>
    var nozzles: StudioH2CDomainPatch<StudioH2CNozzleDomain>
    var extruders: StudioH2CDomainPatch<StudioH2CExtruderDomain>
    var rackSupported: StudioH2CDomainPatch<Bool>
}

struct StudioH2CTelemetryEvent: Equatable, Sendable {
    var report: StudioH2CReportPatch?
    var firmware: StudioH2CDomainPatch<String>
}

struct StudioH2CObservationReceipt: Equatable, Sendable {
    var receivedAt: Date
    var receivedUptime: TimeInterval
}

/// Supplied by the authenticated caller; this type does not authenticate it.
struct StudioH2CObservationBinding: Equatable, Sendable {
    var deviceKey: String
    var transportSessionID: UUID
    var selectionGeneration: UInt64
    var connectionGeneration: UInt64
}

struct StudioH2CStampedEvidence<Value: Equatable & Sendable>: Equatable, Sendable {
    var evidence: StudioH2CEvidence<Value> = .missing
    var receipt: StudioH2CObservationReceipt?
}

struct StudioH2CObservedMaterialSelection: Equatable, Sendable {
    var materialIndex: Int
    var amsID: Int
    var trayID: Int
}

struct StudioH2CInventoryProjection: Equatable, Sendable {
    var context: StudioH2CReviewContext
    var statusObservedAt: Date
    var inventoryObservedAt: Date
    var firmware: StudioH2CEvidence<String>
    var rackSupported: StudioH2CEvidence<Bool>
    var materials: [StudioH2CMaterialAssignment]
    var physicalNozzles: StudioH2CEvidence<[StudioH2CPhysicalNozzle]>
    var transportAuthorized: Bool { false }
    var readyToPrint: Bool { false }
}

/// Pure read model. There are no clocks, credentials, queries or control APIs.
struct StudioH2CObservedInventory: Equatable, Sendable {
    private(set) var binding: StudioH2CObservationBinding?
    private(set) var inventoryGeneration: UInt64 = 0
    private(set) var statusGeneration: UInt64 = 0
    private(set) var ams = StudioH2CStampedEvidence<StudioH2CAMSDomain>()
    private(set) var nozzles = StudioH2CStampedEvidence<StudioH2CNozzleDomain>()
    private(set) var extruders = StudioH2CStampedEvidence<StudioH2CExtruderDomain>()
    private(set) var rackSupported = StudioH2CStampedEvidence<Bool>()
    private(set) var firmware = StudioH2CStampedEvidence<String>()
    private var lastReceipt: StudioH2CObservationReceipt?

    init(binding: StudioH2CObservationBinding) { self.binding = binding }

    mutating func retire() throws {
        var next = self
        try Self.advance(&next.inventoryGeneration)
        try Self.advance(&next.statusGeneration)
        next.binding = nil; next.clear()
        self = next
    }

    /// Rebinding is explicit. An old callback cannot silently create a session.
    mutating func reset(to binding: StudioH2CObservationBinding) throws {
        guard !binding.deviceKey.isEmpty else { throw StudioH2CMappingError.invalid("observation binding") }
        var next = self
        try Self.advance(&next.inventoryGeneration)
        try Self.advance(&next.statusGeneration)
        next.binding = binding; next.clear()
        self = next
    }

    mutating func consume(_ event: StudioH2CTelemetryEvent, receipt: StudioH2CObservationReceipt,
                          binding: StudioH2CObservationBinding) throws {
        guard self.binding == binding, !binding.deviceKey.isEmpty else { throw StudioH2CMappingError.reviewChanged }
        try Self.validReceipt(receipt)
        if let lastReceipt, receipt.receivedUptime < lastReceipt.receivedUptime || receipt.receivedAt < lastReceipt.receivedAt {
            throw StudioH2CMappingError.staleTelemetry
        }
        var next = self
        if let report = event.report {
            let replaceMissing = report.kind == .full && report.usableFull
            if replaceMissing || report.ams.isReported || report.nozzles.isReported || report.extruders.isReported {
                try Self.advance(&next.inventoryGeneration)
            }
            Self.apply(report.ams, to: &next.ams, receipt: receipt, replaceMissing: replaceMissing)
            Self.apply(report.nozzles, to: &next.nozzles, receipt: receipt, replaceMissing: replaceMissing)
            Self.apply(report.extruders, to: &next.extruders, receipt: receipt, replaceMissing: replaceMissing)
            let oldRack = next.rackSupported.evidence
            Self.apply(report.rackSupported, to: &next.rackSupported, receipt: receipt, replaceMissing: replaceMissing)
            if next.rackSupported.evidence != oldRack { try Self.advance(&next.statusGeneration) }
        }
        let oldFirmware = next.firmware.evidence
        Self.apply(event.firmware, to: &next.firmware, receipt: receipt, replaceMissing: false)
        if next.firmware.evidence != oldFirmware { try Self.advance(&next.statusGeneration) }
        next.lastReceipt = receipt
        self = next
    }

    func project(selections: [StudioH2CObservedMaterialSelection], reviewed: StudioH2CReviewContext,
                 current: StudioH2CReviewContext, now: StudioH2CObservationReceipt) throws -> StudioH2CInventoryProjection {
        guard reviewed == current, let binding,
              current.deviceKey == binding.deviceKey,
              current.selectionGeneration == binding.selectionGeneration,
              current.connectionGeneration == binding.connectionGeneration,
              current.inventoryGeneration == inventoryGeneration,
              current.statusGeneration == statusGeneration else { throw StudioH2CMappingError.reviewChanged }
        guard [current.archiveSHA256, current.gcodeSHA256, current.sliceSHA256].allSatisfy({
            $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }) else { throw StudioH2CMappingError.invalid("review identity or artifact hashes") }
        try Self.validReceipt(now)
        if let lastReceipt,
           now.receivedAt < lastReceipt.receivedAt || now.receivedUptime < lastReceipt.receivedUptime {
            throw StudioH2CMappingError.staleTelemetry
        }
        let amsValue = try Self.require(ams.evidence, "AMS report")
        let nozzleValue = try Self.require(nozzles.evidence, "nozzle report")
        let extruderValue = try Self.require(extruders.evidence, "extruder report")
        let firmwareValue = try Self.require(firmware.evidence, "firmware")
        let rackValue = try Self.require(rackSupported.evidence, "rack capability")
        let inventoryReceipts = try [Self.fresh(ams, "AMS report", now), Self.fresh(nozzles, "nozzle report", now),
                                     Self.fresh(extruders, "extruder report", now)]
        let statusReceipts = try [Self.fresh(firmware, "firmware", now), Self.fresh(rackSupported, "rack capability", now)]
        let count = try Self.require(extruderValue.count, "physical extruder count")
        let ids = try Self.require(extruderValue.ids, "physical extruder identities")
        guard count == 2, ids.count == 2, Set(ids) == Set([0, 1]) else {
            throw StudioH2CMappingError.unsupported("unverified bounded dual-extruder topology")
        }
        let sourceNozzles = try Self.require(nozzleValue.inventory, "physical nozzle inventory")
        var seenNozzles = Set<Int>()
        let physical = try sourceNozzles.map { source -> StudioH2CPhysicalNozzle in
            let id = try Self.require(source.id, "physical nozzle ID")
            guard id == 0 || id == 1 || (0x10...0x1f).contains(id) else {
                throw StudioH2CMappingError.unsupported("physical nozzle namespace")
            }
            guard seenNozzles.insert(id).inserted else { throw StudioH2CMappingError.invalid("duplicate physical nozzle ID") }
            return .init(position: id, status: source.status,
                         diameter: try Self.require(source.diameter, "physical nozzle diameter"),
                         flow: Self.flow(source.type), wear: source.wear, filamentID: source.filamentID, color: source.color)
        }
        let units = try Self.require(amsValue.units, "AMS inventory")
        let unitFlags = try Self.require(amsValue.unitPresence, "AMS presence flags")
        let trayFlags = try Self.require(amsValue.trayPresence, "tray presence flags")
        var unitsByID: [Int: StudioH2CAMSUnitReport] = [:]
        for unit in units {
            let id = try Self.require(unit.id, "AMS ID")
            guard unitsByID[id] == nil else { throw StudioH2CMappingError.invalid("duplicate AMS ID") }
            unitsByID[id] = unit
        }
        guard (1...32).contains(selections.count), Set(selections.map(\.materialIndex)).count == selections.count else {
            throw StudioH2CMappingError.invalid("material selection")
        }
        let materials = try selections.map { selection -> StudioH2CMaterialAssignment in
            guard (0...31).contains(selection.materialIndex), (0...253).contains(selection.amsID),
                  (0...255).contains(selection.trayID) else { throw StudioH2CMappingError.unsupported("external or material namespace") }
            guard let unit = unitsByID[selection.amsID] else { throw StudioH2CMappingError.missing("selected AMS") }
            let type = try Self.require(unit.typeCode, "AMS type")
            let binding = try Self.require(unit.bindingCode, "AMS physical binding")
            guard binding == 0 || binding == 1 else { throw StudioH2CMappingError.unknown("AMS physical binding") }
            let trays = try Self.require(unit.trays, "AMS trays")
            var traysByID: [Int: StudioH2CTrayReport] = [:]
            for tray in trays {
                let id = try Self.require(tray.id, "tray ID")
                guard traysByID[id] == nil else { throw StudioH2CMappingError.invalid("duplicate tray ID") }
                traysByID[id] = tray
            }
            guard let tray = traysByID[selection.trayID] else { throw StudioH2CMappingError.missing("selected tray") }
            let (unitBit, trayBit) = try Self.presenceBits(ams: selection.amsID, tray: selection.trayID, type: type)
            let unitPresent = try Self.hexBit(unitFlags, unitBit)
            let trayPresent = try Self.hexBit(trayFlags, trayBit)
            return .init(materialIndex: selection.materialIndex,
                         slot: .init(amsID: selection.amsID, slotID: selection.trayID,
                                     present: .known(unitPresent && trayPresent), boundPhysicalExtruders: .known([binding]),
                                     filamentID: try Self.require(tray.filamentID, "filament identity"),
                                     color: try Self.require(tray.color, "filament color")))
        }
        return .init(context: current, statusObservedAt: statusReceipts.map(\.receivedAt).min()!,
                     inventoryObservedAt: inventoryReceipts.map(\.receivedAt).min()!, firmware: .known(firmwareValue),
                     rackSupported: .known(rackValue), materials: materials, physicalNozzles: .known(physical))
    }

    private mutating func clear() {
        ams = .init(); nozzles = .init(); extruders = .init(); rackSupported = .init(); firmware = .init(); lastReceipt = nil
    }
    private static func advance(_ value: inout UInt64) throws {
        guard value < UInt64.max else { throw StudioH2CMappingError.invalid("generation extent") }
        value += 1
    }
    private static func apply<T: Equatable & Sendable>(_ patch: StudioH2CDomainPatch<T>, to state: inout StudioH2CStampedEvidence<T>,
                                 receipt: StudioH2CObservationReceipt, replaceMissing: Bool) {
        switch patch {
        case .unreported: if replaceMissing { state = .init() }
        case .reported(let value): state = .init(evidence: value, receipt: receipt)
        }
    }
    private static func require<T: Equatable & Sendable>(_ evidence: StudioH2CEvidence<T>, _ field: String) throws -> T {
        switch evidence {
        case .known(let value): return value
        case .missing: throw StudioH2CMappingError.missing(field)
        case .unknown: throw StudioH2CMappingError.unknown(field)
        }
    }
    private static func validReceipt(_ value: StudioH2CObservationReceipt) throws {
        guard value.receivedUptime.isFinite, value.receivedUptime >= 0,
              value.receivedAt.timeIntervalSince1970.isFinite else { throw StudioH2CMappingError.staleTelemetry }
    }
    private static func fresh<T: Equatable & Sendable>(_ state: StudioH2CStampedEvidence<T>, _ field: String,
                                 _ now: StudioH2CObservationReceipt) throws -> StudioH2CObservationReceipt {
        guard let receipt = state.receipt else { throw StudioH2CMappingError.missing(field) }
        let monotonicAge = now.receivedUptime - receipt.receivedUptime
        let wallAge = now.receivedAt.timeIntervalSince(receipt.receivedAt)
        guard [monotonicAge, wallAge].allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 30 }) else {
            throw StudioH2CMappingError.staleTelemetry
        }
        return receipt
    }
    private static func flow(_ value: StudioH2CEvidence<String>) -> StudioH2CEvidence<StudioH2CNozzleFlow> {
        switch value {
        case .missing: return .missing
        case .unknown(let reason): return .unknown(reason)
        case .known(let type):
            guard type.count >= 4 else { return .unknown("no packed nozzle flow") }
            switch type.dropFirst().first {
            case "S", "A", "X": return .known(.standard)
            case "H", "E": return .known(.highFlow)
            case "U": return .known(.tpuFlow)
            case "B": return .known(.e3dHighFlow)
            default: return .unknown("unknown or legacy nozzle flow")
            }
        }
    }
    static func presenceBits(ams: Int, tray: Int, type: Int) throws -> (Int, Int) {
        if [1, 2, 3].contains(type), (0..<4).contains(ams), (0..<4).contains(tray) { return (ams, ams * 4 + tray) }
        if type == 4, (128..<136).contains(ams), tray == 0 { return (4 + ams - 128, 16 + ams - 128) }
        // The shared type5 sensor domain is not qualified for this H2C slice.
        throw StudioH2CMappingError.unsupported("AMS presence address domain")
    }
    static func hexBit(_ text: String, _ bit: Int) throws -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.allSatisfy({ Self.nibble($0) != nil }) else { throw StudioH2CMappingError.unknown("presence flags") }
        let index = bit / 4
        guard index < bytes.count else { return false }
        return Self.nibble(bytes[bytes.count - 1 - index])! & (1 << (bit % 4)) != 0
    }
    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte { case 48...57: return byte - 48; case 65...70: return byte - 55; case 97...102: return byte - 87; default: return nil }
    }
}
