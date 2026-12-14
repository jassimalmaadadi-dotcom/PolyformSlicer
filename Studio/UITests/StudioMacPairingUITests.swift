import XCTest
import UIKit

/// "Pair a computer" (design 14 Nov 2026, I-2 to I-6) in Dark, on synthetic fixtures only: no
/// pairing connection, printer or Mac is ever contacted. Screenshots are attached for review.
@MainActor final class StudioMacPairingUITests: XCTestCase {
    private func launch(discovery: String, outcome: String? = nil, device: String? = nil, foundPrinter: Bool = true,
                        surface: String? = nil, pairAgain: Bool = false, large: Bool = false, scan: String? = nil,
                        savedLocal: Bool = false, secondPrinter: Bool = false, loseSession: Bool = false,
                        moved: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Dark"
        app.launchEnvironment["STUDIO_UI_TEST_COMPUTER_DISCOVERY"] = discovery
        if foundPrinter { app.launchEnvironment["STUDIO_UI_TEST_FOUND_PRINTER"] = moved ? "moved" : "1" }
        if let outcome { app.launchEnvironment["STUDIO_UI_TEST_PAIRING_V3"] = outcome }
        if outcome == "saved" { app.launchEnvironment["STUDIO_UI_TEST_GUIDED_COMPANION"] = "1" }
        if savedLocal { app.launchEnvironment["STUDIO_UI_TEST_SAVED_LOCAL_UPGRADE"] = "1" }
        if secondPrinter { app.launchEnvironment["STUDIO_UI_TEST_SECOND_PRINTER"] = "1" }
        if let scan { app.launchEnvironment["STUDIO_UI_TEST_PAIRING_SCAN"] = scan }
        if loseSession { app.launchEnvironment["STUDIO_UI_TEST_PAIRING_DEPARTURE"] = "1" }
        if let device { app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = device }
        if let surface { app.launchEnvironment["STUDIO_UI_TEST_AWAY_SURFACE"] = surface }
        if pairAgain { app.launchEnvironment["STUDIO_UI_TEST_PAIR_AGAIN"] = "1" }
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .phone ? .portrait : .landscapeLeft
        app.launch(); addTeardownBlock { @MainActor in app.terminate() }
        return app
    }

