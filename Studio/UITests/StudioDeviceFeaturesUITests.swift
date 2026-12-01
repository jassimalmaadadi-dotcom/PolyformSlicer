import XCTest

/// Print controls, print options, printer errors / Assistant and the firmware
/// page against the simulator-only "filament" test printer. No real printer.
final class StudioDeviceFeaturesUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testDeviceFeatureScreens() throws {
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
        func reveal(_ e: XCUIElement) { var tries = 0; while !e.isHittable && tries < 6 { app.swipeUp(); tries += 1 } }

        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        sleep(2)
        app.buttons["workspace.device"].tap(); sleep(3)

        // Controls: the direct local panel.
        let card = element("controls.card")
        XCTAssertTrue(card.waitForExistence(timeout: 10), "Controls show on a local connection")
        shot("50-controls")
        let rightNozzle = element("controls.temp.nozzle.right")
        XCTAssertTrue(rightNozzle.waitForExistence(timeout: 5), "The temperature tile opens Bambu's setting")
        rightNozzle.tap()
        XCTAssertTrue(element("controls.temp.editor").waitForExistence(timeout: 5), "The tile opens the editor in place")
        sleep(1); shot("51-temperature-editor")
        for _ in 0..<3 { if element("controls.temp.increase").exists { element("controls.temp.increase").tap() } }
        // Like Bambu's temperature field: Set sends at once, no second question.
        let set = element("controls.temp.set")
        XCTAssertTrue(set.waitForExistence(timeout: 3))
        set.tap()
        XCTAssertFalse(element("controls.confirm.nozzle").waitForExistence(timeout: 2), "Setting a temperature doesn't ask again")
        sleep(3)
        shot("53-after-heat")
        let close = element("controls.temp.close")
        if close.exists { close.tap(); sleep(1) }

        let fansTab = app.buttons["controls.tab.fans"]
        reveal(fansTab); XCTAssertTrue(fansTab.exists); fansTab.tap()
        let light = app.switches["controls.light.toggle"]
        reveal(light)
        if light.exists && light.isEnabled {
            light.tap(); sleep(2)
            XCTAssertFalse(element("controls.confirm.light").exists, "The lamp switch sends on the tap")
        }
        let motionTab = app.buttons["controls.tab.motion"]
        reveal(motionTab); XCTAssertTrue(motionTab.exists); motionTab.tap()
        // A homed axis moves on the tap.
        let home = element("controls.jog.home")
        reveal(home)
        if home.exists && home.isEnabled {
            home.tap()
            let confirmHome = element("controls.confirm.home")
            XCTAssertTrue(confirmHome.waitForExistence(timeout: 5), "Auto homing asks, as in Bambu Studio")
            shot("54-home-confirmation")
            confirmHome.tap(); sleep(2)
        }
        let jog = element("controls.jog.xPlus10")
        reveal(jog)
        if jog.exists && jog.isEnabled {
            jog.tap()
            XCTAssertFalse(element("controls.confirm.jog").waitForExistence(timeout: 2), "Jogging doesn't ask")
        }
        shot("55-controls-after")
        app.swipeDown(); app.swipeDown(); sleep(1)

        // Print options sheet (in the printer bar's ⋯ menu).
        element("device.more").tap()
        XCTAssertTrue(app.buttons["device.printOptions.open"].waitForExistence(timeout: 5))
        app.buttons["device.printOptions.open"].tap()
        XCTAssertTrue(element("options.close").waitForExistence(timeout: 10))
        sleep(2); shot("56-print-options")
        let spaghetti = element("options.spaghetti")
        if spaghetti.exists && spaghetti.isEnabled { spaghetti.tap(); sleep(3); shot("57-print-options-changed") }
        element("options.close").tap(); sleep(1)

        // Printer error + Assistant.
        element("device.tab.assistant").tap(); sleep(2)
        XCTAssertTrue(element("assistant.page").waitForExistence(timeout: 10))
        shot("58-assistant-empty")
        let inject = element("assistant.fixture.inject.0300800A")
        reveal(inject)
        XCTAssertTrue(inject.waitForExistence(timeout: 5))
        inject.tap(); sleep(2)
        app.swipeDown(); app.swipeDown(); sleep(1)
        XCTAssertTrue(element("errors.banner").waitForExistence(timeout: 10), "The printer error shows with Bambu's text")
        shot("59-error-banner")
        shot("60-assistant-with-alert")

