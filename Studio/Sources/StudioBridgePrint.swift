import Foundation
import SwiftUI

/// Print jobs sent through the Mac bridge, which uses Bambu's own networking
/// library exactly like Bambu Studio's "Send print job". The controller keeps
/// the durable record: a job is sent at most once and never retried.
struct StudioBridgePrintCapability: Decodable, Equatable, Sendable {
    let schema_version: Int
    let print_supported: Bool
    let blocking_job_id: UUID?
    let blocking_state: String?
}

struct StudioBridgePrintJob: Decodable, Equatable, Sendable {
    struct Event: Decodable, Equatable, Sendable {
        let event: String?
        let stage: String?
        let status: Int?
        let code: Int?
        let message: String?
        let observed: Bool?
        let return_code: Int?
    }
    let job_id: UUID
    let state: String
    let stage: String?
    let task_name: String
    let return_code: Int?
    let error: String?
    let acknowledged: Bool
    let events: [Event]

    var finished: Bool { ["sent", "printing", "failed", "uncertain"].contains(state) }

    /// Plain-English progress, matching Bambu Studio's sending messages.
    var headline: String {
        switch state {
        case "accepted", "sending":
            switch stage {
            case "create": return "Preparing the print job…"
            case "upload": return "Uploading to Bambu Cloud…"
            case "waiting", "sending", "record": return "Sending to the printer…"
            case "wait_printer": return "Waiting for the printer to start…"
            default: return "Sending print job…"
            }
        case "sent": return "Print job sent. Waiting for the printer to start…"
        case "printing": return "Printing started"
        case "failed": return "The print job was not sent"
        case "uncertain": return "Check the printer"
        default: return state.capitalized
        }
    }

    var detail: String? {
        switch state {
        case "failed":
            return "Nothing was printed. " + (error.map { "Reason: \(Self.reason($0, code: return_code))." } ?? "")
        case "uncertain":
            return "The job may have reached the printer, but its result is unknown. Check the printer's screen or Bambu Handy before sending again; Polyform Slicer will not resend it."
        default: return nil
        }
    }

    private static func reason(_ error: String, code: Int?) -> String {
        switch error {
        case "file_unavailable": return "the print file was missing on the computer"
        case "not_connected": return "the computer was not connected to Bambu Cloud"
        case "print_in_progress": return "another job was being sent"
        case "send_failed":
            switch code {
            case -2: return "could not connect to Bambu Cloud"
            case -17: return "timed out"
            case -18: return "canceled"
            case -20: return "upload failed"
            default: return "Bambu's library returned \(code.map(String.init) ?? "an error")"
            }
        default: return error.replacingOccurrences(of: "_", with: " ")
        }
    }
}

struct StudioBridgeNozzleMappingResult: Decodable, Sendable {
    struct Reply: Decodable, Sendable {
        let result: String?
        let reason: String?
        let errno: Int?
        let mapping: [Int]?
        let version: Int?
    }
    let request_id: UUID
    let reply: Reply?
}

/// One AMS / external slot the printer reports, from the home-network
/// inventory (the same report Bambu Studio's Device tab uses).
struct StudioBridgePrintSlot: Identifiable, Equatable {
    let amsID: Int
    let slotID: Int
    let material: String
    let color: String
    let filamentID: String
    /// 1 = left nozzle, 2 = right nozzle (slicer numbering).
    let extruder: Int
    var legacyTrayID: Int? = nil
    var settingID = ""
    var id: String { "\(amsID):\(slotID)" }
    var isExternal: Bool { amsID == 254 || amsID == 255 }
    /// Bambu's ams_mapping number for a tray (DevMapping / AmsMappingPopup:
    /// ams_id × 4 + tray for AMS and AMS 2 Pro; the unit's own ID, 128 and up,
    /// for single-slot AMS HT units). External spools are -1 in ams_mapping.
    /// (The 16+ numbering is only the slot-present bit position, not this.)
    var trayID: Int {
        if isExternal { return -1 }
        return legacyTrayID ?? (amsID >= 128 ? amsID + slotID : amsID * 4 + slotID)
    }
    var label: String {
        if isExternal { return "Ext" }
        if let legacyTrayID {
            let printer: StudioRackPrinter = legacyTrayID >= StudioRackPrinter.p3c.trayBase ? .p3c : .h3c
            return "\(printer.amsName) · Slot \(slotID + 1)"
        }
        if (0..<4).contains(amsID) { return String(UnicodeScalar(65 + amsID)!) + "\(slotID + 1)" }
        if amsID >= 128 { return "HT-" + String(UnicodeScalar(65 + amsID - 128)!) }
        return "AMS \(amsID) · \(slotID + 1)"
    }
}

extension StudioBridgePrintSlot {
    init(syncSlot: StudioPrinterSyncSlot, catalog: ProfileCatalogState) {
        self.init(amsID: syncSlot.amsID, slotID: syncSlot.trayID,
                  material: StudioPrinterSync.trayType(of: syncSlot, catalog: catalog),
                  color: syncSlot.color, filamentID: syncSlot.filamentID, extruder: syncSlot.logicalExtruder,
                  legacyTrayID: syncSlot.legacyTrayID, settingID: syncSlot.presetID)
    }
}

/// A used project filament and the slot it prints from.
struct StudioBridgePrintFilament: Identifiable, Equatable {
    let index: Int            // zero-based project filament
    let presetName: String
    let material: String
    let filamentID: String
    let color: String         // #RRGGBB
    let extruder: Int         // 1 left, 2 right (from the completed slice)
    var slot: StudioBridgePrintSlot?
    var settingID = ""
    var id: Int { index }
}

