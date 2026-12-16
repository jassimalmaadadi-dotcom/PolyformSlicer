import SwiftUI

/// Display-only filament summaries. These never grant permission to edit a
/// spool or run drying; the existing command and sheet gates remain authoritative.
enum StudioDeviceFilamentPresentation {
    /// The slot, plus the material unless the detail line's reported name already
    /// says it: "A1" over "PLA Matte · ≈28%", but "A1 · PLA" over "≈28%" and "A2 · Empty".
    static func slotTitle(_ title: String, tray: StudioPrinterTray, names: StudioFilamentNames = StudioFilamentNames()) -> String {
        let material = StudioDevicePresentation.materialName(tray)
        if let name = slotReportedName(tray, names: names), name.localizedCaseInsensitiveContains(material) { return title }
        return title + " · " + material
    }

    /// How a slot is drawn on the rack. An AMS senses its spools. An external
    /// holder has no sensor: what the printer reports for it is the filament
    /// last set there, and it keeps reporting that after the spool is gone
    /// (owner, 11 Nov 2026: four colors shown with two filaments installed).
    enum SlotLook: Equatable {
        /// A spool the printer has seen, or filament from it sitting in a nozzle.
        case spool
        /// An AMS slot the printer reports as empty.
        case empty
        /// An external holder with a filament set, and nothing that shows a spool is there.
        case setting
        /// An external holder with no filament set.
        case unset
    }

