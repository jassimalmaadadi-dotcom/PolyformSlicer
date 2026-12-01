import XCTest

/// AMS / filament setup against the simulator-only "filament" test printer
/// (StudioFilamentUIFixture). No real printer or network is involved.
final class StudioFilamentUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testTrackSwitchRequiresDestinationAndShowsActualLoadedSide() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic printer only.")
        #else
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "filament-track-switch"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap()
        let loaded = element("device.filaments.slot.A2")
        XCTAssertTrue(loaded.waitForExistence(timeout: 15)); loaded.tap()
        XCTAssertTrue(element("filament.slot.sheet").waitForExistence(timeout: 10), "One tap opens the selected spool")
        element("filament.slot.close").tap()
        XCTAssertTrue(element("filament.slot.sheet").waitForNonExistence(timeout: 10))
        XCTAssertTrue(loaded.isSelected, "The selected spool survives sheet dismissal")
        element("device.filaments.load").tap()
        let left = app.buttons["filament.destination.1"], right = app.buttons["filament.destination.0"]
        XCTAssertTrue(left.waitForExistence(timeout: 10))
        XCTAssertTrue(left.isEnabled); XCTAssertFalse(right.isEnabled)
        XCTAssertFalse(element("filament.change.card").exists, "Opening the chooser sends no load")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "track-switch-choose-destination"; shot.lifetime = .keepAlways; add(shot)
        let count = element("filament.fixture.commandCount")
        XCTAssertEqual(count.value as? String, "0")
        left.tap()
        XCTAssertTrue(element("filament.confirm.load").waitForExistence(timeout: 5))
        XCTAssertEqual(count.value as? String, "0", "No command before confirm")
        app.alerts.buttons["Cancel"].tap()
        XCTAssertEqual(count.value as? String, "0", "Cancel sends no command")
        left.tap()
        XCTAssertTrue(element("filament.confirm.load").waitForExistence(timeout: 5))
        element("filament.confirm.load").tap()
        XCTAssertTrue(element("filament.change.card").waitForExistence(timeout: 10))
        XCTAssertEqual(count.value as? String, "1", "Confirm sends once to the fake transport")
        #endif
    }

    @MainActor
    func testFilamentSetupScreens() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator test printer only.")
        #else
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "filament"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
        }
        func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        sleep(2)
        app.buttons["workspace.device"].tap(); sleep(3)
        shot("40-device-filaments")

        // Third-party spool: the slot editor.
        let a3 = element("device.filaments.slot.A3")
        XCTAssertTrue(a3.waitForExistence(timeout: 10), "Slots are tappable on a local connection")
        // One tap both selects the spool and opens its existing editor.
        a3.tap()
        XCTAssertTrue(element("filament.slot.sheet").waitForExistence(timeout: 10))
        sleep(3); shot("41-slot-editor-third-party")
        element("filament.slot.close").tap()
        XCTAssertTrue(element("filament.slot.sheet").waitForNonExistence(timeout: 10))
        XCTAssertTrue(a3.isSelected, "Selection remains available to the card Load and Unload actions")

        // RFID spool: read-only info, flow dynamics and Load.
        element("device.filaments.slot.A1").tap()
        XCTAssertTrue(element("filament.slot.sheet").waitForExistence(timeout: 10))
        sleep(3); shot("42-slot-rfid")
        let load = element("filament.slot.load")
        XCTAssertTrue(load.waitForExistence(timeout: 5))
        XCTAssertTrue(load.isEnabled, "A1 can be loaded into the right nozzle")
        // A load must be confirmed, and cancel never reaches the fake transport.
        load.tap()
        XCTAssertTrue(element("filament.confirm.load").waitForExistence(timeout: 5))
        app.alerts.buttons["Cancel"].tap()
        XCTAssertTrue(element("filament.slot.sheet").exists, "Cancel keeps the slot editor open")
        load.tap()
        XCTAssertTrue(element("filament.confirm.load").waitForExistence(timeout: 5))
        element("filament.confirm.load").tap()
        shot("43-load-started")
        // The sheet closes once the printer accepts Load, so the progress card is in view.
        XCTAssertTrue(element("filament.slot.sheet").waitForNonExistence(timeout: 10), "Load closes the slot sheet")
        XCTAssertTrue(element("filament.change.card").waitForExistence(timeout: 10), "Progress shows while the printer changes filament")
        sleep(2); shot("44-filament-change-progress")
        // The test printer finishes after five 1.5 s steps.
        let finished = NSPredicate(format: "exists == false")
        expectation(for: finished, evaluatedWith: element("filament.change.card"))
        waitForExpectations(timeout: 20)
        shot("45-after-load")

        // External spool (Ext-L TPU) into the empty left nozzle: the printer
        // stops and asks whether filament came out; the answer is confirmed.
        let ext = element("device.filaments.slot.Ext-L")
        if !ext.exists {
            // External spools sit behind the unit picker's last segment.
            let units = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'device.filaments.unit.'"))
            if units.count > 0 { units.element(boundBy: units.count - 1).tap(); sleep(1) }
        }
        if !ext.isHittable { app.swipeUp(); sleep(1) }
        ext.tap()
        XCTAssertTrue(element("filament.slot.sheet").waitForExistence(timeout: 10))
        let loadExt = element("filament.slot.load")
        XCTAssertTrue(loadExt.waitForExistence(timeout: 5))
        loadExt.tap()
        XCTAssertTrue(element("filament.confirm.load").waitForExistence(timeout: 5))
        element("filament.confirm.load").tap()
        XCTAssertTrue(element("filament.slot.sheet").waitForNonExistence(timeout: 10), "Load closes the slot sheet")
        let proceed = element("filament.change.continue")
        XCTAssertTrue(proceed.waitForExistence(timeout: 15), "The printer's 'did filament come out?' prompt is offered")
        sleep(1); shot("45b-external-confirm-prompt")
        // Continue answers the printer's own question, so it sends on the tap.
        proceed.tap()
        XCTAssertFalse(element("filament.confirm.continue").waitForExistence(timeout: 2), "Continue doesn't ask again")
        expectation(for: finished, evaluatedWith: element("filament.change.card"))
        waitForExpectations(timeout: 15)
        app.swipeDown(); sleep(1)

        // AMS settings.
        element("device.filaments.amsSettings").tap()
        XCTAssertTrue(element("ams.settings.close").waitForExistence(timeout: 10))
        sleep(1); shot("46-ams-settings")
        element("ams.settings.close").tap(); sleep(1)

        // Drying: AMS HT is drying in the test printer.
        // Redesign: Dry acts on the unit chosen in the Filament card's unit picker.
        element("device.filaments.unit.128").tap(); sleep(1)
        let dry = element("device.ams.dry.128")
        if !dry.isHittable { app.swipeUp(); sleep(1) }
        XCTAssertTrue(dry.waitForExistence(timeout: 5))
        dry.tap()
        XCTAssertTrue(element("drying.close").waitForExistence(timeout: 10))
        sleep(2); shot("47-drying-active")
        element("drying.close").tap(); sleep(1)
        element("device.filaments.unit.0").tap(); sleep(1)
        element("device.ams.dry.0").tap()
        XCTAssertTrue(element("drying.close").waitForExistence(timeout: 10))
        sleep(3); shot("48-drying-idle")
        element("drying.close").tap()
        #endif
    }
}
