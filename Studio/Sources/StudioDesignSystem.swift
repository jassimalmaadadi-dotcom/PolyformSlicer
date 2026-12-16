import SwiftUI
import UIKit

// Redesign design system (docs/specs/redesign.md §1). Tokens and shared
// components for the Prepare, Preview and Device redesign. Components take
// plain values and closures, never `StudioModel`, so the gallery
// (`StudioDesignGallery`) and unit tests can build them directly.

// MARK: - 1.1 Colour tokens

/// Semantic light/dark colour tokens with Increase Contrast variants. Every value is a
/// `UIColor { traits in … }` that switches on `accessibilityContrast == .high`.
///
/// Calm redesign (docs/specs/calm-redesign.md "Tokens"): one ground (#141518)
/// for `window`, `app`, `topBar` and `canvas`; text levels primary #F2F2F4,
/// value #D1D1D6, secondary #A1A1A8, tertiary #9A9AA2; orange for brand actions and selection. Printer status keeps semantic colors.
enum StudioColor {
    enum Token: String, CaseIterable {
        case window, app, topBar, surface, surfaceHeader, raised, control, canvas, panel, chrome
        case hairline, divider, fieldBorder, panelBorder, chromeHairline, toolBorder, swatchEdge
        case textPrimary, textValue, textSecondary, textMuted, textTertiary, textDisabled, iconOff
        case selectedRow
        case accent, accentFill, accentFillPressed, accentText, accentIcon, accentSurface, successSurface, successText, success
        case modified, warning, danger, dangerText, dangerSurface, dangerBorder, dangerFill, liveDot
        case chipLight, chipLightText, chipDark, chipDarkBorder, onAccent, onDanger
        case segmentSelected, segmentSelectedText
    }

    struct Value: Equatable {
        let normal: UInt32
        let increased: UInt32
        var opacity: CGFloat = 1
        var increasedOpacity: CGFloat = 1
    }

    static func value(_ token: Token) -> Value {
        switch token {
        // One ground colour: the window, the top band, the Device page and the canvas.
        case .window: return Value(normal: 0x141518, increased: 0x141518)
        case .app: return Value(normal: 0x141518, increased: 0x141518)
        case .topBar: return Value(normal: 0x141518, increased: 0x141518)
        case .surface: return Value(normal: 0x222327, increased: 0x222327)
        case .surfaceHeader: return Value(normal: 0x26272C, increased: 0x2E2F35)
        case .raised: return Value(normal: 0x2C2D33, increased: 0x34353B)
        /// Secondary button and disabled primary fill.
        case .control: return Value(normal: 0x34353B, increased: 0x3E3F46)
        case .canvas: return Value(normal: 0x141518, increased: 0x141518)
        case .panel: return Value(normal: 0x222327, increased: 0x222327, opacity: 0.94, increasedOpacity: 1)
        /// Floating canvas capsules (`.studioChrome()`).
        case .chrome: return Value(normal: 0x2C2D32, increased: 0x2C2D32, opacity: 0.86, increasedOpacity: 1)
        case .hairline: return Value(normal: 0x303137, increased: 0x5A5A62)
        /// 0.5 pt row and group dividers (white 6 %).
        case .divider: return Value(normal: 0xFFFFFF, increased: 0x5A5A62, opacity: 0.06, increasedOpacity: 1)
        case .fieldBorder: return Value(normal: 0x3A3B42, increased: 0x8A8A94)
        /// 0.5 pt panel edge (white 7 %), visible over any backdrop.
        case .panelBorder: return Value(normal: 0xFFFFFF, increased: 0x8A8A94, opacity: 0.07, increasedOpacity: 1)
        case .chromeHairline: return Value(normal: 0xFFFFFF, increased: 0x8A8A94, opacity: 0.07, increasedOpacity: 1)
        case .toolBorder: return Value(normal: 0x3A3B42, increased: 0x8A8A94)
        /// The 0.5 pt inner edge of filament and spool swatches.
        case .swatchEdge: return Value(normal: 0xFFFFFF, increased: 0xA8A8B0, opacity: 0.14, increasedOpacity: 1)
        case .textPrimary: return Value(normal: 0xF2F2F4, increased: 0xFFFFFF)
        /// Numbers and chosen values in rows.
        case .textValue: return Value(normal: 0xD1D1D6, increased: 0xE8E8EA)
        /// Labels and section headers.
        case .textSecondary: return Value(normal: 0xA1A1A8, increased: 0xC9C9CF)
        /// Tertiary: captions, slot tags, units, group headers. Never darker on `surface`, to keep 4.5 : 1.
        case .textMuted: return Value(normal: 0x9A9AA2, increased: 0xC0C0C6)
        case .textTertiary: return Value(normal: 0x9A9AA2, increased: 0xC0C0C6)
        case .textDisabled: return Value(normal: 0x6E6E76, increased: 0x8A8A94)
        case .iconOff: return Value(normal: 0x7A7A84, increased: 0xA8A8B0)
        /// A selected row (object list, plate, slot): white 9 %, not green.
        case .selectedRow: return Value(normal: 0xFFFFFF, increased: 0xFFFFFF, opacity: 0.09, increasedOpacity: 0.16)
        case .accent: return Value(normal: 0xFF8100, increased: 0xFFAD62)
        /// The one primary action (Slice plate, Print), under `onAccent` text.
        case .accentFill: return Value(normal: 0xFF8100, increased: 0xFFAD62)
        case .accentFillPressed: return Value(normal: 0xE16D00, increased: 0xFF9A40)
        case .accentText: return Value(normal: 0xFFAD62, increased: 0xFFD2AD)
        case .accentIcon: return Value(normal: 0xFF910F, increased: 0xFFAD62)
        case .accentSurface: return Value(normal: 0x3B2B20, increased: 0x3B2B20)
        case .successSurface: return Value(normal: 0x1E3A28, increased: 0x1E3A28)
        case .successText: return Value(normal: 0x9BE6B4, increased: 0xC8F2D6)
        case .success: return Value(normal: 0x30D158, increased: 0x4CE070)
        /// The "changed from preset" dot (#FF9F0A, the spec's attention dot).
        case .modified: return Value(normal: 0xFF9F0A, increased: 0xFFB340)
        case .warning: return Value(normal: 0xFF9F0A, increased: 0xFFB340)
        /// Destructive glyphs and status (3 : 1 part); text uses `dangerText`.
        case .danger: return Value(normal: 0xFF453A, increased: 0xFF6961)
        case .dangerText: return Value(normal: 0xFF8A80, increased: 0xFFB3AC)
        case .dangerSurface: return Value(normal: 0x3A2624, increased: 0x3A2624)
        case .dangerBorder: return Value(normal: 0x7A3A36, increased: 0xB8574F)
        case .dangerFill: return Value(normal: 0xD13A30, increased: 0xB8322A)
        case .liveDot: return Value(normal: 0xFF5A4E, increased: 0xFF5A4E)
        case .chipLight: return Value(normal: 0xF2F2EE, increased: 0xF2F2EE)
        case .chipLightText: return Value(normal: 0x1A1A1D, increased: 0x1A1A1D)
        case .chipDark: return Value(normal: 0x1C1C1E, increased: 0x1C1C1E)
        case .chipDarkBorder: return Value(normal: 0x7A7A82, increased: 0xA8A8B0)
        case .onAccent: return Value(normal: 0x211008, increased: 0x000000)
        /// White text on `dangerFill`.
        case .onDanger: return Value(normal: 0xFFFFFF, increased: 0xFFFFFF)
        case .segmentSelected: return Value(normal: 0xF2F2F4, increased: 0xFFFFFF)
        case .segmentSelectedText: return Value(normal: 0x1A1A1D, increased: 0x000000)
        }
    }

    static func lightValue(_ token: Token) -> Value {
        switch token {
        case .window, .app, .topBar, .canvas: return Value(normal: 0xF2F3F5, increased: 0xFFFFFF)
        case .surface, .panel: return Value(normal: 0xFFFFFF, increased: 0xFFFFFF)
        case .surfaceHeader: return Value(normal: 0xF5F6F7, increased: 0xF0F1F3)
        case .raised, .chrome: return Value(normal: 0xE9EBEE, increased: 0xE3E5E8)
        case .control: return Value(normal: 0xDEE1E5, increased: 0xD0D3D8)
        case .hairline, .divider, .panelBorder, .chromeHairline: return Value(normal: 0xD2D5DA, increased: 0x6B7078)
        case .fieldBorder, .toolBorder, .swatchEdge: return Value(normal: 0x9A9FA8, increased: 0x5C626C)
        case .textPrimary: return Value(normal: 0x17191D, increased: 0x000000)
        case .textValue: return Value(normal: 0x30343B, increased: 0x101216)
        case .textSecondary: return Value(normal: 0x505660, increased: 0x292D33)
        case .textMuted, .textTertiary: return Value(normal: 0x5C626C, increased: 0x30343B)
        case .textDisabled: return Value(normal: 0x858A93, increased: 0x686E78)
        case .iconOff: return Value(normal: 0x686E78, increased: 0x3B4049)
        case .selectedRow: return Value(normal: 0xE0E4E9, increased: 0xCDD3DC)
        case .accent: return Value(normal: 0xA74200, increased: 0x743000)
        case .accentFill: return Value(normal: 0xE36A00, increased: 0xE36A00)
        case .accentFillPressed: return Value(normal: 0xCA5900, increased: 0xCA5900)
        case .accentText, .accentIcon: return Value(normal: 0x9D3C00, increased: 0x743000)
        case .successText, .success: return Value(normal: 0x00712E, increased: 0x005321)
        case .accentSurface: return Value(normal: 0xFFEDE0, increased: 0xFFE2CD)
        case .successSurface: return Value(normal: 0xE0F2E6, increased: 0xD5EBDD)
        case .modified, .warning: return Value(normal: 0x945200, increased: 0x713C00)
        case .danger, .dangerText, .liveDot: return Value(normal: 0xB52420, increased: 0x8F1613)
        case .dangerSurface: return Value(normal: 0xFCEAE8, increased: 0xF8DDD9)
        case .dangerBorder: return Value(normal: 0xC65D54, increased: 0x9D2D25)
        case .dangerFill: return Value(normal: 0xBC2C24, increased: 0x95221C)
        case .onAccent: return value(token)
        case .onDanger: return Value(normal: 0xFFFFFF, increased: 0xFFFFFF)
        case .segmentSelected: return Value(normal: 0xFFFFFF, increased: 0xFFFFFF)
        case .segmentSelectedText: return Value(normal: 0x17191D, increased: 0x000000)
        case .chipLight, .chipLightText, .chipDark, .chipDarkBorder: return value(token)
        }
    }

