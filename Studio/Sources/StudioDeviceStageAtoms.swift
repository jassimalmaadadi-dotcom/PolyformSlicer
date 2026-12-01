import SwiftUI
import UIKit

// The drawn pieces of the Device screen (owner's pick, 10 Nov 2026: layout
// "A1", light look, the print as the hero). Each piece is plain drawing plus
// a little geometry that the unit tests check; none of them talks to a printer.

// MARK: - Spool

enum StudioSpoolGeometry {
    /// Radii as fractions of the glyph's width: the rim, a full winding and the hub.
    static let rim: CGFloat = 42.0 / 92.0
    static let full: CGFloat = 37.0 / 92.0
    static let hub: CGFloat = 13.0 / 92.0

    /// The outer radius of the wound filament. What is left is an area, so the
    /// radius shrinks slowly at first and quickly near the hub, as on a real spool.
    static func windingRadius(remaining: Double) -> CGFloat {
        let left = CGFloat(min(1, max(0, remaining)))
        return (hub * hub + left * (full * full - hub * hub)).squareRoot()
    }
}

/// A spool seen from the side. The wound filament gets thinner as it is used.
struct StudioSpoolGlyph: View {
    /// nil draws an empty slot.
    let color: Color?
    /// 0...1; nil when the printer does not know (drawn as a half-wound spool).
    let remaining: Double?
    /// The rim takes this color for the spool in use (or the one used next).
    var rimColor: Color? = nil
    /// A filament set for a holder the printer cannot see into: the color as
    /// a ring on an empty holder, nothing wound.
    var settingOnly = false
    var size: CGFloat = 92

    var body: some View {
        Canvas { context, canvas in
            let side = min(canvas.width, canvas.height)
            let centre = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
            func circle(_ fraction: CGFloat) -> Path {
                let radius = fraction * side
                return Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: 2 * radius, height: 2 * radius))
            }
            guard let color else {
                context.stroke(circle(StudioSpoolGeometry.rim), with: .color(StudioColor.fieldBorder),
                               style: StrokeStyle(lineWidth: 1.5, dash: [3, 5]))
                var plus = Path()
                let arm = side * 0.09
                plus.move(to: CGPoint(x: centre.x - arm, y: centre.y)); plus.addLine(to: CGPoint(x: centre.x + arm, y: centre.y))
                plus.move(to: CGPoint(x: centre.x, y: centre.y - arm)); plus.addLine(to: CGPoint(x: centre.x, y: centre.y + arm))
                context.stroke(plus, with: .color(StudioColor.textTertiary), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                return
            }
            if settingOnly {
                context.stroke(circle(StudioSpoolGeometry.rim), with: .color(StudioColor.fieldBorder),
                               style: StrokeStyle(lineWidth: 1.5, dash: [3, 5]))
                let ring = StudioSpoolGeometry.windingRadius(remaining: 0.5)
                // An edge under the color, so white reads on a light panel and black on a dark one.
                context.stroke(circle(ring), with: .color(StudioColor.fieldBorder), lineWidth: 6)
                context.stroke(circle(ring), with: .color(color), lineWidth: 4)
                return
            }
            context.fill(circle(StudioSpoolGeometry.rim), with: .color(StudioColor.surface))
            context.stroke(circle(StudioSpoolGeometry.rim), with: .color(rimColor ?? StudioColor.fieldBorder),
                           lineWidth: rimColor == nil ? 1.5 : 2.5)
            let winding = StudioSpoolGeometry.windingRadius(remaining: remaining ?? 0.5)
            context.fill(circle(winding), with: .color(color))
            context.stroke(circle(winding), with: .color(.black.opacity(0.14)), lineWidth: 1)
            // Faint turns of filament, inside the winding only.
            for inset in [3.5, 8.0, 12.5] {
                let radius = winding - CGFloat(inset) / 92
                if radius > StudioSpoolGeometry.hub + 2.0 / 92 {
                    context.stroke(circle(radius), with: .color(.white.opacity(0.16)), lineWidth: 1)
                }
            }
            context.fill(circle(StudioSpoolGeometry.hub), with: .color(StudioColor.surface))
            context.stroke(circle(StudioSpoolGeometry.hub), with: .color(StudioColor.fieldBorder), lineWidth: 1)
            context.fill(circle(4.0 / 92), with: .color(StudioColor.raised))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Print hero

/// The print as one ribbon from start to finish. With `segments` each part is
/// the color of the filament used then; without them it is one plain bar.
struct StudioPrintRibbon: View {
    struct Segment: Equatable { let start: Double; let end: Double; let color: Color }
    /// 0...1
    let progress: Double
    var segments: [Segment] = []
    var tint: Color = StudioColor.accent

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let done = width * CGFloat(min(1, max(0, progress)))
            ZStack(alignment: .leading) {
                bar(width: width).opacity(0.28)
                bar(width: width).mask(alignment: .leading) { Rectangle().frame(width: done) }
                Capsule().fill(StudioColor.textPrimary).frame(width: 2, height: 22).offset(x: max(0, done - 1))
            }
            .frame(height: 22)
        }
        .frame(height: 22)
        .accessibilityElement()
        .accessibilityLabel("Print progress")
        .accessibilityValue("\(Int((progress * 100).rounded())) percent")
        .accessibilityIdentifier("device.print.ribbon")
    }

