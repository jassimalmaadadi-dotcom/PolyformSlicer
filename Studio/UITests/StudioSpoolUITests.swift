import XCTest

/// The Filament Manager (spool inventory) against the offline "filament" test printer: a
/// third-party spool is bound from its slot and its amount typed, the Bambu Lab spools appear on
/// their own, App Settings lists them, and a print sent from Studio is charged once when it ends.
/// Nothing reaches a printer; the fixture's command count proves spool work sends nothing, and the
/// Device board's tiles and cells don't move.
@MainActor final class StudioSpoolUITests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(session: String = UUID().uuidString, extra: [String: String] = [:]) {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": session,
                                 "STUDIO_UI_TEST_KEYBOARD": "disconnected",
                                 "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
                                 "STUDIO_UI_TEST_DEVICE_FIXTURE": "filament",
                                 "STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube",
                                 "STUDIO_UI_TEST_APPEARANCE": "Dark",
                                 "STUDIO_DEVICE_STAGE": "2"].merging(extra) { _, new in new }
        app.launch()
        addTeardownBlock { @MainActor [app] in app?.terminate() }
        // The cube project (its profiles name the filaments) is open before Device is chosen.
        let slice = app.buttons["slice.plate"]
        XCTAssertTrue(slice.waitForExistence(timeout: 120))
        wait(slice, "enabled == true", timeout: 120)
        let device = app.buttons["workspace.device"]
        XCTAssertTrue(device.waitForExistence(timeout: 30)); device.tap()
        // Layout 2 uses the Print side panel on iPads too small for the tile board.
        XCTAssertTrue(item("device.filaments").waitForExistence(timeout: 30), "The filament rack is showing")
        if !item("device.board").exists {
            let printTab = app.buttons["device.stage.tab.print"]
            XCTAssertTrue(printTab.waitForExistence(timeout: 10) && printTab.isSelected, "Device opened the Print tab")
            XCTAssertTrue(item("device.panel").exists, "The compact Device panel is showing")
        }
    }

    private func item(_ identifier: String) -> XCUIElement { app.descendants(matching: .any)[identifier].firstMatch }

    private func wait(_ element: XCUIElement, _ format: String, timeout: TimeInterval = 15,
                      file: StaticString = #filePath, line: UInt = #line) {
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)], timeout: timeout)
        XCTAssertEqual(result, .completed, format, file: file, line: line)
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    private var tiles: [String] {
        let common = ["device.camera.hero", "device.job.card", "device.filaments"]
        if item("device.board").exists {
            return common + ["device.board.temperature", "device.board.air", "device.board.move", "device.board.hotends"]
        }
        return common + ["device.panel", "controls.temperature.diagram", "device.ams.info.0",
                         "device.filaments.amsSettings", "device.stage.tab.print"]
    }

    private func frames(_ identifiers: [String]) -> [String: CGRect] {
        Dictionary(uniqueKeysWithValues: identifiers.map { id in
            let element = item(id)
            XCTAssertTrue(element.exists, id)
            let frame = element.frame
            XCTAssertFalse(frame.isEmpty, id)
            return (id, frame)
        })
    }

    private func reveal(_ target: XCUIElement, in surface: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<4 {
            if target.exists && target.isHittable { return }
            if target.exists && target.frame.midY < surface.frame.minY { surface.swipeDown(velocity: .slow) }
            else { surface.swipeUp(velocity: .slow) }
        }
        XCTAssertTrue(target.exists && target.isHittable, "Control is reachable", file: file, line: line)
    }

    // Editing the note brings up the iPad keyboard. Dismissing the sheet can
    // leave this vertical scroll view partway between its end and the header.
    // Measure the same selected rack at its top boundary, not the offset left
    // by the swipe that revealed Edit. Keep absolute screen frame comparisons.
    private func alignCompactRack(selected slot: XCUIElement, rack: XCUIElement) {
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        wait(slot, "selected == true", timeout: 5)
        XCTAssertTrue(rack.exists)
        rack.swipeDown(velocity: .fast)
        let settings = app.buttons["device.filaments.amsSettings"]
        XCTAssertTrue(settings.isHittable && slot.isHittable, "Both the rack header and selected spool are in view")
    }

    private func assertUnmoved(_ before: [String: CGRect], _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        for (identifier, frame) in before.sorted(by: { $0.key < $1.key }) {
            let now = item(identifier).frame
            XCTAssertEqual(now.minX, frame.minX, accuracy: 0.5, identifier + ": " + message, file: file, line: line)
            XCTAssertEqual(now.minY, frame.minY, accuracy: 0.5, identifier + ": " + message, file: file, line: line)
            XCTAssertEqual(now.width, frame.width, accuracy: 0.5, identifier + ": " + message, file: file, line: line)
            XCTAssertEqual(now.height, frame.height, accuracy: 0.5, identifier + ": " + message, file: file, line: line)
        }
    }

    /// Device › A3 (Generic PETG, no tag) › Edit filament › Spool › New spool › type 640 g; then
    /// App Settings › Spools › the spool's page.
    func testBindingAThirdPartySpoolAndTypingItsAmount() throws {
        launch()
        let a3 = app.buttons["device.filaments.slot.A3"]
        XCTAssertTrue(a3.waitForExistence(timeout: 30))
        sleep(2) // the first reports settle
        let tracked = tiles + ["device.filaments.slot.A3", "device.filaments.slot.A1"]
        let boardFrames = item("device.board").exists ? frames(tracked) : nil
        XCTAssertFalse(a3.label.contains(" g"), "Nothing is counted for A3 before a spool is bound: " + a3.label)

        a3.tap()
        let edit = app.buttons["device.filaments.edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        let rack = app.scrollViews.containing(.button, identifier: "device.filaments.edit").firstMatch
        if boardFrames == nil { alignCompactRack(selected: a3, rack: rack) }
        let before = boardFrames ?? frames(tracked)
        if boardFrames == nil { reveal(edit, in: rack) }
        edit.tap()
        XCTAssertTrue(item("filament.slot.sheet").waitForExistence(timeout: 10))
        let scroller = app.scrollViews.containing(NSPredicate(format: "identifier == %@", "filament.slot.sheet")).firstMatch
        let sheet = scroller.exists ? scroller : item("filament.slot.sheet")
        let card = item("filament.slot.spool")
        reveal(card, in: sheet)
        XCTAssertTrue(card.waitForExistence(timeout: 10), "Third-party spools get the Spool card")
        XCTAssertEqual(card.value as? String, "Not tracked")
        sleep(2) // the sheet's own flow-dynamics read finishes
        let sent = item("spools.fixture.sent")
        XCTAssertTrue(sent.waitForExistence(timeout: 5))
        let sentBefore = try XCTUnwrap(sent.value as? String)
        XCTAssertTrue(card.isHittable, "The Spool card can be reached")
        sleep(1)
        shot("fm-01-slot-spool-card")

        card.tap()
        XCTAssertTrue(item("spool.picker").waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["spool.picker.new"].waitForExistence(timeout: 5))
        sleep(1)
        shot("fm-02-spool-picker")
        app.buttons["spool.picker.new"].tap()
        XCTAssertTrue(item("spool.detail").waitForExistence(timeout: 10))
        // An amount typed here counts even when Save is tapped while the field is still being edited
        // (a bar button doesn't end editing, and the number keys have no Return to press first).
        let typed = app.textFields["spool.detail.remaining"]
        XCTAssertTrue(typed.waitForExistence(timeout: 5))
        XCTAssertEqual(typed.value as? String, "1000 grams", "A new spool starts full")
        typed.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        sleep(1)
        typed.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "750")
        wait(typed, "value == '750 grams'")
        let nativeKeypads = app.popovers.containing(.key, identifier: "0")
            .containing(.key, identifier: "1")
        if nativeKeypads.firstMatch.exists {
            XCTAssertEqual(nativeKeypads.count, 1, "One native numeric popover must be identified")
            app.staticTexts["Filament left"].tap()
            XCTAssertTrue(nativeKeypads.firstMatch.waitForNonExistence(timeout: 5))
        }
        XCTAssertEqual(typed.value as? String, "750 grams", "Dismissing the popover preserves the typed amount")
        let save = app.buttons["spool.detail.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        wait(save, "enabled == true")
        XCTAssertFalse(nativeKeypads.firstMatch.exists, "The native keypad must be gone before Save")
        XCTAssertTrue(save.isHittable)
        save.tap()

        // Back on the slot sheet with the new spool bound; its amount is typed, never dragged.
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        wait(card, "value != 'Not tracked'")
        let field = app.textFields["filament.slot.spool.remaining"]
        reveal(field, in: sheet)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "750 grams", "The amount typed before Save was kept")
        // Focusing selects the number; the caret also goes to its end, so the deletes clear it either way.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        sleep(1)
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "640")
        wait(field, "value == '640 grams'")
        // The native number pad may have no Return. Leaving the field commits it.
        app.staticTexts["Filament left"].tap()
        XCTAssertTrue(nativeKeypads.firstMatch.waitForNonExistence(timeout: 5))
        wait(field, "value == '640 grams'")
        let note = item("spool.note")
        reveal(note, in: sheet)
        note.tap()
        wait(note, "hasKeyboardFocus == true", timeout: 5)
        note.typeText("Sample roll")
        wait(note, "value == 'Sample roll'")
        sleep(1)
        XCTAssertEqual(item("spools.fixture.sent").value as? String, sentBefore, "Binding and typing send nothing to the printer")

        app.buttons["filament.slot.close"].tap()
        XCTAssertTrue(item("filament.slot.sheet").waitForNonExistence(timeout: 10))
        wait(a3, "label CONTAINS '≈640 g'")
        if boardFrames == nil { alignCompactRack(selected: a3, rack: rack) }
        assertUnmoved(before, "a bound spool changes only the numbers")

        // App Settings › Spools: the bound spool and the Bambu Lab spools the AMS read on its own.
        app.buttons["app.settings.open"].tap()
        let settings = item("app.settings.form")
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        let spools = item("app.settings.spools")
        reveal(spools, in: settings)
        spools.tap()
        XCTAssertTrue(item("spools.page").waitForExistence(timeout: 10))
        let loaded = app.buttons.matching(identifier: "spools.row.loaded")
        wait(loaded.firstMatch, "exists == true")
        XCTAssertEqual(loaded.count, 4, "A1, A2 and HT-A by their tags, A3 by hand")
        let bound = app.buttons.matching(NSPredicate(format: "identifier == 'spools.row.loaded' AND label CONTAINS 'A3'")).firstMatch
        XCTAssertTrue(bound.exists)
        XCTAssertTrue(bound.label.contains("about 640 g"), bound.label)
        let tagged = app.buttons.matching(NSPredicate(format: "identifier == 'spools.row.loaded' AND label CONTAINS 'A1'")).firstMatch
        XCTAssertTrue(tagged.label.contains("about 820 g"), "The tag's 82 % of 1000 g: " + tagged.label)
        sleep(1)
        shot("fm-03-spools-list")
        XCTAssertEqual(item("spools.fixture.sent").value as? String, sentBefore, "Recognising tagged spools sends nothing")

        bound.tap()
        XCTAssertTrue(item("spool.detail").waitForExistence(timeout: 10))
        XCTAssertEqual(app.textFields["spool.detail.remaining"].value as? String, "640 grams")
        let savedNote = item("spool.note")
        reveal(savedNote, in: item("spool.detail"))
        wait(savedNote, "value == 'Sample roll'")
        reveal(app.buttons["spool.detail.remove"], in: item("spool.detail"))
        sleep(1)
        shot("fm-04-spool-detail")
    }

    /// STUDIO_UI_TEST_SPOOL_PRINT=finish: a plan of 120 g from the 640 g spool in A3, and the test
    /// printer runs that print to FINISH. The cell then reads ≈520 g, and a relaunch of the same
    /// session (the printer keeps reporting FINISH for that file) charges nothing more.
    func testAFinishedPrintChargesItsSpoolOnceAcrossARelaunch() throws {
        let session = UUID().uuidString
        launch(session: session, extra: ["STUDIO_UI_TEST_SPOOL_PRINT": "finish"])
        let a3 = app.buttons["device.filaments.slot.A3"]
        XCTAssertTrue(a3.waitForExistence(timeout: 30))
        wait(a3, "label CONTAINS '≈520 g'", timeout: 60)
        shot("fm-05-after-finish")
        app.terminate()
        launch(session: session, extra: ["STUDIO_UI_TEST_SPOOL_PRINT": "finish"])
        let again = app.buttons["device.filaments.slot.A3"]
        XCTAssertTrue(again.waitForExistence(timeout: 30))
        wait(again, "label CONTAINS '≈520 g'", timeout: 30)
        // The fixture runs the same file to FINISH again (about 8 s); the plan is already settled.
        sleep(12)
        XCTAssertTrue(again.label.contains("≈520 g"), "Charged once: " + again.label)
    }

    /// STUDIO_UI_TEST_SPOOL_PRINT=stop-40: the test printer holds the same print at 40 %; the board's
    /// own Stop (the print controls' simulator) fails it, and Studio takes 40 % of the 120 g plan.
    func testAPrintStoppedAtFortyPercentChargesFortyPercent() throws {
        launch(extra: ["STUDIO_UI_TEST_SPOOL_PRINT": "stop-40"])
        let progress = item("device.job.progress")
        wait(progress, "value == '40 percent'", timeout: 60)
        let stop = app.buttons["device.job.stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10)); stop.tap()
        let confirm = app.buttons["device.job.confirmStop"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10)); confirm.tap()
        let a3 = app.buttons["device.filaments.slot.A3"]
        wait(a3, "label CONTAINS '≈592 g'", timeout: 30)
    }
}