    static func uiColor(hex: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// The trait-switching `UIColor` for a token.
    static func uiColor(_ token: Token) -> UIColor {
        return UIColor { traits in
            let light = traits.userInterfaceStyle == .light
            let value = traits.userInterfaceIdiom == .phone
                ? phoneAccent(token, light: light) ?? (light ? lightValue(token) : value(token))
                : (light ? lightValue(token) : value(token))
            return traits.accessibilityContrast == .high
                ? uiColor(hex: value.increased, alpha: value.increasedOpacity)
                : uiColor(hex: value.normal, alpha: value.opacity)
        }
    }

    private static func phoneAccent(_ token: Token, light: Bool) -> Value? {
        switch token {
        case .accentFill: return Value(normal: 0xDDA077, increased: 0xEDAD83)
        case .accentFillPressed: return Value(normal: 0xC58963, increased: 0xDDA077)
        case .accent, .accentIcon, .accentText:
            return light ? Value(normal: 0x854B2C, increased: 0x673719)
                         : Value(normal: 0xDDA077, increased: 0xF4C5A4)
        case .accentSurface:
            return light ? Value(normal: 0xF4E6DB, increased: 0xEEDCCE)
                         : Value(normal: 0x302922, increased: 0x3B2D23)
        default: return nil
        }
    }

    /// The token resolved for normal or Increase Contrast (for contrast math).
    @MainActor static func resolved(_ token: Token, increasedContrast: Bool, light: Bool = false) -> UIColor {
        uiColor(token).resolvedColor(with: UITraitCollection {
            $0.userInterfaceStyle = light ? .light : .dark
            $0.accessibilityContrast = increasedContrast ? .high : .normal
        })
    }

    static func color(_ token: Token) -> Color { Color(uiColor: uiColor(token)) }

    /// The ground: behind everything, and the 3D canvas.
    static let window = color(.window)
    /// Legacy name for the ground (same value as `window`).
    static let app = color(.app)
    /// Legacy name for the ground (same value as `window`); floating bars use `chrome`.
    static let topBar = color(.topBar)
    static let surface = color(.surface)
    static let surfaceHeader = color(.surfaceHeader)
    static let raised = color(.raised)
    /// Secondary buttons and the disabled primary button.
    static let control = color(.control)
    /// Legacy name for the ground (same value as `window`).
    static let canvas = color(.canvas)
    static let panel = color(.panel)
    /// Floating canvas capsules; use `.studioChrome()` rather than this colour directly.
    static let chrome = color(.chrome)
    static let hairline = color(.hairline)
    static let divider = color(.divider)
    static let fieldBorder = color(.fieldBorder)
    static let panelBorder = color(.panelBorder)
    static let chromeHairline = color(.chromeHairline)
    static let toolBorder = color(.toolBorder)
    static let swatchEdge = color(.swatchEdge)
    static let textPrimary = color(.textPrimary)
    /// Numbers and chosen values (#D1D1D6).
    static let textValue = color(.textValue)
    /// Labels and section headers (#A1A1A8).
    static let textSecondary = color(.textSecondary)
    /// Tertiary text (#9A9AA2); same as `textTertiary`.
    static let textMuted = color(.textMuted)
    static let textTertiary = color(.textTertiary)
    static let textDisabled = color(.textDisabled)
    static let iconOff = color(.iconOff)
    /// A selected row or item that is not an action: white 9 %.
    static let selectedRow = color(.selectedRow)
    /// Control parts only (switch track, progress, canvas selection). Never under text.
    static let accent = color(.accent)
    /// The one primary action's fill, under `onAccent` text.
    static let accentFill = color(.accentFill)
    static let accentFillPressed = color(.accentFillPressed)
    static let accentText = color(.accentText)
    static let accentIcon = color(.accentIcon)
    static let accentSurface = color(.accentSurface)
    static let successSurface = color(.successSurface)
    static let successText = color(.successText)
    static let success = color(.success)
    /// The "changed from preset" dot. Never colour a label with it.
    static let modified = color(.modified)
    /// Warnings (replaces system orange).
    static let warning = color(.warning)
    /// Destructive glyphs (replaces system red); text uses `dangerText`.
    static let danger = color(.danger)
    static let dangerText = color(.dangerText)
    static let dangerSurface = color(.dangerSurface)
    static let dangerBorder = color(.dangerBorder)
    static let dangerFill = color(.dangerFill)
    static let liveDot = color(.liveDot)
    static let chipLight = color(.chipLight)
    static let chipLightText = color(.chipLightText)
    static let chipDark = color(.chipDark)
    static let chipDarkBorder = color(.chipDarkBorder)
    /// Dark text on `accentFill` (#06210F, 5.8 : 1).
    static let onAccent = color(.onAccent)
    static let onDanger = color(.onDanger)
    static let segmentSelected = color(.segmentSelected)
    static let segmentSelectedText = color(.segmentSelectedText)
}

/// WCAG 2.2 contrast math on resolved colours.
enum StudioContrast {
    static func components(_ color: UIColor) -> (red: Double, green: Double, blue: Double, alpha: Double) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if !color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var white: CGFloat = 0
            color.getWhite(&white, alpha: &a)
            r = white; g = white; b = white
        }
        return (Double(r), Double(g), Double(b), Double(a))
    }

    static func relativeLuminance(red: Double, green: Double, blue: Double) -> Double {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// Contrast of `foreground` (composited by its alpha) over an opaque `background`.
    static func ratio(_ foreground: UIColor, on background: UIColor) -> Double {
        let bg = components(background)
        let fg = components(foreground)
        let blend = { (f: Double, b: Double) in f * fg.alpha + b * (1 - fg.alpha) }
        let l1 = relativeLuminance(red: blend(fg.red, bg.red), green: blend(fg.green, bg.green), blue: blend(fg.blue, bg.blue))
        let l2 = relativeLuminance(red: bg.red, green: bg.green, blue: bg.blue)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    @MainActor static func ratio(_ foreground: StudioColor.Token, on background: StudioColor.Token, increasedContrast: Bool) -> Double {
        ratio(StudioColor.resolved(foreground, increasedContrast: increasedContrast),
              on: StudioColor.resolved(background, increasedContrast: increasedContrast))
    }
}

// MARK: - 1.2 Type scale

/// Mockup type sizes mapped to system text styles so they scale with Dynamic Type.
/// Calm scale: 11 / 12 / 13 / 15 / 17 / 20 / 24 (docs/specs/calm-redesign.md).
/// - badge 11 · toolLabel, caption 12 · footnote 13
/// - sectionHeader 13 semibold (sidebar sections) · groupHeader 12 semibold (setting groups)
/// - rowLabel, body 15 · bodyStrong 15 semibold · value 15 tabular (numbers in rows) · tab 15
/// - sectionTitle 17 semibold (card and sheet titles) · statValue, editValue 17
/// - tileValue 20 semibold tabular (stats) · heroValue 24 bold
enum StudioFont: CaseIterable {
    case toolLabel, badge, caption, footnote, rowLabel, body, bodyStrong, sectionTitle, tab
    case statValue, editValue, tileValue, heroValue
    case sectionHeader, groupHeader, value

    /// The mockup size at the default (Large) text size.
    var size: CGFloat {
        switch self {
        case .badge: return 11
        case .toolLabel, .caption, .groupHeader: return 12
        case .footnote, .sectionHeader: return 13
        case .rowLabel, .body, .bodyStrong, .tab, .value: return 15
        case .sectionTitle, .statValue, .editValue: return 17
        case .tileValue: return 20
        case .heroValue: return 24
        }
    }

    var weight: Font.Weight {
        switch self {
        case .badge, .bodyStrong, .sectionTitle, .statValue, .editValue, .tileValue, .sectionHeader, .groupHeader: return .semibold
        case .heroValue: return .bold
        default: return .regular
        }
    }

    var textStyle: Font.TextStyle {
        switch self {
        case .toolLabel, .badge: return .caption2
        case .caption, .groupHeader: return .caption
        case .footnote, .sectionHeader: return .footnote
        case .rowLabel, .body, .bodyStrong, .value: return .subheadline
        case .tab: return .callout
        case .sectionTitle, .statValue: return .headline
        case .editValue: return .body
        case .tileValue: return .title3
        case .heroValue: return .title2
        }
    }

    var uiTextStyle: UIFont.TextStyle {
        switch textStyle {
        case .caption2: return .caption2
        case .caption: return .caption1
        case .footnote: return .footnote
        case .subheadline: return .subheadline
        case .callout: return .callout
        case .headline: return .headline
        case .title3: return .title3
        case .title2: return .title2
        default: return .body
        }
    }

    /// Value tokens use tabular digits (the mockup's `tabular-nums`).
    var usesMonospacedDigits: Bool {
        switch self {
        case .statValue, .editValue, .tileValue, .heroValue, .badge, .value: return true
        default: return false
        }
    }

    /// The point size this token resolves to at a content size category.
    func scaledSize(for category: UIContentSizeCategory) -> CGFloat {
        UIFontMetrics(forTextStyle: uiTextStyle)
            .scaledValue(for: size, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
    }
}

private struct StudioFontModifier: ViewModifier {
    let token: StudioFont
    let weight: Font.Weight
    let monospacedDigits: Bool
    @ScaledMetric private var size: CGFloat

    init(token: StudioFont, weight: Font.Weight?, monospacedDigits: Bool?) {
        self.token = token
        self.weight = weight ?? token.weight
        self.monospacedDigits = monospacedDigits ?? token.usesMonospacedDigits
        _size = ScaledMetric(wrappedValue: token.size, relativeTo: token.textStyle)
    }

    func body(content: Content) -> some View {
        // `.fontWeight` keeps Bold Text working on top of the chosen weight.
        let font = Font.system(size: size)
        return content
            .font(monospacedDigits ? font.monospacedDigit() : font)
            .fontWeight(weight)
    }
}

extension View {
    /// `.studioFont(.rowLabel)`: the redesign type scale, scaled with Dynamic Type.
    func studioFont(_ token: StudioFont, weight: Font.Weight? = nil, monospacedDigits: Bool? = nil) -> some View {
        modifier(StudioFontModifier(token: token, weight: weight, monospacedDigits: monospacedDigits))
    }
}

/// An SF Symbol drawn at a mockup size that scales with Dynamic Type (capped at 2×).
struct StudioSymbol: View {
    let name: String
    let color: Color?
    @ScaledMetric private var scaled: CGFloat
    private let base: CGFloat
    private let weight: Font.Weight

    init(_ name: String, size: CGFloat, relativeTo style: Font.TextStyle = .body, weight: Font.Weight = .regular, color: Color? = nil) {
        self.name = name
        self.color = color
        self.base = size
        self.weight = weight
        _scaled = ScaledMetric(wrappedValue: size, relativeTo: style)
    }

    var body: some View {
        Image(systemName: name)
            .font(.system(size: min(scaled, base * 2)))
            .fontWeight(weight)
            .foregroundStyle(color.map(AnyShapeStyle.init) ?? AnyShapeStyle(.foreground))
            .accessibilityHidden(true)
    }
}

// MARK: - 1.3 Spacing, 1.4 radii, 1.5 sizes

/// Calm spacing scale: 4 / 8 / 12 / 16 / 20 / 24 / 32. Each name is its value
/// in points. `x2` is for optical nudges and hit-area compensation only;
/// never use it as layout spacing.
enum StudioSpace {
    static let x2: CGFloat = 2, x4: CGFloat = 4, x8: CGFloat = 8
    static let x12: CGFloat = 12, x16: CGFloat = 16, x20: CGFloat = 20, x24: CGFloat = 24
    static let x32: CGFloat = 32
    /// The scale itself.
    static let all: [CGFloat] = [4, 8, 12, 16, 20, 24, 32]

    static let gutter: CGFloat = 16
    static let cardPaddingSidebar: CGFloat = 12
    static let cardPaddingDevice: CGFloat = 16
    static let rowIndent: CGFloat = 32
    static let rowGap: CGFloat = 8
    static let tileGap: CGFloat = 8
    /// Between the toolbar's labelled tools (kept at 2 so 13 tools fit beside the sidebar).
    static let toolGap: CGFloat = 2
    static let tabPadding: CGFloat = 24
    /// One left and right inset for everything in the sidebar panel.
    static let sidebarInset: CGFloat = 20
    /// Vertical gap between sidebar sections.
    static let sectionGap: CGFloat = 24
}

/// One geometry for every floating piece over the 3D canvas (Prepare and Preview).
enum StudioCanvasInsets {
    /// Distance of floating chrome from every canvas edge.
    static let edge: CGFloat = 16
    /// Gap between neighbouring floating pieces.
    static let gap: CGFloat = 12
    /// Height of every bottom bar (plate strip, object bar, mode capsule), on one baseline.
    static let bottomBarHeight: CGFloat = 52
    /// Height of top capsules (workspace switcher, project, actions).
    static let topCapsuleHeight: CGFloat = 44
}

/// Calm radii: panel 26, tile 12, field 10, swatch 7, plus capsules.
enum StudioRadius {
    /// Filament swatches (was 3).
    static let chip: CGFloat = 7
    static let swatch: CGFloat = 7
    static let field: CGFloat = 10
    static let control: CGFloat = 10
    static let tile: CGFloat = 12
    /// Floating panels, cards and the sidebar (was 16). On a 52 pt bar this is a capsule.
    static let panel: CGFloat = 26
    /// Segmented pill track; drawn shapes that should be round use `Capsule()`.
    static let pill: CGFloat = 18
    static let splitButton: CGFloat = 20
    static let switchCapsule: CGFloat = 15
}

enum StudioSize {
    static let minimumTarget: CGFloat = 44
    static let topBar: CGFloat = 56
    static let splitButton: CGFloat = 40
    static let splitButtonMenu: CGFloat = 40
    static let iconButton: CGFloat = 44
    static let sectionHeader: CGFloat = 48
    static let processHeader: CGFloat = 52
    static let menuField: CGFloat = 44
    static let menuFieldRow: CGFloat = 40
    static let menuFieldRowMinWidth: CGFloat = 168
    static let valueBox: CGFloat = 40
    static let stepperDrawnWidth: CGFloat = 34
    static let stepperHitWidth: CGFloat = 44
    static let stepperHitHeight: CGFloat = 48
    static let valueMinWidth: CGFloat = 54
    static let unitSlot: CGFloat = 44
    static let pillSegment: CGFloat = 34
    static let underlineTabSidebar: CGFloat = 46
    static let underlineTabDevice: CGFloat = 44
    static let toolLabeled = CGSize(width: 66, height: 58)
    /// The calm toolbar's tool (Main.dc.html: 58 × 52, 11 pt labels). Not yet the default.
    static let toolCompact = CGSize(width: 58, height: 52)
    /// A labelled canvas tool's narrowest width; longer labels widen it.
    static let toolMinimumWidth: CGFloat = 52
    static let plateEdge: CGFloat = 48
    static let temperatureTile: CGFloat = 88
    static let slotTile: CGFloat = 112
    /// Settings rows keep their steady 48 pt rhythm (audit keep-list; ≥ 44 for touch).
    static let settingRow: CGFloat = 48
    /// The inspector's compact rows (owner, 10 Nov 2026: "even more compact"):
    /// a 34 pt row and a 30 pt value. The stepper signs use the full row height.
    static let compactSettingRow: CGFloat = 34
    static let compactValueBox: CGFloat = 30
    static let bareStepper: CGFloat = 35
    /// Filament swatch sizes: in-line marks, compact rows, sidebar rows.
    static let swatchSmall: CGFloat = 16
    static let swatchMedium: CGFloat = 20
    static let swatchLarge: CGFloat = 26
    /// Primary and secondary capsule buttons.
    static let capsuleButton: CGFloat = 44
}

extension View {
    /// The hit area is never under 44 × 44 pt, even when drawn smaller (`accessibility.md` §3.5).
    func studioMinimumTarget() -> some View {
        frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
    }

    /// Icon-only control accessibility (`accessibility.md` §3.6): label, large content viewer and pointer help.
    func studioIconButton(_ label: String, symbol: String? = nil, shortcut: String? = nil) -> some View {
        self
            .accessibilityLabel(label)
            .help(shortcut.map { "\(label) (\($0))" } ?? label)
            .accessibilityShowsLargeContentViewer {
                if let symbol { Label(label, systemImage: symbol) } else { Text(label) }
            }
    }

    /// A disabled control says why: `.help` (pointer), the accessibility hint
    /// (VoiceOver), and, for touch, a small popover when the control is tapped.
    @ViewBuilder func studioDisabledReason(_ reason: String?) -> some View {
        if let reason {
            self.disabled(true).help(reason).accessibilityHint(reason)
                .overlay { StudioDisabledReasonTap(reason: reason) }
        } else {
            self
        }
    }
}

/// Touch has no hover, and a disabled control gets no taps: this transparent
/// layer above it catches the tap and shows the reason.
private struct StudioDisabledReasonTap: View {
    let reason: String
    @State private var shown = false

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { shown = true }
            .popover(isPresented: $shown) {
                Text(reason)
                    .accessibilityIdentifier("disabled.reason.content")
                    .studioFont(.footnote)
                    .foregroundStyle(StudioColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 280, alignment: .leading)
                    .padding(StudioSpace.x12)
                    .presentationCompactAdaptation(.popover)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - 1.6 Surfaces

/// The shadow under floating chrome: black 35 %, radius 18, y 6 (calm spec).
enum StudioShadow {
    static let color = Color(uiColor: UIColor { traits in
        UIColor.black.withAlphaComponent(traits.userInterfaceStyle == .light ? 0.13 : 0.35)
    })
    static let radius: CGFloat = 18
    static let y: CGFloat = 6
}

private struct StudioPanelModifier: ViewModifier {
    let radius: CGFloat
    let elevated: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                // The shadow sits on the fill only, so the content never casts one.
                shape.fill(reduceTransparency ? StudioColor.surface : StudioColor.panel)
                    .shadow(color: elevated ? StudioShadow.color : .clear, radius: StudioShadow.radius, y: StudioShadow.y)
            }
            .overlay(shape.strokeBorder(StudioColor.panelBorder, lineWidth: 0.5))
    }
}

private struct StudioChromeModifier: ViewModifier {
    let radius: CGFloat?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = radius.map { AnyShape(RoundedRectangle(cornerRadius: $0, style: .continuous)) }
            ?? AnyShape(Capsule(style: .continuous))
        content
            .background {
                shape.fill(reduceTransparency ? StudioColor.raised : StudioColor.chrome)
                    .shadow(color: StudioShadow.color, radius: StudioShadow.radius, y: StudioShadow.y)
            }
            .overlay(shape.stroke(StudioColor.chromeHairline, lineWidth: 0.5))
            .contentShape(shape)
    }
}

extension View {
    /// Floating canvas panel (sidebar, legend, cut card): `panel` fill (opaque with Reduce
    /// Transparency), a 0.5 pt white-7 % edge and, when `elevated`, the floating shadow. No Liquid Glass.
    func studioPanel(radius: CGFloat = StudioRadius.panel, elevated: Bool = true) -> some View {
        modifier(StudioPanelModifier(radius: radius, elevated: elevated))
    }

    /// Every floating bar over the canvas (top capsules, toolbar, plate strip, object and
    /// group bars, mode capsules): a capsule by default (pass `radius` for a rounded
    /// rectangle), `chrome` fill, 0.5 pt `chromeHairline` and the floating shadow.
    func studioChrome(radius: CGFloat? = nil) -> some View { modifier(StudioChromeModifier(radius: radius)) }
}

// MARK: - 1.7 Shared states

private struct StudioForcedPressedKey: EnvironmentKey { static let defaultValue = false }
private struct StudioForcedFocusKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Gallery only: draw controls in their pressed look.
    var studioForcedPressed: Bool {
        get { self[StudioForcedPressedKey.self] }
        set { self[StudioForcedPressedKey.self] = newValue }
    }
    /// Gallery only: draw controls with their keyboard focus ring.
    var studioForcedFocus: Bool {
        get { self[StudioForcedFocusKey.self] }
        set { self[StudioForcedFocusKey.self] = newValue }
    }
}

/// Fills for the shared button style. `pressed` is the one-step darker fill.
struct StudioButtonFill {
    var normal: Color
    var pressed: Color

    static let clear = StudioButtonFill(normal: .clear, pressed: StudioColor.raised)
    static let accent = StudioButtonFill(normal: StudioColor.accentFill, pressed: StudioColor.accentFillPressed)
    /// Secondary actions and disabled primaries (`control` fill).
    static let neutral = StudioButtonFill(normal: StudioColor.control, pressed: StudioColor.raised)
    static let control = StudioButtonFill(normal: StudioColor.control, pressed: StudioColor.raised)
    static let surface = StudioButtonFill(normal: StudioColor.surface, pressed: StudioColor.raised)
    static let raised = StudioButtonFill(normal: StudioColor.raised, pressed: StudioColor.control)
    static let danger = StudioButtonFill(normal: StudioColor.dangerFill, pressed: StudioColor.dangerFill.opacity(0.85))
    /// Legacy green tint; selection now uses `selectedRow` or `selected`.
    static let accentSurface = StudioButtonFill(normal: StudioColor.accentSurface, pressed: StudioColor.raised)
    /// A selected row that is not an action (white 9 %).
    static let selectedRow = StudioButtonFill(normal: StudioColor.selectedRow, pressed: StudioColor.raised)
    /// Calm redesign: the selected item of a set (plate, tab) is a light pill.
    static let selected = StudioButtonFill(normal: StudioColor.segmentSelected, pressed: StudioColor.textValue)
}

/// The press, focus and hover behaviour every redesigned button shares (spec 1.7).
/// The action fires on lift; pressed darkens the fill one step; keyboard focus
/// draws a 2 pt `accent` ring 2 pt outside; the trackpad gets a plain highlight.
struct StudioPressStyle: ButtonStyle {
    var fill: StudioButtonFill = .clear
    var radius: CGFloat = StudioRadius.control
    var border: Color? = nil
    var borderWidth: CGFloat = 1
    var capsule = false
    var pressedTint: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        StudioPressBody(configuration: configuration, style: self)
    }
}

private struct StudioPressBody: View {
    let configuration: ButtonStyleConfiguration
    let style: StudioPressStyle
    @Environment(\.isFocused) private var isFocused
    @Environment(\.studioForcedPressed) private var forcedPressed
    @Environment(\.studioForcedFocus) private var forcedFocus

