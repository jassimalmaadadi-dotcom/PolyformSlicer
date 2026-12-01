import XCTest

/// Cut on the canvas: the toolbar tool needs a selected object, the card
/// shows desktop's choices, Perform cut makes two objects and leaves the tool.
@MainActor final class StudioCutUITests: XCTestCase {
    func testCutThroughTheMiddleMakesTwoObjects() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let tool = app.buttons["tool.cut"]
        XCTAssertTrue(tool.waitForExistence(timeout: 120))
        let fit = app.buttons["camera.fit"]
        if fit.waitForExistence(timeout: 5) && fit.isHittable { fit.tap() }
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        XCTAssertTrue(canvas.exists)
        if !app.descendants(matching: .any)["selection.bar"].exists {
            XCTAssertFalse(tool.isEnabled, "Cut needs a selected object")
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: tool)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 15), .completed, "Selecting the cube turns Cut on")
        tool.tap()

        let card = app.descendants(matching: .any)["cut.card"]
        XCTAssertTrue(card.waitForExistence(timeout: 10), "The Cut card takes the right edge")
        for id in ["cut.heightSlider", "cut.rotation.x", "cut.upper.keep", "cut.lower.orientation", "cut.toParts", "mode.cut.height"] {
            XCTAssertTrue(app.descendants(matching: .any)[id].exists, "\(id) is shown")
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "cut-tool"; attachment.lifetime = .keepAlways; add(attachment)

        // Desktop's Dovetail mode shows its groove instead of connectors.
        let mode = app.descendants(matching: .any)["cut.mode"]
        XCTAssertTrue(mode.exists, "Planar or Dovetail")
        mode.buttons["Dovetail"].tap()
        for id in ["cut.groove.depth", "cut.groove.width", "cut.groove.flap", "cut.groove.angle"] {
            let control = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(control.waitForExistence(timeout: 5), "\(id) is shown")
            XCTAssertTrue(canvas.frame.contains(control.frame), "\(id) fits on the canvas: \(control.frame) in \(canvas.frame)")
        }
        XCTAssertFalse(app.descendants(matching: .any)["cut.connector.type"].exists, "No connectors in a dovetail cut")
        mode.buttons["Planar"].tap()

        // A plug at the centre of the cut face (desktop's Add connectors).
        let edit = app.buttons["cut.connectors.edit"]
        XCTAssertTrue(edit.exists, "Connectors are offered")
        edit.tap()
        let kinds = app.descendants(matching: .any)["cut.connector.type"]
        XCTAssertTrue(kinds.waitForExistence(timeout: 5), "The connectors panel opens")
        kinds.buttons["Plug"].tap()
        let addCentre = app.buttons["cut.connector.addCentre"]
        XCTAssertTrue(addCentre.waitForExistence(timeout: 5), "Plug shows its controls")
        addCentre.tap()
        let count = app.staticTexts["cut.connector.count"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        XCTAssertEqual(count.label, "1 placed")
        // The test cube is 5 mm tall: a 3 mm plug from 2.5 mm pokes out of the
        // top, and desktop's warning says so until it is shallower.
        let warning = app.staticTexts["cut.connector.warning"]
        XCTAssertTrue(warning.waitForExistence(timeout: 5), "Desktop's invalid-connector warning")
        XCTAssertTrue(warning.label.contains("connector is out of object"), warning.label)
        let depth = app.textFields["cut.connector.depth"]
        depth.tap()
        depth.typeText("1.5\n")
        XCTAssertTrue(warning.waitForNonExistence(timeout: 5), "A 1.5 mm plug fits")
        for id in ["cut.connector.style", "cut.connector.shape", "cut.connector.size", "cut.connector.sizeTolerance",
                   "cut.connector.depth", "cut.connector.depthTolerance", "cut.connector.clear", "mode.cut.perform"] {
            let control = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(control.exists, "\(id) is shown")
            XCTAssertTrue(canvas.frame.contains(control.frame), "\(id) fits on the canvas: \(control.frame) in \(canvas.frame)")
        }
        // Desktop's snap shows its global bulge and gap; a snap is always round.
        kinds.buttons["Snap"].tap()
        for id in ["cut.connector.bulge", "cut.connector.gap"] {
            XCTAssertTrue(app.descendants(matching: .any)[id].firstMatch.waitForExistence(timeout: 5), "\(id) is shown for a snap")
        }
        XCTAssertFalse(app.descendants(matching: .any)["cut.connector.shape"].firstMatch.isEnabled, "A snap is round")
        kinds.buttons["Plug"].tap()
        let plugShot = XCTAttachment(screenshot: app.screenshot())
        plugShot.name = "cut-plug"; plugShot.lifetime = .keepAlways; add(plugShot)
        let confirm = app.buttons["cut.connector.confirm"]
        if !confirm.isHittable { card.swipeUp() }
        confirm.tap()
        let summary = app.staticTexts["cut.connector.summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5), "Back on the plane with the connectors listed")
        XCTAssertEqual(summary.label, "1 plug")
        XCTAssertFalse(app.switches["cut.toParts"].isEnabled, "Connectors join two separate parts")

        let perform = app.buttons["mode.cut.perform"]
        XCTAssertTrue(perform.isEnabled, "The plane starts through the middle, so the cut can run")
        perform.tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 30), "Perform cut leaves the tool")
        XCTAssertTrue(app.descendants(matching: .any)["selection.bar"].waitForExistence(timeout: 10), "A part is selected after the cut")
        let scope = app.buttons["inspector.tab.objects"]
        if scope.waitForExistence(timeout: 5) { scope.tap() }
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'"))
        XCTAssertTrue(waitUntil(15) { rows.count == 2 }, "The cube became two objects (\(rows.count))")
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
