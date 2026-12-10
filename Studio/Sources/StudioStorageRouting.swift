import CoreFoundation
import CryptoKit
import Foundation
import PrinterFileTransfer

/// A downloaded plate's own completed routing. Nothing comes from the open
/// project or the archive filename. Group IDs are logical IDs, never hotend IDs.
struct StudioStorageRouting: Equatable, Sendable {
    struct Nozzle: Equatable, Sendable {
        let group: Int, extruder: Int, flow: Int
        let diameter: Double
    }
    struct Material: Equatable, Sendable {
        let id: Int
        let groups: [Int]
    }
    let mode: String
    let dynamic: Bool
    let nozzles: [Nozzle]
    let materials: [Material]
    let sequence: [Int]       // processor convention: zero-based material IDs
    let nozzleSequence: [Int]
    let extrusionMoves: Int
    let gcodeSHA256: String

    var completed: StudioCompletedRouting {
        get throws {
            try StudioCompletedRouting(["mode": mode, "dynamic": dynamic,
                "manual_assignments_verified": true, "checked_extrusion_moves": extrusionMoves,
                "filament_sequence": sequence,
                "completed": materials.map { material in
                    ["material": material.id, "nozzles": material.groups.compactMap { group -> [String: Any]? in
                        guard let nozzle = nozzles.first(where: { $0.group == group }) else { return nil }
                        return ["logical_extruder": nozzle.extruder, "volume_type": nozzle.flow, "nozzle_group": group]
                    }] as [String: Any]
                }])
        }
    }
    static let unavailable = "This file's slice is incomplete (its nozzle choices or filament order). Export a fresh sliced 3MF to print it from Polyform Slicer."
    static let gcodeLimit = 64 << 20
    static let sequenceLimit = 1_000_000

