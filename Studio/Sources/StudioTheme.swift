import SwiftUI
import UIKit

// Legacy token system (fix 16). `StudioTheme` and `StudioPalette` are kept so
// every caller compiles, but each value now points at the calm tokens in
// `StudioDesignSystem.swift`, so both systems render identically. New code
// uses `StudioColor`, `StudioFont`, `StudioSpace` and `StudioRadius` directly;
// `scripts/lint-design.py` reports remaining uses.

/// Legacy layout and type tokens; prefer `StudioSpace`, `StudioRadius` and `StudioFont`.
enum StudioTheme {
    static let inspectorWidth: CGFloat = 344
    static let panelWidth: CGFloat = 400
    /// = `StudioCanvasInsets.edge`.
    static let panelInset: CGFloat = StudioCanvasInsets.edge
    /// = `StudioRadius.control`.
    static let controlRadius: CGFloat = StudioRadius.control
    /// = `StudioRadius.tile`.
    static let surfaceRadius: CGFloat = StudioRadius.tile
    static let minimumTarget: CGFloat = StudioSize.minimumTarget
    static let titleFont = Font.subheadline.weight(.semibold)
    static let bodyFont = Font.subheadline
    static let settingsLabelFont = Font.footnote
    /// Numbers in rows: 15 pt SF Pro with tabular digits (`StudioFont.value`).
    static let numericFontSize: CGFloat = StudioFont.value.size
    static let labelFont = Font.subheadline.weight(.medium)
    static let captionFont = Font.caption
    static let sectionFont = Font.footnote.weight(.semibold)
}

/// Legacy colour names, aliased to the adaptive `StudioColor` palette.
/// Migrate: accent → `StudioColor.accentFill` (primary action only), mutedText →
/// `textSecondary`, warningForeground → `warning`, errorForeground → `dangerText`,
/// card → `surface`, field / raised / secondarySurface → `raised`, chrome → `window`.
enum StudioPalette {
    /// The primary action's green fill (#00AE42); text on it is `StudioColor.onAccent`.
    static let accent = StudioColor.accentFill
    static let accentForegroundUIColor = StudioColor.uiColor(.accentText)
    /// Green text and glyphs. Calm design: only for the primary action and live progress.
    static let accentForeground = StudioColor.accentText
    /// Green control parts without text: switch tracks, slider and progress fills.
    static let accentOnCard = StudioColor.accent
    /// Green text (≥ 4.5 : 1 on cards and canvas).
    static let accentText = StudioColor.accentText
    static let warningForeground = StudioColor.warning
    static let errorForeground = StudioColor.dangerText
    static let canvas = StudioColor.canvas
    /// Was a bluish grey; now the neutral `raised`.
    static let mutedCanvas = StudioColor.raised
    static let separator = StudioColor.divider
    static let secondarySurface = StudioColor.raised
    /// Was the bluish #ADB8C4; now the neutral secondary text (#A1A1A8).
    static let mutedText = StudioColor.textSecondary
    static let border = StudioColor.fieldBorder

    /// The ground behind everything.
    static let window = StudioColor.window
    /// Sheet and bar ground (the one ground colour, #141518).
    static let chrome = StudioColor.topBar
    static let chromeBorder = StudioColor.hairline
    /// Cards inside the sidebar, sheets and floating panels.
    static let card = StudioColor.surface
    static let cardBorder = StudioColor.panelBorder
    /// Value fields and preset pickers inside cards.
    static let field = StudioColor.raised
    static let fieldBorder = StudioColor.fieldBorder
    /// Floating tool pills over the 3D canvas.
    static let floating = StudioColor.chrome
    /// Raised control inside a card (icon buttons, inactive segments).
    static let raised = StudioColor.raised
}

/// Legacy card: compact padding, 0.5 pt edge, `tile` corners. Prefer `StudioCard`.
struct StudioCardModifier: ViewModifier {
    var padding: CGFloat = StudioSpace.x12
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: StudioTheme.surfaceRadius, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioPalette.card, in: shape)
            .overlay(shape.strokeBorder(StudioPalette.cardBorder, lineWidth: 0.5))
    }
}

extension View {
    func studioCard(padding: CGFloat = StudioSpace.x12) -> some View { modifier(StudioCardModifier(padding: padding)) }
}

