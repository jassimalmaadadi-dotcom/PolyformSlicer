import XCTest
import UIKit

/// Redesign batch C (spec 2.3, 4.5): the Prepare canvas toolbar, the
/// plate-edge buttons and the selected-object bar. Geometry is checked
/// against the approved mockup (Main.dc.html) within ±2 pt; flows check that
/// deletes Undo can restore happen at once with an Undo banner (spec §5.1).
@MainActor final class StudioRedesignCanvasUITests: XCTestCase {
    private var app: XCUIApplication!

    private func launch() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = ""
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        // XCTest drops the first synthetic key event on this runtime; prime it (as StudioKeyboardTests does).
        if app.buttons["document.actions"].waitForExistence(timeout: 60) { app.typeKey(XCUIKeyboardKey.escape, modifierFlags: []) }
        let launched = app!
        addTeardownBlock { @MainActor in launched.terminate() }
    }

    // MARK: Helpers

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func ready(_ element: XCUIElement, _ timeout: TimeInterval = 120) -> Bool {
        XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                                                       object: element)], timeout: timeout) == .completed
    }

    private func wait(_ format: String, _ element: XCUIElement, _ timeout: TimeInterval = 30, _ arguments: [Any] = []) -> Bool {
        XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format, argumentArray: arguments), object: element)],
                       timeout: timeout) == .completed
    }

    private func waitCount(_ query: XCUIElementQuery, _ count: Int, _ timeout: TimeInterval = 30) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if query.count == count { return true }
            usleep(250_000)
        }
        return query.count == count
    }

    /// Waits until the engine is idle again: the toolbar's Add is enabled only
    /// then (Slice stays off while an empty plate is current).
    private func idle(_ timeout: TimeInterval = 90) {
        sleep(1)
        XCTAssertTrue(ready(element("tool.add"), timeout), "The engine finishes its work")
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private var objectRows: XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'"))
    }

    /// Opens the bundled sample and selects its object.
    private func openSampleAndSelect() {
        launch()
        XCTAssertTrue(ready(app.buttons["document.actions"]))
        sleep(2)
        app.buttons["document.actions"].tap()
        let sample = app.buttons["Open sample project"]
        XCTAssertTrue(sample.waitForExistence(timeout: 8))
        sample.tap()
        idle(180)
        // The object rows (`project.object.*`) live in the sidebar's Objects scope (spec 2.2.6).
        let objectsScope = app.buttons["inspector.tab.objects"]
        if objectsScope.waitForExistence(timeout: 10) { objectsScope.tap() }
        select()
    }

    private func select() {
        if element("selection.bar").exists { return }
        let row = objectRows.firstMatch
        if row.waitForExistence(timeout: 10) && row.isHittable {
            row.tap()
        } else {
            element("canvas").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(element("selection.bar").waitForExistence(timeout: 10), "Selecting an object shows its bar\n" + app.debugDescription)
    }

    private func assertClose(_ value: CGFloat, _ expected: CGFloat, _ message: String, accuracy: CGFloat = 2,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(value, expected, accuracy: accuracy, message, file: file, line: line)
    }

    func testUndersideAndTouchOrbitAreViewOnly() {
        openSampleAndSelect()
        let canvas = element("canvas")
        let menu = element("camera.menu")
        XCTAssertTrue(ready(menu))
        menu.tap()
        XCTAssertTrue(app.buttons["Underside"].waitForExistence(timeout: 8))
        app.buttons["Underside"].tap()
        XCTAssertTrue(canvas.exists)
        let undo = element("document.undo").label
        let start = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.24))
        let end = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.72))
        start.press(forDuration: 0.05, thenDragTo: end)
        XCTAssertEqual(element("document.undo").label, undo)
        menu.tap()
        app.buttons["Isometric"].tap()
        menu.tap()
        let fit = app.buttons["Fit model"]
        XCTAssertTrue(fit.waitForExistence(timeout: 8))
        fit.tap()
        XCTAssertEqual(element("document.undo").label, undo)
    }

    // MARK: Geometry and look

    func testCanvasChromeMatchesMockupGeometry() throws {
        openSampleAndSelect()
        let canvas = element("canvas")
        XCTAssertTrue(canvas.exists)
        let area = canvas.frame

        // Toolbar: centred, 16 pt from the canvas top (the one canvas inset), labelled 66 × 58 tools.
        let toolbar = element("canvas.toolbar")
        XCTAssertTrue(toolbar.waitForExistence(timeout: 10))
        assertClose(toolbar.frame.midX, area.midX, "The toolbar is centred on the canvas")
        assertClose(toolbar.frame.minY - area.minY, 16, "The toolbar is 16 pt from the canvas top")
        XCTAssertTrue(area.contains(toolbar.frame), "Every tool fits on the canvas: \(toolbar.frame) in \(area)")
        // Desktop's order: Variable layer height after Arrange, Cut after Lay on face, then Measure.
        let tools = ["tool.add", "plate.add", "tool.orient", "tool.arrange", "tool.layerHeight", "tool.move", "tool.rotate", "tool.scale",
                     "tool.layOnFace", "tool.cut", "tool.paint", "tool.measure", "tool.selectMultiple"]
        var previousX: CGFloat = -1
        for id in tools {
            let tool = element(id)
            XCTAssertTrue(tool.exists, "\(id) is on the toolbar")
            XCTAssertGreaterThanOrEqual(tool.frame.width, 51, "\(id) is a labelled tool, as wide as its label")
            assertClose(tool.frame.height, 58, "\(id) is 58 pt tall")
            XCTAssertGreaterThan(tool.frame.minX, previousX, "\(id) follows the mockup order")
            XCTAssertTrue(toolbar.frame.contains(tool.frame), "\(id) is fully visible without scrolling")
            previousX = tool.frame.minX
        }
        // No tool without a working command is shown (spec §5).
        for id in ["tool.text", "tool.addPart", "tool.mirror", "tool.more"] {
            XCTAssertFalse(element(id).exists, "\(id) is hidden")
        }

        // Plate-edge buttons: labelled 66 × 58, at the 16 pt canvas inset (plus a capsule's own 4 pt, if it has one).
        let edge = ["plate.edge.arrange", "plate.edge.lock", "plate.edge.settings"]
        XCTAssertFalse(element("plate.edge.delete").exists)
        XCTAssertFalse(element("plate.edge.orient").exists)
        XCTAssertEqual(element("tool.selectMultiple").label, "Multi-select")
        var previousY: CGFloat = -1
        for id in edge {
            let button = element(id)
            XCTAssertTrue(button.exists, "\(id) is on the plate edge")
            XCTAssertGreaterThanOrEqual(button.frame.width, 66, "\(id) fits its full plate-scoped label")
            XCTAssertTrue(area.contains(button.frame), "\(id) is fully visible")
            assertClose(button.frame.height, 58, "\(id) is 58 tall")
            XCTAssertGreaterThanOrEqual(area.maxX - button.frame.maxX, 14, "\(id) keeps the 16 pt inset from the right")
            XCTAssertLessThanOrEqual(area.maxX - button.frame.maxX, 22, "\(id) sits at the right edge")
            XCTAssertGreaterThan(button.frame.minY, previousY, "\(id) follows the mockup order")
            previousY = button.frame.minY
        }

        // Selected-object bar: on the bottom bars' baseline, 16 pt from the bottom, 44 pt items.
        let bar = element("selection.bar")
        // The canvas runs on under the home indicator; the 3D view's element is its visible part.
        let viewport = app.otherElements["3D build plate"]
        let visibleBottom = viewport.exists ? viewport.frame.maxY : area.maxY
        assertClose(visibleBottom - bar.frame.maxY, 16, "The object bar is 16 pt from the visible canvas bottom")
        for id in ["selection.filament", "object.duplicate", "tool.delete", "selection.more"] {
            let item = element(id)
            XCTAssertTrue(item.exists, "\(id) is on the bar")
            XCTAssertGreaterThanOrEqual(item.frame.height, 44, "\(id) is at least 44 pt tall")
            XCTAssertGreaterThanOrEqual(item.frame.width, 44, "\(id) is at least 44 pt wide")
        }
        for id in ["selection.x", "selection.y", "selection.rotation", "selection.scale"] {
            XCTAssertTrue(app.textFields[id].exists, "\(id) is a text field on the bar")
        }
        let filament = element("selection.filament")
        XCTAssertTrue((filament.value as? String ?? "").hasSuffix(" mm"), "The object's size is the filament button's value")
        shot("Main-prepare-canvas")

        // Accessibility audit of the canvas chrome (other areas belong to other batches).
        let owned = ["canvas.toolbar", "tool.", "plate.add", "plate.edge", "plate.chip.", "selection.", "object.duplicate", "undo.banner"]
        // Allowed exceptions (accessibility.md §6.2), each with its reason.
        let allowed: [(type: XCUIAccessibilityAuditType, identifiers: Set<String>, reason: String)] = [
            (.textClipped, ["selection.x", "selection.y", "selection.rotation", "selection.scale"],
             "The bar's value boxes grow with Dynamic Type (@ScaledMetric width, capped at 2×); the audit's UIKitTextField heuristic only sees a fixed-width field."),
        ]
        try app.performAccessibilityAudit(for: [.contrast, .dynamicType, .elementDetection, .hitRegion,
                                                .sufficientElementDescription, .textClipped, .trait]) { issue in
            guard let element = issue.element else { return true }
            let identifier = element.identifier
            if allowed.contains(where: { $0.type == issue.auditType && $0.identifiers.contains(identifier) }) { return true }
            let ours = owned.contains { identifier.hasPrefix($0) }
            if ours {
                let note = XCTAttachment(string: "\(issue.auditType) \(identifier): \(issue.compactDescription)\n\(issue.detailedDescription)\nframe \(element.frame) value \(String(describing: element.value)) label \(element.label)")
                note.name = "audit-" + identifier
                note.lifetime = .keepAlways
                self.add(note)
            }
            return !ours
        }
    }

    // MARK: Flows

    func testAddPlateThenDeleteAtOnceAndUndo() {
        openSampleAndSelect()
        let add = element("plate.add")
        XCTAssertTrue(ready(add, 20))
        add.tap()
        idle()
        let chip2 = element("plate.chip.2")
        XCTAssertTrue(chip2.waitForExistence(timeout: 20), "Add plate makes Plate 2")
        XCTAssertTrue(chip2.isSelected, "The new plate is current")
        shot("C-two-plates")

        // Delete stays in the plate chip menu and does not ask: Undo restores it.
        let delete = openPlateDeleteMenu(chip2, captureName: "C-plate-two-menu")
        XCTAssertTrue(ready(delete, 10))
        delete.tap()
        XCTAssertTrue(wait("exists == false", chip2), "Plate 2 is deleted at once")
        XCTAssertEqual(app.alerts.count, 0, "No question is asked")
        let banner = element("undo.banner")
        XCTAssertTrue(banner.waitForExistence(timeout: 10), "The Undo banner appears")
        XCTAssertTrue(banner.label.contains("Deleted Plate 2"), banner.label)
        shot("C-plate-deleted-undo-banner")
        let undo = element("undo.banner.undo")
        XCTAssertTrue(ready(undo, 20))
        undo.tap()
        idle()
        XCTAssertTrue(chip2.waitForExistence(timeout: 20), "Undo brings Plate 2 back")
        XCTAssertFalse(element("undo.banner").exists, "The banner goes away after Undo")

        // Return to a single plate: its strip is intentionally hidden, so
        // there is no final-plate Delete action. The model guard is tested too.
        element("plate.chip.2").tap()
        idle()
        let deleteAgain = openPlateDeleteMenu(chip2, captureName: "C-restored-plate-menu")
        XCTAssertTrue(ready(deleteAgain, 10))
        deleteAgain.tap()
        XCTAssertTrue(wait("exists == false", chip2))
        idle()
        XCTAssertFalse(element("plate.chip.1").exists, "The single-plate strip is hidden")
        XCTAssertFalse(element("plate.edge.delete").exists)
        XCTAssertFalse(app.buttons["Delete plate"].exists, "The remaining plate cannot be deleted from the UI")
        XCTAssertTrue(element("plate.edge.settings").exists, "The remaining plate is still available")
        shot("C-single-plate-protected")
    }

    private func openPlateDeleteMenu(_ chip: XCUIElement, captureName: String) -> XCUIElement {
        let number = chip.identifier.replacingOccurrences(of: "plate.chip.", with: "")
        let menu = element("plate.menu." + number)
        XCTAssertTrue(ready(menu, 10), "Plate actions have a visible, tappable menu")
        XCTAssertGreaterThanOrEqual(menu.frame.width, 44)
        XCTAssertGreaterThanOrEqual(menu.frame.height, 44)
        menu.tap()
        shot(captureName)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = captureName + "-tree"; tree.lifetime = .keepAlways; add(tree)
        // These sibling entries establish that this is the opened plate menu.
        XCTAssertTrue(app.buttons["Rename plate…"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Customize plate…"].exists)
        let identified = element("plate.delete")
        if identified.exists { return identified }
        // SwiftUI Menu can omit child identifiers from its native UIActions.
        let named = app.buttons.matching(NSPredicate(format: "label == %@", "Delete plate"))
        XCTAssertEqual(named.count, 1, "The opened plate menu has one Delete plate action")
        return named.firstMatch
    }

    func testCloneThenDeleteAtOnceAndUndo() {
        openSampleAndSelect()
        let rows = objectRows
        let start = rows.count
        let clone = element("object.duplicate")
        XCTAssertTrue(ready(clone, 20))
        XCTAssertTrue(element("tool.delete").isEnabled, "Even the last object can be deleted (Undo brings it back)")
        clone.tap()
        idle()
        XCTAssertTrue(waitCount(rows, start + 1), "Clone adds an object")
        select()
        let delete = element("tool.delete")
        XCTAssertTrue(ready(delete, 20), "Delete is enabled with two objects")
        delete.tap()
        XCTAssertEqual(app.alerts.count, 0, "Deleting does not ask")
        let banner = element("undo.banner")
        XCTAssertTrue(banner.waitForExistence(timeout: 20), "The Undo banner appears")
        // The banner shows only after the engine removed the object, and stays
        // about 6 s; tap Undo while it shows.
        let undo = element("undo.banner.undo")
        XCTAssertTrue(undo.exists, "Undo is offered\n" + app.debugDescription)
        XCTAssertTrue(banner.label.hasPrefix("Deleted"), banner.label)
        shot("C-object-deleted-undo-banner")
        undo.tap()
        idle()
        XCTAssertTrue(waitCount(rows, start + 1), "Undo restores the object")
    }

    /// Move, Rotate, Scale and Lay on face are canvas tools (owner feedback):
    /// a tap turns the tool on with a small panel, never a sheet; edits apply at once.
    func testTransformToolsAreCanvasModesNotSheets() {
        openSampleAndSelect()
        let move = element("tool.move")
        XCTAssertTrue(ready(move, 20))
        move.tap()
        let panel = element("mode.panel")
        XCTAssertTrue(panel.waitForExistence(timeout: 10), "The Move panel shows")
        XCTAssertFalse(app.descendants(matching: .any)["transform.tool"].exists, "No sheet opens")
        XCTAssertFalse(app.buttons["transform.apply"].exists, "No Apply: edits apply at once")
        XCTAssertTrue(move.isSelected || (move.value as? String ?? "").contains("On") || panel.exists)
        XCTAssertTrue(app.textFields["mode.move.x"].exists)
        XCTAssertTrue(element("selection.bar").exists, "The object bar keeps working")
        shot("C-move-mode")

        // A typed value applies at once, as one undoable step.
        let x = app.textFields["mode.move.x"]
        x.tap(); sleep(1)
        x.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 10) + "60\n")
        XCTAssertTrue(wait("label BEGINSWITH 'Undo Move'", element("document.undo"), 30), element("document.undo").label)

        // Another tool replaces it; tapping the tool again leaves it.
        element("tool.scale").tap()
        XCTAssertTrue(app.textFields["mode.scale.x"].waitForExistence(timeout: 10), "Scale shows size in mm")
        let dimensions = element("mode.scale.dimensions")
        XCTAssertTrue(dimensions.exists)
        XCTAssertTrue(element("canvas").frame.insetBy(dx: -1, dy: -1).contains(dimensions.frame))
        for axis in ["x", "y", "z"] {
            let field = app.textFields["mode.scale." + axis]
            XCTAssertTrue(field.isHittable)
            XCTAssertTrue(dimensions.frame.insetBy(dx: -1, dy: -1).contains(field.frame))
        }
        shot("C-scale-dimensions-beside-model")
        XCTAssertTrue(element("mode.scale.lock").exists)
        element("tool.scale").tap()
        XCTAssertTrue(wait("exists == false", panel, 10), "Tapping the tool again leaves it")

        // Lay on face: a hint and the largest-face button, no sheet.
        element("tool.layOnFace").tap()
        XCTAssertTrue(element("mode.layOnFace.hint").waitForExistence(timeout: 10))
        XCTAssertEqual(element("mode.layOnFace.hint").label, "Tap a flat face to put it on the plate")
        XCTAssertTrue(element("mode.layOnFace.largest").exists)
        shot("C-lay-on-face-mode")
        // Done (or Esc on a real keyboard) leaves the tool and keeps the selection.
        element("mode.done").tap()
        XCTAssertTrue(wait("exists == false", panel, 10), "Done leaves the tool")
        XCTAssertTrue(element("selection.bar").exists, "…and keeps the part selected")
    }

    /// Orient, Arrange and Add plate act on one tap, each with an Undo banner.
    func testOrientArrangeAndAddPlateActAtOnceWithUndo() {
        openSampleAndSelect()
        element("tool.orient").tap()
        idle()
        XCTAssertEqual(app.alerts.count, 0)
        XCTAssertFalse(app.buttons["Arrange this plate"].exists, "No menu on a tap")
        element("plate.add").tap()
        idle()
        let banner = element("undo.banner")
        XCTAssertTrue(banner.waitForExistence(timeout: 20), "Add plate shows an Undo banner")
        XCTAssertTrue(banner.label.hasPrefix("Added Plate"), banner.label)
        element("undo.banner.undo").tap()
        idle()
        XCTAssertFalse(element("plate.chip.2").exists, "Undo takes the plate back")
    }

    func testTransformToolsSayWhyWithoutSelection() {
        openSampleAndSelect()
        // Tap empty canvas to clear the selection.
        element("canvas").coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.2)).tap()
        XCTAssertTrue(wait("exists == false", element("selection.bar"), 10), "Nothing is selected")
        for id in ["tool.move", "tool.rotate", "tool.scale", "tool.layOnFace"] {
            XCTAssertFalse(element(id).isEnabled, "\(id) needs a selection")
        }
        XCTAssertTrue(element("tool.orient").isEnabled, "Orient works on every object")
        XCTAssertTrue(element("tool.arrange").isEnabled)
    }

    func testPlacementWarningIsInlineWithUndo() {
        openSampleAndSelect()
        let x = app.textFields["selection.x"]
        XCTAssertTrue(ready(x, 20))
        let before = x.value as? String ?? ""
        x.tap(); sleep(1)
        x.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 10) + "600\n")
        let notice = element("selection.notice")
        XCTAssertTrue(notice.waitForExistence(timeout: 30), "An off-plate move is explained inline\n" + app.debugDescription)
        XCTAssertEqual(app.alerts.count, 0, "No alert asks first")
        shot("C-placement-notice")
        let undo = element("selection.notice.undo")
        XCTAssertTrue(ready(undo, 20))
        undo.tap()
        idle()
        XCTAssertTrue(wait("value == %@", x, 20, [before]),
                      "Undo puts the object back: \(x.value ?? "") vs \(before)")
    }

    // MARK: Canvas backlog (UX_BACKLOG §4, 11, 12)

    /// Clone lands on the plate (no off-plate warning), and Undo says what it undoes.
    func testCloneStaysOnThePlateAndUndoSaysWhat() {
        openSampleAndSelect()
        let start = objectRows.count
        let clone = element("object.duplicate")
        XCTAssertTrue(ready(clone, 20))
        clone.tap()
        idle()
        XCTAssertTrue(waitCount(objectRows, start + 1), "Clone adds an object")
        XCTAssertFalse(element("placement.offPlate").exists, "The copy lands in a free spot on the plate")
        let undo = element("document.undo")
        XCTAssertTrue(wait("label BEGINSWITH 'Undo Clone'", undo, 20), "Undo names the step: " + undo.label)
        shot("canvas-undo-named")
        app.typeKey("z", modifierFlags: .command)
        idle()
        XCTAssertTrue(waitCount(objectRows, start), "⌘Z from the Edit menu undoes the clone")
        XCTAssertTrue(wait("label BEGINSWITH 'Redo Clone'", element("document.redo"), 20), element("document.redo").label)
    }

    /// ⌘D (Object > Clone) clones the selection from the keyboard.
    func testCommandDClonesTheSelection() {
        openSampleAndSelect()
        let start = objectRows.count
        app.typeKey("d", modifierFlags: .command)
        idle()
        XCTAssertTrue(waitCount(objectRows, start + 1), "⌘D clones the selection")
        // Object > Delete (⌘⌫), plain ⌫ and Esc are not checked here: XCTest's
        // ⌫ and Esc don't reach the app on this simulator runtime (report-M), so
        // they need a check with a real keyboard on the iPad.
    }

    /// Typing in a bar field: Delete edits the text, never the project.
    func testDeleteInAFieldNeverDeletesThePart() {
        openSampleAndSelect()
        element("object.duplicate").tap()
        idle()
        let count = objectRows.count
        select()
        let x = app.textFields["selection.x"]
        XCTAssertTrue(ready(x, 20))
        x.tap(); sleep(1)
        for _ in 0..<3 { app.typeKey(XCUIKeyboardKey.delete, modifierFlags: []) }
        sleep(1)
        XCTAssertEqual(objectRows.count, count, "The part is still there")
        XCTAssertTrue(element("selection.bar").exists)
    }

    /// Long press on the empty bed and on Arrange shows their menus.
    /// Desktop's Copy and Paste from the object ⋯ menu: the copy lands at a
    /// free spot and says so with Undo; the empty bed's menu offers Paste too.
    func testCopyAndPasteFromTheObjectMenu() {
        openSampleAndSelect()
        let rows = objectRows
        let start = rows.count
        let more = element("selection.more")
        XCTAssertTrue(ready(more, 20))
        more.tap()
        let copy = app.buttons["Copy"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5), "The object menu has Copy")
        XCTAssertTrue(app.buttons["Cut"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Paste"].firstMatch.isEnabled, "Nothing to paste yet")
        copy.tap()
        idle()
        more.tap()
        let paste = app.buttons["Paste"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        XCTAssertTrue(paste.isEnabled, "Copy filled the clipboard")
        paste.tap()
        idle()
        XCTAssertTrue(waitCount(rows, start + 1), "Paste adds the copy")
        let banner = element("undo.banner")
        XCTAssertTrue(banner.waitForExistence(timeout: 20), "The Undo banner appears")
        XCTAssertTrue(banner.label.hasPrefix("Pasted"), banner.label)
        shot("C-pasted")
        element("canvas").coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.32)).press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Paste"].firstMatch.waitForExistence(timeout: 8), "The empty bed's menu has Paste")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.055)).tap()
    }

    func testLongPressMenusOnBedAndArrange() {
        openSampleAndSelect()
        element("canvas").coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.32)).press(forDuration: 1.2)
        let importItem = app.buttons["Import model…"]
        XCTAssertTrue(importItem.waitForExistence(timeout: 8), "The empty bed has a menu\n" + app.debugDescription)
        XCTAssertTrue(app.buttons["Add plate"].exists)
        shot("canvas-bed-menu")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.055)).tap()
        XCTAssertTrue(importItem.waitForNonExistence(timeout: 5))
        // Arrange's options are a context menu (long press / secondary click) on the
        // tool; XCTest's press on a SwiftUI button doesn't open it on this runtime,
        // so that part is covered by StudioCanvasBacklogTests and needs an iPad check.
    }
}

