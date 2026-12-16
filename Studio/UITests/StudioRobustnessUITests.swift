import XCTest

/// The owner's "fragile" flows, driven like a person would: quick repeated
/// taps, edits while a slice runs, filament removal, automatic sync from the
/// offline "sync" printer fixture, and adding a 3MF to an open project.
/// No printer is contacted. Screenshots are kept for the robustness report.
@MainActor final class StudioRobustnessUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        // Slices stay open 4 s, so the running slice can be seen and stopped.
        app.launchEnvironment["STUDIO_UI_TEST_SLOW_SLICE"] = "1"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
    }

    override func tearDown() async throws {
        app?.terminate()
        app = nil
    }

    private func launchCube() {
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launch()
        waitEnabled(app.buttons["slice.plate"], timeout: 120)
    }

    func testThreeQuickUndosAllApply() throws {
        launchCube()
        let objects = app.buttons["inspector.tab.objects"]
        waitEnabled(objects); objects.tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "project.object."))
        for _ in 0..<3 { addShape("Cube") }
        wait(rows, "count == 4", timeout: 60)
        attach("robustness-01-four-objects")
        let undo = app.buttons["document.undo"]
        waitEnabled(undo)
        // Three taps in a row, without waiting for each to finish.
        undo.tap(); undo.tap(); undo.tap()
        wait(rows, "count == 1", timeout: 60)
        attach("robustness-02-after-three-undos")
        XCTAssertFalse(app.staticTexts["studio.error"].exists, "No tap failed")
        XCTAssertTrue(app.buttons["document.redo"].isEnabled)
    }

    func testEditWhileSlicingStopsTheSliceAndApplies() throws {
        // The painted two-material sample with supports slices for a few
        // seconds: long enough to edit meanwhile.
        app.launch()
        waitEnabled(app.inspectorButton("profiles.printer.open"), timeout: 120)
        let menu = app.buttons["document.actions"]
        waitEnabled(menu); menu.tap()
        // Menu items expose their labels, not identifiers, on iOS 27.
        let sample = app.buttons["Open sample project"]
        XCTAssertTrue(sample.waitForExistence(timeout: 5)); sample.tap()
        waitEnabled(app.buttons["slice.plate"], timeout: 120)
        // Four quick Clone taps (none dropped) make a plate that slices for a while.
        let clone = app.buttons["object.duplicate"]
        waitEnabled(clone)
        for _ in 0..<4 { clone.tap() }
        let objects = app.buttons["inspector.tab.objects"]
        waitEnabled(objects); objects.tap()
        // Object rows are lazy and expanded part rows can push clones offscreen.
        // Require both the model-backed count and the independently rendered plate.
        XCTAssertEqual(app.staticTexts.matching(identifier: "objects.count").count, 1,
                       "The model-backed object count must have one unique accessibility element")
        let objectCount = app.staticTexts["objects.count"]
        let plate = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        let fiveObjects = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            objectCount.exists && objectCount.label == "5 objects" &&
                ((plate.value as? String)?.hasPrefix("5 objects") == true)
        }, object: nil)
        let result = XCTWaiter.wait(for: [fiveObjects], timeout: 60)
        if result != .completed { attach("robustness-failure") }
        XCTAssertEqual(result, .completed, "All four quick clones must yield five objects in the model and on the plate")
        app.buttons["inspector.tab.process"].tap()
        let layer = app.textFields["settings.layer_height"]
        XCTAssertTrue(layer.waitForExistence(timeout: 30))
        app.buttons["slice.plate"].tap()
        let running = app.buttons["slice.cancel"]
        XCTAssertTrue(running.waitForExistence(timeout: 10), "The slice is running")
        attach("robustness-03-slicing")
        // Edit a Process value while the slice runs: the field is not greyed out.
        XCTAssertTrue(layer.isEnabled, "Settings stay editable while a slice runs")
        layer.tap()
        layer.typeKey("a", modifierFlags: .command)
        layer.typeText("0.24\n")
        if app.buttons["numeric.done"].exists { app.buttons["numeric.done"].tap() }
        wait(layer, "value == '0.24'", timeout: 30)
        // The edit applied by itself (after the short wait) and replaced the slice.
        wait(app.buttons["slice.plate"], "exists == true AND enabled == true", timeout: 60)
        attach("robustness-04-edited-during-slice")
        XCTAssertFalse(app.staticTexts["studio.error"].exists)
        XCTAssertFalse(app.staticTexts["Slicing canceled"].exists, "A slice the edit replaced isn't reported as a failure")
        XCTAssertTrue(app.buttons["document.undo"].isEnabled)
    }

    func testMinusRemovesTheLastFilamentAndMovesItsObjectToFilamentOne() throws {
        launchCube()
        let add = app.inspectorButton("profiles.filament.add.open")
        waitEnabled(add); add.tap()
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").waitForExistence(timeout: 30))
        // Put the cube on filament 2 from the Objects list.
        let objects = app.buttons["inspector.tab.objects"]
        waitEnabled(objects); objects.tap()
        let chip = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "object.filament.")).firstMatch
        waitEnabled(chip); chip.tap()
        let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "2 · ")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 5)); second.tap()
        wait(chip, "value == 'Filament 2'", timeout: 30)
        attach("robustness-05-cube-on-filament-2")
        let remove = app.inspectorButton("profiles.filament.remove")
        waitEnabled(remove); remove.tap()
        XCTAssertTrue(app.buttons["profiles.filament.open.2"].waitForNonExistence(timeout: 30))   // still on the Filaments tab
        app.showInspector(.objects)
        wait(chip, "value == 'Filament 1'", timeout: 30)
        let banner = app.descendants(matching: .any)["undo.banner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 5))
        XCTAssertTrue(banner.label.contains("1 object now uses filament 1"), banner.label)
        attach("robustness-06-filament-removed")
        app.buttons["undo.banner.undo"].tap()   // the notice sits above every tab
        wait(chip, "value == 'Filament 2'", timeout: 30)
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").waitForExistence(timeout: 30))
        attach("robustness-07-removal-undone")
    }

    func testAutomaticPrinterAndMaterialSetupIsOneUndoableChange() throws {
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        app.launch()
        let profile = app.inspectorButton("profiles.printer.open")
        wait(profile, "value CONTAINS %@", value: "H2C", timeout: 90)
        let filament = app.inspectorButton("profiles.filament.open")
        wait(filament, "value CONTAINS %@", value: "Bambu PLA Basic", timeout: 30)
        XCTAssertFalse(app.navigationBars["Printers"].exists)
        XCTAssertFalse(app.buttons["sync.apply"].exists)
        attach("robustness-08-automatic-result")
        waitEnabled(app.buttons["document.undo"])
        app.buttons["document.undo"].tap()
        wait(app.buttons["document.redo"], "enabled == true", timeout: 30)
        XCTAssertFalse(app.buttons["document.undo"].isEnabled, "The initial setup should make one combined edit")
        let before = try XCTUnwrap(profile.value as? String)
        let material = try XCTUnwrap(filament.value as? String)
        app.inspectorButton("profiles.printer.sync").tap()
        waitEnabled(app.buttons["printers.done"])
        XCTAssertFalse(app.buttons["sync.apply"].exists)
        app.buttons["printers.done"].tap()
        waitEnabled(profile)
        XCTAssertEqual(profile.value as? String, before, "Opening Printers must not override Undo")
        XCTAssertEqual(filament.value as? String, material)
        XCTAssertTrue(app.buttons["document.redo"].isEnabled)
        attach("robustness-09-automatic-undone")
        app.buttons["document.redo"].tap()
        wait(profile, "value CONTAINS %@", value: "H2C", timeout: 30)
        wait(filament, "value CONTAINS %@", value: "Bambu PLA Basic", timeout: 30)
    }

    func testSyncWithoutAPrinterAsksToConnect() throws {
        app.launch()
        waitEnabled(app.inspectorButton("profiles.printer.open"), timeout: 120)
        app.inspectorButton("profiles.printer.sync").tap()
        XCTAssertFalse(app.buttons["sync.apply"].exists)
        attach("robustness-10-sync-needs-connection")
        XCTAssertTrue(app.buttons["setup.close"].waitForExistence(timeout: 15), "Connect opens setup without a second Device tap")
        XCTAssertTrue(app.buttons["setup.way.home"].waitForExistence(timeout: 10))
        app.buttons["setup.close"].tap()
        XCTAssertTrue(app.buttons["workspace.prepare"].waitForExistence(timeout: 10))
    }

    /// The Simplify panel applies an amount at once and says what it leaves, Cancel puts the mesh
    /// back, and the object's menu moves it in the list (the print-by-object order).
    /// Owner, 13 Nov 2026 (124.24): "sometimes when i multiselect and then deselect the
    /// settings menu disappears". An object's long settings list was scrolled down; once
    /// nothing (or several objects) is selected the list is a few lines, and the panel must
    /// not stay scrolled past its end, on this tab or the next.
    func testPanelStaysOnScreenWhenObjectSettingsGoAway() throws {
        launchCube()
        let objects = app.buttons["inspector.tab.objects"]
        waitEnabled(objects); objects.tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "project.object."))
        wait(rows, "count >= 1", timeout: 60)
        rows.element(boundBy: 0).tap()
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        let select = app.buttons["objects.selectMultiple"]
        XCTAssertTrue(select.waitForExistence(timeout: 10))
        for _ in 0..<5 { sidebar.swipeUp(velocity: .fast) }
        wait(select, "isHittable == false", timeout: 10)
        attach("panel-shrink-01-scrolled")
        // Empty plate, left of the cube: nothing is selected any more.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.43, dy: 0.67)).tap()
        let hint = app.staticTexts["object.own.select"]
        _ = hint.waitForExistence(timeout: 5)
        attach("panel-shrink-02-deselected")
        XCTAssertTrue(hint.exists, "The short list must be on screen once nothing is selected")
        wait(select, "isHittable == true", timeout: 10)
        let printer = app.buttons["inspector.tab.printer"]
        waitEnabled(printer); printer.tap()
        wait(app.buttons["profiles.printer.sync"], "isHittable == true", timeout: 10)
        attach("panel-shrink-03-printer-tab")
    }

    /// Owner, 13 Nov 2026: "i want to be able to select multiple objects and adjust their settings".
    func testSeveralSelectedObjectsShareOneSettingsForm() throws {
        launchCube()
        let objects = app.buttons["inspector.tab.objects"]
        waitEnabled(objects); objects.tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "project.object."))
        addShape("Sphere")
        wait(rows, "count == 2", timeout: 60)
        let select = app.buttons["objects.selectMultiple"]
        waitEnabled(select); select.tap()
        let all = app.buttons["objects.selectAll"]
        waitEnabled(all); all.tap()
        let title = app.staticTexts["object.own.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        wait(title, "label == '2 objects'", timeout: 10)
        let note = app.staticTexts["object.own.inheritance"]
        XCTAssertTrue(note.label.hasPrefix("A change applies to all 2."), note.label)
        attach("multi-settings-01-two-objects")
        // Back to one object: its own form again.
        select.tap()
        rows.element(boundBy: 0).tap()
        wait(title, "label != '2 objects'", timeout: 10)
    }

    /// Owner, 13 Nov 2026: several printers; an arrow beside Device picks one, and Prepare and
    /// Device follow it. Add printer is in App Settings.
    func testArrowBesideDevicePicksThePrinter() throws {
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "monitoring"
        app.launchEnvironment["STUDIO_UI_TEST_SECOND_PRINTER"] = "1"
        app.launchEnvironment["STUDIO_UI_TEST_FOUND_PRINTER"] = "1"
        app.launch()
        waitEnabled(app.buttons["slice.plate"], timeout: 120)
        let arrow = app.buttons["workspace.printers"]
        XCTAssertTrue(arrow.waitForExistence(timeout: 20))
        XCTAssertEqual(arrow.value as? String, "Studio test printer")
        attach("printers-01-prepare")
        arrow.tap()
        waitEnabled(app.buttons["printers.choose"])
        app.buttons["printers.choose"].tap()
        let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Second test printer'")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        attach("printers-02-menu")
        second.tap()
        XCTAssertTrue(app.staticTexts["Second test printer"].waitForExistence(timeout: 10))
        app.buttons["printers.done"].tap()
        wait(arrow, "value == 'Second test printer'", timeout: 15)
        // Prepare's panel names the picked printer.
        let status = app.descendants(matching: .any)["inspector.status"]
        wait(status, "label CONTAINS 'Second test printer'", timeout: 15)
        attach("printers-03-second-picked")
        app.buttons["workspace.device"].tap()
        XCTAssertTrue(app.buttons["device.details.open"].waitForExistence(timeout: 15))
        wait(app.buttons["device.details.open"], "label == 'Second test printer'", timeout: 15)
        attach("printers-04-device")

        // App Settings opens the same selected printer and Add action.
        app.buttons["app.settings.open"].tap()
        waitEnabled(app.buttons["app.settings.connection"])
        app.buttons["app.settings.connection"].tap()
        let add = app.buttons["app.settings.printers.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["printers.connection"].exists)
        XCTAssertTrue(app.buttons["printers.choose"].exists)
        XCTAssertTrue(app.staticTexts["Second test printer"].exists)
        attach("printers-05-settings")
        add.tap()
        // Add a printer: the one Studio found is already chosen; only its code is typed.
        XCTAssertTrue(app.staticTexts["Add a printer"].waitForExistence(timeout: 10))
        let found = app.buttons["printers.add.found.0003"]
        XCTAssertTrue(found.waitForExistence(timeout: 10))
        XCTAssertTrue(found.isSelected, "The only printer found is the one")
        let code = app.textFields["printers.add.code"]
        XCTAssertTrue(code.waitForExistence(timeout: 10))
        let connect = app.buttons["printers.add.connect"]
        XCTAssertFalse(connect.isEnabled, "Nothing to send before the code is typed")
        XCTAssertFalse(app.textFields["device.host"].exists, "No address or serial number to type")
        XCTAssertFalse(app.buttons["remote.importPairing"].exists, "The Mac's setup file belongs to the first printer")
        XCTAssertFalse(app.buttons["connection.reset"].exists)
        code.tap(); code.typeText("12345678")
        wait(connect, "isEnabled == true", timeout: 10)
        attach("printers-06-add")
        // The three details by hand are one tap away.
        app.buttons["printers.add.byHand"].tap()
        XCTAssertTrue(app.textFields["device.host"].waitForExistence(timeout: 10))
        app.buttons["printers.add.find"].tap()
        XCTAssertTrue(found.waitForExistence(timeout: 10))
        // Left without a printer: the new entry is not kept, the first printer shows again.
        app.buttons["setup.close"].tap()
        wait(arrow, "value == 'Studio test printer'", timeout: 15)
    }

    private func openSecondPrinterSetup() {
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync-p1s-capture"
        app.launchEnvironment["STUDIO_UI_TEST_SECOND_PRINTER_FIXTURE"] = "add-p2s"
        app.launchEnvironment["STUDIO_UI_TEST_FOUND_PRINTER"] = "1"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        launchCube()
        app.buttons["app.settings.open"].tap()
        let printers = app.buttons["app.settings.connection"]
        waitEnabled(printers); printers.tap()
        let status = app.staticTexts["printers.connectionStatus"]
        wait(status, "exists == true AND label CONTAINS 'P1S' AND label CONTAINS 'Local network'")
        XCTAssertFalse(app.buttons["printers.choose"].exists, "Start with only the P1S")
        let add = app.buttons["app.settings.printers.add"]
        waitEnabled(add); add.tap()
        waitEnabled(app.textFields["printers.add.code"])
        XCTAssertTrue(app.buttons["printers.add.found.0003"].isSelected)
    }

    func testAddingP2SAfterP1SShowsRejectionAndKeepsBothPrinters() throws {
        openSecondPrinterSetup()
        let status = app.staticTexts["printers.connectionStatus"]
        let code = app.textFields["printers.add.code"]
        let submit = app.buttons["printers.add.connect"]
        code.tap(); code.typeText("1234567")
        XCTAssertFalse(submit.isEnabled, "A partial code cannot be submitted")
        code.typeText("9")
        waitEnabled(submit); submit.tap()
        let refusal = app.staticTexts["printers.add.message"]
        wait(refusal, "exists == true AND label CONTAINS 'The printer rejected the LAN access code.'")
        XCTAssertTrue(refusal.isHittable)
        XCTAssertFalse(app.textFields["device.host"].exists, "A rejected code must not drop into manual setup")
        XCTAssertEqual(app.buttons["setup.close"].label, "Not now")
        code.tap()
        code.typeText(XCUIKeyboardKey.delete.rawValue + "8")
        XCTAssertTrue(refusal.waitForNonExistence(timeout: 5))
        XCTAssertEqual(code.value as? String, "12345678")
        waitEnabled(submit); submit.tap()
        let done = app.buttons["setup.close"]
        wait(done, "label == 'Done'")
        wait(app.textFields["device.serial"], "value == 'STUDIOTEST0003'")
        XCTAssertTrue(app.descendants(matching: .any)["device.saved-code"].exists)
        done.tap()
        let arrow = app.buttons["workspace.printers"]
        wait(arrow, "exists == true AND value == 'Bambu printer'")
        arrow.tap()
        wait(status, "exists == true AND label CONTAINS 'P2S' AND label CONTAINS 'Local network'")
        let choose = app.buttons["printers.choose"]
        waitEnabled(choose); choose.tap()
        let choices = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'printers.select.'"))
        wait(choices, "count == 2")
        let first = choices.matching(NSPredicate(format: "label == 'Studio test printer'")).firstMatch
        let second = choices.matching(NSPredicate(format: "label == 'Bambu printer'")).firstMatch
        XCTAssertTrue(second.isSelected)
        first.tap()
        wait(status, "label CONTAINS 'P1S' AND label CONTAINS 'Local network'")
        choose.tap()
        waitEnabled(second); second.tap()
        wait(status, "label CONTAINS 'P2S' AND label CONTAINS 'Local network'")
    }

    func testInterruptedSecondPrinterSetupCanCancelAndRetry() throws {
        openSecondPrinterSetup()
        let cancel = app.buttons["printers.add.cancel"]
        let scroll = app.scrollViews["connection.scroll"]
        func reveal(_ control: XCUIElement) {
            waitEnabled(control)
            for _ in 0..<4 where !control.isHittable {
                if control.frame.minY < scroll.frame.minY { scroll.swipeDown(velocity: .slow) }
                else { scroll.swipeUp(velocity: .slow) }
            }
            XCTAssertTrue(control.isHittable)
        }
        func interrupt(_ field: XCUIElement, _ submit: XCUIElement, _ error: XCUIElement) {
            reveal(field); field.tap(); field.typeText("12345677")
            XCTAssertTrue(app.studioHideVisibleKeyboard(timeout: 5))
            reveal(submit); submit.tap()
            wait(error, "exists == true AND label CONTAINS 'Reconnecting automatically'")
            XCTAssertFalse(submit.isEnabled)
            XCTAssertFalse(field.isEnabled)
            reveal(cancel)
            XCTAssertEqual(cancel.label, "Cancel connection")
            cancel.tap()
            waitEnabled(field)
            XCTAssertTrue(error.waitForNonExistence(timeout: 5))
            XCTAssertFalse(cancel.exists)
            XCTAssertEqual(app.buttons["setup.close"].label, "Not now")
        }
        let code = app.textFields["printers.add.code"]
        let submit = app.buttons["printers.add.connect"]
        interrupt(code, submit, app.staticTexts["printers.add.message"])
        XCTAssertTrue(submit.isEnabled)
        let manual = app.buttons["printers.add.byHand"]
        reveal(manual); manual.tap()
        wait(app.textFields["device.host"], "value == '192.168.1.22'")
        wait(app.textFields["device.serial"], "value == 'STUDIOTEST0003'")
        let manualCode = app.secureTextFields["device.access-code"]
        let connect = app.buttons["device.connect"]
        interrupt(manualCode, connect, app.staticTexts["device.form.message"])
        reveal(manualCode); manualCode.tap(); manualCode.typeText("12345678")
        XCTAssertTrue(app.studioHideVisibleKeyboard(timeout: 5))
        reveal(connect); connect.tap()
        let done = app.buttons["setup.close"]
        wait(done, "label == 'Done'")
        XCTAssertFalse(cancel.exists)
        done.tap()
        wait(app.buttons["workspace.printers"], "exists == true AND value == 'Bambu printer'")
    }

    /// First setup without a Mac (owner, 13 Nov 2026: "so easy my mom can do it"): the printer
    /// Studio found fills in its own address and serial number; only the code is typed.
    func testFirstPrinterSetupFillsInAFoundPrinter() throws {
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_FOUND_PRINTER"] = "1"
        app.launch()
        waitEnabled(app.buttons["slice.plate"], timeout: 120)
        app.buttons["app.settings.open"].tap()
        let connection = app.buttons["app.settings.connection"]
        XCTAssertTrue(connection.waitForExistence(timeout: 10)); connection.tap()
        let manual = app.buttons["connection.manualFallback"]
        XCTAssertFalse(app.segmentedControls["connection.tab"].exists, "First setup presents just the two use cases")
        XCTAssertTrue(manual.waitForExistence(timeout: 10)); manual.tap()
        let found = app.buttons["setup.local.found.0003"]
        XCTAssertTrue(found.waitForExistence(timeout: 10))
        found.tap()
        wait(app.textFields["device.host"], "value == '192.168.1.22'", timeout: 10)
        wait(app.textFields["device.serial"], "value == 'STUDIOTEST0003'", timeout: 10)
        XCTAssertTrue(found.isSelected)
        attach("first-setup-01-found")
    }

    /// Direct discovery works without choosing an access mode. The optional
    /// away flow still proves the printer before the six-digit computer code.
    func testFirstSetupOffersAtHomeOrAtHomeAndAway() throws {
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_FOUND_PRINTER"] = "1"
        app.launchEnvironment["STUDIO_UI_TEST_COMPUTER_DISCOVERY"] = "found"
        app.launch()
        waitEnabled(app.buttons["slice.plate"], timeout: 120)
        app.buttons["workspace.device"].tap()
        let connect = app.buttons["device.empty.connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 15)); connect.tap()
        let home = app.buttons["setup.way.home"], away = app.buttons["setup.way.homeAndAway"]
        XCTAssertTrue(home.waitForExistence(timeout: 10)); XCTAssertTrue(away.exists)
        XCTAssertFalse(app.textFields["device.host"].exists, "No address or serial number to type")
        attach("first-setup-01-ways")
        let printer = app.buttons["setup.find.printer.0003"]
        XCTAssertTrue(printer.waitForExistence(timeout: 10))
        let code = app.textFields["setup.find.code"]
        XCTAssertFalse(code.exists)
        home.tap()
        XCTAssertTrue(app.staticTexts["setup.network.help"].exists)
        home.tap()
        printer.tap()
        XCTAssertTrue(code.waitForExistence(timeout: 10), "Tapping a printer opens its code directly")
        let go = app.buttons["setup.find.connect"]
        XCTAssertFalse(go.isEnabled, "Nothing to send before the code is typed")
        code.tap(); code.typeText("12345678")
        wait(go, "isEnabled == true", timeout: 10)
        attach("first-setup-02-home")
        app.buttons["setup.way.back"].tap()
        XCTAssertTrue(away.waitForExistence(timeout: 10)); away.tap()
        XCTAssertTrue(code.waitForExistence(timeout: 10), "The only printer found is picked again")
        XCTAssertFalse(app.buttons["pairing.key.1"].exists, "The Mac's code comes after the printer")
        StudioMacPairingUITests.type("12345678", into: code)
        wait(go, "isEnabled == true", timeout: 10)
        attach("first-setup-03-away-printer")
        StudioMacPairingUITests.connectPrinter(app)
        // The only Mac found is picked: its six digits on the page's own keypad.
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        attach("first-setup-04-away")
        let notNow = app.buttons["setup.close"]
        XCTAssertTrue(notNow.isHittable)
        XCTAssertFalse(app.buttons["pairing.back"].exists)
        notNow.tap()
        XCTAssertTrue(notNow.waitForNonExistence(timeout: 10))

        app.buttons["app.settings.open"].tap()
        let connection = app.buttons["app.settings.connection"]
        XCTAssertTrue(connection.waitForExistence(timeout: 10)); connection.tap()
        // This synthetic handoff proves the printer exclusively in memory (no saved endpoint).
        // Automatic setup must resume directly at Mac pairing, not at the two first-use choices.
        XCTAssertTrue(app.staticTexts["Pair a computer"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["setup.way.home"].exists)
        XCTAssertFalse(app.buttons["setup.way.homeAndAway"].exists)
        XCTAssertFalse(code.exists, "The printer stays set up when Mac pairing is deferred")
        let manual = app.buttons["connection.manualFallback"]
        XCTAssertTrue(manual.exists, "Manual entry remains available after deferring Mac pairing")
        manual.tap()
        XCTAssertTrue(app.textFields["device.host"].waitForExistence(timeout: 10))
    }

    /// A printer set up on this iPad without a Mac: Automatic shows its one status, and pairing
    /// a Mac for away from home is one tap below it.
    func testDirectPrinterShowsItsStatusOnAutomatic() throws {
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync"
        app.launchEnvironment["STUDIO_UI_TEST_COMPUTER_DISCOVERY"] = "found"
        app.launch()
        waitEnabled(app.buttons["slice.plate"], timeout: 120)
        app.buttons["app.settings.open"].tap()
        let connection = app.buttons["app.settings.connection"]
        XCTAssertTrue(connection.waitForExistence(timeout: 10)); connection.tap()
        waitEnabled(app.buttons["printers.connection"])
        app.buttons["printers.connection"].tap()
        XCTAssertFalse(app.segmentedControls["connection.tab"].exists)
        XCTAssertTrue(app.staticTexts["connection.headline"].waitForExistence(timeout: 10))
        let pair = app.buttons["setup.pairMac"]
        XCTAssertTrue(pair.waitForExistence(timeout: 10))
        attach("direct-01-status")
        pair.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        attach("direct-02-pair-mac")
        app.buttons["pairing.back"].tap()
        XCTAssertTrue(pair.waitForExistence(timeout: 10))
    }

    /// The H3C (Bambu Studio 2.9.1): one tool head with a rack of nine hotends. Choosing it
    /// brings its own hotends (eight Standard and one TPU285), and the cube slices for it.
    func testH3CIsChosenWithItsNineHotendsAndSlices() throws {
        launchCube()
        let printer = app.inspectorButton("profiles.printer.open")
        waitEnabled(printer, timeout: 120); printer.tap()
        let model = app.buttons["Bambu Lab H3C"]
        XCTAssertTrue(model.waitForExistence(timeout: 10), "The H3C is among the system printers")
        model.tap()
        let apply = app.buttons["profiles.apply"]
        waitEnabled(apply, timeout: 60)
        let current = app.descendants(matching: .any).matching(identifier: "profiles.printer.current").firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 10))
        attach("h3c-01-review")
        apply.tap()
        XCTAssertTrue(apply.waitForNonExistence(timeout: 60))
        wait(printer, "value CONTAINS 'H3C'", timeout: 30)
        XCTAssertFalse(app.staticTexts["studio.error"].exists)
        // All nine hotends are in view in the nozzle box, the TPU one named as such.
        let box = app.descendants(matching: .any)["profiles.nozzle.box"].firstMatch
        let last = app.descendants(matching: .any)["profiles.nozzle.slot.9"].firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 10))
        XCTAssertTrue(box.frame.insetBy(dx: 11, dy: 0).contains(last.frame), "The ninth hotend is whole and inside the box: \(last.frame) in \(box.frame)")
        XCTAssertTrue(last.label.hasPrefix("Hotend 9"), last.label)
        XCTAssertTrue(last.label.contains("TPU"), last.label)
        attach("h3c-02-applied")

        // Its hotends, as the nozzle setup lists them.
        printer.tap()
        let browse = app.buttons["Select or remove printers…"]
        XCTAssertTrue(browse.waitForExistence(timeout: 10)); browse.tap()
        let nozzles = app.buttons.matching(identifier: "profiles.nozzle.configuration").firstMatch
        XCTAssertTrue(nozzles.waitForExistence(timeout: 20))
        nozzles.tap()
        let rack = app.buttons.matching(identifier: "profiles.nozzle.1.configuration").firstMatch
        XCTAssertTrue(rack.waitForExistence(timeout: 10))
        XCTAssertTrue(rack.label.contains("8 × Standard") && rack.label.contains("1 × TPU285"), rack.label)
        attach("h3c-03-hotends")
        app.buttons["profiles.cancel"].tap()
        XCTAssertTrue(nozzles.waitForNonExistence(timeout: 10))

        waitEnabled(app.buttons["slice.plate"], timeout: 60)
        app.buttons["slice.plate"].tap()
        let layer = app.descendants(matching: .any)["preview.layer"]
        XCTAssertTrue(layer.waitForExistence(timeout: 300), "The cube slices for the H3C")
        XCTAssertFalse(app.staticTexts["studio.error"].exists)
        attach("h3c-04-preview")
    }

    /// Several nozzle sizes on one plate (Bambu Studio 2.9.1, H3C "Multi-diameter mode"): Mixed keeps
    /// every hotend's size, a hotend becomes 0.2 mm, a second filament prints with it, the per-size
    /// settings show Auto, the plate slices, Undo steps back, and a size pill returns to one size.
    func testSeveralNozzleSizesOnTheH3C() throws {
        launchCube()
        let printer = app.inspectorButton("profiles.printer.open")
        waitEnabled(printer, timeout: 120); printer.tap()
        let model = app.buttons["Bambu Lab H3C"]
        XCTAssertTrue(model.waitForExistence(timeout: 10)); model.tap()
        let apply = app.buttons["profiles.apply"]
        waitEnabled(apply, timeout: 60); apply.tap()
        XCTAssertTrue(apply.waitForNonExistence(timeout: 60))
        wait(printer, "value CONTAINS 'H3C'", timeout: 30)

        let mixed = app.buttons["profiles.nozzle.size.mixed"]
        waitEnabled(mixed, timeout: 30); mixed.tap()
        wait(mixed, "selected == true", timeout: 30)
        let size1 = app.descendants(matching: .any)["profiles.filament.size.1"]
        XCTAssertTrue(size1.waitForExistence(timeout: 10))
        wait(size1, "value == '0.4 millimeters'", timeout: 10)
        attach("sizes-01-mixed")

        // Hotend 6 becomes a 0.2 mm hotend.
        let hotend = app.buttons["profiles.nozzle.slot.6"]
        XCTAssertTrue(hotend.waitForExistence(timeout: 10)); hotend.tap()
        let small = app.buttons["0.2 mm"]
        XCTAssertTrue(small.waitForExistence(timeout: 10)); small.tap()
        wait(hotend, "value CONTAINS '0.2 millimeters'", timeout: 30)

        // A second filament, printed with it.
        let add = app.inspectorButton("profiles.filament.add.open")
        waitEnabled(add, timeout: 30); add.tap()
        let size2 = app.descendants(matching: .any)["profiles.filament.size.2"]
        XCTAssertTrue(size2.waitForExistence(timeout: 30))
        waitEnabled(size2, timeout: 30); size2.tap()
        let choice = app.buttons["0.2 mm"]
        XCTAssertTrue(choice.waitForExistence(timeout: 10)); choice.tap()
        wait(size2, "value == '0.2 millimeters'", timeout: 30)
        XCTAssertFalse(app.staticTexts["studio.error"].exists)
        attach("sizes-02-filament-on-0.2")

        // The engine sets these per size: Auto, not a field.
        app.buttons["inspector.tab.process"].tap()
        let strength = app.buttons["settings.page.process.strength"]
        XCTAssertTrue(strength.waitForExistence(timeout: 10))
        if !strength.isHittable { app.scrollViews["settings.pages"].swipeLeft() }
        strength.tap()
        let auto = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'settings.wall_loops' AND identifier ENDSWITH '.auto'")).firstMatch
        for _ in 0..<6 where !auto.exists { app.scrollViews["sidebar"].swipeUp() }
        XCTAssertTrue(auto.waitForExistence(timeout: 10), "Wall loops show Auto in several-sizes mode")
        attach("sizes-03-auto")
        // Quality: under layer height, what the other sizes use (0.2 mm layers on a 0.4 base: 0.1 at 0.2 mm).
        let quality = app.buttons["settings.page.process.quality"]
        if !quality.isHittable { app.scrollViews["settings.pages"].swipeRight() }
        quality.tap()
        let mirror = app.staticTexts["settings.mirror.layer_height"]
        for _ in 0..<4 where !mirror.exists { app.scrollViews["sidebar"].swipeDown() }
        if !mirror.waitForExistence(timeout: 15) { attach("sizes-03b-no-mirror") }
        XCTAssertTrue(mirror.exists, "Layer height lists the other sizes")
        XCTAssertTrue(mirror.label.contains("0.2 → 0.1 ·") || mirror.label.contains("0.2 millimeter nozzle, 0.1 ·"), mirror.label)
        attach("sizes-03b-mirrors")
        app.buttons["inspector.tab.printer"].tap()

        waitEnabled(app.buttons["slice.plate"], timeout: 60)
        app.buttons["slice.plate"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["preview.layer"].waitForExistence(timeout: 300), "Several sizes slice")
        XCTAssertFalse(app.staticTexts["studio.error"].exists)
        attach("sizes-04-preview")
        app.buttons["workspace.prepare"].tap()

        // Undo: filament 2 back on 0.4 mm.
        let undo = app.buttons["document.undo"]
        waitEnabled(undo, timeout: 30); undo.tap()
        wait(size2, "value == '0.4 millimeters'", timeout: 30)

        // The 0.4 pill: back to one size, the chips go.
        let pill = app.buttons["profiles.nozzle.size.0.4"]
        waitEnabled(pill, timeout: 30); pill.tap()
        wait(mixed, "selected == false", timeout: 30)
        XCTAssertTrue(size1.waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["studio.error"].exists)
        attach("sizes-05-one-size")
    }

    func testMixedFilamentPickerShowsProjectColorsInBothModes() throws {
        app.launchEnvironment["STUDIO_UI_TEST_FILAMENT_COLORS"] = "#FF0000;#0000FF;#FFFFFF;#800080"
        launchCube()
        let tools = app.inspectorButton("profiles.filament.manage")
        waitEnabled(tools); tools.tap()
        let addMix = app.buttons["Add mixed filament…"]
        XCTAssertTrue(addMix.waitForExistence(timeout: 10)); addMix.tap()

        // UIKit exposes the menu rows by title. Keep the open menus for visual swatch checks.
        func choice(_ slot: Int) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Filament \(slot) · ")).firstMatch
        }
        let first = app.buttons["mix.component.1"]
        waitEnabled(first, timeout: 10); first.tap()
        waitEnabled(choice(3), timeout: 10)
        XCTAssertFalse(choice(2).isEnabled)
        attach("mix-picker-01-by-hand")
        choice(3).tap()
        wait(first, "value BEGINSWITH 'Filament 3,'")
        wait(app.staticTexts["mix.title"], "label == '3 + 2 · 50/50'")

        let addThird = app.buttons["mix.component.add"]
        waitEnabled(addThird, timeout: 10); addThird.tap()
        let third = app.buttons["mix.component.3"]
        waitEnabled(third, timeout: 10); third.tap()
        waitEnabled(choice(4), timeout: 10)
        XCTAssertFalse(choice(2).isEnabled)
        XCTAssertFalse(choice(3).isEnabled)
        attach("mix-picker-02-third")
        choice(4).tap()
        wait(third, "value BEGINSWITH 'Filament 4,'")

        let mode = app.segmentedControls["mix.mode"].buttons["Match a color"]
        waitEnabled(mode, timeout: 10); mode.tap()
        let target = app.buttons["mix.match.target"]
        wait(target, "value BEGINSWITH 'Filament 4,'")
        wait(app.staticTexts["mix.title"], "label == '1 + 2 + 3 · 40/40/20'", timeout: 30)
        target.tap()
        for slot in 1...4 { waitEnabled(choice(slot), timeout: 10) }
        attach("mix-picker-03-match")
        choice(2).tap()
        wait(target, "value BEGINSWITH 'Filament 2,'")
    }

    /// Color Matching (Bambu Studio 2.9.1): the closest mix of the other filaments to one project
    /// color, added in that color's place on the model, one undo step.
    func testColorMatchingFindsAMixAndTakesTheTargetsPlace() throws {
        app.launchEnvironment["STUDIO_UI_TEST_FILAMENT_COLORS"] = "#FF0000;#0000FF;#FFFFFF;#800080"
        launchCube()
        // The cube prints with filament 4 (purple), the color with no spool of its own.
        let objects = app.buttons["inspector.tab.objects"]
        waitEnabled(objects); objects.tap()
        let chip = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "object.filament.")).firstMatch
        waitEnabled(chip); chip.tap()
        let fourth = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "4 · ")).firstMatch
        XCTAssertTrue(fourth.waitForExistence(timeout: 5)); fourth.tap()
        wait(chip, "value == 'Filament 4'", timeout: 30)

        app.buttons["inspector.tab.printer"].tap()
        let tools = app.buttons["profiles.filament.manage"]
        waitEnabled(tools); tools.tap()
        let addMix = app.buttons["Add mixed filament…"]
        XCTAssertTrue(addMix.waitForExistence(timeout: 10)); addMix.tap()
        let mode = app.segmentedControls["mix.mode"].buttons["Match a color"]
        XCTAssertTrue(mode.waitForExistence(timeout: 10)); mode.tap()
        let target = app.buttons["mix.match.target"]
        wait(target, "value BEGINSWITH 'Filament 4'", timeout: 10)
        // Purple from red, blue and white (the engine's recipe, 40/40/20).
        let title = app.staticTexts["mix.title"]
        wait(title, "label == '1 + 2 + 3 · 40/40/20'", timeout: 30)
        let replace = app.switches["mix.match.replace"]
        XCTAssertTrue(replace.waitForExistence(timeout: 10))
        replace.switches.firstMatch.exists ? replace.switches.firstMatch.tap() : replace.tap()
        let save = app.buttons["mix.save"]
        wait(save, "isEnabled == true", timeout: 20)
        attach("match-01-sheet")
        save.tap()
        XCTAssertTrue(app.buttons["profiles.filament.mix.5"].waitForExistence(timeout: 30))
        XCTAssertFalse(app.staticTexts["studio.error"].exists)
        // The cube now prints with the mix.
        app.showInspector(.objects)
        wait(chip, "value == 'Filament 5'", timeout: 30)
        attach("match-02-cube-on-mix")
        // One undo: the mix goes and the cube is back on filament 4.
        let undo = app.buttons["document.undo"]
        waitEnabled(undo, timeout: 30); undo.tap()
        wait(chip, "value == 'Filament 4'", timeout: 30)
        app.buttons["inspector.tab.printer"].tap()
        XCTAssertTrue(app.buttons["profiles.filament.mix.5"].waitForNonExistence(timeout: 30))
    }

    /// Mixed filaments (Bambu Studio 2.9.1): made from two of the project's filaments, shown in
    /// the list with its blended color, changed to a gradient, removed, and brought back by Undo.
    func testMixedFilamentIsAddedChangedRemovedAndUndone() throws {
        launchCube()
        let printer = app.buttons["inspector.tab.printer"]
        waitEnabled(printer); printer.tap()
        // A mix needs two filaments: + duplicates the project's one.
        let add = app.buttons["profiles.filament.add.open"]
        waitEnabled(add); add.tap()
        XCTAssertTrue(app.descendants(matching: .any)["profiles.filament.open.2"].waitForExistence(timeout: 30))
        let tools = app.buttons["profiles.filament.manage"]
        waitEnabled(tools); tools.tap()
        let addMix = app.buttons["Add mixed filament…"]
        XCTAssertTrue(addMix.waitForExistence(timeout: 10)); addMix.tap()
        let title = app.staticTexts["mix.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "1 + 2 · 50/50")
        XCTAssertTrue(app.descendants(matching: .any)["mix.preview"].exists)
        let save = app.buttons["mix.save"]
        // Enabled once the engine has blended the color.
        wait(save, "isEnabled == true", timeout: 20)
        attach("mix-01-sheet")
        save.tap()
        let cell = app.buttons["profiles.filament.mix.3"]
        XCTAssertTrue(cell.waitForExistence(timeout: 30))
        XCTAssertEqual(cell.value as? String, "Mixed filament, 1 + 2 · 50/50")
        attach("mix-02-listed")

        // Change it to a gradient.
        cell.tap()
        let gradient = app.switches["mix.gradient"]
        XCTAssertTrue(gradient.waitForExistence(timeout: 10))
        gradient.switches.firstMatch.exists ? gradient.switches.firstMatch.tap() : gradient.tap()
        wait(title, "label == '1 → 2'", timeout: 10)
        wait(save, "isEnabled == true", timeout: 20)
        save.tap()
        wait(cell, "value == 'Mixed filament, 1 → 2'", timeout: 30)

        // Remove it; Undo brings it back.
        app.buttons["profiles.filament.mix.remove.3"].tap()
        wait(cell, "exists == false", timeout: 30)
        let undo = app.buttons["document.undo"]
        waitEnabled(undo); undo.tap()
        wait(cell, "exists == true", timeout: 30)
        XCTAssertEqual(cell.value as? String, "Mixed filament, 1 → 2")
    }

    func testSimplifyPanelAndListOrder() throws {
        launchCube()
        let objects = app.buttons["inspector.tab.objects"]
        waitEnabled(objects); objects.tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "project.object."))
        addShape("Sphere")
        wait(rows, "count == 2", timeout: 60)
        let sphere = rows.element(boundBy: 1)
        XCTAssertEqual(sphere.label, "Sphere")
        let id = String(sphere.identifier.dropFirst("project.object.".count))

        openObjectMenu(id, path: ["Tools", "Simplify", "Choose amount…"])
        let panel = app.descendants(matching: .any)["simplify.panel"]
        XCTAssertTrue(panel.waitForExistence(timeout: 15))
        let count = app.staticTexts["simplify.count"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        let full = count.label
        XCTAssertTrue(full.hasSuffix(" triangles") && !full.contains(" of "), full)
        attach("simplify-01-panel")
        let keep = app.textFields["simplify.keep"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        keep.tap()
        keep.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "25\n")
        wait(count, "label CONTAINS ' of '", timeout: 90)
        attach("simplify-02-tried")
        let cancel = app.buttons["simplify.cancel"]
        waitEnabled(cancel); cancel.tap()
        wait(panel, "exists == false", timeout: 30)
        // Cancel restored the mesh: the panel opens on the first count again.
        waitEnabled(app.buttons["object.menu." + id])
        openObjectMenu(id, path: ["Tools", "Simplify", "Choose amount…"])
        XCTAssertTrue(panel.waitForExistence(timeout: 15))
        wait(count, "label == %@", value: full, timeout: 30)
        let done = app.buttons["simplify.done"]
        waitEnabled(done); done.tap()
        wait(panel, "exists == false", timeout: 30)

        // List order: the sphere moves above the cube, and Undo puts it back.
        waitEnabled(app.buttons["object.menu." + id])
        openObjectMenu(id, path: ["List order", "Move up"])
        wait(rows.element(boundBy: 0), "label == 'Sphere'", timeout: 60)
        attach("simplify-03-reordered")
        let undo = app.buttons["document.undo"]
        waitEnabled(undo); undo.tap()
        wait(rows.element(boundBy: 1), "label == 'Sphere'", timeout: 60)
    }

    // MARK: - Helpers

    /// Opens an object's … menu in the Objects list and follows `path` through its submenus.
    private func openObjectMenu(_ id: String, path: [String]) {
        let more = app.buttons["object.menu." + id]
        waitEnabled(more); more.tap()
        for title in path {
            let item = app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 8), "Menu item " + title)
            item.tap()
        }
    }

    private func addShape(_ name: String) {
        let add = app.buttons["tool.add"]
        waitEnabled(add)
        add.tap()
        // The Add menu's item (rows and the object bar may also read "Cube").
        let item = app.buttons[name].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
    }

    private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 60) {
        wait(element, "exists == true AND enabled == true", timeout: timeout)
    }

    private func wait(_ query: XCUIElementQuery, _ format: String, timeout: TimeInterval = 15,
                      file: StaticString = #filePath, line: UInt = #line) {
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: query)], timeout: timeout)
        if result != .completed { attach("robustness-failure") }
        XCTAssertEqual(result, .completed, "\(format) (count \(query.count))", file: file, line: line)
    }

    private func wait(_ element: XCUIElement, _ format: String, value: String? = nil, timeout: TimeInterval = 15,
                      file: StaticString = #filePath, line: UInt = #line) {
        let predicate = value.map { NSPredicate(format: format, $0) } ?? NSPredicate(format: format)
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout)
        if result != .completed { attach("robustness-failure") }
        XCTAssertEqual(result, .completed, "\(element) \(format)", file: file, line: line)
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
