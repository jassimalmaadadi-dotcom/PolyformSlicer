import AppKit

@MainActor enum CompanionBrand {
    static let fill = color(0xFF8100)
    static let ink = color(0x211008)
    static let link = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? color(0xFFAA58) : color(0x9D3C00)
    }

    static let connectedText = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? color(0x64DC87) : color(0x176A38)
    }

    nonisolated private static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

/// Keeps NSButton's keyboard, accessibility, and tracking behavior while drawing
/// the flat brand fill independently of the Mac's system accent.
@MainActor final class CompanionBrandButton: NSButton {
    var rendersCheckbox = false

    private final class ButtonTitle: NSTextField {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func addPrimaryTitle() {
        let label = ButtonTitle(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = CompanionBrand.ink
        label.setAccessibilityElement(false)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    private var bezel: NSBezierPath {
        if rendersCheckbox {
            let glyph = NSRect(x: bounds.minX + 1, y: bounds.midY - 8, width: 16, height: 16)
            return NSBezierPath(roundedRect: glyph, xRadius: 4, yRadius: 4)
        }
        let frame = bounds.insetBy(dx: 0, dy: 2)
        return NSBezierPath(roundedRect: frame, xRadius: frame.height / 2, yRadius: frame.height / 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        if rendersCheckbox && state != .on {
            super.draw(dirtyRect)
            return
        }
        let fill = (cell?.isHighlighted == true)
            ? (CompanionBrand.fill.blended(withFraction: 0.14, of: CompanionBrand.ink) ?? CompanionBrand.fill)
            : CompanionBrand.fill
        (isEnabled ? fill : NSColor.quaternaryLabelColor).setFill()
        bezel.fill()
        if rendersCheckbox {
            let mark = NSBezierPath()
            let left = bounds.minX + 1
            let y = bounds.midY
            let direction: CGFloat = isFlipped ? -1 : 1
            mark.move(to: NSPoint(x: left + 4, y: y))
            mark.line(to: NSPoint(x: left + 7, y: y - 3 * direction))
            mark.line(to: NSPoint(x: left + 12, y: y + 4 * direction))
            mark.lineWidth = 2
            mark.lineCapStyle = .round
            mark.lineJoinStyle = .round
            (isEnabled ? CompanionBrand.ink : NSColor.disabledControlTextColor).setStroke()
            mark.stroke()
        }
        guard rendersCheckbox else { return }
        let style: [NSAttributedString.Key: Any] = [
            .font: font ?? .systemFont(ofSize: 12),
            .foregroundColor: isEnabled ? NSColor.labelColor : NSColor.disabledControlTextColor
        ]
        let text = title as NSString
        let size = text.size(withAttributes: style)
        text.draw(at: NSPoint(x: bounds.minX + 23, y: bounds.midY - size.height / 2), withAttributes: style)
    }

    override func drawFocusRingMask() { bezel.fill() }
    override var focusRingMaskBounds: NSRect { bezel.bounds }
}
