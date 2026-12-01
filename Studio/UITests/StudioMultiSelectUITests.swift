import XCTest

/// Multi-select by touch: the toolbar's Select toggle, Select All, the group
/// bar for several objects, and a group clone with its Undo banner.
@MainActor final class StudioMultiSelectUITests: XCTestCase {
    func testSelectAllShowsTheGroupBarAndClonesTogether() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let addTool = app.buttons["tool.add"]
        XCTAssertTrue(addTool.waitForExistence(timeout: 120))
        for _ in 0..<2 {
            waitEnabled(addTool)
            addTool.tap()
            let cube = app.buttons["Cube"]
            XCTAssertTrue(cube.waitForExistence(timeout: 5))
            cube.tap()
        }
        let select = app.buttons["tool.selectMultiple"]
        waitEnabled(select)
        select.tap()
        let panel = app.descendants(matching: .any)["multiselect.panel"]
        XCTAssertTrue(panel.waitForExistence(timeout: 5), "Select shows its capsule")
        let count = app.staticTexts["multiselect.count"]
        // Desktop's rectangle selection: a drag from empty space takes every object it touches.
        let area = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        area.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.32))
            .press(forDuration: 0.05, thenDragTo: area.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.86)),
                   withVelocity: .fast, thenHoldForDuration: 0.1)
        XCTAssertTrue(waitUntil(5) { count.label == "3 selected" }, "The rectangle picks all three (\(count.label))")
        app.buttons["multiselect.all"].tap()
        XCTAssertTrue(waitUntil(5) { count.label == "3 selected" }, "Select All keeps all three (\(count.label))")
        let title = app.staticTexts["group.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5), "Several objects get the group bar")
        XCTAssertEqual(title.label, "3 objects")
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        for id in ["group.filament", "group.x", "group.y", "group.rotation", "group.scale", "group.clone", "group.delete", "group.more"] {
            let control = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(control.exists, "\(id) is on the group bar")
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, "\(id) is a full-size target")
            XCTAssertTrue(canvas.frame.contains(control.frame), "\(id) fits on the canvas: \(control.frame) in \(canvas.frame)")
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "multiselect-group-bar"; shot.lifetime = .keepAlways; add(shot)

        app.buttons["group.clone"].tap()
        let banner = app.descendants(matching: .any)["undo.banner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 20), "Clone says what happened, with Undo")
        XCTAssertTrue(banner.label.contains("Cloned 3 objects"), banner.label)
        XCTAssertEqual(title.label, "3 objects", "The three copies are the selection now")

        app.buttons["multiselect.done"].tap()
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5), "Done leaves Select")
        XCTAssertTrue(title.exists, "…and keeps the selection")
    }

    private func waitEnabled(_ element: XCUIElement) {
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 30), .completed, element.debugDescription)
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