// Overnight layout and input verification, isolated simulator fixtures only.
@MainActor final class StudioWorkspaceLayoutStressCaptureUITests: XCTestCase {
    private var app: XCUIApplication!
    private var deadline: TimeInterval = 0
    private var layoutIssues: [String] = []
    private enum CaptureFailure: Error { case prerequisite(String) }

    func testManyNamedPlatesStayReachableInPrepareAndPreview() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator workspace capture only.")
        #else
        try begin(seconds: 540, largestText: false)
        // Twelve plates force a real overflow even in the narrower Preview span.
        // Three long renames remain real UI coverage. The separate E2 fourth-
        // rename animation stall is preserved and unresolved, not hidden as fixed.
        let plateCount = 12
        let names = (1...plateCount).map {
            $0 <= 3 ? String(format: "%02d", $0) + " Long named calibration plate" : "Plate \($0)"
        }
        let initialScene = element("3D build plate").value as? String ?? ""
        try require(initialScene.hasPrefix("1 object"), "The real cube fixture must have exactly one object")

        // Two plates expose the existing strip and its visible ellipsis menus.
        try tap("plate.add")
        try wait("Plate 2 was added") { self.element("plate.chip.2").exists }
        try renamePlate(2, to: names[1])
        try exposeHorizontal("plate.chip.1", direction: .right)
        try tap("plate.chip.1")
        try renamePlate(1, to: names[0])