    /// bbs_3mf.cpp writes group_id/<nozzle> in slice_info and the exact
    /// one-based material/nozzle sequence in Metadata/filament_sequence.json.
    /// Cross-check those against this exact plate member, including Tn Hgroup
    /// (GCodeProcessor::process_T) and M1020 S<n> Hgroup. Special unload/selector
    /// tools are ignored exactly as non-material selections, never remapped.
    static func read(plate: StudioStorageModelInfo.Plate, sequences: [String: Any], gcode: Data) throws -> Self {
        func require(_ value: Bool) throws { if !value { throw StudioProblem.message(unavailable) } }
        try require(plate.routingProblem == nil && gcode.count <= gcodeLimit && !gcode.isEmpty)
        let ids = plate.filaments.map(\.id)
        try require(!ids.isEmpty && ids.count <= 32 && Set(ids).count == ids.count && ids.allSatisfy { (1...32).contains($0) })
        try require(plate.nozzleDiameters.count == 2 && plate.nozzleDiameters.allSatisfy { $0.isFinite && $0 > 0 && $0 <= 2 })
        try require(plate.filamentMaps.count >= (ids.max() ?? 0) && plate.filamentMaps.count <= 32 && plate.filamentMaps.allSatisfy { (1...2).contains($0) })
        let nozzles = plate.routingNozzles
        try require(!nozzles.isEmpty && nozzles.count <= 256 && Set(nozzles.map(\.group)).count == nozzles.count)
        for nozzle in nozzles {
            try require((0...255).contains(nozzle.group) && (1...2).contains(nozzle.extruder) && [0, 1, 3].contains(nozzle.flow))
            try require(nozzle.diameter.isFinite && abs(nozzle.diameter - plate.nozzleDiameters[nozzle.extruder - 1]) < 0.001)
        }
        let materials = try plate.filaments.map { filament -> Material in
            let groups = filament.groups
            try require(!groups.isEmpty && groups.count <= 256 && Set(groups).count == groups.count)
            for group in groups {
                guard let nozzle = nozzles.first(where: { $0.group == group }) else { throw StudioProblem.message(unavailable) }
                try require(nozzle.extruder == plate.filamentMaps[filament.id - 1])
                if !plate.dynamicNozzleMap {
                    try require(groups.count == 1 && filament.flow == nozzle.flow && filament.diameter.map { abs($0 - nozzle.diameter) < 0.001 } == true)
                }
            }
            return Material(id: filament.id, groups: groups)
        }
        try require(Set(materials.flatMap(\.groups)) == Set(nozzles.map(\.group)))
        guard let entry = sequences["plate_\(plate.index)"] as? [String: Any] else { throw StudioProblem.message(unavailable) }
        let key = plate.dynamicNozzleMap ? "filament_sequence" : "sequence"
        guard let sequence = integers(entry[key]), let nozzleSequence = integers(entry["nozzle_sequence"]) else { throw StudioProblem.message(unavailable) }
        try require(!sequence.isEmpty && sequence.count <= sequenceLimit && sequence.count == nozzleSequence.count && Set(sequence) == Set(ids))
        for (material, group) in zip(sequence, nozzleSequence) {
            try require(materials.first(where: { $0.id == material })?.groups.contains(group) == true)
        }
        guard let text = String(data: gcode, encoding: .utf8), !text.contains("\0") else { throw StudioProblem.message(unavailable) }
        var config: [String: String] = [:], inside = false, blocks = 0, moves = 0
        var tools: [(Int, Int)] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            try require(line.utf8.count <= 65_536)
            let raw = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw == "; CONFIG_BLOCK_START" { blocks += 1; inside = true; continue }
            if raw == "; CONFIG_BLOCK_END" { inside = false; continue }
            if inside, raw.hasPrefix("; "), let equals = raw.firstIndex(of: "=") {
                let name = raw[raw.index(raw.startIndex, offsetBy: 2)..<equals].trimmingCharacters(in: .whitespaces)
                if ["filament_map_mode", "filament_map", "filament_nozzle_map", "filament_volume_map", "nozzle_diameter", "filament_type", "filament_ids", "filament_colour"].contains(name) {
                    try require(config[name] == nil)
                    config[name] = raw[raw.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            let code = raw.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
            let tokens = code.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let command = tokens.first else { continue }
            if command == "G0" || command == "G1" {
                if tokens.dropFirst().contains(where: { $0.hasPrefix("E") && Double($0.dropFirst()).map { $0.isFinite && $0 > 0 } == true }),
                   tokens.dropFirst().contains(where: { $0.hasPrefix("X") || $0.hasPrefix("Y") }) { moves += 1 }
            }
            var material: Int?
            if command.hasPrefix("T") { material = Int(command.dropFirst()) }
            else if command == "M1020" { material = tokens.dropFirst().first(where: { $0.hasPrefix("S") }).flatMap { Int($0.dropFirst()) } }
            guard let material else { continue }
            if material >= 255 { continue } // unload/maintenance commands; not a material ID
            try require((0..<32).contains(material) && ids.contains(material + 1))
            let hs = tokens.dropFirst().filter { $0.hasPrefix("H") }
            try require(hs.count <= 1)
            let declared = hs.first.flatMap { Int($0.dropFirst()) } ?? -1
            if !hs.isEmpty { try require(Int(hs[0].dropFirst()) != nil) }
            let groups = materials.first(where: { $0.id == material + 1 })!.groups
            let group: Int
            if declared == -1 { try require(groups.count == 1); group = groups[0] }
            else { try require(groups.contains(declared)); group = declared }
            if tools.last?.0 != material || tools.last?.1 != group { tools.append((material, group)) }
            try require(tools.count <= sequenceLimit)
        }
        try require(blocks == 1 && !inside && moves > 0)
        guard let mode = config["filament_map_mode"], StudioFilamentMappingMode(rawValue: mode) != nil else { throw StudioProblem.message(unavailable) }
        let maps = config["filament_map"].flatMap(integerList)
        try require(maps == plate.filamentMaps)
        let diameters = config["nozzle_diameter"]?.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        try require(diameters == plate.nozzleDiameters)
        guard let types = config["filament_type"].flatMap(StudioSettingStringVectorCodec.decode),
              let profileIDs = config["filament_ids"].flatMap(StudioSettingStringVectorCodec.decode),
              let colors = config["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) else { throw StudioProblem.message(unavailable) }
        try require(types.count == plate.filamentMaps.count && profileIDs.count == types.count && colors.count == types.count)
        for filament in plate.filaments {
            try require(!filament.material.isEmpty && !filament.filamentID.isEmpty &&
                types[filament.id - 1] == filament.material && profileIDs[filament.id - 1] == filament.filamentID &&
                colors[filament.id - 1].uppercased() == filament.color.uppercased())
        }
        if !plate.dynamicNozzleMap {
            guard let groups = config["filament_nozzle_map"].flatMap(integerList), let flows = config["filament_volume_map"].flatMap(integerList) else { throw StudioProblem.message(unavailable) }
            try require(groups.count == plate.filamentMaps.count && flows.count == groups.count)
            for material in materials {
                try require(groups[material.id - 1] == material.groups[0] && flows[material.id - 1] == nozzles.first(where: { $0.group == material.groups[0] })?.flow)
            }
        }
        var expected: [(Int, Int)] = []
        for (material, group) in zip(sequence, nozzleSequence) where expected.last?.0 != material - 1 || expected.last?.1 != group { expected.append((material - 1, group)) }
        try require(tools.count == expected.count && zip(tools, expected).allSatisfy { $0.0.0 == $0.1.0 && $0.0.1 == $0.1.1 })
        return Self(mode: mode, dynamic: plate.dynamicNozzleMap, nozzles: nozzles, materials: materials,
                    sequence: sequence.map { $0 - 1 }, nozzleSequence: nozzleSequence, extrusionMoves: moves,
                    gcodeSHA256: SHA256.hash(data: gcode).map { String(format: "%02x", $0) }.joined())
    }
    /// Bound nesting and reject duplicate JSON keys before Foundation decodes
    /// them; a different reader must not choose another plate/sequence value.
    static func sequenceJSON(_ data: Data) throws -> [String: Any] {
        guard data.count <= StudioStorageModelInfo.metadataLimit else { throw StudioStorageZip.Failure.tooLarge }
        var reader = SequenceJSONGuard(bytes: Array(data))
        try reader.value(depth: 0); reader.space()
        guard reader.offset == data.count,
              let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw StudioStorageZip.Failure.corrupt }
        return result
    }
    private struct SequenceJSONGuard {
        let bytes: [UInt8]
        var offset = 0
        mutating func space() { while offset < bytes.count && [9, 10, 13, 32].contains(bytes[offset]) { offset += 1 } }
        mutating func take(_ byte: UInt8) throws { space(); guard offset < bytes.count, bytes[offset] == byte else { throw StudioStorageZip.Failure.corrupt }; offset += 1 }
        mutating func string() throws -> String {
            space(); let start = offset; try take(34)
            var escaped = false
            while offset < bytes.count {
                let byte = bytes[offset]; offset += 1
                if !escaped && byte == 34 {
                    guard let key = try JSONSerialization.jsonObject(with: Data(bytes[start..<offset]), options: [.fragmentsAllowed]) as? String else { throw StudioStorageZip.Failure.corrupt }
                    return key
                }
                if escaped { escaped = false } else if byte == 92 { escaped = true }
            }
            throw StudioStorageZip.Failure.corrupt
        }
        mutating func value(depth: Int) throws {
            space(); guard depth <= 8, offset < bytes.count else { throw StudioStorageZip.Failure.corrupt }
            if bytes[offset] == 123 {
                offset += 1; space(); var keys = Set<String>()
                if offset < bytes.count, bytes[offset] == 125 { offset += 1; return }
                while true {
                    let key = try string(); guard keys.insert(key).inserted else { throw StudioStorageZip.Failure.corrupt }
                    try take(58); try value(depth: depth + 1); space()
                    guard offset < bytes.count else { throw StudioStorageZip.Failure.corrupt }
                    if bytes[offset] == 125 { offset += 1; return }; try take(44)
                }
            } else if bytes[offset] == 91 {
                offset += 1; space(); var count = 0
                if offset < bytes.count, bytes[offset] == 93 { offset += 1; return }
                while true {
                    count += 1; guard count <= StudioStorageRouting.sequenceLimit else { throw StudioStorageZip.Failure.tooLarge }
                    try value(depth: depth + 1); space(); guard offset < bytes.count else { throw StudioStorageZip.Failure.corrupt }
                    if bytes[offset] == 93 { offset += 1; return }; try take(44)
                }
            } else if bytes[offset] == 34 { _ = try string() }
            else {
                let start = offset
                while offset < bytes.count && ![9, 10, 13, 32, 44, 93, 125].contains(bytes[offset]) { offset += 1 }
                guard offset > start else { throw StudioStorageZip.Failure.corrupt }
            }
        }
    }

    static func integers(_ value: Any?) -> [Int]? {
        guard let values = value as? [NSNumber], values.count <= sequenceLimit,
              values.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite && $0.doubleValue.rounded() == $0.doubleValue && (0...255).contains($0.doubleValue) }) else { return nil }
        return values.map(\.intValue)
    }
    static func integerList(_ text: String) -> [Int]? {
        let parts = text.split(whereSeparator: { $0 == "," || $0 == " " })
        let values = parts.compactMap { Int($0) }
        return !parts.isEmpty && parts.count == values.count ? values : nil
    }
    static func flow(_ text: String?) -> Int? {
        switch text { case "Standard": return 0; case "High Flow": return 1; case "TPU High Flow": return 3; default: return nil }
    }
}

