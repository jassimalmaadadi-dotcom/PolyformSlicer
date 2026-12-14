import XCTest

/// The Device screen's stage layout (owner's pick, 10 Nov 2026): the print
/// first in a side panel, the camera over the filament. Offline fixtures
/// only; nothing here reaches a printer.
@MainActor final class StudioDeviceStageUITests: XCTestCase {
    private var app: XCUIApplication!

    /// `layout`: "1" pins the new screen; nil leaves the choice to the app's own setting.
    private func launch(fixture: String, layout: String? = "1") {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString,
                                 "STUDIO_UI_TEST_KEYBOARD": "disconnected",
                                 "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
                                 "STUDIO_UI_TEST_DEVICE_FIXTURE": fixture]
        if let layout { app.launchEnvironment["STUDIO_DEVICE_STAGE"] = layout }
        app.launch()
        addTeardownBlock { @MainActor [app] in app?.terminate() }
        let device = app.buttons["workspace.device"]
        XCTAssertTrue(device.waitForExistence(timeout: 120)); device.tap()
        if layout == nil {
            // The app's own choice on a 13-inch iPad is the board of tiles (13 Nov 2026).
            XCTAssertTrue(app.descendants(matching: .any)["device.board"].firstMatch.waitForExistence(timeout: 30), "The new screen is showing")
        } else {
            XCTAssertTrue(app.buttons["device.stage.tab.print"].waitForExistence(timeout: 30), "The stage layout is showing")
        }
    }

    private func item(_ identifier: String) -> XCUIElement { app.descendants(matching: .any)[identifier].firstMatch }

    private func wait(_ element: XCUIElement, _ format: String, timeout: TimeInterval = 15,
                      file: StaticString = #filePath, line: UInt = #line) {
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)], timeout: timeout)
        XCTAssertEqual(result, .completed, format, file: file, line: line)
    }

    func testPanelCameraAndFilamentShareTheScreen() throws {
        launch(fixture: "filament")
        let tabs = ["print", "controls", "files", "printer"].map { app.buttons["device.stage.tab." + $0] }
        for tab in tabs { XCTAssertTrue(tab.exists && tab.isHittable, tab.identifier) }
        XCTAssertTrue(tabs[0].isSelected, "Print is the first tab")
        let panel = item("device.panel"), camera = item("device.camera.hero"), filament = item("device.filaments")
        XCTAssertTrue(panel.waitForExistence(timeout: 30), "The side panel")
        XCTAssertTrue(camera.waitForExistence(timeout: 30), "The camera")
        XCTAssertTrue(filament.waitForExistence(timeout: 30), "The filament rack")
        // The rack is one section: its title, nozzle lines and buttons keep their own names inside it.
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "device.filaments").count, 1)
        XCTAssertTrue(app.buttons["device.filaments.amsSettings"].exists)
        XCTAssertFalse(app.buttons["device.filaments.syncToProject"].exists)
        XCTAssertEqual(panel.frame.width, 420, accuracy: 2, "The panel is as wide as the Prepare inspector's stage partner")
        XCTAssertGreaterThanOrEqual(camera.frame.minX, panel.frame.maxX, "The camera sits beside the panel")
        XCTAssertEqual(camera.frame.width / camera.frame.height, 16.0 / 9.0, accuracy: 0.05, "The picture keeps its 16:9 shape")
        XCTAssertGreaterThanOrEqual(filament.frame.minY, camera.frame.maxY - 1, "Filament sits under the camera")
        // Every unit is on screen without scrolling sideways: the AMS, the AMS HT and the external spools.
        let window = app.windows.firstMatch.frame
        let units = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "device.ams.info."))
        XCTAssertGreaterThanOrEqual(units.count, 3, "The filament fixture reports three units")
        for index in 0..<units.count {
            let unit = units.element(boundBy: index)
            XCTAssertGreaterThanOrEqual(unit.frame.minX, camera.frame.minX - 1, unit.identifier)
            XCTAssertLessThanOrEqual(unit.frame.minX + 40, window.maxX, unit.identifier + " starts on screen")
        }
        // What each nozzle holds is always said.
        XCTAssertTrue(item("device.filaments.nozzle.right").exists || item("device.filaments.nozzle.left").exists)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = "device-stage-ready"; shot.lifetime = .keepAlways; add(shot)
    }

    func testATemperatureIsTypedAndOnlyDoneSendsIt() throws {
        launch(fixture: "filament")
        let bed = item("controls.temp.bed")
        XCTAssertTrue(bed.waitForExistence(timeout: 30))
        XCTAssertFalse((bed.value as? String ?? "").contains("Pending"))
        // Typing and leaving without Done changes nothing.
        bed.tap()
        let field = app.textFields["controls.temp.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "A tap turns the number into a field")
        XCTAssertTrue(item("controls.temp.hint").exists, "The line under it says how to send")
        XCTAssertFalse(item("controls.temp.set").exists, "There is no dial and no Set button")
        let pad = app.otherElements["numeric.keypad"]
        XCTAssertTrue(pad.waitForExistence(timeout: 10))
        app.buttons["numeric.key.8"].tap(); app.buttons["numeric.key.0"].tap()
        item("device.job.card").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 10), "A tap elsewhere ends typing")
        wait(bed, "exists == true")
        XCTAssertFalse((bed.value as? String ?? "").contains("Pending"), "Leaving the field sends nothing")
        // Typing and Done sends that target.
        bed.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertTrue(pad.waitForExistence(timeout: 10))
        app.buttons["numeric.key.7"].tap(); app.buttons["numeric.key.0"].tap()
        app.buttons["numeric.done"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 10))
        wait(bed, "value CONTAINS '70'", timeout: 20)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = "device-stage-bed-70"; shot.lifetime = .keepAlways; add(shot)
    }

    func testANumberThePrinterCannotTakeStaysInTheField() throws {
        launch(fixture: "filament")
        let bed = item("controls.temp.bed")
        XCTAssertTrue(bed.waitForExistence(timeout: 30))
        bed.tap()
        let field = app.textFields["controls.temp.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertTrue(app.otherElements["numeric.keypad"].waitForExistence(timeout: 10))
        for key in ["9", "9", "9"] { app.buttons["numeric.key." + key].tap() }
        XCTAssertTrue(item("controls.temp.error").waitForExistence(timeout: 5), "An out-of-range number is explained while typing")
        app.buttons["numeric.done"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Done on a refused number keeps the field open")
        XCTAssertTrue(item("controls.temp.error").exists)
    }

    func testControlsKeepsEveryMoveCommand() throws {
        launch(fixture: "filament")
        app.buttons["device.stage.tab.controls"].tap()
        XCTAssertTrue(app.buttons["controls.jog.home"].waitForExistence(timeout: 15))
        // Ten millimetres is the step the page layout starts on.
        for id in ["controls.jog.xPlus10", "controls.jog.xMinus10", "controls.jog.yPlus10", "controls.jog.yMinus10",
                   "controls.jog.bedUp10", "controls.jog.bedDown10"] {
            XCTAssertTrue(app.buttons[id].exists, id)
            XCTAssertGreaterThanOrEqual(app.buttons[id].frame.width, 44, id)
            XCTAssertGreaterThanOrEqual(app.buttons[id].frame.height, 44, id)
        }
        app.buttons["controls.jog.step.1"].tap()
        XCTAssertTrue(app.buttons["controls.jog.xPlus1"].waitForExistence(timeout: 5), "The step changes what each arrow sends")
        XCTAssertFalse(app.buttons["controls.jog.xPlus10"].exists)
        XCTAssertTrue(app.buttons["controls.extruder.extrude"].exists && app.buttons["controls.extruder.retract"].exists)
        // Home still asks once.
        app.buttons["controls.jog.home"].tap()
        let confirm = app.buttons["controls.confirm.home"]
        if confirm.waitForExistence(timeout: 5) { app.buttons["controls.cancel.home"].tap() }
        XCTAssertTrue(item("device.calibration.open").exists, "Calibration is one line in Controls")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = "device-stage-controls"; shot.lifetime = .keepAlways; add(shot)
    }

    func testASelectedSpoolOffersItsActionsAsWords() throws {
        launch(fixture: "filament")
        XCTAssertTrue(item("device.filaments.chooseHint").waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["device.filaments.load"].exists, "No actions until a spool is chosen")
        let spool = item("device.filaments.slot.A1")
        XCTAssertTrue(spool.exists)
        spool.tap()
        for id in ["device.filaments.load", "device.filaments.unload", "device.filaments.edit"] {
            XCTAssertTrue(app.buttons[id].waitForExistence(timeout: 5), id)
        }
        XCTAssertTrue(spool.isSelected)
        XCTAssertFalse(app.navigationBars.firstMatch.exists, "Choosing a spool opens no sheet")
        spool.tap()
        XCTAssertTrue(item("device.filaments.chooseHint").waitForExistence(timeout: 5), "A second tap lets go of the spool")
    }

    func testThePrintTabLeadsWithThePrint() throws {
        launch(fixture: "phase3-printing")
        XCTAssertTrue(item("device.job.title").waitForExistence(timeout: 30))
        let progress = item("device.job.progress"), ribbon = item("device.print.ribbon")
        XCTAssertTrue(progress.exists && ribbon.exists && item("device.job.remaining").exists)
        XCTAssertTrue(app.buttons["device.job.pause"].exists && app.buttons["device.job.stop"].exists)
        XCTAssertLessThan(progress.frame.maxY, item("controls.temp.bed").frame.minY, "The print comes before the temperatures")
        XCTAssertEqual(app.buttons["device.job.pause"].frame.midY, app.buttons["device.job.stop"].frame.midY, accuracy: 2)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = "device-stage-printing"; shot.lifetime = .keepAlways; add(shot)
    }

    func testThePrintStaysInViewOnOtherTabsAndLeadsBack() throws {
        launch(fixture: "phase3-printing")
        XCTAssertFalse(app.buttons["device.stage.jobLine"].exists, "The Print tab leads with the print itself")
        XCTAssertFalse(item("device.printerActivity").exists, "The state is said once")
        XCTAssertEqual(app.staticTexts["device.job.state"].label, "Printing", "The state keeps its exact wording; the layer is its own text")
        for tab in ["controls", "files", "printer"] {
            app.buttons["device.stage.tab." + tab].tap()
            let line = app.buttons["device.stage.jobLine"]
            XCTAssertTrue(line.waitForExistence(timeout: 10), tab)
            XCTAssertTrue(line.label.contains("Synthetic bracket") && line.label.contains("42%"), line.label)
            XCTAssertFalse(item("device.printerActivity").exists, "The job line already says it is printing: " + tab)
        }
        app.buttons["device.stage.jobLine"].tap()
        wait(app.buttons["device.stage.tab.print"], "selected == true")
        XCTAssertTrue(item("device.job.progress").waitForExistence(timeout: 5))
    }

    func testAnIdlePrinterShowsNoJobLine() throws {
        launch(fixture: "filament")
        app.buttons["device.stage.tab.printer"].tap()
        XCTAssertTrue(app.buttons["device.stage.page.update"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["device.stage.jobLine"].exists)
        XCTAssertTrue(item("device.printerActivity").exists, "Away from the Print tab the idle state is still said")
    }

    /// App Settings › Device › New Device screen: on by default, off shows the earlier layout, and the choice sticks.
    func testTheNewScreenIsASettingThatCanBeTurnedOff() throws {
        launch(fixture: "filament", layout: nil)
        XCTAssertFalse(app.buttons["device.tab.status"].exists)
        app.buttons["app.settings.open"].tap()
        let toggle = app.switches["app.settings.deviceLayout"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertEqual(toggle.value as? String, "1", "The new screen is the default")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()   // the knob, not the row's label
        wait(toggle, "value == '0'")
        app.buttons["app.settings.done"].tap()
        XCTAssertTrue(app.buttons["device.tab.status"].waitForExistence(timeout: 10), "Off shows the earlier Device screen")
        XCTAssertFalse(app.buttons["device.stage.tab.print"].exists)
        app.buttons["app.settings.open"].tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()   // the knob, not the row's label
        wait(toggle, "value == '1'")
        app.buttons["app.settings.done"].tap()
        // The new screen is the board on a window this size (13 Nov 2026); it has no tabs.
        XCTAssertTrue(item("device.board").waitForExistence(timeout: 10), "On brings the new screen back")
        XCTAssertFalse(app.buttons["device.tab.status"].exists)
    }

    /// The simulator fixture's own record of what was sent and what the printer then reported.
    private func controlEvidence() -> [String: Any] {
        guard let data = (item("controls.fixture.evidence").value as? String)?.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return value
    }
    private func revealInPanel(_ element: XCUIElement) {
        // The panel scrolls only when its content does not fit.
        let panel = app.scrollViews["device.workspace"]
        for _ in 0..<5 where !(element.exists && element.isHittable) && panel.exists { panel.swipeUp(velocity: .slow) }
        XCTAssertTrue(element.exists && element.isHittable, "Reachable in the side panel: " + element.description)
    }

    /// Air and light sit on the Print tab. The light is switched without a
    /// question, sent once, and the switch ends on what the printer reports.
    func testTheLightSwitchSendsOnceAndFollowsThePrintersReport() throws {
        launch(fixture: "filament")
        let lamp = app.switches["controls.light.toggle"]
        revealInPanel(lamp); wait(lamp, "enabled == true")
        let wasOn = (lamp.value as? String) == "1"
        let before = (controlEvidence()["lamp_commands"] as? [[String: Any]])?.count ?? 0
        lamp.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertFalse(app.alerts.firstMatch.exists, "The light is switched without a question")
        let reported = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (lamp.value as? String) == (wasOn ? "0" : "1")
                && self.controlEvidence()["reported_lamp_on"] as? Bool == !wasOn
                && self.controlEvidence()["pending_lamp"] as? Bool == false
        }, object: nil)
        let reportedWait = XCTWaiter.wait(for: [reported], timeout: 15)
        if reportedWait != .completed {
            // Read every term after the fixed deadline, even when the predicate stopped at the switch.
            // These private attachments may contain synthetic fixture values; never print them.
            let observed = controlEvidence()
            let details = XCTAttachment(string: "wanted_on=\(!wasOn), switch_value=\(String(describing: lamp.value)), switch_frame=\(lamp.frame), hittable=\(lamp.isHittable), commands_before=\(before)\ncontrol_evidence=\(observed)\n\n" + app.debugDescription)
            details.name = "private-stage-lamp-failure-state"; details.lifetime = .keepAlways; add(details)
            let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screen.name = "private-stage-lamp-failure-screen"; screen.lifetime = .keepAlways; add(screen)
        }
        XCTAssertEqual(reportedWait, .completed, "The switch ends on the printer's own report")
        let after = (controlEvidence()["lamp_commands"] as? [[String: Any]])?.count ?? 0
        XCTAssertGreaterThan(after, before, "The tap reached the printer")
        sleep(2)
        XCTAssertEqual((controlEvidence()["lamp_commands"] as? [[String: Any]])?.count ?? 0, after, "Nothing is sent again while waiting")
    }

    /// One drag of a fan slider is one command; the value follows the printer's report.
    func testAFanSliderSendsOneCommand() throws {
        launch(fixture: "filament")
        // With nothing printing the fans sit behind one line on the Print tab.
        let air = app.buttons["device.idle.air"]
        if air.waitForExistence(timeout: 10) { revealInPanel(air); air.tap() }
        let fan = app.sliders.matching(NSPredicate(format: "identifier BEGINSWITH 'controls.fan.' AND identifier ENDSWITH '.slider'")).firstMatch
        XCTAssertTrue(fan.waitForExistence(timeout: 10), "The fans are shown")
        revealInPanel(fan); wait(fan, "enabled == true")
        let before = try XCTUnwrap(controlEvidence()["fan_command_count"] as? Int)
        let reportedBefore = try XCTUnwrap(controlEvidence()["reported_parts_fan_step"] as? Int)
        XCTAssertNotEqual(reportedBefore, 6)
        fan.adjust(toNormalizedSliderPosition: 0.6)
        let sent = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.controlEvidence()["fan_command_count"] as? Int == before + 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [sent], timeout: 10), .completed, "One drag sends one fan command")
        let reported = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.controlEvidence()["reported_parts_fan_step"] as? Int == 6
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reported], timeout: 15), .completed, "The printer's report then shows the new speed")
        XCTAssertEqual(controlEvidence()["fan_command_count"] as? Int, before + 1, "Still one command")
    }
}