        for number in 3...plateCount {
            try tap("plate.add")
            try wait("Plate \(number) was added") { self.element("plate.chip.\(number)").exists }
            if number <= 3 { try renamePlate(number, to: names[number - 1]) }
            if number == 3 {
                capture("plates-01-three-long-names")
                inspectPreparePlate(number, expectedName: names[number - 1])
            }
        }
        capture("plates-02-twelve-plates-current-last")
        inspectPreparePlate(plateCount, expectedName: names[plateCount - 1])
        let strips = app.scrollViews.allElementsBoundByIndex.filter {
            $0.descendants(matching: .any).matching(identifier: "plate.chip.1").firstMatch.exists && $0.frame.height < 120
        }
        let strip = try XCTUnwrap(strips.min(by: { $0.frame.height < $1.frame.height }))
        let prepareContentWidth = (1...plateCount).reduce(CGFloat.zero) { total, number in
            total + element("plate.chip.\(number)").frame.width + element("plate.menu.\(number)").frame.width
        }
        try require(prepareContentWidth > strip.frame.width + 1,
                    "The actual named-plate content must exceed its scrolling viewport")

        // The strip has to expose both ends through its own scrolling surface.
        try exposeHorizontal("plate.chip.1", direction: .right)
        capture("plates-03-first-plate-revealed")
        inspectPreparePlate(1, expectedName: names[0])
        try tap("plate.chip.1")
        try wait("The cube's plate is current") { self.element("plate.chip.1").isSelected }
        for number in 1...plateCount {
            try require(element("plate.chip.\(number)").label.contains(names[number - 1]),
                        "Renaming and navigation preserve plate \(number)'s full accessible name")
        }
        try require((element("3D build plate").value as? String ?? "").hasPrefix("1 object"),
                    "Adding empty plates must not change the cube count")

