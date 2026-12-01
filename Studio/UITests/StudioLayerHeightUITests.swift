import XCTest

/// Variable layer height on the canvas: the toolbar tool needs a selected
/// object, a held finger on the strip adds detail, Reset undoes it, Done leaves.
@MainActor final class StudioLayerHeightUITests: XCTestCase {
    func testPaintingTheStripAddsLayersAndResetRemovesThem() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let tool = app.buttons["tool.layerHeight"]
        XCTAssertTrue(tool.waitForExistence(timeout: 120))
        let fit = app.buttons["camera.fit"]
        if fit.waitForExistence(timeout: 5) && fit.isHittable { fit.tap() }
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        XCTAssertTrue(canvas.exists)
        if !app.descendants(matching: .any)["selection.bar"].exists {
            XCTAssertFalse(tool.isEnabled, "Variable layer height needs a selected object")
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: tool)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 15), .completed, "Selecting the cube turns the tool on")
        tool.tap()

        let card = app.descendants(matching: .any)["layerHeight.card"]
        XCTAssertTrue(card.waitForExistence(timeout: 10), "The layer height card takes the right edge")
        XCTAssertTrue(app.buttons["mode.layerHeight.brush.addDetail"].exists, "Desktop's brush words")
        XCTAssertTrue(app.descendants(matching: .any)["mode.layerHeight.band"].exists)
        let layers = app.staticTexts["layerHeight.layers"]
        XCTAssertTrue(layers.waitForExistence(timeout: 15))
        let before = count(layers.label)
        XCTAssertGreaterThan(before, 0)
        let reset = app.buttons["layerHeight.reset"]
        XCTAssertFalse(reset.isEnabled, "Nothing to reset yet")

        // Hold a finger on the middle of the strip: Add detail thins the layers there.
        let strip = app.descendants(matching: .any)["layerHeight.strip"]
        XCTAssertTrue(strip.exists)
        strip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 2)
        XCTAssertTrue(waitUntil(15) { count(layers.label) > before }, "Painting adds layers (was \(before), now \(layers.label))")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "layer-height-painted"; attachment.lifetime = .keepAlways; add(attachment)

        let resetEnabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: reset)
        XCTAssertEqual(XCTWaiter.wait(for: [resetEnabled], timeout: 10), .completed, "The cube now has its own heights")
        reset.tap()
        XCTAssertTrue(waitUntil(15) { count(layers.label) == before }, "Reset brings the process height back (now \(layers.label))")

        app.buttons["mode.done"].tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 5), "Done leaves the tool")
        XCTAssertTrue(app.descendants(matching: .any)["selection.bar"].exists, "…and keeps the cube selected")
    }

    /// "100 layers" → 100.
    private func count(_ label: String) -> Int {
        Int(label.split(separator: " ").first ?? "") ?? -1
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