/// Both remote storage and MQTT are bound separately. A relay session change
/// cannot retain a recommendation from an older file/inventory/control session.
struct StudioStoragePrintBinding: Equatable {
    let printerSHA256: String
    let mqttSession: UUID
    let remoteStorage: StudioFileTransferIdentity?
}
struct StudioStorageHotendReview: Equatable {
    let binding: StudioStoragePrintBinding
    let archiveSHA256: String
    let plate: StudioStorageModelInfo.Plate
    let inventory: StudioPrinterSyncInventory
    let ams: StudioPrinterSyncInventory
    let filaments: [StudioBridgePrintFilament]
    let replacementTarget: Int?
}
struct StudioStorageHotendSelection: Equatable {
    let review: StudioStorageHotendReview
    let recommended: [Int]
    var mapping: [Int]

    static func requiredKeys(_ routing: StudioStorageRouting, filaments: [StudioBridgePrintFilament]) -> [Int] {
        routing.dynamic ? routing.materials.flatMap(\.groups) : filaments.map(\.index)
    }
    @MainActor static func request(review: StudioStorageHotendReview, nozzles: [StudioBridgePrintPlan.ReportedNozzle],
        send: ([String: Any]) async throws -> [String: Any], current: () -> StudioStorageHotendReview?) async throws -> Self {
        guard let routing = review.plate.routing, current() == review else { throw StudioProblem.message(StudioStorageRouting.unavailable) }
        var body: [String: Any]
        if routing.dynamic { body = try StudioBridgePrintPlan.nozzleQueryV1(routing: routing.completed, diameters: review.plate.nozzleDiameters) }
        else { body = try StudioBridgePrintPlan.nozzleQueryV0(filaments: review.filaments, routing: routing.completed,
            diameters: review.plate.nozzleDiameters, changeSequence: routing.sequence, nozzles: nozzles,
            replacementTarget: review.replacementTarget, calibration: 2, manualMode: 0) }
        body["command"] = "get_auto_nozzle_mapping"
        let reply = try await send(body)
        try Task.checkCancellation()
        guard let mapping = StudioPrintHotendChoice.mapping(reply, dynamic: routing.dynamic,
            requiredKeys: requiredKeys(routing, filaments: review.filaments), replacementTarget: review.replacementTarget) else {
            throw StudioProblem.message("The printer didn't assign every required hotend. Check its inventory and ask again.")
        }
        let result = Self(review: review, recommended: mapping, mapping: mapping)
        guard result.valid(for: current()) else { throw StudioProblem.message("The file, printer or setup changed, or a hotend is incompatible. Ask again.") }
        return result
    }

