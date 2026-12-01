import XCTest

/// Device shell (printer bar, pages, ⋯ menu), the wider camera hero on the
/// left, one Controls card on the right, one Pause/Stop pair, and the
/// printer-mode line. Simulator test printers only; no real printer.
@MainActor
final class StudioRedesignDeviceUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    private func launch(device fixture: String, controller: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = fixture
        if let controller { app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = controller }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        sleep(2)
        app.buttons["workspace.device"].tap()
        sleep(2)
        return app
    }

    @MainActor private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    @MainActor
    func testShellGeometryMenuPagesAndModeLine() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator test printer only.")
        #else
        let app = launch(device: "filament")
        let bar = element(app, "device.printerBar")
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        XCTAssertTrue(element(app, "controls.card").waitForExistence(timeout: 10), "The test printer connects on its own")
        shot("E1-01-device-status")
        XCTAssertEqual(bar.frame.height, 56, accuracy: 1, "Printer bar is 56 pt")
        let right = element(app, "controls.card")
        let left = element(app, "device.camera.hero")
        XCTAssertTrue(right.exists); XCTAssertTrue(left.exists)
        XCTAssertGreaterThanOrEqual(right.frame.width, 360)
        XCTAssertGreaterThan(left.frame.width, right.frame.width)
        XCTAssertEqual(left.frame.width / (left.frame.width + right.frame.width), 0.70, accuracy: 0.04)
        XCTAssertEqual(right.frame.minX - left.frame.maxX, 16, accuracy: 2)
        XCTAssertEqual(left.frame.minY, right.frame.minY, accuracy: 1)
        // The camera has its own 16:9 surface; the job summary is below it.
        let camera = element(app, "device.camera.availability")
        let summary = element(app, "device.camera.summary")
        let filament = element(app, "device.filaments")
        XCTAssertTrue(camera.exists); XCTAssertTrue(summary.exists); XCTAssertTrue(filament.exists)
        XCTAssertEqual(camera.frame.width / camera.frame.height, 16.0 / 9.0, accuracy: 0.03)
        XCTAssertGreaterThanOrEqual(summary.frame.minY, camera.frame.maxY - 1)
        XCTAssertTrue(left.frame.contains(camera.frame)); XCTAssertTrue(left.frame.contains(summary.frame))
        XCTAssertGreaterThanOrEqual(filament.frame.minY, max(left.frame.maxY, right.frame.maxY) - 1)
        XCTAssertGreaterThan(filament.frame.width, right.frame.width)
        XCTAssertEqual(app.staticTexts["device.connection.status"].label, "Connected")
        XCTAssertFalse(app.buttons["device.connection.open"].exists)
        XCTAssertFalse(element(app, "device.tab.status").frame.minX < bar.frame.minX, "Tabs live in the printer bar")
        XCTAssertLessThanOrEqual(element(app, "device.tab.status").frame.maxY, bar.frame.maxY + 1)

        // The unavailable camera keeps the hero and offers one clear setup action.
        let setup = app.buttons["device.camera.setup"]
        XCTAssertEqual(app.buttons.matching(identifier: "device.camera.setup").count, 1)
        XCTAssertTrue(setup.isEnabled); XCTAssertGreaterThanOrEqual(setup.frame.height, 44)
        XCTAssertTrue(left.frame.contains(setup.frame))
        XCTAssertFalse(app.buttons["device.camera.play"].exists, "An unavailable camera offers setup rather than Play")
        let cameraOptions = app.buttons["device.camera.options"]
        XCTAssertGreaterThanOrEqual(cameraOptions.frame.height, 44)
        cameraOptions.tap()
        XCTAssertTrue(app.buttons["device.camera.timelapse"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["device.camera.recording"].exists)
        // Tapping the current page dismisses the menu without choosing a media action.
        app.buttons["device.tab.status"].tap()
        XCTAssertTrue(app.buttons["device.camera.timelapse"].waitForNonExistence(timeout: 5))

        // A single spool tap opens its sheet; dismissing it preserves the action target.
        let slot = app.buttons["device.filaments.slot.A1"]
        let workspace = app.scrollViews["device.workspace"]
        for _ in 0..<6 where !slot.isHittable { workspace.swipeUp(velocity: .slow) }
        XCTAssertTrue(slot.isHittable); slot.tap()
        XCTAssertTrue(element(app, "filament.slot.sheet").waitForExistence(timeout: 10))
        app.buttons["filament.slot.close"].firstMatch.tap()
        XCTAssertTrue(element(app, "filament.slot.sheet").waitForNonExistence(timeout: 10))
        XCTAssertTrue(slot.isSelected)

        // Routine mode details stay off the main control page; values are never guessed.
        let mode = element(app, "device.mode.line")
        XCTAssertFalse(mode.exists)
        element(app, "device.details.open").tap()
        XCTAssertTrue(app.buttons["device.details.close"].waitForExistence(timeout: 10))
        let detailsForm = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch
            : app.scrollViews.matching(NSPredicate(format: "identifier != %@", "device.workspace")).firstMatch
        XCTAssertTrue(detailsForm.exists, "Scroll the presented Details form, not the underlying Device workspace")
        for _ in 0..<3 where !mode.isHittable { detailsForm.swipeUp(velocity: .slow) }
        XCTAssertTrue(mode.exists)
        XCTAssertTrue(mode.label.lowercased().contains("not reported"), mode.label)
        let help = app.buttons["device.mode.help"]
        for _ in 0..<6 where !help.isHittable { detailsForm.swipeUp(velocity: .slow) }
        XCTAssertTrue(help.isHittable); help.tap()
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", "Hide help"), object: help)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 5), .completed, "The help state must toggle before scrolling")
        let helpCard = element(app, "device.mode.helpCard")
        let helpHeading = app.staticTexts["How to switch modes on your H2C"]
        // Form rows are lazy. Bring the expanded card into the Details viewport
        // before requiring its accessibility element and recording the screenshot.
        for _ in 0..<8 {
            if helpCard.exists, helpHeading.isHittable,
               helpCard.frame.intersection(detailsForm.frame).height >= min(180, helpCard.frame.height) { break }
            detailsForm.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(helpCard.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(helpCard.frame.height, 0)
        XCTAssertTrue(helpHeading.isHittable)
        XCTAssertGreaterThanOrEqual(helpCard.frame.intersection(detailsForm.frame).height, min(180, helpCard.frame.height))
        shot("E1-02-mode-help")
        for _ in 0..<8 where !help.isHittable { detailsForm.swipeDown(velocity: .slow) }
        XCTAssertTrue(help.isHittable); XCTAssertEqual(help.label, "Hide help"); help.tap()
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", "How to switch modes"), object: help)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 5), .completed)
        XCTAssertTrue(helpCard.waitForNonExistence(timeout: 5))

        // Details from the printer name.
        shot("E1-03-details")
        app.buttons["device.details.close"].tap()
        XCTAssertTrue(app.buttons["device.details.close"].waitForNonExistence(timeout: 5))

        // ⋯ holds the pages that were on the rail.
        element(app, "device.more").tap()
        XCTAssertTrue(app.buttons["device.connection.settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["device.printOptions.open"].exists)
        XCTAssertTrue(app.buttons["device.calibration.open"].exists)
        shot("E1-04-more-menu")
        app.buttons["device.printOptions.open"].tap()
        XCTAssertTrue(element(app, "options.close").waitForExistence(timeout: 10))
        element(app, "options.close").tap(); sleep(1)

        // Tabs switch pages; the Assistant badge counts printer alerts.
        element(app, "device.tab.storage").tap(); sleep(2)
        shot("E1-05-storage")
        element(app, "device.tab.update").tap()
        XCTAssertTrue(element(app, "firmware.page").waitForExistence(timeout: 10))
        element(app, "device.tab.assistant").tap()
        XCTAssertTrue(element(app, "assistant.page").waitForExistence(timeout: 10))
        let inject = element(app, "assistant.fixture.inject.0300800A")
        var tries = 0
        while !inject.isHittable && tries < 6 { app.swipeUp(); tries += 1 }
        if inject.exists {
            inject.tap(); sleep(2)
            app.swipeDown(); app.swipeDown()
            let tab = app.buttons["device.tab.assistant"]
            XCTAssertTrue((tab.value as? String ?? "").contains("printer alert"), "Badge: \(String(describing: tab.value))")
            shot("E1-06-assistant-badge")
        }
        element(app, "device.tab.status").tap()
        XCTAssertTrue(element(app, "controls.card").waitForExistence(timeout: 10))
        // No rail: Print options lives only in the menu.
        XCTAssertFalse(app.buttons["device.printOptions.open"].exists)
        #endif
    }

    @MainActor
    func testOnePauseStopPairPauseAtOnceStopAsksOnce() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator test printer only.")
        #else
        let app = launch(device: "task-controls", controller: "task-controls-offline")
        let connect = app.buttons["device.connection.open"]
        XCTAssertTrue(connect.waitForExistence(timeout: 15))
        if connect.isEnabled { connect.tap() }
        let pause = app.buttons["device.job.pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 20))
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: pause)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 20), .completed)
        XCTAssertEqual(app.buttons.matching(identifier: "device.job.pause").count, 1, "One Pause/Stop pair")
        XCTAssertEqual(app.buttons.matching(identifier: "device.job.stop").count, 1)
        let stop = app.buttons["device.job.stop"]
        let summary = element(app, "device.camera.summary")
        for control in [pause, stop] {
            XCTAssertGreaterThanOrEqual(control.frame.width, 128)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            XCTAssertTrue(summary.frame.contains(control.frame), "Print actions stay in the job summary")
        }
        XCTAssertFalse(pause.frame.intersects(stop.frame))
        XCTAssertTrue(element(app, "device.job.progress").exists || element(app, "device.job.title").exists)
        shot("E1-10-print-card")

        pause.tap()
        XCTAssertFalse(app.buttons["device.job.confirmStop"].exists, "Pause sends with no question")
        let resume = app.buttons["device.job.resume"]
        XCTAssertTrue(resume.waitForExistence(timeout: 15))
        shot("E1-11-paused")
        let resumeEnabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: resume)
        XCTAssertEqual(XCTWaiter.wait(for: [resumeEnabled], timeout: 20), .completed)
        resume.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 15))

        let stopEnabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: stop)
        XCTAssertEqual(XCTWaiter.wait(for: [stopEnabled], timeout: 20), .completed)
        stop.tap()
        let confirm = app.buttons["device.job.confirmStop"], keep = app.buttons["device.job.cancelStop"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "Stop asks once, inline")
        shot("E1-12-stop-confirm-row")
        keep.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["device.job.state"].label, "Printing", "Keep printing keeps printing")
        stop.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Stopped"),
                                                object: app.staticTexts["device.job.state"])
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 15), .completed)
        shot("E1-13-stopped")
        #endif
    }

    @MainActor
    func testHotendReviewLinksToHotendsTab() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator test printer only.")
        #else
        let app = launch(device: "monitoring")
        let review = app.buttons["device.hotendRack.review"]
        XCTAssertTrue(review.waitForExistence(timeout: 15), "Rack needing review shows one line on Status")
        XCTAssertTrue(element(app, "device.hotendRack").exists)
        shot("E1-20-hotend-line")
        review.tap()
        XCTAssertTrue(element(app, "hotends.page").waitForExistence(timeout: 10))
        shot("E1-21-hotends-page")
        #endif
    }
}
