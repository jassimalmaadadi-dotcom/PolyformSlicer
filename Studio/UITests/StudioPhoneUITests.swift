import XCTest
import UIKit

/// Printer, Files and Tools on iPhone. These tests use offline fixtures on an iPhone simulator.
@MainActor final class StudioPhoneUITests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(fixture: String?, appearance: String = "Dark", session: String = UUID().uuidString,
                        extra: [String: String] = [:], largeText: Bool = false, legacyFixedFolds: Bool = false) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The iPhone app's screen tests run on an iPhone simulator.")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        var environment = ["STUDIO_UI_TEST_SESSION": session, "STUDIO_UI_TEST_KEYBOARD": "disconnected",
                           "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0", "STUDIO_UI_TEST_APPEARANCE": appearance,
                           "STUDIO_UI_TEST_PHONE_CALIBRATION_OPTIONS": "1"]
        if let fixture { environment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = fixture }
        environment.merge(extra) { $1 }
        app.launchEnvironment = environment
        if legacyFixedFolds {
            app.launchArguments += ["-studio.phone.folded.camera." + session, "YES",
                                    "-studio.phone.folded.print." + session, "YES",
                                    "-studio.phone.folded.filament." + session, "YES"]
        }
        if largeText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        addTeardownBlock { @MainActor [app] in app?.terminate() }
        XCTAssertTrue(app.tabBars.buttons["Printer"].waitForExistence(timeout: 60), "The iPhone app opens on its Printer tab")
    }

    private func item(_ identifier: String) -> XCUIElement { app.descendants(matching: .any)[identifier].firstMatch }
    private func section(_ name: String) -> XCUIElement { item("phone.section." + name) }
    private func printerDot(_ page: String) -> XCUIElement { app.buttons["phone.printer.page." + page] }

    private func showPrinterPage(_ page: String, file: StaticString = #filePath, line: UInt = #line) {
        let dot = printerDot(page)
        XCTAssertTrue(dot.waitForExistence(timeout: 10), page, file: file, line: line)
        if !dot.isSelected { dot.tap() }
        wait(dot, "selected == true", file: file, line: line)
    }

    private func printerCard(containing target: XCUIElement) -> XCUIElement? {
        guard target.exists,
              let page = ["print", "controls", "filament"].first(where: {
                  printerDot($0).exists && printerDot($0).isSelected
              }) else { return nil }
        let card = app.scrollViews["phone.printer.pageScroll." + page]
        guard card.exists else { return nil }
        let children = card.descendants(matching: .any)
        let id = target.identifier
        let match = id.isEmpty ? children.matching(NSPredicate(format: "label == %@", target.label)).firstMatch
            : children[id].firstMatch
        return match.exists ? card : nil
    }

    private func canReach(_ target: XCUIElement) -> Bool {
        if target.isHittable { return true }
        guard let card = printerCard(containing: target), !target.frame.isEmpty else { return false }
        let center = CGPoint(x: target.frame.midX, y: target.frame.midY)
        let viewport = card.frame.intersection(app.frame)
        return viewport.insetBy(dx: 1, dy: 1).contains(center)
    }

    private func tap(_ target: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        if target.isHittable {
            target.tap()
        } else {
            guard canReach(target) else {
                XCTFail("No visible touch point in the selected printer card", file: file, line: line)
                return
            }
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: target.frame.midX - app.frame.minX,
                                     dy: target.frame.midY - app.frame.minY)).tap()
        }
    }

    private func assertFixedSections(file: StaticString = #filePath, line: UInt = #line) {
        showPrinterPage("print", file: file, line: line)
        for name in ["camera", "print"] {
            let header = section(name)
            XCTAssertTrue(header.waitForExistence(timeout: 15), name, file: file, line: line)
            XCTAssertFalse(app.buttons["phone.section." + name].exists, "No folding action for " + name, file: file, line: line)
            XCTAssertEqual(header.value as? String, "Open", name, file: file, line: line)
        }
    }

    func testCameraAndPrintStayOpenWithLegacyFoldPreferences() throws {
        try launch(fixture: "filament", legacyFixedFolds: true)
        assertFixedSections()
        for name in ["camera", "print"] {
            let header = section(name)
            reveal(header)
            let frame = item("phone.card." + name).frame
            tap(header)
            assertSame(item("phone.card." + name).frame, frame, "A fixed header cannot fold " + name)
            XCTAssertEqual(header.value as? String, "Open")
        }
        XCTAssertTrue(item("device.job.state").exists)
        assertNoSlicer()
    }

    private func wait(_ element: XCUIElement, _ format: String, timeout: TimeInterval = 15,
                      file: StaticString = #filePath, line: UInt = #line) {
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)], timeout: timeout)
        XCTAssertEqual(result, .completed, format, file: file, line: line)
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    private func openControl(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        showPrinterPage("controls", file: file, line: line)
        let tab = app.buttons["phone.section." + name]
        XCTAssertTrue(tab.waitForExistence(timeout: 15), name, file: file, line: line)
        if !tab.isSelected {
            reveal(tab, file: file, line: line)
            tap(tab, file: file, line: line)
        }
        wait(tab, "selected == true AND value == 'Open'", file: file, line: line)
    }

    private func reveal(_ target: XCUIElement, towardStartIfMissing: Bool = false,
                        file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<8 where !canReach(target) {
            let surface = printerCard(containing: target)
                ?? app.scrollViews.allElementsBoundByIndex.first {
                    $0.isHittable && $0.identifier != "phone.printer.deck"
                } ?? app!
            if surface.identifier == "phone.printer" || surface.identifier.hasPrefix("phone.printer.pageScroll.") {
                let surfaceFrame = surface.frame.intersection(app.frame)
                let tabBar = app.tabBars.firstMatch
                let bottom = tabBar.exists ? min(surfaceFrame.maxY, tabBar.frame.minY) : surfaceFrame.maxY
                let camera = item("phone.card.camera")
                let top = camera.exists ? max(surfaceFrame.minY, camera.frame.maxY) : surfaceFrame.minY
                guard bottom > top else { break }
                let inset = min(18, (bottom - top) * 0.15)
                let targetFrame = target.exists ? target.frame : .zero
                let middle = (top + bottom) / 2
                let towardTop = targetFrame.isEmpty ? towardStartIfMissing : targetFrame.midY < middle
                let travel = min(bottom - top - inset * 2, targetFrame.isEmpty ? bottom - top : max(55, abs(targetFrame.midY - middle)))
                let startY = towardTop ? top + inset : bottom - inset
                let endY = startY + (towardTop ? travel : -travel)
                let origin = app.coordinate(withNormalizedOffset: .zero)
                let x = surfaceFrame.minX + 8 - app.frame.minX
                // Start below the pinned camera and above the tab bar, in the card margin.
                let start = origin.withOffset(CGVector(dx: x, dy: startY - app.frame.minY))
                let end = origin.withOffset(CGVector(dx: x, dy: endY - app.frame.minY))
                start.press(forDuration: 0.01, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            } else if target.exists && !target.frame.isEmpty && target.frame.midY < app.frame.midY {
                surface.swipeDown()
            } else { surface.swipeUp() }
        }
        XCTAssertTrue(canReach(target), target.exists ? target.identifier : "Control was absent after scrolling", file: file, line: line)
    }

    private func openTool(_ tool: String, file: StaticString = #filePath, line: UInt = #line) {
        let tools = app.tabBars.buttons["Tools"]
        if !tools.isSelected { tools.tap() }
        if tool == "settings" {
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), file: file, line: line)
            XCTAssertFalse(item("phone.tools.settings").exists, "Tools opens Settings directly", file: file, line: line)
            return
        }
        let entry = item("phone.tools." + tool)
        XCTAssertTrue(entry.waitForExistence(timeout: 10), tool, file: file, line: line)
        reveal(entry, file: file, line: line)
        XCTAssertGreaterThanOrEqual(entry.frame.height, 44, file: file, line: line)
        entry.tap()
        XCTAssertTrue(tools.isSelected, file: file, line: line)
    }

    private func navigateBack(from title: String, to parent: String, file: StaticString = #filePath, line: UInt = #line) {
        let bar = app.navigationBars[title]
        XCTAssertTrue(bar.waitForExistence(timeout: 10), title, file: file, line: line)
        let namedBack = bar.buttons[parent], genericBack = bar.buttons["Back"]
        let back = namedBack.exists ? namedBack : genericBack
        XCTAssertTrue(back.exists && back.isHittable, "Back from \(title) to \(parent)", file: file, line: line)
        back.tap()
        XCTAssertTrue(app.navigationBars[parent].waitForExistence(timeout: 10), parent, file: file, line: line)
    }

    private func selectExternalFilamentSource(file: StaticString = #filePath, line: UInt = #line) {
        showPrinterPage("filament", file: file, line: line)
        let sources = item("phone.filament.source")
        reveal(sources, file: file, line: line)
        tap(sources)
        let external = app.buttons["phone.filament.source.external"]
        XCTAssertTrue(external.waitForExistence(timeout: 5), file: file, line: line)
        external.tap()
        wait(sources, "value == 'External'", file: file, line: line)
    }

    private func openPrinterAlerts() {
        let menu = item("device.more")
        reveal(menu); menu.tap()
        let alerts = item("phone.printer.alerts")
        XCTAssertTrue(alerts.waitForExistence(timeout: 10)); alerts.tap()
        XCTAssertTrue(item("phone.printer.issue.sheet").waitForExistence(timeout: 10))
    }

    func testPhonePrinterRoutesUpdateWhenTheSavedPrinterReconnects() throws {
        try launch(fixture: "phase3-remote-printing")
        wait(item("device.connection.route"), "label == 'Printer via Companion'")
        item("device.more").tap()
        item("device.more.disconnect").tap()
        wait(item("device.connection.status"), "label == 'Not connected'")
        XCTAssertFalse(item("device.connection.route").exists)
        item("device.connection.open").tap()
        wait(item("device.connection.route"), "label == 'Printer via Companion'")
        wait(item("device.connection.status"), "label == 'Connected'")
        try launch(fixture: "sync")
        wait(item("device.connection.route"), "label == 'Direct to printer'")
        item("device.more").tap()
        item("device.connection.settings").tap()
        wait(item("connection.route"), "label == 'Direct to printer'")
    }

    func testPhoneDropsTheRouteOnAnExpiredReportOrFailedConnection() throws {
        try launch(fixture: "monitoring-expiring")
        wait(item("device.connection.route"), "label == 'Direct to printer'")
        wait(item("device.connection.status"), "label == 'Connecting…'", timeout: 40)
        wait(item("device.job.progress"), "exists == false")
        XCTAssertFalse(item("device.job.stop").exists && item("device.job.stop").isEnabled)
        XCTAssertFalse(item("device.connection.route").exists)
        try launch(fixture: "phone-printer-rejected")
        wait(item("device.connection.status"), "label == 'Not connected'")
        XCTAssertFalse(item("device.connection.route").exists)
        let review = app.buttons["phone.job.reviewConnection"]
        XCTAssertTrue(review.waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(review.frame.height, 44)
        shot("phone-access-rejected")
        review.tap()
        XCTAssertTrue(item("connection.scroll").waitForExistence(timeout: 10))
    }

    func testPhoneShowsTheWorkingRouteWhenAnotherConnectionNeedsAttention() throws {
        try launch(fixture: "sync", extra: ["STUDIO_UI_TEST_PAIR_AGAIN": "1",
                                         "STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "phase3-companion-only"])
        wait(item("device.connection.status"), "label == 'Needs attention'")
        XCTAssertEqual(item("device.connection.route").label, "Direct to printer")
        item("device.connection.open").tap()
        wait(item("connection.route"), "label == 'Direct to printer'")
        XCTAssertEqual(item("connection.reason").label, "Pair with your computer again.")
        try launch(fixture: "phone-printer-rejected",
                   extra: ["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "phase3-camera-offline"])
        wait(item("device.connection.status"), "label == 'Not connected'")
        item("device.connection.open").tap()
        wait(item("device.connection.status"), "label == 'Needs attention'")
        XCTAssertEqual(item("device.connection.route").label, "Printer via Companion")
        item("device.connection.open").tap()
        wait(item("connection.route"), "label == 'Printer via Companion'")
        XCTAssertTrue(item("connection.reason").label.contains("access code"))
    }

    func testPhoneCompanionAloneCannotClaimAConnectedPrinter() throws {
        try launch(fixture: "phase3-storage-endpoint", extra: [
            "STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "phase3-companion-only"
        ])
        item("device.connection.open").tap()
        wait(item("device.connection.route"), "label == 'Companion reachable'")
        XCTAssertEqual(item("device.connection.status").label, "Not connected")
        let evidence = try XCTUnwrap(item("controller.presentationFixture").value as? String)
        let counts = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(evidence.utf8)) as? [String: Any])
        for key in ["physical_submits", "authorization_checks", "metadata_uploads", "preparation_submits"] {
            XCTAssertEqual(counts[key] as? Int, 0, key)
        }
        item("device.more").tap()
        item("device.connection.settings").tap()
        wait(item("connection.route"), "label == 'Companion is reachable. Waiting for a printer report.'")
        XCTAssertEqual(item("connection.headline").label, "Not connected")
        let check = app.buttons["connection.check"]
        reveal(check); check.tap()
        XCTAssertEqual(item("connection.check.companion").value as? String, "Reachable, waiting for printer")
        XCTAssertEqual(item("connection.check.direct").value as? String, "No current report")
        XCTAssertFalse((item("connection.check.away").value as? String ?? "").hasPrefix("Live"))
    }

    func testSavedPrinterUsesOnlyTheConnectionChipBeforeItsFirstReport() throws {
        try launch(fixture: "saved-no-report")
        let status = item("device.connection.status")
        wait(status, "label == 'Not connected'")
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == 'Not connected'")).count, 1)
        XCTAssertTrue(item("device.firstReport.waiting").exists)
        XCTAssertFalse(item("device.board.reconnect").exists, "Connection actions belong only to the chip")
        XCTAssertFalse(app.staticTexts["Connecting…"].exists)
        shot("phone-14-before-first-report-dark")
        assertNoSlicer()
    }

    func testDisconnectedIdleKeepsItsLayoutWithoutExtraConnectionText() throws {
        try launch(fixture: "sync")
        wait(item("device.job.state"), "label == 'Idle'")
        let printFrame = item("phone.card.print").frame
        openControl("temperatures")
        let bed = app.buttons["controls.temp.bed"]
        reveal(bed)
        XCTAssertTrue(bed.isEnabled)
        let temperatureFrame = item("phone.card.temperatures").frame
        let shortcutFrame = section("temperatures").frame
        let header = item("device.more")
        XCTAssertTrue(header.isHittable, "The printer header stays accessible after scrolling to Bed")
        header.tap()
        let disconnect = item("device.more.disconnect")
        XCTAssertTrue(disconnect.waitForExistence(timeout: 10)); disconnect.tap()
        wait(item("device.connection.status"), "label == 'Not connected'")
        XCTAssertTrue(printerDot("controls").isSelected, "Disconnecting preserves the open card")
        XCTAssertFalse(app.staticTexts["Last reported by the printer"].exists)
        XCTAssertFalse(item("device.board.reconnect").exists)
        assertSame(item("phone.card.temperatures").frame, temperatureFrame, "Disconnecting does not move controls")
        assertSame(section("temperatures").frame, shortcutFrame, "Disconnecting preserves the scroll position")
        wait(bed, "exists == true AND enabled == false")
        shot("phone-15-disconnected-idle-dark")
        showPrinterPage("print")
        wait(item("device.job.state"), "label == 'Idle'")
        assertSame(item("phone.card.print").frame, printFrame, "Disconnecting does not resize the Status card")
        assertNoSlicer()
    }

    func testBusyYellowChipOpensConnectionWithoutReconnectingOrSending() throws {
        try launch(fixture: "phone-awaiting-report")
        let evidence = item("phone.connection.evidence")
        let unchanged = "phase=awaitingStatus;connections=1;commands=0"
        wait(evidence, "value == '" + unchanged + "'")
        wait(item("device.connection.status"), "label == 'Connecting…'")
        let chip = item("device.connection.open")
        XCTAssertTrue(chip.isEnabled && chip.isHittable)
        XCTAssertEqual(chip.label, "Connection details")
        shot("phone-16-awaiting-report-dark")
        chip.tap()
        XCTAssertTrue(item("connection.headline").waitForExistence(timeout: 10), "Yellow opens the saved connection")
        let done = item("connection.page.done")
        XCTAssertTrue(done.waitForExistence(timeout: 10)); done.tap()
        wait(evidence, "value == '" + unchanged + "'")
        XCTAssertTrue(item("device.firstReport.waiting").exists)
        assertNoSlicer()
    }

    func testMQTTPausedStopRequiresExplicitRecheckAndConfirmation() throws {
        #if targetEnvironment(simulator)
        try launch(fixture: "stop-recheck")
        let evidence = item("device.stop.evidence")
        wait(evidence, "value == 'direct;PAUSE;reads=0;commands=0'")
        let recheck = item("device.job.recheckStop"), stop = item("device.job.stop")
        reveal(recheck)
        XCTAssertFalse(stop.isEnabled)
        shot("phone-mqtt-01-recheck-stop")
        tap(recheck)
        wait(evidence, "value == 'direct;PAUSE;reads=1;commands=0'")
        XCTAssertFalse(item("device.job.confirmStop").exists)
        reveal(stop); tap(stop)
        let confirm = item("device.job.confirmStop")
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        shot("phone-mqtt-02-confirm-stop")
        tap(confirm)
        wait(evidence, "value BEGINSWITH 'direct;stopped;' AND value ENDSWITH 'commands=1'")
        wait(item("device.job.state"), "label == 'Stopped'")
        wait(item("device.job.idle"), "label == 'Last print: Synthetic bracket · stopped'")
        shot("phone-mqtt-03-stopped")
        XCTAssertFalse(item("device.job.resume").exists)
        assertNoSlicer()
        #else
        throw XCTSkip("Synthetic MQTT fixtures require a simulator.")
        #endif
    }

    // A confirmation belongs to the printer on which it was opened.
    func testSwitchingPrintingPrintersClearsTheStopConfirmation() throws {
        try launch(fixture: "phase3-printing", extra: ["STUDIO_UI_TEST_SECOND_PRINTER": "1"])
        let stop = item("device.job.stop")
        reveal(stop); tap(stop)
        XCTAssertTrue(item("device.job.confirmStop").waitForExistence(timeout: 5))
        app.buttons["workspace.printers"].tap()
        let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Second test printer'")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 10)); second.tap()
        wait(app.buttons["device.details.open"], "label == 'Second test printer'")
        XCTAssertTrue(item("device.job.confirmStop").waitForNonExistence(timeout: 5))
        XCTAssertTrue(item("device.job.stop").exists, "The second printer still requires its own confirmation")
        assertNoSlicer()
    }

    func testAwayH264ShowsPixelsInlineAndFullscreenInOneLease() throws {
        try launch(fixture: "phase3-idle",
                   extra: ["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "phone-away-camera-h264"])
        let watch = item("device.camera.watchLive")
        XCTAssertTrue(watch.waitForExistence(timeout: 15))
        XCTAssertEqual(cameraLeases()["camera_starts"] as? Int, 0, "Away playback requires a tap")
        watch.tap()
        let inline = item("device.camera.image")
        XCTAssertTrue(item("device.camera.live").waitForExistence(timeout: 15))
        XCTAssertTrue(inline.exists)
        assertDecodedPixels(on: inline)
        XCTAssertGreaterThanOrEqual(app.scrollViews["phone.printer.pageScroll.print"].frame.minY, item("phone.card.camera").frame.maxY - 0.5,
                                    "The live camera owns space above the scroll viewport at default text sizes")
        XCTAssertEqual(cameraLeases()["camera_starts"] as? Int, 1)
        XCTAssertEqual(cameraLeases()["camera_active_leases"] as? Int, 1)
        shot("phone-away-h264-inline")

        let cameraFrame = item("phone.card.camera").frame
        for (page, heading) in [("controls", app.scrollViews["phone.printer.pageScroll.controls"].staticTexts["Controls"]), ("filament", section("filament"))] {
            showPrinterPage(page)
            let viewport = app.scrollViews["phone.printer.pageScroll." + page].frame
            XCTAssertGreaterThanOrEqual(viewport.minY, cameraFrame.maxY - 0.5)
            XCTAssertGreaterThanOrEqual(heading.frame.minY, cameraFrame.maxY - 0.5)
            XCTAssertLessThan(heading.frame.maxY, viewport.maxY)
            assertSame(item("phone.card.camera").frame, cameraFrame, "Changing cards keeps the playing camera pinned")
            shot("phone-away-h264-" + page)
        }
        showPrinterPage("print")
        XCTAssertEqual(cameraLeases()["camera_starts"] as? Int, 1, "Changing cards keeps the same stream")

        item("device.camera.fullScreen").tap()
        let full = item("device.camera.fullScreen.image")
        XCTAssertTrue(full.waitForExistence(timeout: 10))
        assertDecodedPixels(on: full)
        XCTAssertEqual(cameraLeases()["camera_starts"] as? Int, 1)
        XCTAssertEqual(cameraLeases()["camera_active_leases"] as? Int, 1)
        shot("phone-away-h264-fullscreen")

        item("device.camera.fullScreen.done").tap()
        XCTAssertTrue(inline.waitForExistence(timeout: 10))
        assertDecodedPixels(on: inline)
        XCTAssertEqual(cameraLeases()["camera_starts"] as? Int, 1)
        XCTAssertEqual(cameraLeases()["camera_active_leases"] as? Int, 1)
        shot("phone-away-h264-returned-inline")
    }

    func testFullScreenCameraAndPrinterTabsStayPortraitWhenPhoneTurns() throws {
        try launch(fixture: "phase3-idle",
                   extra: ["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "phone-away-camera-h264"])
        defer { XCUIDevice.shared.orientation = .portrait }
        let watch = item("device.camera.watchLive")
        XCTAssertTrue(watch.waitForExistence(timeout: 15))
        watch.tap()
        XCTAssertTrue(item("device.camera.live").waitForExistence(timeout: 15))
        item("device.camera.fullScreen").tap()
        let picture = item("device.camera.fullScreen.image")
        let fit = app.buttons["device.camera.fullScreen.fit"]
        let done = app.buttons["device.camera.fullScreen.done"]
        XCTAssertTrue(picture.waitForExistence(timeout: 10))
        let window = app.windows.firstMatch
        XCTAssertGreaterThan(window.frame.height, window.frame.width)
        XCTAssertFalse(fit.isEnabled)
        assertDecodedPixels(on: picture)
        let quickZoom = app.buttons["device.camera.fullScreen.zoom"]
        XCTAssertTrue(quickZoom.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(quickZoom.frame.height, 44)
        quickZoom.tap()
        wait(fit, "enabled == true")
        XCTAssertEqual(picture.value as? String, "200%")
        XCTAssertTrue(item("device.camera.fullScreen.scale").exists)
        fit.tap()
        wait(fit, "enabled == false")
        picture.pinch(withScale: 2.5, velocity: 2)
        wait(fit, "enabled == true")
        let zoom = try XCTUnwrap(picture.value as? String)
        let before = try cameraColorBoundary(picture)
        let start = picture.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.5))
        let end = picture.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: end)
        let panned = try cameraColorBoundary(picture)
        XCTAssertGreaterThan(panned - before, 0.04, "Panning moves the decoded image under the finger")

        for orientation in [UIDeviceOrientation.landscapeLeft, .landscapeRight] {
            turnPhoneKeepingPortrait(orientation, window: window)
            XCTAssertEqual(picture.value as? String, zoom)
            XCTAssertEqual(try cameraColorBoundary(picture), panned, accuracy: 0.04,
                           "New frames and device rotation preserve the chosen framing")
            XCTAssertTrue(done.isHittable && fit.isHittable)
        }
        shot("camera-inspection-portrait")
        fit.tap()
        wait(fit, "enabled == false")
        XCTAssertEqual(try cameraColorBoundary(picture), 0.5, accuracy: 0.04)
        XCTAssertEqual(cameraLeases()["camera_starts"] as? Int, 1)
        done.tap()
        XCTAssertTrue(item("device.camera.image").waitForExistence(timeout: 10))
        turnPhoneKeepingPortrait(.landscapeLeft, window: window)
        app.tabBars.buttons["Tools"].tap()
        XCTAssertTrue(app.tabBars.buttons["Tools"].isSelected)
        turnPhoneKeepingPortrait(.landscapeRight, window: window)
        app.tabBars.buttons["Printer"].tap()
        XCTAssertTrue(app.tabBars.buttons["Printer"].isSelected)
        XCTAssertGreaterThan(window.frame.height, window.frame.width)
        shot("camera-returned-printer-portrait")
    }

    private func turnPhoneKeepingPortrait(_ orientation: UIDeviceOrientation, window: XCUIElement,
                                          file: StaticString = #filePath, line: UInt = #line) {
        XCUIDevice.shared.orientation = orientation
        XCTAssertEqual(XCUIDevice.shared.orientation, orientation, file: file, line: line)
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = window.frame
            return !frame.isEmpty && frame.width > frame.height
        }, object: nil)
        landscape.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 2), .completed,
                       "Turning the phone keeps the app in portrait", file: file, line: line)
        XCTAssertGreaterThan(window.frame.height, window.frame.width, file: file, line: line)
    }

    /// Measure the light blue / yellow split in the middle of the decoded test frame.
    /// Cropping before downsampling keeps the letterbox bars out of the measurement.
    private func cameraColorBoundary(_ picture: XCUIElement) throws -> CGFloat {
        let screenshot = picture.screenshot().image
        let upright: UIImage
        if screenshot.imageOrientation == .up {
            upright = screenshot
        } else {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            upright = UIGraphicsImageRenderer(size: screenshot.size, format: format).image { _ in
                screenshot.draw(at: .zero)
            }
        }
        let image = try XCTUnwrap(upright.cgImage)
        let band = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: image.height / 2 - 2,
                                                           width: image.width, height: 5)))
        let width = 192
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 1, bitsPerComponent: 8,
                                               bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(band, in: CGRect(x: 0, y: 0, width: width, height: 1))
        let rgba = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
        var coolRun = 0, warmRun = 0
        var sawCool = false
        for x in 0..<width {
            let i = x * 4
            let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
            coolRun = b > 170 && b > r + 10 ? coolRun + 1 : 0
            if coolRun >= 4 { sawCool = true }
            warmRun = r > 120 && g > 100 && r > b + 60 ? warmRun + 1 : 0
            if sawCool && warmRun >= 4 { return CGFloat(x - 3) / CGFloat(width) }
        }
        let shot = XCTAttachment(image: screenshot)
        shot.name = "unexpected-camera-test-frame"
        shot.lifetime = .keepAlways
        add(shot)
        XCTFail("The expected color boundary was missing from the decoded frame")
        return -1
    }

    func testAwayWatchLiveReplacesAnInFlightStillBeforeDecodingVideo() throws {
        try launch(fixture: "phase3-idle", extra: [
            "STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "phone-away-camera-h264",
            "STUDIO_UI_TEST_AWAY_CAMERA_HOLD_STILL": "1"
        ])
        let refresh = item("device.camera.refreshStill")
        XCTAssertTrue(refresh.waitForExistence(timeout: 15))
        refresh.tap()
        wait(refresh, "enabled == false")
        XCTAssertEqual(cameraLeases()["camera_starts"] as? Int, 1)
        XCTAssertEqual(cameraLeases()["camera_frames"] as? Int, 0)
        XCTAssertEqual(cameraLeases()["camera_active_leases"] as? Int, 1)

        let watch = item("device.camera.watchLive")
        XCTAssertTrue(watch.isEnabled)
        watch.tap()
        XCTAssertTrue(item("device.camera.live").waitForExistence(timeout: 10))
        assertDecodedPixels(on: item("device.camera.image"))
        XCTAssertEqual(cameraLeases()["camera_starts"] as? Int, 2)
        XCTAssertEqual(cameraLeases()["camera_releases"] as? Int, 1)
        XCTAssertEqual(cameraLeases()["camera_active_leases"] as? Int, 1)
        XCTAssertEqual(cameraLeases()["camera_invalid_requests"] as? Int, 0)
    }

    private func cameraLeases() -> [String: Any] {
        guard let value = item("controller.presentationFixture").value as? String else { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(value.utf8))) as? [String: Any] ?? [:]
    }

    private func assertDecodedPixels(on element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let isColored = NSPredicate { _, _ in
            guard element.isHittable, let image = element.screenshot().image.cgImage,
                  let context = CGContext(data: nil, width: 12, height: 12, bitsPerComponent: 8,
                                          bytesPerRow: 48, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 12, height: 12))
            guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
            // Only central pixels can count. Camera controls and the Live badge sit at the edge.
            return (4...7).contains { row in
                (4...7).contains { col in
                    let start = (row * 12 + col) * 4
                    let channels = [Int(pixels[start]), Int(pixels[start + 1]), Int(pixels[start + 2])]
                    return (channels.max() ?? 0) > 100 && (channels.max() ?? 0) - (channels.min() ?? 0) > 60
                }
            }
        }
        let expectation = XCTNSPredicateExpectation(predicate: isColored, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 10), .completed,
                       "The synthetic camera picture has visible colored pixels", file: file, line: line)
    }

    func testPrintNotificationPreferencesLiveInSettings() throws {
        try launch(fixture: "filament")
        let menu = item("device.more")
        menu.tap()
        XCTAssertTrue(item("phone.printer.alerts").waitForExistence(timeout: 10))
        XCTAssertFalse(item("device.alerts.enabled").exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.36)).tap()
        openTool("settings")
        let settings = item("app.settings.notifications")
        reveal(settings); settings.tap()
        let notifications = item("device.alerts.enabled")
        XCTAssertTrue(notifications.waitForExistence(timeout: 10))
        XCTAssertEqual(item("device.alerts.permission").exists, notifications.value as? String == "1")
        shot("phone-notification-settings")
        navigateBack(from: "Notifications", to: "Settings")
        XCTAssertTrue(app.tabBars.buttons["Tools"].isSelected)
    }

    func testPhoneOpensDryingForSupportedAMSWithoutASlicer() throws {
        try launch(fixture: "filament")
        showPrinterPage("filament")
        let dry = item("device.ams.dry.0")
        let viewport = app.scrollViews["phone.printer.pageScroll.filament"]
        reveal(dry)
        let compactFrame = viewport.frame
        let camera = item("phone.card.camera")
        let cameraY = camera.frame.minY
        tap(dry)
        let inline = item("phone.card.filament").descendants(matching: .any)["drying.inline"].firstMatch
        XCTAssertTrue(inline.waitForExistence(timeout: 10))
        XCTAssertTrue(app.tabBars.buttons["Printer"].isSelected)
        XCTAssertFalse(app.navigationBars["Dry filament"].exists)
        XCTAssertFalse(item("drying.close").exists)
        XCTAssertEqual(camera.frame.minY, cameraY, accuracy: 1)
        XCTAssertTrue(item("drying.temperature").waitForExistence(timeout: 10))
        XCTAssertTrue(item("drying.hours").exists)
        let start = app.buttons["drying.start"]
        XCTAssertFalse(start.exists, "Drying requires a separate spool review")
        let next = app.buttons["drying.next"]
        reveal(next)
        wait(next, "exists == true AND enabled == true")
        shot("phone-ams-drying-settings")
        tap(next)
        XCTAssertTrue(app.staticTexts["Before you start"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Withdraw the filament from the feeder so the spool can rotate."].exists)
        XCTAssertTrue(app.staticTexts["Keep the spools inside the AMS. Spool rotation helps them dry evenly."].exists)
        XCTAssertTrue(item("drying.summary.temperature").exists)
        XCTAssertTrue(item("drying.summary.duration").exists)
        reveal(start)
        XCTAssertTrue(start.exists && canReach(start), "Start is available from the inline review")
        XCTAssertTrue(app.tabBars.buttons["Printer"].isSelected)
        shot("phone-ams-drying-review")
        let expandedFrame = viewport.frame
        let dryAtEnd = dry.frame
        XCTAssertGreaterThan(expandedFrame.height, compactFrame.height + 40)
        XCTAssertGreaterThanOrEqual(expandedFrame.minY, camera.frame.maxY - 0.5)

        reveal(dry, towardStartIfMissing: true)
        XCTAssertGreaterThan(dry.frame.midY, dryAtEnd.midY + 20, "Only the content moves when the card scrolls")
        assertSame(viewport.frame, expandedFrame, "Scrolling keeps the entire card frame in place")
        XCTAssertTrue(printerDot("filament").isSelected)
        XCTAssertEqual(camera.frame.minY, cameraY, accuracy: 1)
        shot("phone-scroll-frame-review-top")

        reveal(start)
        assertSame(viewport.frame, expandedFrame, "The card remains fixed at the bottom too")
        // Close the review without starting a cycle, even on the synthetic printer.
        reveal(dry, towardStartIfMissing: true)
        tap(dry)
        XCTAssertTrue(start.waitForNonExistence(timeout: 10))
        assertSame(viewport.frame, compactFrame, "Closing the editor returns Filament to its short height")
        assertNoSlicer()
    }

    func testPhoneRefreshesIdleAMSDryingBlockBeforeReviewAndStart() throws {
        try launch(fixture: "filament", extra: ["STUDIO_UI_TEST_AMS_HT_DRYING_BLOCK": "1"])
        showPrinterPage("filament")

        func openDrying(for unitID: String, name: String) {
            let source = item("phone.filament.source")
            reveal(source); tap(source)
            let selection = app.buttons["phone.filament.source." + unitID]
            XCTAssertTrue(selection.waitForExistence(timeout: 10), name)
            selection.tap()
            wait(source, "value == '" + name + "'")
            let dry = app.buttons["device.ams.dry." + unitID]
            reveal(dry); tap(dry)
            wait(dry, "value ENDSWITH 'Expanded'")
            XCTAssertTrue(item("drying.inline").exists)
            XCTAssertFalse(app.navigationBars["Dry filament"].exists)
        }

        let ht = app.buttons["device.ams.dry.128"]
        let refresh = app.buttons["drying.refresh"]
        let review = app.buttons["drying.next"]
        let start = app.buttons["drying.start"]
        let stop = app.buttons["drying.stop"]
        openDrying(for: "128", name: "AMS HT 1")
        wait(ht, "value BEGINSWITH 'Idle · Can’t start'")
        let interlock = app.staticTexts["The printer is blocking a new drying cycle."]
        XCTAssertTrue(interlock.exists)
        XCTAssertFalse(review.exists)
        XCTAssertFalse(start.exists)
        XCTAssertFalse(stop.exists)
        wait(refresh, "exists == true AND enabled == true")
        reveal(refresh)
        XCTAssertGreaterThanOrEqual(refresh.frame.height, 44)
        XCTAssertTrue(item("drying.blocked").exists, "Opening the card leaves the reported block in place")
        XCTAssertTrue(canReach(interlock))
        XCTAssertLessThanOrEqual(interlock.frame.maxY, refresh.frame.minY)
        XCTAssertTrue(app.tabBars.buttons["Printer"].isSelected)
        XCTAssertTrue(item("device.filaments.slot.HT-A").exists, "The selected AMS inventory stays on the same page")
        shot("phone-ams-ht-blocked")
        tap(refresh)
        wait(refresh, "label == 'Check again' AND value == 'Checked · Still blocked' AND enabled == true")
        XCTAssertTrue(interlock.exists)
        XCTAssertFalse(review.exists)
        XCTAssertFalse(start.exists)
        XCTAssertFalse(stop.exists)
        shot("phone-ams-ht-checked-still-blocked")
        tap(refresh)

        wait(ht, "value BEGINSWITH 'Idle'")
        wait(review, "exists == true AND enabled == true")
        reveal(review)
        XCTAssertFalse(refresh.exists)
        XCTAssertFalse(start.exists, "Checking status does not skip the spool review")
        XCTAssertFalse(stop.exists, "Checking status does not start drying")
        tap(review)
        XCTAssertTrue(app.staticTexts["Before you start"].waitForExistence(timeout: 10))
        reveal(start)
        wait(start, "exists == true AND enabled == true")
        XCTAssertFalse(stop.exists, "Review does not start drying")
        tap(start)
        wait(ht, "value BEGINSWITH 'Heating for drying'")
        XCTAssertTrue(item("drying.timeLeft").exists, "The simulated printer reports its time remaining")
        XCTAssertTrue(stop.exists)
        XCTAssertFalse(refresh.exists)
        reveal(ht, towardStartIfMissing: true); tap(ht)
        XCTAssertTrue(stop.waitForNonExistence(timeout: 10))

        openDrying(for: "0", name: "AMS 2 Pro 1")
        wait(app.buttons["device.ams.dry.0"], "value BEGINSWITH 'Idle · Can’t start'")
        let unknown = "The printer is blocking drying. Check the printer screen for details."
        XCTAssertTrue(app.staticTexts[unknown].exists, "The full status refresh kept the other unit blocked")
        XCTAssertTrue(refresh.exists)
        XCTAssertFalse(review.exists)
        XCTAssertFalse(start.exists)
        XCTAssertFalse(stop.exists)
        selectExternalFilamentSource()
        XCTAssertFalse(item("drying.inline").exists, "External spools have no dryer")
    }

    func testPhoneShowsHTCheckingUntilSelectedAMSReportsDrying() throws {
        try launch(fixture: "filament", extra: ["STUDIO_UI_TEST_AMS_HT_DRYING_CHECKING": "1"])
        showPrinterPage("filament")

        let source = item("phone.filament.source")
        let refresh = app.buttons["drying.refresh"]
        let timeLeft = item("drying.timeLeft")
        let stop = app.buttons["drying.stop"]
        func openDrying(_ unitID: String, name: String) {
            reveal(source, towardStartIfMissing: true); tap(source)
            let selection = app.buttons["phone.filament.source." + unitID]
            XCTAssertTrue(selection.waitForExistence(timeout: 10), name)
            selection.tap()
            wait(source, "value == '" + name + "'")
            let drying = app.buttons["device.ams.dry." + unitID]
            reveal(drying); tap(drying)
            wait(drying, "value ENDSWITH 'Expanded'")
        }
        func assertChecking() {
            wait(app.buttons["device.ams.dry.128"], "value BEGINSWITH 'Checking before drying'")
            XCTAssertTrue(app.staticTexts["Waiting for the AMS to report that drying has started."].exists)
            XCTAssertFalse(app.buttons["drying.next"].exists)
            XCTAssertFalse(app.buttons["drying.start"].exists)
            XCTAssertFalse(stop.exists, "Drying must be reported before showing Stop")
            for id in ["drying.timeLeft", "drying.summary.temperature", "drying.summary.duration", "drying.preset"] {
                XCTAssertFalse(item(id).exists, id)
            }
        }

        openDrying("128", name: "AMS HT 1")
        assertChecking()
        reveal(refresh)
        wait(refresh, "label == 'Check again' AND enabled == true")
        shot("phone-ams-ht-checking")

        tap(refresh)
        wait(refresh, "label == 'Check again' AND value == 'Checked · Still preparing' AND enabled == true")
        assertChecking()
        XCTAssertEqual(source.value as? String, "AMS HT 1", "The sibling's drying report does not advance the HT")

        tap(refresh)
        wait(app.buttons["device.ams.dry.128"], "value BEGINSWITH 'Heating for drying'")
        wait(timeLeft, "label == '11h 58m'")
        XCTAssertTrue(stop.exists && stop.isEnabled)
        XCTAssertFalse(refresh.exists)
        XCTAssertFalse(app.buttons["drying.start"].exists)

        openDrying("0", name: "AMS 2 Pro 1")
        wait(app.buttons["device.ams.dry.0"], "value BEGINSWITH 'Heating for drying'")
        wait(timeLeft, "label == '57m'")
        XCTAssertTrue(stop.exists)
    }

    func testPrinterSwipesOneCardAtATimeUnderThePinnedCamera() throws {
        try launch(fixture: "filament")
        let deck = app.scrollViews["phone.printer.deck"]
        let camera = item("phone.card.camera")
        XCTAssertTrue(deck.waitForExistence(timeout: 10))
        let pinnedFrame = camera.frame
        let indicatorFrame = printerDot("controls").frame
        for (key, label) in [("print", "Status"), ("controls", "Controls"), ("filament", "Filament")] {
            let button = printerDot(key)
            XCTAssertEqual(button.label, label)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
        }
        XCTAssertTrue(printerDot("print").isSelected)
        reveal(section("print"))
        let status = app.scrollViews["phone.printer.pageScroll.print"]
        XCTAssertGreaterThanOrEqual(indicatorFrame.minY, pinnedFrame.maxY)
        XCTAssertLessThanOrEqual(indicatorFrame.maxY, status.frame.minY,
                                 "Page controls are pinned between camera and scrollable content")
        XCTAssertLessThan(status.frame.maxY + 40, deck.frame.maxY,
                          "The short idle card still ends well above the bottom notice strip")
        shot("phone-peek-print")

        func swipeForward() {
            let start = deck.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.14))
            let end = deck.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.14))
            start.press(forDuration: 0.02, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.01)
        }

        swipeForward()
        wait(printerDot("controls"), "selected == true")
        let controls = app.scrollViews["phone.printer.pageScroll.controls"]
        reveal(controls.staticTexts["Controls"])
        XCTAssertFalse(printerDot("filament").isSelected)
        assertSame(camera.frame, pinnedFrame, "A horizontal swipe never moves the camera")
        assertSame(printerDot("controls").frame, indicatorFrame, "Page controls stay at the same height")
        XCTAssertTrue(section("temperatures").isSelected)
        XCTAssertTrue(app.sliders["controls.heater.scale"].exists)
        shot("phone-peek-controls")

        swipeForward()
        wait(printerDot("filament"), "selected == true")
        reveal(section("filament"))
        XCTAssertFalse(app.buttons["phone.section.filament"].exists)
        XCTAssertTrue(canReach(item("device.filaments.slot.A1")))
        assertSame(camera.frame, pinnedFrame, "Filament slides beneath the same camera")
        shot("phone-peek-filament")

        showPrinterPage("print")
        XCTAssertTrue(canReach(section("print")))
        showPrinterPage("controls")
        wait(section("temperatures"), "value == 'Open'")
        assertNoSlicer()
    }

    func testPrinterAlertsUseTheHeaderAndOpenRealDetails() throws {
        try launch(fixture: "filament")
        let card = item("phone.card.print").frame
        showPrinterPage("controls")
        let cameraFrame = item("phone.card.camera").frame
        reveal(section("fanLight"))
        XCTAssertTrue(section("camera").isHittable)
        assertSame(item("phone.card.camera").frame, cameraFrame, "Camera stays the same size and position while controls scroll")
        let layout = alertLayoutFrames(content: "phone.section.fanLight")
        XCTAssertFalse(item("phone.printer.issue.review").exists, "No alert exposes no header action")
        shot("phone-header-before-alert-dark")
        openPrinterAlerts()
        let inject = item("assistant.fixture.inject.0300800A")
        reveal(inject); inject.tap()
        XCTAssertTrue(item("errors.banner").waitForExistence(timeout: 10))
        item("phone.printer.issue.close").tap()
        let review = item("phone.printer.issue.review")
        XCTAssertTrue(review.waitForExistence(timeout: 10))
        XCTAssertTrue(printerDot("controls").isSelected)
        assertAlertLayout(layout)
        showPrinterPage("print")
        assertSame(item("phone.card.print").frame, card, "A printer error never adds a row to the Print card")
        assertHeaderAlert(review)
        XCTAssertEqual(review.label, "1 printer alert", "Matching HMS and print_error are not counted twice")
        XCTAssertFalse(item("phone.printer.issue").exists, "Printer alerts no longer occupy the bottom notice bar")
        XCTAssertLessThanOrEqual(review.frame.maxY, app.tabBars.firstMatch.frame.minY + 0.5,
                                 "The floating tab bar cannot cover the error action")
        shot("phone-08-printer-error-dark")
        review.tap()
        XCTAssertTrue(item("errors.banner").waitForExistence(timeout: 10))
        XCTAssertTrue(item("assistant.list").exists, "The phone has a real destination for printer alerts")
        shot("phone-09-printer-error-details-dark")
        let camera = item("errors.showCamera")
        XCTAssertTrue(camera.exists); reveal(camera); camera.tap()
        XCTAssertTrue(item("phone.printer.issue.sheet").waitForNonExistence(timeout: 10))
        wait(section("camera"), "hittable == true")
        assertNoSlicer()
    }

    // XCUI's container frame is the union of its accessible children. Adding an
    // independently focusable alert can change that frame while the layout stays
    // fixed. Measure the existing controls and visible content directly.
    private func alertLayoutFrames(content: String) -> [(String, CGRect)] {
        let ids = ["device.details.open", "device.connection.status", "device.more", content]
        return ids.map { id in
            let element = item(id)
            XCTAssertTrue(element.exists, "\(id) is present for the layout comparison")
            let frame = element.frame
            XCTAssertGreaterThan(frame.width, 0, "\(id) has a measurable width")
            XCTAssertGreaterThan(frame.height, 0, "\(id) has a measurable height")
            return (id, frame)
        }
    }

    private func assertAlertLayout(_ frames: [(String, CGRect)], file: StaticString = #filePath, line: UInt = #line) {
        for (id, frame) in frames {
            assertSame(item(id).frame, frame, "An alert preserves the position and size of \(id)", file: file, line: line)
        }
    }

    private func assertHeaderAlert(_ review: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let header = item("device.printerBar").frame
        XCTAssertTrue(review.isHittable, file: file, line: line)
        XCTAssertGreaterThanOrEqual(review.frame.width, 44, file: file, line: line)
        XCTAssertGreaterThanOrEqual(review.frame.height, 44, file: file, line: line)
        XCTAssertGreaterThanOrEqual(review.frame.minX, header.minX - 0.5, file: file, line: line)
        XCTAssertLessThanOrEqual(review.frame.maxX, header.maxX + 0.5, file: file, line: line)
        XCTAssertGreaterThanOrEqual(review.frame.minY, header.minY - 0.5, file: file, line: line)
        XCTAssertLessThanOrEqual(review.frame.maxY, header.maxY + 0.5, file: file, line: line)
        XCTAssertFalse(review.frame.intersects(item("device.connection.status").frame), file: file, line: line)
        XCTAssertFalse(review.frame.intersects(item("device.more").frame), file: file, line: line)
    }

    func testLargestTextHeaderReservesAlertSpaceAndKeepsDetailsUntilThePrinterClearsThem() throws {
        try launch(fixture: "filament", extra: ["STUDIO_UI_TEST_SECOND_PRINTER": "1"], largeText: true)
        let firstName = item("device.details.open").label
        app.buttons["workspace.printers"].tap()
        let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Second test printer'")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 10)); second.tap()
        wait(item("device.details.open"), "label == 'Second test printer'")
        let name = item("device.details.open")
        XCTAssertGreaterThanOrEqual(name.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(name.frame.maxX, app.frame.maxX)
        XCTAssertGreaterThanOrEqual(item("device.connection.status").frame.minY, name.frame.maxY,
                                    "At largest text the connection and reserved alert slot have their own row")
        shot("phone-header-long-name-largest-text-dark")
        app.buttons["workspace.printers"].tap()
        let first = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", firstName)).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10)); first.tap()
        let restoredName = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", firstName),
                                                     object: item("device.details.open"))
        XCTAssertEqual(XCTWaiter.wait(for: [restoredName], timeout: 15), .completed)
        let layout = alertLayoutFrames(content: "phone.section.camera")
        XCTAssertFalse(item("phone.printer.issue.review").exists)
        shot("phone-header-before-alert-largest-text-dark")
        openPrinterAlerts()
        let inject = item("assistant.fixture.inject.0300800A")
        reveal(inject); inject.tap()
        XCTAssertTrue(item("errors.banner").waitForExistence(timeout: 10))
        item("phone.printer.issue.close").tap()
        let review = item("phone.printer.issue.review")
        XCTAssertTrue(review.waitForExistence(timeout: 10))
        assertHeaderAlert(review)
        XCTAssertEqual(review.label, "1 printer alert")
        assertAlertLayout(layout)
        XCTAssertFalse(item("phone.printer.issue").exists)
        shot("phone-header-alert-largest-text-dark")
        review.tap()
        XCTAssertTrue(item("errors.banner").waitForExistence(timeout: 10))
        item("phone.printer.issue.close").tap()
        XCTAssertEqual(review.label, "1 printer alert", "Closing details does not acknowledge the printer's alert")
        review.tap()
        let clear = item("assistant.fixture.clear")
        reveal(clear); clear.tap()
        XCTAssertTrue(item("errors.banner").waitForNonExistence(timeout: 10))
        item("phone.printer.issue.close").tap()
        XCTAssertTrue(review.waitForNonExistence(timeout: 10))
        assertAlertLayout(layout)
        assertNoSlicer()
    }

    func testReportedJobStateBesideProgress() throws {
        try launch(fixture: "phase3-paused")
        wait(item("phone.job.status"), "label == 'Paused'")
        XCTAssertEqual(item("device.job.progress").value as? String, "42 percent")
        shot("iphone-paused-print-status")
    }

    func testJobBoundAlertShowsActionsAndConfirmation() throws {
        try launch(fixture: "phase3-alert")
        let review = item("phone.printer.issue.review")
        XCTAssertTrue(review.waitForExistence(timeout: 10))
        review.tap()
        XCTAssertTrue(item("phone.alert.job").label.contains("Synthetic bracket"))
        let resume = item("phone.alert.resume")
        XCTAssertTrue(resume.waitForExistence(timeout: 10))
        XCTAssertTrue(item("phone.alert.stop").exists)
        XCTAssertFalse(item("assistant.empty").exists, "An active print warning must not show an all-clear message")
        shot("iphone-printer-warning-actions")
        resume.tap()
        XCTAssertTrue(app.alerts["Continue this print?"].waitForExistence(timeout: 5))
        shot("iphone-printer-warning-confirmation")
        app.alerts.buttons["Go back"].tap()
        XCTAssertTrue(resume.isEnabled)
    }

    func testConfirmedWarningReceivesPrinterAcknowledgmentOnce() throws {
        try launch(fixture: "phase3-alert-ack")
        let evidence = item("phone.connection.evidence")
        wait(evidence, "value ENDSWITH 'commands=0'")
        let review = item("phone.printer.issue.review")
        XCTAssertTrue(review.waitForExistence(timeout: 10))
        review.tap()
        let resume = item("phone.alert.resume")
        wait(resume, "exists == true AND enabled == true")
        resume.tap()
        let confirmation = app.alerts["Continue this print?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Problem resolved. Continue"].tap()

        wait(item("phone.alert.result"), "label == 'Printer acknowledged the response. Check the reported print status.'")
        wait(resume, "exists == true AND enabled == false")
        XCTAssertFalse(item("phone.alert.stop").isEnabled)
        item("phone.printer.issue.close").tap()
        wait(item("phone.printer.issue.sheet"), "exists == false")
        wait(item("phone.connection.evidence"), "value ENDSWITH 'commands=1'")

        // The mock still reports the same paused job and warning after it replies.
        review.tap()
        wait(resume, "exists == true AND enabled == false")
        XCTAssertTrue(app.staticTexts["A response was already submitted. Check the printer’s screen."].exists)
        item("phone.printer.issue.close").tap()
        wait(item("phone.printer.issue.sheet"), "exists == false")
        wait(item("phone.connection.evidence"), "value ENDSWITH 'commands=1'")
    }

    func testFilamentRecoveryQuestionIsAvailableFromAnotherCard() throws {
        try launch(fixture: "filament")
        selectExternalFilamentSource()
        let external = item("device.filaments.slot.Ext-L")
        reveal(external); tap(external)
        let load = item("filament.slot.load")
        XCTAssertTrue(load.waitForExistence(timeout: 10)); reveal(load); load.tap()
        let confirm = item("filament.confirm.load")
        XCTAssertTrue(confirm.waitForExistence(timeout: 5)); confirm.tap()
        XCTAssertTrue(item("filament.slot.sheet").waitForNonExistence(timeout: 10))
        showPrinterPage("print")
        let review = item("phone.printer.issue.review")
        XCTAssertTrue(review.waitForExistence(timeout: 15), "Switching cards cannot hide a printer question")
        XCTAssertFalse(item("filament.change.card").exists)
        review.tap()
        XCTAssertTrue(item("errors.banner").waitForExistence(timeout: 10))
        XCTAssertTrue(item("phone.alert.readOnly").exists, "A filament prompt without a job-bound reply stays on the printer.")
        item("phone.printer.issue.close").tap()
        assertNoSlicer()
    }

    func testLargestTextKeepsPhoneSectionsReadableAndNumbersEditable() throws {
        try launch(fixture: "filament")
        showPrinterPage("controls")
        reveal(section("temperatures"))
        let regularHeight = section("temperatures").frame.height
        app.terminate()
        try launch(fixture: "filament", largeText: true)
        let cameraFrame = item("phone.card.camera").frame
        shot("phone-10-largest-text-printer-dark")
        showPrinterPage("controls")
        let temperatures = section("temperatures")
        reveal(temperatures)
        XCTAssertGreaterThan(temperatures.frame.height, regularHeight, "Card headers respond to the owner's text size")
        XCTAssertTrue(section("camera").isHittable)
        assertSame(item("phone.card.camera").frame, cameraFrame, "The camera stays pinned at the largest text size")
        shot("phone-10a-largest-text-controls-dark")
        openControl("temperatures")
        let bed = item("controls.temp.bed")
        reveal(bed)
        XCTAssertGreaterThan(bed.frame.minY, item("controls.temp.nozzle.right").frame.minY,
                             "Accessibility text gives each heater its own row")
        tap(bed)
        let draft = item("controls.heater.draft")
        wait(draft, "label == 'Off'")
        let increase = app.buttons["controls.heater.increase"]
        let apply = app.buttons["controls.heater.apply"]
        for control in [app.buttons["controls.heater.decrease"], increase, apply] {
            XCTAssertTrue(control.exists)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, control.identifier)
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, control.identifier)
        }
        assertNoControlKeyboard()
        reveal(increase)
        tap(increase)
        wait(draft, "label == '20 °C'")
        shot("phone-10b-largest-text-temperature-editor-dark")
        reveal(apply)
        tap(apply)
        wait(bed, "value CONTAINS '20'", timeout: 20)
        app.tabBars.buttons["Files"].tap()
        XCTAssertTrue(app.tabBars.buttons["Files"].isSelected)
        for id in ["storage.info", "storage.select", "storage.refresh", "storage.sort", "storage.item.Benchy.gcode.3mf"] {
            let control = item(id)
            XCTAssertTrue(control.waitForExistence(timeout: 20), id)
            XCTAssertGreaterThanOrEqual(control.frame.minX, app.frame.minX, id)
            XCTAssertLessThanOrEqual(control.frame.maxX, app.frame.maxX, id)
        }
        shot("phone-11-largest-text-files")
        assertNoSlicer()
        openTool("calibrate")
        XCTAssertTrue(item("calibration.items").waitForExistence(timeout: 15))
        shot("phone-11-largest-text-calibrate")
        assertNoSlicer()
        navigateBack(from: "Calibration", to: "Settings")
        openTool("settings")
        XCTAssertTrue(item("app.settings.appearance").waitForExistence(timeout: 15))
        shot("phone-11-largest-text-settings")
        assertNoSlicer()
    }

    private func assertSame(_ now: CGRect, _ before: CGRect, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(now.minX, before.minX, accuracy: 0.5, message, file: file, line: line)
        XCTAssertEqual(now.minY, before.minY, accuracy: 0.5, message, file: file, line: line)
        XCTAssertEqual(now.width, before.width, accuracy: 0.5, message, file: file, line: line)
        XCTAssertEqual(now.height, before.height, accuracy: 0.5, message, file: file, line: line)
    }

    /// The slicer is never made on an iPhone: the app reports how many slicer bridges it made.
    private func assertNoSlicer(file: StaticString = #filePath, line: UInt = #line) {
        let evidence = item("phone.engine")
        XCTAssertTrue(evidence.waitForExistence(timeout: 10), file: file, line: line)
        XCTAssertEqual(evidence.value as? String, "bridges=0", "No project model, no slicer bridge, no engine", file: file, line: line)
    }

    // MARK: Printer

    func testPrintingOverviewShowsJobActionsAndShortcutsBeforeScrolling() throws {
        try launch(fixture: "phase3-printing")
        wait(item("device.job.title"), "label == 'Synthetic bracket'", timeout: 20)
        assertFixedSections()

        let camera = item("phone.card.camera").frame
        let tabBar = app.tabBars.firstMatch.frame
        let pause = app.buttons["device.job.pause"]
        let stop = app.buttons["device.job.stop"]
        let speed = item("controls.speed.menu")
        for action in [pause, stop, speed] {
            XCTAssertTrue(action.exists && canReach(action), action.identifier)
            XCTAssertGreaterThanOrEqual(action.frame.width, 44, action.identifier)
            XCTAssertGreaterThanOrEqual(action.frame.height, 44, action.identifier)
            XCTAssertEqual(action.frame.midY, pause.frame.midY, accuracy: 1)
        }
        XCTAssertLessThan(pause.frame.midX, stop.frame.midX)
        XCTAssertLessThan(stop.frame.midX, speed.frame.midX)

        XCTAssertGreaterThan(pause.frame.minY, camera.maxY)
        showPrinterPage("controls")
        XCTAssertFalse(pause.isHittable)
        for name in ["temperatures", "fanLight", "move"] {
            let shortcut = section(name)
            XCTAssertTrue(shortcut.exists, name)
            let frame = shortcut.frame
            XCTAssertGreaterThanOrEqual(frame.height, 44, name)
            XCTAssertGreaterThanOrEqual(frame.width, 44, name)
            XCTAssertGreaterThan(frame.minY, camera.maxY, name + " is below the pinned camera")
            XCTAssertLessThanOrEqual(frame.maxY, tabBar.minY, name + " is fully visible before scrolling")
            XCTAssertEqual(frame.midY, section("temperatures").frame.midY, accuracy: 1)
            if name == "move" { XCTAssertFalse(shortcut.isEnabled) }
            else { XCTAssertTrue(canReach(shortcut), name) }
        }
        XCTAssertTrue(app.buttons["controls.temp.bed"].exists, "Temperatures are the default")
        XCTAssertFalse(item("controls.fan.1.status").exists)
        XCTAssertFalse(item("controls.jog.home").exists)
        showPrinterPage("filament")
        XCTAssertEqual(section("filament").value as? String, "Open")
        XCTAssertGreaterThan(section("filament").frame.minY, camera.maxY)
        XCTAssertFalse(app.buttons["phone.section.filament"].exists)
        assertNoSlicer()
    }

    func testPrintingShowsTheJobWithPauseAndStop() throws {
        for appearance in ["Dark", "Light"] {
            try launch(fixture: "phase3-printing", appearance: appearance)
            XCTAssertEqual(app.tabBars.buttons.allElementsBoundByIndex.map(\.label), ["Printer", "Files", "Tools"])
            XCTAssertFalse(app.buttons["workspace.prepare"].exists, "No Prepare on an iPhone")
            XCTAssertFalse(app.buttons["workspace.preview"].exists, "No Preview on an iPhone")
            XCTAssertEqual(app.buttons["device.details.open"].label, "Studio test printer")
            XCTAssertEqual(app.staticTexts["device.connection.status"].label, "Connected")
            XCTAssertTrue(app.buttons["device.more"].exists || item("device.more").exists, "The ⋯ menu")
            // Camera and Print stay open. Move remains visible while locked.
            assertFixedSections()
            showPrinterPage("controls")
            let move = app.buttons["phone.section.move"]
            XCTAssertTrue(move.exists)
            XCTAssertFalse(move.isEnabled)
            XCTAssertEqual(move.value as? String, "After print")
            XCTAssertFalse(item("controls.jog.home").exists)
            showPrinterPage("print")
            XCTAssertEqual(section("print").label, "Print")
            let title = item("device.job.title")
            wait(title, "exists == true AND label == 'Synthetic bracket'", timeout: 20)
            XCTAssertEqual(item("device.job.progress").value as? String, "42 percent")
            XCTAssertEqual(item("device.job.layer").label, "Layer 84 / 200")
            XCTAssertTrue((item("device.job.remaining").label).hasPrefix("1 h 26 min left"), item("device.job.remaining").label)
            showPrinterPage("controls")
            XCTAssertTrue(section("temperatures").isSelected)
            XCTAssertFalse((section("fanLight").value as? String ?? "").isEmpty, "Fans has a VoiceOver summary")
            XCTAssertTrue(app.buttons["controls.temp.bed"].exists)
            showPrinterPage("filament")
            XCTAssertEqual(section("filament").value as? String, "Open")
            XCTAssertFalse(app.buttons["phone.section.filament"].exists)
            showPrinterPage("print")
            let pause = app.buttons["device.job.pause"], stop = app.buttons["device.job.stop"]
            reveal(pause)
            XCTAssertTrue(canReach(pause)); XCTAssertTrue(canReach(stop))
            XCTAssertEqual(pause.frame.midY, stop.frame.midY, accuracy: 1, "One row")
            XCTAssertEqual(pause.frame.width, stop.frame.width, accuracy: 1, "Two equal buttons")
            XCTAssertGreaterThanOrEqual(pause.frame.height, 44)
            reveal(section("camera"))
            shot("phone-01-printing-" + appearance.lowercased())
            // Stop asks first, floating: the cards stay where they are.
            reveal(stop)
            let card = item("phone.card.print").frame
            tap(stop)
            XCTAssertTrue(app.buttons["device.job.confirmStop"].waitForExistence(timeout: 5))
            assertSame(item("phone.card.print").frame, card, "The question moves nothing")
            tap(app.buttons["device.job.cancelStop"])
            XCTAssertTrue(app.buttons["device.job.confirmStop"].waitForNonExistence(timeout: 5))
            assertNoSlicer()
            app.terminate()
        }
    }

    func testOvernightFinishWrapsWithoutCrowdingTheLayerCount() throws {
        try launch(fixture: "phase3-overnight-printing")
        let remaining = item("device.job.remaining")
        let layer = item("device.job.layer")
        XCTAssertTrue(remaining.waitForExistence(timeout: 15))
        XCTAssertTrue(remaining.label.hasSuffix(" tomorrow"), remaining.label)
        XCTAssertTrue(layer.waitForExistence(timeout: 15))
        XCTAssertGreaterThan(remaining.frame.height, layer.frame.height, "The overnight estimate wraps")
        XCTAssertLessThanOrEqual(remaining.frame.maxX, layer.frame.minX)
        XCTAssertLessThanOrEqual(layer.frame.maxX, app.frame.maxX)
        reveal(section("camera"))
        shot("phone-18-overnight-print")
        assertNoSlicer()
    }

    func testIdleSaysReadyAndPrintAFileOpensFiles() throws {
        try launch(fixture: "sync")
        XCTAssertEqual(section("print").label, "Status")
        wait(item("device.job.state"), "exists == true AND label == 'Idle'", timeout: 20)
        XCTAssertFalse(app.buttons["device.job.pause"].exists)
        showPrinterPage("controls")
        XCTAssertTrue(section("move").waitForExistence(timeout: 5), "Nothing is printing: Move is there")
        showPrinterPage("print")
        XCTAssertFalse(app.buttons["workspace.printers"].exists, "One printer: no picker")
        let files = app.buttons["device.idle.files"]
        reveal(files)
        XCTAssertEqual(files.label, "Choose a file")
        tap(files)
        XCTAssertTrue(app.tabBars.buttons["Files"].isSelected, "It opens the Files tab")
        XCTAssertTrue(item("storage.page").waitForExistence(timeout: 10))
        assertNoSlicer()
    }

    func testIdleWithSpools() throws {
        for appearance in ["Dark", "Light"] {
            try launch(fixture: "filament", appearance: appearance)
            wait(item("device.job.state"), "exists == true AND label == 'Idle'", timeout: 20)
            assertFixedSections()
            reveal(section("camera"))
            shot("phone-02-idle-" + appearance.lowercased())
            showPrinterPage("controls")
            for heater in ["controls.temp.nozzle.left", "controls.temp.nozzle.right", "controls.temp.bed", "controls.temp.chamber"] {
                reveal(app.buttons[heater])
            }
            showPrinterPage("filament")
            reveal(item("device.filaments.slot.A1"))
            let spools = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'device.filaments.slot.'"))
            XCTAssertGreaterThanOrEqual(spools.count, 4, "Every spool of the unit")
            shot("phone-02b-idle-controls-" + appearance.lowercased())
            app.terminate()
        }
    }

    func testPhoneFilamentPickerOffersCompatibleGenericPETGAndKeepsRFIDReadOnly() throws {
        try launch(fixture: "filament")
        showPrinterPage("filament")
        let tagged = app.buttons["device.filaments.slot.A1"]
        reveal(tagged); tap(tagged)
        XCTAssertTrue(item("filament.slot.sheet").waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["filament.slot.preset"].exists)
        XCTAssertFalse(app.buttons["filament.slot.save"].exists)
        app.buttons["filament.slot.close"].tap()

        let untagged = app.buttons["device.filaments.slot.A3"]
        reveal(untagged); tap(untagged)
        let picker = app.buttons["filament.slot.preset"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        wait(picker, "enabled == true")
        XCTAssertFalse(app.buttons["filament.slot.toolbarSave"].exists, "Opening the slot makes no edit")
        picker.tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap(); search.typeText("Generic PETG")
        let original = app.buttons["filament.slot.preset.GFG99"]
        XCTAssertTrue(original.waitForExistence(timeout: 10))
        XCTAssertTrue(original.label.contains("Generic PETG"))
        let highFlow = app.buttons["filament.slot.preset.GFG96"]
        reveal(highFlow); highFlow.tap()
        let save = app.buttons["filament.slot.toolbarSave"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        XCTAssertTrue(save.isEnabled, "A compatible preset creates a savable draft")
        XCTAssertTrue(picker.label.contains("Generic PETG HF"))
        app.buttons["filament.slot.close"].tap()

        openTool("settings")
        let library = item("app.settings.spools")
        reveal(library); library.tap()
        let add = app.buttons["spools.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 10)); add.tap()
        let libraryPicker = app.buttons["spool.detail.filament"]
        XCTAssertTrue(libraryPicker.waitForExistence(timeout: 10)); libraryPicker.tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 10))
        assertNoSlicer()
    }

    func testTemperatureScaleUsesEachHeatersLimitsAndSendsOnlyTheSelectedTarget() throws {
        try launch(fixture: "filament")
        openControl("temperatures")
        let card = item("phone.card.temperatures")
        let readings = item("controls.heater.readings")
        let draft = item("controls.heater.draft")
        let scale = app.sliders["controls.heater.scale"]
        let minLabel = item("controls.heater.minimum")
        let maxLabel = item("controls.heater.maximum")
        let decrease = app.buttons["controls.heater.decrease"]
        let increase = app.buttons["controls.heater.increase"]
        let apply = app.buttons["controls.heater.apply"]
        let off = app.buttons["controls.heater.off"]
        let bed = app.buttons["controls.temp.bed"]
        let chamber = app.buttons["controls.temp.chamber"]
        let nozzle = app.buttons["controls.temp.nozzle.right"]
        let evidence = card.descendants(matching: .any)["controls.fixture.evidence"].firstMatch
        let heaters = [app.buttons["controls.temp.nozzle.left"], nozzle, bed, chamber]
        XCTAssertTrue(scale.waitForExistence(timeout: 10), "The temperature slider opens with the readings")
        XCTAssertTrue(heaters[0].isSelected, "The first heater is selected before tapping any tile")
        reveal(bed)
        let row = heaters.map(\.frame)
        for (tile, frame) in zip(heaters, row) {
            XCTAssertTrue(canReach(tile), tile.identifier)
            XCTAssertEqual(frame.minY, row[0].minY, accuracy: 1, "All four temperatures start on the same row")
            XCTAssertGreaterThanOrEqual(frame.width, 44, tile.identifier)
            XCTAssertGreaterThanOrEqual(frame.height, 44, tile.identifier)
        }
        for (left, right) in zip(row, row.dropFirst()) {
            XCTAssertLessThanOrEqual(left.maxX, right.minX)
        }
        XCTAssertLessThan(readings.frame.height, 120, "The four readings stay in one compact row above the slider")
        shot("phone-temperature-row")

        for (heater, maximum) in [(nozzle, 350), (chamber, 65), (bed, 120)] {
            reveal(heater)
            let previous = heater.frame
            XCTAssertTrue(heater.isEnabled)
            tap(heater)
            wait(maxLabel, "label == '\(maximum) °C'")
            assertSame(heater.frame, previous, "The selected heater stays in its tile")
            XCTAssertEqual(item("controls.heater.title").frame.midY, draft.frame.midY, accuracy: 1,
                           "The active heater and draft share one adjustment line")
            reveal(scale)
            // A nested scroll can report 44 points as 43.99999999999994.
            XCTAssertGreaterThanOrEqual((scale.frame.height * 1000).rounded(), 44_000)
            scale.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.5)).tap()
            wait(draft, "label == '\(maximum) °C'")
            XCTAssertFalse(increase.isEnabled, "The selected heater stops at its own limit")
        }
        XCTAssertEqual(minLabel.label, "20 °C")
        assertScaleLabelsAligned("controls.heater", midpoint: "70 °C")
        assertNoControlKeyboard()
        let scaleLeft = scale.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
        let scaleMiddle = scale.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        scaleLeft.tap()
        wait(draft, "label == '20 °C'")
        scaleLeft.press(forDuration: 0.05, thenDragTo: scaleMiddle)
        wait(draft, "label == '70 °C'")
        XCTAssertTrue(printerDot("controls").isSelected, "A horizontal drag on the slider adjusts temperature")
        reveal(decrease); tap(decrease)
        wait(draft, "label == '69 °C'")
        reveal(off); tap(off)
        wait(draft, "label == 'Off'")
        XCTAssertFalse(decrease.isEnabled)
        reveal(scale); scaleMiddle.tap()
        wait(draft, "label == '70 °C'")
        reveal(increase); tap(increase)
        wait(draft, "label == '71 °C'")
        let before = try controlFixtureReport(evidence)
        XCTAssertEqual(before["heater_target_command_count"] as? Int, 0)
        XCTAssertEqual(before["bed_target_command_count"] as? Int, 0)
        XCTAssertEqual(before["reported_bed_target"] as? Int, 0)
        reveal(apply)
        shot("phone-temperature-scale")
        tap(apply)
        wait(draft, "label == '71 °C'")
        XCTAssertTrue(scale.exists, "Set keeps the temperature slider open")
        XCTAssertTrue(bed.isSelected, "The applied heater stays selected")
        shot("phone-temperature-scale-after-set")
        reveal(bed, towardStartIfMissing: true)
        wait(bed, "value CONTAINS ' 71°'", timeout: 20)
        let after = try controlFixtureReport(evidence)
        XCTAssertEqual(after["heater_target_command_count"] as? Int, 1)
        XCTAssertEqual(after["bed_target_command_count"] as? Int, 1)
        XCTAssertEqual(after["reported_bed_target"] as? Int, 71)
        // The Move section's Home asks first, as on the iPad.
        openControl("move")
        let home = app.buttons["controls.jog.home"]
        reveal(home)
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        for id in ["controls.jog.xPlus10", "controls.jog.yMinus10", "controls.jog.bedUp10", "controls.jog.bedDown10"] {
            XCTAssertTrue(app.buttons[id].exists, id)
        }
        tap(app.buttons["controls.jog.step.1"])
        XCTAssertTrue(app.buttons["controls.jog.xPlus1"].waitForExistence(timeout: 5), "The step changes what each arrow sends")
        tap(home)
        XCTAssertTrue(app.buttons["controls.confirm.home"].waitForExistence(timeout: 5))
        tap(app.buttons["controls.cancel.home"])
        XCTAssertTrue(app.buttons["controls.confirm.home"].waitForNonExistence(timeout: 5))
        assertNoSlicer()
    }

    func testCardsStayOpenAndKeepTheSelectedControlBetweenLaunches() throws {
        let session = UUID().uuidString
        try launch(fixture: "filament", appearance: "Dark", session: session, legacyFixedFolds: true)
        openControl("fanLight")
        let fans = section("fanLight")
        let slider = app.sliders["controls.fan.scale"]
        reveal(slider)
        XCTAssertTrue(slider.exists)
        reveal(fans)
        tap(fans)
        XCTAssertTrue(fans.isSelected)
        XCTAssertTrue(slider.exists, "Tapping the selected tab keeps its slider open")
        XCTAssertFalse(app.sliders["controls.heater.scale"].exists)
        showPrinterPage("filament")
        XCTAssertFalse(app.buttons["phone.section.filament"].exists, "Filament has no disclosure button")
        XCTAssertTrue(canReach(item("device.filaments.slot.A1")), "Filament is visible without another tap")
        assertFixedSections()
        app.terminate()

        try launch(fixture: "filament", appearance: "Light", session: session)
        showPrinterPage("controls")
        wait(fans, "selected == true AND value == 'Open'")
        XCTAssertTrue(slider.exists, "The selected control survives re-opening")
        showPrinterPage("filament")
        XCTAssertTrue(canReach(item("device.filaments.slot.A1")))
        assertNoSlicer()
    }

    func testPrintingKeepsSpeedWithTheJobAndLocksMoveWhileSwitchingControlsAndSources() throws {
        try launch(fixture: "filament", extra: ["STUDIO_UI_TEST_PENDING_SPEED": "1", "STUDIO_UI_TEST_AWAY_SURFACE": "air"])
        let printCard = item("phone.card.print")
        let speed = printCard.descendants(matching: .any)["controls.speed.menu"].firstMatch
        reveal(speed)
        wait(speed, "value == 'Standard'")
        tap(speed)
        let sport = app.buttons["Sport"]
        XCTAssertTrue(sport.waitForExistence(timeout: 5)); sport.tap()
        wait(speed, "value == 'Sport'")

        let evidence = printCard.descendants(matching: .any)["controls.fixture.evidence"].firstMatch
        XCTAssertTrue(evidence.waitForExistence(timeout: 10))
        wait(evidence, "value CONTAINS 'print_speed'")
        func fixtureReport() throws -> [String: Any] {
            let text = try XCTUnwrap(evidence.value as? String)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }
        XCTAssertEqual((try fixtureReport()["speed_commands"] as? [[String: Any]])?.count, 1)

        showPrinterPage("controls")
        let heater = app.buttons["controls.temp.bed"]
        reveal(section("temperatures"))
        XCTAssertTrue(section("temperatures").isSelected, "A fresh session opens Temperatures")
        reveal(heater)
        openControl("fanLight")
        XCTAssertTrue(heater.waitForNonExistence(timeout: 5), "Only one control interior is open")
        reveal(app.buttons["controls.fan.1.status"])
        let fans = item("phone.card.fanLight")
        XCTAssertTrue(fans.waitForExistence(timeout: 10))
        XCTAssertFalse(fans.descendants(matching: .any)["controls.speed.menu"].firstMatch.exists)
        XCTAssertEqual(item("controls.fan.6.status").value as? String, "Off")
        let fourFans = [1, 2, 3, 6].map { item("controls.fan.\($0).status") }
        let row = fourFans.map(\.frame)
        for (fan, frame) in zip(fourFans, row) {
            XCTAssertTrue(fan.exists, fan.identifier)
            XCTAssertEqual(frame.minY, row[0].minY, accuracy: 1, "All four fans start on the same row")
            XCTAssertGreaterThanOrEqual(frame.width, 44, fan.identifier)
            XCTAssertGreaterThanOrEqual(frame.height, 44, fan.identifier)
        }
        for (left, right) in zip(row, row.dropFirst()) {
            XCTAssertLessThanOrEqual(left.maxX, right.minX)
        }
        shot("phone-four-fans")
        reveal(app.buttons["controls.fan.mode.0"])
        XCTAssertTrue(item("controls.fan.filter").exists)
        let heating = app.buttons["controls.fan.mode.1"]
        XCTAssertTrue(heating.exists)
        XCTAssertFalse(heating.isEnabled)

        reveal(section("fanLight"))
        let move = app.buttons["phone.section.move"]
        XCTAssertTrue(move.exists)
        XCTAssertFalse(move.isEnabled)
        XCTAssertEqual(move.value as? String, "After print")
        move.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertFalse(item("controls.jog.home").exists)
        XCTAssertTrue(fans.exists, "A locked Move shortcut cannot replace Fans")
        showPrinterPage("print")
        reveal(speed, towardStartIfMissing: true)
        XCTAssertEqual(try fixtureReport()["jog_command_count"] as? Int, 0)

        openControl("temperatures")
        reveal(heater)
        XCTAssertTrue(fans.waitForNonExistence(timeout: 5))
        showPrinterPage("filament")
        reveal(item("device.filaments.slot.A1"))
        selectExternalFilamentSource()
        reveal(item("device.filaments.slot.Ext-L"))
        XCTAssertTrue(item("device.filaments.slot.Ext-R").exists)
        XCTAssertFalse(item("device.filaments.slot.A1").exists, "Only the selected source's bays are shown")
        assertNoSlicer()
    }

    // MARK: Files and Tools

    func testOtherPrinterDoesNotInheritH2CCalibrationMenuOrTimes() throws {
        try launch(fixture: "sync-active-p1s")
        openTool("calibrate")
        XCTAssertTrue(item("calibration.items").waitForExistence(timeout: 15))
        let notice = item("phone.calibration.notice")
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertTrue(notice.label.contains("Calibration isn’t available for this printer yet."))
        shot("phone-17-other-printer-dark")
        for key in ["motor_noise", "vibration", "bed_leveling", "bed_cali", "nozzle_cali"] {
            XCTAssertFalse(app.switches["calibration.item." + key].exists, key)
        }
        for duration in ["25 mins", "4 mins", "30 mins", "3–15 mins"] {
            XCTAssertFalse(app.staticTexts[duration].exists, "H2C timings must not be assigned to another model")
        }
        XCTAssertFalse(app.buttons["calibration.start"].isEnabled)
        assertNoSlicer()
    }

    func testGeneralCalibrationDoesNotEnableAnUnsupportedMotorOption() throws {
        try launch(fixture: "filament", extra: ["STUDIO_UI_TEST_PHONE_CALIBRATION_OPTIONS": "0"])
        openTool("calibrate")
        let motor = app.switches["calibration.item.motor_noise"]
        XCTAssertTrue(motor.waitForExistence(timeout: 15), "The phone lists the five general options")
        XCTAssertFalse(motor.isEnabled, "The printer's capability still governs the motor calibration command")
        XCTAssertEqual(motor.value as? String, "0")
        XCTAssertFalse(item("calibration.history").exists)
        assertNoSlicer()
    }

    func testCalibrationOffersSetupBeforeAPrinterIsSaved() throws {
        try launch(fixture: nil)
        openTool("calibrate")
        let setup = app.buttons["calibration.connect"]
        XCTAssertTrue(setup.waitForExistence(timeout: 15))
        XCTAssertEqual(setup.label, "Set up printer")
        XCTAssertFalse(item("calibration.start").exists)
        shot("phone-audit-calibration-setup")
        setup.tap()
        XCTAssertTrue(app.buttons["setup.way.home"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.tabBars.buttons["Printer"].isSelected)
    }

    func testSettingsShowsOpenSourceLicenseAndBuild() throws {
        try launch(fixture: "filament")
        openTool("settings")
        let entry = item("app.settings.license")
        reveal(entry)
        entry.tap()
        let alert = app.alerts["About Polyform Slicer"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        let notice = alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "GNU AGPL v3")).firstMatch
        XCTAssertTrue(notice.exists)
        XCTAssertTrue(notice.label.contains(" · Build "))
        XCTAssertTrue(alert.buttons["View license"].exists)
        shot("phone-about-license")
        alert.buttons["Done"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
    }

    func testFilesCalibrateAndSettings() throws {
        for appearance in ["Dark", "Light"] {
            try launch(fixture: "filament", appearance: appearance)
            app.tabBars.buttons["Files"].tap()
            XCTAssertTrue(item("storage.page").waitForExistence(timeout: 15))
            let model = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'storage.item.'")).firstMatch
            if !model.waitForExistence(timeout: 10) { app.buttons["storage.refresh"].tap() }
            XCTAssertTrue(model.waitForExistence(timeout: 20), "The printer's files are listed")
            XCTAssertTrue(app.navigationBars["Files"].exists)
            shot("phone-04-files-" + appearance.lowercased())
            if appearance == "Dark" { reviewPrintingAFileOnThePrinter() }
            openTool("calibrate")
            XCTAssertTrue(item("calibration.sheet").waitForExistence(timeout: 15))
            XCTAssertEqual(item("calibration.printer").label, item("storage.printer").exists
                           ? item("storage.printer").label : "Studio test printer")
            let generalCardExists = item("calibration.items").exists
            if !generalCardExists {
                let tree = XCTAttachment(string: app.debugDescription)
                tree.name = "calibration-missing-card-tree"; tree.lifetime = .keepAlways; add(tree)
            }
            shot("phone-05a-calibrate-before-check-" + appearance.lowercased())
            XCTAssertTrue(generalCardExists, "The phone keeps general printer calibration")
            XCTAssertFalse(item("calibration.history").exists, "Filament calibration results stay off the phone")
            let keys = ["motor_noise", "vibration", "bed_leveling", "bed_cali", "nozzle_cali"]
            var previousY = -CGFloat.infinity
            for key in keys {
                let toggle = app.switches["calibration.item." + key]
                XCTAssertTrue(toggle.waitForExistence(timeout: 10), key)
                XCTAssertTrue(toggle.isEnabled, key)
                XCTAssertEqual(toggle.value as? String, key == "bed_cali" ? "0" : "1", key)
                XCTAssertGreaterThan(toggle.frame.minY, previousY, "Match the printer's calibration order")
                previousY = toggle.frame.minY
            }
            XCTAssertFalse(app.buttons["calibration.close"].exists, "Calibration uses the Tools back button")
            XCTAssertFalse(item("calibration.flow.open").exists, "The phone does not offer an unavailable slicing action")
            XCTAssertFalse(item("calibration.flow.note").exists, "The phone offers only general printer calibration")
            shot("phone-05-calibrate-" + appearance.lowercased())
            navigateBack(from: "Calibration", to: "Settings")
            openTool("settings")
            for id in ["app.settings.appearance", "app.settings.connection", "app.settings.spools", "app.settings.version"] {
                XCTAssertTrue(item(id).waitForExistence(timeout: 10), id)
            }
            XCTAssertTrue(item("app.settings.version").label.contains("Build"), item("app.settings.version").label)
            shot("phone-06-settings-" + appearance.lowercased())
            let spools = item("app.settings.spools")
            reveal(spools); spools.tap()
            XCTAssertTrue(app.navigationBars["Spools"].waitForExistence(timeout: 10))
            navigateBack(from: "Spools", to: "Settings")
            XCTAssertTrue(app.tabBars.buttons["Tools"].isSelected)
            assertNoSlicer()
            app.terminate()
        }
    }

    func testFilesClearsSelectionWhenChangingCategories() throws {
        try launch(fixture: "filament")
        app.tabBars.buttons["Files"].tap()
        let printer = item("storage.printerName")
        XCTAssertTrue(printer.waitForExistence(timeout: 15))
        let name = printer.label
        let model = item("storage.item.Benchy.gcode.3mf")
        XCTAssertTrue(model.waitForExistence(timeout: 20))

        app.buttons["storage.select"].tap()
        model.tap()
        let selection = item("storage.selection.count")
        wait(selection, "label == '1 file selected'")
        app.buttons["storage.selection.delete"].tap()
        let confirmation = app.alerts.firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
        XCTAssertTrue(confirmation.staticTexts["Delete 1 file from printer storage?"].exists)
        XCTAssertTrue(confirmation.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch.exists)
        confirmation.buttons["Cancel"].tap()
        app.buttons["Timelapse"].tap()
        wait(app.buttons["Timelapse"], "selected == true")
        XCTAssertFalse(selection.exists)

        wait(app.buttons["Models"], "enabled == true")
        app.buttons["Models"].tap()
        wait(app.buttons["Models"], "selected == true")
        app.buttons["storage.select"].tap()
        wait(selection, "label == 'Tap files to select them.'")
    }

    func testFilesWithoutAPrinterOffersSetup() throws {
        try launch(fixture: nil)
        app.tabBars.buttons["Files"].tap()
        let setup = app.buttons["storage.connectionSetup"]
        XCTAssertTrue(setup.waitForExistence(timeout: 10))
        XCTAssertEqual(setup.label, "Set up printer")
        XCTAssertTrue(item("storage.unavailable").label.contains("Set up a printer to see its files."))
        XCTAssertFalse(app.staticTexts["No files to show."].exists)
        setup.tap()
        XCTAssertTrue(app.buttons["setup.way.home"].waitForExistence(timeout: 10))
    }

    /// A file already on the printer: its sheet, a plate, Print, and the iPad's own review. Cancel
    /// leaves it: nothing is sent and no print starts (the fixture's printer is synthetic anyway).
    private func reviewPrintingAFileOnThePrinter() {
        func reveal(_ target: XCUIElement) {
            for _ in 0..<8 where !target.isHittable { app.swipeUp() }
            XCTAssertTrue(target.isHittable, target.identifier)
        }
        let benchy = item("storage.item.Benchy.gcode.3mf")
        XCTAssertTrue(benchy.waitForExistence(timeout: 20)); reveal(benchy); benchy.tap()
        let plate = item("storage.detail.plate.2")
        XCTAssertTrue(plate.waitForExistence(timeout: 30), "The file's plates are read from the printer")
        reveal(plate); plate.tap()
        let print = item("storage.detail.print")
        XCTAssertTrue(print.waitForExistence(timeout: 10))
        XCTAssertEqual(print.label, "Review print")
        XCTAssertTrue(print.isHittable, "Choosing a plate leaves its review action on screen")
        XCTAssertGreaterThanOrEqual(print.frame.minY, plate.frame.maxY - 1)
        XCTAssertLessThanOrEqual(print.frame.maxY, item("storage.detail.info").frame.minY + 1)
        wait(print, "enabled == true", timeout: 15)
        shot("phone-04b-file-details-dark")
        print.tap()
        XCTAssertTrue(item("storage.print.review").waitForExistence(timeout: 10), "Print opens the review first")
        XCTAssertFalse(item("storage.print.confirm").isEnabled, "Nothing prints before the review is complete")
        shot("phone-04c-print-review-dark")
        let cancel = item("storage.print.cancel")
        reveal(cancel); cancel.tap()
        XCTAssertTrue(item("storage.print.review").waitForNonExistence(timeout: 10))
        XCTAssertFalse(item("storage.detail.job").exists, "Cancel starts no print")
        let close = item("storage.detail.close")
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        for _ in 0..<8 where !close.isHittable { app.swipeDown() }
        close.tap()
        XCTAssertTrue(item("storage.page").waitForExistence(timeout: 10))
    }

    // MARK: Several printers

    /// Two printers: the arrow beside the name picks one, and Settings lists both with Add printer.
    func testTwoPrintersGetTheArrowAndSettingsListsThem() throws {
        try launch(fixture: "monitoring", extra: ["STUDIO_UI_TEST_SECOND_PRINTER": "1"])
        let arrow = app.buttons["workspace.printers"]
        XCTAssertTrue(arrow.waitForExistence(timeout: 20), "The printer picker beside the name")
        XCTAssertEqual(arrow.value as? String, "Studio test printer")
        arrow.tap()
        let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Second test printer'")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        second.tap()
        wait(app.buttons["device.details.open"], "label == 'Second test printer'", timeout: 15)
        openTool("settings")
        XCTAssertTrue(app.buttons["app.settings.printers.add"].waitForExistence(timeout: 10), "Add printer")
        XCTAssertTrue(app.buttons["app.settings.connection"].exists && app.buttons["app.settings.printer"].exists,
                      "Both printers are listed")
        app.tabBars.buttons["Printer"].tap()
        wait(app.buttons["device.details.open"], "label == 'Second test printer'", timeout: 15)
        assertNoSlicer()
    }

    // MARK: Phone pairing and scanner (offline fixtures only)

    private func choosePhoneSetupWay(_ way: String) {
        let start = item("phone.setup.start")
        XCTAssertTrue(start.waitForExistence(timeout: 15)); reveal(start)
        XCTAssertEqual(start.label, "Add printer")
        start.tap()
        let choice = app.buttons[way == "home" ? "setup.find.printer.0003" : "setup.way." + way]
        XCTAssertTrue(choice.waitForExistence(timeout: 10)); reveal(choice); choice.tap()
    }

    private func openPhonePrinterFirstPairing(discovery: String = "found-v3", scan: String = "ready",
                                             appearance: String = "Dark", largeText: Bool = false, network: String? = nil) throws {
        var extra = ["STUDIO_UI_TEST_COMPUTER_DISCOVERY": discovery,
                     "STUDIO_UI_TEST_FOUND_PRINTER": "1",
                     "STUDIO_UI_TEST_PAIRING_V3": "setting-up",
                     "STUDIO_UI_TEST_PAIRING_SCAN": scan]
        if let network { extra["STUDIO_UI_TEST_COMPUTER_NETWORK"] = network }
        try launch(fixture: nil, appearance: appearance, extra: extra, largeText: largeText)
        choosePhoneSetupWay("homeAndAway")
        XCTAssertTrue(app.textFields["setup.find.code"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.scan.open"].exists, "A scan cannot bypass the printer code")
        XCTAssertFalse(app.buttons["pairing.key.1"].exists, "The printer comes before the Mac code")
        XCTAssertFalse(item("pairing.settingUp").exists)
    }

    private enum PrinterCodeSubmission { case automatic, connectButton, keyboardGo }

    private func enterPhonePrinterProof(using submission: PrinterCodeSubmission = .automatic) throws {
        let field = app.textFields["setup.find.code"]
        reveal(field)
        StudioMacPairingUITests.type("12345678", into: field)
        switch submission {
        case .connectButton:
            let connect = app.buttons["setup.find.connect"]
            let keyboard = app.keyboards.firstMatch
            let page = app.scrollViews["connection.scroll"]
            for _ in 0..<3 where keyboard.exists && connect.frame.maxY > keyboard.frame.minY {
                let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
                let end = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))
                start.press(forDuration: 0.08, thenDragTo: end)
            }
            XCTAssertTrue(connect.isHittable && connect.isEnabled)
            XCTAssertTrue(!keyboard.exists || connect.frame.midY < keyboard.frame.minY)
            connect.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        case .keyboardGo:
            let go = app.keyboards.firstMatch.buttons.matching(NSPredicate(format: "label ==[c] 'go'")).firstMatch
            XCTAssertTrue(go.waitForExistence(timeout: 5) && go.isHittable)
            go.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        case .automatic:
            StudioMacPairingUITests.connectPrinter(app)
        }
        let notice = item("pairing.message")
        XCTAssertTrue(app.staticTexts["Pair a computer"].waitForExistence(timeout: 10),
                      notice.exists ? notice.label : "No pairing screen or refusal message appeared")
    }

    private func openPhonePairingScanner() {
        let scan = app.buttons["pairing.scan.open"]
        XCTAssertTrue(scan.waitForExistence(timeout: 10)); reveal(scan); scan.tap()
        XCTAssertTrue(item("pairing.scan.preview").waitForExistence(timeout: 10))
    }

    private func assertPairingNotice(_ text: String, identifier: String = "pairing.scan.message",
                                     file: StaticString = #filePath, line: UInt = #line) {
        let notice = item(identifier), expected = "Error: " + text
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", expected), object: notice)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, file: file, line: line)
        XCTAssertEqual(notice.label, expected, file: file, line: line)
    }

    private func assertPhonePairingCodeFits(file: StaticString = #filePath, line: UInt = #line) {
        let viewport = app.frame
        let code = item("pairing.code")
        XCTAssertTrue(code.exists, file: file, line: line)
        XCTAssertGreaterThanOrEqual(code.frame.minX, viewport.minX, file: file, line: line)
        XCTAssertLessThanOrEqual(code.frame.maxX, viewport.maxX, file: file, line: line)
        for identifier in (0...9).map({ "pairing.key.\($0)" }) + ["pairing.key.delete"] {
            let key = app.buttons[identifier]
            XCTAssertTrue(key.exists, file: file, line: line)
            XCTAssertGreaterThanOrEqual(key.frame.width, 44, file: file, line: line)
            XCTAssertGreaterThanOrEqual(key.frame.height, 44, file: file, line: line)
            XCTAssertGreaterThanOrEqual(key.frame.minX, viewport.minX, file: file, line: line)
            XCTAssertLessThanOrEqual(key.frame.maxX, viewport.maxX, file: file, line: line)
        }
        let page = app.scrollViews["connection.scroll"]
        let bottom = app.buttons["pairing.key.0"]
        for _ in 0..<6 where !(bottom.isHittable && viewport.contains(bottom.frame)) { page.swipeUp(velocity: .slow) }
        XCTAssertTrue(bottom.isHittable && viewport.contains(bottom.frame), file: file, line: line)
        XCTAssertTrue(app.buttons["pairing.key.delete"].frame.intersects(viewport), file: file, line: line)
    }

    private func assertPhonePairingHasNotStarted() {
        XCTAssertFalse(item("pairing.settingUp").exists, "No accepted scan or Mac code means no pairing request")
        XCTAssertEqual(app.state, .runningForeground)
    }

    func testPhoneV3MacStartsWithSixDigitEntry() throws {
        try launch(fixture: "first-local-setup", extra: ["STUDIO_UI_TEST_COMPUTER_DISCOVERY": "found-v3",
                   "STUDIO_UI_TEST_FOUND_PRINTER": "1", "STUDIO_UI_TEST_GUIDED_COMPANION": "1",
                   "STUDIO_UI_TEST_PAIRING_V3": "setting-up"])
        choosePhoneSetupWay("homeAndAway")
        XCTAssertFalse(app.buttons["pairing.key.1"].exists)
        try enterPhonePrinterProof(using: .keyboardGo)
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertFalse(item("pairing.scan.preview").exists)
        XCTAssertEqual(item("pairing.code").value as? String, "0 of 6 digits entered")
        for digit in ["3", "8", "1", "0", "4", "2"] {
            let key = app.buttons["pairing.key." + digit]
            reveal(key)
            key.tap()
        }
        XCTAssertTrue(item("pairing.settingUp").waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.key.1"].exists)
    }

    func testPhoneScanFollowsPrinterCodeAndUsesTheExistingPairingFlow() throws {
        try openPhonePrinterFirstPairing()
        shot("phone-qr-printer-first-dark")
        try enterPhonePrinterProof()
        XCTAssertTrue(app.buttons["pairing.scan.open"].waitForExistence(timeout: 10))
        shot("phone-qr-ready-dark")
        openPhonePairingScanner()
        shot("phone-qr-scanner-ready-dark")
        app.buttons["pairing.scan.fixture.accept"].tap()
        XCTAssertTrue(item("pairing.settingUp").waitForExistence(timeout: 10))
        XCTAssertFalse(item("pairing.scan.preview").exists)
        XCTAssertFalse(app.buttons["pairing.key.1"].exists)
        shot("phone-qr-setting-up-dark")
        assertNoSlicer()
    }

    func testPhoneCancelledScanCanReturnToManualWithoutPairing() throws {
        try openPhonePrinterFirstPairing(appearance: "Light"); try enterPhonePrinterProof()
        shot("phone-qr-ready-light")
        openPhonePairingScanner()
        let cancel = app.buttons["pairing.scan.cancel"]
        XCTAssertTrue(cancel.isHittable); cancel.tap()
        XCTAssertTrue(app.buttons["pairing.scan.open"].waitForExistence(timeout: 10))
        XCTAssertFalse(item("pairing.scan.preview").exists)
        assertPhonePairingHasNotStarted()
        shot("phone-qr-cancelled-light")
        openPhonePairingScanner()
        let manual = app.scrollViews["pairing.scan.scroll"].buttons["pairing.scan.manual"]
        reveal(manual); manual.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertFalse(item("pairing.scan.preview").exists)
        XCTAssertEqual(item("pairing.code").value as? String, "0 of 6 digits entered")
        assertPhonePairingHasNotStarted()
        assertPhonePairingCodeFits()
        shot("phone-qr-manual-empty-light")
    }

    func testPhoneInvalidAndStaleScansKeepTheScannerAndManualFallback() throws {
        try openPhonePrinterFirstPairing(); try enterPhonePrinterProof(); openPhonePairingScanner()
        app.buttons["pairing.scan.fixture.invalid"].tap()
        assertPairingNotice("That isn’t a Polyform Slicer pairing code.")
        XCTAssertTrue(item("pairing.scan.preview").exists)
        assertPhonePairingHasNotStarted()
        app.buttons["pairing.scan.fixture.stale"].tap()
        assertPairingNotice("Your computer has a new code. Scan again.")
        XCTAssertTrue(item("pairing.scan.preview").exists)
        XCTAssertTrue(app.buttons["pairing.scan.cancel"].isHittable)
        let manual = app.scrollViews["pairing.scan.scroll"].buttons["pairing.scan.manual"]
        reveal(manual); XCTAssertTrue(manual.isEnabled)
        assertPhonePairingHasNotStarted()
        shot("phone-qr-stale-dark")
        manual.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertEqual(item("pairing.code").value as? String, "0 of 6 digits entered")
        assertPhonePairingHasNotStarted()
    }

    func testPhoneDeniedCameraKeepsManualEntryWithoutLeavingStudio() throws {
        try openPhonePrinterFirstPairing(scan: "denied"); try enterPhonePrinterProof(); openPhonePairingScanner()
        assertPairingNotice("Camera access is off.")
        XCTAssertTrue(app.buttons["pairing.scan.settings"].exists)
        assertPhonePairingHasNotStarted()
        shot("phone-qr-denied-dark")
        let manual = app.scrollViews["pairing.scan.scroll"].buttons["pairing.scan.manual"]
        reveal(manual); manual.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertFalse(item("pairing.scan.preview").exists)
        XCTAssertEqual(item("pairing.code").value as? String, "0 of 6 digits entered")
        assertPhonePairingHasNotStarted()
    }

    func testPhoneV2MacKeepsItsManualCodeWithoutAScanAction() throws {
        try openPhonePrinterFirstPairing(discovery: "found"); try enterPhonePrinterProof()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.scan.open"].exists)
        XCTAssertFalse(item("pairing.scan.preview").exists)
        XCTAssertEqual(item("pairing.code").value as? String, "0 of 6 digits entered")
        assertPhonePairingHasNotStarted()
        shot("phone-qr-v2-manual-dark")
    }

    func testPhoneLargestTextScannerKeepsCancelManualAndNoticeWithinThePhone() throws {
        try openPhonePrinterFirstPairing(scan: "denied", largeText: true)
        try enterPhonePrinterProof(); openPhonePairingScanner()
        assertPairingNotice("Camera access is off.")
        let cancel = app.buttons["pairing.scan.cancel"]
        XCTAssertTrue(cancel.isHittable && app.frame.contains(cancel.frame))
        let scroll = app.scrollViews["pairing.scan.scroll"]
        let notice = item("pairing.scan.message"), manual = scroll.buttons["pairing.scan.manual"]
        let settings = app.buttons["pairing.scan.settings"], dismiss = app.buttons["pairing.scan.message.dismiss"]
        XCTAssertTrue(settings.isHittable && app.frame.contains(settings.frame))
        XCTAssertGreaterThan(settings.frame.width, app.frame.width * 0.7)
        XCTAssertGreaterThanOrEqual(settings.frame.height, 44)
        let barFrame = notice.frame.union(settings.frame).union(dismiss.frame)
        XCTAssertTrue(notice.exists && app.frame.contains(notice.frame))
        for _ in 0..<6 where !(manual.isHittable && app.frame.contains(manual.frame) && !manual.frame.intersects(barFrame)) {
            scroll.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(manual.isHittable && manual.isEnabled)
        XCTAssertTrue(app.frame.contains(manual.frame))
        XCTAssertFalse(manual.frame.intersects(barFrame))
        assertPhonePairingHasNotStarted()
        shot("phone-qr-largest-text-denied-dark")
        manual.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertFalse(item("pairing.scan.preview").exists)
        assertPhonePairingCodeFits()
        shot("phone-qr-largest-text-manual-dark")
        assertPhonePairingHasNotStarted()
    }

    func testPhoneMacSearchDistinguishesOfflineAndPermissionWithoutMovingTheSteps() throws {
        var searchFrame: CGRect?
        for (network, text, opensSettings) in [
            ("unavailable", "Connect to the same network as your computer.", false),
            ("denied", "Polyform Slicer needs to see your network.", true)
        ] {
            try openPhonePrinterFirstPairing(discovery: "missing", network: network)
            try enterPhonePrinterProof()
            let searching = item("pairing.searching")
            XCTAssertTrue(searching.waitForExistence(timeout: 10))
            assertPairingNotice(text, identifier: "pairing.message")
            XCTAssertEqual(app.buttons["pairing.openSettings"].exists, opensSettings)
            XCTAssertFalse(app.buttons["pairing.scan.open"].exists)
            assertPhonePairingHasNotStarted()
            if let searchFrame { assertSame(searching.frame, searchFrame, "Network notice does not move the Mac step") }
            else { searchFrame = searching.frame }
            shot("phone-pairing-network-" + network + "-dark")
        }
    }

    func testPhoneFirstSetupHasOneDeferralAndKeepsShortcutBack() throws {
        try openPhonePrinterFirstPairing(); try enterPhonePrinterProof()
        XCTAssertTrue(app.buttons["pairing.scan.open"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Not now'")).count, 1)
        XCTAssertTrue(app.buttons["setup.close"].isHittable)
        XCTAssertFalse(app.buttons["pairing.back"].exists)
        shot("phone-pairing-one-not-now-dark")
        app.buttons["setup.close"].tap()
        let start = item("phone.setup.start")
        XCTAssertTrue(start.waitForExistence(timeout: 15)); reveal(start); start.tap()
        XCTAssertTrue(app.staticTexts["Pair a computer"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["setup.find.code"].exists, "Closing the sheet retains the printer proof")
        assertPhonePairingHasNotStarted()

        try launch(fixture: nil, appearance: "Light", extra: ["STUDIO_UI_TEST_COMPUTER_DISCOVERY": "found-v3-ready",
                                                             "STUDIO_UI_TEST_FOUND_PRINTER": "1"])
        choosePhoneSetupWay("homeAndAway")
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertTrue(item("pairing.companionGuide").exists)
        XCTAssertEqual(item("pairing.code").value as? String, "0 of 6 digits entered")
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
        assertPhonePairingHasNotStarted()
        let back = app.buttons["pairing.back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10)); XCTAssertEqual(back.label, "Back")
        reveal(back); shot("phone-pairing-shortcut-back-light"); back.tap()
        XCTAssertTrue(app.staticTexts["Nearby printers"].waitForExistence(timeout: 10))
        let printer = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'setup.find.printer.'")).firstMatch
        XCTAssertTrue(printer.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["setup.find.code"].exists, "Back returns to printer selection")
        XCTAssertFalse(app.buttons["setup.find.connect"].exists, "Select a printer before entering its code")
        XCTAssertFalse(app.buttons["pairing.scan.open"].exists)
        reveal(printer); printer.tap()
        XCTAssertTrue(app.textFields["setup.find.code"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.key.1"].exists)
        assertPhonePairingHasNotStarted()
    }

    func testSavedLocalPrinterCanAddCompanionWithoutReset() throws {
        try launch(fixture: nil, extra: ["STUDIO_UI_TEST_SAVED_LOCAL_UPGRADE": "1",
                                        "STUDIO_UI_TEST_COMPUTER_DISCOVERY": "found-v3",
                                        "STUDIO_UI_TEST_PAIRING_V3": "saved"])
        wait(item("device.connection.route"), "label == 'Direct to printer'")
        item("device.more").tap()
        item("device.connection.settings").tap()
        let upgrade = app.buttons["setup.pairMac"]
        XCTAssertTrue(upgrade.waitForExistence(timeout: 10) && upgrade.isHittable)
        XCTAssertFalse(app.textFields["device.host"].exists)
        upgrade.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
        let back = app.buttons["pairing.back"]
        for _ in 0..<6 where !back.isHittable { app.scrollViews["connection.scroll"].swipeUp() }
        back.tap()
        wait(item("connection.route"), "label == 'Direct to printer'")
        reveal(upgrade); upgrade.tap()
        for digit in ["3", "8", "1", "0", "4", "2"] {
            let key = app.buttons["pairing.key." + digit]
            reveal(key); key.tap()
        }
        XCTAssertTrue(item("phone.received.setup.saved").waitForExistence(timeout: 12))
        XCTAssertFalse(upgrade.exists)
        XCTAssertTrue(item("connection.computerPaired").exists)
        wait(item("connection.route"), "label == 'Direct to printer'")
        let check = app.buttons["connection.check"]
        reveal(check); check.tap()
        XCTAssertEqual(item("connection.check.direct").value as? String, "Live printer report")
        XCTAssertEqual(item("connection.check.away").value as? String, "Not verified on this connection")
        XCTAssertFalse(app.buttons["connection.reset"].exists)
        shot("phone-saved-check-connection")
    }

    func testFreshPhoneHandsItsDiscoveredPrinterToANewCompanionAndSaves() throws {
        try launch(fixture: "first-local-setup", extra: ["STUDIO_UI_TEST_COMPUTER_DISCOVERY": "found-v3",
                  "STUDIO_UI_TEST_FOUND_PRINTER": "1", "STUDIO_UI_TEST_GUIDED_COMPANION": "1",
                  "STUDIO_UI_TEST_PAIRING_V3": "saved"])
        choosePhoneSetupWay("homeAndAway")
        XCTAssertTrue(app.textFields["setup.find.code"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.key.1"].exists)
        XCTAssertFalse(app.buttons["setup.pairInstead"].exists)
        try enterPhonePrinterProof(using: .connectButton)
        let firstKey = app.buttons["pairing.key.1"]
        XCTAssertTrue(firstKey.waitForExistence(timeout: 10))
        let saved = item("phone.received.setup.saved")
        for digit in ["3", "8", "1", "0", "4"] {
            let key = app.buttons["pairing.key." + digit]
            reveal(key); key.tap()
        }
        XCTAssertEqual(item("pairing.code").value as? String, "5 of 6 digits entered")
        XCTAssertFalse(saved.exists)
        let lastKey = app.buttons["pairing.key.2"]
        reveal(lastKey); lastKey.tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 15))
        XCTAssertEqual(saved.label, "Setup saved in memory after a simulated printer connection.")
        XCTAssertTrue(item("connection.computerPaired").exists)
        XCTAssertFalse(firstKey.exists)
        shot("phone-fresh-companion-saved")
    }

    func testPhoneConfiguredCompanionSavesItsPrinterAfterSixDigits() throws {
        try launch(fixture: nil, extra: ["STUDIO_UI_TEST_COMPUTER_DISCOVERY": "found-v3-ready",
                                       "STUDIO_UI_TEST_GUIDED_COMPANION": "1", "STUDIO_UI_TEST_PAIRING_V3": "saved"])
        let start = item("phone.setup.start")
        XCTAssertTrue(start.waitForExistence(timeout: 15)); reveal(start); start.tap()
        let shortcut = app.buttons["setup.way.homeAndAway"]
        wait(shortcut, "label CONTAINS 'Use a printer from Companion'")
        XCTAssertTrue(shortcut.label.contains("6-digit code"))
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
        reveal(shortcut); shot("phone-configured-companion-shortcut"); shortcut.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Use the six-digit code in Polyform Slicer Companion. To get a code, choose Pair iPhone or Pair another device."].exists)
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
        for digit in ["3", "8", "1", "0", "4", "2"] {
            let key = app.buttons["pairing.key." + digit]
            reveal(key)
            key.tap()
        }
        XCTAssertTrue(item("phone.received.setup.saved").waitForExistence(timeout: 15))
        XCTAssertTrue(item("connection.computerPaired").exists)
        XCTAssertEqual(item("connection.headline").label, "Not connected")
        XCTAssertFalse(app.buttons["connection.pairMac"].exists)
        XCTAssertFalse(app.buttons["setup.connect"].exists)
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
    }

    func testPhoneLocalSetupWithConfiguredCompanionStillRequiresPrinterProof() throws {
        try launch(fixture: nil, extra: ["STUDIO_UI_TEST_COMPUTER_DISCOVERY": "found-v3-ready",
                                       "STUDIO_UI_TEST_FOUND_PRINTER": "1"])
        choosePhoneSetupWay("home")
        XCTAssertTrue(app.textFields["setup.find.code"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["setup.find.connect"].isEnabled)
        XCTAssertFalse(app.buttons["pairing.key.1"].exists)
        XCTAssertFalse(app.buttons["setup.pairInstead"].exists)
        assertPhonePairingHasNotStarted()
    }

    func testReceivedSetupConnectSavesThroughTheRealPhoneComposition() throws {
        try launch(fixture: nil, extra: ["STUDIO_UI_TEST_PHONE_RECEIVED_SETUP": "1",
                                       "STUDIO_UI_TEST_COMPUTER_DISCOVERY": "found"])
        openTool("settings")
        app.tabBars.buttons["Printer"].tap()
        let start = item("phone.setup.start")
        XCTAssertTrue(start.waitForExistence(timeout: 15)); reveal(start); start.tap()
        let connect = app.buttons["setup.connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        XCTAssertTrue(item("phone.received.setup.unsaved").exists)
        reveal(connect); XCTAssertTrue(connect.isEnabled); connect.tap()
        let saved = item("phone.received.setup.saved")
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        XCTAssertEqual(saved.label, "Setup saved in memory; no transport started.")
        XCTAssertFalse(app.buttons["setup.connect"].exists)
        XCTAssertFalse(item("pairing.message").exists)
        XCTAssertTrue(item("connection.headline").exists)
        XCTAssertTrue(app.buttons["connection.pairMac"].exists, "The imported legacy route requires an upgrade")
        shot("phone-received-setup-saved-dark")
        app.buttons["setup.close"].tap()
        assertNoSlicer()
    }

    // MARK: First setup

    func testLargestTextFirstSetupStaysWithinThePhone() throws {
        try launch(fixture: nil, largeText: true)
        let start = item("phone.setup.start")
        XCTAssertTrue(start.waitForExistence(timeout: 15)); reveal(start)
        shot("phone-12-largest-text-welcome-dark")
        start.tap()
        XCTAssertTrue(item("setup.way.home").waitForExistence(timeout: 10))
        shot("phone-13-largest-text-setup-dark")
        for id in ["setup.way.home", "setup.way.homeAndAway"] {
            let choice = item(id)
            XCTAssertTrue(choice.waitForExistence(timeout: 10), id)
            XCTAssertGreaterThanOrEqual(choice.frame.minX, app.frame.minX, id)
            XCTAssertLessThanOrEqual(choice.frame.maxX, app.frame.maxX, id)
        }
        app.buttons["setup.close"].tap()
        assertNoSlicer()
    }

    func testLargeTextCanSwitchFromFanEditingToBedBelowThePinnedCamera() throws {
        try launch(fixture: "filament", largeText: true)
        openControl("fanLight")
        let fan = app.buttons["controls.fan.1.status"]
        reveal(fan); tap(fan)
        let fanDraft = item("controls.fan.draft")
        wait(fanDraft, "label == '0%'")
        let fanIncrease = app.buttons["controls.fan.increase"]
        reveal(fanIncrease)
        tap(fanIncrease)
        wait(fanDraft, "label == '10%'")
        assertNoControlKeyboard()
        app.tabBars.buttons["Tools"].tap()
        app.tabBars.buttons["Printer"].tap()
        wait(fanDraft, "label == '0%'", timeout: 8)
        wait(fan, "value == '0 percent'")
        let temperatures = section("temperatures")
        reveal(temperatures)
        let viewport = app.scrollViews["phone.printer.pageScroll.controls"].frame
        XCTAssertGreaterThanOrEqual(viewport.minY, item("phone.card.camera").frame.maxY - 0.5,
                                    "At large text sizes the scroll view cannot receive taps behind the pinned camera")
        XCTAssertGreaterThan(temperatures.frame.intersection(viewport).height, 0,
                             "A partly scrolled control still responds on its visible portion")
        tap(temperatures)
        let bed = app.buttons["controls.temp.bed"]
        reveal(bed); tap(bed)
        let bedDraft = item("controls.heater.draft")
        wait(bedDraft, "label == 'Off'")
        XCTAssertFalse(fanDraft.exists)
        XCTAssertFalse(item("camera.setup.sheet").exists)
        let heaterIncrease = app.buttons["controls.heater.increase"]
        reveal(heaterIncrease)
        tap(heaterIncrease)
        wait(bedDraft, "label == '20 °C'")
        assertNoControlKeyboard()
        let scale = app.sliders["controls.heater.scale"]
        reveal(scale)
        let title = item("phone.card.temperatures")
        let beforeDrag = title.frame.minY
        let point = scale.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        let direction: CGFloat = scale.frame.midY - 55 > viewport.minY ? -55 : 55
        point.press(forDuration: 0.03, thenDragTo: point.withOffset(CGVector(dx: 0, dy: direction)),
                    withVelocity: .slow, thenHoldForDuration: 0.05)
        XCTAssertTrue(printerDot("controls").isSelected)
        XCTAssertGreaterThan(abs(title.frame.minY - beforeDrag), 1, "A vertical drag on the slider scrolls the long card")
        wait(bedDraft, "label == '20 °C'")
        shot("phone-largest-bed-after-fan")
    }

    func testFanScaleSnapsInTenPointStepsAndDiscardsEditsUntilSet() throws {
        try launch(fixture: "filament")
        openControl("fanLight")
        let first = app.buttons["controls.fan.1.status"], peer = app.buttons["controls.fan.2.status"]
        reveal(first)
        wait(first, "value == '0 percent'")
        let neighbor = peer.frame
        let evidence = item("phone.card.fanLight").descendants(matching: .any)["controls.fixture.evidence"].firstMatch
        let draft = item("controls.fan.draft")
        let scale = app.sliders["controls.fan.scale"]
        let decrease = app.buttons["controls.fan.decrease"]
        let increase = app.buttons["controls.fan.increase"]
        let apply = app.buttons["controls.fan.apply"]
        wait(draft, "label == '0%'")
        XCTAssertTrue(scale.exists && first.isSelected, "The fan opens with its slider already visible")
        XCTAssertFalse(apply.isEnabled, "Opening a fan leaves its reported speed alone")
        assertNoControlKeyboard()
        for button in [decrease, increase] {
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
        }
        XCTAssertGreaterThan(draft.frame.minY, first.frame.maxY, "The selected fan uses the shared editor below the icons")
        assertSame(peer.frame, neighbor, "Opening a fan keeps its neighbors still")
        XCTAssertFalse(decrease.isEnabled)
        reveal(increase)
        increase.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        wait(draft, "label == '10%'")
        reveal(scale)
        assertScaleLabelsAligned("controls.fan", midpoint: "50%")
        let right = scale.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.5))
        right.tap()
        wait(draft, "label == '100%'")
        XCTAssertFalse(increase.isEnabled)
        let middle = scale.coordinate(withNormalizedOffset: CGVector(dx: 0.515, dy: 0.5))
        right.press(forDuration: 0.05, thenDragTo: middle)
        wait(draft, "label == '50%'")
        XCTAssertTrue(printerDot("controls").isSelected, "A horizontal drag on the slider adjusts its fan")
        XCTAssertEqual(try controlFixtureReport(evidence)["fan_command_count"] as? Int, 0)
        reveal(first)
        tap(first)
        XCTAssertTrue(scale.exists, "Tapping the selected fan keeps its slider open")
        wait(draft, "label == '50%'")
        reveal(apply)
        shot("phone-fan-scale")

        reveal(peer)
        tap(peer)
        wait(draft, "label == '0%'")
        wait(first, "value == '0 percent'")
        reveal(first)
        tap(first)
        wait(draft, "label == '0%'")
        reveal(increase)
        tap(increase)
        wait(draft, "label == '10%'")
        app.tabBars.buttons["Files"].tap()
        app.tabBars.buttons["Printer"].tap()
        wait(draft, "label == '0%'", timeout: 8)
        wait(first, "value == '0 percent'", timeout: 10)
        XCTAssertEqual(try controlFixtureReport(evidence)["fan_command_count"] as? Int, 0)

        reveal(first)
        tap(first)
        wait(draft, "label == '0%'")
        reveal(scale)
        middle.tap()
        wait(draft, "label == '50%'")
        reveal(apply)
        tap(apply)
        wait(first, "value == '50 percent'")
        wait(draft, "label == '50%'")
        XCTAssertTrue(scale.exists, "Set keeps the fan slider open")
        XCTAssertTrue(first.isSelected, "The applied fan stays selected")
        XCTAssertFalse(apply.isEnabled, "The same speed cannot be sent twice")
        shot("phone-fan-scale-after-set")
        let sent = try controlFixtureReport(evidence)
        XCTAssertEqual(sent["fan_command_count"] as? Int, 1)
        XCTAssertEqual(sent["reported_parts_fan_step"] as? Int, 5)
        XCTAssertEqual(peer.frame.width, neighbor.width, accuracy: 0.5, "Applying a fan preserves the grid layout")
    }

    private func assertScaleLabelsAligned(_ prefix: String, midpoint: String,
                                          file: StaticString = #filePath, line: UInt = #line) {
        let scale = app.sliders[prefix + ".scale"].frame
        let left = item(prefix + ".minimum").frame
        let center = item(prefix + ".midpoint")
        let right = item(prefix + ".maximum").frame
        XCTAssertEqual(center.label, midpoint, file: file, line: line)
        XCTAssertEqual(left.minX, scale.minX, accuracy: 1, file: file, line: line)
        XCTAssertEqual(center.frame.midX, scale.midX, accuracy: 1, file: file, line: line)
        XCTAssertEqual(right.maxX, scale.maxX, accuracy: 1, file: file, line: line)
        XCTAssertEqual(left.midY, center.frame.midY, accuracy: 1, file: file, line: line)
        XCTAssertEqual(right.midY, center.frame.midY, accuracy: 1, file: file, line: line)
    }

    private func assertNoControlKeyboard(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(app.keyboards.firstMatch.exists, file: file, line: line)
        XCTAssertFalse(item("numeric.keypad").exists, file: file, line: line)
    }

    private func controlFixtureReport(_ evidence: XCUIElement) throws -> [String: Any] {
        XCTAssertTrue(evidence.waitForExistence(timeout: 10))
        let text = try XCTUnwrap(evidence.value as? String)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func testCameraMenuOpensTimelapseAndChooseAFileReturnsToModels() throws {
        try launch(fixture: "filament")
        let menu = app.buttons["device.camera.options"]
        XCTAssertTrue(menu.waitForExistence(timeout: 8)); menu.tap()
        XCTAssertFalse(app.buttons["device.camera.recording"].exists)
        app.buttons["device.camera.timelapse"].tap()
        XCTAssertTrue(app.tabBars.buttons["Files"].isSelected)
        wait(app.buttons["Timelapse"], "selected == true")
        app.tabBars.buttons["Printer"].tap()
        tap(app.buttons["device.idle.files"])
        XCTAssertTrue(app.tabBars.buttons["Files"].isSelected)
        wait(app.buttons["Models"], "selected == true")
    }

    func testFirstSetupOpensTheTwoBoxesOneAboveTheOther() throws {
        for appearance in ["Dark", "Light"] {
            try launch(fixture: nil, appearance: appearance)
            let start = app.buttons["phone.setup.start"]
            XCTAssertTrue(start.waitForExistence(timeout: 15), "No printer yet: the Printer tab offers setup")
            XCTAssertFalse(app.staticTexts["device.connection.status"].exists, "Nothing to connect yet")
            start.tap()
            let home = app.buttons["setup.way.home"], away = app.buttons["setup.way.homeAndAway"]
            XCTAssertTrue(home.waitForExistence(timeout: 10) && away.exists, "Local help and optional away access")
            XCTAssertTrue(item("setup.find.none").exists, "Discovery runs without choosing a route first")
            XCTAssertTrue(app.buttons["setup.find.again"].exists)
            XCTAssertFalse(app.buttons["connection.check"].exists)
            let orientation: UIDeviceOrientation = appearance == "Dark" ? .landscapeLeft : .landscapeRight
            XCUIDevice.shared.orientation = orientation
            XCTAssertEqual(XCUIDevice.shared.orientation, orientation)
            let window = app.windows.firstMatch.frame
            XCTAssertGreaterThan(window.height, window.width, "The iPhone setup stays in portrait when the phone rotates")
            XCTAssertLessThanOrEqual(home.frame.maxY, away.frame.minY + 1, "One above the other on an iPhone")
            XCTAssertTrue(home.label.hasPrefix("Same network"))
            XCTAssertTrue(away.label.hasPrefix("Away from home"))
            XCTAssertLessThan(away.frame.maxY, app.frame.maxY - 40, "Both choices fit before scrolling")
            XCTAssertEqual(home.frame.minX, away.frame.minX, accuracy: 1)
            XCTAssertTrue(app.buttons["setup.close"].exists, "First setup can be left for later")
            shot("phone-07-setup-" + appearance.lowercased())
            XCUIDevice.shared.orientation = .portrait
            app.buttons["setup.close"].tap()
            XCTAssertTrue(start.waitForExistence(timeout: 10))
            assertNoSlicer()
            app.terminate()
        }
    }
}