        // Hotends: toolhead and rack (moving the rack asks first).
        element("device.tab.hotends").tap(); sleep(2)
        XCTAssertTrue(element("hotends.page").waitForExistence(timeout: 10))
        shot("63-hotends")
        let readAll = element("hotends.rack.readAll")
        if readAll.exists && readAll.isEnabled {
            readAll.tap(); sleep(2)
            XCTAssertFalse(element("hotends.confirm.ok").exists, "Reading the rack sends on the tap, as in Bambu Studio")
            shot("64-hotends-reading")
        }

        // Storage: the USB stick (test printer files).
        element("device.tab.storage").tap(); sleep(3)
        shot("65-storage")

        // Calibration sheet (⋯ menu).
        element("device.more").tap()
        XCTAssertTrue(app.buttons["device.calibration.open"].waitForExistence(timeout: 5))
        app.buttons["device.calibration.open"].tap()
        XCTAssertTrue(element("calibration.sheet").waitForExistence(timeout: 10))
        sleep(2); shot("66-calibration")
        let start = element("calibration.start")
        if start.exists && start.isEnabled {
            start.tap()
            XCTAssertTrue(element("calibration.confirm.start").waitForExistence(timeout: 5), "Calibration asks first")
            shot("67-calibration-confirmation")
            element("calibration.confirm.cancel").tap(); sleep(1)
        }
        element("calibration.close").tap(); sleep(1)

        // Firmware page (read-only).
        element("device.tab.update").tap(); sleep(2)
        XCTAssertTrue(element("firmware.page").waitForExistence(timeout: 10))
        shot("61-firmware")
        let refresh = element("firmware.refresh")
        if refresh.exists && refresh.isEnabled {
            refresh.tap()
            _ = element("firmware.available").waitForExistence(timeout: 10)
            sleep(1); shot("62-firmware-after-refresh")
        }
        #endif
    }

    /// Navigation only, with a gated synthetic transport. No settings toggles,
    /// camera requests or printer-command controls are activated by this test.
    @MainActor
    func testDeviceMoreStaysOpenDuringSyntheticReportsAndOpensPrintOptionsOnce() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator-only synthetic dropdown fixture.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "dropdown-stream"
        app.launchEnvironment["STUDIO_UI_TEST_DROPDOWN_REPORTS"] = "1"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }

        let workspace = app.buttons["workspace.device"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 120))
        workspace.tap()
        let probe = app.staticTexts["device.dropdownFixture.evidence"]
        XCTAssertTrue(probe.waitForExistence(timeout: 10))
        func evidence() -> [String: Any]? {
            guard probe.exists, let value = probe.value as? String, let data = value.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (evidence()?["reports"] as? Int ?? 0) >= 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        let before = try XCTUnwrap(evidence())
        XCTAssertEqual(before["fixture"] as? String, "dropdown-stream")
        XCTAssertEqual(before["transport"] as? String, "synthetic")
        XCTAssertEqual(before["network_client_created"] as? Bool, false)
        XCTAssertEqual(before["rejected_commands"] as? Int, 0)

        let more = app.buttons["device.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        more.tap()
        let printOptions = app.buttons["device.printOptions.open"]
        XCTAssertTrue(printOptions.waitForExistence(timeout: 5))
        let openedAt = Date().timeIntervalSinceReferenceDate
        func attach(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = name; shot.lifetime = .keepAlways; add(shot)
        }
        attach("dropdown-open-before-reports")
        var disappeared = false
        let remainedOpen = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard printOptions.exists else { disappeared = true; return true }
            return Date().timeIntervalSinceReferenceDate - openedAt >= 5
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [remainedOpen], timeout: 10), .completed)
        XCTAssertFalse(disappeared, "One opening must survive repeated display/freshness reports")
        XCTAssertTrue(printOptions.isHittable)
        attach("dropdown-open-after-reports")
        let closedAt = Date().timeIntervalSinceReferenceDate
        printOptions.tap() // Harmless sheet navigation, exactly one tap.
        let close = app.buttons["options.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertFalse(printOptions.exists, "The menu should close after its choice")
        close.tap()
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        XCTAssertFalse(close.exists, "One Done action closes the one sheet")
        let after = try XCTUnwrap(evidence())
        let times = (after["report_times"] as? [NSNumber] ?? []).map(\.doubleValue)
        XCTAssertGreaterThanOrEqual(times.filter { $0 >= openedAt && $0 <= closedAt }.count, 4,
                                    "Several actual reports must overlap the open popup")
        XCTAssertEqual(after["rejected_commands"] as? Int, 0)
        #endif
    }

}