    var body: some View {
        let pressed = configuration.isPressed || forcedPressed
        let shape = style.capsule
            ? AnyShape(Capsule(style: .continuous))
            : AnyShape(RoundedRectangle(cornerRadius: style.radius, style: .continuous))
        let focusShape = style.capsule
            ? AnyShape(Capsule(style: .continuous))
            : AnyShape(RoundedRectangle(cornerRadius: style.radius + 2, style: .continuous))
        configuration.label
            .environment(\.studioPressedTint, pressed ? style.pressedTint : nil)
            .background(pressed ? style.fill.pressed : style.fill.normal, in: shape)
            .overlay {
                if let border = style.border {
                    if style.capsule {
                        Capsule(style: .continuous).strokeBorder(border, lineWidth: style.borderWidth)
                    } else {
                        RoundedRectangle(cornerRadius: style.radius, style: .continuous).strokeBorder(border, lineWidth: style.borderWidth)
                    }
                }
            }
            .overlay {
                if isFocused || forcedFocus {
                    focusShape.stroke(StudioColor.accent, lineWidth: 2).padding(-3)
                }
            }
            .contentShape(.hoverEffect, shape)
            .hoverEffect(.highlight)
    }
}

// MARK: - 1.7.1 Capsule buttons

/// The app's text buttons: 44 pt capsules (fix 18).
/// - primary: the one main action of a screen or sheet. `accentFill`, `onAccent`, 15 pt bold.
///   Disabled: `control` fill with `textDisabled`, never a muddy green.
/// - secondary: Cancel, Done in a tool mode, Connect…: `control` fill, `textPrimary`, 15 pt semibold.
/// - destructive: confirmed deletes and stops: `dangerFill`, `onDanger`.
/// - quiet: text only (links, tertiary actions), `textPrimary`, pressed shows `raised`.
/// Use `.buttonStyle(.studioPrimary)` etc., or `StudioPrimaryButton` for a ready-made one.
struct StudioCapsuleButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive, quiet }

    var kind: Kind
    /// Drawn height; the hit area stays at least 44 pt.
    var height: CGFloat = StudioSize.capsuleButton
    /// Stretch to the available width (sheet footers).
    var fullWidth = false

    func makeBody(configuration: Configuration) -> some View {
        StudioCapsuleButtonBody(configuration: configuration, style: self)
    }
}

private struct StudioCapsuleButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let style: StudioCapsuleButtonStyle
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.studioForcedPressed) private var forcedPressed
    @Environment(\.isFocused) private var isFocused
    @Environment(\.studioForcedFocus) private var forcedFocus

    private var fill: StudioButtonFill {
        guard isEnabled else { return StudioButtonFill(normal: StudioColor.control, pressed: StudioColor.control) }
        switch style.kind {
        case .primary: return .accent
        case .secondary: return .control
        case .destructive: return .danger
        case .quiet: return .clear
        }
    }

    private var foreground: Color {
        guard isEnabled else { return StudioColor.textDisabled }
        switch style.kind {
        case .primary: return StudioColor.onAccent
        case .destructive: return StudioColor.onDanger
        case .secondary, .quiet: return StudioColor.textPrimary
        }
    }

    var body: some View {
        let pressed = configuration.isPressed || forcedPressed
        configuration.label
            .studioFont(.body, weight: style.kind == .primary ? .bold : .semibold)
            .foregroundStyle(foreground)
            .lineLimit(1)
            // The title keeps its width: a toolbar slot once squeezed "Cancel" to one glyph.
            .fixedSize(horizontal: !style.fullWidth, vertical: false)
            .padding(.horizontal, StudioSpace.x20)
            .frame(maxWidth: style.fullWidth ? .infinity : nil, minHeight: style.height)
            .background(pressed ? fill.pressed : fill.normal, in: Capsule(style: .continuous))
            .overlay {
                if isFocused || forcedFocus {
                    Capsule(style: .continuous).stroke(StudioColor.textPrimary, lineWidth: 2).padding(-3)
                }
            }
            .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
            .contentShape(Capsule(style: .continuous))
            .contentShape(.hoverEffect, Capsule(style: .continuous))
            .hoverEffect(.highlight)
    }
}

extension ButtonStyle where Self == StudioCapsuleButtonStyle {
    /// The one primary action: orange capsule, dark text.
    static var studioPrimary: StudioCapsuleButtonStyle { StudioCapsuleButtonStyle(kind: .primary) }
    /// A neutral capsule (Cancel, Done, Connect…).
    static var studioSecondary: StudioCapsuleButtonStyle { StudioCapsuleButtonStyle(kind: .secondary) }
    /// A confirmed destructive action.
    static var studioDestructive: StudioCapsuleButtonStyle { StudioCapsuleButtonStyle(kind: .destructive) }
    /// Text only.
    static var studioQuiet: StudioCapsuleButtonStyle { StudioCapsuleButtonStyle(kind: .quiet) }
}

/// A ready-made primary capsule ("Import model", "Connect printer…", "Add").
/// With a `reason` it is disabled and says why.
struct StudioPrimaryButton: View {
    let title: String
    let symbol: String?
    let identifier: String
    let reason: String?
    let fullWidth: Bool
    let action: () -> Void

    init(_ title: String, symbol: String? = nil, identifier: String, reason: String? = nil, fullWidth: Bool = false,
         action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.identifier = identifier
        self.reason = reason
        self.fullWidth = fullWidth
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: StudioSpace.x8) {
                if let symbol { StudioSymbol(symbol, size: 16, relativeTo: .subheadline, weight: .semibold) }
                Text(title)
            }
        }
        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: fullWidth))
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
        .help(reason ?? title)
        .studioDisabledReason(reason)
    }
}

/// Marker for headers that already set `.isHeader` on their own title.
protocol StudioAccessibilityHeader {}

// MARK: - 1.8.1 Section header

struct StudioSectionHeader<Trailing: View>: View, StudioAccessibilityHeader {
    /// plain / band: a sidebar section title (Printer, Filament, Process): 13 pt
    /// semibold `textSecondary`, no fill, a 0.5 pt divider above `band` sections.
    /// group: a settings group: 12 pt semibold `textTertiary` and a trailing
    /// divider. Headers recede so the rows lead. With `collapsed`, the title
    /// folds its section. `symbol` is kept so existing callers compile; it is
    /// drawn only with `showsSymbol: true` (calm design: no header icons).
    enum Style { case plain, band, group }

    let title: String
    let symbol: String
    let style: Style
    let height: CGFloat
    let collapsed: Binding<Bool>?
    let showsSymbol: Bool
    let displayTitle: String?
    let trailing: Trailing
    /// In the inspector's compact rows the group title sits tight on its block.
    @Environment(\.studioCompactValueFields) private var compact

    init(_ title: String, symbol: String, style: Style = .band, height: CGFloat = StudioSize.sectionHeader,
         collapsed: Binding<Bool>? = nil, showsSymbol: Bool = false, displayTitle: String? = nil,
         @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.symbol = symbol
        self.style = style
        self.height = height
        self.collapsed = collapsed
        self.showsSymbol = showsSymbol
        self.displayTitle = displayTitle
        self.trailing = trailing()
    }

    var body: some View {
        switch style {
        case .group where showsSymbol:
            // A settings group with its icon (owner, 2 Nov): a small tinted
            // badge and a primary title, so each group reads as a section.
            HStack(spacing: StudioSpace.x8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(StudioColor.accentSurface)
                    StudioSymbol(symbol, size: 11, relativeTo: .caption, weight: .semibold, color: StudioColor.accentIcon)
                }
                .frame(width: 22, height: 22)
                Text(displayTitle ?? title)
                    .studioFont(.sectionHeader)
                    .foregroundStyle(StudioColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                trailing
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isHeader)
            .padding(.leading, StudioSpace.x16)
            .padding(.trailing, StudioSpace.x8)
            .padding(.top, compact ? StudioSpace.x12 : StudioSpace.x16)
            .padding(.bottom, compact ? StudioSpace.x4 : StudioSpace.x8)
        case .group:
            HStack(spacing: StudioSpace.x8) {
                titleElement(font: .groupHeader, color: StudioColor.textTertiary)
                Rectangle().fill(StudioColor.divider).frame(height: 0.5)
                    .accessibilityHidden(true)
                trailing
            }
            .padding(.leading, StudioSpace.x16)
            .padding(.trailing, StudioSpace.x8)
            .padding(.top, StudioSpace.x12)
            .padding(.bottom, StudioSpace.x4)
        case .plain, .band:
            HStack(spacing: StudioSpace.x8) {
                if let collapsed {
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) { collapsed.wrappedValue.toggle() }
                    } label: {
                        // The fold arrow sits before the title: calm, and it leaves
                        // the Process header room for its controls.
                        HStack(spacing: StudioSpace.x8) {
                            StudioSymbol("chevron.down", size: 11, relativeTo: .caption, weight: .semibold,
                                         color: StudioColor.textTertiary)
                                .rotationEffect(.degrees(collapsed.wrappedValue ? -90 : 0))
                            titleElement(font: .sectionHeader, color: StudioColor.textSecondary)
                        }
                        .frame(minHeight: StudioSize.minimumTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: .clear), radius: StudioRadius.control))
                    .accessibilityLabel(title)
                    .accessibilityValue(collapsed.wrappedValue ? "Collapsed" : "Expanded")
                    .accessibilityHint("Shows or hides this section")
                    .accessibilityAddTraits(.isHeader)
                } else {
                    titleElement(font: .sectionHeader, color: StudioColor.textSecondary)
                }
                Spacer(minLength: 0)
                trailing
            }
            .padding(.leading, StudioSpace.x16)
            .padding(.trailing, StudioSpace.x8)
            .frame(maxWidth: .infinity, minHeight: height)
            .overlay(alignment: .top) {
                if style == .band { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }
            }
        }
    }

    private func titleElement(font: StudioFont, color: Color) -> some View {
        HStack(spacing: StudioSpace.x8) {
            if showsSymbol { StudioSymbol(symbol, size: 13, relativeTo: .footnote, color: color) }
            Text(displayTitle ?? title)
                .studioFont(font)
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isHeader)
    }
}

extension StudioSectionHeader where Trailing == EmptyView {
    init(_ title: String, symbol: String, style: Style = .band, height: CGFloat = StudioSize.sectionHeader,
         collapsed: Binding<Bool>? = nil, showsSymbol: Bool = false, displayTitle: String? = nil) {
        self.init(title, symbol: symbol, style: style, height: height, collapsed: collapsed, showsSymbol: showsSymbol, displayTitle: displayTitle) {
            EmptyView()
        }
    }
}

/// A Form section header in the calm style: 13 pt semibold `textSecondary`, sentence case kept.
struct StudioFormHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .studioFont(.sectionHeader)
            .foregroundStyle(StudioColor.textSecondary)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - 1.8.2 Value field

/// Pure stepping for the −/+ buttons of a value box.
enum StudioStepping {
    /// Steps `raw` by `delta`, clamped. Returns nil when `raw` isn't a number:
    /// a draft the person is typing is never "repaired".
    static func step(_ raw: String, by delta: Double, minimum: Double?, maximum: Double?,
                     integer: Bool, keepsPercent: Bool) -> String? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        var hadPercent = false
        if keepsPercent, text.hasSuffix("%") {
            hadPercent = true
            text = String(text.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty, text.range(of: #"^[+-]?(\d+\.?\d*|\.\d+)$"#, options: .regularExpression) != nil,
              let value = Double(text), value.isFinite, delta.isFinite else { return nil }
        let digits = integer ? 0 : max(decimalPlaces(in: text), decimalPlaces(of: delta))
        var result = integer ? (value + delta).rounded() : value + delta
        if let minimum { result = max(minimum, result) }
        if let maximum { result = min(maximum, result) }
        let scale = pow(10, Double(digits))
        result = (result * scale).rounded() / scale
        if result == 0 { result = 0 } // no "-0"
        let formatted = String(format: "%.\(digits)f", locale: Locale(identifier: "en_US_POSIX"), result)
        return hadPercent ? formatted + "%" : formatted
    }

    /// The default step for a setting (spec 1.8.2). `shown` is the value as displayed,
    /// used for "1 in the last shown digit" when no rule matches.
    static func defaultStep(key: String, type: String, unit: String, shown: String? = nil) -> Double {
        let unit = unit.trimmingCharacters(in: .whitespaces)
        let key = key.lowercased()
        if unit == "%" || type == "percent" { return 5 }
        if unit == "mm/s" { return 10 }
        if unit.hasSuffix("°C") { return 5 }
        if unit == "°" { return 5 }
        if key.contains("line_width") { return 0.01 }
        if unit == "mm" && key.contains("height") { return 0.04 }
        if type == "int" || type == "ints" { return 1 }
        if let shown {
            let digits = decimalPlaces(in: shown.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
            return pow(10, -Double(digits))
        }
        return 1
    }

    static func decimalPlaces(in text: String) -> Int {
        guard let dot = text.firstIndex(of: ".") else { return 0 }
        return text[text.index(after: dot)...].prefix { $0.isNumber }.count
    }

    static func decimalPlaces(of value: Double) -> Int {
        var v = abs(value)
        var places = 0
        while places < 6 && abs(v - v.rounded()) > 1e-9 {
            v *= 10
            places += 1
        }
        return places
    }

    /// Spoken unit for VoiceOver ("mm" → "millimetres").
    static func spokenUnit(_ unit: String) -> String {
        switch unit {
        case "mm": return "millimeters"
        case "mm/s": return "millimeters per second"
        case "mm/s²": return "millimeters per second squared"
        case "°C": return "degrees Celsius"
        case "°": return "degrees"
        case "%": return "percent"
        case "s": return "seconds"
        case "g": return "grams"
        case "per kg": return "per kilogram"
        default: return unit
        }
    }
}

/// A 40 pt value box: − on the left, the editor, the unit, + on the right.
/// Calm style: one quiet `raised` fill and no stroke at rest (a 1.5 pt light
/// ring while editing, `dangerText` on error); the number is 15 pt SF Pro with
/// tabular digits in `textValue`. The −/+ steppers stay for touch.
/// Identifiers: the box `identifier`, the buttons `identifier.decrease` / `identifier.increase`;
/// the convenience editor is `identifier.field`.
struct StudioValueField<Editor: View>: View {
    let title: String
    let unit: String
    let identifier: String
    let canDecrement: Bool
    let canIncrement: Bool
    let onDecrement: () -> Void
    let onIncrement: () -> Void
    let accessibilityValueText: String
    let error: String?
    let focused: Bool
    let editor: Editor
    let unitAccessory: AnyView?
    let reservesTrailingHitSpace: Bool
    let passiveUnitWidth: CGFloat?
    @Environment(\.isEnabled) private var isEnabled
    /// Compact (the settings sidebar): no − / + buttons, so the box is about
    /// half as wide. Typing, arrow keys and VoiceOver adjust still change it.
    @Environment(\.studioCompactValueFields) private var compact

    init(title: String, unit: String, identifier: String,
         canDecrement: Bool, canIncrement: Bool,
         onDecrement: @escaping () -> Void, onIncrement: @escaping () -> Void,
         accessibilityValue: String, error: String? = nil, focused: Bool = false,
         unitAccessory: AnyView? = nil, reservesTrailingHitSpace: Bool = false,
         passiveUnitWidth: CGFloat? = nil, @ViewBuilder editor: () -> Editor) {
        self.title = title
        self.unit = unit
        self.identifier = identifier
        self.canDecrement = canDecrement
        self.canIncrement = canIncrement
        self.onDecrement = onDecrement
        self.onIncrement = onIncrement
        self.accessibilityValueText = accessibilityValue
        self.error = error
        self.focused = focused
        self.editor = editor()
        self.unitAccessory = unitAccessory
        self.reservesTrailingHitSpace = reservesTrailingHitSpace
        self.passiveUnitWidth = passiveUnitWidth
    }

    private var borderColor: Color {
        if error != nil { return StudioColor.dangerText }
        if focused { return compact ? StudioColor.accent : StudioColor.textSecondary }
        return .clear
    }
    /// Compact: the value is plain text until it is edited.
    private var box: CGFloat { compact ? StudioSize.compactValueBox : StudioSize.valueBox }
    private var hit: CGFloat { compact ? StudioSize.compactSettingRow : StudioSize.minimumTarget }

    private var spokenValue: String {
        if let error { return accessibilityValueText + ", needs fixing: " + error }
        return accessibilityValueText
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: StudioSpace.x4) {
            HStack(spacing: 0) {
                if compact {
                    bareStepper("−", label: "Decrease " + title, enabled: canDecrement,
                                reason: "Already at the lowest value", id: ".decrease", action: onDecrement)
                } else {
                    stepper("−", label: "Decrease " + title, enabled: canDecrement,
                            reason: "Already at the lowest value", id: ".decrease", action: onDecrement)
                }
                editor
                    .multilineTextAlignment(.trailing)
                    .studioFont(.value)
                    .foregroundStyle(isEnabled ? StudioColor.textValue : StudioColor.textDisabled)
                    // Keep the ordinary 44-point hit frame, but let scaled
                    // numeric text use its intrinsic height at accessibility sizes.
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: compact ? 0 : StudioSize.valueMinWidth, minHeight: hit,
                           alignment: .trailing)
                    .contentShape(Rectangle())
                    .padding(.vertical, -(hit - box) / 2)
                    // Clear of the − button's hit frame, which reaches past its drawing.
                    // Compact: the − sign's own frame already leaves air on both sides of it.
                    .padding(.leading, compact ? StudioSpace.x2 : (StudioSize.stepperHitWidth - StudioSize.stepperDrawnWidth) / 2)
                    .accessibilityLabel(title)
                    .accessibilityValue(spokenValue)
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: if canIncrement { onIncrement() }
                        case .decrement: if canDecrement { onDecrement() }
                        @unknown default: break
                        }
                    }
                if let unitAccessory {
                    unitAccessory
                        // The plus button's 44-point target extends 5 points
                        // into its neighbour. Keep the unit menu clear of it.
                        .padding(.trailing, (StudioSize.stepperHitWidth - StudioSize.stepperDrawnWidth) / 2)
                } else {
                    Text(unit)
                        .studioFont(.caption)
                        // Secondary, not tertiary: the system's contrast audit failed "mm" and "layers" on the row ground.
                        .foregroundStyle(isEnabled ? StudioColor.textSecondary : StudioColor.textDisabled)
                        .lineLimit(1)
                        .padding(.leading, unit.isEmpty && passiveUnitWidth != nil ? 0 : StudioSpace.x4)
                        .frame(minWidth: passiveUnitWidth ?? StudioSize.unitSlot,
                               maxWidth: passiveUnitWidth, alignment: .leading)
                        .accessibilityHidden(true)
                }
                if compact {
                    bareStepper("+", label: "Increase " + title, enabled: canIncrement,
                                reason: "Already at the highest value", id: ".increase", trailing: true, action: onIncrement)
                } else {
                    stepper("+", label: "Increase " + title, enabled: canIncrement,
                            reason: "Already at the highest value", id: ".increase", action: onIncrement)
                }
            }
            // Settings reserve both outer stepper overhangs inside the paint.
            // The accessibility container and painted field then have the same
            // width as dropdowns, without shrinking either 44-point target.
            // Compact signs use the spare horizontal space as touch area.
            .padding(.leading, reservesTrailingHitSpace && !compact
                     ? (StudioSize.stepperHitWidth - StudioSize.stepperDrawnWidth) / 2 : 0)
            .padding(.trailing, reservesTrailingHitSpace && !compact
                     ? (StudioSize.stepperHitWidth - StudioSize.stepperDrawnWidth) / 2 : 0)
            .frame(minHeight: box)
            .background(compact ? (focused ? StudioColor.accentSurface : Color.clear) : StudioColor.raised,
                        in: RoundedRectangle(cornerRadius: compact ? 8 : StudioRadius.field, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: compact ? 8 : StudioRadius.field, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1.5))
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .studioFont(.footnote)
                    .foregroundStyle(StudioColor.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    /// The compact row's − / +: a light sign with no box, as tall as its row.
    /// `trailing`: the + sign is drawn at the end of its frame, in line with
    /// the dropdown arrows of the rows around it.
    private func bareStepper(_ glyph: String, label: String, enabled: Bool, reason: String, id: String,
                             trailing: Bool = false, action: @escaping () -> Void) -> some View {
        let active = enabled && isEnabled
        return Button(action: action) {
            Text(glyph)
                .studioFont(.editValue, weight: .regular)
                .foregroundStyle(active ? StudioColor.textTertiary : StudioColor.textDisabled)
                .padding(.trailing, trailing ? StudioSpace.x4 : 0)
                .frame(width: StudioSize.bareStepper, height: StudioSize.compactSettingRow,
                       alignment: trailing ? .trailing : .center)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.control), radius: 8))
        .padding(.vertical, -(StudioSize.compactSettingRow - StudioSize.compactValueBox) / 2)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier + id)
        .help(label)
        .studioDisabledReason(enabled ? nil : reason)
    }

    /// Drawn 34 × 40 inside the box; the hit frame is 44 × 48 and reaches 5 pt past the box edge.
    private func stepper(_ glyph: String, label: String, enabled: Bool, reason: String, id: String,
                         action: @escaping () -> Void) -> some View {
        let active = enabled && isEnabled
        return Button(action: action) {
            Text(glyph)
                .studioFont(.editValue, weight: .regular)
                .foregroundStyle(active ? StudioColor.textSecondary : StudioColor.textDisabled)
                .frame(width: StudioSize.stepperHitWidth, height: StudioSize.stepperHitHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.control), radius: StudioRadius.field))
        .padding(.horizontal, -(StudioSize.stepperHitWidth - StudioSize.stepperDrawnWidth) / 2)
        .padding(.vertical, -(StudioSize.stepperHitHeight - StudioSize.valueBox) / 2)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier + id)
        .help(label)
        .studioDisabledReason(enabled ? nil : reason)
    }
}

private struct StudioCompactValueFieldsKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Number boxes without − / + (see `StudioValueField`).
    var studioCompactValueFields: Bool {
        get { self[StudioCompactValueFieldsKey.self] }
        set { self[StudioCompactValueFieldsKey.self] = newValue }
    }
}

/// The plain editor used by the convenience initializer (gallery, Device temperature editor).
struct StudioValueFieldEditor: View {
    @Binding var value: Double
    let digits: Int
    let range: ClosedRange<Double>
    let step: Double
    let identifier: String
    /// Focus the field when it appears (Go to layer: open it and type).
    var focusOnAppear = false
    @State private var draft = ""
    @State private var selection: TextSelection?
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("", text: $draft, selection: $selection)
            .keyboardType(digits == 0 ? .numberPad : .decimalPad)
            .focused($isFocused)
            .accessibilityIdentifier(identifier)
            .onAppear { draft = format(value) }
            .task {
                // In a popover, focus only sticks once the presentation has settled.
                guard focusOnAppear else { return }
                try? await Task.sleep(for: .milliseconds(450))
                isFocused = true
            }
            .onChange(of: value) { _, new in if !isFocused { draft = format(new) } }
            .onChange(of: isFocused) { _, focused in if focused { selectWholeNumber() } else { commit() } }
            .onSubmit { commit() }
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                let factor = press.modifiers.contains(.shift) ? 10.0 : 1.0
                let delta = (press.key == .upArrow ? step : -step) * factor
                if let next = StudioStepping.step(draft, by: delta, minimum: range.lowerBound, maximum: range.upperBound,
                                                  integer: digits == 0, keepsPercent: false), let number = Double(next) {
                    draft = next
                    value = number
                }
                return .handled
            }
    }

    private func format(_ value: Double) -> String {
        String(format: "%.\(digits)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    /// Focusing selects the whole number, so typing replaces it instead of
    /// appending ("25" then 5 must give 5, not 255).
    private func selectWholeNumber() {
        let text = draft
        DispatchQueue.main.async {
            guard isFocused, draft == text else { return }
            selection = TextSelection(range: draft.startIndex..<draft.endIndex)
        }
    }

    private func commit() {
        if let number = Double(draft.trimmingCharacters(in: .whitespaces)), number.isFinite {
            value = min(max(number, range.lowerBound), range.upperBound)
        }
        draft = format(value)
    }
}

extension StudioValueField where Editor == StudioValueFieldEditor {
    /// Convenience for simple uses (gallery, Device temperature editor).
    init(title: String, value: Binding<Double>, step: Double, range: ClosedRange<Double>,
         digits: Int, unit: String, identifier: String, focusOnAppear: Bool = false) {
        let current = value.wrappedValue
        let shown = String(format: "%.\(digits)f", locale: Locale(identifier: "en_US_POSIX"), current)
        func stepped(_ delta: Double) {
            if let next = StudioStepping.step(String(format: "%.\(digits)f", locale: Locale(identifier: "en_US_POSIX"), value.wrappedValue),
                                              by: delta, minimum: range.lowerBound, maximum: range.upperBound,
                                              integer: digits == 0, keepsPercent: false),
               let number = Double(next) {
                value.wrappedValue = number
            }
        }
        self.init(title: title, unit: unit, identifier: identifier,
                  canDecrement: current > range.lowerBound, canIncrement: current < range.upperBound,
                  onDecrement: { stepped(-step) }, onIncrement: { stepped(step) },
                  accessibilityValue: shown + " " + StudioStepping.spokenUnit(unit)) {
            StudioValueFieldEditor(value: value, digits: digits, range: range, step: step, identifier: identifier + ".field",
                                   focusOnAppear: focusOnAppear)
        }
    }
}

// MARK: - 1.8.3 Menu field

/// A value that opens a menu. Calm style: the chevron trails the text.
/// - Row (the default below 44 pt, or `filled: false`): no fill; value in
///   `textValue`, flush right, then an 11 pt chevron. Use beside a row label.
/// - Tile (the default at 44 pt and up, or `filled: true`): a `raised` field,
///   used for the preset pickers; `modified` shows the "Edited" chip.
/// `modified` never colours the value: the row label carries the dot
/// (`.studioModified`), and VoiceOver hears "changed from preset".
struct StudioMenuField<Items: View, Leading: View>: View {
    let title: String
    let value: String
    let detail: String?
    let height: CGFloat
    let minWidth: CGFloat?
    let modified: Bool
    let identifier: String
    let reason: String?
    let filled: Bool?
    let alignsLeading: Bool
    let leading: Leading
    let items: Items
    private var nativeChoices: [StudioNativeMenuButton.Item]? = nil
    private var nativeEntries: [StudioNativeMenuButton.Entry]? = nil
    private var nativeActions: [String: () -> Void] = [:]
    /// The chosen value's picture (an asset name), drawn before its name.
    private var valuePicture: String? = nil
    @Environment(\.isEnabled) private var isEnabled
    /// In the inspector's compact rows a menu is as tall as its row.
    @Environment(\.studioCompactValueFields) private var compact

    init(title: String, value: String, detail: String? = nil,
         height: CGFloat = StudioSize.menuField, minWidth: CGFloat? = nil, modified: Bool = false, identifier: String,
         reason: String? = nil, filled: Bool? = nil, alignsLeading: Bool = false,
         @ViewBuilder leading: () -> Leading, @ViewBuilder items: () -> Items) {
        self.title = title
        self.value = value
        self.detail = detail
        self.height = height
        self.minWidth = minWidth
        self.modified = modified
        self.identifier = identifier
        self.reason = reason
        self.filled = filled
        self.alignsLeading = alignsLeading
        self.leading = leading()
        self.items = items()
    }

    private var enabled: Bool { isEnabled && reason == nil }
    private var isTile: Bool { filled ?? (height >= StudioSize.menuField) }

    private var spokenValue: String {
        [value, detail, modified ? "changed from preset" : nil].compactMap { $0 }.joined(separator: ", ")
    }

    var body: some View {
        Group {
            if let entries = nativeEntries ?? nativeChoices.map({ [.group(id: "studio.section.0", title: "", inline: true,
                                                                          children: $0.map(StudioNativeMenuButton.Entry.action))] }) {
                fieldLabel
                    .allowsHitTesting(false).accessibilityHidden(true)
                    .overlay {
                        StudioNativeMenuButton(entries: entries, enabled: enabled, actions: nativeActions,
                                               accessibilityLabel: title, accessibilityValue: spokenValue,
                                               identifier: identifier, accessibilityHint: reason)
                    }
            } else {
                Menu { items } label: { fieldLabel }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), radius: StudioRadius.field))
                    .accessibilityLabel(title)
                    .accessibilityValue(spokenValue)
                    .accessibilityIdentifier(identifier)
                    .studioDisabledReason(reason)
            }
        }
        .help(reason ?? title)
    }

    // Both presenters draw exactly the same field, including its 44-point target.
    private var fieldLabel: some View {
        let shape = RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous)
        let inset = max(0, (StudioSize.minimumTarget - height) / 2)
        return HStack(spacing: StudioSpace.x8) {
            leading
            if !isTile && !alignsLeading { Spacer(minLength: 0) }
            if let valuePicture {
                Image(valuePicture).resizable().interpolation(.high).scaledToFit()
                    .frame(width: 24, height: 24)
                    .opacity(enabled ? 1 : 0.4)
                    .accessibilityHidden(true)
            }
            Text(value)
                .studioFont(.body)
                .foregroundStyle(!enabled ? StudioColor.textDisabled : (isTile ? StudioColor.textPrimary : StudioColor.textValue))
                // Preserve words such as “Displacement” as a single readable
                // unit while allowing multiword choices to use two lines.
                .lineLimit(value.contains(where: \.isWhitespace) ? 2 : 1)
                .minimumScaleFactor(0.85)
                .allowsTightening(true)
                .multilineTextAlignment(isTile || alignsLeading ? .leading : .trailing)
                .fixedSize(horizontal: false, vertical: true)
            if isTile && modified { StudioEditedChip() }
            if isTile || alignsLeading { Spacer(minLength: 0) }
            if let detail {
                Text(detail)
                    .studioFont(.footnote, monospacedDigits: true)
                    .foregroundStyle(enabled ? StudioColor.textTertiary : StudioColor.textDisabled)
                    .lineLimit(1)
            }
            StudioSymbol("chevron.up.chevron.down", size: 11, relativeTo: .caption, weight: .semibold,
                         color: enabled ? StudioColor.textTertiary : StudioColor.textDisabled)
        }
        .padding(.horizontal, isTile ? StudioSpace.x12 : StudioSpace.x4)
        .frame(minWidth: minWidth, minHeight: compact ? height : max(height, StudioSize.minimumTarget))
        .background(shape.fill(isTile ? StudioColor.raised : .clear).padding(.vertical, inset))
        .contentShape(Rectangle())
    }
}

extension StudioMenuField where Leading == EmptyView {
    init(title: String, value: String, detail: String? = nil,
         height: CGFloat = StudioSize.menuField, minWidth: CGFloat? = nil, modified: Bool = false, identifier: String,
         reason: String? = nil, filled: Bool? = nil, alignsLeading: Bool = false, @ViewBuilder items: () -> Items) {
        self.init(title: title, value: value, detail: detail, height: height, minWidth: minWidth, modified: modified,
                  identifier: identifier, reason: reason, filled: filled, alignsLeading: alignsLeading, leading: { EmptyView() }, items: items)
    }
}

/// Flat String-backed setting choices use the existing native presenter. The
/// original ViewBuilder initializer remains available for nested/custom menus.
extension StudioMenuField where Items == EmptyView, Leading == EmptyView {
    init(title: String, value: String, entries: [StudioNativeMenuButton.Entry], actions: [String: () -> Void],
         detail: String? = nil, height: CGFloat = StudioSize.menuField, minWidth: CGFloat? = nil,
         modified: Bool = false, identifier: String, reason: String? = nil, filled: Bool? = nil,
         alignsLeading: Bool = false) {
        self.init(title: title, value: value, detail: detail, height: height, minWidth: minWidth, modified: modified,
                  identifier: identifier, reason: reason, filled: filled, alignsLeading: alignsLeading,
                  leading: { EmptyView() }, items: { EmptyView() })
        nativeEntries = entries; nativeActions = actions
    }

    /// `pictures`: an asset name per choice value that has a drawing (Bambu
    /// Studio's pattern pictures); the menu shows them and the field shows the
    /// chosen one.
    init(title: String, value: String, selection: Binding<String>, options: [(value: String, label: String)],
         detail: String? = nil, height: CGFloat = StudioSize.menuField, minWidth: CGFloat? = nil,
         modified: Bool = false, identifier: String, reason: String? = nil, filled: Bool? = nil,
         alignsLeading: Bool = false, pictures: [String: String] = [:]) {
        self.init(title: title, value: value, detail: detail, height: height, minWidth: minWidth, modified: modified,
                  identifier: identifier, reason: reason, filled: filled, alignsLeading: alignsLeading,
                  leading: { EmptyView() }, items: { EmptyView() })
        valuePicture = pictures[selection.wrappedValue]
        // Raw stored values, rather than order or display labels, keep actions
        // stable across reordering and localization. Duplicate values fail closed
        // in StudioNativeMenuButton; callbacks refresh on every native update.
        nativeChoices = options.map {
            StudioNativeMenuButton.Item(id: identifier + ".choice." + $0.value,
                                        title: $0.label, selected: $0.value == selection.wrappedValue,
                                        assetImage: pictures[$0.value])
        }
        for option in options {
            nativeActions[identifier + ".choice." + option.value] = { selection.wrappedValue = option.value }
        }
    }
}

