import XCTest

@MainActor final class StudioKeyboardTests: XCTestCase {
    private func launch(keyboardPolicy: String? = nil, focusTrace: Bool = false, offline: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        if offline { app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0" }
        if let keyboardPolicy { app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = keyboardPolicy }
        if focusTrace { app.launchEnvironment["STUDIO_UI_TEST_FOCUS_TRACE"] = "1" }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let ready = NSPredicate(format: "exists == true AND enabled == true")
        expectation(for: ready, evaluatedWith: app.buttons["document.actions"])
        waitForExpectations(timeout: 90)
        // Command tests establish keyboard event routing. The connected case
        // must inspect the first numeric tap before any synthetic keypress can
        // mask a missing physical-keyboard presence notification.
        if keyboardPolicy != "connected" {
            app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        }
        return app
    }

    private func selected(_ workspace: String, in app: XCUIApplication) {
        let button = app.buttons["workspace." + workspace]
        expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: button)
        waitForExpectations(timeout: 5)
    }

    /// Opens Position & size on Move; it needs a selected object.
    private func openMove(in app: XCUIApplication) {
        if !app.descendants(matching: .any)["selection.bar"].exists {
            let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'")).firstMatch
            if row.waitForExistence(timeout: 3) && row.isHittable {
                row.tap()
            } else {
                app.descendants(matching: .any)["canvas"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            }
            XCTAssertTrue(app.descendants(matching: .any)["selection.bar"].waitForExistence(timeout: 10))
        }
        // The numeric sheet is the object bar's … > Exact position & size…;
        // the toolbar's Move is a canvas tool now (no sheet).
        let more = app.descendants(matching: .any)["selection.more"]
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: more)
        waitForExpectations(timeout: 30)
        more.tap()
        let exact = app.buttons["Exact position & size…"]
        if exact.waitForExistence(timeout: 5) { exact.tap() } else { app.buttons["selection.exact"].tap() }
    }
    /// The Project menu's Export submenu. Menu items expose their labels, not
    /// their identifiers, on the iOS 27 runtime.
    private func openExportMenu(in app: XCUIApplication) -> XCUIElement {
        app.buttons["document.actions"].tap()
        let export = app.buttons["Export G-code…"]
        if !export.waitForExistence(timeout: 3) { app.studioDocumentExportSubmenu.tap() }
        XCTAssertTrue(export.waitForExistence(timeout: 10))
        return export
    }
    private func cancelFiles(in app: XCUIApplication) {
        // The Files picker can expose more than one Cancel (iOS 27).
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 15))
        cancel.tap()
        // The remote Files picker can still own keyboard events after its tap
        // reports idle. Wait for actual dismissal, without an arbitrary delay.
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 10))
        expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: app.buttons["document.actions"])
        waitForExpectations(timeout: 10)
    }

    func testConnectedKeyboardPolicyKeepsNumericPadHiddenAndPreservesEdits() {
        // Simulator injection covers connected-keyboard behavior deterministically;
        // attaching an actual Magic Keyboard remains a separate device check.
        let app = launch(keyboardPolicy: "connected")
        app.openAllSettingsSearch()
        let layer = app.textFields["settings.layer_height"]
        let initial = app.textFields["settings.initial_layer_print_height"]
        XCTAssertTrue(layer.waitForExistence(timeout: 10))
        layer.tap()
        XCTAssertFalse(app.otherElements["numeric.keypad"].exists, "A connected keyboard suppresses the touch pad immediately")
        app.typeKey("a", modifierFlags: .command)
        app.typeText("0.18")
        XCTAssertEqual(layer.value as? String, "0.18", "Hardware typing keeps focus on the selected numeric input")
        initial.tap()
        XCTAssertFalse(app.otherElements["numeric.keypad"].exists)
        app.typeKey("a", modifierFlags: .command)
        app.typeText("0.24")
        XCTAssertEqual(initial.value as? String, "0.24")
        XCTAssertEqual(layer.value as? String, "0.18", "Changing focus preserves the first field's draft")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertFalse(app.otherElements["numeric.keypad"].exists)
        let apply = app.buttons["settings.apply"]
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: apply)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(apply.isHittable)
        apply.tap()
        expectation(for: NSPredicate(format: "label == %@", "No changes"), evaluatedWith: app.staticTexts["settings.draft-status"])
        waitForExpectations(timeout: 30)
        XCTAssertEqual(layer.value as? String, "0.18")
        XCTAssertEqual(initial.value as? String, "0.24")
        XCTAssertFalse(app.otherElements["numeric.keypad"].exists)
    }

    func testWorkspaceCommandsBeforeFiles() {
        let app = launch()
        // Establish that accessibility selection reflects a real touch change.
        app.buttons["workspace.device"].tap()
        selected("device", in: app)
        XCTAssertTrue(app.buttons["Back to Prepare"].exists)
        app.typeKey("1", modifierFlags: .command)
        selected("prepare", in: app)
        XCTAssertFalse(app.buttons["Back to Prepare"].exists)
        app.typeKey("2", modifierFlags: .command)
        selected("preview", in: app)
        app.typeKey("3", modifierFlags: .command)
        selected("device", in: app)
    }

    func testCommandsAfterFilesAndDuringEditing() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline keyboard and export qualification is simulator only.")
        #endif
        let app = launch(offline: true)
        app.buttons["document.actions"].tap()
        app.buttons["Open sample project"].tap()
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: app.buttons["slice.plate"])
        waitForExpectations(timeout: 90)
        // Undo and Redo exist only in Prepare: read them before slicing.
        let undoBeforeInspection = app.buttons["document.undo"].isEnabled
        let redoBeforeInspection = app.buttons["document.redo"].isEnabled
        app.buttons["slice.plate"].tap()
        // Slicing opens Preview; the layer slider is an Other element on iOS 27.
        let layer = app.descendants(matching: .any)["preview.layer"]
        XCTAssertTrue(layer.waitForExistence(timeout: 180))
        let originalLayer = layer.value as? String
        XCTAssertNotNil(originalLayer)
        var export = openExportMenu(in: app)
        XCTAssertTrue(export.isEnabled && export.isHittable)
        export.tap()
        cancelFiles(in: app)
        app.typeKey("1", modifierFlags: .command)
        selected("prepare", in: app)
        openMove(in: app)
        let x = app.textFields["transform.position.x"]
        XCTAssertTrue(x.waitForExistence(timeout: 10))
        let originalPosition = ["x", "y", "z"].map { app.textFields["transform.position." + $0].value as? String }
        XCTAssertTrue(originalPosition.allSatisfy { $0 != nil })
        let transformApply = app.buttons["transform.apply"]
        XCTAssertFalse(transformApply.isEnabled, "Opening an unchanged Move sheet must not enable a transaction")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(x.waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Discard changes"].exists, "An untouched transform closes without discarding a draft")
        XCTAssertEqual(app.buttons["document.undo"].isEnabled, undoBeforeInspection)
        XCTAssertEqual(app.buttons["document.redo"].isEnabled, redoBeforeInspection)
        app.buttons["document.actions"].tap()
        let printPlate = app.buttons["Print plate…"]
        XCTAssertTrue(printPlate.waitForExistence(timeout: 5))
        XCTAssertTrue(printPlate.isEnabled, "Inspection preserves the existing action: Print plate…")
        export = app.buttons["Export G-code…"]
        if !export.waitForExistence(timeout: 2) { app.studioDocumentExportSubmenu.tap() }
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        XCTAssertTrue(export.isEnabled, "Inspection and Cancel preserve the already-generated G-code at the current revision")
        let sliced = app.buttons["Export plate sliced file…"]
        XCTAssertTrue(sliced.exists && sliced.isEnabled, "Inspection preserves the existing action: Export plate sliced file…")
        let sliceProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        sliceProof.name = "transform-untouched-current-slice-actions-preserved"
        sliceProof.lifetime = .keepAlways
        add(sliceProof)
        // Dismiss only the menu with a tap on the empty middle of the top bar,
        // outside the open Export submenu (a tap on the tabs can land on a
        // submenu item; a tap on the Project menu button reopens the menu).
        // Do not trigger Print plate or another export during this assertion.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.055)).tap()
        XCTAssertTrue(export.waitForNonExistence(timeout: 5))
        selected("prepare", in: app)
        openMove(in: app)
        XCTAssertTrue(x.waitForExistence(timeout: 10))
        XCTAssertEqual(["x", "y", "z"].map { app.textFields["transform.position." + $0].value as? String }, originalPosition,
                       "Reopening retains the exact displayed position")
        XCTAssertFalse(transformApply.isEnabled)
        x.tap()
        app.typeKey("a", modifierFlags: .command)
        x.typeText("130")
        XCTAssertEqual(x.value as? String, "130")
        XCTAssertTrue(transformApply.isEnabled, "A valid Move edit still permits the existing Apply action")
        app.typeKey("o", modifierFlags: .command)
        XCTAssertTrue(x.isHittable, "Open must not present Files over an editing sheet")
        app.typeKey("s", modifierFlags: .command)
        XCTAssertTrue(x.isHittable, "Save must not present Files over an editing sheet")
        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(x.exists, "Workspace shortcuts must not dismiss the active editing sheet")
        app.buttons["Cancel"].tap()
        let discard = app.buttons["Discard changes"]
        XCTAssertTrue(discard.waitForExistence(timeout: 5), "Changed transforms require an explicit discard decision")
        discard.tap()
        XCTAssertTrue(x.waitForNonExistence(timeout: 10))
        selected("prepare", in: app)
        XCTAssertEqual(app.buttons["document.undo"].isEnabled, undoBeforeInspection, "Discarded edits must not create history")
        XCTAssertEqual(app.buttons["document.redo"].isEnabled, redoBeforeInspection)
        app.typeKey("2", modifierFlags: .command)
        selected("preview", in: app)
        XCTAssertTrue(layer.waitForExistence(timeout: 10))
        XCTAssertEqual(layer.value as? String, originalLayer,
                       "The existing real sliced preview survives inspection and explicit discard")
        app.typeKey("3", modifierFlags: .command)
        selected("device", in: app)
    }

    func testDocumentAndHistoryCommands() {
        let app = launch()
        // Open project… from the project menu. (⌘O went with "Open in Studio":
        // the document types bring the system's Open, removed in buildMenu,
        // and SwiftUI then drops Studio's ⌘O; the owner doesn't use shortcuts.)
        app.buttons["document.actions"].tap()
        // Menu items expose their labels, not their identifiers (iOS 27).
        let open = app.buttons["Open project…"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        cancelFiles(in: app)
        app.buttons["document.actions"].tap()
        app.buttons["Open sample project"].tap()
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: app.buttons["slice.plate"])
        waitForExpectations(timeout: 90)
        openMove(in: app)
        let x = app.textFields["transform.position.x"]
        XCTAssertTrue(x.waitForExistence(timeout: 10))
        x.tap()
        app.typeKey("a", modifierFlags: .command)
        x.typeText("130")
        app.buttons["transform.apply"].tap()
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: app.buttons["document.undo"])
        waitForExpectations(timeout: 30)
        app.typeKey("z", modifierFlags: .command)
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: app.buttons["document.redo"])
        waitForExpectations(timeout: 30)
        app.typeKey("z", modifierFlags: [.command, .shift])
        expectation(for: NSPredicate(format: "enabled == false"), evaluatedWith: app.buttons["document.redo"])
        waitForExpectations(timeout: 30)
        openMove(in: app)
        XCTAssertTrue(x.waitForExistence(timeout: 10))
        XCTAssertEqual(x.value as? String, "130")
        app.buttons["Cancel"].tap()
        // Let the Move sheet finish closing so its Cancel isn't on screen with
        // the Files picker's Cancel.
        XCTAssertTrue(x.waitForNonExistence(timeout: 10))
        app.typeKey("s", modifierFlags: .command)
        cancelFiles(in: app)
        app.typeKey("3", modifierFlags: .command)
        selected("device", in: app)
    }

    private func settingsValues(in app: XCUIApplication) -> [String: String] {
        var result: [String: String] = [:]
        for field in app.textFields.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.")).allElementsBoundByIndex {
            let identifier = field.identifier
            result[identifier] = field.value as? String ?? "<no value>"
        }
        return result
    }

    private func recordTraversal(_ stage: String, in app: XCUIApplication, source: String, target: String,
                                 values: [String: String]? = nil) {
        // Full before/after values are collected once for mutation assertions.
        // Geometry queries are limited to the two probe fields and search.
        let details = [source, target, "settings.search"].map { identifier in
            let field = app.textFields[identifier]
            let value = values?[identifier] ?? (field.value as? String ?? "<no value>")
            return "\(identifier) value=\(value) frame=\(field.frame) enabled=\(field.isEnabled) hittable=\(field.isHittable)"
        }.joined(separator: "\n")
        let allValues = values.map { snapshot in snapshot.keys.sorted().map { "\($0)=\(snapshot[$0]!)" }.joined(separator: "\n") } ?? "<probe fields only>"
        let receipt = XCTAttachment(string: "stage=\(stage)\nsource=\(source)\ntarget=\(target)\nviewport=\(app.scrollViews["settings.scroll"].frame)\ndraft=\(app.staticTexts["settings.draft-status"].label)\n\(details)\nall-values:\n\(allValues)")
        receipt.name = stage + "-field-receipt"; receipt.lifetime = .keepAlways; add(receipt)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = stage; screenshot.lifetime = .keepAlways; add(screenshot)
    }

    /// Measure native default key traversal. After Tab, only application-level
    /// key events are sent: targeting a field would silently focus it for us.
    private func checkDefaultFieldTraversal(filament: Bool, backwards: Bool) throws {
        let app = launch(keyboardPolicy: "connected", focusTrace: true)
        // Match launchSettings' established XCTest command-routing prime before
        // the first field tap. Connected policy still controls pad presentation.
        app.typeKey("1", modifierFlags: .command)
        app.openAllSettingsSearch()
        XCTAssertTrue(app.textFields["settings.layer_height"].waitForExistence(timeout: 10))
        if filament {
            app.buttons["settings.scope"].tap()
            let scope = app.buttons["settings.scope.filament"]
            XCTAssertTrue(scope.waitForExistence(timeout: 5)); scope.tap()
        }
        let firstID = filament ? "settings.filament_type" : "settings.layer_height"
        let secondID = filament ? "settings.filament_vendor" : "settings.initial_layer_print_height"
        let first = app.textFields[firstID]
        let second = app.textFields[secondID]
        XCTAssertTrue(first.waitForExistence(timeout: 10)); XCTAssertTrue(second.waitForExistence(timeout: 10))
        let viewport = app.scrollViews["settings.scroll"].frame
        for field in [first, second] {
            XCTAssertTrue(field.isHittable)
            XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(field.frame), "Both fields must be visible before the key probe")
        }
        let sourceID = backwards ? secondID : firstID
        let targetID = backwards ? firstID : secondID
        let source = backwards ? second : first
        let target = backwards ? first : second
        let seed = filament ? (backwards ? "KEYBOARD-VENDOR" : "PLA-CF") : (backwards ? "0.23" : "0.21")
        let replacement = filament ? (backwards ? "PETG" : "POLYFORM") : (backwards ? "0.24" : "0.22")
        let stage = "default-" + (backwards ? "shift-tab-" : "tab-") + (filament ? "filament" : "process")
        XCTAssertNotEqual(target.value as? String, replacement)
        source.tap()
        app.typeKey("a", modifierFlags: .command)
        app.typeText(seed)
        let seedSettled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", seed), object: source)
        let seedOutcome = XCTWaiter.wait(for: [seedSettled], timeout: 3)
        let before = settingsValues(in: app)
        recordTraversal(stage + "-before", in: app, source: sourceID, target: targetID, values: before)
        XCTAssertEqual(seedOutcome, .completed, "The ordinary typing prerequisite must work before testing Tab. Actual source: " + (before[sourceID] ?? "<missing>"))
        XCTAssertFalse(app.otherElements["numeric.keypad"].exists)

        // Keep evidence even if XCTest cannot type after native Tab moved focus
        // to a non-text control. No tap, reveal, or field.typeText follows Tab.
        continueAfterFailure = true
        defer { continueAfterFailure = false }
        app.typeKey(XCUIKeyboardKey.tab, modifierFlags: backwards ? .shift : [])
        recordTraversal(stage + "-after-key", in: app, source: sourceID, target: targetID)
        app.typeKey("a", modifierFlags: .command)
        app.typeText(replacement)
        let targetSettled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", replacement), object: target)
        let outcome = XCTWaiter.wait(for: [targetSettled], timeout: 3)
        let after = settingsValues(in: app)
        recordTraversal(stage + "-after-typing", in: app, source: sourceID, target: targetID, values: after)
        XCTAssertEqual(outcome, .completed, "The next visible input must receive application-level typing after the Tab key")
        XCTAssertEqual(after[sourceID], seed, "Tab must preserve the source draft")
        XCTAssertEqual(after[targetID], replacement)
        for (key, value) in before where key != targetID {
            XCTAssertEqual(after[key], value, "Traversal must not write into another field: " + key)
        }
        XCTAssertFalse(after.values.contains { $0.contains("\t") }, "A navigation key must not enter a literal tab")
        XCTAssertFalse(app.otherElements["numeric.keypad"].exists)
        let discard = app.buttons["settings.discard"]
        if discard.exists && discard.isEnabled && discard.isHittable { discard.tap() }
    }

    func testDefaultTabMovesBetweenVisibleProcessNumberFields() throws {
        try checkDefaultFieldTraversal(filament: false, backwards: false)
    }

    func testDefaultShiftTabMovesBetweenVisibleProcessNumberFields() throws {
        try checkDefaultFieldTraversal(filament: false, backwards: true)
    }

    func testDefaultTabMovesBetweenVisibleFilamentTextFields() throws {
        try checkDefaultFieldTraversal(filament: true, backwards: false)
    }

    func testDefaultShiftTabMovesBetweenVisibleFilamentTextFields() throws {
        try checkDefaultFieldTraversal(filament: true, backwards: true)
    }
}
