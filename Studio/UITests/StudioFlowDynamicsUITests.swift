import XCTest

/// Device > Calibration > Flow dynamics, end to end against the simulator-only
/// "flow-dynamics" test printer. The engine step is stood in for by the
/// UI-test calibration fixture (a synthetic calibration file); the upload goes
/// to the test printer's in-memory USB stick. No real printer, no network.
/// Screenshots for the owner: fd-01-method ... fd-07-done.
final class StudioFlowDynamicsUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    /// `project`: open the offline cube project first, so Start asks before replacing it.
    @MainActor
    private func launch(project: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        if project { app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube" }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "flow-dynamics"
        app.launchEnvironment["STUDIO_UI_TEST_CALIBRATION_FIXTURE"] = "1"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Dark"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        return app
    }

    @MainActor
    private func openWizard(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        sleep(2)
        app.buttons["workspace.device"].tap(); sleep(3)
        element("device.more", app).tap()
        XCTAssertTrue(app.buttons["device.calibration.open"].waitForExistence(timeout: 10))
        app.buttons["device.calibration.open"].tap()
        XCTAssertTrue(element("calibration.sheet", app).waitForExistence(timeout: 10))
        let open = element("calibration.flow.open", app)
        XCTAssertTrue(open.waitForExistence(timeout: 10), "The Flow dynamics card is on the Calibration sheet")
        var tries = 0
        while !open.isHittable && tries < 4 { element("calibration.sheet", app).swipeUp(); tries += 1 }
        let ready = NSPredicate(format: "isEnabled == true")
        expectation(for: ready, evaluatedWith: open)
        waitForExpectations(timeout: 15)
        open.tap()
        XCTAssertTrue(element("flow.wizard", app).waitForExistence(timeout: 10))
        sleep(1)
    }

    @MainActor
    private func element(_ id: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    @MainActor
    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    @MainActor
    private func waitForLabel(_ element: XCUIElement, _ label: String, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "label == %@", label)
        let result = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout)
        return result == .completed
    }

    @MainActor
    func testAutomaticEndToEnd() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator test printer only.")
        #else
        let app = launch(project: true)
        openWizard(app)

        // P1: both methods (fun bits 7 and 40).
        XCTAssertTrue(element("flow.method.automatic", app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("flow.method.byEye", app).exists)
        element("flow.method.automatic", app).tap()
        shot("fd-01-method")
        element("flow.next", app).tap()

        // P2: two slots, one per nozzle; Next only once something is chosen.
        XCTAssertTrue(element("flow.nozzle.1", app).waitForExistence(timeout: 5))
        XCTAssertFalse(element("flow.next", app).isEnabled, "Next waits for a filament")
        element("flow.slot.0-1", app).tap()
        element("flow.slot.128-0", app).tap()
        XCTAssertTrue(element("flow.next", app).isEnabled)
        sleep(1); shot("fd-02-filaments")
        element("flow.next", app).tap()

        // P3: the open project has objects, so Start first asks before
        // replacing it (Cancel builds nothing); then it slices locally and asks.
        XCTAssertTrue(element("flow.start", app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("flow.summary.0-1", app).exists)
        XCTAssertTrue(element("flow.summary.128-0", app).exists)
        sleep(1); shot("fd-03-ready")
        element("flow.start", app).tap()
        XCTAssertTrue(app.buttons["flow.replace.confirm"].waitForExistence(timeout: 10), "Replace the current project? comes first")
        XCTAssertFalse(app.buttons["flow.confirm.start"].exists, "nothing is built before the answer")
        sleep(1); shot("fd-03c-replace")
        app.buttons["flow.replace.cancel"].firstMatch.tap()
        sleep(2)
        XCTAssertFalse(app.buttons["flow.confirm.start"].exists, "Cancel builds nothing")
        XCTAssertTrue(element("flow.start", app).exists, "Cancel stays on the ready page")
        element("flow.start", app).tap()
        XCTAssertTrue(app.buttons["flow.replace.confirm"].waitForExistence(timeout: 10))
        app.buttons["flow.replace.confirm"].firstMatch.tap()
        XCTAssertTrue(app.buttons["flow.confirm.start"].waitForExistence(timeout: 20), "Starting asks first")
        sleep(1); shot("fd-04-confirm")
        app.buttons["flow.confirm.cancel"].firstMatch.tap()
        sleep(2)
        XCTAssertTrue(element("flow.start", app).exists, "Cancel stays on the ready page")
        XCTAssertFalse(element("flow.progress", app).exists, "Cancel starts nothing")

        // Start for real: one confirmation, then the run.
        element("flow.start", app).tap()
        XCTAssertTrue(app.buttons["flow.confirm.start"].waitForExistence(timeout: 20))
        app.buttons["flow.confirm.start"].firstMatch.tap()
        XCTAssertTrue(element("flow.progress", app).waitForExistence(timeout: 30), "The run page follows the print")
        XCTAssertTrue(waitForLabel(element("flow.run.title", app), "Calibrating", timeout: 30))
        sleep(2); shot("fd-05-running")

        // P5a: one measured result, one failed. A2 was tapped first, but the
        // print's filament 1 is HT-A (left nozzle first, from the engine's
        // answer): the test printer measures its first filament.
        XCTAssertTrue(element("flow.result.k.0", app).waitForExistence(timeout: 60), "Results after FINISH")
        XCTAssertTrue(element("flow.result.failed.1", app).exists, "The failed row reads No result")
        XCTAssertEqual(element("flow.result.name.0", app).value as? String, "Bambu PETG HF · HT-A · Left", "plain default name")
        sleep(1); shot("fd-06-results")
        element("flow.save", app).tap()

        // P6: saved, and the slot uses it.
        XCTAssertTrue(element("flow.done.row.128-0", app).waitForExistence(timeout: 20), "HT-A was measured, as the AMS mapping said")
        XCTAssertTrue(element("flow.done.k.128-0", app).waitForExistence(timeout: 10), "The report's tray shows the new result")
        XCTAssertEqual(element("flow.heading", app).label, "Saved to the printer.")
        sleep(1); shot("fd-07-done")
        element("flow.finish", app).tap()
        XCTAssertTrue(element("calibration.sheet", app).waitForExistence(timeout: 10))
        #endif
    }

    @MainActor
    func testByEyeEndToEnd() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator test printer only.")
        #else
        let app = launch()
        openWizard(app)
        element("flow.method.byEye", app).tap()
        shot("fd-01b-method-by-eye")
        element("flow.next", app).tap()

        XCTAssertTrue(element("flow.pattern", app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("flow.range.start", app).exists)
        element("flow.slot.0-0", app).tap()
        XCTAssertTrue(element("flow.next", app).isEnabled)
        sleep(1); shot("fd-02b-filament-by-eye")
        element("flow.next", app).tap()

        XCTAssertTrue(element("flow.summary.range", app).waitForExistence(timeout: 5))
        sleep(1); shot("fd-03b-ready-by-eye")
        element("flow.start", app).tap()
        XCTAssertTrue(app.buttons["flow.confirm.start"].waitForExistence(timeout: 20))
        app.buttons["flow.confirm.start"].firstMatch.tap()
        XCTAssertTrue(element("flow.progress", app).waitForExistence(timeout: 30))
        XCTAssertTrue(waitForLabel(element("flow.run.title", app), "Calibrating", timeout: 30))
        shot("fd-05b-running-by-eye")

        let value = element("flow.manual.k", app)
        XCTAssertTrue(value.waitForExistence(timeout: 60), "The by-eye page after FINISH")
        sleep(1); shot("fd-06b-read-by-eye")
        value.tap()
        value.typeText("0.025")
        sleep(1); shot("fd-06c-typed-by-eye")
        let nativeKeypads = app.popovers.containing(.key, identifier: "0")
            .containing(.key, identifier: "1")
        if nativeKeypads.firstMatch.exists {
            XCTAssertEqual(nativeKeypads.count, 1, "One native numeric popover must be identified")
            // A tap on this inert label dismisses the popover without spending the Save tap.
            app.staticTexts["Best value"].tap()
            XCTAssertTrue(nativeKeypads.firstMatch.waitForNonExistence(timeout: 5))
        }
        if !element("flow.save", app).isHittable {
            // The decimal pad has no return key: its hide key puts the footer back in reach.
            XCTAssertTrue(app.studioHideVisibleKeyboard(timeout: 5),
                          "A visible keyboard must have an on-screen, hittable Hide button and dismiss")
            sleep(1)
        }
        XCTAssertEqual(value.value as? String, "0.025", "Dismissing the popover preserves the typed value")
        XCTAssertFalse(nativeKeypads.firstMatch.exists, "The native keypad must be gone before Save")
        XCTAssertTrue(element("flow.save", app).isHittable)
        element("flow.save", app).tap()
        XCTAssertTrue(element("flow.done.row.0-0", app).waitForExistence(timeout: 20))
        XCTAssertEqual(element("flow.heading", app).label, "Saved to the printer.")
        sleep(1); shot("fd-07b-done-by-eye")
        element("flow.finish", app).tap()
        XCTAssertTrue(element("calibration.sheet", app).waitForExistence(timeout: 10))
        #endif
    }
}