/// A transparent native opener placed over a SwiftUI-drawn label. The native
/// menu is replaced only when its presentation changes; callbacks stay current
/// on every update. IDs must identify the same action across updates.
struct StudioNativeMenuButton: View {
    struct Item: Equatable {
        let id: String
        let title: String
        var systemImage: String? = nil
        /// nil is an ordinary action; true/false is a checkable choice.
        var selected: Bool? = nil
        var enabled = true
        /// A value token, never a fresh UIImage in a report-driven view body.
        var swatchHex: String? = nil
        /// An asset catalog picture for this choice (a pattern drawing).
        var assetImage: String? = nil
        var destructive = false
        var subtitle: String? = nil
        /// Optional operation identity: display-identical refreshes keep callbacks
        /// fresh, but an old action cannot become a different semantic request.
        var dispatchToken: AnyHashable? = nil
    }

    struct GroupPresentation: Equatable {
        var palette = false
        var enabled = true
    }

    indirect enum Entry: Equatable {
        case action(Item)
        case group(id: String, title: String, inline: Bool, children: [Entry], systemImage: String? = nil, presentation: GroupPresentation = .init())

        var items: [Item] {
            switch self {
            case .action(let item): return [item]
            case .group(_, _, _, let children, _, let presentation):
                let leaves = children.flatMap(\.items)
                guard !presentation.enabled else { return leaves }
                return leaves.map { item in var item = item; item.enabled = false; return item }
            }
        }
    }

    let entries: [Entry]
    var enabled = true
    let actions: [String: () -> Void]
    let accessibilityLabel: String
    var accessibilityValue: String? = nil
    let identifier: String
    var accessibilityHint: String? = nil

    init(sections: [[Item]], enabled: Bool = true, actions: [String: () -> Void],
         accessibilityLabel: String, accessibilityValue: String? = nil,
         identifier: String, accessibilityHint: String? = nil) {
        self.entries = Self.grouped(sections); self.enabled = enabled; self.actions = actions
        self.accessibilityLabel = accessibilityLabel; self.accessibilityValue = accessibilityValue
        self.identifier = identifier; self.accessibilityHint = accessibilityHint
    }

    init(entries: [Entry], enabled: Bool = true, actions: [String: () -> Void],
         accessibilityLabel: String, accessibilityValue: String? = nil,
         identifier: String, accessibilityHint: String? = nil) {
        self.entries = entries; self.enabled = enabled; self.actions = actions
        self.accessibilityLabel = accessibilityLabel; self.accessibilityValue = accessibilityValue
        self.identifier = identifier; self.accessibilityHint = accessibilityHint
    }

    private static func grouped(_ sections: [[Item]]) -> [Entry] {
        sections.enumerated().filter { !$0.element.isEmpty }.map { index, items in
            .group(id: "studio.section.\(index)", title: "", inline: true, children: items.map(Entry.action))
        }
    }

    var body: some View {
        NativeControl(parent: self)
            // SwiftUI also reconciles native control enablement. Express the
            // same availability in its environment and the action coordinator.
            .disabled(!enabled || entries.flatMap(\.items).isEmpty)
    }

    private struct NativeControl: UIViewRepresentable {
        let parent: StudioNativeMenuButton
        @Environment(\.isEnabled) private var environmentEnabled

        func makeCoordinator() -> StudioNativeMenuButton.Coordinator { .init() }

        func makeUIView(context: Context) -> UIButton {
            let button = StudioNativeMenuAnchorButton(frame: .zero)
            button.backgroundColor = .clear
            button.layer.cornerRadius = StudioRadius.field
            button.showsMenuAsPrimaryAction = true
            button.changesSelectionAsPrimaryAction = false
            button.preferredMenuElementOrder = .fixed
            button.tintColor = StudioColor.uiColor(.textPrimary)
            button.isAccessibilityElement = true
            return button
        }

        func updateUIView(_ button: UIButton, context: Context) {
            // Refresh callbacks even when the menu object and all displayed values
            // are unchanged. In particular, never retain a captured printer report.
            context.coordinator.update(button, entries: parent.entries,
                                       enabled: parent.enabled && environmentEnabled, actions: parent.actions)
            if button.accessibilityIdentifier != parent.identifier { button.accessibilityIdentifier = parent.identifier }
            if button.accessibilityLabel != parent.accessibilityLabel { button.accessibilityLabel = parent.accessibilityLabel }
            if button.accessibilityValue != parent.accessibilityValue { button.accessibilityValue = parent.accessibilityValue }
            if button.accessibilityHint != parent.accessibilityHint { button.accessibilityHint = parent.accessibilityHint }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
            let minimum = StudioSize.minimumTarget
            let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? minimum
            let height = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? minimum
            return CGSize(width: max(width, minimum), height: max(height, minimum))
        }

        static func dismantleUIView(_ uiView: UIButton, coordinator: StudioNativeMenuButton.Coordinator) {
            coordinator.invalidate()
            uiView.menu = nil
        }

    }

    @MainActor final class Coordinator {
        private var cachedEntries: [Entry]?
        private var cachedEnabled: Bool?
        private var currentItems: [String: [Item]] = [:]
        private var currentActions: [String: () -> Void] = [:]
        private var currentEnabled = false

        func update(_ button: UIButton, sections: [[Item]], enabled: Bool, actions: [String: () -> Void]) {
            update(button, entries: StudioNativeMenuButton.grouped(sections), enabled: enabled, actions: actions)
        }

        func update(_ button: UIButton, entries: [Entry], enabled: Bool, actions: [String: () -> Void]) {
            currentActions = actions
            // Menus update on every sidebar pass: regroup only new entries.
            let entriesChanged = cachedEntries != entries
            if entriesChanged { currentItems = Dictionary(grouping: entries.flatMap(\.items), by: \.id) }
            currentEnabled = enabled && !currentItems.isEmpty
            if button.isEnabled != currentEnabled { button.isEnabled = currentEnabled }
            guard entriesChanged || cachedEnabled != currentEnabled else { return }
            cachedEntries = entries; cachedEnabled = currentEnabled
            guard !currentItems.isEmpty else { button.menu = nil; return }
            func element(_ entry: Entry) -> UIMenuElement {
                switch entry {
                case .action(let item):
                    let id = item.id
                    let token = item.dispatchToken
                    let available = currentEnabled && item.enabled && currentItems[id]?.count == 1 && currentItems[id]?.first?.enabled == true
                    var attributes: UIMenuElement.Attributes = available ? [] : [.disabled]
                    if item.destructive { attributes.insert(.destructive) }
                    let action = UIAction(title: item.title,
                                          image: item.swatchHex.map(Self.swatch) ?? item.assetImage.flatMap { UIImage(named: $0) }
                                              ?? item.systemImage.flatMap { UIImage(systemName: $0) },
                                          identifier: UIAction.Identifier(rawValue: id),
                                          attributes: attributes,
                                          state: item.selected == true ? .on : .off) { [weak self] _ in
                        self?.perform(id, dispatchToken: token)
                    }
                    action.accessibilityIdentifier = id
                    action.subtitle = item.subtitle
                    return action
                case .group(let id, let title, let inline, let children, let image, let presentation):
                    let icon = image.flatMap { UIImage(systemName: $0) }
                    // UIKit offers no disabled UIMenu attributes. Preserve the
                    // unavailable parent as a disabled row; its value children
                    // remain in currentItems with inherited disabled state.
                    if !presentation.enabled && !inline {
                        let row = UIAction(title: title, image: icon, identifier: UIAction.Identifier(rawValue: id),
                                           attributes: [.disabled]) { _ in }
                        row.accessibilityIdentifier = id
                        return row
                    }
                    var options: UIMenu.Options = inline ? [.displayInline] : []
                    if presentation.palette { options.insert(.displayAsPalette) }
                    let menu = UIMenu(title: title, image: icon, identifier: UIMenu.Identifier(rawValue: id),
                                      options: options, children: children.map(element))
                    menu.accessibilityIdentifier = id
                    return menu
                }
            }
            button.menu = UIMenu(title: "", children: entries.map(element))
        }

        private static func swatch(_ hex: String) -> UIImage {
            let value = StudioMaterialColors.Value(hex: hex)
            let border = value?.usesDarkForeground == true ? UIColor.black : UIColor.white
            return UIGraphicsImageRenderer(size: CGSize(width: 18, height: 18)).image { _ in
                let path = UIBezierPath(roundedRect: CGRect(x: 1, y: 1, width: 16, height: 16), cornerRadius: 4)
                UIColor(value?.color ?? .gray).setFill(); path.fill()
                border.withAlphaComponent(0.35).setStroke(); path.stroke()
            }.withRenderingMode(.alwaysOriginal)
        }

        /// An old popup action can outlive a report, disable, or item removal.
        /// Resolve it against the latest input; duplicate IDs are rejected.
        func perform(_ id: String) { perform(id, dispatchToken: nil) }

        private func perform(_ id: String, dispatchToken: AnyHashable?) {
            guard currentEnabled, let matches = currentItems[id], matches.count == 1,
                  matches[0].enabled, matches[0].dispatchToken == dispatchToken,
                  let action = currentActions[id] else { return }
            action()
        }

        func invalidate() {
            currentEnabled = false; currentItems = [:]; currentActions = [:]
        }
    }
}

/// A retained interaction installed on the existing row host. It creates one
/// native coordinator per presentation, so old UIActions cannot retarget a later
/// request; the caller still checks live project/object/intent at dispatch.
@MainActor final class StudioNativeContextMenu: NSObject, UIContextMenuInteractionDelegate {
    struct Content {
        let entries: [StudioNativeMenuButton.Entry]
        let actions: [String: () -> Void]
        let enabled: Bool
        let owner: AnyHashable
    }
    var content: (() -> Content?)?
    private var presentedOwner: AnyHashable?
    private var presentationLease: UUID?
    private var presenter: StudioNativeMenuButton.Coordinator?
    private let menuHolder = UIButton(type: .custom)
    private var inheritedEnabled = true
    var currentMenu: UIMenu? { menuHolder.menu }
    private(set) var interaction: UIContextMenuInteraction?

    func install(on view: UIView) {
        guard interaction == nil else { return }
        let interaction = UIContextMenuInteraction(delegate: self)
        view.addInteraction(interaction)
        self.interaction = interaction
    }

    func setInheritedEnabled(_ enabled: Bool) {
        inheritedEnabled = enabled
        if !enabled { dismissStalePresentation() }
    }

    private func retirePresentation() {
        presenter?.invalidate(); presenter = nil; presentedOwner = nil; presentationLease = nil; menuHolder.menu = nil
    }

    private func dismissStalePresentation() {
        guard presenter != nil else { return }
        retirePresentation()
        interaction?.dismissMenu()
    }

    // A report-only update refreshes callbacks without replacing an unchanged
    // menu. Never retarget an already displayed action to a different owner.
    func refresh() {
        guard let presenter else { return }
        guard inheritedEnabled, let current = content?(), current.enabled,
              current.owner == presentedOwner else { dismissStalePresentation(); return }
        presenter.update(menuHolder, entries: current.entries, enabled: true, actions: current.actions)
    }

    func makeMenu() -> UIMenu? {
        retirePresentation()
        guard inheritedEnabled, let current = content?(), current.enabled else { return nil }
        let next = StudioNativeMenuButton.Coordinator()
        next.update(menuHolder, entries: current.entries, enabled: current.enabled, actions: current.actions)
        presenter = next
        presentedOwner = current.owner
        presentationLease = UUID()
        return menuHolder.menu
    }

    // UIKit may call an action provider after its configuration was retired.
    // Return only the still-current presentation, never a captured old menu.
    func actionProviderForCurrentPresentation() -> (([UIMenuElement]) -> UIMenu?)? {
        guard let lease = presentationLease else { return nil }
        return { [weak self] _ in
            guard let self, self.presentationLease == lease, self.presenter != nil,
                  self.inheritedEnabled, let current = self.content?(), current.enabled,
                  current.owner == self.presentedOwner else { return nil }
            return self.menuHolder.menu
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard makeMenu() != nil, let provider = actionProviderForCurrentPresentation() else { return nil }
        let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: provider)
        configuration.preferredMenuElementOrder = .fixed
        return configuration
    }

    func invalidate() {
        dismissStalePresentation()
        retirePresentation()
        if let interaction { interaction.view?.removeInteraction(interaction) }
        interaction = nil; content = nil
    }
}

/// Preserve an existing SwiftUI label while UIKit owns popup identity.
struct StudioNativeMenuLabel<Label: View>: View {
    let entries: [StudioNativeMenuButton.Entry]
    let actions: [String: () -> Void]
    let title: String
    let value: String?
    let identifier: String
    var enabled = true
    @ViewBuilder var label: () -> Label

    var body: some View {
        label().allowsHitTesting(false).accessibilityHidden(true)
            .overlay {
                StudioNativeMenuButton(entries: entries, enabled: enabled, actions: actions,
                                       accessibilityLabel: title, accessibilityValue: value, identifier: identifier)
            }
    }
}

private final class StudioNativeMenuAnchorButton: UIButton {
    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            backgroundColor = isHighlighted ? StudioColor.uiColor(.selectedRow) : .clear
        }
    }
}

/// The visual label is shared by SwiftUI content menus and native choice menus.
private struct StudioMenuValueLabel: View {
    let title: String
    let value: String
    let modified: Bool
    let enabled: Bool

    var body: some View {
        HStack(spacing: StudioSpace.x8) {
            Text(title)
                .studioFont(.body)
                .foregroundStyle(enabled ? StudioColor.textPrimary : StudioColor.textDisabled)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .studioModified(modified, spoken: false)
            Spacer(minLength: StudioSpace.x12)
            Text(value)
                .studioFont(.value)
                .foregroundStyle(enabled ? StudioColor.textValue : StudioColor.textDisabled)
                .lineLimit(1)
                .truncationMode(.middle)
            StudioSymbol("chevron.up.chevron.down", size: 11, relativeTo: .caption, weight: .semibold,
                         color: enabled ? StudioColor.textTertiary : StudioColor.textDisabled)
        }
        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
        .contentShape(Rectangle())
    }
}

// MARK: - 1.8.3.1 Menu value row

/// A full settings row that opens a menu (fix 9): the label on the left, the
/// value at 15 pt in `textValue` and an 11 pt chevron flush right; 44 pt tall.
/// Replaces `Picker` with `.pickerStyle(.menu)` and stock `Menu` rows.
/// The whole row is one button (`identifier`), spoken as "title, value".
struct StudioMenuValueRow<Items: View>: View {
    let title: String
    let value: String
    let modified: Bool
    let identifier: String
    let reason: String?
    let items: Items
    private var nativeEntries: [StudioNativeMenuButton.Entry]? = nil
    private var nativeActions: [String: () -> Void] = [:]
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, value: String, modified: Bool = false, identifier: String, reason: String? = nil,
         @ViewBuilder items: () -> Items) {
        self.title = title
        self.value = value
        self.modified = modified
        self.identifier = identifier
        self.reason = reason
        self.items = items()
    }

    private var enabled: Bool { isEnabled && reason == nil }
    private var spokenValue: String { modified ? value + ", changed from preset" : value }

    var body: some View {
        Group {
            if let nativeEntries {
                StudioMenuValueLabel(title: title, value: value, modified: modified, enabled: enabled)
                    .allowsHitTesting(false).accessibilityHidden(true)
                    .overlay {
                        StudioNativeMenuButton(entries: nativeEntries, enabled: enabled, actions: nativeActions,
                            accessibilityLabel: title, accessibilityValue: spokenValue,
                            identifier: identifier, accessibilityHint: reason)
                    }
            } else {
                Menu { items } label: {
                    StudioMenuValueLabel(title: title, value: value, modified: modified, enabled: enabled)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), radius: StudioRadius.field))
                .accessibilityLabel(title)
                .accessibilityValue(spokenValue)
                .accessibilityIdentifier(identifier)
            }
        }
        .help(reason ?? title)
        .studioDisabledReason(reason)
    }
}

extension StudioMenuValueRow where Items == EmptyView {
    /// The same full-width value-row drawing, with a cached sectioned native menu.
    init(_ title: String, value: String, entries: [StudioNativeMenuButton.Entry], actions: [String: () -> Void],
         modified: Bool = false, identifier: String, reason: String? = nil) {
        self.init(title, value: value, modified: modified, identifier: identifier, reason: reason) { EmptyView() }
        nativeEntries = entries; nativeActions = actions
    }
}

/// `StudioMenuValueRow` bound to a selection: the menu lists `options` with a
/// checkmark on the current one.
///
///     StudioMenuValue("Place on cut", selection: $placement,
///                     options: [(.keep, "Keep"), (.flat, "Flat on cut")], identifier: "cut.place")
struct StudioMenuValue<Selection: Hashable>: View {
    let title: String
    @Binding var selection: Selection
    let options: [(value: Selection, label: String)]
    let modified: Bool
    let identifier: String
    let reason: String?

