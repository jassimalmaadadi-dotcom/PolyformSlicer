import Foundation

/// A direct-connected rack has a stable tool address even when its hotend
/// is on the toolhead. The vendor's pinned nozzle and filament parsers use
/// that address for the fixed tray mapping (AMS 3H or AMS 3P).
enum RackPrintModel: String {
    case h3c = "Bambu Lab H3C"
    case p3c = "Bambu Lab P3C"

    init?(code: String?) {
        switch code {
        case "N10", "N10-V2": self = .h3c
        case "N11", "N11-V2": self = .p3c
        default: return nil
        }
    }

    var slotCount: Int { self == .h3c ? 9 : 7 }
    var trayBase: Int { self == .h3c ? 28 : 37 }
    var amsType: UInt64 { self == .h3c ? 6 : 7 }
    var amsPresenceBit: Int { self == .h3c ? 13 : 14 }
    var holderTypeBits: Int { self == .h3c ? 2 : 4 }
}

struct RackPrintReview {
    struct Feed: Equatable, Hashable {
        let ams: Int
        let slot: Int
        let material: String
        let color: String
        let filamentID: String
        let presetID: String
        let diameterUM: Int
        let flow: Int

        var address: Int { (ams << 8) | slot }
    }

    let model: RackPrintModel
    let serialSHA256: String
    let feeds: Set<Feed>

    init?(_ value: Any, request: StudioProjectFileRequest) {
        guard let review = value as? [String: Any], Set(review.keys) == ["printer_model", "printer_serial_sha256", "feeds"],
              let name = review["printer_model"] as? String, let model = RackPrintModel(rawValue: name),
              let serial = review["printer_serial_sha256"] as? String, LinkJSON.isHex(serial, count: 64),
              let entries = review["feeds"] as? [[String: Any]], (1...model.slotCount).contains(entries.count),
              request.useAMS, request.nozzleMapping == nil,
              model != .h3c || request.flowCalibration == 0 else { return nil }
        var selected: [Int: Feed] = [:]
        for entry in entries {
            guard Set(entry.keys) == ["ams_id", "slot_id", "material", "color", "filament_id", "preset_id", "nozzle_diameter_um", "nozzle_flow"],
                  let ams = LinkJSON.int(entry["ams_id"]), (32...63).contains(ams),
                  let slot = LinkJSON.int(entry["slot_id"]), (0..<model.slotCount).contains(slot),
                  let material = Self.text(entry["material"]), !material.isEmpty,
                  let color = Self.color(entry["color"]), color == entry["color"] as? String,
                  let filamentID = Self.text(entry["filament_id"]), let presetID = Self.text(entry["preset_id"]),
                  let diameter = LinkJSON.int(entry["nozzle_diameter_um"]), [200, 400, 600, 800].contains(diameter),
                  let flow = LinkJSON.int(entry["nozzle_flow"]), (0...1).contains(flow) else { return nil }
            let feed = Feed(ams: ams, slot: slot, material: material, color: color, filamentID: filamentID,
                            presetID: presetID, diameterUM: diameter, flow: flow)
            guard selected.updateValue(feed, forKey: feed.address) == nil else { return nil }
        }
        guard Set(selected.values.map(\.diameterUM)).count == 1 else { return nil }
        var used = Set<Int>()
        for (tray, mapping) in zip(request.amsMapping, request.amsMapping2) {
            guard let ams = mapping["ams_id"], let slot = mapping["slot_id"] else { return nil }
            if tray == -1 && ams == 255 && slot == 255 { continue }
            let address = (ams << 8) | slot
            guard tray == model.trayBase + slot, selected[address] != nil, used.insert(address).inserted else { return nil }
        }
        guard used == Set(selected.keys) else { return nil }
        self.model = model
        serialSHA256 = serial
        feeds = Set(selected.values)
    }