/// Bambu Studio's remaining-filament check in its send dialog (SelectMachineDialog::
/// CheckWarningFilamentRemain): the slots whose spool may run out during this print, with an
/// auto-refill group's spools counted together. Nothing is reported unless the printer gives
/// accurate amounts: "Update remaining capacity" on, and every AMS on the accurate estimate.
enum StudioFilamentRemainCheck {
    /// DevAmsTray::get_fila_remain_tolerance: ±5 %.
    static let tolerance = 0.05

    struct Shortfall: Equatable {
        /// The mapped slot first, then the other slots of its auto-refill group.
        let slots: [StudioFilamentSlot]
        /// Zero-based project filaments printed from that slot.
        let filaments: [Int]
        let neededGrams: Double
        let remainingGrams: Double
    }

    /// DevAmsTray::get_filament_remain_weight: the printer's own grams when it reports them, else
    /// the spool weight times the percentage. Nil when neither says anything is left to count.
    static func remainingGrams(_ tray: StudioPrinterTray) -> Double? {
        if let grams = tray.remainingGrams, grams > 0 { return grams }
        guard let weight = tray.weight, let percent = tray.remainingPercent else { return nil }
        let grams = (weight * percent / 100).rounded(.down)
        return grams > 0 ? grams : nil
    }

    /// `usedGrams`: zero-based project filament to the grams the sliced plate uses of it.
    /// `spoolGrams`: the spool inventory's grams for loaded spools (StudioSpoolInventory), used only
    /// for slots the printer gives no qualified amount for. The detection / accurate-estimate gate
    /// still applies to the printer's own figures; the result stays a note, never a stop.
    static func shortfalls(filaments: [StudioBridgePrintFilament], usedGrams: [Int: Double],
                           snapshot: StudioPrinterSnapshot?, spoolGrams: [StudioFilamentSlot: Double] = [:]) -> [Shortfall] {
        guard let snapshot else { return [] }
        var remain: [StudioFilamentSlot: Double] = [:]
        if snapshot.remainingDetectionEnabled == true, !snapshot.ams.isEmpty,
           snapshot.ams.allSatisfy({ $0.remainingEstimateVersion == 1 }) {
            for unit in snapshot.ams {
                guard let ams = unit.id.flatMap({ Int($0) }) else { continue }
                for tray in unit.trays {
                    guard let slot = tray.id.flatMap({ Int($0) }), let grams = remainingGrams(tray) else { continue }
                    remain[StudioFilamentSlot(amsID: ams, slotID: slot)] = grams
                }
            }
        }
        for (slot, grams) in spoolGrams where remain[slot] == nil && grams.isFinite && grams >= 0 { remain[slot] = grams }
        guard !remain.isEmpty else { return [] }
        var used: [StudioFilamentSlot: Double] = [:], indexes: [StudioFilamentSlot: [Int]] = [:]
        for filament in filaments {
            guard let mapped = filament.slot, let grams = usedGrams[filament.index], grams > 0 else { continue }
            let slot = StudioFilamentSlot(amsID: mapped.amsID, slotID: mapped.slotID)
            used[slot, default: 0] += grams
            indexes[slot, default: []].append(filament.index)
        }
        let groups = refillGroups(snapshot)
        var result: [Shortfall] = []
        // The desktop walks its slots in key order (AMS id, then slot id, as text).
        for slot in used.keys.sorted(by: { (String($0.amsID), String($0.slotID)) < (String($1.amsID), String($1.slotID)) }) {
            guard let have = remain[slot], let need = used[slot] else { continue }
            if have >= need * (1 - tolerance) {
                remain[slot] = max(have - need * (1 + tolerance), 0)
                continue
            }
            let mates = groups.first { $0.contains(slot) && $0.count > 1 }?.filter { $0 != slot } ?? []
            guard !mates.isEmpty else {
                result.append(.init(slots: [slot], filaments: indexes[slot] ?? [], neededGrams: need, remainingGrams: have))
                continue
            }
            let total = have + mates.reduce(0) { $0 + (remain[$1] ?? 0) }
            guard total >= need * (1 - tolerance) else {
                result.append(.init(slots: [slot] + mates, filaments: indexes[slot] ?? [], neededGrams: need, remainingGrams: total))
                continue
            }
            // The group has enough: this slot is used up first, then its backups.
            var left = need * (1 + tolerance)
            let own = min(have, left)
            remain[slot] = have - own; left -= own
            for mate in mates where left > 0 {
                guard let spare = remain[mate], spare > 0 else { continue }
                let taken = min(spare, left)
                remain[mate] = spare - taken; left -= taken
            }
        }
        return result
    }

    /// filam_bak: one tray bitmask per group (bits 0-15 AMS trays, 16-23 AMS HT), as the AMS settings
    /// show them, in bit order; empty unless auto-refill is on. The spool ledger uses the same groups.
    static func refillGroups(_ snapshot: StudioPrinterSnapshot) -> [[StudioFilamentSlot]] {
        guard snapshot.autoRefillEnabled == true else { return [] }
        return snapshot.extruders.flatMap(\.backupGroups).map { mask in
            (0..<24).compactMap { bit -> StudioFilamentSlot? in
                guard (mask >> UInt64(bit)) & 1 == 1 else { return nil }
                let slot = bit < 16 ? StudioFilamentSlot(amsID: bit / 4, slotID: bit % 4) : StudioFilamentSlot(amsID: 128 + bit - 16, slotID: 0)
                return snapshot.tray(for: slot) == nil ? nil : slot
            }
        }
    }

