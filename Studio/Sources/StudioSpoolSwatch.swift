import SwiftUI

// Spool colour views shared by the slot sheet and the Device filament panel
// (moved from StudioFilamentSlotSheet.swift). AMS spools stay round; project
// filaments use `StudioFilamentChip`.

/// Bambu's colour disc; multi-colour spools as stripes (ctype 1) or a gradient (ctype 0).
/// Calm: a 0.5 pt inner edge (`swatchEdge`) like the filament chip; empty is `control`.
struct SpoolDisc: View {
    let colors: [String]
    var type = 2

    var body: some View {
        Circle().fill(fill).overlay(Circle().strokeBorder(StudioColor.swatchEdge, lineWidth: 0.5))
    }

    private var fill: AnyShapeStyle {
        let list = colors.map { SlotColor.color($0) }
        guard list.count > 1 else { return AnyShapeStyle(list.first ?? StudioColor.control) }
        if type == 0 { return AnyShapeStyle(LinearGradient(colors: list, startPoint: .topLeading, endPoint: .bottomTrailing)) }
        let step = 1 / Double(list.count)
        let stops = list.enumerated().flatMap { pair in
            [Gradient.Stop(color: pair.element, location: Double(pair.offset) * step),
             Gradient.Stop(color: pair.element, location: Double(pair.offset + 1) * step)]
        }
        return AnyShapeStyle(AngularGradient(gradient: Gradient(stops: stops), center: .center, angle: .degrees(-90)))
    }
}

enum SlotColor {
    /// Uppercase RRGGBBAA, or nil for invalid and cleared (alpha 00) colours.
    static func normalized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let hex = raw.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).uppercased()
        guard hex.count == 6 || hex.count == 8, hex.allSatisfy(\.isHexDigit) else { return nil }
        let full = hex.count == 6 ? hex + "FF" : hex
        return full.hasSuffix("00") ? nil : full
    }

    /// cols when reported, else tray_color.
    static func trayColors(_ tray: StudioPrinterTray?) -> [String] {
        guard let tray else { return [] }
        return (tray.colors.isEmpty ? [tray.color ?? ""] : tray.colors).compactMap { normalized($0) }
    }

    static func color(_ hex: String?) -> Color {
        guard let hex, hex.count == 6 || hex.count == 8, let rgb = UInt32(hex.prefix(6), radix: 16) else {
            return StudioColor.control
        }
        return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    /// A custom colour with alpha forced to FF, as Bambu does.
    static func hex(_ color: Color) -> String? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        func byte(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "%02X%02X%02XFF", byte(red), byte(green), byte(blue))
    }

    /// Display-only colour families. Matching, edits and commands always use
    /// the original value, including alpha. The hex stays visible for precision.
    static func name(_ raw: String?) -> String? {
        guard let hex = normalized(raw), let rgb = UInt32(hex.prefix(6), radix: 16) else { return nil }
        let r = Double(rgb >> 16), g = Double((rgb >> 8) & 255), b = Double(rgb & 255)
        let high = max(r, g, b), low = min(r, g, b), span = high - low
        if high < 28 { return "Black" }
        if span < 20 { return low > 230 ? "White" : high < 90 ? "Dark gray" : high > 183 ? "Light gray" : "Gray" }
        let sector = high == r ? (g - b) / span : high == g ? 2 + (b - r) / span : 4 + (r - g) / span
        let hue = (sector * 60 + 360).truncatingRemainder(dividingBy: 360)
        switch hue {
        case 15..<46: return high < 175 ? "Brown" : low > 150 ? "Beige" : "Orange"
        case 46..<70: return "Yellow"
        case 70..<160: return "Green"
        case 160..<195: return high < 180 ? "Teal" : "Cyan"
        case 195..<255: return "Blue"
        case 255..<295: return "Purple"
        case 295..<335: return "Magenta"
        default: return low > 90 && high > 190 ? "Pink" : "Red"
        }
    }

    static func summary(_ colors: [String], type: Int) -> String {
        guard let first = normalized(colors.first), let family = name(first) else { return "Not set" }
        if colors.count == 1 { return family + " · #" + String(first.prefix(6)) }
        return "\(colors.count) colors · " + (type == 0 ? "gradient" : "multi-color")
    }
}
