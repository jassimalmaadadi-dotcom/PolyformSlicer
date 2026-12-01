import XCTest

@MainActor final class StudioSyncedFilamentRoutingUITests: XCTestCase {
    func testExplicitSyncShowsReportedSlotAndSensorAndGroupingDoesNotChangeIt() throws {
        try verifyRouting(accessibilityLarge: false)
    }
    func testRoutingAtAccessibilityLarge() throws {
        try verifyRouting(accessibilityLarge: true)
    }
    private func verifyRouting(accessibilityLarge: Bool) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic Device fixture is simulator-only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync-routing"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        XCUIDevice.shared.orientation = .landscapeLeft
        if accessibilityLarge { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] }
        app.launch()
        let panel = ready(app.buttons["sidebar.toggle"])
        if (panel.value as? String) == "Hidden" { panel.tap() }
        XCTAssertEqual(panel.value as? String, "Shown")
        let row = ready(app.inspectorButton("profiles.filament.open"))
        // Before Sync the row says only what is known: no slot, no nozzle, and
        // no "Unknown" label (the owner asked for that label to go, 10 Nov 2026).
        let before = row.value as? String ?? ""
        XCTAssertFalse(before.contains("Unknown"), before)
        XCTAssertFalse(before.contains("A1"), before)
        XCTAssertFalse(before.contains("Loaded"), before)
        ready(app.inspectorButton("profiles.printer.sync")).tap()
        let printer = app.inspectorButton("profiles.printer.open")
        let printerUpdated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (printer.value as? String ?? "").contains("H2C")
        }, object: printer)
        XCTAssertEqual(XCTWaiter.wait(for: [printerUpdated], timeout: 45), .completed)
        if accessibilityLarge { ready(app.navigationBars["Print setup"].buttons["Done"]).tap() }
        ready(app.buttons["workspace.device"]).tap()
        ready(app.buttons["device.filaments.syncToProject"]).tap()
        ready(app.buttons["sync.apply"]).tap()
        ready(app.buttons["workspace.prepare"]).tap()
        if accessibilityLarge { ready(app.buttons["sidebar.toggle"]).tap() }
        let routed = ready(app.inspectorButton("profiles.filament.open"))
        let value = routed.value as? String ?? ""
        XCTAssertTrue(value.contains("A1"), value)
        XCTAssertTrue(value.contains("Right"), value)
        XCTAssertTrue(value.contains("Loaded"), value)
        // Diagnostic capture precedes the unchanged original target assertions.
        let targetScreenshot = XCTAttachment(screenshot: app.screenshot())
        targetScreenshot.name = accessibilityLarge ? "compact-target-before-assert-AXLarge" : "compact-target-before-assert-normal"
        targetScreenshot.lifetime = .keepAlways
        self.add(targetScreenshot)
        let targetAX = XCTAttachment(string: app.debugDescription)
        targetAX.name = "compact-target-before-assert-AX"
        targetAX.lifetime = .keepAlways
        self.add(targetAX)
        let targetFrames = XCTAttachment(string: "menu=\(routed.frame); color=\(app.inspectorButton("profiles.filament.color.1").frame); colorTree=\(app.inspectorButton("profiles.filament.color.1").debugDescription)")
        targetFrames.name = "compact-target-before-assert-frames"
        targetFrames.lifetime = .keepAlways
        self.add(targetFrames)
        XCTAssertGreaterThanOrEqual(routed.frame.height, 44)
        XCTAssertGreaterThanOrEqual(app.inspectorButton("profiles.filament.color.1").frame.height, 44)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = accessibilityLarge ? "compact-filaments-AXLarge" : "compact-filaments-normal"
        attachment.lifetime = .keepAlways
        add(attachment)
        ready(app.inspectorButton("grouping.summary")).tap()
        ready(app.buttons["grouping.mode.automatic"]).tap()
        ready(app.buttons["grouping.done"]).tap()
        let afterGrouping = ready(app.inspectorButton("profiles.filament.open")).value as? String ?? ""
        XCTAssertTrue(afterGrouping.contains("A1"), afterGrouping)
        XCTAssertTrue(afterGrouping.contains("Right"), afterGrouping)
        XCTAssertTrue(afterGrouping.contains("Loaded"), afterGrouping)
        if accessibilityLarge { ready(app.navigationBars["Print setup"].buttons["Done"]).tap() }
        ready(app.buttons["workspace.device"]).tap()
        ready(app.buttons["device.details.open"]).tap()
        ready(app.buttons["device.details.connection"]).tap()
        // Printer details › Connection: Disconnect is on the Manual tab, beside the printer's fields.
        let manual = ready(app.segmentedControls.buttons["Manual"])
        if !manual.isSelected { manual.tap() }
        let disconnect = app.buttons["device.disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 10))
        for _ in 0..<4 where !disconnect.isHittable { app.swipeUp() }
        ready(disconnect).tap()
        ready(app.buttons["connection.page.done"]).tap()
        ready(app.buttons["workspace.prepare"]).tap()
        if accessibilityLarge { ready(app.buttons["sidebar.toggle"]).tap() }
        let disconnected = ready(app.inspectorButton("profiles.filament.open")).value as? String ?? ""
        // Disconnected, the row claims nothing about the printer: no "Unknown"
        // label (removed at the owner's request, 10 Nov 2026) and no "Loaded".
        XCTAssertFalse(disconnected.contains("Unknown"), disconnected)
        XCTAssertFalse(disconnected.contains("Loaded"), disconnected)
        let color = ready(app.inspectorButton("profiles.filament.color.1"))
        XCTAssertGreaterThanOrEqual(color.frame.width, 44)
        XCTAssertGreaterThanOrEqual(color.frame.height, 44)
        color.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)).tap()
        let pickerAX = XCTAttachment(string: app.debugDescription)
        pickerAX.name = "compact-color-edge-tap-AX"; pickerAX.lifetime = .keepAlways; add(pickerAX)
        let pickerScreenshot = XCTAttachment(screenshot: app.screenshot())
        pickerScreenshot.name = "compact-color-edge-tap"; pickerScreenshot.lifetime = .keepAlways; add(pickerScreenshot)
        XCTAssertTrue(app.buttons["Spectrum"].waitForExistence(timeout: 10), "The native colour picker should open from the edge of the target")
        #endif
    }
    @discardableResult private func ready(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(element.waitForExistence(timeout: 10), file: file, line: line)
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 10), .completed, file: file, line: line)
        return element
    }
}
