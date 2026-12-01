import SwiftUI

/// The Printer panel's "Nozzle" box, laid out as Bambu Studio 2.9.1 lays it
/// out (the owner's screenshot of 12 Nov 2026, and `NozzleRackPanel` in its
/// source): a row of size pills, one row of hotend slots (L, then R1...Rn for
/// the hotends the right side can use), and under them the AMS units of each
/// side. Display and choice of size only; nothing here talks to the printer.
enum StudioNozzleBoxPresentation {
    struct Slot: Equatable, Identifiable {
        /// "L", "R1" ... "R6".
        let label: String
        /// "0.4", or "?" when the printer has not read this hotend.
        let diameter: String
        /// "Std", "HF", "TPU HF", "E3D HF", or "" when unknown.
        let flow: String
        /// Not the size the project prints with.
        let dimmed: Bool
        var id: String { label }
        var spoken: String {
            // "L", "R3", or just a number on a printer with one tool head and a rack (H3C).
            (label == "L" ? "Left hotend" : label.hasPrefix("R") ? "Right hotend " + label.dropFirst() : "Hotend " + label)
                + ", " + diameter + " millimeters"
                + (flow.isEmpty ? "" : ", " + flow) + (dimmed ? ", not the chosen size" : "")
        }
    }

    struct Size: Equatable, Identifiable {
        /// The printer preset that has this size.
        let preset: String
        /// "0.4".
        let label: String
        let diameter: Double
        let selected: Bool
        /// False when the connected printer holds no hotend of this size.
        let available: Bool
        var id: String { preset }
    }

    /// One AMS unit as its slots' colors; nil is an empty slot.
    struct Unit: Equatable, Identifiable {
        let id: Int
        let colors: [String?]
    }

    static func number(_ diameter: Double) -> String { String(format: "%g", diameter) }

    /// NozzleVolumeType as the two or three letters under a slot.
    static func flowShort(volumeType: Int) -> String {
        switch volumeType {
        case 0: return "Std"
        case 1: return "HF"
        case 3: return "TPU HF"
        case 4: return "TPU"
        case 5: return "E3D HF"
        default: return ""
        }
    }

    private static func same(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.0001 }

    /// The hotends the printer reports: the left one as L; the right
    /// toolhead's and then the rack's, in rack order, as R1...Rn. Empty rack
    /// positions are not slots. Nil when the report holds no hotend at all.
    static func slots(left: StudioNozzleGrouping.Hotend?, right: [StudioNozzleGrouping.Hotend], chosen: Double?) -> [Slot]? {
        func slot(_ hotend: StudioNozzleGrouping.Hotend, label: String) -> Slot {
            Slot(label: label, diameter: hotend.diameter.map(number) ?? "?", flow: hotend.flow.map(flowShort(volumeType:)) ?? "",
                 dimmed: { if let diameter = hotend.diameter, let chosen { return !same(diameter, chosen) }; return false }())
        }
        let result = (left.map { [slot($0, label: "L")] } ?? []) + right.enumerated().map { slot($0.element, label: "R\($0.offset + 1)") }
        return result.isEmpty ? nil : result
    }

    /// Without a printer's report: the project's own nozzle setup. `sides`
    /// holds, per nozzle (left first), the flow types and how many of each.
    static func slots(configuration sides: [[(volumeType: Int, count: Int)]], diameters: [Double]) -> [Slot] {
        var result: [Slot] = []
        for (side, entries) in sides.enumerated() {
            let diameter = diameters.indices.contains(side) ? diameters[side] : diameters.last
            var number = 0
            for entry in entries where entry.count > 0 {
                for _ in 0..<min(entry.count, 12) {
                    number += 1
                    let label = sides.count < 2 ? String(number) : (side == 0 ? "L" : "R\(number)")
                    result.append(Slot(label: label, diameter: diameter.map(Self.number) ?? "?",
                                       flow: flowShort(volumeType: entry.volumeType), dimmed: false))
                }
            }
            if side == 0, sides.count > 1 { number = 0 }
        }
        return result
    }