    func valid(for current: StudioStorageHotendReview?) -> Bool {
        guard current == review, let routing = review.plate.routing else { return false }
        let keys = Self.requiredKeys(routing, filaments: review.filaments)
        guard StudioPrintHotendChoice.mapping(["result": "success", "version": routing.dynamic ? 1 : 0, "mapping": mapping], dynamic: routing.dynamic,
            requiredKeys: keys, replacementTarget: review.replacementTarget) != nil else { return false }
        // Every assigned position must exist in this exact healthy inventory
        // and match the sliced side/diameter/flow, including printer choices.
        for material in routing.materials {
            for group in material.groups {
                let key = routing.dynamic ? group : material.id - 1
                guard mapping.indices.contains(key), let logical = routing.nozzles.first(where: { $0.group == group }),
                      let physical = review.inventory.nozzles.first(where: {
                          $0.id.map { StudioPrintHotendChoice.wirePosition($0, replacementTarget: review.replacementTarget) } == mapping[key]
                      }), let id = physical.id,
                      (id == 1 ? 1 : 2) == logical.extruder,
                      physical.diameter.map({ abs($0 - logical.diameter) < 0.001 }) == true,
                      physical.flowName == [0: "Standard", 1: "High Flow", 3: "TPU High Flow"][logical.flow],
                      StudioPrintHotendChoice.refusal(candidate: physical, selected: physical, dynamic: false) == nil else { return false }
            }
        }
        if routing.dynamic { return mapping == recommended }
        for filament in review.filaments {
            guard recommended.indices.contains(filament.index), mapping.indices.contains(filament.index) else { return false }
            if mapping[filament.index] == recommended[filament.index] { continue }
            let nozzles = review.inventory.nozzles
            let source = nozzles.first { $0.id.map { StudioPrintHotendChoice.wirePosition($0, replacementTarget: review.replacementTarget) } == recommended[filament.index] }
            guard let candidate = nozzles.first(where: { $0.id.map { StudioPrintHotendChoice.wirePosition($0, replacementTarget: review.replacementTarget) } == mapping[filament.index] }),
                  StudioPrintHotendChoice.refusal(candidate: candidate, selected: source, dynamic: false) == nil else { return false }
        }
        return true
    }
}