    func matches(_ report: [String: Any]) -> Bool {
        guard RackPrintModel(code: report["printer_type"] as? String) == model,
              let device = report["device"] as? [String: Any],
              let holder = device["holder"] as? [String: Any], Self.integer(holder["stat"]) == 0,
              let flags = Self.integer(holder["info2"]), flags & 30 == model.holderTypeBits,
              let extruder = device["extruder"] as? [String: Any], let extruderState = Self.integer(extruder["state"]),
              extruderState & 15 == 1, let tools = extruder["info"] as? [[String: Any]], tools.count == 1,
              Self.integer(tools[0]["id"]) == 0,
              let nozzleReport = device["nozzle"] as? [String: Any], let nozzles = nozzleReport["info"] as? [[String: Any]],
              let state = Self.integer(nozzleReport["state"]), state & 0xff == 0,
              let connected = Self.integer(nozzleReport["hc"]), let exists = Self.integer(nozzleReport["exist"]),
              nozzles.count <= model.slotCount + 1,
              let ams = report["ams"] as? [String: Any], let units = ams["ams"] as? [[String: Any]],
              let unitBits = Self.hex(ams["ams_exist_bits"]), unitBits & (1 << model.amsPresenceBit) != 0,
              let trayBits = Self.hex(ams["tray_exist_bits"]) else { return false }
        let rackUnits = units.filter { Self.hex($0["info"]).map { $0 & 15 == model.amsType } == true }
        guard rackUnits.count == 1, let rack = rackUnits.first, let amsID = Self.integer(rack["id"]), (32...63).contains(amsID),
              units.filter({ Self.integer($0["id"]) == amsID }).count == 1,
              let wiring = Self.hex(rack["info"]), [0, 14].contains((wiring >> 8) & 15),
              let trays = rack["tray"] as? [[String: Any]], trays.count <= model.slotCount else { return false }
        var trayByAddress: [Int: [String: Any]] = [:]
        for tray in trays {
            guard let address = Self.integer(tray["id"]), (0..<model.slotCount).contains(address),
                  trayByAddress.updateValue(tray, forKey: address) == nil else { return false }
        }
        var positions = Set<Int>(), addresses = Set<Int>(), matching = Set<Feed>()
        for nozzle in nozzles {
            guard let position = Self.integer(nozzle["id"]), position == 0 || (16..<(16 + model.slotCount)).contains(position),
                  positions.insert(position).inserted else { return false }
            if exists & (1 << position) == 0 {
                if position >= 16, let address = Self.integer(nozzle["addr_id"]), (0..<model.slotCount).contains(address),
                   connected & (1 << address) != 0 { return false }
                continue
            }
            guard let address = Self.integer(nozzle["addr_id"]), (0..<model.slotCount).contains(address),
                  addresses.insert(address).inserted, position == 0 || position == address + 16 else { return false }
            guard flags & (1 << (5 + address)) != 0, trayBits & (1 << (model.trayBase + address)) != 0,
                  let tray = trayByAddress[address], let material = Self.text(tray["tray_type"]), !material.isEmpty,
                  let color = Self.color(tray["tray_color"]), let diameter = Self.diameter(nozzle["diameter"]),
                  let type = nozzle["type"] as? String, type.utf8.count >= 4,
                  let flow = Self.flow(type), let status = Self.integer(nozzle["stat"]), status & 7 == 0 else { continue }
            let engagement = (status >> 6) & 7
            // AMS 3P cannot feed an unengaged tool. AMS 3H can load an empty
            // tool but a suspect or mismatched existing feed must stay blocked.
            guard engagement == 2 || (model == .h3c && engagement == 0) else { continue }
            if status & 0x1e0 != 0, Self.integer(nozzle["snow"]) != ((amsID << 8) | address) { continue }
            let observed = Feed(ams: amsID, slot: address, material: material, color: color,
                                filamentID: tray["tray_info_idx"] as? String ?? "", presetID: tray["setting_id"] as? String ?? "",
                                diameterUM: diameter, flow: flow)
            if feeds.contains(observed) { matching.insert(observed) }
        }
        return matching == feeds
    }

    static func integer(_ value: Any?) -> Int? {
        let number = (value as? String).flatMap(Int.init) ?? LinkJSON.int(value)
        guard let number, number >= 0 else { return nil }
        return number
    }

    private static func hex(_ value: Any?) -> UInt64? {
        guard let text = value as? String, (1...16).contains(text.utf8.count),
              text.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
        return UInt64(text, radix: 16)
    }

    private static func text(_ value: Any?) -> String? {
        guard let text = value as? String, text.utf8.count <= 100,
              text.utf8.allSatisfy({ (32..<127).contains($0) }) else { return nil }
        return text
    }

    private static func color(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let color = text.hasPrefix("#") ? String(text.dropFirst()) : text
        guard [6, 8].contains(color.utf8.count), hex(color) != nil else { return nil }
        return "#" + color.uppercased()
    }

    private static func diameter(_ value: Any?) -> Int? {
        guard LinkJSON.bool(value) == nil else { return nil }
        let size = (value as? String).flatMap(Double.init) ?? (value as? NSNumber)?.doubleValue
        guard let size, [0.2, 0.4, 0.6, 0.8].contains(size) else { return nil }
        return Int(size * 1000)
    }

    private static func flow(_ type: String) -> Int? {
        switch type.dropFirst().first {
        case "S", "A", "X": return 0
        case "H", "E": return 1
        default: return nil
        }
    }
}