    static func slotLook(_ tray: StudioPrinterTray, isExternal: Bool, feedsNozzle: Bool) -> SlotLook {
        if tray.isPresent == false { return .empty }
        guard isExternal, !feedsNozzle else { return .spool }
        let material = (tray.material ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return material.isEmpty && SlotColor.trayColors(tray).isEmpty ? .unset : .setting
    }

    /// Prefer the reported human-readable name. Profile IDs are not names,
    /// and retained empty-slot metadata is not evidence of filament remaining.
    /// `spool`: the inventory's amount for the spool in this slot, used only when the printer gives none.
    static func slotDetail(_ tray: StudioPrinterTray, names: StudioFilamentNames = StudioFilamentNames(),
                           spool: StudioSpoolAmount? = nil) -> String? {
        guard tray.isPresent != false else { return nil }
        let reportedName = slotReportedName(tray, names: names)
        let remaining = StudioDevicePresentation.remainingFilament(tray, spool: spool)
        let parts = [reportedName, remaining].compactMap { $0 }
        return parts.isEmpty ? "Remaining not reported" : parts.joined(separator: " · ")
    }

    /// The name of the filament the printer says is in this slot. A tagged spool's own words come
    /// first (tray_sub_brands, "PLA Matte"). A spool that was set by hand has no words, only the
    /// filament it was set to (tray_info_idx); that ID is looked up in the filament list
    /// ("Generic PETG", "PolyLite PLA"). Nil when the printer gives neither.
    static func slotReportedName(_ tray: StudioPrinterTray, names: StudioFilamentNames = StudioFilamentNames()) -> String? {
        guard tray.isPresent != false else { return nil }
        let own = tray.subBrand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !own.isEmpty { return own == tray.material ? nil : own }
        guard let listed = tray.filamentID.flatMap({ names.entries[$0] })?.name, !listed.isEmpty, listed != tray.material else { return nil }
        return listed
    }

    /// Who makes the filament in this slot, as far as the printer says: the maker of the filament
    /// it names (tray_info_idx in the filament list), or Bambu Lab for a spool with Bambu's tag.
    static func slotBrand(_ tray: StudioPrinterTray, names: StudioFilamentNames = StudioFilamentNames()) -> String? {
        guard tray.isPresent != false else { return nil }
        if let brand = tray.filamentID.flatMap({ names.entries[$0] })?.brand, !brand.isEmpty { return brand }
        return tray.isBrandFilament == true ? "Bambu Lab" : nil
    }

    /// Brand and name on one line, without saying the brand twice: "Bambu Lab PLA Matte",
    /// "Generic PETG", "Polymaker PolyLite PLA". Nil when the printer names nothing.
    static func slotBrandedName(_ tray: StudioPrinterTray, names: StudioFilamentNames = StudioFilamentNames()) -> String? {
        guard let name = slotReportedName(tray, names: names) else { return nil }
        guard let brand = slotBrand(tray, names: names),
              let first = brand.split(separator: " ").first, !name.localizedCaseInsensitiveContains(first) else { return name }
        return brand + " " + name
    }

    /// The name under a spool, where a cell is about ten letters wide: the reported name without
    /// the maker's word in front ("Bambu PLA Basic" → "PLA Basic", "Generic PETG" → "PETG").
    /// The sheet and the list keep the full name.
    static func slotCellName(_ tray: StudioPrinterTray, names: StudioFilamentNames = StudioFilamentNames()) -> String? {
        guard let name = slotReportedName(tray, names: names) else { return nil }
        var words = name.split(separator: " ").map(String.init)
        let makers: Set<String> = ["bambu", "lab", "generic"]
        while words.count > 1, makers.contains(words[0].lowercased()) { words.removeFirst() }
        return words.joined(separator: " ")
    }

    /// The compact row keeps the quantity visible beside a truncatable name.
    /// Use only qualified reported values, with the same grams-first precedence
    /// as the full remaining description; raw telemetry is not a fallback.
    /// A counted spool (the inventory's estimate, "≈640 g") comes last: the printer's figure wins.
    static func slotCompactRemaining(_ tray: StudioPrinterTray, spool: StudioSpoolAmount? = nil) -> String? {
        guard tray.isPresent != false else { return nil }
        if let grams = tray.remainingGrams { return StudioDevicePresentation.number(grams) + " g" }
        if let percent = tray.remainingPercent { return "≈" + StudioDevicePresentation.number(percent) + "%" }
        return spool?.text
    }

    /// A loaded nozzle is not necessarily printing. Only the current RUNNING
    /// report can describe its feeding spool as Printing; idle, paused and
    /// preparing reports keep the ordinary spool details.
    static func printingBadge(snapshot: StudioPrinterSnapshot, isCurrent: Bool,
                              feeding: [StudioPrinterExtruder]) -> String? {
        guard isCurrent, snapshot.state == "RUNNING", !snapshot.isChangingFilament, !feeding.isEmpty,
              let active = StudioPrintControlReport(snapshot).currentExtruderID else { return nil }
        // Both nozzles can hold filament. Only the current one is printing.
        let printing = feeding.filter { $0.id == active }
        guard !printing.isEmpty else { return nil }
        let sides = StudioDevicePresentation.orderedExtruders(printing).compactMap { extruder -> String? in
            switch extruder.side {
            case "left": return "Left"
            case "right": return "Right"
            default: return nil
            }
        }
        return sides.isEmpty ? "Printing" : "Printing · " + sides.joined(separator: " & ")
    }

    static func unitInfo(_ unit: StudioPrinterAMS, snapshot: StudioPrinterSnapshot) -> String {
        var parts: [String] = []
        if let humidity = unit.humidityPercent { parts.append(StudioDevicePresentation.number(humidity) + "% humidity") }
        if let temperature = unit.temperature { parts.append(StudioDevicePresentation.number(temperature) + " °C") }
        if let extruder = snapshot.extruders.first(where: { $0.id == unit.boundExtruderID }), extruder.side != nil {
            parts.append("feeds " + StudioDevicePresentation.extruderName(extruder))
        }
        return parts.isEmpty ? "Unit details not reported" : parts.joined(separator: " · ")
    }

    /// A tray's header in the Device stage. Every wording says the same thing;
    /// the view shows the longest that fits the tray's own width.
    struct TrayHeader: Equatable {
        /// Which nozzle the unit feeds, longest first; empty when not reported.
        var feeds: [String] = []
        /// Humidity and temperature in words, or nil when neither is reported.
        var readings: String?
        /// The same readings without the words, for a one-spool tray.
        var humidity: String?
        var temperature: String?
        /// What VoiceOver reads after the unit's name.
        var spoken: String
    }

    static func trayHeader(_ unit: StudioPrinterAMS, snapshot: StudioPrinterSnapshot) -> TrayHeader {
        var header = TrayHeader(spoken: unitInfo(unit, snapshot: snapshot))
        header.humidity = unit.humidityPercent.map { StudioDevicePresentation.number($0) + "%" }
        header.temperature = unit.temperature.map { StudioDevicePresentation.number($0) + " °C" }
        let words = [header.humidity.map { $0 + " humidity" }, header.temperature].compactMap { $0 }
        header.readings = words.isEmpty ? nil : words.joined(separator: " · ")
        if let extruder = snapshot.extruders.first(where: { $0.id == unit.boundExtruderID }), let side = extruder.side,
           ["left", "right"].contains(side) {
            header.feeds = ["Feeds the \(side) nozzle", side.capitalized + " nozzle", side.capitalized]
        }
        return header
    }

    static func dryingButton(_ unit: StudioPrinterAMS, isCurrent: Bool) -> String {
        if unit.dryingState == 0 { return "Dry…" }
        let minutes = unit.remainingDryMinutes.flatMap { value -> Double? in
            value.isFinite && value > 0 ? value : nil
        }
        let title: String
        switch unit.dryingState {
        case nil: title = minutes == nil ? "Drying status unknown" : "Drying"
        case 1: title = "Checking before drying"
        case 2: title = unit.dryingSubstate == 1 ? "Heating for drying" : "Drying"
        case 3: title = "Cooling"
        case 4: title = "Stopping drying"
        case 5: title = "Drying needs attention"
        case 6: title = "Drying heater needs attention"
        case 7: title = "Factory testing"
        default: title = "Drying status unknown"
        }
        let time: String
        if unit.dryingState == 2 || (unit.dryingState == nil && minutes != nil) {
            // Short enough to stay on one line in the action row ("Drying · 54 min", "Drying · 3 h 5 min").
            time = minutes.map { " · " + ($0 < 60 ? StudioDevicePresentation.number($0) + " min" : StudioConnectionDetails.span($0 * 60)) }
                ?? " · time not reported"
        } else { time = "" }
        // The same words connected or not (owner, 12 Nov 2026: no status commentary on the screen;
        // the chip says whether the printer is reachable, and the button is disabled when it is not).
        return title + time
    }
}

/// The filament list's names and makers by the ID a printer reports for a slot (tray_info_idx:
/// "GFA00" is Bambu PLA Basic by Bambu Lab). Bambu's own filaments come first; a filament the
/// owner imported fills an ID the list does not know. The table follows the loaded profiles.
struct StudioFilamentNames: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let name: String
        let brand: String
    }
    var entries: [String: Entry] = [:]

    init(entries: [String: Entry] = [:]) { self.entries = entries }

    init(presets: [StudioPreset]) {
        // System presets first, so a user copy never renames one of Bambu's filaments.
        for preset in presets.sorted(by: { ($0.system == true ? 0 : 1, $0.name) < ($1.system == true ? 0 : 1, $1.name) })
        where !preset.filamentID.isEmpty && entries[preset.filamentID] == nil {
            entries[preset.filamentID] = Entry(name: Self.familyName(preset), brand: preset.filamentVendor)
        }
    }

    /// "Bambu PLA Basic @BBL H2C 0.4 nozzle" is the filament "Bambu PLA Basic".
    static func familyName(_ preset: StudioPreset) -> String {
        let shown = preset.alias.isEmpty ? preset.name : preset.alias
        return (shown.range(of: " @").map { String(shown[..<$0.lowerBound]) } ?? shown).trimmingCharacters(in: .whitespaces)
    }

}

private struct StudioFilamentNamesKey: EnvironmentKey {
    static let defaultValue = StudioFilamentNames()
}

extension EnvironmentValues {
    /// The names of the loaded profiles' filaments, for views that show what the printer reports.
    var studioFilamentNames: StudioFilamentNames {
        get { self[StudioFilamentNamesKey.self] }
        set { self[StudioFilamentNamesKey.self] = newValue }
    }
}
