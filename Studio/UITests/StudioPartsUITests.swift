import XCTest

/// Parts and modifiers: Add modifier from the object bar's menu, the part
/// rows under the object, the modifier's own settings, and Delete.
@MainActor final class StudioPartsUITests: XCTestCase {
    func testAddModifierShowsItsRowAndSettingsThenDelete() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["tool.add"].waitForExistence(timeout: 120))
        let bar = app.descendants(matching: .any)["selection.bar"]
        if !bar.exists {
            let fit = app.buttons["camera.fit"]
            if fit.waitForExistence(timeout: 5) && fit.isHittable { fit.tap() }
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
                .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(bar.waitForExistence(timeout: 10), "The cube is selected")
        app.buttons["selection.more"].tap()
        let addTo = app.buttons["Add to object"]
        XCTAssertTrue(addTo.waitForExistence(timeout: 5), "The object menu offers Add to object")
        addTo.tap()
        let addModifier = app.buttons["Add modifier"]
        XCTAssertTrue(addModifier.waitForExistence(timeout: 5), "The object menu offers desktop's Add modifier")
        addModifier.tap()
        let cube = app.buttons["Cube"]
        XCTAssertTrue(cube.waitForExistence(timeout: 5))
        cube.tap()

        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.volume.'"))
        XCTAssertTrue(waitUntil(20) { rows.count == 2 }, "The cube and its modifier are listed (\(rows.count))")
        let title = app.staticTexts["object.own.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertTrue(title.label.hasPrefix("Modifier · Cube modifier"), "The new modifier's settings show: \(title.label)")
        let ownSettings = app.descendants(matching: .any)["object.own"]
        let strength = ownSettings.buttons["settings.page.process.strength"]
        XCTAssertTrue(strength.exists && strength.isHittable)
        strength.tap()
        let ownInfill = ownSettings.textFields["settings.sparse_infill_density"]
        XCTAssertTrue(ownInfill.exists && ownInfill.isEnabled, "A modifier takes its own settings")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "parts-modifier"; shot.lifetime = .keepAlways; add(shot)

        // Desktop's part selection: a drag on the picked modifier (inside the
        // cube) moves just the modifier, one undo step, and it stays picked.
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        let undo = app.descendants(matching: .any)["document.undo"]
        let from = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 70, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(waitUntil(20) { undo.label.hasPrefix("Undo Move Part") }, "The drag moved the modifier: \(undo.label)")
        XCTAssertTrue(title.label.hasPrefix("Modifier · Cube modifier"), "The modifier stays picked: \(title.label)")
        XCTAssertEqual(rows.count, 2)

        let menus = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'volume.menu.'"))
        XCTAssertEqual(menus.count, 2)
        // The modifier sorts after the part (desktop's order).
        menus.element(boundBy: 1).tap()
        // Menu items are found by their label (SwiftUI menus drop identifiers).
        let delete = app.collectionViews.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        XCTAssertTrue(waitUntil(15) { rows.count == 0 }, "With one volume left the part rows go away")
        XCTAssertTrue(waitUntil(5) { !title.label.hasPrefix("Modifier") }, "The panel is the object's again")

        // Desktop's Height range modifier: a row under the object and its own settings.
        app.buttons["selection.more"].tap()
        XCTAssertTrue(addTo.waitForExistence(timeout: 5))
        addTo.tap()
        let addRange = app.buttons["Height range modifier"]
        XCTAssertTrue(addRange.waitForExistence(timeout: 5), "Add to object offers desktop's Height range modifier")
        addRange.tap()
        let ranges = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.range.'"))
        XCTAssertTrue(waitUntil(15) { ranges.count == 1 }, "The range is listed (\(ranges.count))")
        XCTAssertTrue(waitUntil(10) { title.label.hasPrefix("Height range · 0–2 mm") }, "Its settings show: \(title.label)")
        let quality = ownSettings.buttons["settings.page.process.quality"]
        XCTAssertTrue(quality.exists && quality.isHittable)
        quality.tap()
        XCTAssertTrue(ownSettings.textFields["settings.layer_height"].exists, "It starts with a layer height")
        let rangeShot = XCTAttachment(screenshot: app.screenshot())
        rangeShot.name = "height-range"; rangeShot.lifetime = .keepAlways; add(rangeShot)
    }

    /// Desktop's Text: Add to object › Text… makes raised letters on the top.
    func testTextAddsRaisedLetters() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["tool.add"].waitForExistence(timeout: 120))
        let bar = app.descendants(matching: .any)["selection.bar"]
        if !bar.exists {
            let fit = app.buttons["camera.fit"]
            if fit.waitForExistence(timeout: 5) && fit.isHittable { fit.tap() }
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
                .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(bar.waitForExistence(timeout: 10), "The cube is selected")
        app.buttons["selection.more"].tap()
        let addTo = app.buttons["Add to object"]
        XCTAssertTrue(addTo.waitForExistence(timeout: 5))
        addTo.tap()
        let textItem = app.buttons["Text…"]
        XCTAssertTrue(textItem.waitForExistence(timeout: 5), "Add to object offers desktop's Text")
        textItem.tap()
        let field = app.textFields["text.value"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "The text sheet opens")
        field.tap()
        field.typeText("ab")
        XCTAssertTrue(app.textFields["text.size"].exists && app.textFields["text.depth"].exists, "Size and depth are offered")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "text-sheet"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["text.add"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 30), "Add closes the sheet")
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.volume.'"))
        XCTAssertTrue(waitUntil(15) { rows.count == 2 }, "The cube and its text are listed (\(rows.count))")
        let title = app.staticTexts["object.own.title"]
        XCTAssertTrue(waitUntil(10) { title.label.hasPrefix("Part · Text ab") }, "The text part is focused: \(title.label)")
    }

    /// Desktop's Brim ears: the object menu opens the tool; Auto-generate puts
    /// one on each corner of the cube; Done leaves.
    func testBrimEarsAutoGenerate() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["tool.add"].waitForExistence(timeout: 120))
        let bar = app.descendants(matching: .any)["selection.bar"]
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        if !bar.exists {
            let fit = app.buttons["camera.fit"]
            if fit.waitForExistence(timeout: 5) && fit.isHittable { fit.tap() }
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(bar.waitForExistence(timeout: 10), "The cube is selected")
        app.buttons["selection.more"].tap()
        let tools = app.buttons["Tools"]
        XCTAssertTrue(tools.waitForExistence(timeout: 5), "The object menu has its Tools")
        tools.tap()
        let open = app.buttons["Brim ears…"]
        XCTAssertTrue(open.waitForExistence(timeout: 5), "The object menu offers desktop's Brim ears")
        open.tap()
        let more = app.buttons["brim.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 10), "Brim ears shows its tools")
        let hint = app.descendants(matching: .any)["brim.hint"].firstMatch
        XCTAssertTrue(hint.label.contains("Tap around the model’s base to add"), "The capsule says what to do: \(hint.label)")
        for id in ["brim.hint", "brim.diameter", "brim.count", "brim.more"] {
            let control = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(control.exists, "\(id) is shown")
            XCTAssertTrue(canvas.frame.contains(control.frame), "\(id) fits on the canvas: \(control.frame) in \(canvas.frame)")
        }
        // Auto-generate, its max angle and Remove all are in ⋯.
        more.tap()
        let auto = app.buttons["Auto-generate"].firstMatch
        XCTAssertTrue(auto.waitForExistence(timeout: 5), "⋯ offers Auto-generate")
        XCTAssertTrue(app.buttons["Remove all"].firstMatch.exists, "⋯ offers Remove all")
        auto.tap()
        let count = app.staticTexts["brim.count"]
        XCTAssertTrue(waitUntil(15) { count.label == "4 ears" }, "One ear per corner: \(count.label)")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "brim-ears"; shot.lifetime = .keepAlways; add(shot)
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }
}