    private func attach(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
        // QA tour: the host takes an upright simulator screenshot when this marker appears
        // (the attachment of a landscape screen comes back turned on this runtime).
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            sleep(2)
            try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                      atomically: true, encoding: .utf8)
            sleep(3)
        }
    }

    private func element(_ id: String, _ app: XCUIApplication) -> XCUIElement { app.descendants(matching: .any)[id] }

    private func assertScanNotice(_ text: String, _ app: XCUIApplication,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let notice = element("pairing.scan.message", app), expected = "Error: " + text
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", expected), object: notice)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, file: file, line: line)
        XCTAssertEqual(notice.label, expected, file: file, line: line)
    }

    /// Device › Connect, "At home and away", then the printer: tap it, type its code.
    private func openPrinterFirst(_ app: XCUIApplication) {
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        if !phone {
            XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
            app.buttons["workspace.device"].tap()
        }
        let connect = app.buttons[phone ? "phone.setup.start" : "device.empty.connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 15)); connect.tap()
        let away = app.buttons["setup.way.homeAndAway"]
        XCTAssertTrue(away.waitForExistence(timeout: 10))
        away.tap()
    }

    private func typePrinterCode(_ app: XCUIApplication) {
        let code = app.textFields["setup.find.code"]
        XCTAssertTrue(code.waitForExistence(timeout: 10), "The only printer found is picked")
        Self.type("12345678", into: code)
        Self.connectPrinter(app)
    }

    private func enterPrinterCodeForMacDialog(_ app: XCUIApplication) throws {
        let code = app.textFields["setup.find.code"]
        let digits = "12345678"
        XCTAssertTrue(code.waitForExistence(timeout: 10), "The only printer found is picked")
        code.tap()
        if let keyboard = app.studioVisibleKeyboard {
            let one = keyboard.keys["1"].firstMatch
            if !one.exists || !one.isHittable {
                let numbers = ["numbers", "more numbers", ".?123", "?123", "123"].lazy
                    .map { keyboard.keys[$0].firstMatch }
                    .first { $0.exists && $0.isHittable }
                try XCTUnwrap(numbers, "The onscreen keyboard can switch to numbers").tap()
            }
            for digit in digits {
                let key = keyboard.keys[String(digit)].firstMatch
                XCTAssertTrue(key.exists && key.isHittable, "The onscreen digit must be available")
                key.tap()
            }
        } else {
            for digit in digits { code.typeKey(String(digit), modifierFlags: []) }
        }
        let typed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", digits), object: code)
        XCTAssertEqual(XCTWaiter.wait(for: [typed], timeout: 3), .completed, "The field contains all eight characters")

        let connect = app.buttons["setup.find.connect"]
        if let keyboard = app.studioVisibleKeyboard, !connect.isHittable || connect.frame.intersects(keyboard.frame) {
            XCTAssertTrue(app.studioHideVisibleKeyboard(timeout: 5), "Dismiss the keyboard to expose Connect")
        }
        if !connect.isHittable {
            let page = app.scrollViews.containing(.textField, identifier: "setup.find.code").firstMatch
            for _ in 0..<6 where !connect.isHittable { page.swipeUp(velocity: .slow) }
        }
        XCTAssertTrue(connect.exists && connect.isHittable, "Connect is visible on the printer setup page")
        Self.connectPrinter(app)
    }

    /// Types and checks that every key arrived: a loaded simulator with a hardware keyboard can
    /// drop keys, and the field must hold exactly the text before anything is sent.
    static func type(_ text: String, into field: XCUIElement) {
        for _ in 0..<3 {
            field.tap()
            #if targetEnvironment(simulator)
            // A new simulator may present the system keyboard tutorial over
            // the field. Only dismiss that identified keyboard overlay.
            let keyboard = XCUIApplication().keyboards.firstMatch
            if keyboard.buttons["Continue"].exists,
               keyboard.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'sliding your finger'")).firstMatch.exists {
                keyboard.buttons["Continue"].tap()
            }
            #endif
            if let value = field.value as? String, value != text, !value.isEmpty, value != field.placeholderValue {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
            }
            if (field.value as? String) != text { field.typeText(text) }
            let typed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", text), object: field)
            if XCTWaiter.wait(for: [typed], timeout: 3) == .completed { return }
        }
        XCTFail("The text did not arrive in " + field.identifier)
    }

    /// Connect, without typing a Return: the button when it is in view, else the keyboard's Go key.
    static func connectPrinter(_ app: XCUIApplication) {
        let connect = app.buttons["setup.find.connect"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: connect)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 10), .completed, "Eight characters enable Connect")
        let keyboard = app.keyboards.firstMatch
        if connect.isHittable && !(keyboard.exists && connect.frame.intersects(keyboard.frame)) { connect.tap(); return }
        let go = keyboard.buttons.matching(NSPredicate(format: "label ==[c] 'go'")).firstMatch
        if go.exists { go.tap() } else { connect.tap() }
    }

    private func showManualMacCode(_ app: XCUIApplication) {
        let manual = app.buttons["pairing.scan.manual"]
        if manual.exists {
            let page = app.scrollViews["connection.scroll"].firstMatch
            for _ in 0..<6 where !manual.isHittable { page.swipeUp(velocity: .slow) }
            XCTAssertTrue(manual.isHittable); manual.tap()
        }
    }

    private func openScanner(_ app: XCUIApplication) {
        let scan = app.buttons["pairing.scan.open"]
        XCTAssertTrue(scan.waitForExistence(timeout: 10))
        let page = app.scrollViews["connection.scroll"].firstMatch
        for _ in 0..<6 where !scan.isHittable { page.swipeUp(velocity: .slow) }
        XCTAssertTrue(scan.isHittable); scan.tap()
        XCTAssertTrue(element("pairing.scan.preview", app).waitForExistence(timeout: 10))
    }

    private func typeMacCode(_ app: XCUIApplication) {
        showManualMacCode(app)
        let page = app.scrollViews["connection.scroll"].firstMatch
        for digit in ["3", "8", "1", "0", "4", "2"] {
            let key = app.buttons["pairing.key." + digit]
            for _ in 0..<6 where !(key.exists && key.isHittable) { page.swipeUp(velocity: .slow) }
            key.tap()
        }
    }

    /// I-1, I-2 (with the second-iPad shortcut), I-3 with the Mac found, then step 3 running.
    func testAtHomeAndAwaySetsUpThePrinterThenPairsTheMac() {
        let app = launch(discovery: "found-v3", outcome: "setting-up")
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap()
        let connect = app.buttons["device.empty.connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 15)); connect.tap()
        let away = app.buttons["setup.way.homeAndAway"]
        XCTAssertTrue(away.waitForExistence(timeout: 10))
        XCTAssertTrue(away.label.contains("Away from home"))
        attach("ipad-01-ways", app)
        away.tap()
        // I-2: the printer first; a Mac that is set up offers the shortcut on one line.
        XCTAssertTrue(app.textFields["setup.find.code"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["setup.pairInstead"].exists)
        XCTAssertFalse(app.buttons["pairing.key.1"].exists, "No Mac code before the printer")
        attach("ipad-02-printer-first", app)
        typePrinterCode(app)
        // I-3: the one Mac on the network is picked; its six digits on the page's own keypad.
        XCTAssertTrue(app.staticTexts["Pair a computer"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10), "A v3 Mac starts with six-digit entry")
        XCTAssertFalse(element("pairing.scan.preview", app).exists)
        XCTAssertTrue(app.staticTexts["Workshop Mac"].exists)
        XCTAssertTrue(app.staticTexts["Your computer sets itself up"].exists)
        XCTAssertEqual(element("pairing.code", app).value as? String, "0 of 6 digits entered")
        attach("ipad-03-pair-your-mac", app)
        typeMacCode(app)
        // Step 3: the Mac sets itself up; nothing else to do.
        XCTAssertTrue(element("pairing.settingUp", app).waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.key.1"].exists, "The code was accepted; no keypad while the Mac works")
        XCTAssertFalse(element("pairing.message", app).exists)
        attach("ipad-04-setting-up", app)
    }

    func testFreshIPadHandsItsDiscoveredPrinterToANewCompanionAndSaves() {
        let app = launch(discovery: "found-v3", outcome: "saved", device: "first-local-setup")
        openPrinterFirst(app)
        let keypad = app.buttons["pairing.key.1"]
        let saved = element("phone.received.setup.saved", app)
        XCTAssertTrue(app.textFields["setup.find.code"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["setup.pairInstead"].exists)
        XCTAssertFalse(keypad.exists)
        XCTAssertFalse(saved.exists)

        typePrinterCode(app)
        let notice = element("pairing.message", app)
        XCTAssertTrue(keypad.waitForExistence(timeout: 10),
                      notice.exists ? notice.label : "The verified printer did not reach Companion pairing")
        XCTAssertEqual(element("pairing.code", app).value as? String, "0 of 6 digits entered")
        XCTAssertFalse(saved.exists)
        typeMacCode(app)

        XCTAssertTrue(saved.waitForExistence(timeout: 15),
                      notice.exists ? notice.label : "The Companion setup was not saved")
        XCTAssertEqual(saved.label, "Setup saved in memory after a simulated printer connection.")
        XCTAssertTrue(element("connection.computerPaired", app).exists)
        XCTAssertEqual(element("connection.route", app).label, "Direct to printer")
        XCTAssertFalse(keypad.exists)
        attach("ipad-fresh-companion-saved", app)
    }

    /// The second-iPad shortcut: no printer here; the Mac that is set up hands over its own.
    func testShortcutPairsAMacThatIsSetUpWithoutAPrinter() {
        let app = launch(discovery: "found-v3-ready", outcome: "saved", foundPrinter: false, pairAgain: true)
        openPrinterFirst(app)
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Enter the 6-digit Companion code"].exists)
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
        XCTAssertTrue(app.staticTexts["Use the six-digit code in Polyform Slicer Companion. To get a code, choose Pair iPad or Pair another device."].exists)
        attach("ipad-05-configured-companion", app)
        typeMacCode(app)
        XCTAssertTrue(element("phone.received.setup.saved", app).waitForExistence(timeout: 15))
        XCTAssertTrue(element("connection.computerPaired", app).exists)
        XCTAssertEqual(element("connection.headline", app).label, "Not connected")
        let reason = element("connection.reason", app)
        XCTAssertFalse(reason.exists && reason.label.contains("again"))
        XCTAssertFalse(app.buttons["connection.pairMac"].exists)
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
        app.buttons["connection.check"].tap()
        XCTAssertEqual(element("connection.check.companion", app).value as? String, "Paired, no current report")
        XCTAssertEqual(element("connection.check.away", app).value as? String, "Not verified on this connection")
        attach("ipad-06-companion-saved", app)
    }

    func testCleanFirstLaunchHasNoUserProjectsOrPrinter() throws {
        #if targetEnvironment(simulator)
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_DISPOSABLE_CLEAN_LAUNCH"] == "1",
                          "This check requires a freshly created simulator.")
        let app = XCUIApplication()
        app.activate()
        XCTAssertTrue(element("home.empty", app).waitForExistence(timeout: 90))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'home.project.'")).count, 0)
        attach("clean-install-empty-projects", app)
        app.buttons["home.settings"].tap()
        let connection = app.buttons["app.settings.connection"]
        XCTAssertTrue(connection.waitForExistence(timeout: 10))
        XCTAssertTrue(connection.label.contains("Add printer"), connection.label)
        XCTAssertFalse(app.buttons["app.settings.printer"].exists)
        attach("clean-install-no-printer", app)
        connection.tap()
        XCTAssertTrue(app.buttons["setup.way.home"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["setup.way.homeAndAway"].exists)
        XCTAssertFalse(element("connection.headline", app).exists)
        XCTAssertFalse(app.buttons["connection.reset"].exists)
        attach("clean-install-connection-choices", app)
        #else
        throw XCTSkip("Disposable simulator only.")
        #endif
    }

    func testSavedLocalPrinterCanAddCompanionWithoutReset() {
        let app = launch(discovery: "found-v3", outcome: "saved", savedLocal: true)
        XCTAssertTrue(app.buttons["app.settings.open"].waitForExistence(timeout: 120))
        app.buttons["app.settings.open"].tap()
        app.buttons["app.settings.connection"].tap()
        XCTAssertTrue(app.buttons["printers.connection"].waitForExistence(timeout: 10))
        app.buttons["printers.connection"].tap()
        let upgrade = app.buttons["setup.pairMac"]
        XCTAssertTrue(upgrade.waitForExistence(timeout: 10) && upgrade.isHittable)
        XCTAssertEqual(element("connection.route", app).label, "Direct to printer")
        upgrade.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
        let back = app.buttons["pairing.back"], scroll = app.scrollViews["connection.scroll"]
        for _ in 0..<5 where !back.isHittable { scroll.swipeUp() }
        back.tap()
        XCTAssertTrue(upgrade.waitForExistence(timeout: 10))
        for _ in 0..<5 where !upgrade.isHittable { scroll.swipeDown() }
        XCTAssertEqual(element("connection.route", app).label, "Direct to printer")
        upgrade.tap()
        typeMacCode(app)
        XCTAssertTrue(element("phone.received.setup.saved", app).waitForExistence(timeout: 15))
        XCTAssertFalse(upgrade.exists)
        XCTAssertTrue(element("connection.computerPaired", app).exists)
        XCTAssertEqual(element("connection.route", app).label, "Direct to printer")
    }

    func testOfflineSavedPrinterCanUseConfiguredCompanionsCode() {
        let app = launch(discovery: "found-v3-ready", device: "saved-no-report", foundPrinter: false)
        XCTAssertTrue(app.buttons["app.settings.open"].waitForExistence(timeout: 120))
        app.buttons["app.settings.open"].tap()
        app.buttons["app.settings.connection"].tap()
        XCTAssertTrue(app.buttons["printers.connection"].waitForExistence(timeout: 10))
        app.buttons["printers.connection"].tap()
        let upgrade = app.buttons["setup.pairMac"]
        XCTAssertTrue(upgrade.waitForExistence(timeout: 10)); upgrade.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
    }

    func testAdditionalPrinterAlsoOffersSharedCompanionSetup() {
        let app = launch(discovery: "found-v3", outcome: "saved", savedLocal: true, secondPrinter: true)
        let workspaceReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                      object: app.buttons["slice.plate"])
        XCTAssertEqual(XCTWaiter.wait(for: [workspaceReady], timeout: 120), .completed)
        XCTAssertTrue(app.buttons["workspace.printers"].waitForExistence(timeout: 10))
        app.buttons["app.settings.open"].tap()
        XCTAssertTrue(app.buttons["app.settings.connection"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["app.settings.connection"].tap()
        XCTAssertTrue(app.buttons["printers.choose"].waitForExistence(timeout: 10))
        app.buttons["printers.choose"].tap()
        let secondary = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Second test printer")).firstMatch
        XCTAssertTrue(secondary.waitForExistence(timeout: 10), app.debugDescription); secondary.tap()
        XCTAssertTrue(app.staticTexts["Second test printer"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["printers.connection"].waitForExistence(timeout: 10))
        app.buttons["printers.connection"].tap()
        let upgrade = app.buttons["setup.pairMac"]
        XCTAssertTrue(upgrade.waitForExistence(timeout: 10)); upgrade.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        typeMacCode(app)
        XCTAssertTrue(element("phone.received.setup.saved", app).waitForExistence(timeout: 15))
    }

    func testLocalSetupSavesPrinterCodeAndReopensWithoutAskingAgain() {
        let app = launch(discovery: "none", device: "first-local-setup")
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        app.buttons["app.settings.open"].tap()
        app.buttons["app.settings.connection"].tap()
        let nearby = app.buttons["setup.find.printer.0003"]
        XCTAssertTrue(nearby.waitForExistence(timeout: 10) && nearby.isHittable)
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
        XCTAssertTrue(element("setup.usb", app).exists)
        attach("ipad-discovered-printer", app)
        nearby.tap()
        XCTAssertTrue(app.textFields["setup.find.code"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.key.1"].exists)
        attach("ipad-local-printer-code", app)
        typePrinterCode(app)
        let headline = element("connection.headline", app)
        let connected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == 'Connected'"), object: headline)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 15), .completed)
        XCTAssertEqual(element("connection.route", app).label, "Direct to printer")
        XCTAssertTrue(element("connection.savedCode", app).exists)
        XCTAssertTrue(app.buttons["setup.pairMac"].exists)
        XCTAssertFalse(app.buttons["connection.reset"].exists)
        let check = app.buttons["connection.check"]
        check.tap()
        XCTAssertEqual(element("connection.check.direct", app).value as? String, "Live printer report")
        XCTAssertEqual(element("connection.check.away", app).value as? String, "Not set up")
        XCTAssertTrue(app.buttons["device.disconnect"].exists)
        attach("ipad-local-connected", app)
        check.tap()
        app.buttons["setup.close"].tap()
        app.buttons["app.settings.open"].tap()
        app.buttons["app.settings.connection"].tap()
        XCTAssertTrue(app.buttons["printers.connection"].waitForExistence(timeout: 10))
        app.buttons["printers.connection"].tap()
        XCTAssertTrue(headline.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
        app.buttons["connection.editPrinter"].tap()
        XCTAssertTrue(element("device.saved-code", app).waitForExistence(timeout: 10))
        XCTAssertFalse(app.secureTextFields["device.access-code"].exists)
        XCTAssertTrue(app.buttons["connection.reset"].exists, "Reset belongs in printer details, away from Disconnect")
    }

    func testAddressRecoveryFindsTheSavedSerialAndKeepsTheLiveConnectionUntilSubmit() {
        let app = launch(discovery: "none", savedLocal: true, moved: true)
        XCTAssertTrue(app.buttons["app.settings.open"].waitForExistence(timeout: 120))
        app.buttons["app.settings.open"].tap()
        app.buttons["app.settings.connection"].tap()
        XCTAssertTrue(app.buttons["printers.connection"].waitForExistence(timeout: 10))
        app.buttons["printers.connection"].tap()
        app.buttons["connection.editPrinter"].tap()
        let address = app.textFields["device.host"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        XCTAssertEqual(address.value as? String, "192.168.1.11")
        app.buttons["connection.findAddress"].tap()
        let offer = app.buttons["connection.useAddress"]
        XCTAssertTrue(offer.waitForExistence(timeout: 10))
        XCTAssertTrue(offer.label.contains("192.168.1.44"))
        XCTAssertEqual(address.value as? String, "192.168.1.11")
        offer.tap()
        XCTAssertEqual(address.value as? String, "192.168.1.44")
        XCTAssertEqual(app.textFields["device.serial"].value as? String, "31BTEST000001")
        XCTAssertTrue(element("device.saved-code", app).exists)
        XCTAssertFalse(app.secureTextFields["device.access-code"].exists)
        attach("ipad-address-recovery-draft", app)
        app.buttons["connection.page.done"].tap()
        app.buttons["printers.done"].tap()
        app.buttons["app.settings.open"].tap()
        app.buttons["app.settings.connection"].tap()
        XCTAssertTrue(app.buttons["printers.connection"].waitForExistence(timeout: 10))
        app.buttons["printers.connection"].tap()
        XCTAssertEqual(element("connection.route", app).label, "Direct to printer")
        app.buttons["connection.editPrinter"].tap()
        XCTAssertEqual(address.value as? String, "192.168.1.11", "Closing a suggested address must not retarget the printer")
    }

    func testCheckConnectionUpdatesWhenTheOwnerDisconnectsWithoutReset() {
        let app = launch(discovery: "none", savedLocal: true)
        XCTAssertTrue(app.buttons["app.settings.open"].waitForExistence(timeout: 120))
        app.buttons["app.settings.open"].tap()
        app.buttons["app.settings.connection"].tap()
        XCTAssertTrue(app.buttons["printers.connection"].waitForExistence(timeout: 10))
        app.buttons["printers.connection"].tap()
        let check = app.buttons["connection.check"]
        XCTAssertTrue(check.waitForExistence(timeout: 10))
        XCTAssertTrue(element("connection.savedCode", app).exists)
        check.tap()
        let direct = element("connection.check.direct", app)
        XCTAssertTrue(direct.waitForExistence(timeout: 10))
        XCTAssertEqual(direct.value as? String, "Live printer report")
        let disconnect = app.buttons["device.disconnect"]
        for _ in 0..<5 where !disconnect.isHittable { app.scrollViews["connection.scroll"].swipeUp() }
        XCTAssertTrue(disconnect.isHittable)
        disconnect.tap()
        let offline = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'No current report'"), object: direct)
        XCTAssertEqual(XCTWaiter.wait(for: [offline], timeout: 8), .completed)
        XCTAssertEqual(element("connection.headline", app).label, "Not connected")
        XCTAssertTrue(element("connection.savedCode", app).exists)
        XCTAssertEqual(app.buttons["remote.check"].label, "Reconnect")
        XCTAssertFalse(app.buttons["connection.reset"].exists)
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
        attach("ipad-saved-disconnected", app)
    }

    private func openProvedMacDialog(outcome: String, title: String, confirm: String, screenshot: String) throws
        -> (app: XCUIApplication, alert: XCUIElement) {
        let app = launch(discovery: "found-v3", outcome: outcome)
        openPrinterFirst(app)
        try enterPrinterCodeForMacDialog(app)
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        typeMacCode(app)
        let alert = app.alerts[title]
        XCTAssertTrue(alert.waitForExistence(timeout: 10), title)
        XCTAssertTrue(alert.buttons[confirm].exists && alert.buttons["Cancel"].firstMatch.exists)
        attach(screenshot, app)
        return (app, alert)
    }

    func testCancelSwitchPrinterAfterTheMacProvesItsCode() throws {
        let (app, alert) = try openProvedMacDialog(outcome: "switch", title: "Use this printer on your computer?",
                                             confirm: "Use this printer", screenshot: "ipad-06-use-this-printer")
        alert.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 10))
        XCTAssertFalse(element("pairing.message", app).exists, "Cancel needs no line")
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10), "The code can be typed again")
    }

    func testConfirmReplacementMacAfterTheMacProvesItsCode() throws {
        let (app, alert) = try openProvedMacDialog(outcome: "new-mac", title: "Use this computer instead?",
                                             confirm: "Use this computer", screenshot: "ipad-07-use-this-mac")
        alert.buttons["Use this computer"].firstMatch.tap()
        XCTAssertTrue(element("pairing.settingUp", app).waitForExistence(timeout: 10))
    }

    /// Each failure is one line in the thin bar; nothing on the page moves.
    func testFailuresShowOneLineInTheThinBar() {
        let app = launch(discovery: "found-v3", outcome: "failed:printer_refused")
        openPrinterFirst(app)
        typePrinterCode(app)
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        let card = element("pairing.code", app)
        let before = card.frame
        typeMacCode(app)
        let line = element("pairing.message", app)
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        XCTAssertTrue(line.label.contains("Your printer didn’t accept that code. Check the code on the printer, then try again."), line.label)
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10), "A new code can be typed at once")
        XCTAssertEqual(card.frame.minY, before.minY, accuracy: 1, "The bar adds nothing to the page")
        attach("ipad-08-failure-line", app)
    }

    /// Step 2 waits until this iPad has proved its printer's code.
    func testCodeStepWaitsForAConnectedPrinter() {
        let app = launch(discovery: "found-v3", device: "saved-no-report", foundPrinter: false)
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let settings = phone ? app.tabBars.buttons["Tools"] : app.buttons["app.settings.open"]
        XCTAssertTrue(settings.waitForExistence(timeout: 120))
        settings.tap()
        let connection = app.buttons["app.settings.connection"]
        XCTAssertTrue(connection.waitForExistence(timeout: 10)); connection.tap()
        if !phone {
            XCTAssertTrue(app.buttons["printers.connection"].waitForExistence(timeout: 10))
            app.buttons["printers.connection"].tap()
        }
        XCTAssertFalse(app.segmentedControls["connection.tab"].exists)
        let pair = app.buttons["setup.pairMac"]
        XCTAssertTrue(pair.waitForExistence(timeout: 10)); pair.tap()
        XCTAssertTrue(element("pairing.printerFirst", app).waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Connect to your printer first."].exists)
        XCTAssertFalse(app.buttons["pairing.key.1"].exists, "No digits before the printer is connected")
        XCTAssertFalse(app.buttons["pairing.typeCode"].exists)
        XCTAssertFalse(app.textFields["pairing.codeField"].exists)
        XCTAssertFalse(app.buttons["pairing.scan.open"].exists, "No scan can bypass the printer proof")
        let setup = app.buttons["pairing.setupPrinter"]
        XCTAssertTrue(setup.exists)
        attach(phone ? "iphone-connect-printer-first" : "ipad-09-connect-printer-first", app)
        setup.tap()
        XCTAssertTrue(app.buttons["setup.pairMac"].waitForExistence(timeout: 10))
        XCTAssertFalse(element("pairing.printerFirst", app).exists)
    }

    /// Two adverts with the same name and hint: nothing is picked for the person.
    func testLookalikeMacsAreNeverPickedByThemselves() {
        let app = launch(discovery: "found-lookalike")
        openPrinterFirst(app)
        typePrinterCode(app)
        XCTAssertTrue(app.staticTexts["Choose your computer"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.key.1"].exists)
        XCTAssertTrue(app.buttons["pairing.computer." + String(repeating: "a", count: 32)].exists)
        XCTAssertTrue(app.buttons["pairing.computer." + String(repeating: "b", count: 32)].exists)
        attach("ipad-10-choose-your-mac", app)
    }

    /// I-6: the Mac needs this iPad to pair again (relay 410 or a refused token). Yellow, one line.
    func testPairThisIPadAgain() {
        let app = launch(discovery: "found-v3", foundPrinter: false, surface: "remote-saved", pairAgain: true)
        XCTAssertTrue(app.navigationBars.firstMatch.waitForExistence(timeout: 120))
        XCTAssertTrue(element("connection.headline", app).waitForExistence(timeout: 15))
        XCTAssertEqual(element("connection.reason", app).label, "Pair this iPad with your computer again.")
        XCTAssertTrue(app.buttons["connection.pairMac"].exists)
        XCTAssertFalse(app.buttons["remote.check"].exists)
        attach("ipad-11-pair-again", app)
    }

    /// The largest text size keeps every step usable.
    func testPairYourMacAtTheLargestTextSize() {
        let app = launch(discovery: "found-v3", large: true)
        openPrinterFirst(app)
        typePrinterCode(app)
        let key = app.buttons["pairing.key.1"]
        XCTAssertTrue(key.waitForExistence(timeout: 10))
        let page = app.scrollViews["connection.scroll"].firstMatch
        for _ in 0..<8 where !key.isHittable { page.swipeUp(velocity: .slow) }
        XCTAssertTrue(key.isHittable)
        attach("ipad-12-largest-text", app)
    }
    func testScanFollowsPrinterProofAndUsesTheExistingPairingFlow() {
        let app = launch(discovery: "found-v3", outcome: "setting-up", scan: "ready")
        openPrinterFirst(app)
        XCTAssertFalse(app.buttons["pairing.scan.open"].exists)
        typePrinterCode(app)
        openScanner(app)
        app.buttons["pairing.scan.fixture.accept"].tap()
        XCTAssertTrue(element("pairing.settingUp", app).waitForExistence(timeout: 10))
        XCTAssertFalse(element("pairing.scan.preview", app).exists)
        XCTAssertFalse(app.buttons["pairing.key.1"].exists)
    }

    func testInvalidExpiredAndCancelledScanDoNotPairAndKeepManualFallback() {
        let app = launch(discovery: "found-v3", outcome: "setting-up", scan: "ready")
        openPrinterFirst(app); typePrinterCode(app); openScanner(app)
        app.buttons["pairing.scan.fixture.invalid"].tap()
        assertScanNotice("That isn’t a Polyform Slicer pairing code.", app)
        app.buttons["pairing.scan.fixture.stale"].tap()
        assertScanNotice("Your computer has a new code. Scan again.", app)
        let manual = app.scrollViews["pairing.scan.scroll"].buttons["pairing.scan.manual"]
        XCTAssertTrue(manual.isHittable)
        app.buttons["pairing.scan.cancel"].tap()
        XCTAssertTrue(app.buttons["pairing.scan.open"].waitForExistence(timeout: 10))
        XCTAssertFalse(element("pairing.settingUp", app).exists)
        openScanner(app); manual.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertFalse(element("pairing.settingUp", app).exists)
    }

    func testDeniedCameraKeepsManualEntryWithoutOpeningSettingsOrPairing() {
        let app = launch(discovery: "found-v3", outcome: "setting-up", scan: "denied")
        openPrinterFirst(app); typePrinterCode(app); openScanner(app)
        assertScanNotice("Camera access is off.", app)
        XCTAssertTrue(app.buttons["pairing.scan.settings"].exists)
        app.scrollViews["pairing.scan.scroll"].buttons["pairing.scan.manual"].tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertFalse(element("pairing.settingUp", app).exists)
    }

    func testScannerAtLargestTextKeepsManualEntryClearOfTheNotice() {
        let app = launch(discovery: "found-v3", outcome: "setting-up", large: true, scan: "denied")
        openPrinterFirst(app); typePrinterCode(app); openScanner(app)
        assertScanNotice("Camera access is off.", app)
        let cancel = app.buttons["pairing.scan.cancel"]
        XCTAssertTrue(cancel.isHittable)
        let scroll = app.scrollViews["pairing.scan.scroll"], notice = element("pairing.scan.message", app)
        let manual = scroll.buttons["pairing.scan.manual"]
        XCTAssertTrue(notice.exists)
        for _ in 0..<6 where !(manual.isHittable && app.frame.contains(manual.frame) && !manual.frame.intersects(notice.frame)) {
            scroll.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(manual.isHittable)
        XCTAssertTrue(app.frame.contains(manual.frame))
        XCTAssertFalse(manual.frame.intersects(notice.frame))
        attach("ipad-scan-largest-text-denied", app)
        manual.tap()
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
    }

    func testV2MacKeepsItsManualCodeWithoutAScanAction() {
        let app = launch(discovery: "found")
        openPrinterFirst(app); typePrinterCode(app)
        XCTAssertTrue(app.buttons["pairing.key.1"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.scan.open"].exists)
    }

    func testNativeCodeEntryRecoversAfterLostSessionAndWrongCode() {
        let app = launch(discovery: "found-v3-ready", outcome: "saved", foundPrinter: false, loseSession: true)
        openPrinterFirst(app)
        let page = app.scrollViews["connection.scroll"]
        func tap(_ control: XCUIElement) {
            XCTAssertTrue(control.waitForExistence(timeout: 12))
            for _ in 0..<6 where !control.isHittable {
                if control.frame.midY < page.frame.midY { page.swipeDown() } else { page.swipeUp() }
            }
            XCTAssertTrue(control.isHittable)
            control.tap()
        }
        func enter(_ digits: String) {
            tap(app.buttons["pairing.typeCode"])
            let field = app.textFields["pairing.codeField"]
            tap(field)
            if digits == "012" { attach("companion-native-code-field", app) }
            field.typeText(digits)
        }
        let saved = element("phone.received.setup.saved", app)
        XCTAssertFalse(app.textFields["setup.find.code"].exists)
        enter("012")
        tap(app.buttons["pairing.searchAgain"])
        XCTAssertEqual(element("pairing.code", app).value as? String, "0 of 6 digits entered")
        XCTAssertFalse(saved.exists)
        enter("000000")
        let message = element("pairing.message", app)
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        XCTAssertTrue(message.label.contains("That code didn’t work."), message.label)
        XCTAssertFalse(saved.exists)
        XCTAssertEqual(element("pairing.code", app).value as? String, "0 of 6 digits entered")
        enter("381042")
        XCTAssertTrue(saved.waitForExistence(timeout: 15))
        XCTAssertTrue(element("connection.computerPaired", app).exists)
        attach("companion-keyboard-recovery-saved", app)
    }

}
