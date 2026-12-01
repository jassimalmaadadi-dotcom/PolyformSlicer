import AppKit
import XCTest
@testable import StudioPrinterLinkCore

final class CompanionHeaderMarkTests: XCTestCase {
    @MainActor func testSetupMarkUpdatesWhenAppearanceChanges() async {
        let light = NSImage(size: NSSize(width: 20, height: 30))
        let dark = NSImage(size: NSSize(width: 40, height: 50))
        let mark = CompanionHeaderMark(light: light, dark: dark)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = mark
        XCTAssertEqual(mark.image?.size, dark.size)
        window.appearance = NSAppearance(named: .aqua)
        XCTAssertEqual(mark.image?.size, light.size)
        window.appearance = NSAppearance(named: .darkAqua)
        XCTAssertEqual(mark.image?.size, dark.size)
    }
}
