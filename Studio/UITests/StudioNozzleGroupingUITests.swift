import XCTest

/// Milestone 1b: the H2C nozzle grouping editor. The fixture
/// (STUDIO_UI_TEST_GROUPING_FIXTURE) makes three filaments: PLA left, PETG
/// and TPU right, in Custom. No printer is contacted.
@MainActor final class StudioNozzleGroupingUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_GROUPING_FIXTURE"] = "1"
    }

    private func launch() {
        app.launch()
        waitEnabled(app.inspectorButton("profiles.printer.open"), timeout: 120)
    }

    override func tearDown() async throws {
        app?.terminate()
        app = nil
    }

    func testEditorMovesByTapExplainsBlockedMovesSwitchesModeAndUndoes() throws {
        launch()
        // Sidebar summary: Left and Right with the fixture's filaments.
        let summary = app.inspectorButton("grouping.summary")
        waitEnabled(summary, timeout: 60)
        waitValue(summary, contains: "Right nozzle: filaments 2, 3")
        XCTAssertTrue(summary.label.contains("Custom"), summary.label)
        XCTAssertGreaterThanOrEqual(summary.frame.height, 44)
        attach("grouping-summary")
        summary.tap()

        let done = app.buttons["grouping.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["grouping.column.1"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["grouping.column.2"].exists)

        // Blocked move: TPU prints only on the right nozzle, said in one line.
        let blocked = app.staticTexts["grouping.blocked.3"]
        XCTAssertTrue(blocked.waitForExistence(timeout: 10))
        XCTAssertEqual(blocked.label, "TPU prints only on the right nozzle.")
        XCTAssertFalse(app.buttons["grouping.move.3"].isEnabled)
        attach("grouping-editor")

        // Move by tap (the accessible alternative to dragging).
        let petg = chip(2)
        XCTAssertTrue((petg.value as? String ?? "").contains("right nozzle"))
        let move = app.buttons["grouping.move.2"]
        XCTAssertEqual(move.label, "Move filament 2 to the left nozzle")
        XCTAssertGreaterThanOrEqual(move.frame.height, 44)
        move.tap()
        waitValue(petg, contains: "left nozzle")
        XCTAssertTrue(app.buttons["grouping.move.2"].label.contains("right nozzle"))

        // Undo puts it back.
        let undo = app.buttons["grouping.undo"]
        waitEnabled(undo)
        undo.tap()
        waitValue(chip(2), contains: "right nozzle")

        // Mode switch: Filament-Saving; Convenience needs the printer.
        let convenience = app.buttons["grouping.mode.convenience"]
        XCTAssertTrue(convenience.exists)
        XCTAssertFalse(convenience.isEnabled, "Convenience needs a connected printer")
        // Current copy (StudioNozzleGrouping.convenienceReason): points to Device and Sync.
        XCTAssertTrue((convenience.value as? String ?? "").contains("Check the connection in Device"))
        XCTAssertTrue(app.buttons["grouping.mode.custom"].isSelected)
        let saving = app.buttons["grouping.mode.automatic"]
        waitEnabled(saving)
        saving.tap()
        waitSelected(saving)
        XCTAssertFalse(app.buttons["grouping.mode.custom"].isSelected)
        XCTAssertTrue(app.staticTexts["Moving a filament switches to Custom."].waitForExistence(timeout: 5))

        // Without a model there is nothing to estimate, and it says so.
        let estimate = app.descendants(matching: .any)["grouping.estimate.empty"]
        XCTAssertTrue(estimate.waitForExistence(timeout: 5))
        XCTAssertTrue(estimate.label.contains("Add a model"), estimate.label)
        XCTAssertFalse(app.descendants(matching: .any)["grouping.estimate.before"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["grouping.estimate.now"].exists)
        XCTAssertFalse(app.staticTexts["Estimate from a test slice."].exists)

        done.tap()
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        waitLabel(summary, contains: "Filament-Saving")
    }

    func testEditorFitsAtAccessibilityTextSizes() throws {
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        // At accessibility sizes the sidebar is the Print setup sheet.
        let toggle = app.buttons["sidebar.toggle"]
        waitEnabled(toggle, timeout: 120)
        toggle.tap()
        let summary = app.inspectorButton("grouping.summary")
        if !summary.waitForExistence(timeout: 30) {
            let tree = XCTAttachment(string: app.debugDescription); tree.name = "ax3-tree"; tree.lifetime = .keepAlways; add(tree)
            attach("ax3-launch")
        }
        waitEnabled(summary, timeout: 60)
        let sidebar = app.scrollViews["sidebar"]
        for _ in 0..<6 where !summary.isHittable { sidebar.swipeUp() }
        waitValue(summary, contains: "Right nozzle: filaments 2, 3")
        summary.tap()
        XCTAssertTrue(app.buttons["grouping.done"].waitForExistence(timeout: 10))
        let window = app.windows.firstMatch.frame
        for id in ["grouping.mode.custom", "grouping.move.1"] {
            let element = app.buttons[id]
            XCTAssertTrue(element.waitForExistence(timeout: 5), id)
            XCTAssertLessThanOrEqual(element.frame.maxX, window.maxX + 1, "\(id) runs off screen")
            XCTAssertGreaterThanOrEqual(element.frame.height, 44, id)
        }
        attach("grouping-editor-ax3")
        let done = app.buttons["grouping.done"]
        XCTAssertTrue(done.isHittable, "Done remains reachable at the largest text size")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(done.frame), "Done stays inside the app window")
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
    }

    // MARK: - Helpers

    private func chip(_ number: Int) -> XCUIElement { app.descendants(matching: .any)["grouping.chip.\(number)"] }

    private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "exists == true AND enabled == true")
        let result = XCTWaiter.wait(for: [expectation(for: predicate, evaluatedWith: element)], timeout: timeout)
        XCTAssertEqual(result, .completed, "\(element) not enabled", file: file, line: line)
    }

    private func waitSelected(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "selected == true")
        let result = XCTWaiter.wait(for: [expectation(for: predicate, evaluatedWith: element)], timeout: 20)
        XCTAssertEqual(result, .completed, "\(element) not selected", file: file, line: line)
    }

    private func waitValue(_ element: XCUIElement, contains text: String, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "value CONTAINS %@", text)
        let result = XCTWaiter.wait(for: [expectation(for: predicate, evaluatedWith: element)], timeout: 30)
        XCTAssertEqual(result, .completed, "\(element.identifier) value \(String(describing: element.value)) lacks \(text)", file: file, line: line)
    }

    private func waitLabel(_ element: XCUIElement, contains text: String, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "label CONTAINS %@", text)
        let result = XCTWaiter.wait(for: [expectation(for: predicate, evaluatedWith: element)], timeout: 30)
        XCTAssertEqual(result, .completed, "\(element.identifier) label \(element.label) lacks \(text)", file: file, line: line)
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screen.name = name + "-full-screen"; screen.lifetime = .keepAlways; add(screen)
    }
}