        // One real local slice of plate 1; empty plates are inspected, never sliced.
        try tap("slice.plate")
        try wait("The real cube reaches Preview", timeout: 180) {
            self.element("preview.result").exists && self.app.sliders["preview.layer"].isEnabled
        }
        capture("plates-04-preview-twelve-plates")
        let originalLayer = app.sliders["preview.layer"].value as? String
        for number in 1...plateCount {
            let plate = element("preview.plate.\(number)")
            try require(plate.exists && plate.label.contains(names[number - 1]),
                        "Preview retains named plate \(number)")
            if number > 1 { try require(!plate.isEnabled, "Empty plate \(number) must remain disabled") }
        }
        inspectPreviewRow(count: plateCount)
        try exposeHorizontal("preview.plate.1", direction: .right)
        capture("plates-05-preview-first-plate")
        inspectPreviewControl(element("preview.plate.1"))
        try exposeHorizontal("preview.plate.\(plateCount)", direction: .left)
        capture("plates-06-preview-last-plate")
        inspectPreviewControl(element("preview.plate.\(plateCount)"))
        // Slice all remains available beside the navigation, without invoking it.
        try exposeHorizontal("preview.slice-all", direction: .left)
        capture("plates-07-preview-slice-all")
        inspectPreviewControl(element("preview.slice-all"))
        try require(app.sliders["preview.layer"].value as? String == originalLayer,
                    "Inspecting navigation leaves the selected layer unchanged")

        // Same twelve plates in the narrower real Preview layout. Only the
        // project panel is toggled; no plate, Slice all, Print or Export is tapped.
        let originalMoves = app.sliders["preview.moves"].value as? String
        let originalViewport = element("3D toolpath preview").value as? String
        let slicedCubeLabel = element("preview.plate.1").label
        try require(element("sidebar.toggle").value as? String == "Hidden",
                    "The isolated Preview starts with its project panel hidden")
        try tap("sidebar.toggle")
        try wait("Preview project panel is shown") {
            self.element("sidebar.toggle").value as? String == "Shown"
        }
        capture("plates-07a-preview-sidebar-visible")
        inspectPreviewRow(count: plateCount)
        let rightFrames = ["preview.layer.up", "preview.layer.down", "preview.layer.badge"].map { element($0) }.filter(\.exists).map(\.frame)
        let rightEdge = rightFrames.map(\.minX).min() ?? element("3D toolpath preview").frame.maxX
        let available = rightEdge - element("preview.result").frame.maxX - 14
        let previewContentWidth = (1...plateCount).reduce(CGFloat.zero) {
            $0 + element("preview.plate.\($1)").frame.width
        } + element("preview.slice-all").frame.width
        let overflow = XCTAttachment(string: "Prepare content=\(prepareContentWidth) viewport=\(strip.frame.width)\nPreview content=\(previewContentWidth) available=\(available)")
        overflow.name = "plates-measured-overflow"; overflow.lifetime = .keepAlways; add(overflow)
        try require(previewContentWidth > available + 1,
                    "Twelve actual plate buttons must exceed the sidebar-visible Preview span")
        for (id, marker) in [("preview.plate.1", "first"), ("preview.plate.\(plateCount)", "last"),
                             ("preview.slice-all", "slice-all")] {
            try exposeHorizontal(id, direction: id == "preview.plate.1" ? .right : .left)
            capture("plates-07b-preview-sidebar-" + marker)
            inspectPreviewControl(element(id))
        }
        for number in 2...plateCount {
            let empty = element("preview.plate.\(number)")
            try require(empty.exists && !empty.isEnabled && empty.label.contains(names[number - 1]),
                        "Showing the project panel leaves empty plate \(number) disabled and named")
        }
        try require(element("preview.result").exists && app.sliders["preview.layer"].isEnabled
                    && element("preview.plate.1").isSelected
                    && element("preview.plate.1").label == slicedCubeLabel,
                    "The same named cube plate remains the selected sliced result")
        try require(app.sliders["preview.layer"].value as? String == originalLayer
                    && app.sliders["preview.moves"].value as? String == originalMoves
                    && element("3D toolpath preview").value as? String == originalViewport,
                    "Showing and inspecting the project panel preserves layer and move position")
        try require(!element("preview.slice-all").isEnabled,
                    "One nonempty plate does not enable Slice all")
        try tap("sidebar.toggle")
        try wait("Preview project panel is hidden again") {
            self.element("sidebar.toggle").value as? String == "Hidden"
        }
        capture("plates-07c-preview-sidebar-hidden-restored")
        try require(element("preview.result").exists && element("preview.plate.1").isSelected
                    && element("preview.plate.1").label == slicedCubeLabel
                    && app.sliders["preview.layer"].value as? String == originalLayer
                    && app.sliders["preview.moves"].value as? String == originalMoves,
                    "Closing the project panel retains the cube slice and playback position")