    @Environment(\.isEnabled) private var isEnabled
    // Identity-only cache, not observed selection/command state. Reordering a
    // value retains its ID, so an already-open action cannot select a new value.
    @State private var identities = StudioMenuChoiceIdentities<Selection>()

    init(_ title: String, selection: Binding<Selection>, options: [(value: Selection, label: String)],
         modified: Bool = false, identifier: String, reason: String? = nil) {
        self.title = title
        self._selection = selection
        self.options = options
        self.modified = modified
        self.identifier = identifier
        self.reason = reason
    }

    private var currentLabel: String {
        options.first { $0.value == selection }?.label ?? String(describing: selection)
    }

    var body: some View {
        let enabled = isEnabled && reason == nil
        let binding = $selection
        let items = options.map { option in
            StudioNativeMenuButton.Item(id: identities.id(for: option.value), title: option.label,
                                        selected: option.value == selection)
        }
        var actions: [String: () -> Void] = [:]
        for option in options {
            let value = option.value
            actions[identities.id(for: value)] = { binding.wrappedValue = value }
        }
        return StudioMenuValueLabel(title: title, value: currentLabel, modified: modified, enabled: enabled)
            .allowsHitTesting(false).accessibilityHidden(true)
            .overlay {
                StudioNativeMenuButton(sections: [items], enabled: enabled, actions: actions,
                                       accessibilityLabel: title,
                                       accessibilityValue: modified ? currentLabel + ", changed from preset" : currentLabel,
                                       identifier: identifier, accessibilityHint: reason)
            }
            .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
            .help(reason ?? title)
    }
}

/// UUIDs are assigned to typed values, never to labels, hash strings or offsets.
/// The reference lives in its menu's State but does not publish body changes.
private final class StudioMenuChoiceIdentities<Selection: Hashable> {
    private var ids: [Selection: String] = [:]
    func id(for value: Selection) -> String {
        if let existing = ids[value] { return existing }
        let id = UUID().uuidString
        ids[value] = id
        return id
    }
}

// MARK: - 1.8.4 Switches

/// A bare system switch tinted `accent`; the label is spoken but not drawn.
struct StudioSwitch: View {
    let title: String
    @Binding var isOn: Bool
    let identifier: String
    let reason: String?

    init(_ title: String, isOn: Binding<Bool>, identifier: String, reason: String? = nil) {
        self.title = title
        self._isOn = isOn
        self.identifier = identifier
        self.reason = reason
    }

    var body: some View {
        Toggle(title, isOn: $isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(StudioColor.accent)
            .accessibilityIdentifier(identifier)
            .studioDisabledReason(reason)
    }
}

/// Label, optional reset arrow, then the switch. The whole row toggles on tap, as in Settings.
struct StudioSwitchRow: View {
    let title: String
    @Binding var isOn: Bool
    let identifier: String
    let modified: Bool
    let onReset: (() -> Void)?
    let reason: String?
    let helpText: String?
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, isOn: Binding<Bool>, identifier: String, modified: Bool = false,
         onReset: (() -> Void)? = nil, reason: String? = nil, help: String? = nil) {
        self.title = title
        self._isOn = isOn
        self.identifier = identifier
        self.modified = modified
        self.onReset = onReset
        self.reason = reason
        self.helpText = help
    }

    private var enabled: Bool { isEnabled && reason == nil }

    var body: some View {
        HStack(spacing: StudioSpace.rowGap) {
            // Tapping the label side toggles too, as in Settings. The switch handles its own taps.
            HStack(spacing: StudioSpace.rowGap) {
                Text(title)
                    .studioFont(.rowLabel)
                    .foregroundStyle(enabled ? StudioColor.textPrimary : StudioColor.textDisabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .studioModified(modified, spoken: false)
                    .accessibilityHidden(true)
                if modified, let onReset {
                    StudioResetButton(.value(title: title), identifier: identifier + ".reset", action: onReset)
                }
                Spacer(minLength: StudioSpace.x8)
            }
            .frame(minHeight: StudioSize.settingRow)
            .contentShape(Rectangle())
            .onTapGesture { if enabled { isOn.toggle() } }
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(StudioColor.accent)
                .accessibilityIdentifier(identifier)
                .modifier(StudioModifiedSwitchValue(modified: modified, isOn: isOn))
                .studioDisabledReason(reason)
        }
        .frame(minHeight: StudioSize.settingRow)
        .help(reason ?? helpText ?? title)
    }
}

private struct StudioModifiedSwitchValue: ViewModifier {
    let modified: Bool
    let isOn: Bool
    func body(content: Content) -> some View {
        if modified {
            content.accessibilityValue((isOn ? "On" : "Off") + ", changed from preset")
        } else {
            content
        }
    }
}

// MARK: - 1.8.5 Segmented and pill toggle

/// The segmented control to use everywhere instead of `Picker` with
/// `.pickerStyle(.segmented)`: the system one stays at about 13 pt at large
/// text, while this one grows with Dynamic Type (height capped at 2×, labels
/// wrap to two lines in the `light` style) and keeps the calm light pill.
struct StudioSegmented<Value: Hashable>: View {
    /// Both styles select with the light pill (`segmentSelected`, dark semibold text) on a
    /// `raised` track. light: full width, labels may wrap to two lines; pill: hugs its
    /// labels (Global / Objects).
    enum Style { case light, pill }

    let title: String
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    let style: Style
    let height: CGFloat
    let identifierPrefix: String
    let isEnabledFor: (Value) -> Bool
    let reasonFor: (Value) -> String?
    /// 1 at the default text size; grows with Dynamic Type.
    @ScaledMetric(relativeTo: .subheadline) private var textScale: CGFloat = 1

    init(_ title: String, selection: Binding<Value>, options: [(value: Value, label: String)],
         style: Style = .light, height: CGFloat? = nil, identifierPrefix: String,
         isEnabled: @escaping (Value) -> Bool = { _ in true }, reason: @escaping (Value) -> String? = { _ in nil }) {
        self.title = title
        self._selection = selection
        self.options = options
        self.style = style
        self.height = height ?? (style == .pill ? StudioSize.pillSegment : 40)
        self.identifierPrefix = identifierPrefix
        self.isEnabledFor = isEnabled
        self.reasonFor = reason
    }

    /// The identifier part for an option value (`String(describing:)`, e.g. "standard" or "Global").
    static func identifierPart(_ value: Value) -> String { String(describing: value) }

    private var trackPadding: CGFloat { style == .pill ? 2 : 3 }
    private var trackRadius: CGFloat { style == .pill ? StudioRadius.pill : StudioRadius.tile }
    private var segmentRadius: CGFloat { style == .pill ? StudioRadius.pill - 2 : StudioRadius.control }
    /// The drawn segment height: the mockup height at default text, up to 2× at large text.
    private var drawnHeight: CGFloat { height * min(max(textScale, 1), 2) }
    private var hitHeight: CGFloat { max(drawnHeight + trackPadding * 2, StudioSize.minimumTarget) }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                segment(option.value, label: option.label)
            }
        }
        .padding(.horizontal, trackPadding)
        .background {
            // The track hugs the drawn segments (inside the 44 pt hit area) and
            // grows with them when a label wraps.
            RoundedRectangle(cornerRadius: trackRadius, style: .continuous)
                .fill(StudioColor.raised)
                .padding(.vertical, max(0, (hitHeight - drawnHeight - trackPadding * 2) / 2))
        }
        .fixedSize(horizontal: style == .pill, vertical: false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func segment(_ value: Value, label: String) -> some View {
        let selected = value == selection
        let reason = isEnabledFor(value) ? nil : (reasonFor(value) ?? "Not available")
        // Calm redesign: selections are light pills; orange is kept for primary actions.
        let fill: Color = selected ? StudioColor.segmentSelected : .clear
        // A disabled selected segment still identifies the current value.
        // Keep its dark label readable against the light selected pill.
        let text: Color = selected ? StudioColor.segmentSelectedText
            : reason != nil ? StudioColor.textDisabled : StudioColor.textSecondary
        return Button {
            selection = value
        } label: {
            Text(label)
                .studioFont(.footnote, weight: selected ? .semibold : .regular)
                .foregroundStyle(text)
                .lineLimit(style == .light ? 2 : 1)
                .multilineTextAlignment(.center)
                .padding(.horizontal, style == .pill ? StudioSpace.x16 : StudioSpace.x8)
                .padding(.vertical, StudioSpace.x2)
                .frame(maxWidth: style == .light ? .infinity : nil, minHeight: drawnHeight)
                .background(fill, in: RoundedRectangle(cornerRadius: segmentRadius, style: .continuous))
                .frame(minWidth: StudioSize.minimumTarget, minHeight: hitHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: .clear), radius: segmentRadius))
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifierPrefix + "." + Self.identifierPart(value))
        .studioDisabledReason(reason)
    }
}

/// The Global / Objects pill. Create with `style: .pill`.
typealias StudioPillToggle<Value: Hashable> = StudioSegmented<Value>

// MARK: - 1.8.6 Underline tabs

struct StudioUnderlineTabs<Value: Hashable>: View {
    struct Tab {
        let value: Value
        let title: String
        var modified = false
        var badge: Int = 0
        var reservesBadgeSpace = false
        let identifier: String
    }

    let title: String
    @Binding var selection: Value
    let tabs: [Tab]
    let height: CGFloat
    let padding: CGFloat
    /// What a badge counts, for VoiceOver ("1 printer alert").
    let badgeNoun: String
    let overlayModified: Bool

    init(_ title: String, selection: Binding<Value>, tabs: [Tab], height: CGFloat = StudioSize.underlineTabSidebar,
         padding: CGFloat? = nil, badgeNoun: String = "printer alert", overlayModified: Bool = false) {
        self.title = title
        self._selection = selection
        self.tabs = tabs
        self.height = height
        // 8 pt in the sidebar (46 tall), so its five Process pages fit; 16 pt on Device (44 tall).
        self.padding = padding ?? (height >= StudioSize.underlineTabSidebar ? StudioSpace.x8 : StudioSpace.x16)
        self.badgeNoun = badgeNoun
        self.overlayModified = overlayModified
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row
            ScrollView(.horizontal, showsIndicators: false) { row }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            guard let index = tabs.firstIndex(where: { $0.value == selection }) else { return .ignored }
            let next = press.key == .leftArrow ? index - 1 : index + 1
            guard tabs.indices.contains(next) else { return .handled }
            selection = tabs[next].value
            return .handled
        }
    }

    private var row: some View {
        HStack(spacing: StudioSpace.toolGap) {
            ForEach(Array(tabs.enumerated()), id: \.offset) { _, tab in tabButton(tab) }
        }
        .padding(.horizontal, StudioSpace.x8)
    }

    private func tabButton(_ tab: Tab) -> some View {
        let selected = tab.value == selection
        // Calm: neutral labels; a changed page shows the orange dot, never orange text.
        let color: Color = selected ? StudioColor.textPrimary : StudioColor.textSecondary
        let value = [tab.modified ? "changed from preset" : nil,
                     tab.badge > 0 ? "\(tab.badge) \(badgeNoun)\(tab.badge == 1 ? "" : "s")" : nil]
            .compactMap { $0 }.joined(separator: ", ")
        return Button {
            selection = tab.value
        } label: {
            HStack(spacing: StudioSpace.x8) {
                if tab.modified && !overlayModified { StudioModifiedDot() }
                // Always sized for the semibold label, so selecting a tab never
                // changes its width or moves its neighbours.
                Text(tab.title)
                    .studioFont(.body, weight: .semibold)
                    .lineLimit(1)
                    .fixedSize()
                    .hidden()
                    .overlay {
                        Text(tab.title)
                            .studioFont(.body, weight: selected ? .semibold : .regular)
                            .foregroundStyle(color)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .overlay(alignment: .topTrailing) {
                        if tab.modified && overlayModified { StudioModifiedDot().offset(x: 3, y: -3) }
                    }
                if tab.reservesBadgeSpace || tab.badge > 0 {
                    // A dedicated lane keeps the count off the label. Reserve
                    // its width when seen alerts clear, so neighbouring tabs stay still.
                    Text("99+")
                        .studioFont(.badge)
                        .padding(.horizontal, StudioSpace.x8)
                        .padding(.vertical, 1)
                        .hidden()
                        .overlay {
                            if tab.badge > 0 {
                                Text(tab.badge > 99 ? "99+" : "\(tab.badge)")
                                    .studioFont(.badge)
                                    .foregroundStyle(StudioColor.window)
                                    .padding(.horizontal, StudioSpace.x8)
                                    .padding(.vertical, 1)
                                    .background(StudioColor.warning, in: Capsule())
                                    .fixedSize()
                            }
                        }
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, padding)
            .frame(minWidth: StudioSize.minimumTarget, minHeight: max(height, StudioSize.minimumTarget))
            .overlay(alignment: .bottom) {
                // A neutral 2 pt underline under the selected page (not green).
                Rectangle().fill(selected ? StudioColor.textPrimary : .clear).frame(height: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.raised), radius: StudioRadius.control))
        .accessibilityLabel(tab.title)
        .accessibilityValue(value)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(tab.identifier)
    }
}

// MARK: - 1.8.7 Tool, tool menu and icon buttons

struct StudioToolButton: View {
    /// labeled: 66 × 58, icon 22 + `toolLabel`; icon: 44 × 44; plateEdge: 48 × 48 bordered,
    /// or 66 × 58 with a short `caption` under the icon.
    enum Size { case labeled, icon, plateEdge }

    let title: String
    let symbol: String
    let size: Size
    let shortcut: String?
    let active: Bool
    let reason: String?
    let identifier: String
    /// A short visible label for a plate-edge button ("Delete" for "Delete plate").
    let caption: String?
    let action: () -> Void

    init(_ title: String, symbol: String, size: Size = .labeled, shortcut: String? = nil,
         active: Bool = false, reason: String? = nil, identifier: String, caption: String? = nil,
         action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.size = size
        self.shortcut = shortcut
        self.active = active
        self.reason = reason
        self.identifier = identifier
        self.caption = caption
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            StudioToolFace(title: title, symbol: symbol, size: size, active: active, disabled: reason != nil, caption: caption)
        }
        .buttonStyle(StudioToolFace.style(size: size, active: active))
        .studioToolAccessibility(title: title, symbol: symbol, shortcut: shortcut, active: active, identifier: identifier)
        .studioDisabledReason(reason)
    }
}

/// The tool look that opens a `Menu` (Add).
struct StudioToolMenu<Items: View>: View {
    let title: String
    let symbol: String
    let size: StudioToolButton.Size
    let shortcut: String?
    let active: Bool
    let reason: String?
    let identifier: String
    let items: Items

    init(_ title: String, symbol: String, size: StudioToolButton.Size = .labeled, shortcut: String? = nil,
         active: Bool = false, reason: String? = nil, identifier: String, @ViewBuilder items: () -> Items) {
        self.title = title
        self.symbol = symbol
        self.size = size
        self.shortcut = shortcut
        self.active = active
        self.reason = reason
        self.identifier = identifier
        self.items = items()
    }

    var body: some View {
        Menu {
            items
        } label: {
            StudioToolFace(title: title, symbol: symbol, size: size, active: active, disabled: reason != nil)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        // Items stay in the order written, whichever way the menu opens.
        .menuOrder(.fixed)
        .buttonStyle(StudioToolFace.style(size: size, active: active))
        .studioToolAccessibility(title: title, symbol: symbol, shortcut: shortcut, active: active, identifier: identifier)
        .studioDisabledReason(reason)
    }
}

private struct StudioToolFace: View {
    let title: String
    let symbol: String
    let size: StudioToolButton.Size
    let active: Bool
    let disabled: Bool
    var caption: String? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.isEnabled) private var isEnabled
    /// One symbol box for every labelled tool, so the labels sit on one line
    /// whatever each glyph's own height (scaled like the symbol, capped at 2×).
    @ScaledMetric(relativeTo: .caption2) private var symbolBox: CGFloat = 24

    static func style(size: StudioToolButton.Size, active: Bool) -> StudioPressStyle {
        switch size {
        case .plateEdge:
            // Calm: a quiet tile with a 0.5 pt edge; the active one is the neutral selected fill.
            return StudioPressStyle(fill: active ? .selected : .surface, radius: StudioRadius.tile,
                                    border: StudioColor.chromeHairline, borderWidth: 0.5)
        case .labeled, .icon:
            // The active canvas tool is drawn as a light pill by the face itself.
            return StudioPressStyle(fill: .clear, radius: StudioRadius.control)
        }
    }