    /// "This spool may run out: the print needs about 120 g and about 80 g is left."
    static func caption(_ shortfall: Shortfall) -> String {
        func grams(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0))) + " g" }
        let subject = shortfall.slots.count > 1 ? "This spool and its auto-refill spools" : "This spool"
        return "\(subject) may run out: the print needs about \(grams(shortfall.neededGrams)) and about \(grams(shortfall.remainingGrams)) is left."
    }
}

/// Project sync and Print use the same Bambu-style global pair ordering.
/// Callers own material, physical feeder and nozzle eligibility. Inputs are
/// ordered by project index and physical tray so ties are stable.
enum StudioAMSPairing {
    struct Material {
        let settingID: String
        let filamentID: String
        let color: String
        var remaining: Int? = nil

        // A display name or placeholder from an old package isn't evidence
        // of a class. Live preset IDs and vendor class IDs carry priority.
        var hasIdentity: Bool {
            if !settingID.isEmpty { return true }
            let id = Array(filamentID.utf8)
            if id.count == 8, filamentID.hasPrefix("P") {
                return id.dropFirst().allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
            }
            return id.count == 5 && filamentID.hasPrefix("GF") && (65...90).contains(id[2]) &&
                id.suffix(2).allSatisfy { (48...57).contains($0) }
        }
    }
    /// An optional tie-break only. Use the parser's validated percentage,
    /// never a placeholder, stale display snapshot or mutable spool estimate
    /// in the fingerprint that decides whether to reapply project settings.
    @MainActor static func remainingBySlotID(device: StudioDeviceStore, slots: [StudioPrinterSyncSlot]) -> [String: Int] {
        guard device.statusIsFresh, let snapshot = device.printReviewSnapshot else { return [:] }
        return remainingBySlotID(snapshot: snapshot, slots: slots)
    }

    static func remainingBySlotID(snapshot: StudioPrinterSnapshot, slots: [StudioPrinterSyncSlot]) -> [String: Int] {
        guard snapshot.remainingDetectionEnabled == true else { return [:] }
        var result: [String: Int] = [:]
        for slot in slots {
            guard let unit = snapshot.ams.first(where: { $0.id == String(slot.amsID) }),
                  let tray = unit.trays.first(where: { $0.id == String(slot.trayID) }),
                  tray.isPresent == true, tray.isReading != true, !slot.filamentID.isEmpty,
                  tray.filamentID == slot.filamentID, (tray.presetID ?? "") == slot.presetID,
                  tray.material?.caseInsensitiveCompare(slot.material) == .orderedSame,
                  let color = tray.color, StudioBridgePrintPlan.rgba(color) == StudioBridgePrintPlan.rgba(slot.color),
                  let percent = tray.remainingPercent, let amount = Int(exactly: percent), (0...100).contains(amount) else { continue }
            result[slot.id] = amount
        }
        return result
    }

    enum Reuse { case none, fallback, exactThenFallback, independent }

    private struct Pair {
        let source: Int
        let target: Int
        let distance: Double
        let sameClass: Bool
        let exact: Bool
    }

    static func assign(sources: [Material], targets: [Material], colorFirst: Bool, reuse: Reuse = .none,
                       alreadyUsed: Set<Int> = [], eligible: (Int, Int) -> Bool) -> [Int: Int] {
        var pairs: [Pair] = []
        let materialFirst = !colorFirst && sources.contains(where: \.hasIdentity)
        for (i, source) in sources.enumerated() {
            for (j, target) in targets.enumerated() where eligible(i, j) {
                let color = StudioBridgePrintPlan.colorDistance(source.color, target.color)
                guard color.isFinite else { continue }
                let samePreset = !source.settingID.isEmpty && source.settingID == target.settingID
                let sameClass = !source.filamentID.isEmpty && source.filamentID == target.filamentID
                let classMatch = sameClass && (!materialFirst || source.hasIdentity)
                let rank = samePreset ? 0.0 : (classMatch ? 1.0 : 2.0)
                // DevMapping: subtype > class > type. Color-priority mode
                // uses a sub-DeltaE tie term. Incomplete legacy identities
                // can also break a tie but cannot trump an observed color.
                let step = materialFirst ? 10_000.0 : 0.25
                pairs.append(Pair(source: i, target: j, distance: color + rank * step,
                                  sameClass: sameClass, exact: color < 0.0001 && (samePreset || (!materialFirst && sameClass))))
            }
        }
        pairs.sort { lhs, rhs in
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            if lhs.sameClass != rhs.sameClass { return lhs.sameClass }
            if lhs.source != rhs.source { return lhs.source < rhs.source }
            return lhs.target < rhs.target
        }
        // Like DevMapping, finish the less-full matching spool first.
        // Unknown estimates keep their physical positions. Sorting only the
        // known entries avoids a non-transitive comparator for mixed data.
        if targets.contains(where: { $0.remaining != nil }) {
            var start = 0
            while start < pairs.count {
                let first = pairs[start]
                var end = start + 1
                while end < pairs.count && pairs[end].source == first.source &&
                    pairs[end].distance == first.distance && pairs[end].sameClass == first.sameClass { end += 1 }
                if first.sameClass && end - start > 1 {
                    let known = (start..<end).filter { index in
                        targets[pairs[index].target].remaining.map { (0...100).contains($0) } ?? false
                    }
                    let ordered = known.map { pairs[$0] }.sorted { a, b in
                        let x = targets[a.target].remaining ?? 0, y = targets[b.target].remaining ?? 0
                        if x == y { return a.target < b.target }
                        return x > 0 && (y == 0 || x < y)
                    }
                    for (i, pair) in zip(known, ordered) { pairs[i] = pair }
                }
                start = end
            }
        }
        var used = alreadyUsed
        var result: [Int: Int] = [:]
        for pair in pairs where result[pair.source] == nil {
            guard !used.contains(pair.target) || reuse == .independent ||
                    (reuse == .exactThenFallback && pair.exact) else { continue }
            result[pair.source] = pair.target
            used.insert(pair.target)
        }
        if reuse == .exactThenFallback || reuse == .fallback {
            for pair in pairs where result[pair.source] == nil {
                result[pair.source] = pair.target
            }
        }
        return result
    }
}

