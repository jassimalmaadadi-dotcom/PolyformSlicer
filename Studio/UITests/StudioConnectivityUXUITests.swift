import XCTest

@MainActor final class StudioConnectivityUXUITests: XCTestCase {
    func testFirstSetupOffersHomeAndAwayWithoutTechnicalFields() throws { try inspectSetup(large: false) }
    func testFirstSetupRemainsUsableAtLargestText() throws { try inspectSetup(large: true) }

    func testSettingsActivationStaysSeparateFromDisabledRedoAfterWorkspaceChange() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator fixture only")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Light"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch(); addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        app.buttons["workspace.preview"].tap()
        XCTAssertTrue(app.sliders["preview.layer"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap()
        let settings = app.buttons["app.settings.open"]
        settings.tap()
        XCTAssertTrue(app.buttons["app.settings.done"].waitForExistence(timeout: 10))
        app.buttons["Dark"].tap()
        app.buttons["app.settings.done"].tap()
        app.buttons["workspace.prepare"].tap()

        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"),
                                               object: app.buttons["workspace.prepare"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        let undo = app.buttons["document.undo"], redo = app.buttons["document.redo"]
        XCTAssertTrue(redo.waitForExistence(timeout: 5))
        XCTAssertFalse(redo.isEnabled, "The fixture has no operation to redo")
        XCTAssertTrue(settings.exists && settings.isEnabled && settings.isHittable)
        XCTAssertEqual(settings.frame.width, 44, accuracy: 1,
                       "Settings exposes its own target, not the complete utilities capsule")
        XCTAssertGreaterThanOrEqual(settings.frame.height, 44)
        for neighbor in [undo, redo, app.buttons["sidebar.toggle"]] {
            XCTAssertTrue(neighbor.exists)
            XCTAssertFalse(settings.frame.intersects(neighbor.frame),
                           "Settings activation must not overlap " + neighbor.identifier)
        }
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "settings-activation-after-preview-device-prepare"; tree.lifetime = .keepAlways; add(tree)
        stop("settings-activation-targets", app)

        // Disabled controls keep their touch explanations and remain inert.
        let projectBefore = app.buttons["document.actions"].value as? String
        let undoBefore = undo.label
        redo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.staticTexts["Nothing to redo"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["document.actions"].value as? String, projectBefore)
        XCTAssertEqual(undo.label, undoBefore)
        XCTAssertFalse(redo.isEnabled)
        app.buttons["workspace.prepare"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(popover.waitForNonExistence(timeout: 5))

        // Exercise the actual accessibility button. No corrected coordinate,
        // retry, or direct sheet hook may mask a wrongly enlarged hit frame.
        settings.tap()
        XCTAssertTrue(app.buttons["app.settings.done"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["System"].exists)
        XCTAssertFalse(app.popovers.staticTexts["Nothing to redo"].exists)
        app.buttons["System"].tap()
        XCTAssertTrue(app.buttons["System"].isSelected)
        stop("settings-activation-opens-appearance", app)
        app.buttons["app.settings.done"].tap()
        XCTAssertTrue(app.buttons["app.settings.done"].waitForNonExistence(timeout: 5))
        #endif
    }

    func testAppSettingsOpensTheConnectionPageInLightMode() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Light"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch(); addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        app.buttons["app.settings.open"].tap()
        XCTAssertTrue(app.buttons["app.settings.connection"].waitForExistence(timeout: 10))
        stop("pairing-light-app-settings", app)
        app.buttons["app.settings.connection"].tap() // App Settings › Connection
        XCTAssertTrue(app.navigationBars["Connection"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["connection.manualFallback"].waitForExistence(timeout: 10))
        let away = app.buttons["setup.way.homeAndAway"]
        XCTAssertTrue(away.waitForExistence(timeout: 10)); XCTAssertTrue(app.buttons["setup.way.home"].exists)
        away.tap()
        let searching = app.descendants(matching: .any)["setup.find.none"]
        XCTAssertTrue(searching.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.key.1"].exists, "The Mac's code comes after the printer")
        XCTAssertFalse(app.textFields["device.host"].exists)
        XCTAssertFalse(app.buttons["remote.importPairing"].exists)
        XCTAssertFalse(app.buttons["remote.check"].exists, "Nothing is set up: no status rows or checks")
        stop("pairing-light-search", app)
        let manual = app.buttons["setup.local"]
        XCTAssertTrue(manual.waitForExistence(timeout: 10))
        manual.tap()
        XCTAssertTrue(app.textFields["device.host"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.secureTextFields["device.access-code"].exists && app.textFields["device.serial"].exists)
        XCTAssertFalse(app.buttons["device.connect"].isEnabled)
        XCTAssertFalse(app.textFields["controller.address"].exists)
        XCTAssertFalse(app.textFields["controller.fingerprint"].exists)
        stop("pairing-light-manual", app)
        app.buttons["setup.automatic"].tap()
        XCTAssertTrue(searching.waitForExistence(timeout: 10))
        app.buttons["setup.close"].tap()
        XCTAssertTrue(app.buttons["app.settings.connection"].waitForNonExistence(timeout: 10))
    }

    private func inspectSetup(large: Bool) throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_COMPUTER_DISCOVERY"] = "found"
        app.launchEnvironment["STUDIO_UI_TEST_FOUND_PRINTER"] = "1"
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch(); addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap()
        XCTAssertTrue(app.buttons["device.empty.connect"].waitForExistence(timeout: 10))
        app.buttons["device.empty.connect"].tap()
        let close = app.buttons["setup.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        let page = app.scrollViews["connection.scroll"].firstMatch
        func reveal(_ element: XCUIElement) {
            for _ in 0..<8 where !(element.exists && element.isHittable) { page.swipeUp(velocity: .slow) }
            XCTAssertTrue(element.exists && element.isHittable, element.identifier)
        }
        XCTAssertFalse(app.segmentedControls["connection.tab"].exists)
        XCTAssertFalse(app.textFields["controller.address"].exists)
        XCTAssertFalse(app.textFields["controller.fingerprint"].exists)
        XCTAssertFalse(app.textFields["device.host"].exists)
        XCTAssertFalse(app.buttons["remote.check"].exists)
        XCTAssertFalse(app.staticTexts["Not set up on the Mac"].exists)
        XCTAssertTrue(app.buttons["setup.find.printer.0003"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["setup.usb"].exists)
        // Manual entry remains available before selecting a connection.
        let manual = app.buttons["connection.manualFallback"]
        reveal(manual); manual.tap()
        XCTAssertTrue(app.textFields["device.host"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["device.connect"].isEnabled)
        XCTAssertFalse(app.textFields["device.name"].exists)
        XCTAssertFalse(app.switches["device.remember"].exists)
        stop(large ? "setup-large-home-fields" : "setup-home-fields", app)
        app.buttons["setup.automatic"].tap()

        let away = app.buttons["setup.way.homeAndAway"]
        XCTAssertTrue(away.waitForExistence(timeout: 10)); XCTAssertTrue(app.buttons["setup.way.home"].exists)
        stop(large ? "setup-large-ways" : "setup-ways", app)
        reveal(away); away.tap()
        let printerCode = app.textFields["setup.find.code"]
        XCTAssertTrue(printerCode.waitForExistence(timeout: 10), "The only printer found is picked")
        XCTAssertFalse(app.descendants(matching: .any)["pairing.code"].exists, "The Mac's code comes after the printer")
        stop(large ? "setup-large-printer" : "setup-printer", app)
        reveal(printerCode)
        if !large {
            StudioMacPairingUITests.type("123456", into: printerCode)
            XCTAssertTrue(app.staticTexts["setup.find.lengthHint"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["setup.find.connect"].isEnabled)
        }
        StudioMacPairingUITests.type("12345678", into: printerCode)
        if !large {
            let action = app.buttons["setup.find.connect"]
            XCTAssertTrue(action.isEnabled && action.isHittable)
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
            let keyboard = app.keyboards.firstMatch
            if keyboard.exists { XCTAssertLessThanOrEqual(action.frame.maxY, keyboard.frame.minY + 1) }
            stop("setup-printer-entered", app)
        }
        StudioMacPairingUITests.connectPrinter(app)
        let code = app.descendants(matching: .any)["pairing.code"]
        XCTAssertTrue(code.waitForExistence(timeout: 10))
        XCTAssertEqual(code.value as? String, "0 of 6 digits entered")
        stop(large ? "setup-large-welcome" : "setup-welcome", app)

        // Change shows the Macs that were found; choosing one returns to the code.
        let change = app.buttons["pairing.chooseAgain"]
        for _ in 0..<5 where !change.isHittable { page.swipeDown(velocity: .slow) }
        XCTAssertTrue(change.isHittable); change.tap()
        let computer = app.buttons["pairing.computer." + String(repeating: "a", count: 32)]
        XCTAssertTrue(computer.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.key.1"].exists, "No code can be entered before a Mac is chosen")
        stop(large ? "pairing-large-computer" : "pairing-computer", app)
        reveal(computer); computer.tap()
        XCTAssertTrue(code.waitForExistence(timeout: 10))

        // Six taps on the page's own keys. The sixth one sends the code; there is no separate Pair button.
        let zero = app.buttons["pairing.key.0"]
        reveal(zero); zero.tap(); zero.tap()
        XCTAssertEqual(code.value as? String, "2 of 6 digits entered")
        XCTAssertFalse(app.descendants(matching: .any)["pairing.message"].exists, "Two digits send nothing")
        let delete = app.buttons["pairing.key.delete"]
        reveal(delete); delete.tap()
        XCTAssertEqual(code.value as? String, "1 of 6 digits entered")
        zero.tap()
        stop(large ? "pairing-large-code" : "pairing-code", app)
        zero.tap(); zero.tap()
        for digit in ["1", "2"] { let key = app.buttons["pairing.key." + digit]; reveal(key); key.tap() }
        // The fixture never opens a pairing connection: it answers that the code did not match.
        let message = app.descendants(matching: .any)["pairing.message"]
        for _ in 0..<6 where !message.exists { page.swipeUp(velocity: .slow) }
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        XCTAssertEqual(code.value as? String, "0 of 6 digits entered", "A failed attempt clears the temporary code")
        XCTAssertFalse(app.buttons["setup.connect"].exists)
        stop(large ? "pairing-large-retry" : "pairing-retry", app)
        XCTAssertTrue(close.isHittable); close.tap()
        XCTAssertTrue(app.buttons["device.empty.connect"].waitForExistence(timeout: 10), "Leaving setup keeps Connect available")
    }

    private func stop(_ name: String, _ app: XCUIApplication) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); image.name = name; image.lifetime = .keepAlways
        add(image)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            sleep(2)
            try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                      atomically: true, encoding: .utf8)
            sleep(3)
        }
    }
}

@MainActor extension StudioConnectivityUXUITests {
    /// The Manual tab at the largest text size with the software keyboard: every field stays
    /// in view while it is typed in, and leaving without Connect changes nothing.
    /// No Connect/Return/Go is sent: the Serial field's submit connects, so no typed string ends in a newline.
    func testLargestManualPrinterFieldsAndKeyboardCancelWithoutConnecting() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator navigation capture only")
        #else
        continueAfterFailure = false
        executionTimeAllowance = 360
        let app = XCUIApplication()
        app.launchEnvironment.merge([
            "STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube",
            "STUDIO_UI_TEST_DEVICE_FIXTURE": "",
            "STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "",
            "STUDIO_UI_TEST_COMPUTER_DISCOVERY": "found",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected",
            "STUDIO_UI_TEST_APPEARANCE": "Dark"
        ]) { _, new in new }
        app.launchArguments += ["-UIPreferredContentSizeCategoryName",
                                "UICTContentSizeCategoryAccessibilityXXXL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        // The object bar appears before the isolated fixture's initial recovery
        // save completes. Record the baseline only after that public state settles.
        let document = app.buttons["document.actions"]
        let recovered = XCTNSPredicateExpectation(predicate: NSPredicate(
            format: "exists == true AND enabled == true AND value == %@",
            "UI test cube, Saved on this iPad"), object: document)
        XCTAssertEqual(XCTWaiter.wait(for: [recovered], timeout: 30), .completed,
                       "The fixture's initial recovery save must finish before recording the project baseline")
        let projectBefore = try XCTUnwrap(document.value as? String)
        let placementIDs = ["selection.x", "selection.y", "selection.rotation", "selection.scale"]
        var placementBefore: [String: String] = [:]
        for id in placementIDs {
            let field = app.textFields[id]
            XCTAssertTrue(field.waitForExistence(timeout: 10), id)
            let value = try XCTUnwrap(field.value as? String, id)
            XCTAssertFalse(value.isEmpty, id + " must expose its numeric value")
            placementBefore[id] = value
        }
        let historyIDs = ["document.undo", "document.redo"]
        var historyLabelsBefore: [String: String] = [:]
        var historyEnabledBefore: [String: Bool] = [:]
        for id in historyIDs {
            let action = app.buttons[id]
            XCTAssertTrue(action.exists, id)
            historyLabelsBefore[id] = action.label
            historyEnabledBefore[id] = action.isEnabled
        }
        app.buttons["workspace.device"].tap()
        let emptyConnect = app.buttons["device.empty.connect"]
        XCTAssertTrue(emptyConnect.waitForExistence(timeout: 10))
        emptyConnect.tap()
        let close = app.buttons["setup.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        let manual = app.buttons["connection.manualFallback"]
        for _ in 0..<10 where !manual.isHittable { app.scrollViews["connection.scroll"].swipeUp(velocity: .slow) }
        XCTAssertTrue(manual.isHittable); manual.tap()

        let host = app.textFields["device.host"]
        let code = app.secureTextFields["device.access-code"]
        let serial = app.textFields["device.serial"]
        let connect = app.buttons["device.connect"]
        let page = app.scrollViews.containing(.textField, identifier: "device.host").firstMatch
        XCTAssertTrue(host.waitForExistence(timeout: 10))
        XCTAssertTrue(page.exists)
        captureManualForm("manual-large-fields-top", app)
        XCTAssertFalse(connect.isEnabled)
        XCTAssertTrue(close.isHittable)
        func visible(_ element: XCUIElement) -> Bool {
            guard element.exists, element.isHittable, app.frame.contains(element.frame) else { return false }
            return app.studioVisibleKeyboard.map { !element.frame.intersects($0.frame) } ?? true
        }
        func reveal(_ element: XCUIElement) {
            for _ in 0..<10 where !visible(element) {
                if element.exists && element.frame.minY < page.frame.minY { page.swipeDown(velocity: .slow) }
                else { page.swipeUp(velocity: .slow) }
            }
            XCTAssertTrue(visible(element), "The row must be fully in view: " + element.identifier)
        }

        // Reserved documentation host and synthetic values; never submitted.
        let fields: [(XCUIElement, String, String)] = [
            (host, "203.0.113.12", "host"),
            (code, "TESTONLY", "access-code"),
            (serial, "UITESTPRINTER01", "serial")
        ]
        func hideKeyboard() {
            XCTAssertTrue(app.studioHideVisibleKeyboard(timeout: 5),
                          "A visible keyboard must dismiss through its own on-screen Hide button")
        }
        for (field, draft, marker) in fields {
            // Bring the row into view with the keyboard down, then tap it: the page itself must
            // keep the field being typed in above the keyboard.
            hideKeyboard()
            reveal(field)
            field.tap()
            let keyboardShown = app.studioWaitForKeyboard(visible: true, timeout: 5)
            XCTAssertTrue(keyboardShown,
                          "Software keyboard must be visible; hardware-keyboard-only input is not this coverage")
            let typingKeyboard = try XCTUnwrap(app.studioVisibleKeyboard)
            // Exercise the visible software keys whose layout this test verifies.
            for character in draft {
                let label = String(character)
                if character.isUppercase && !typingKeyboard.keys[label].exists {
                    let shift = typingKeyboard.keys["shift"].firstMatch
                    XCTAssertTrue(shift.exists && shift.isHittable, "The on-screen Shift key must be available")
                    shift.tap()
                }
                let key = typingKeyboard.keys[label].firstMatch
                XCTAssertTrue(key.exists && key.isHittable, "The required on-screen key must be available")
                key.tap()
            }
            captureManualForm("manual-large-keyboard-" + marker, app)
            let keyboard = try XCTUnwrap(app.studioVisibleKeyboard, "The keyboard must intersect the app")
            XCTAssertTrue(app.frame.contains(field.frame) && !field.frame.intersects(keyboard.frame),
                          "The field being typed in stays above the keyboard: " + marker)
            XCTAssertTrue(close.isHittable)
            XCTAssertTrue(app.frame.contains(close.frame))
            XCTAssertFalse(close.frame.intersects(keyboard.frame))
            if field.elementType == .secureTextField {
                XCTAssertNotEqual(field.value as? String, "8 characters", "Fake code replaced its placeholder")
            } else {
                // Freeze the value at the original assertion point: collecting a failure attachment
                // must not give a later edit another chance to turn this mismatch into a pass.
                let actual = field.value as? String
                if actual != draft {
                    let details = XCTAttachment(string: "field=\(marker), expected=\(String(reflecting: draft)), actual=\(String(reflecting: actual)), field_frame=\(field.frame), keyboard_frame=\(keyboard.frame)\nPrivate synthetic input evidence; do not publish.")
                    details.name = "private-manual-value-mismatch-" + marker; details.lifetime = .keepAlways; add(details)
                    captureManualForm("private-manual-value-mismatch-" + marker, app)
                }
                XCTAssertEqual(actual, draft)
            }
            XCTAssertFalse(app.buttons["device.disconnect"].exists)
            XCTAssertFalse(app.descendants(matching: .any)["device.form.message"].exists)
        }

        // Use the keyboard's own dismiss action. No Return/Go is sent: Serial's submit connects.
        hideKeyboard()
        XCTAssertEqual(serial.value as? String, "UITESTPRINTER01")
        reveal(connect)
        XCTAssertTrue(connect.isEnabled, "All three details are in: Connect is offered, and not tapped here")
        captureManualForm("manual-large-fields-bottom", app)

        // Leave with the software keyboard present, using the visible nav action.
        reveal(host)
        host.tap()
        let keyboardShown = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        captureManualForm("manual-large-keyboard-before-close", app)
        XCTAssertTrue(keyboardShown)
        XCTAssertTrue(close.isHittable && app.frame.contains(close.frame))
        XCTAssertFalse(close.frame.intersects(app.keyboards.firstMatch.frame))
        close.tap()
        XCTAssertTrue(host.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 10))
        captureManualForm("manual-large-draft-closed", app)
        XCTAssertTrue(emptyConnect.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["device.connection.open"].exists)
        XCTAssertFalse(app.buttons["device.disconnect"].exists)
        app.buttons["workspace.prepare"].tap()
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["document.actions"].value as? String, projectBefore)
        for id in placementIDs {
            let field = app.textFields[id]
            XCTAssertTrue(field.waitForExistence(timeout: 10), id)
            XCTAssertEqual(field.value as? String, placementBefore[id],
                           id + " must remain unchanged after closing the printer draft")
        }
        for id in historyIDs {
            let action = app.buttons[id]
            XCTAssertTrue(action.exists, id)
            XCTAssertEqual(action.label, historyLabelsBefore[id], id + " history must remain unchanged")
            XCTAssertEqual(action.isEnabled, historyEnabledBefore[id], id + " availability must remain unchanged")
        }
        #endif
    }

    private func captureManualForm(_ marker: String, _ app: XCUIApplication) {
        let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screen.name = marker; screen.lifetime = .keepAlways; add(screen)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = marker + "-tree"; tree.lifetime = .keepAlways; add(tree)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            sleep(2)
            try? (marker + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                       atomically: true, encoding: .utf8)
            sleep(3)
        }
    }
}