    var body: some View {
        // The active tool (and active plate-edge button) is the light pill with dark text.
        let pill = active && size != .plateEdge
        let color: Color = (disabled || !isEnabled) ? StudioColor.textDisabled
            : (active ? StudioColor.segmentSelectedText : StudioColor.textPrimary)
        face(color: color)
            .background {
                if pill {
                    RoundedRectangle(cornerRadius: StudioRadius.control, style: .continuous).fill(StudioColor.segmentSelected)
                }
            }
            .animation(.easeOut(duration: 0.2), value: active)
    }

    @ViewBuilder private func face(color: Color) -> some View {
        // At accessibility text sizes the labelled tool becomes icon-only; the large content viewer shows the name.
        let effective: StudioToolButton.Size = (size == .labeled && dynamicTypeSize.isAccessibilitySize) ? .icon : size
        switch effective {
        case .labeled:
            // Canvas tools are as wide as their label (at least 52 pt), so all 13 fit beside the sidebar.
            labeled(title, color: color, minWidth: StudioSize.toolMinimumWidth)
        case .plateEdge where caption != nil && !dynamicTypeSize.isAccessibilitySize:
            labeled(caption ?? title, color: color, minWidth: StudioSize.toolLabeled.width)
                .frame(maxWidth: .infinity)
        case .icon:
            // At accessibility sizes the glyph outgrows its 44 pt box: keep air between neighbours.
            StudioSymbol(symbol, size: 20, relativeTo: .body, color: color)
                .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? StudioSpace.x4 : 0)
                .frame(minWidth: StudioSize.iconButton, minHeight: StudioSize.iconButton)
                .contentShape(Rectangle())
        case .plateEdge:
            StudioSymbol(symbol, size: 20, relativeTo: .body, color: color)
                .frame(minWidth: StudioSize.plateEdge, minHeight: StudioSize.plateEdge)
                .contentShape(Rectangle())
        }
    }

    private func labeled(_ text: String, color: Color, minWidth: CGFloat) -> some View {
        VStack(spacing: StudioSpace.x4) {
            StudioSymbol(symbol, size: 22, relativeTo: .caption2, color: color)
                .frame(height: min(symbolBox, 48))
            Text(text)
                .studioFont(.toolLabel)
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, StudioSpace.x4)
        .frame(minWidth: minWidth, minHeight: StudioSize.toolLabeled.height)
        .contentShape(Rectangle())
    }
}

private extension View {
    func studioToolAccessibility(title: String, symbol: String, shortcut: String?, active: Bool, identifier: String) -> some View {
        self
            .studioIconButton(title, symbol: symbol, shortcut: shortcut)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier(identifier)
    }
}

private struct StudioPressedTintKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

private extension EnvironmentValues {
    var studioPressedTint: Color? {
        get { self[StudioPressedTintKey.self] }
        set { self[StudioPressedTintKey.self] = newValue }
    }
}

/// Optional press feedback for an icon, without adding a competing gesture.
private struct StudioPressTintIcon: View {
    let symbol: String
    let tint: Color
    @Environment(\.studioPressedTint) private var pressedTint
    var body: some View {
        StudioSymbol(symbol, size: 20, relativeTo: .body, color: pressedTint ?? tint)
    }
}

/// A 44 × 44 glyph-only button for bars and headers.
struct StudioIconButton: View {
    let title: String
    let symbol: String
    let tint: Color
    let pressedTint: Color?
    let shortcut: String?
    let reason: String?
    let identifier: String
    let action: () -> Void

    init(_ title: String, symbol: String, tint: Color = StudioColor.textPrimary, pressedTint: Color? = nil, shortcut: String? = nil,
         reason: String? = nil, identifier: String, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.pressedTint = pressedTint
        self.shortcut = shortcut
        self.reason = reason
        self.identifier = identifier
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            StudioPressTintIcon(symbol: symbol, tint: reason == nil ? tint : StudioColor.textDisabled)
                .frame(minWidth: StudioSize.iconButton, minHeight: StudioSize.iconButton)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.control, pressedTint: reason == nil ? pressedTint : nil))
        .studioIconButton(title, symbol: symbol, shortcut: shortcut)
        .accessibilityIdentifier(identifier)
        .studioDisabledReason(reason)
    }
}

// MARK: - 1.8.8 Card

/// Device cards and the sidebar nozzle panel.
struct StudioCard<Header: View, Content: View>: View {
    let padding: CGFloat
    let radius: CGFloat
    let fill: Color
    let bordered: Bool
    let header: Header
    let content: Content

    init(padding: CGFloat = StudioSpace.cardPaddingDevice, radius: CGFloat = StudioRadius.panel,
         fill: Color = StudioColor.surface, bordered: Bool = true,
         @ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.radius = radius
        self.fill = fill
        self.bordered = bordered
        self.header = header()
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            if Header.self != EmptyView.self {
                if Header.self is StudioAccessibilityHeader.Type {
                    header
                } else {
                    header.accessibilityAddTraits(.isHeader)
                }
            }
            content
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fill, in: shape)
        .overlay { if bordered { shape.strokeBorder(StudioColor.panelBorder, lineWidth: 0.5) } }
        .accessibilityElement(children: .contain)
    }
}

extension StudioCard where Header == EmptyView {
    init(padding: CGFloat = StudioSpace.cardPaddingDevice, radius: CGFloat = StudioRadius.panel,
         fill: Color = StudioColor.surface, bordered: Bool = true, @ViewBuilder content: () -> Content) {
        self.init(padding: padding, radius: radius, fill: fill, bordered: bordered, header: { EmptyView() }, content: content)
    }
}

// MARK: - 1.8.9 Split button

struct StudioSplitButton<Items: View>: View {
    enum Prominence { case primary, neutral }
    enum State {
        case ready
        case disabled(reason: String)
        case progress(fraction: Double?, label: String, cancel: () -> Void)
    }

    let title: String
    let symbol: String?
    let prominence: Prominence
    let state: State
    let identifier: String
    let shortcut: KeyboardShortcut?
    let drawsBackground: Bool
    let showsOptions: Bool
    /// Only the symbol on screen (the title stays its name for VoiceOver and the pointer).
    let iconOnly: Bool
    let action: () -> Void
    let menu: Items

    init(_ title: String, symbol: String? = nil, prominence: Prominence, state: State = .ready,
         identifier: String, shortcut: KeyboardShortcut? = nil, drawsBackground: Bool = true,
         showsOptions: Bool = true, iconOnly: Bool = false, action: @escaping () -> Void, @ViewBuilder menu: () -> Items) {
        self.iconOnly = iconOnly && symbol != nil
        self.title = title
        self.symbol = symbol
        self.prominence = prominence
        self.state = state
        self.identifier = identifier
        self.shortcut = shortcut
        self.drawsBackground = drawsBackground
        self.showsOptions = showsOptions
        self.action = action
        self.menu = menu()
    }

    private var disabledReason: String? {
        if case .disabled(let reason) = state { return reason }
        return nil
    }

    private var isPrimary: Bool { prominence == .primary && disabledReason == nil }
    private var fill: StudioButtonFill { isPrimary ? .accent : .neutral }
    private var textColor: Color {
        disabledReason != nil ? StudioColor.textDisabled : (isPrimary ? StudioColor.onAccent : StudioColor.textPrimary)
    }

    var body: some View {
        switch state {
        case .progress(let fraction, let label, let cancel):
            StudioSplitProgress(fraction: fraction, label: label, identifier: identifier, cancel: cancel)
        case .ready, .disabled:
            HStack(spacing: 0) {
                Button(action: action) {
                    HStack(spacing: StudioSpace.x8) {
                        if let symbol { StudioSymbol(symbol, size: 16, relativeTo: .subheadline, color: textColor) }
                        if !iconOnly { Text(title).studioFont(.bodyStrong).foregroundStyle(textColor).lineLimit(1).fixedSize() }
                    }
                    .padding(.horizontal, iconOnly ? StudioSpace.x16 : StudioSpace.x20)
                    // Keep breathing room around text as Dynamic Type grows.
                    .padding(.vertical, StudioSpace.x4)
                    .frame(minHeight: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: fill.pressed), capsule: true))
                .modifier(StudioOptionalShortcut(shortcut: shortcut))
                .accessibilityLabel(title)
                .accessibilityIdentifier(identifier)
                .help(disabledReason ?? title)
                .studioDisabledReason(disabledReason)
                if showsOptions {
                    Rectangle()
                        .fill(isPrimary ? StudioColor.accentFillPressed : StudioColor.surface)
                        .frame(width: 1, height: StudioSize.splitButton)
                        .accessibilityHidden(true)
                    Menu {
                        menu
                    } label: {
                        // A separate 44-point target, clear of the primary action.
                        StudioSymbol("chevron.down", size: 14, relativeTo: .subheadline, weight: .bold, color: textColor)
                            .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: fill.pressed), capsule: true))
                    .accessibilityLabel(title + " options")
                    .accessibilityIdentifier(identifier + ".options")
                    .help(disabledReason ?? (title + " options"))
                    .studioDisabledReason(disabledReason)
                }
            }
            .background {
                // Preserve the 40-point fill in a 44-point target at standard
                // sizes, and let it grow with the scaled label at larger sizes.
                if drawsBackground { Capsule(style: .continuous).fill(fill.normal).padding(.vertical, 2) }
            }
        }
    }
}

private struct StudioOptionalShortcut: ViewModifier {
    let shortcut: KeyboardShortcut?
    func body(content: Content) -> some View {
        if let shortcut { content.keyboardShortcut(shortcut) } else { content }
    }
}

/// "Slicing 45 %" capsule with a thin `accent` bar along the bottom edge and a stop button.
private struct StudioSplitProgress: View {
    let fraction: Double?
    let label: String
    let identifier: String
    let cancel: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = 0

    private var percent: Int? { fraction.map { Int((min(max($0, 0), 1) * 100).rounded()) } }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: StudioSpace.x8) {
                Text(percent.map { "\(label) \($0) %" } ?? label)
                    .studioFont(.bodyStrong, monospacedDigits: true)
                    .foregroundStyle(StudioColor.textPrimary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.leading, StudioSpace.x20)
            .padding(.trailing, StudioSpace.x8)
            .frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(percent.map { "\($0) percent" } ?? "In progress")
            .accessibilityIdentifier(identifier + ".progress")
            Button(action: cancel) {
                StudioSymbol("stop.circle.fill", size: 20, relativeTo: .subheadline, color: StudioColor.textPrimary)
                    .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.raised), capsule: true))
            .studioIconButton("Cancel " + label.lowercased(), symbol: "stop.circle.fill")
            .accessibilityIdentifier(identifier + ".cancel")
        }
        .background {
            Capsule(style: .continuous).fill(StudioColor.hairline)
                .overlay(alignment: .bottomLeading) { bar }
                .clipShape(Capsule(style: .continuous))
                .frame(height: StudioSize.splitButton)
        }
        .onAppear {
            guard fraction == nil, !reduceMotion else { return }
            withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { phase = 1 }
        }
    }

    private var bar: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            if let fraction {
                Rectangle().fill(StudioColor.accent).frame(width: width * min(max(fraction, 0), 1), height: 3)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            } else {
                // Indeterminate: a sweeping segment; static with Reduce Motion.
                Rectangle().fill(StudioColor.accent).frame(width: width * 0.3, height: 3)
                    .offset(x: reduceMotion ? width * 0.35 : (width * 1.3) * phase - width * 0.3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - 1.8.10 Workspace tab bar

struct StudioStatusDot: View {
    enum State {
        case online, offline, attention, disconnected
        var spokenValue: String {
            switch self {
            case .online: return "printer online"
            case .offline, .disconnected: return "printer offline"
            case .attention: return "printer needs attention"
            }
        }
    }

    let state: State
    init(_ state: State) { self.state = state }

    var body: some View {
        ZStack {
            switch state {
            case .online:
                Circle().fill(StudioColor.success)
            case .offline:
                Circle().strokeBorder(StudioColor.textMuted, lineWidth: 1.5)
            case .disconnected:
                Circle().fill(StudioColor.danger)
            case .attention:
                Circle().fill(StudioColor.modified)
                Capsule().fill(StudioColor.window).frame(width: 1.5, height: 4)
            }
        }
        .frame(width: 8, height: 8)
        // A dark edge keeps filled dots visible on the green selected tab.
        .background { if state != .offline { Circle().fill(StudioColor.window).padding(-1) } }
        .accessibilityHidden(true)
    }
}

struct StudioWorkspaceTabBar: View {
    struct Tab {
        let workspace: StudioWorkspace
        let symbol: String
        var status: StudioStatusDot.State? = nil
    }

    let selection: StudioWorkspace
    let tabs: [Tab]
    let select: (StudioWorkspace) -> Void
    let reason: String?
    /// Identifiers are `<prefix>.prepare` etc.; the app keeps `workspace`.
    let identifierPrefix: String
    let observationOwner: AnyObject?

    init(selection: StudioWorkspace, tabs: [Tab], select: @escaping (StudioWorkspace) -> Void, reason: String? = nil,
         identifierPrefix: String = "workspace", observationOwner: AnyObject? = nil) {
        self.selection = selection
        self.tabs = tabs
        self.select = select
        self.reason = reason
        self.identifierPrefix = identifierPrefix
        self.observationOwner = observationOwner
    }

    var body: some View {
        HStack(spacing: StudioSpace.x2) {
            ForEach(tabs, id: \.workspace) { tab in
                let selected = tab.workspace == selection
                let blocked = !selected ? reason : nil
                let spoken = tab.status?.spokenValue ?? ""
                #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                let _ = { if tab.workspace == .device, let owner = observationOwner {
                    StudioSettingsScrollDiagnostics.presentationObserverForTesting?(ObjectIdentifier(owner), "workspace.device", spoken)
                } }()
                #endif
                let color: Color = blocked != nil ? StudioColor.textDisabled
                    : (selected ? StudioColor.segmentSelectedText : StudioColor.textSecondary)
                Button { select(tab.workspace) } label: {
                    HStack(spacing: StudioSpace.x8) {
                        StudioSymbol(tab.symbol, size: 18, relativeTo: .callout, color: color)
                        // Sized for semibold so selection never shifts the switcher.
                        Text(tab.workspace.rawValue)
                            .studioFont(.tab, weight: .semibold)
                            .lineLimit(1)
                            .fixedSize()
                            .hidden()
                            .overlay {
                                Text(tab.workspace.rawValue)
                                    .studioFont(.tab, weight: selected ? .semibold : .regular)
                                    .foregroundStyle(color)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        if let status = tab.status { StudioStatusDot(status) }
                    }
                    .padding(.horizontal, StudioSpace.x20)
                    .frame(minHeight: 36)
                    .background(selected ? StudioColor.segmentSelected : Color.clear, in: Capsule())
                    .frame(minHeight: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: .clear), radius: 18))
                .accessibilityLabel(tab.workspace.rawValue)
                .accessibilityValue(spoken)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(identifierPrefix + "." + tab.workspace.rawValue.lowercased())
                .studioDisabledReason(blocked)
            }
        }
        .padding(.horizontal, StudioSpace.x4)
        .background(StudioColor.raised, in: Capsule())
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace")
    }
}

// MARK: - 1.8.11 Tile

struct StudioTile<Content: View>: View {
    let selected: Bool
    let height: CGFloat
    let identifier: String
    let reason: String?
    let action: (() -> Void)?
    let content: Content

    init(selected: Bool = false, height: CGFloat, identifier: String, reason: String? = nil,
         action: (() -> Void)?, @ViewBuilder content: () -> Content) {
        self.selected = selected
        self.height = height
        self.identifier = identifier
        self.reason = reason
        self.action = action
        self.content = content()
    }

    /// 1.5 pt for temperature tiles (88), 2 pt for the taller slot tiles (112).
    private var selectedWidth: CGFloat { height >= 100 ? 2 : 1.5 }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous)
        if let action {
            Button(action: action) { face }
                .buttonStyle(StudioPressStyle(fill: .raised, radius: StudioRadius.tile,
                                              border: selected ? StudioColor.textPrimary : .clear,
                                              borderWidth: selected ? selectedWidth : 1))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(identifier)
                .studioDisabledReason(reason)
        } else {
            face
                .background(StudioColor.raised, in: shape)
                .overlay(shape.strokeBorder(selected ? StudioColor.textPrimary : .clear, lineWidth: selected ? selectedWidth : 1))
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(identifier)
        }
    }

    private var face: some View {
        content
            .foregroundStyle(reason == nil ? StudioColor.textPrimary : StudioColor.textDisabled)
            .padding(.horizontal, StudioSpace.x12)
            .frame(maxWidth: .infinity, minHeight: height)
            .contentShape(Rectangle())
    }
}

// MARK: - 1.8.12 Filament chip