enum StudioBridgePrintPlan {
    /// Reserve still-valid manual and synced choices before ranking every
    /// remaining compatible filament/tray pair together. Preserve slice order.
    static func autoMap(_ filaments: [StudioBridgePrintFilament], slots: [StudioBridgePrintSlot],
                        syncedSlots: [Int: StudioBridgePrintSlot] = [:],
                        manualChoices: [Int: StudioBridgePrintFilament] = [:],
                        uniqueSlots: Bool = false,
                        remainingBySlotID: [String: Int] = [:],
                        acceptsSlot: (StudioBridgePrintFilament, StudioBridgePrintSlot) -> Bool = { _, _ in true })
        -> [StudioBridgePrintFilament] {
        // An external spool requires its own explicit confirmation. A
        // conflicting duplicate tray address cannot verify a saved choice.
        let byID = Dictionary(grouping: slots, by: \.id)
        let targets = slots.filter { !$0.isExternal && byID[$0.id]?.count == 1 }.sorted {
            ($0.amsID, $0.slotID) < ($1.amsID, $1.slotID)
        }
        let reviewed = Dictionary(filaments.compactMap { filament -> (Int, StudioBridgePrintFilament)? in
            guard let manual = manualChoices[filament.index] else { return nil }
            var current = filament
            current.slot = manual.slot
            guard current == manual else { return nil }
            if let slot = manual.slot {
                guard targets.contains(slot), acceptsSlot(filament, slot),
                      slot.extruder == filament.extruder, !slot.material.isEmpty,
                      slot.material.caseInsensitiveCompare(filament.material) == .orderedSame else { return nil }
            } else if !uniqueSlots { return nil }
            return (filament.index, manual)
        }, uniquingKeysWith: { first, _ in first })
        var result = filaments
        var used = Set<String>(), assigned = Set<Int>()
        for i in filaments.indices {
            result[i].slot = nil
            guard let choice = reviewed[filaments[i].index],
                  choice.slot.map({ !uniqueSlots || !used.contains($0.id) }) ?? true else { continue }
            if let slot = choice.slot { used.insert(slot.id) }
            result[i] = choice
            assigned.insert(i)
        }
        func accepts(_ filament: StudioBridgePrintFilament, _ slot: StudioBridgePrintSlot) -> Bool {
            let material = filament.material.trimmingCharacters(in: .whitespacesAndNewlines)
            return !material.isEmpty && slot.extruder == filament.extruder &&
                slot.material.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(material) == .orderedSame &&
                acceptsSlot(filament, slot)
        }
        for i in filaments.indices where !assigned.contains(i) {
            let filament = filaments[i]
            guard let slot = syncedSlots[filament.index], targets.contains(slot), accepts(filament, slot),
                  StudioProjectSpoolMatcher.coloursMatch(filament.color, slot.color),
                  !uniqueSlots || !used.contains(slot.id) else { continue }
            result[i].slot = slot
            used.insert(slot.id)
            assigned.insert(i)
        }
        let rows = filaments.indices.filter { !assigned.contains($0) }.sorted { filaments[$0].index < filaments[$1].index }
        let choices = StudioAMSPairing.assign(sources: rows.map { i in
            let f = filaments[i]
            return .init(settingID: f.settingID, filamentID: f.filamentID, color: f.color)
        }, targets: targets.map {
            .init(settingID: $0.settingID, filamentID: $0.filamentID, color: $0.color, remaining: remainingBySlotID[$0.id])
        }, colorFirst: false, reuse: uniqueSlots ? .none : .exactThenFallback,
           alreadyUsed: Set(targets.indices.filter { used.contains(targets[$0].id) })) { row, slot in
            accepts(filaments[rows[row]], targets[slot])
        }
        for (row, slot) in choices { result[rows[row]].slot = targets[slot] }
        return result
    }

    /// A stored H2C plate can explicitly describe a second feed alongside
    /// its AMS routes. This is never a candidate for project auto-mapping.
    static func reportedStorageHolder(for filament: StudioBridgePrintFilament,
                                      options: [StudioBridgePrintSlot]) -> StudioBridgePrintSlot? {
        guard options.count == 1, let slot = options.first, slot.isExternal, slot.slotID == 0,
              slot.extruder == filament.extruder, !filament.material.isEmpty,
              slot.material.caseInsensitiveCompare(filament.material) == .orderedSame,
              !filament.filamentID.isEmpty, slot.filamentID == filament.filamentID,
              StudioPrinterSync.normalizedColor(filament.color) != nil,
              rgba(slot.color) == rgba(filament.color) else { return nil }
        return slot
    }

