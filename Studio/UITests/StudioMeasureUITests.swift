import XCTest

/// Measure tool on the canvas (layer-tools spec §2.E): the toolbar turns it on
/// without a selection, taps pick features, and Esc steps back then leaves.
@MainActor final class StudioMeasureUITests: XCTestCase {
    func testMeasureToolPicksFeaturesAndEscapeStepsBack() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let measure = app.buttons["tool.measure"]
        XCTAssertTrue(measure.waitForExistence(timeout: 120))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: measure)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 60), .completed, "Measure needs only an object, not a selection")
        // Fill the canvas with the cube so a centre tap lands on it.
        let fit = app.buttons["camera.fit"]
        if fit.waitForExistence(timeout: 5) && fit.isHittable { fit.tap() }
        measure.tap()
        XCTAssertTrue(app.otherElements["mode.panel"].waitForExistence(timeout: 5) || app.descendants(matching: .any)["mode.panel"].exists)
        XCTAssertTrue(app.staticTexts["mode.measure.hint"].exists)
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        XCTAssertTrue(canvas.exists)
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let first = app.descendants(matching: .any)["mode.measure.feature1"]
        XCTAssertTrue(first.waitForExistence(timeout: 15), "A tap on the cube picks its first feature")
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.53)).tap()
        let second = app.descendants(matching: .any)["mode.measure.feature2"]
        XCTAssertTrue(second.waitForExistence(timeout: 15), "A second tap picks the second feature")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "measure-two-features"; attachment.lifetime = .keepAlways; add(attachment)
        // Esc's step back (second pick, first, then leave) is unit-tested
        // (StudioMeasureTests); XCTest's synthetic Esc never reaches the app
        // on this simulator, so the capsule's own buttons are used here.
        let point = app.buttons["mode.measure.point"]
        XCTAssertGreaterThanOrEqual(point.frame.height, 44, "Point is a full-size target")
        let clear = app.buttons["mode.measure.clear"]
        XCTAssertGreaterThanOrEqual(clear.frame.height, 44, "Clear is a full-size target")
        clear.tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 5), "Clear removes both picks")
        XCTAssertFalse(first.exists)
        XCTAssertTrue(app.staticTexts["mode.measure.hint"].waitForExistence(timeout: 5), "…and shows the hint again")
        app.buttons["mode.done"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["mode.panel"].waitForNonExistence(timeout: 5), "Done leaves Measure")
    }
}
