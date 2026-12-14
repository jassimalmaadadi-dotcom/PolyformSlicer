import Foundation

/// Whether each of the project's filaments is in the connected printer right
/// now. Display only: nothing here assigns a spool or changes the project.
///
/// The project's list is what the file needs; the printer may hold fewer
/// spools. On 11 Nov 2026 the owner had a four-color project open with two
/// spools loaded and read the list as the printer's contents ("the grouping
/// isn't correct ... why are the other colors showing"), then found that it
/// also sliced. So the list says, per filament, whether the printer has it.
enum StudioProjectPrinterPresence {
    enum State: Equatable {
        /// The same material and color is loaded where this filament's nozzle can take it.
        case here(slot: String)
        /// Loaded, but only on the other nozzle's side (1 left, 2 right).
        case otherSide(slot: String, extruder: Int)
        case alternate(slot: String, color: String)
        case missing

        var isHere: Bool { if case .here = self { return true }; return false }
        var isOnOtherSide: Bool { if case .otherSide = self { return true }; return false }
        var needsColorReview: Bool { if case .alternate = self { return true }; return false }
    }

    /// One state per project filament. Nil when the connected printer is not
    /// the project's printer model: then nothing can be said.
    static func states(selection: ProfileSelection, colours: [String], catalog: ProfileCatalogState,
                       inventory: StudioPrinterSyncInventory, routing: StudioCompletedRouting? = nil,
                       syncedSlots: [Int: StudioPrinterSyncSlot] = [:]) -> [State]? {
        guard StudioProjectSpoolMatcher.printerMatches(selection: selection, catalog: catalog, inventory: inventory) else { return nil }
        let matches = StudioProjectSpoolMatcher.project(selection: selection, colours: colours, catalog: catalog,
                                                        inventory: inventory, routing: routing, syncedSlots: syncedSlots)
        guard matches.count == selection.filaments.count else { return nil }
        return selection.filaments.indices.map { index in
            if let slot = matches[index].slot, matches[index].exactColour {
                return .here(slot: slotName(amsID: slot.amsID, trayID: slot.slotID))
            }
            // The same spool on the other nozzle's side is not missing.
            let preset = catalog.filaments.first { $0.name == selection.filaments[index] && $0.compatible }
            let material = (preset?.matchTrayType ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let colour = colours.indices.contains(index) ? colours[index] : ""
            if !material.isEmpty, let other = inventory.slots.first(where: { slot in
                StudioPrinterSync.trayType(of: slot, catalog: catalog).trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(material) == .orderedSame && StudioProjectSpoolMatcher.coloursMatch(colour, slot.color)
            }) {
                return .otherSide(slot: slotName(amsID: other.amsID, trayID: other.trayID), extruder: other.logicalExtruder)
            }
            if let slot = matches[index].slot, let color = StudioProjectSpoolMatcher.rgb(slot.color) {
                return .alternate(slot: slotName(amsID: slot.amsID, trayID: slot.slotID), color: color)
            }
            return .missing
        }
    }

    /// A mixed filament is not a spool: it never counts as missing. The filaments it
    /// is made of are judged on their own.
    static func ignoringMixes(_ states: [State], mixed: Set<Int>) -> [State] {
        guard !mixed.isEmpty else { return states }
        return states.enumerated().map { mixed.contains($0.offset) ? .here(slot: "") : $0.element }
    }

    /// "AMS A4", "AMS HT 1", "External spool".
    static func slotName(amsID: Int, trayID: Int) -> String {
        if (0..<4).contains(amsID), (0..<4).contains(trayID), let letter = UnicodeScalar(65 + amsID) {
            return "AMS " + String(letter) + String(trayID + 1)
        }
        if (128..<136).contains(amsID) { return "AMS HT \(amsID - 127)" }
        return amsID == 254 || amsID == 255 ? "External spool" : "AMS"
    }

    static func text(_ state: State) -> String {
        switch state {
        case .here(let slot): return "In the printer · " + slot
        case .otherSide(let slot, let extruder): return "On the \(extruder == 1 ? "left" : "right") nozzle's side · " + slot
        case .alternate(let slot, _): return "Different color available · " + slot
        case .missing: return "Not in the printer"
        }
    }

    /// The line above the project's list; nil when every filament is in the
    /// printer on the nozzle that prints it. A spool on the other nozzle's side
    /// is in the printer, and the line says so (owner, 13 Nov 2026: "why do I
    /// get this filament 1 not in printer error even though I just synced").
    /// `followable`: Sync would move the grouping to where the spools are.
    static func summary(_ states: [State], followable: Bool = false) -> String? {
        let missing = states.filter { $0 == .missing }.count
        var parts: [String] = []
        if missing > 0 {
            if states.count == 1 { parts.append("This project's filament is not in the printer.") }
            else if missing == states.count { parts.append("None of this project's \(states.count) filaments are in the printer.") }
            else { parts.append("\(missing) of this project's \(states.count) filaments \(missing == 1 ? "is" : "are") not in the printer.") }
        }
        let review = states.filter(\.needsColorReview).count
        if review > 0 { parts.append("\(review) spool \(review == 1 ? "color" : "colors") to review.") }
        if let wrong = otherSide(states, among: Array(states.indices)) {
            parts.append(wrong.sentence + (followable ? " Check nozzle routing in Prepare." : ""))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// After a slice: the filaments the sliced plate uses (1-based numbers)
    /// that the printer does not hold, or holds on the other nozzle's side.
    /// Nil when there is nothing to say.
    static func sliceNotice(_ states: [State], used: Set<Int>, followable: Bool = false) -> String? {
        let plate = states.indices.filter { used.contains($0 + 1) }
        let missing = plate.filter { states[$0] == .missing }
        var parts: [String] = []
        if !missing.isEmpty {
            parts.append(list(missing) + " not in the printer: load " + (missing.count == 1 ? "it" : "them") + " before you print.")
        }
        let review = plate.filter { states[$0].needsColorReview }
        if !review.isEmpty {
            parts.append(review.count == 1 ? "Review the available spool color when you print."
                                          : "Review the available spool colors when you print.")
        }
        if let wrong = otherSide(states, among: plate) {
            // One line in the notice: the side names are in the panel.
            parts.append(wrong.list + " loaded on the other nozzle"
                + (followable ? ". Check nozzle routing in Prepare, then slice again." : ": move the spool or change Nozzle grouping."))
        }
        return parts.isEmpty ? nil : "Sliced. " + parts.joined(separator: " ")
    }

    /// "Filament 1 is" / "Filaments 1, 2 and 3 are".
    private static func list(_ indices: [Int]) -> String {
        let numbers = indices.map { String($0 + 1) }
        return numbers.count == 1 ? "Filament " + numbers[0] + " is"
            : "Filaments " + numbers.dropLast().joined(separator: ", ") + " and " + numbers[numbers.count - 1] + " are"
    }

    /// The filaments whose spool is on the other nozzle's side: "Filament 1 is",
    /// and "Filament 1 is on the left nozzle, but set to print from the right."
    private static func otherSide(_ states: [State], among indices: [Int]) -> (list: String, sentence: String)? {
        let found = indices.compactMap { index -> (index: Int, extruder: Int)? in
            if case .otherSide(_, let extruder) = states[index] { return (index, extruder) }
            return nil
        }
        guard let first = found.first else { return nil }
        let names = list(found.map(\.index))
        if found.allSatisfy({ $0.extruder == first.extruder }) {
            return (names, names + " on the " + (first.extruder == 1 ? "left" : "right") + " nozzle, but set to print from the "
                + (first.extruder == 1 ? "right" : "left") + ".")
        }
        return (names, names + " on the other nozzle than the one set to print them.")
    }
}