        try tap("workspace.prepare")
        try wait("Prepare restores the plate strip") { self.element("plate.chip.1").exists }
        try exposeHorizontal("plate.chip.1", direction: .right)
        capture("plates-08-returned-to-prepare")
        try require(element("plate.chip.1").isSelected, "Navigation preserves the cube's current plate")
        for number in 1...plateCount {
            try require(element("plate.chip.\(number)").label.contains(names[number - 1]),
                        "Preview navigation cannot rename or remove plate \(number)")
        }
        // Setup edits live only in the UUID test project. Do not guess an Undo
        // count, delete plates or modify the user's project to clean up this test.
        reportLayoutIssues()
        #endif
    }

    func testExactTransformsAtLargestTextKeepFieldsAndQuarterTurnsReachableAndDiscardDrafts() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator transform capture only.")
        #else
        try begin(seconds: 540, largestText: true)
        let originalUndo = element("document.undo").isEnabled
        let originalRedo = element("document.redo").isEnabled
        let fieldsByTool: [(String, [String], String, String)] = [
            ("move", ["transform.position.x", "transform.position.y", "transform.position.z"], "transform.position.x", "130"),
            ("rotate", ["transform.rotation.x", "transform.rotation.y", "transform.rotation.z"], "transform.rotation.x", "20"),
            ("scale", ["transform.scale.uniform", "placement.size.x", "placement.size.y", "placement.size.z"], "transform.scale.uniform", "120")
        ]

        let actionsByTool: [String: [(String, String)]] = [
            "move": [("placement.dropToBed", "Drop to bed"), ("placement.center", "Center on plate")],
            "rotate": [("placement.rotation.reset", "Reset to zero"), ("placement.rotation.revert", "Back to opening rotation")],
            "scale": [("placement.scale.reset", "Reset scale"), ("placement.fitToPlate", "Scale to fit plate")]
        ]

        for (tool, ids, draftID, draftValue) in fieldsByTool {
            try openExact(tool)
            capture("exact-ax5-\(tool)-01-open")
            inspectSheetNavigation()
            var originals: [String: String] = [:]
            for id in ids {
                let control = try exposeSheetControl(id)
                capture("exact-ax5-\(tool)-field-" + id.replacingOccurrences(of: ".", with: "-"))
                inspectSheetControl(control)
                originals[id] = control.value as? String ?? ""
            }
            if tool == "rotate" {
                for axis in ["x", "y", "z"] {
                    let minus = try exposeSheetControl("placement.rotate.\(axis).minus90")
                    capture("exact-ax5-quarter-turn-\(axis)-minus")
                    inspectSheetControl(minus)
                    let plus = try exposeSheetControl("placement.rotate.\(axis).plus90")
                    capture("exact-ax5-quarter-turn-\(axis)-plus")
                    inspectSheetControl(plus)
                    try inspectQuarterTurnPair(axis: axis)
                }
                inspectQuarterTurnRows()
                // These are immediate engine actions, unlike text drafts. Inspect
                // their complete hit targets and labels; deliberately do not tap.
            }

            // Disabled placement actions still need their complete visible names.
            // Do not invoke these immediate engine operations during a layout audit.
            let actions = actionsByTool[tool] ?? []
            for (identifier, title) in actions {
                let action = try exposeSheetControl(identifier)
                capture("exact-ax5-\(tool)-action-" + identifier.replacingOccurrences(of: ".", with: "-"))
                inspectSheetControl(action)
                check(action.label == title, "\(identifier) preserves its full accessible name")
                try inspectTransformTitle(action, identifier: identifier, expected: title, singleLine: false)
            }
            if actions.count == 2 {
                let first = element(actions[0].0).frame
                let second = element(actions[1].0).frame
                check(second.minY >= first.maxY + 11, "Largest-text \(tool) actions have separate rows with a 12-point gap")
                check(abs(first.minX - second.minX) <= 1 && abs(first.width - second.width) <= 1,
                      "Largest-text \(tool) actions share the full available width")
            }

            let field = try exposeSheetControl(draftID)
            try require(field.isHittable, "The draft field is reachable before typing")
            field.tap()
            let old = field.value as? String ?? ""
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count + 2) + draftValue)
            try wait("The exact \(tool) draft contains the replacement") { field.value as? String == draftValue }
            capture("exact-ax5-\(tool)-02-draft")
            if element("numeric.done").exists && element("numeric.done").isHittable { try tap("numeric.done") }
            try tapSheetCancel()
            try wait("Discard protects the \(tool) draft") { self.app.alerts["Discard transform changes?"].exists }
            capture("exact-ax5-\(tool)-03-discard-confirmation")
            app.alerts["Discard transform changes?"].buttons["Discard changes"].tap()
            try wait("Discard closes the transform sheet") { !self.element("transform.apply").exists }

            try openExact(tool)
            for id in ids {
                try wait("Discard restores \(id)") { self.element(id).value as? String == originals[id] }
            }
            capture("exact-ax5-\(tool)-04-restored")
            try require(!element("transform.apply").isEnabled, "Reopened \(tool) has no pending edit")
            try tapSheetCancel()
            try wait("The unchanged transform closes without another question") { !self.element("transform.apply").exists }
            try require(!app.alerts.firstMatch.exists, "No discard alert remains")
            try require(element("document.undo").isEnabled == originalUndo && element("document.redo").isEnabled == originalRedo,
                        "Cancelled \(tool) drafts preserve engine undo/redo state")
        }
        capture("exact-ax5-final-unchanged-prepare")
        reportLayoutIssues()
        #endif
    }

    private func begin(seconds: TimeInterval, largestText: Bool) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Use the isolated capture runner")
        continueAfterFailure = false
        deadline = ProcessInfo.processInfo.systemUptime + seconds
        layoutIssues = []
        app = XCUIApplication()
        app.launchEnvironment = [
            "STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube",
            "STUDIO_UI_TEST_CUBE_SIZE": "20",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected",
            "STUDIO_UI_TEST_APPEARANCE": largestText ? "Light" : "Dark",
            "STUDIO_UI_TEST_DEVICE_FIXTURE": "",
            "STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "",
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
            "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0"
        ]
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let launched = app!
        addTeardownBlock { @MainActor in launched.terminate() }
        try wait("The isolated cube and controls finish loading", timeout: 120) {
            self.element("selection.more").exists && self.element("slice.plate").isEnabled
        }
        try require(app.frame.width > app.frame.height, "Capture in landscape")
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func wait(_ reason: String, timeout: TimeInterval = 15, _ condition: @escaping () -> Bool) throws {
        let remaining = min(timeout, deadline - ProcessInfo.processInfo.systemUptime)
        try require(remaining > 0, "Capture journey exceeded its wall-clock budget")
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)], timeout: remaining)
        try require(result == .completed, reason)
    }

    private func require(_ condition: Bool, _ reason: String) throws {
        guard condition else {
            capture("workspace-stress-prerequisite-failed")
            XCTFail(reason)
            throw CaptureFailure.prerequisite(reason)
        }
    }

    private func tap(_ id: String) throws {
        let target = element(id)
        try wait("Reach \(id)") { target.exists && target.isEnabled && target.isHittable }
        target.tap()
    }

    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-tree"; tree.lifetime = .keepAlways; add(tree)
        try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
        // Existing full-screen watcher consumes the same marker convention.
        Thread.sleep(forTimeInterval: 3)
    }

    private enum HorizontalDirection { case left, right }
    private func exposeHorizontal(_ id: String, direction: HorizontalDirection) throws {
        let target = element(id)
        try wait("Find \(id)") { target.exists }
        for _ in 0..<12 {
            let containers = app.scrollViews.allElementsBoundByIndex.filter {
                $0.descendants(matching: .any).matching(identifier: id).firstMatch.exists && $0.frame.height < 120
            }
            guard let scroll = containers.min(by: { $0.frame.height < $1.frame.height }) else { return }
            let viewport = scroll.frame.intersection(app.frame)
            if viewport.insetBy(dx: -1, dy: -1).contains(target.frame) { return }
            try require(ProcessInfo.processInfo.systemUptime < deadline, "Horizontal reveal stays bounded")
            if direction == .right { scroll.swipeRight(velocity: .slow) } else { scroll.swipeLeft(velocity: .slow) }
        }
        // The caller captures before reporting a geometry failure. Do not turn
        // missing scrollability into a screenshot-free prerequisite failure.
    }

    private func renamePlate(_ number: Int, to name: String) throws {
        try exposeHorizontal("plate.menu.\(number)", direction: .left)
        try tap("plate.menu.\(number)")
        let rename = app.buttons["Rename plate…"].firstMatch
        try wait("The actual plate actions menu contains Rename") { rename.exists && rename.isHittable }
        rename.tap()
        let alert = app.alerts["Rename plate"]
        try wait("The native plate rename alert opens") { alert.exists && alert.textFields.firstMatch.exists }
        let field = alert.textFields.firstMatch
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: (field.value as? String ?? "").count + 2) + name)
        alert.buttons["Rename"].tap()
        try wait("Plate \(number) retains its full name") { self.element("plate.chip.\(number)").label.contains(name) && !alert.exists }
        try wait("The plate operation settles") { self.element("plate.add").isEnabled }
    }

    private func inspectPreparePlate(_ number: Int, expectedName: String) {
        let canvas = element("canvas").frame
        let chip = element("plate.chip.\(number)")
        let menu = element("plate.menu.\(number)")
        check(chip.label.contains(expectedName), "Prepare preserves the full name of plate \(number)")
        for target in [chip, menu] {
            check(canvas.insetBy(dx: -1, dy: -1).contains(target.frame), "\(target.identifier) stays fully inside the canvas: \(target.frame)")
            check(target.frame.height >= 43.5 && target.frame.width >= 43.5, "\(target.identifier) retains a 44-point target")
        }
        let scrolls = app.scrollViews.allElementsBoundByIndex.filter {
            $0.descendants(matching: .any).matching(identifier: chip.identifier).firstMatch.exists && $0.frame.height < 120
        }
        if let strip = scrolls.min(by: { $0.frame.height < $1.frame.height }) {
            check(canvas.insetBy(dx: -1, dy: -1).contains(strip.frame), "The named-plate strip stays inside the canvas")
            check(strip.frame.insetBy(dx: -1, dy: -1).contains(chip.frame), "The current plate is fully exposed in its scrolling strip")
            check(strip.frame.insetBy(dx: -1, dy: -1).contains(menu.frame), "The current plate's actions remain fully exposed")
        }
    }

    private func inspectPreviewRow(count: Int = 8) {
        let controls = (1...count).map { element("preview.plate.\($0)") } + [element("preview.slice-all")]
        for control in controls where control.isHittable { inspectPreviewControl(control) }
    }

    private func inspectPreviewControl(_ control: XCUIElement) {
        let legend = element("preview.result").frame
        let moves = element("preview.moves.panel").frame
        let rightFrames = ["preview.layer.up", "preview.layer.down", "preview.layer.badge"].map { element($0) }.filter(\.exists).map(\.frame)
        let rightEdge = rightFrames.map(\.minX).min() ?? element("3D toolpath preview").frame.maxX
        let frame = control.frame
        check(frame.height >= 43.5 && frame.width >= 43.5, "\(control.identifier) keeps a 44-point target")
        check(frame.minX >= legend.maxX + 7 && frame.maxX <= rightEdge - 7,
              "\(control.identifier) fits between legend and layer controls: \(frame)")
        check(frame.maxY <= moves.minY - 3, "\(control.identifier) stays above the move slider")
        check(element("3D toolpath preview").frame.insetBy(dx: -1, dy: -1).contains(frame), "\(control.identifier) is inside Preview")
    }

    private func openExact(_ tool: String) throws {
        try tap("selection.more")
        let exact = app.buttons["Exact position & size…"].firstMatch
        try wait("The object menu contains Exact position and size") { exact.exists }
        for _ in 0..<6 where !exact.isHittable || !app.frame.contains(exact.frame) {
            let menu = app.collectionViews.containing(.button, identifier: "Exact position & size…").firstMatch
            try require(menu.exists, "Find the actual object popup before scrolling")
            let visible = menu.frame.intersection(app.frame)
            let bottom = min(visible.maxY, element("selection.more").frame.minY - 4)
            try require(bottom - visible.minY > 90, "The object popup has a visible scroll area")
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: visible.midX, dy: bottom - 28))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: visible.midX, dy: max(visible.minY + 28, bottom - 240))),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        try require(exact.isHittable, "Exact position and size is reachable")
        exact.tap()
        try wait("The actual transform sheet opens") { self.element("transform.apply").exists }
        let selector = try exposeSheetControl("transform.tool." + tool)
        try require(selector.isHittable, "The \(tool) tab can be selected")
        selector.tap()
        try require(!element("transform.apply").isEnabled, "Opening \(tool) alone is not an edit")
    }

    private func sheetScroll() throws -> XCUIElement {
        let navigation = app.navigationBars["Position & size"]
        try require(navigation.exists, "Identify the presented transform sheet")
        let choices = app.scrollViews.allElementsBoundByIndex.filter {
            $0.frame.height > 100 && abs($0.frame.minX - navigation.frame.minX) < 32 && abs($0.frame.width - navigation.frame.width) < 64
        }
        guard let scroll = choices.min(by: { $0.frame.height < $1.frame.height }) else {
            try require(false, "Find the transform sheet's own scroll view, never the background canvas")
            throw CaptureFailure.prerequisite("transform scroll view")
        }
        return scroll
    }

    private func visibleSheetRect(_ scroll: XCUIElement) -> CGRect {
        var rect = scroll.frame.intersection(app.frame).insetBy(dx: 2, dy: 2)
        let top = max(rect.minY, app.navigationBars["Position & size"].frame.maxY + 2)
        rect = CGRect(x: rect.minX, y: top, width: rect.width, height: max(0, rect.maxY - top))
        let occluders = app.keyboards.allElementsBoundByIndex + [element("numeric.keypad")]
        for blocker in occluders where blocker.exists && blocker.frame.intersects(rect) {
            rect.size.height = max(0, min(rect.maxY, blocker.frame.minY - 2) - rect.minY)
        }
        return rect
    }

    private func exposeSheetControl(_ id: String) throws -> XCUIElement {
        let target = element(id)
        let scroll = try sheetScroll()
        for _ in 0..<12 {
            let visible = visibleSheetRect(scroll)
            try require(visible.width > 60 && visible.height > 70, "The transform sheet has a usable visible scroll area")
            if target.exists && visible.insetBy(dx: -1, dy: -1).contains(target.frame) && target.isHittable { return target }
            // Horizontal overflow is the defect being measured; vertical swipes
            // cannot repair it. Return so pixels are captured before assertions.
            if target.exists && (target.frame.minX < visible.minX - 2 || target.frame.maxX > visible.maxX + 2) { return target }
            try require(ProcessInfo.processInfo.systemUptime < deadline, "Sheet reveal stays bounded")
            let up = !target.exists || target.frame.midY >= visible.midY
            let distance = min(visible.height * 0.6, 280)
            let startY = visible.midY + (up ? distance / 2 : -distance / 2)
            let origin = app.coordinate(withNormalizedOffset: .zero)
            // A fresh point in the sheet's empty leading inset; never over a value.
            origin.withOffset(CGVector(dx: visible.minX + 8, dy: startY))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: visible.minX + 8, dy: startY + (up ? -distance : distance))),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        return target
    }

    private func inspectSheetNavigation() {
        for target in [element("transform.apply"), app.navigationBars["Position & size"].buttons["Cancel"]] {
            check(target.exists && target.isHittable && app.frame.contains(target.frame), "\(target.identifier) stays visible in the sheet toolbar")
        }
    }

    private func inspectSheetControl(_ target: XCUIElement) {
        guard let scroll = try? sheetScroll() else { return }
        check(target.exists, "The expected transform control exists")
        check(visibleSheetRect(scroll).insetBy(dx: -1, dy: -1).contains(target.frame), "\(target.identifier) fits fully within the visible sheet: \(target.frame)")
        check(target.isHittable, "\(target.identifier) is reachable at largest text")
        check(target.frame.height >= 43.5 && target.frame.width >= 43.5, "\(target.identifier) retains a 44-point target")
    }

    private struct TransformTitleObservation {
        let button: XCUIElementSnapshot
        let title: XCUIElementSnapshot?
    }

    private func transformTitleTree(_ node: XCUIElementSnapshot) -> [String: Any] {
        // Preserve every captured descendant's public attributes, including
        // unexpected wrappers/identifiers. This is the same tree we inspect.
        ["type": String(describing: node.elementType), "identifier": node.identifier,
         "label": node.label, "frame": String(describing: node.frame),
         "enabled": node.isEnabled, "selected": node.isSelected,
         "children": node.children.map { transformTitleTree($0) }]
    }

    private func observeTransformTitle(_ button: XCUIElement, identifier: String,
                                       expected: String, allowFlattenedQuarterTurn: Bool) throws -> TransformTitleObservation? {
        // One public snapshot; no extra wait/retry allowance. A title and its
        // owner frame always come from the same immutable accessibility tree.
        try require(ProcessInfo.processInfo.systemUptime < deadline,
                    "Transform title observation stays inside the original journey budget")
        var evidence: [String: Any] = ["identifier": identifier, "titleIdentifier": identifier + ".title",
                                      "expectedVisualText": expected]
        var observation: TransformTitleObservation?
        do {
            let snapshot = try button.snapshot()
            var matches: [XCUIElementSnapshot] = []
            func visit(_ node: XCUIElementSnapshot) {
                if node.elementType == .staticText && node.identifier == identifier + ".title" {
                    matches.append(node)
                }
                node.children.forEach(visit)
            }
            snapshot.children.forEach(visit)
            evidence["tree"] = transformTitleTree(snapshot)
            evidence["matchingTitleCount"] = matches.count
            evidence["requiresFullFrameGlyphReview"] = matches.isEmpty && allowFlattenedQuarterTurn
            if snapshot.elementType == .button, snapshot.identifier == identifier,
               matches.count == 1 || (matches.isEmpty && allowFlattenedQuarterTurn) {
                observation = TransformTitleObservation(button: snapshot, title: matches.first)
            }
        } catch { evidence["snapshotError"] = String(describing: error) }
        try require(ProcessInfo.processInfo.systemUptime < deadline,
                    "Transform title snapshot finishes inside the original journey budget")
        evidence["resolved"] = observation != nil
        let data = try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(string: String(decoding: data, as: UTF8.self))
        attachment.name = identifier + "-coherent-title-observation"
        attachment.lifetime = .keepAlways; add(attachment)
        if observation?.title == nil {
            // Supplemental full tree is diagnostic, never mixed into geometry.
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = identifier + "-title-missing-full-tree"
            tree.lifetime = .keepAlways; add(tree)
        }
        return observation
    }

    private func inspectTransformTitle(_ button: XCUIElement, identifier: String, expected: String, singleLine: Bool) throws {
        let quarterIDs = Set(["x", "y", "z"].flatMap { axis in
            ["placement.rotate.\(axis).minus90", "placement.rotate.\(axis).plus90"]
        })
        let flattenedQuarterTurn = singleLine && quarterIDs.contains(identifier)
            && expected == (identifier.hasSuffix(".minus90") ? "−90°" : "+90°")
        let observation = try observeTransformTitle(button, identifier: identifier, expected: expected,
                                                    allowFlattenedQuarterTurn: flattenedQuarterTurn)
        check(observation != nil, "\(identifier) exposes its exact button and unambiguous title observation")
        guard let observation else { return }
        let buttonFrame = observation.button.frame
        let title = observation.title
        if let title {
            check(title.label == expected, "\(identifier) displays the exact full title")
            check(buttonFrame.insetBy(dx: -1, dy: -1).contains(title.frame),
                  "\(identifier) contains its complete visible title")
        } else {
            // Only the six source-confirmed signed Text buttons may be merged
            // into their spoken AX button. Label actions still require Text.
            check(flattenedQuarterTurn, "Only signed quarter-turn buttons use complete-target glyph geometry")
            let axis = identifier.split(separator: ".")[2].uppercased()
            let direction = identifier.hasSuffix(".minus90") ? "minus" : "plus"
            check(observation.button.label == "Rotate \(direction) 90 degrees about \(axis)",
                  "The coherent signed turn retains its exact spoken direction and axis")
        }
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        // studioFont(.body/.rowLabel) uses @ScaledMetric(15, relativeTo: .subheadline).
        let size = UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 15, compatibleWith: traits)
        let font = singleLine ? UIFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
            : UIFont.systemFont(ofSize: size, weight: .semibold)
        if singleLine {
            let required = (expected as NSString).size(withAttributes: [.font: font])
            check(buttonFrame.width + 1 >= ceil(required.width) + 24,
                  "\(identifier) retains the full title and both 12-point insets")
            if let title {
                check(title.frame.width + 1 >= ceil(required.width), "\(identifier) fits every signed degree glyph on one line")
                check(title.frame.height <= ceil(font.lineHeight) + 2, "\(identifier) does not wrap its quarter-turn label")
            } else {
                // turnButton has fixed-size one-line Text, horizontal padding
                // only, and minHeight 44. Verify that complete target's height
                // fits one scaled line without room for a wrapped second line.
                let expectedHeight = max(44, ceil(font.lineHeight))
                check(buttonFrame.height + 1 >= expectedHeight,
                      "\(identifier) fits the full signed line inside its target")
                check(buttonFrame.height <= expectedHeight + 2,
                      "\(identifier) retains the source-confirmed single-line target height")
                // Geometry cannot read a glyph. Acceptance also requires the
                // existing full-screen axis ± captures to show exactly expected.
            }
        } else if let title {
            let required = (expected as NSString).boundingRect(
                with: CGSize(width: title.frame.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil)
            check(title.frame.height + 2 >= ceil(required.height),
                  "\(identifier) grows enough to show its complete scaled action title")
        }
    }

    private func inspectQuarterTurnPair(axis: String) throws {
        let minus = element("placement.rotate.\(axis).minus90")
        let plus = element("placement.rotate.\(axis).plus90")
        check(minus.label == "Rotate minus 90 degrees about \(axis.uppercased())", "The minus turn retains its spoken direction and axis")
        check(plus.label == "Rotate plus 90 degrees about \(axis.uppercased())", "The plus turn retains its spoken direction and axis")
        try inspectTransformTitle(minus, identifier: "placement.rotate.\(axis).minus90", expected: "−90°", singleLine: true)
        try inspectTransformTitle(plus, identifier: "placement.rotate.\(axis).plus90", expected: "+90°", singleLine: true)
        check(abs(minus.frame.midY - plus.frame.midY) <= 1, "The \(axis.uppercased()) quarter turns share one row")
        check(plus.frame.minX >= minus.frame.maxX + 7, "The \(axis.uppercased()) signed turn targets have an 8-point gap")
    }

    private func inspectQuarterTurnRows() {
        let rows = ["x", "y", "z"].map { axis in
            element("placement.rotate.\(axis).minus90").frame.union(element("placement.rotate.\(axis).plus90").frame)
        }
        for index in 1..<rows.count {
            check(rows[index].minY >= rows[index - 1].maxY + 15,
                  "Largest-text quarter turns have distinct axis rows with a 16-point gap")
        }
    }

    private func tapSheetCancel() throws {
        let cancel = app.navigationBars["Position & size"].buttons["Cancel"]
        try wait("The transform sheet's Cancel is reachable") { cancel.exists && cancel.isHittable }
        cancel.tap()
    }

    private func check(_ condition: Bool, _ message: String) { if !condition { layoutIssues.append(message) } }
    private func reportLayoutIssues() {
        let attachment = XCTAttachment(string: layoutIssues.isEmpty ? "No observed workspace bounds failures." : layoutIssues.joined(separator: "\n"))
        attachment.name = "workspace-stress-layout-findings"; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertTrue(layoutIssues.isEmpty, layoutIssues.joined(separator: "\n"))
    }
}