    private func bar(width: CGFloat) -> some View {
        Capsule().fill(segments.isEmpty ? AnyShapeStyle(tint) : AnyShapeStyle(LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing)))
            .frame(width: width, height: 10)
    }

    /// Hard edges between filaments: two stops at every boundary.
    private var stops: [Gradient.Stop] {
        segments.flatMap { [Gradient.Stop(color: $0.color, location: CGFloat($0.start)), Gradient.Stop(color: $0.color, location: CGFloat($0.end))] }
    }
}

/// The object being printed: its picture in full color up to the height
/// reached, faint above it, with a line and a small nozzle at that height.
/// Without a picture it is a plain block built from fine layers.
struct StudioPrintPortrait: View {
    /// The plate's own picture; nil draws the plain block.
    let image: UIImage?
    /// 0...1 of the print's height.
    let fraction: Double
    var tint: Color = StudioColor.accent

    /// Where the block sits in the view, and the height reached, for a given size.
    static func block(in size: CGSize, fraction: Double) -> (rect: CGRect, cut: CGFloat) {
        let rect = CGRect(x: size.width * 0.17, y: size.height * 0.05, width: size.width * 0.66, height: size.height * 0.84)
        return (rect, rect.maxY - rect.height * CGFloat(min(1, max(0, fraction))))
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let block = Self.block(in: size, fraction: fraction)
            let cut = image == nil ? block.cut : size.height * CGFloat(1 - min(1, max(0, fraction)))
            ZStack(alignment: .topLeading) {
                if let image {
                    picture(image).opacity(0.22).saturation(0)
                    picture(image).mask(alignment: .top) {
                        VStack(spacing: 0) { Color.clear.frame(height: cut); Color.black }
                    }
                } else {
                    Canvas { context, _ in
                        let shape = Path(roundedRect: block.rect, cornerRadius: 16, style: .continuous)
                        context.fill(shape, with: .color(tint.opacity(0.14)))
                        context.drawLayer { layer in
                            layer.clip(to: shape)
                            layer.fill(Path(CGRect(x: block.rect.minX, y: cut, width: block.rect.width, height: block.rect.maxY - cut)), with: .color(tint))
                            // Fine layers, as on a printed wall.
                            var y = cut + 4
                            while y < block.rect.maxY {
                                var line = Path()
                                line.move(to: CGPoint(x: block.rect.minX, y: y)); line.addLine(to: CGPoint(x: block.rect.maxX, y: y))
                                layer.stroke(line, with: .color(.white.opacity(0.22)), lineWidth: 1)
                                y += 4
                            }
                        }
                        context.stroke(shape, with: .color(StudioColor.fieldBorder), lineWidth: 1)
                        // The build plate under it.
                        context.fill(Path(roundedRect: CGRect(x: block.rect.minX - 10, y: block.rect.maxY + 3, width: block.rect.width + 20, height: 4),
                                          cornerRadius: 2), with: .color(StudioColor.textSecondary))
                    }
                }
                if fraction > 0, fraction < 1 {
                    Rectangle().fill(StudioColor.textPrimary).frame(width: size.width, height: 1).offset(y: cut)
                    StudioNozzleMark().fill(StudioColor.warning).frame(width: 12, height: 10)
                        .offset(x: size.width - 14, y: cut - 11)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func picture(_ image: UIImage) -> some View {
        Image(uiImage: image).resizable().interpolation(.high).scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A small nozzle tip pointing down.
struct StudioNozzleMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.66, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.34, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Move

/// One round pad: four arrows and Home in the middle. Each tap is one step.
struct StudioJogPad: View {
    enum Direction: String, CaseIterable { case back, forward, left, right }
    /// nil disables that arrow (with the reason spoken and shown as help).
    let move: (Direction) -> Void
    let home: () -> Void
    var reason: (Direction) -> String? = { _ in nil }
    var homeReason: String? = nil
    var identifier: (Direction) -> String = { "controls.move." + $0.rawValue }
    var homeIdentifier = "controls.move.home"
    var size: CGFloat = 184

    var body: some View {
        ZStack {
            // A shallow dish: lighter at the top, a touch deeper below, so the pad reads as a
            // control and not a flat disc.
            Circle().fill(LinearGradient(colors: [StudioColor.surfaceHeader, StudioColor.raised.opacity(0.9)],
                                         startPoint: .top, endPoint: .bottom))
            Circle().strokeBorder(StudioColor.hairline, lineWidth: 1)
            arrow(.back, symbol: "chevron.up").offset(y: -size * 0.33)
            arrow(.forward, symbol: "chevron.down").offset(y: size * 0.33)
            arrow(.left, symbol: "chevron.left").offset(x: -size * 0.33)
            arrow(.right, symbol: "chevron.right").offset(x: size * 0.33)
            Button(action: home) {
                StudioSymbol("house", size: 20, color: homeReason == nil ? StudioColor.textPrimary : StudioColor.textDisabled)
                    .frame(width: size * 0.34, height: size * 0.34)
                    .background(StudioColor.surface, in: Circle())
                    .overlay(Circle().strokeBorder(StudioColor.hairline, lineWidth: 1))
                    .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(homeReason != nil)
            .accessibilityLabel("Home toolhead and bed")
            .studioDisabledReason(homeReason)
            .accessibilityIdentifier(homeIdentifier)
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Move the toolhead")
    }

    private func arrow(_ direction: Direction, symbol: String) -> some View {
        let blocked = reason(direction)
        return Button { move(direction) } label: {
            StudioSymbol(symbol, size: 17, color: blocked == nil ? StudioColor.textPrimary : StudioColor.textDisabled)
                .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(blocked != nil)
        .accessibilityLabel("Move " + direction.rawValue)
        .studioDisabledReason(blocked)
        .accessibilityIdentifier(identifier(direction))
    }
}

/// The bed's own tall control beside the pad: up, down.
struct StudioBedRail: View {
    let raise: () -> Void
    let lower: () -> Void
    var raiseReason: String? = nil
    var lowerReason: String? = nil
    var raiseIdentifier = "controls.move.bedUp"
    var lowerIdentifier = "controls.move.bedDown"
    /// "Bed" where the bed moves; "Z" on printers whose head moves instead.
    var title = "Bed"
    var height: CGFloat = 184

    var body: some View {
        VStack(spacing: 0) {
            button("chevron.up", label: "Move the " + title.lowercased() + " up", reason: raiseReason, identifier: raiseIdentifier, action: raise)
            Spacer(minLength: 0)
            VStack(spacing: 5) {
                Capsule().fill(StudioColor.textSecondary).frame(width: 24, height: 3)
                Text(title).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            }
            Spacer(minLength: 0)
            button("chevron.down", label: "Move the " + title.lowercased() + " down", reason: lowerReason, identifier: lowerIdentifier, action: lower)
        }
        .padding(.vertical, 6)
        .frame(width: 56, height: height)
        .background(StudioColor.surfaceHeader, in: Capsule())
        .overlay(Capsule().strokeBorder(StudioColor.hairline, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Move the bed")
    }

    private func button(_ symbol: String, label: String, reason: String?, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            StudioSymbol(symbol, size: 17, color: reason == nil ? StudioColor.textPrimary : StudioColor.textDisabled)
                .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(reason != nil)
        .accessibilityLabel(label)
        .studioDisabledReason(reason)
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - Small pieces

/// A value as a large thin numeral with a small label over it and a line under it.
struct StudioThinReading: View {
    let label: String
    let value: String
    let detail: String
    /// A small amber dot beside the value: this heater is hot or heating.
    var hot = false
    var dim = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).studioFont(.caption).foregroundStyle(StudioColor.textSecondary).lineLimit(1).minimumScaleFactor(0.8)
            HStack(alignment: .top, spacing: 4) {
                Text(value).font(.system(size: 27, weight: .light)).monospacedDigit()
                    .foregroundStyle(dim ? StudioColor.textTertiary : StudioColor.textPrimary)
                    .lineLimit(1).minimumScaleFactor(0.7)
                if hot { Circle().fill(StudioColor.warning).frame(width: 6, height: 6).padding(.top, 7) }
            }
            Text(detail).studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textSecondary)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