/// The one filament swatch for the whole app (fix 12): a rounded square (radius 7)
/// with a 0.5 pt inner edge, in three sizes: `StudioSize.swatchSmall` 16 (in-line
/// marks, no number), `swatchMedium` 20 and `swatchLarge` 26 (sidebar rows, the
/// default). Larger sizes still work for tiles. AMS spools stay round (`SpoolDisc`).
struct StudioFilamentChip: View {
    let number: Int
    let color: StudioMaterialColors.Value
    let size: CGFloat
    let materialName: String?
    let showsNumber: Bool
    @ScaledMetric(relativeTo: .caption) private var scale: CGFloat = 1

    init(number: Int, color: StudioMaterialColors.Value, size: CGFloat = StudioSize.swatchLarge,
         materialName: String? = nil, showsNumber: Bool = true) {
        self.number = number
        self.color = color
        self.size = size
        self.materialName = materialName
        self.showsNumber = showsNumber
    }

    /// A chip gets the `chipDarkBorder` edge when its contrast against `surface` is under 3 : 1.
    static func needsBorder(_ color: StudioMaterialColors.Value,
                            against background: UIColor = StudioColor.resolved(.surface, increasedContrast: false)) -> Bool {
        let rgba = color.rgba
        let chip = UIColor(red: CGFloat(rgba.x), green: CGFloat(rgba.y), blue: CGFloat(rgba.z), alpha: CGFloat(rgba.w))
        return StudioContrast.ratio(chip, on: background) < 3
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let side = size * min(scale, 1.5)
        let shape = RoundedRectangle(cornerRadius: StudioRadius.swatch * min(1, side / StudioSize.swatchLarge), style: .continuous)
        // Below 18 pt a digit can't be read: the swatch is colour only and VoiceOver still names it.
        let number = showsNumber && side >= 18 ? "\(self.number)" : ""
        // Judge contrast against the surface actually shown (white cards in light mode).
        let surface = StudioColor.resolved(.surface, increasedContrast: contrast == .increased, light: colorScheme == .light)
        Text(number)
            .font(.system(size: side * 0.45, weight: .semibold).monospacedDigit())
            .foregroundStyle(color.usesDarkForeground ? Color.black : Color.white)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .frame(width: side, height: side)
            .background(color.color, in: shape)
            .overlay {
                // Always a quiet inner edge; low-contrast colours get the stronger dark edge.
                if Self.needsBorder(color, against: surface) {
                    shape.strokeBorder(StudioColor.chipDarkBorder, lineWidth: 1)
                } else {
                    shape.strokeBorder(color.usesDarkForeground ? Color.black.opacity(0.18) : StudioColor.swatchEdge, lineWidth: 0.5)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Filament \(self.number)")
            .accessibilityValue(materialName ?? "")
    }
}

// MARK: - 1.8.13 Reset button and modified mark

/// Back to the preset value. Calm style: a quiet neutral arrow (`textTertiary`);
/// the orange dot on the label is the "changed" signal. Prefer offering Reset
/// in the row's context menu too.
struct StudioResetButton: View {
    enum Scope {
        case value(title: String)
        case preset

        var label: String {
            switch self {
            case .value(let title): return "Back to the preset value, " + title
            case .preset: return "Discard changes to the preset"
            }
        }
    }

    let scope: Scope
    let enabled: Bool
    let identifier: String
    let action: () -> Void

    init(_ scope: Scope, enabled: Bool = true, identifier: String, action: @escaping () -> Void) {
        self.scope = scope
        self.enabled = enabled
        self.identifier = identifier
        self.action = action
    }

    private var glyph: CGFloat {
        if case .preset = scope { return 16 }
        return 14
    }

    var body: some View {
        Button(action: action) {
            StudioSymbol("arrow.counterclockwise", size: glyph, relativeTo: .subheadline, weight: .medium,
                         color: enabled ? StudioColor.textTertiary : StudioColor.textDisabled)
                .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), radius: StudioRadius.control))
        // Drawn in 36 × 40; the hit area stays 44 × 44.
        .padding(.horizontal, -4)
        .padding(.vertical, -2)
        .studioIconButton(scope.label, symbol: "arrow.counterclockwise")
        .accessibilityIdentifier(identifier)
        .studioDisabledReason(enabled ? nil : "Nothing changed from the preset")
    }
}

/// The 6 pt "changed from preset" dot (#FF9F0A). Decorative: say the state in words too.
struct StudioModifiedDot: View {
    var size: CGFloat = 6

    var body: some View {
        Circle()
            .fill(StudioColor.modified)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// "Edited": the preset changed but isn't saved (replaces the "* " prefix).
struct StudioEditedChip: View {
    var title = "Edited"

    var body: some View {
        HStack(spacing: StudioSpace.x4) {
            StudioModifiedDot()
            Text(title)
                .studioFont(.badge)
                .foregroundStyle(StudioColor.textSecondary)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, StudioSpace.x8)
        .padding(.vertical, 3)
        .background(StudioColor.control, in: Capsule(style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

private struct StudioModifiedModifier: ViewModifier {
    let modified: Bool
    let spoken: Bool
    func body(content: Content) -> some View {
        if modified {
            // The dot hangs in the leading margin, so modified and plain labels stay aligned.
            let marked = content.overlay(alignment: .leading) {
                StudioModifiedDot().offset(x: -12)
            }
            if spoken { marked.accessibilityValue("changed from preset") } else { marked }
        } else {
            content
        }
    }
}

extension View {
    /// Marks a label "changed from preset": a 6 pt orange dot hanging just before the
    /// label (which stays neutral) and, with `spoken`, ", changed from preset" in the
    /// spoken value. Leave about 12 pt of room on the leading side. Pair it with a
    /// `StudioResetButton` or a Reset item in the row's context menu.
    func studioModified(_ modified: Bool, spoken: Bool = true) -> some View {
        modifier(StudioModifiedModifier(modified: modified, spoken: spoken))
    }
}

// MARK: - 1.8.14 Confirm row and inline status

/// The inline "are you sure" row (Device mockup). Identifiers: `identifier`, `.message`, `.cancel`, `.confirm`.
struct StudioConfirmRow: View {
    let message: String
    let cancelTitle: String
    let confirmTitle: String
    let destructive: Bool
    let identifier: String
    let cancel: () -> Void
    let confirm: () -> Void
    @AccessibilityFocusState private var messageFocused: Bool

    init(_ message: String, cancelTitle: String, confirmTitle: String, destructive: Bool,
         identifier: String, cancel: @escaping () -> Void, confirm: @escaping () -> Void) {
        self.message = message
        self.cancelTitle = cancelTitle
        self.confirmTitle = confirmTitle
        self.destructive = destructive
        self.identifier = identifier
        self.cancel = cancel
        self.confirm = confirm
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: StudioSpace.x12) {
                messageText
                Spacer(minLength: 0)
                buttons
            }
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                messageText
                HStack(spacing: StudioSpace.x8) { buttons }
            }
        }
        .padding(StudioSpace.x16)
        .background(destructive ? StudioColor.dangerSurface : StudioColor.raised, in: shape)
        .overlay(shape.strokeBorder(destructive ? StudioColor.dangerBorder : StudioColor.panelBorder, lineWidth: destructive ? 1 : 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier(identifier)
        .studioEscapeDismisses(cancel)
        .onAppear { messageFocused = true }
    }

    private var messageText: some View {
        Text(message)
            .studioFont(.body)
            .foregroundStyle(StudioColor.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityFocused($messageFocused)
            .accessibilityIdentifier(identifier + ".message")
    }

    @ViewBuilder private var buttons: some View {
        Button(action: cancel) { Text(cancelTitle) }
            .buttonStyle(.studioSecondary)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier(identifier + ".cancel")
        Button(action: confirm) { Text(confirmTitle) }
            .buttonStyle(StudioCapsuleButtonStyle(kind: destructive ? .destructive : .primary))
            .modifier(StudioOptionalShortcut(shortcut: destructive ? nil : .defaultAction))
            .accessibilityIdentifier(identifier + ".confirm")
    }
}

/// The toast / result line. Success clears after 4 s unless VoiceOver or Switch Control
/// is running; failure and info get a 44 pt close button (`identifier.dismiss`) when
/// a `dismiss` is given, so a note can stay until it is read.
struct StudioInlineStatus: View {
    enum Tone { case working, success, failure, info }

    let text: String
    let tone: Tone
    let identifier: String
    let dismiss: (() -> Void)?

    init(_ text: String, tone: Tone, identifier: String, dismiss: (() -> Void)?) {
        self.text = text
        self.tone = tone
        self.identifier = identifier
        self.dismiss = dismiss
    }

    /// Whether a success message clears itself (never while VoiceOver or Switch Control runs).
    static func autoClears(_ tone: Tone, voiceOverRunning: Bool, switchControlRunning: Bool) -> Bool {
        tone == .success && !voiceOverRunning && !switchControlRunning
    }

    /// Whether the line shows its close button (when it has a `dismiss`).
    static func showsDismiss(_ tone: Tone) -> Bool { tone == .failure || tone == .info }

    private var fill: Color {
        switch tone {
        case .success: return StudioColor.successSurface
        case .failure: return StudioColor.dangerSurface
        case .working, .info: return StudioColor.raised
        }
    }

    private var foreground: Color {
        switch tone {
        case .success: return StudioColor.successText
        case .failure: return StudioColor.dangerText
        case .working: return StudioColor.textSecondary
        case .info: return StudioColor.textPrimary
        }
    }

    private var spokenPrefix: String {
        switch tone {
        case .failure: return "Error: "
        default: return ""
        }
    }

    var body: some View {
        HStack(spacing: StudioSpace.x8) {
            HStack(spacing: StudioSpace.x8) {
                switch tone {
                case .working: ProgressView().tint(StudioColor.textSecondary)
                case .success: StudioSymbol("checkmark.circle.fill", size: 16, relativeTo: .subheadline, color: foreground)
                case .failure: StudioSymbol("exclamationmark.triangle.fill", size: 16, relativeTo: .subheadline, color: foreground)
                case .info: StudioSymbol("info.circle", size: 16, relativeTo: .subheadline, color: foreground)
                }
                Text(text)
                    .studioFont(.rowLabel)
                    .foregroundStyle(foreground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, StudioSpace.x8)
            .frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenPrefix + text)
            .accessibilityIdentifier(identifier)
            if Self.showsDismiss(tone), let dismiss {
                Button(action: dismiss) {
                    StudioSymbol("xmark", size: 14, relativeTo: .subheadline, weight: .semibold, color: foreground)
                        .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.control))
                .studioIconButton("Dismiss", symbol: "xmark")
                .accessibilityIdentifier(identifier + ".dismiss")
            }
        }
        .padding(.leading, StudioSpace.x16)
        .padding(.trailing, Self.showsDismiss(tone) && dismiss != nil ? StudioSpace.x2 : StudioSpace.x16)
        .background(fill, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .accessibilityElement(children: .contain)
        .task(id: text) {
            guard Self.autoClears(tone, voiceOverRunning: UIAccessibility.isVoiceOverRunning,
                                  switchControlRunning: UIAccessibility.isSwitchControlRunning),
                  let dismiss else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { dismiss() }
        }
    }
}

// MARK: - 1.9 Calm sheets and tool modes

private struct StudioFormSheetModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(StudioColor.surface)
            .environment(\.defaultMinListRowHeight, StudioSize.minimumTarget)
            .font(.subheadline)
            .foregroundStyle(StudioColor.textPrimary)
            .presentationBackground(StudioColor.surface)
    }
}

extension View {
    /// Brings a `Form` or `List` sheet into the design system (fix 8): no stock grouped
    /// grey, a `surface` ground (also the sheet's presentation background), 15 pt body
    /// and 44 pt rows. Put rows on `raised` with `.studioFormRow()` (or use `StudioForm`),
    /// headers with `StudioFormHeader`, and the confirm button with `.studioPrimary`.
    func studioFormSheet() -> some View { modifier(StudioFormSheetModifier()) }

    /// A Form row (or a whole `Section`) on `raised`, with 0.5 pt white-6 % separators.
    func studioFormRow() -> some View {
        listRowBackground(StudioColor.raised).listRowSeparatorTint(StudioColor.divider)
    }
}

/// A `Form` already styled with `.studioFormSheet()` and `.studioFormRow()`.
///
///     StudioForm {
///         Section { … } header: { StudioFormHeader("Size") }
///     }
struct StudioForm<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        Form {
            Group { content }.studioFormRow()
        }
        .studioFormSheet()
    }
}

/// The one capsule for canvas tool modes (fix 14): Paint, Cut, brim ears, the group
/// bar. `studioChrome()`, 52 pt tall with symmetric 4 pt insets, the caller's content
/// (labels via `StudioModeLabel`, values, at most one `.studioPrimary` action), then
/// Done as a neutral `.studioSecondary` capsule — never a white pill beside the green.
/// Identifiers: the capsule `identifier`; Done `doneIdentifier` (default `identifier.done`).
struct StudioModeCapsule<Content: View>: View {
    let identifier: String
    let doneTitle: String
    let doneIdentifier: String?
    let done: (() -> Void)?
    let content: Content

    init(identifier: String, doneTitle: String = "Done", doneIdentifier: String? = nil, done: (() -> Void)? = nil,
         @ViewBuilder content: () -> Content) {
        self.identifier = identifier
        self.doneTitle = doneTitle
        self.doneIdentifier = doneIdentifier
        self.done = done
        self.content = content()
    }

    var body: some View {
        HStack(spacing: StudioSpace.x4) {
            content
            if let done {
                Button(action: done) { Text(doneTitle) }
                    .buttonStyle(.studioSecondary)
                    .accessibilityIdentifier(doneIdentifier ?? identifier + ".done")
            }
        }
        .padding(StudioSpace.x4)
        .frame(minHeight: StudioCanvasInsets.bottomBarHeight)
        .studioChrome()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

/// A text segment inside `StudioModeCapsule`: 15 pt, 12 pt side padding. Pass
/// `value` for a "Height  2.5" pair (the value in tabular `textValue`).
struct StudioModeLabel: View {
    let title: String
    let value: String?

    init(_ title: String, value: String? = nil) {
        self.title = title
        self.value = value
    }

    var body: some View {
        HStack(spacing: StudioSpace.x8) {
            Text(title)
                .studioFont(.body)
                .foregroundStyle(value == nil ? StudioColor.textPrimary : StudioColor.textSecondary)
            if let value {
                Text(value)
                    .studioFont(.value)
                    .foregroundStyle(StudioColor.textValue)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, StudioSpace.x12)
        .frame(minHeight: StudioSize.minimumTarget)
        .accessibilityElement(children: .combine)
    }
}

/// A 0.5 pt vertical divider between groups inside a capsule or bar.
struct StudioBarDivider: View {
    var height: CGFloat = 20

    var body: some View {
        Rectangle()
            .fill(StudioColor.divider)
            .frame(width: 0.5, height: height)
            .accessibilityHidden(true)
    }
}

/// Reads `StudioActivityProgress` in its own small view, so a progress
/// report re-renders only `content`.
struct StudioActivityProgressReader<Content: View>: View {
    @ObservedObject var progress: StudioActivityProgress
    @ViewBuilder let content: (_ fraction: Double, _ line: String?) -> Content

    var body: some View { content(progress.fraction, progress.line) }
}

// MARK: - Type depth

extension View {
    /// Ends this view's static type here.
    ///
    /// SwiftUI spells a screen's whole layout as one generic type, and in an
    /// optimised build the Swift runtime resolves that name recursively with
    /// large stack frames. An iPad's main thread has 1 MB of stack. On
    /// 11 Nov 2026 a 55-level type on the Device screen overflowed it the
    /// moment the screen opened (build 124.9), while the simulator, which has
    /// a larger stack, passed every test. Erasing at the seams of a large
    /// screen keeps every such name short. `scripts/dev/typedepth.py` measures
    /// it, and the simulator build now runs with the iPad's stack size.
    func studioErased() -> AnyView { AnyView(self) }
}


/// Waiting feedback on iPad reserves the same icon space on every phase.
// The iPhone keeps its existing camera and setup indicators.
struct StudioWaitingSymbol: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let symbol: String
    let tint: Color
    var waiting = true

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(tint)
            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            .symbolEffect(.pulse, options: .repeating, isActive: waiting && !reduceMotion)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: symbol)
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)
    }
}

struct StudioPrinterSearchSymbol: View {
    var found: Bool

    var body: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            StudioWaitingSymbol(symbol: found ? "printer" : "magnifyingglass",
                                tint: StudioColor.textSecondary, waiting: !found)
        } else {
            ProgressView()
        }
    }
}

struct StudioCameraWaitingSymbol: View {
    let tint: Color

    var body: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            StudioWaitingSymbol(symbol: "video", tint: tint)
        } else {
            ProgressView().tint(tint)
        }
    }
}