@MainActor final class StudioPlateRenameControlledInputUITests: XCTestCase {
    private var app: XCUIApplication!
    private var started: TimeInterval = 0
    private var deadline: TimeInterval = 0
    private var timing: [[String: Any]] = []
    private enum Failure: Error { case stopped(String) }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var timingURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("controlled-rename-timing.json")
    }

    func testSixConsecutivePlateRenameAlertsKeepNativeInputResponsive() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator plate-rename experiment only.")
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Use the isolated runner")
        continueAfterFailure = false
        executionTimeAllowance = 540 // E2's meaningful journey cap; never extend it for idle waits.
        started = now; deadline = started + 540
        app = XCUIApplication()
        app.launchEnvironment = [
            "STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube",
            "STUDIO_UI_TEST_CUBE_SIZE": "20",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected",
            "STUDIO_UI_TEST_APPEARANCE": "Dark",
            "STUDIO_UI_TEST_DEVICE_FIXTURE": "",
            "STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "",
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
            "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0"
        ]
        let launched = app!
        addTeardownBlock { @MainActor in
            let evidence = XCTAttachment(string: String(data: (try? JSONSerialization.data(withJSONObject: self.timing,
                options: [.prettyPrinted, .sortedKeys])) ?? Data(), encoding: .utf8) ?? "[]")
            evidence.name = "controlled-rename-timing"; evidence.lifetime = .keepAlways; self.add(evidence)
            launched.terminate()
        }
        try measured("launch.orientation") { XCUIDevice.shared.orientation = .landscapeLeft }
        try measured("launch.application") { app.launch() }
        try wait("launch.ready", timeout: 60) {
            self.element("selection.more").exists && self.element("slice.plate").isEnabled
        }
        try measured("launch.fixture") {
            try require(app.frame.width > app.frame.height, "Use landscape")
            try require((element("3D build plate").value as? String ?? "").hasPrefix("1 object"), "Start with one real cube")
        }

        let names = (1...6).map { String(format: "%02d", $0) + " Long named calibration plate" }
        try tap("plate.add")
        try wait("plate.2.created") { self.element("plate.chip.2").exists }
        try renamePlate(2, to: names[1], cycle: 1)
        try reveal("plate.chip.1", right: true)
        try tap("plate.chip.1")
        try renamePlate(1, to: names[0], cycle: 2)
        for number in 3...6 {
            try tap("plate.add")
            try wait("plate.\(number).created") { self.element("plate.chip.\(number)").exists }
            try renamePlate(number, to: names[number - 1], cycle: number)
        }
        try checkNames(names, sixthIsDefault: false)

        // One final rename is one engine Undo step; no extra rename alerts are opened.
        try wait("undo.rename.available") {
            self.element("document.undo").isEnabled && self.element("document.undo").label == "Undo Rename Plate"
        }
        try tap("document.undo")
        try wait("undo.rename.restored") {
            self.element("plate.chip.6").label == "Plate 6, empty" &&
                self.element("document.redo").isEnabled && self.element("document.redo").label == "Redo Rename Plate" &&
                self.element("document.undo").label == "Undo Add Plate"
        }
        try checkNames(names, sixthIsDefault: true)
        try tap("document.redo")
        try wait("redo.rename.restored") { self.element("plate.chip.6").label == names[5] + ", empty" }
        try checkNames(names, sixthIsDefault: false)
        try capture("six-renames-final-redone")
        record("complete", phase: "end")
        #endif
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func renamePlate(_ number: Int, to name: String, cycle: Int) throws {
        let step = "cycle.\(cycle).plate.\(number)"
        try revealCurrentPlate(number, step: step + ".before-menu")
        try tap("plate.menu.\(number)")
        let menuRename = app.buttons["Rename plate…"].firstMatch
        try wait(step + ".menu.ready") { menuRename.exists && menuRename.isEnabled && menuRename.isHittable }
        try measured(step + ".menu.Rename.tap") { menuRename.tap() }
        let alert = app.alerts["Rename plate"]
        let field = alert.textFields.firstMatch
        try wait(step + ".alert.ready") {
            alert.exists && field.exists && alert.buttons["Rename"].isEnabled && alert.buttons["Cancel"].isEnabled
        }
        try measured(step + ".field.tap") { field.tap() }
        // Keep E2's exact batching: one call containing old-value count + 2
        // Delete keys followed by the complete name; no Return or extra tap.
        let old = try measured(step + ".field.oldValue") { field.value as? String ?? "" }
        let input = String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count + 2) + name
        try capture(step + ".before-typeText")
        try measured(step + ".typeText") { field.typeText(input) }
        try capture(step + ".after-typeText")
        try measured(step + ".typed.readback") {
            try require(field.value as? String == name, "Exact native text after cycle \(cycle)")
            try require(alert.buttons["Rename"].isEnabled && alert.buttons["Cancel"].isEnabled,
                        "Rename and Cancel remain available")
        }
        try capture(step + ".before-Rename")
        try measured(step + ".Rename.tap") { alert.buttons["Rename"].tap() }
        try capture(step + ".after-Rename")
        try wait(step + ".committed.readback") {
            !alert.exists && self.element("plate.chip.\(number)").label == self.plateLabel(number, name: name) &&
                self.element("document.undo").label == "Undo Rename Plate"
        }
        try wait(step + ".controls.ready") { self.element("plate.add").isEnabled }
        // A long name can change strip geometry without changing active plate.
        // Keep the unadjusted after-Rename capture above, then reveal both real
        // controls before continuing. This is independent of input-idle timing.
        try revealCurrentPlate(number, step: step + ".after-rename")
        if cycle == 4 { try capture(step + ".fourth-rename-fully-revealed") }
    }

    private func revealCurrentPlate(_ number: Int, step: String) throws {
        let chip = element("plate.chip.\(number)"), menu = element("plate.menu.\(number)")
        try wait(step + ".present") { chip.exists && menu.exists && chip.isSelected }
        for attempt in 0..<12 {
            let state: (scroll: XCUIElement, fullyVisible: Bool, towardRight: Bool) = try measured(step + ".\(attempt).bounds") {
                let containers = app.scrollViews.allElementsBoundByIndex.filter {
                    $0.descendants(matching: .any).matching(identifier: chip.identifier).firstMatch.exists && $0.frame.height < 120
                }
                guard let scroll = containers.min(by: { $0.frame.height < $1.frame.height }) else {
                    try require(false, "The actual plate strip must be observable")
                    throw Failure.stopped("Missing plate strip")
                }
                let viewport = scroll.frame.intersection(app.frame).intersection(element("canvas").frame)
                let controls = chip.frame.union(menu.frame)
                let visible = viewport.insetBy(dx: -1, dy: -1).contains(controls) && chip.isHittable && menu.isHittable
                return (scroll, visible, controls.minX < viewport.minX - 1)
            }
            if state.fullyVisible { return }
            try measured(step + ".\(attempt).scroll") {
                if state.towardRight { state.scroll.swipeRight(velocity: .slow) }
                else { state.scroll.swipeLeft(velocity: .slow) }
            }
        }
        try require(false, "Current plate \(number) chip and actions must be fully inside the visible strip and canvas")
    }

    private func plateLabel(_ number: Int, name: String) -> String {
        name + (number == 1 ? ", 1 objects" : ", empty") // Exact existing source accessibility labels.
    }

    private func checkNames(_ names: [String], sixthIsDefault: Bool) throws {
        try measured("readback.all-six.\(sixthIsDefault ? "undone" : "named")") {
            try require(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "plate.chip.")).count == 6,
                        "Exactly six real plate chips remain")
            for number in 1...6 {
                let name = number == 6 && sixthIsDefault ? "Plate 6" : names[number - 1]
                try require(element("plate.chip.\(number)").label == plateLabel(number, name: name),
                            "Plate \(number) retains its exact complete name and object count")
            }
            try require((element("3D build plate").value as? String ?? "").hasPrefix("1 object"), "The cube count remains one")
        }
    }

    private func tap(_ id: String) throws {
        let target = element(id)
        try wait("ready." + id) { target.exists && target.isEnabled && target.isHittable }
        try measured("tap." + id) { target.tap() }
    }

    private func reveal(_ id: String, right: Bool) throws {
        let target = element(id)
        try wait("find." + id) { target.exists }
        for attempt in 0..<12 { // Same maximum and direction as the existing E2 reveal helper.
            let scroll: XCUIElement? = try measured("reveal.\(id).\(attempt).inspect") {
                let candidates = app.scrollViews.allElementsBoundByIndex.filter {
                    $0.descendants(matching: .any).matching(identifier: id).firstMatch.exists && $0.frame.height < 120
                }
                guard let container = candidates.min(by: { $0.frame.height < $1.frame.height }) else { return nil }
                return container.frame.intersection(app.frame).insetBy(dx: -1, dy: -1).contains(target.frame) ? nil : container
            }
            guard let scroll else { return } // tap() still requires actual enabled/hittable reachability.
            try measured("reveal.\(id).\(attempt).swipe") {
                if right { scroll.swipeRight(velocity: .slow) } else { scroll.swipeLeft(velocity: .slow) }
            }
        }
    }

    private func wait(_ step: String, timeout: TimeInterval = 15, _ condition: @escaping () -> Bool) throws {
        try measured("wait." + step) {
            let remaining = min(timeout, deadline - now)
            try require(remaining > 0, "540-second total budget exceeded")
            let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)],
                                       timeout: remaining)
            try require(result == .completed, step)
        }
    }

    private func capture(_ step: String) throws {
        // The external full-frame watcher accepts only these safe marker characters.
        // Emit once per explicit checkpoint, never for every timed query/action.
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let marker = String(step.replacingOccurrences(of: ".", with: "-").filter { allowed.contains($0) })
        if !marker.isEmpty {
            try? (marker + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                       atomically: true, encoding: .utf8)
        }
        // Captures are timed separately so their latency cannot be attributed to typeText/Rename.
        try measured(step + ".screenshot") {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = step; shot.lifetime = .keepAlways; add(shot)
        }
        try measured(step + ".tree") {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = step + "-tree"; tree.lifetime = .keepAlways; add(tree)
        }
    }

    private func measured<T>(_ step: String, _ action: () throws -> T) throws -> T {
        try require(now < deadline, "540-second total budget exceeded before " + step)
        record(step, phase: "begin") // Durable before a potentially blocking synchronous XCTest call.
        let actionStart = now
        let result: T
        do { result = try action() }
        catch { record(step, phase: "threw", elapsed: now - actionStart); throw error }
        let elapsed = now - actionStart
        record(step, phase: "end", elapsed: elapsed)
        // Do not issue another capture/query/tap after the first observed slow action.
        try require(elapsed < 60, "First observed action >=60 seconds: \(step), \(elapsed)s")
        try require(now < deadline, "540-second total budget exceeded after " + step)
        return result
    }

    private func record(_ step: String, phase: String, elapsed: TimeInterval? = nil) {
        var row: [String: Any] = ["step": step, "phase": phase, "secondsSinceStart": now - started]
        if let elapsed { row["elapsedSeconds"] = elapsed }
        timing.append(row)
        if let data = try? JSONSerialization.data(withJSONObject: timing, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: timingURL, options: .atomic)
        }
        print("CONTROLLED-RENAME \(step) \(phase) t=\(now - started) elapsed=\(elapsed.map { String($0) } ?? "-")")
    }

    private func require(_ condition: Bool, _ reason: String) throws {
        guard condition else { XCTFail(reason); throw Failure.stopped(reason) }
    }
}
