import XCTest
import UIKit

/// Redesign batch A (docs/specs/redesign.md §2.1, §4.3): the app shell and top bar.
/// Checks the 56 pt bar, which actions show in each workspace, the one primary
/// action (Slice until the slice is current, then Print), the slicing progress
/// capsule, "Sliced" opening Preview, auto-slice on entering Preview, the removed
/// status bar and the error band. Screenshots are attached under the mockup
/// names (Main, Preview, Device). No printer is contacted.
@MainActor final class StudioRedesignShellUITests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    private func launch(environment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        // Slices stay open 4 s, so the running slice can be seen and stopped.
        app.launchEnvironment["STUDIO_UI_TEST_SLOW_SLICE"] = "1"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        for (key, value) in environment { app.launchEnvironment[key] = value }
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        waitFor("exists == true AND enabled == true", app.buttons["document.actions"], timeout: 90)
        // XCTest drops the first synthetic key event before menu-bar commands
        // have seen one (⌘Z / ⇧⌘Z are Edit menu commands now); prime it as StudioKeyboardTests does.
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        return app
    }

    private func waitFor(_ format: String, _ element: XCUIElement, timeout: TimeInterval = 10,
                         _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed,
                       "\(element) never matched \(format). \(message)", file: file, line: line)
    }

    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testAboutStudioShowsInstalledVersionAndBuild() throws {
        continueAfterFailure = false
        let app = launch()
        app.buttons["document.actions"].tap()
        let about = app.buttons["About Polyform Slicer"]
        XCTAssertTrue(about.waitForExistence(timeout: 10))
        about.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        let version = alert.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "Polyform Slicer ", " · Build ")).firstMatch
        XCTAssertTrue(version.exists, "About shows both the installed version and build")
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "GNU AGPL v3")).firstMatch.exists)
        XCTAssertTrue(alert.buttons["View license"].exists)
        capture("Studio-installed-version")
        alert.buttons["Done"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
    }

    private func openSample(_ app: XCUIApplication) {
        let projectMenu = app.buttons["document.actions"]
        // The current shell puts the title and saved state on the menu button's
        // spoken value. Check both before opening the native File actions menu.
        let spoken = projectMenu.value as? String ?? ""
        XCTAssertEqual(spoken, "Untitled project, Local workspace",
                       "The project menu names the initial empty project and its exact saved state")
        projectMenu.tap()
        // On the iPadOS 27 simulator SwiftUI menu items carry their labels but not their
        // identifiers (`document.sample` is set but not exposed), so tap by label.
        let sample = app.buttons["Open sample project"]
        XCTAssertTrue(sample.waitForExistence(timeout: 10))
        capture("Main-project-menu")
        sample.tap()
        waitFor("enabled == true", app.buttons["slice.plate"], timeout: 120, "The sample opens and can be sliced")
    }

    private func assertSelected(_ workspace: String, _ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        waitFor("selected == true", app.buttons["workspace." + workspace], timeout: 10, file: file, line: line)
    }

    // MARK: Fill sampling (a control part's colour, not a pixel diff against the mockup)

    private enum Fill: String { case accent, neutral }

    /// Classifies the capsule behind a split button's main part: the share of
    /// clearly orange pixels in the element's own screenshot (orientation-free).
    private func fill(of element: XCUIElement) -> Fill? {
        guard let image = element.screenshot().image.cgImage,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let data = context.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: image.width * image.height * 4)
        var orange = 0
        let count = image.width * image.height
        for index in 0..<count {
            let r = Int(bytes[index * 4]), g = Int(bytes[index * 4 + 1]), b = Int(bytes[index * 4 + 2])
            if r > g + 40 && g > b + 40 { orange += 1 }
        }
        return Double(orange) / Double(max(count, 1)) > 0.3 ? .accent : .neutral
    }

    /// One atomic look at the tree while a slice runs (a sample slice can take
    /// under two seconds, so separate queries race it).
    private struct SlicingSnapshot { var cancelFrame: CGRect; var progressValue: String?; var printEnabled: Bool? }

    private func waitForSlicingSnapshot(_ app: XCUIApplication, timeout: TimeInterval = 30) -> SlicingSnapshot? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard let root = try? app.snapshot() else { continue }
            var found: [String: XCUIElementSnapshot] = [:]
            func walk(_ node: XCUIElementSnapshot) {
                if ["slice.cancel", "slice.progress", "print.plate"].contains(node.identifier) { found[node.identifier] = node }
                node.children.forEach(walk)
            }
            walk(root)
            if let cancel = found["slice.cancel"] {
                return SlicingSnapshot(cancelFrame: cancel.frame, progressValue: found["slice.progress"]?.value as? String,
                                       printEnabled: found["print.plate"]?.isEnabled)
            }
        }
        return nil
    }

    // MARK: Tests

    /// Empty project: bar height, tabs, Undo/Redo only in Prepare, actions disabled
    /// with a reason, no status bar, and every bar control at least 44 pt.
    func testTopBarGeometryAndWorkspaces() throws {
        let app = launch()
        capture("Main-empty")
        let tabs = ["prepare", "preview", "device"].map { app.buttons["workspace." + $0] }
        for tab in tabs {
            XCTAssertTrue(tab.exists, tab.identifier)
            XCTAssertGreaterThanOrEqual(tab.frame.height, 44, "Workspace tabs are at least 44 pt (calm pills in a track)")
        }
        let menu = app.buttons["document.actions"]
        // The project capsule (Main.dc.html): 44 pt tall, the name wide, never wider than about 340 pt.
        XCTAssertEqual(menu.frame.height, 44, accuracy: 2)
        XCTAssertGreaterThanOrEqual(menu.frame.width, 44)
        XCTAssertLessThanOrEqual(menu.frame.width, 360)
        XCTAssertEqual(menu.label, "Project menu")
        XCTAssertEqual(menu.value as? String, "Untitled project, Local workspace")
        XCTAssertEqual(tabs[0].frame.midY, menu.frame.midY, accuracy: 1, "Tabs sit centred in the bar")
        XCTAssertGreaterThan(tabs[0].frame.minX, menu.frame.maxX, "The switcher sits right of the project capsule")
        let window = app.windows.firstMatch.frame
        XCTAssertEqual((tabs[0].frame.minX + tabs[2].frame.maxX) / 2, window.midX, accuracy: 24, "The switcher is centred on the window")
        XCTAssertTrue(tabs[0].isSelected)

        // Prepare: Undo and Redo, both disabled with nothing to undo; actions disabled with their reason.
        for id in ["document.undo", "document.redo"] {
            let button = app.buttons[id]
            XCTAssertTrue(button.exists, id)
            XCTAssertFalse(button.isEnabled, id)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, id)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44, id)
        }
        let slice = app.buttons["slice.plate"], print = app.buttons["print.plate"]
        XCTAssertEqual(slice.label, "Slice plate")
        XCTAssertFalse(slice.isEnabled, "Nothing to slice in an empty project")
        XCTAssertFalse(print.isEnabled)
        for id in ["slice.plate", "print.plate"] {
            let button = app.buttons[id]
            XCTAssertTrue(button.exists, id)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, id + " keeps a 44 pt hit height")
            XCTAssertGreaterThanOrEqual(button.frame.width, 44, id)
            XCTAssertLessThanOrEqual(button.frame.maxY, menu.frame.maxY + 1, id + " sits in the top bar")
        }
        XCTAssertFalse(app.buttons["slice.plate.options"].exists, "One plate needs only the direct Slice action")
        XCTAssertFalse(app.buttons["print.plate.options"].exists, "Print keeps its direct review action")
        XCTAssertFalse(app.descendants(matching: .any)["studio.connectionStatus"].exists, "The bottom status bar is gone")
        let sidebarToggle = app.buttons["sidebar.toggle"]
        XCTAssertTrue(sidebarToggle.exists)
        XCTAssertEqual(sidebarToggle.value as? String, "Shown")
        XCTAssertGreaterThanOrEqual(sidebarToggle.frame.width, 44)
        XCTAssertGreaterThanOrEqual(sidebarToggle.frame.height, 44)
        sidebarToggle.tap()
        XCTAssertEqual(sidebarToggle.value as? String, "Hidden")
        sidebarToggle.tap()
        XCTAssertEqual(sidebarToggle.value as? String, "Shown")

        // Preview keeps Undo and Redo since the 4 to 8 Nov batch (an edit made from
        // Preview can be undone there); nothing is sliced automatically in an empty project.
        tabs[1].tap(); assertSelected("preview", app)
        XCTAssertTrue(app.buttons["document.undo"].exists)
        XCTAssertTrue(app.buttons["document.redo"].exists)
        XCTAssertFalse(app.buttons["slice.plate"].exists, "Preview offers the sliced result; an empty project has no Slice action here")
        XCTAssertTrue(app.buttons["print.plate"].exists)
        XCTAssertFalse(app.buttons["print.plate"].isEnabled)
        XCTAssertFalse(app.buttons["slice.cancel"].exists)

        // Device: the tabs only.
        tabs[2].tap(); assertSelected("device", app)
        capture("Device-shell")
        for id in ["document.undo", "document.redo", "slice.plate", "print.plate", "sidebar.toggle"] {
            XCTAssertFalse(app.buttons[id].exists, id + " is not in the Device top bar")
        }
        XCTAssertGreaterThanOrEqual(tabs[2].frame.height, 44)

        // ⌘1/⌘2/⌘3 still switch workspaces.
        app.typeKey("1", modifierFlags: .command); assertSelected("prepare", app)
        app.typeKey("2", modifierFlags: .command); assertSelected("preview", app)
        app.typeKey("3", modifierFlags: .command); assertSelected("device", app)
        app.typeKey("1", modifierFlags: .command); assertSelected("prepare", app)
        auditTopBar(app, name: "shell-audit-empty")
    }

    /// Slice → progress capsule → Preview with "Sliced" and Print primary;
    /// "Sliced" in Prepare opens Preview; ⌘Z / ⇧⌘Z still work in Prepare.
    func testSliceAndPrintPrimaryActions() throws {
        let app = launch()
        openSample(app)
        let slice = app.buttons["slice.plate"], print = app.buttons["print.plate"]
        let menu = app.buttons["document.actions"]
        let spoken = menu.value as? String ?? ""
        XCTAssertTrue(spoken.contains(", ") && !spoken.hasPrefix("Untitled project"),
                      "The project menu speaks the project and its state: \(spoken)")
        XCTAssertEqual(slice.label, "Slice plate")
        XCTAssertTrue(print.isEnabled, "Print is neutral but enabled before slicing")
        XCTAssertEqual(fill(of: slice), .accent, "Before slicing, Slice plate is the primary action")
        XCTAssertEqual(fill(of: print), .neutral, "Before slicing, Print plate is neutral")
        capture("Main")
        XCTAssertFalse(app.buttons["slice.plate.options"].exists, "The one-plate sample slices through its main action")
        XCTAssertFalse(app.buttons["print.plate.options"].exists, "Print opens review directly")
        for button in [slice, print] {
            XCTAssertGreaterThanOrEqual(button.frame.width, 44, button.identifier)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, button.identifier)
        }
        XCTAssertFalse(app.buttons["export.menu"].exists, "Export appears separately after a real slice")

        slice.tap()
        if let slicing = waitForSlicingSnapshot(app) {
            XCTAssertGreaterThanOrEqual(slicing.cancelFrame.height, 44, "While slicing, the capsule holds a 44 pt stop button")
            XCTAssertTrue(slicing.progressValue.map { $0.hasSuffix("percent") || $0 == "In progress" } ?? false,
                          "The progress capsule speaks its percent: \(String(describing: slicing.progressValue))")
            XCTAssertEqual(slicing.printEnabled, false, "Print waits for the slice")
        } else {
            XCTFail("The slicing capsule (slice.cancel) was never seen")
        }
        capture("Main-slicing")

        XCTAssertTrue(app.descendants(matching: .any)["preview.layer"].waitForExistence(timeout: 240), "The slice opens Preview")
        assertSelected("preview", app)
        waitFor("exists == false", slice, timeout: 30, "Preview offers Export and Print for the current slice")
        waitFor("exists == true AND enabled == true", app.buttons["export.menu"], timeout: 30)
        waitFor("enabled == true", print, timeout: 30)
        XCTAssertTrue(app.buttons["document.undo"].exists, "Preview keeps Undo")
        XCTAssertEqual(fill(of: print), .accent, "After slicing, Print plate is the primary action")
        capture("Preview")
        auditTopBar(app, name: "shell-audit-preview")

        // Prepare: Sliced stays; tapping it opens Preview without slicing again.
        app.buttons["workspace.prepare"].tap(); assertSelected("prepare", app)
        XCTAssertTrue(app.buttons["document.undo"].exists)
        waitFor("exists == true AND label == 'Sliced'", slice, timeout: 30)
        XCTAssertEqual(fill(of: slice), .neutral, "After slicing, Sliced is neutral in Prepare")
        slice.tap()
        assertSelected("preview", app)
        XCTAssertFalse(app.buttons["slice.cancel"].exists, "Sliced opens Preview; it does not slice again")
        XCTAssertTrue(app.descendants(matching: .any)["preview.layer"].exists)

        // ⌘Z / ⇧⌘Z in Prepare: an edit, undo, redo.
        app.buttons["workspace.prepare"].tap(); assertSelected("prepare", app)
        // An undoable edit: Clone the selected object.
        app.buttons["object.duplicate"].tap()
        waitFor("enabled == true", app.buttons["document.undo"], timeout: 30)
        waitFor("label == 'Slice plate'", slice, timeout: 30, "An edit makes the slice stale")
        XCTAssertEqual(fill(of: slice), .accent)
        app.typeKey("z", modifierFlags: .command)
        waitFor("enabled == true", app.buttons["document.redo"], timeout: 30)
        app.typeKey("z", modifierFlags: [.command, .shift])
        waitFor("enabled == false", app.buttons["document.redo"], timeout: 30)
    }

    /// Opening Preview with a stale plate slices it on its own; leaving Preview never
    /// pulls the view back there when that slice ends (it is stopped, or already done).
    func testPreviewSlicesOnEntryAndLeavingDoesNotReturn() throws {
        let app = launch()
        openSample(app)
        let layer = app.descendants(matching: .any)["preview.layer"]
        XCTAssertFalse(layer.exists)
        app.buttons["workspace.preview"].tap(); assertSelected("preview", app)
        XCTAssertTrue(layer.waitForExistence(timeout: 240), "Entering Preview slices the plate without a tap on Slice")
        waitFor("exists == false", app.buttons["slice.plate"], timeout: 30,
                "Preview offers the current result instead of a duplicate Slice action")
        waitFor("exists == true AND enabled == true", app.buttons["export.menu"], timeout: 30)
        waitFor("enabled == true", app.buttons["print.plate"], timeout: 30)
        capture("Preview-auto-sliced")

        // Make the slice stale, then open Preview and leave at once.
        app.buttons["workspace.prepare"].tap(); assertSelected("prepare", app)
        waitFor("label == 'Sliced'", app.buttons["slice.plate"], timeout: 30)
        app.buttons["object.duplicate"].tap()
        waitFor("label == 'Slice plate' AND enabled == true", app.buttons["slice.plate"], timeout: 30)
        app.buttons["workspace.preview"].tap()
        app.buttons["workspace.prepare"].tap(); assertSelected("prepare", app)
        let noReturn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: app.buttons["workspace.preview"])
        noReturn.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [noReturn], timeout: 8), .completed, "A finished automatic slice does not pull the view back")
        XCTAssertFalse(app.buttons["slice.cancel"].exists)
    }

    /// A project error shows in the thin bar over the bottom edge: message, 44 pt close, closing
    /// removes it, and nothing on the screen moves when it comes or goes.
    func testErrorBanner() throws {
        let app = launch(environment: ["STUDIO_UI_TEST_SHELL_ERROR": "The test error shows here."])
        let message = app.staticTexts["studio.error"]
        XCTAssertTrue(message.waitForExistence(timeout: 30))
        XCTAssertEqual(message.label, "Error: The test error shows here.")
        let close = app.buttons["studio.error.dismiss"]
        XCTAssertTrue(close.exists)
        XCTAssertEqual(close.label, "Dismiss")
        XCTAssertGreaterThanOrEqual(close.frame.height, 44)
        XCTAssertGreaterThanOrEqual(close.frame.width, 44)
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThanOrEqual(message.frame.minY, window.maxY - 60, "The error sits in the bar at the bottom edge")
        // The sidebar's tabs are the first thing under the top bar: a band there would push them down.
        let tabs = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'inspector.tab.'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 10))
        let before = tabs.frame
        XCTAssertLessThan(before.minY, app.buttons["document.actions"].frame.maxY + 40, "The panel starts right under the top bar")
        capture("Main-error")
        close.tap()
        XCTAssertTrue(message.waitForNonExistence(timeout: 10))
        XCTAssertEqual(tabs.frame, before, "Closing the error moves nothing")
    }

    // MARK: Accessibility audit (top bar only)

    /// Runs the audit and fails only on issues inside the top bar; the sidebar,
    /// canvas and Device pages belong to batches B–E and are recorded, not failed.
    private func auditTopBar(_ app: XCUIApplication, name: String) {
        let barBottom = app.buttons["document.actions"].frame.maxY + 1
        let projectCapsule = app.buttons["document.actions"].frame.insetBy(dx: -1, dy: -1)
        var lines: [String] = []
        do {
            try app.performAccessibilityAudit(for: [.contrast, .dynamicType, .elementDetection, .hitRegion,
                                                    .sufficientElementDescription, .textClipped, .trait]) { issue in
                let element = issue.element
                let description = "\(issue.auditType) · \(element?.identifier ?? "-") · \(element?.label ?? "-") · \(issue.compactDescription)"
                guard let element, element.frame.minY < barBottom, element.frame.height > 0 else {
                    lines.append("outside the top bar (other batches): " + description)
                    return true
                }
                // The project capsule is a system Menu, which draws its own label
                // (the old "Project menu" allowance, now showing the project name).
                if issue.auditType == .dynamicType, projectCapsule.contains(element.frame) {
                    lines.append("allowed (system menu label: the project capsule): " + description)
                    return true
                }
                if let reason = Self.allowed(issue) {
                    lines.append("allowed (\(reason)): " + description)
                    return true
                }
                lines.append("FAILED: " + description)
                return false
            }
        } catch {
            XCTFail("Audit could not run: \(error)")
        }
        let report = XCTAttachment(string: lines.isEmpty ? "No audit issues." : lines.joined(separator: "\n"))
        report.name = name
        report.lifetime = .keepAlways
        add(report)
    }

    /// Explicit allow-list (accessibility.md §6.2), each with its reason.
    private static func allowed(_ issue: XCUIAccessibilityAuditIssue) -> String? {
        let label = issue.element?.label ?? ""
        switch issue.auditType {
        case .contrast, .elementDetection, .textClipped:
            // Screenshot-derived; on this simulator they flag WCAG-verified token pairs
            // (white on accentFill 4.64 : 1, StudioDesignSystemTests) and disabled controls,
            // which are exempt and say why in their hint.
            return "screenshot-derived audit; token contrast is asserted in StudioDesignSystemTests"
        case .dynamicType:
            // System menus (the project menu and split ▾ parts) draw their own label.
            if label.hasSuffix(" options") || label == "Project menu" { return "system menu label" }
            // Tab titles use the design system's `tab` token, which scales on the callout curve (spec 1.2).
            if ["Prepare", "Preview", "Device"].contains(label) { return "workspace tab title, callout curve" }
            // Split button titles use the `bodyStrong` token (subheadline curve, spec 1.2).
            if ["Slice plate", "Sliced", "Print plate"].contains(label) { return "split button title, subheadline curve" }
            // Export is a system Menu drawn as a capsule button; its title uses the `body` token
            // (StudioCapsuleButtonStyle), the same scaling family as the split buttons beside it.
            if label == "Export" { return "capsule menu title, body token" }
        default:
            break
        }
        return nil
    }
}