    /// The project's hotends with their own sizes (several sizes on one plate): one slot per hotend,
    /// numbered in rack order. Runs without a size take the printer's (`diameters`).
    static func slots(runs sides: [[StudioNozzleCount]], diameters: [Double]) -> [Slot] {
        guard sides.contains(where: { $0.contains { $0.diameter != nil } }) else {
            return slots(configuration: sides.map { $0.map { (volumeType: $0.volumeType, count: $0.count) } }, diameters: diameters)
        }
        var result: [Slot] = []
        for (side, entries) in sides.enumerated() {
            let fallback = diameters.indices.contains(side) ? diameters[side] : diameters.last
            var number = 0
            for entry in entries where entry.count > 0 {
                for _ in 0..<min(entry.count, 12) {
                    number += 1
                    let label = sides.count < 2 ? String(number) : (side == 0 ? "L" : "R\(number)")
                    result.append(Slot(label: label, diameter: entry.diameter ?? fallback.map(Self.number) ?? "?",
                                       flow: flowShort(volumeType: entry.volumeType), dimmed: false))
                }
            }
        }
        return result
    }

    /// `variants`: the printer model's presets as (name, diameter), any order.
    /// `held`: the sizes the connected printer holds, nil when unknown.
    static func sizes(variants: [(name: String, diameter: Double)], selected: String, held: [Double]?) -> [Size] {
        var seen: [Double] = []
        return variants.sorted { $0.diameter == $1.diameter ? $0.name < $1.name : $0.diameter < $1.diameter }.compactMap { variant in
            // One pill per size; the selected preset wins a tie.
            if seen.contains(where: { same($0, variant.diameter) }) && variant.name != selected { return nil }
            seen.append(variant.diameter)
            return Size(preset: variant.name, label: number(variant.diameter), diameter: variant.diameter,
                        selected: variant.name == selected,
                        available: variant.name == selected || held.map { $0.contains { same($0, variant.diameter) } } ?? true)
        }
    }

    /// The AMS units of one side (1 left, 2 right) from the spools the printer reports.
    static func units(_ slots: [StudioPrinterSyncSlot], side: Int) -> [Unit] {
        let mine = slots.filter { $0.logicalExtruder == side }
        return Set(mine.map(\.amsID)).sorted().map { ams in
            let count = (0..<4).contains(ams) ? 4 : 1
            var colors = [String?](repeating: nil, count: count)
            for slot in mine where slot.amsID == ams && colors.indices.contains(slot.trayID) {
                colors[slot.trayID] = StudioPrinterSync.normalizedColor(slot.color)
            }
            return Unit(id: ams, colors: colors)
        }
    }
}

/// A hotend as the row draws it: its label on top, a short stem under it.
struct StudioHotendGlyph: View {
    let label: String
    var dimmed = false

    var body: some View {
        VStack(spacing: 0) {
            // A hotend that is not in use is quieter, not faint: its words keep a readable contrast
            // (the whole glyph at 40 % failed the contrast check); only the shapes fade.
            Text(label).font(.system(size: 9.5, weight: .bold)).foregroundStyle(dimmed ? StudioColor.textTertiary : StudioColor.textPrimary)
                .lineLimit(1).minimumScaleFactor(0.7)
                .frame(width: 24, height: 15)
                .background(StudioColor.control.opacity(dimmed ? 0.5 : 1), in: Capsule())
            // Only the stem is hidden. Hiding the whole glyph made one accessibility node of label and
            // stem together, and the contrast audit then judged the label against that mixed picture.
            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(StudioColor.textSecondary.opacity(dimmed ? 0.35 : 1))
                .frame(width: 6, height: 20)
                .accessibilityHidden(true)
        }
    }
}

/// One AMS unit as a few small bars in its spools' colors.
struct StudioAMSMiniIcon: View {
    let unit: StudioNozzleBoxPresentation.Unit

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(unit.colors.enumerated()), id: \.offset) { _, hex in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(hex.flatMap { StudioMaterialColors.Value(hex: $0) }?.color ?? Color.clear)
                    .overlay(RoundedRectangle(cornerRadius: 2, style: .continuous).strokeBorder(StudioColor.fieldBorder, lineWidth: 1))
                    .frame(width: 7, height: 16)
            }
        }
        .padding(3)
        .background(StudioColor.control, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .accessibilityHidden(true)
    }
}