    /// DeltaE76 from the reported sRGB swatches (D65), with opacity on
    /// the same 0…100 scale as lightness, as in Bambu Studio GuiColor.cpp.
    /// This ranks suggestions; the physical spool is still reviewed before print.
    static func colorDistance(_ a: String, _ b: String) -> Double {
        func lab(_ text: String) -> (Double, Double, Double)? {
            guard let hex = StudioProjectSpoolMatcher.rgb(text), let number = UInt32(hex.dropFirst(), radix: 16) else { return nil }
            func linear(_ byte: UInt32) -> Double {
                let value = Double(byte) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            let r = linear((number >> 16) & 255), g = linear((number >> 8) & 255), b = linear(number & 255)
            let x = (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047
            let y = 0.2126729 * r + 0.7151522 * g + 0.0721750 * b
            let z = (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / 1.08883
            func curve(_ value: Double) -> Double {
                let delta = 6.0 / 29.0
                return value > delta * delta * delta ? pow(value, 1.0 / 3.0) : value / (3 * delta * delta) + 4.0 / 29.0
            }
            let fx = curve(x), fy = curve(y), fz = curve(z)
            return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
        }
        guard let x = lab(a), let y = lab(b) else { return .infinity }
        func alpha(_ text: String) -> Double {
            guard let value = StudioPrinterSync.normalizedColor(text), value.count == 9,
                  let byte = UInt8(value.suffix(2), radix: 16) else { return 1 }
            return Double(byte) / 255
        }
        let opacity = (alpha(a) - alpha(b)) * 100
        return sqrt(pow(x.0 - y.0, 2) + pow(x.1 - y.1, 2) + pow(x.2 - y.2, 2) + opacity * opacity)
    }

    /// The exact strings Bambu Studio's SelectMachineDialog builds
    /// (ams_mapping, ams_mapping2, ams_mapping_info), covering every project
    /// filament; unused ones are -1 / 0xff.
    static func mappingStrings(projectFilamentCount: Int, used: [StudioBridgePrintFilament]) -> (String, String, String) {
        var v0: [Int] = [], v1: [[String: Int]] = [], info: [[String: Any]] = []
        for index in 0..<projectFilamentCount {
            if let filament = used.first(where: { $0.index == index }), let slot = filament.slot {
                v0.append(slot.trayID)
                v1.append(["ams_id": slot.amsID, "slot_id": slot.isExternal ? 0 : slot.slotID])
                info.append(["ams": slot.isExternal ? slot.amsID : slot.trayID, "targetColor": rgba(slot.color),
                             "filamentId": filament.filamentID, "filamentType": filament.material,
                             "nozzleId": filament.extruder == 1 ? 1 : 0, "sourceColor": rgba(filament.color)])
            } else {
                v0.append(-1)
                v1.append(["ams_id": 0xff, "slot_id": 0xff])
                info.append(["ams": -1, "targetColor": "", "filamentId": "", "filamentType": ""])
            }
        }
        func text(_ value: Any) -> String {
            String(data: (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        }
        return (text(v0), text(v1), text(info))
    }

    /// The same mapping as arrays, for the local `project_file` command: one
    /// entry per project filament, -1 / 0xff for filaments this plate doesn't use.
    static func mappingArrays(projectFilamentCount: Int, used: [StudioBridgePrintFilament]) -> (v0: [Int], v1: [[String: Int]]) {
        var v0: [Int] = [], v1: [[String: Int]] = []
        for index in 0..<projectFilamentCount {
            if let slot = used.first(where: { $0.index == index })?.slot {
                v0.append(slot.trayID)
                v1.append(["ams_id": slot.amsID, "slot_id": slot.isExternal ? 0 : slot.slotID])
            } else {
                v0.append(-1); v1.append(["ams_id": 0xff, "slot_id": 0xff])
            }
        }
        return (v0, v1)
    }

    /// nozzles_info for two-nozzle printers (Bambu's build_nozzles_info).
    static func nozzlesInfo(diameters: [Double], flows: [Int]) -> String {
        guard diameters.count == 2 else { return "[]" }
        let names = [0: "standard_flow", 1: "high_flow", 3: "tpu_high_flow", 5: "e3d_high_flow", 2: "hybrid_flow"]
        let items: [[String: Any]] = (0..<2).map { index in
            var item: [String: Any] = ["id": index == 0 ? 1 : 0, "type": NSNull(), "diameter": diameters[index]]
            if flows.indices.contains(index) { item["flowSize"] = names[flows[index]] ?? "standard_flow" }
            return item
        }
        return String(data: (try? JSONSerialization.data(withJSONObject: items, options: [.sortedKeys])) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
    }

    /// One nozzle as the printer reports it (device.nozzle.info).
    struct ReportedNozzle: Equatable {
        let id: Int            // 0/1 toolhead, 0x10+n rack slot n
        let diameter: Double
        let type: String       // packed, e.g. "HS01"; second letter is the flow
        let status: Int
        let wear: Double
        let filamentID: String
        let color: String
    }

    /// Bambu's get_auto_nozzle_mapping V1 body (DevMappingNozzle.cpp,
    /// CtrlGetAutoNozzleMappingV1): one entry per used logical nozzle group.
    private static func mappingDiameter(_ nozzle: StudioCompletedRouting.Nozzle, diameters: [Double]) throws -> Double {
        guard (1...2).contains(nozzle.extruder), diameters.indices.contains(nozzle.extruder - 1),
              diameters[nozzle.extruder - 1].isFinite, diameters[nozzle.extruder - 1] > 0,
              (0...255).contains(nozzle.group) else {
            throw StudioProblem.message("The sliced nozzle has no valid side, diameter or group. Check the nozzle setup and slice again.")
        }
        return diameters[nozzle.extruder - 1]
    }

    private static func mappingMaterials(_ routing: StudioCompletedRouting) throws -> [Int: StudioCompletedRouting.Material] {
        var materials: [Int: StudioCompletedRouting.Material] = [:]
        for material in routing.materials {
            guard (1...32).contains(material.id), !material.nozzles.isEmpty,
                  materials.updateValue(material, forKey: material.id) == nil else {
                throw StudioProblem.message("The slice's filament-to-nozzle choices are incomplete. Slice this plate again.")
            }
        }
        guard !materials.isEmpty else { throw StudioProblem.message("Slice this plate before assigning hotends.") }
        return materials
    }

    static func nozzleQueryV1(routing: StudioCompletedRouting, diameters: [Double]) throws -> [String: Any] {
        _ = try mappingMaterials(routing)
        var seen: [Int: StudioCompletedRouting.Nozzle] = [:], groups: [[String: Any]] = []
        for material in routing.materials {
            for nozzle in material.nozzles {
                let diameter = try mappingDiameter(nozzle, diameters: diameters)
                let volume: String
                switch nozzle.flow {
                case 0: volume = "Standard"
                case 1: volume = "High Flow"
                case 3: volume = "TPU Flow"
                default: throw StudioProblem.message("Automatic hotend choice can't use this hotend type. Choose another hotend type and slice again.")
                }
                if let previous = seen[nozzle.group] {
                    guard previous == nozzle else {
                        throw StudioProblem.message("A nozzle group uses conflicting sides or flow types. Check the grouping and slice again.")
                    }
                    continue
                }
                seen[nozzle.group] = nozzle
                groups.append(["id": nozzle.group, "ext": nozzle.extruder, "dia": diameter, "vol": volume])
            }
        }
        return ["version": 1, "group_info": groups]
    }

    /// Bambu's get_auto_nozzle_mapping V0 body (CtrlGetAutoNozzleMappingV0),
    /// field for field: blanks the printer leaves are sent as blanks, and only
    /// nozzles it reports as normal are listed.
    static func nozzleQueryV0(filaments: [StudioBridgePrintFilament], routing: StudioCompletedRouting,
                              diameters: [Double], changeSequence: [Int], nozzles: [ReportedNozzle],
                              replacementTarget: Int?, calibration: Int, manualMode: Int) throws -> [String: Any] {
        func diameterText(_ value: Double) -> String { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value) }
        let materials = try mappingMaterials(routing)
        let used = Set(filaments.map { $0.index + 1 })
        guard used.count == filaments.count, used == Set(materials.keys),
              changeSequence.allSatisfy({ (0..<32).contains($0) }),
              Set(changeSequence.map { $0 + 1 }) == used else {
            throw StudioProblem.message("The filament order does not match the completed slice. Slice this plate again.")
        }
        var first: [Int: Int] = [:]
        for (ordinal, index) in changeSequence.enumerated() where first[index + 1] == nil { first[index + 1] = ordinal }
        let maxID = first.keys.max() ?? 0
        let sequence = (0...maxID).map { first[$0] ?? -1 }
        var ams = Array(repeating: 0xffff, count: 33)
        var filaInfo: [[String: Any]] = []
        for filament in filaments {
            guard let slot = filament.slot, (0...255).contains(slot.amsID), (0...3).contains(slot.slotID),
                  !slot.isExternal || slot.slotID == 0, slot.extruder == filament.extruder,
                  let material = materials[filament.index + 1] else {
                throw StudioProblem.message("Choose a compatible AMS slot or external spool for every used filament.")
            }
            ams[filament.index + 1] = (slot.amsID << 8) | (slot.isExternal ? 0 : slot.slotID)
            guard material.nozzles.count == 1 else {
                throw StudioProblem.message("This filament needs automatic hotend switching. Slice with a supported grouping mode.")
            }
            for nozzle in material.nozzles {
                let diameter = try mappingDiameter(nozzle, diameters: diameters)
                guard nozzle.extruder == filament.extruder, [0, 1].contains(nozzle.flow) else {
                    throw StudioProblem.message("This nozzle side or hotend type can't be used with this filament grouping. Check the grouping and slice again.")
                }
                filaInfo.append(["id": filament.index + 1, "direction": nozzle.extruder == 1 ? 1 : 2, "group": nozzle.group,
                                 "nozzle_d": diameterText(diameter), "nozzle_v": nozzle.flow == 1 ? "High Flow" : "Standard",
                                 "cate": filament.filamentID, "color": "#" + rgba(slot.color)])
            }
        }
        let flows: [Character: String] = ["S": "Standard", "A": "Standard", "X": "Standard", "H": "High Flow",
                                           "E": "High Flow", "U": "TPU High Flow", "B": "E3D High Flow"]
        let nozzleInfo: [[String: Any]] = nozzles.filter { $0.id >= 0 && ($0.status >> 1) & 3 == 0 }
            .sorted { ($0.id >= 0x10 ? 1 : 0, $0.id) < ($1.id >= 0x10 ? 1 : 0, $1.id) }
            .map { nozzle in
                var position = nozzle.id
                if position == 0, let replacementTarget { position = replacementTarget }
                let flow = nozzle.type.count >= 4 ? flows[nozzle.type[nozzle.type.index(after: nozzle.type.startIndex)]] ?? "" : ""
                return ["pos": position, "nozzle_d": diameterText(nozzle.diameter), "nozzle_v": flow,
                        "wear": nozzle.wear, "cate": nozzle.filamentID, "color": nozzle.color]
            }
        return ["calibration": calibration, "extrude_cali_manual_mode": manualMode, "filament_seq": sequence,
                "ams_mapping": ams, "fila_info": filaInfo, "nozzle_info": nozzleInfo]
    }

    static func rgba(_ color: String) -> String {
        var value = color.hasPrefix("#") ? String(color.dropFirst()) : color
        value = value.uppercased()
        return value.count == 6 ? value + "FF" : value
    }
}

enum StudioProjectSpoolMatcher {
    struct Match {
        let index: Int
        let slot: StudioBridgePrintSlot?
        let exactColour: Bool

        /// A candidate from the report, not a confirmed AMS assignment:
        /// "AMS A1", or "AMS A1 · other colour" when the colour differs.
        var suggestion: String? {
            guard let slot else { return nil }
            let name = slot.isExternal ? "External spool" : slot.label.hasPrefix("AMS") ? slot.label : "AMS " + slot.label
            return name + (exactColour ? "" : " · other color")
        }
    }

    static func rgb(_ colour: String) -> String? {
        StudioPrinterSync.normalizedColor(colour).map { String($0.prefix(7)) }
    }

    static func coloursMatch(_ a: String, _ b: String) -> Bool {
        guard let a = rgb(a), let b = rgb(b) else { return false }
        return a == b
    }

    /// Compatible material and eligible nozzle sides are hard constraints.
    /// Nearest reported colour wins, then filament ID, tray reuse and a stable
    /// physical-slot tie break. Exact colours always have zero distance.
    static func match(_ filament: StudioBridgePrintFilament, slots: [StudioBridgePrintSlot],
                      used: Set<String> = [], allowedExtruders: Set<Int>? = nil,
                      syncedSlot: StudioBridgePrintSlot? = nil) -> Match {
        let sides = allowedExtruders ?? [filament.extruder]
        let material = filament.material.trimmingCharacters(in: .whitespacesAndNewlines)
        guard rgb(filament.color) != nil else { return Match(index: filament.index, slot: nil, exactColour: false) }
        func exact(_ slot: StudioBridgePrintSlot) -> Bool { coloursMatch(filament.color, slot.color) }
        let candidates = material.isEmpty ? [] : slots.filter {
            sides.contains($0.extruder) && rgb($0.color) != nil && $0.material.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(material) == .orderedSame
        }
        if let syncedSlot, candidates.contains(syncedSlot), exact(syncedSlot) {
            return Match(index: filament.index, slot: syncedSlot, exactColour: true)
        }
        let selected = candidates.sorted { a, b in
            let aExact = exact(a), bExact = exact(b)
            if aExact != bExact { return aExact }
            let aDistance = StudioBridgePrintPlan.colorDistance(filament.color, a.color)
            let bDistance = StudioBridgePrintPlan.colorDistance(filament.color, b.color)
            if aDistance != bDistance { return aDistance < bDistance }
            let aID = !filament.filamentID.isEmpty && a.filamentID == filament.filamentID
            let bID = !filament.filamentID.isEmpty && b.filamentID == filament.filamentID
            if aID != bID { return aID }
            let aUsed = used.contains(a.id), bUsed = used.contains(b.id)
            if aUsed != bUsed { return !aUsed }
            if a.amsID != b.amsID { return a.amsID < b.amsID }
            if a.slotID != b.slotID { return a.slotID < b.slotID }
            if a.extruder != b.extruder { return a.extruder < b.extruder }
            if a.filamentID != b.filamentID { return a.filamentID < b.filamentID }
            if a.color != b.color { return a.color < b.color }
            return a.material < b.material
        }.first
        return Match(index: filament.index, slot: selected, exactColour: selected.map(exact) ?? false)
    }

    /// A pre-slice review, never an AMS or hotend assignment. Automatic modes
    /// may use any configured compatible side until a completed slice fixes
    /// it; manual modes retain their chosen side. No routing is modified.
    static func printerMatches(selection: ProfileSelection, catalog: ProfileCatalogState, inventory: StudioPrinterSyncInventory) -> Bool {
        guard let printer = catalog.printers.first(where: { $0.name == selection.printer }), !printer.printerModel.isEmpty else { return false }
        return printer.printerModel == inventory.model
    }
    static func project(selection: ProfileSelection, colours: [String], catalog: ProfileCatalogState,
                        inventory: StudioPrinterSyncInventory, routing: StudioCompletedRouting? = nil,
                        syncedSlots: [Int: StudioPrinterSyncSlot] = [:]) -> [Match] {
        guard printerMatches(selection: selection, catalog: catalog, inventory: inventory) else { return [] }
        let slots = inventory.slots.map { StudioBridgePrintSlot(syncSlot: $0, catalog: catalog) }
        let printer = catalog.printers.first { $0.name == selection.printer }
        var used = Set<String>()
        return selection.filaments.indices.map { index in
            let preset = catalog.filaments.first { $0.name == selection.filaments[index] && $0.compatible }
            let seed = selection.filamentMap.indices.contains(index) ? selection.filamentMap[index] : 0
            let compatibleSides = Set((printer?.nozzleCapabilities ?? []).enumerated().compactMap { side, capability -> Int? in
                guard selection.nozzleConfiguration.indices.contains(side), capability.flows.contains(where: { flow in
                    selection.nozzleConfiguration[side].contains { $0.volumeType == flow.value && $0.count > 0 } &&
                    preset?.filamentExtruderVariants.contains(flow.variant) == true
                }) else { return nil }
                return side + 1
            })
            let sides: Set<Int>
            if let completedSide = routing?.materials.first(where: { $0.id == index + 1 })?.nozzles.first?.extruder {
                sides = compatibleSides.intersection([completedSide])
            } else if selection.filamentMapMode.isAutomatic {
                sides = compatibleSides
            } else { sides = compatibleSides.intersection([seed]) }
            let filament = StudioBridgePrintFilament(index: index, presetName: selection.filaments[index],
                material: preset?.matchTrayType ?? "", filamentID: preset?.filamentID ?? "",
                color: colours.indices.contains(index) ? colours[index] : "", extruder: seed, slot: nil)
            let syncedSlot = syncedSlots[index].flatMap {
                inventory.slots.contains($0) ? StudioBridgePrintSlot(syncSlot: $0, catalog: catalog) : nil
            }
            let result = match(filament, slots: slots, used: used, allowedExtruders: sides, syncedSlot: syncedSlot)
            if let slot = result.slot { used.insert(slot.id) }
            return result
        }
    }

    /// A proposal for an explicit header Sync, never a printer/AMS assignment.
    /// Bind Filament-Saving Mode only if every existing material has a closest
    /// compatible loaded colour on one side, with a retained or sole valid flow.
    static func matchingRoutes(selection: ProfileSelection, colours: [String], catalog: ProfileCatalogState,
                               inventory: StudioPrinterSyncInventory) -> ProfileSelection? {
        guard selection.filamentMapMode == .automatic, inventory.kind == .filaments,
              (1...32).contains(selection.filaments.count), colours.count == selection.filaments.count,
              selection.filamentMap.count == selection.filaments.count,
              selection.filamentVolumeMap.count == selection.filaments.count,
              let printer = catalog.printers.first(where: { $0.name == selection.printer }),
              printer.printerModel == inventory.model, printer.nozzleCount > 0,
              printer.nozzleCapabilities.count == printer.nozzleCount,
              StudioProfileChoice.nozzleIssue(selection, printer: printer) == nil else { return nil }
        let slots = inventory.slots.map {
            StudioBridgePrintSlot(amsID: $0.amsID, slotID: $0.trayID,
                material: StudioPrinterSync.trayType(of: $0, catalog: catalog), color: $0.color,
                filamentID: $0.filamentID, extruder: $0.logicalExtruder)
        }
        var sides: [Int] = [], flows: [Int] = []
        for index in selection.filaments.indices {
            guard let material = catalog.filaments.first(where: { $0.name == selection.filaments[index] && $0.compatible }),
                  let projectColour = rgb(colours[index]) else { return nil }
            var eligibleFlows: [Int: Set<Int>] = [:]
            for (side, capability) in printer.nozzleCapabilities.enumerated() {
                let valid = Set(capability.flows.filter { flow in
                    selection.nozzleConfiguration[side].contains { $0.volumeType == flow.value && $0.count > 0 } &&
                    material.filamentExtruderVariants.contains(flow.variant)
                }.map(\.value))
                if !valid.isEmpty { eligibleFlows[side + 1] = valid }
            }
            let filament = StudioBridgePrintFilament(index: index, presetName: material.name, material: material.matchTrayType,
                filamentID: material.filamentID, color: colours[index], extruder: selection.filamentMap[index], slot: nil)
            let eligibleSides = Set(eligibleFlows.keys)
            let candidates = slots.filter {
                rgb($0.color) != nil && match(filament, slots: [$0], allowedExtruders: eligibleSides).slot != nil
            }
            let ranked = candidates.map { slot in
                (slot: slot, distance: StudioBridgePrintPlan.colorDistance(projectColour, slot.color))
            }
            guard let bestDistance = ranked.map({ $0.distance }).min(), bestDistance.isFinite, bestDistance >= 0 else { return nil }
            let best = ranked.filter { $0.distance.isFinite && abs($0.distance - bestDistance) <= 1e-9 }.map { $0.slot }
            let bestSides = Set(best.map(\.extruder))
            // Never let ID preference, tray order or reuse break a colour-distance side tie.
            guard bestSides.count == 1, let side = bestSides.first, let valid = eligibleFlows[side],
                  match(filament, slots: best, allowedExtruders: [side]).slot != nil else { return nil }
            let retained = selection.filamentVolumeMap[index]
            let flow: Int
            if valid.contains(retained) { flow = retained }
            else if valid.count == 1, let sole = valid.first { flow = sole }
            else { return nil }
            sides.append(side); flows.append(flow)
        }
        var proposed = selection
        proposed.filamentMapMode = .custom
        proposed.filamentMap = sides; proposed.filamentVolumeMap = flows; proposed.filamentNozzleMap = [1]
        guard proposed.filaments.indices.allSatisfy({ StudioProfileChoice.materialIssue(proposed, index: $0, choices: catalog) == nil }) else {
            return nil
        }
        return proposed
    }

    /// Bounded by the project's existing 32-material limit. Never claim a
    /// nearest-colour fallback is an exact loaded colour.
    static func reviewNotice(_ matches: [Match], compact: Bool = false) -> String {
        func materials(_ values: [Match]) -> String {
            (values.count == 1 ? "filament " : "filaments ") + values.prefix(32).map { String($0.index + 1) }.joined(separator: ", ")
        }
        let missing = matches.filter { $0.slot == nil }, different = matches.filter { $0.slot != nil && !$0.exactColour }
        if compact {
            // Sync's result: short sentences after "Synced. Project colours kept."
            var messages: [String] = []
            if !missing.isEmpty { messages.append("The AMS has no matching material for \(materials(missing)).") }
            if !different.isEmpty { messages.append("The AMS has a different color for \(materials(different)).") }
            if !messages.isEmpty { messages.append("You'll match spools when you print.") }
            return messages.joined(separator: " ")
        }
        var messages: [String] = []
        if !missing.isEmpty { messages.append("No compatible loaded material for \(materials(missing)). Review AMS before printing.") }
        if !different.isEmpty { messages.append("Exact project color not loaded for \(materials(different)). A different reported color is suggested; review it before printing.") }
        return messages.joined(separator: " ")
    }
}
