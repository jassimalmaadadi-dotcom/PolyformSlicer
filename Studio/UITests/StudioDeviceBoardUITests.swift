import XCTest

/// The Device screen as a board of live tiles (owner's pick, 13 Nov 2026): no tabs; camera and
/// print on top, temperature, air and move in the middle, filament and hotends below. Offline
/// fixtures only; nothing here reaches a printer. Buttons only.
@MainActor final class StudioDeviceBoardUITests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(fixture: String, extra: [String: String] = [:]) {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString,
                                 "STUDIO_UI_TEST_KEYBOARD": "disconnected",
                                 "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
                                 "STUDIO_UI_TEST_DEVICE_FIXTURE": fixture,
                                 "STUDIO_DEVICE_STAGE": "2"].merging(extra) { _, new in new }
        app.launch()
        addTeardownBlock { @MainActor [app] in app?.terminate() }
        let device = app.buttons["workspace.device"]
        XCTAssertTrue(device.waitForExistence(timeout: 120)); device.tap()
        XCTAssertTrue(item("device.board").waitForExistence(timeout: 30), "The board is showing")
    }

    private func item(_ identifier: String) -> XCUIElement { app.descendants(matching: .any)[identifier].firstMatch }

    private func wait(_ element: XCUIElement, _ format: String, timeout: TimeInterval = 15,
                      file: StaticString = #filePath, line: UInt = #line) {
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)], timeout: timeout)
        XCTAssertEqual(result, .completed, format, file: file, line: line)
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    private static let tiles = ["device.camera.hero", "device.job.card", "device.board.temperature", "device.board.air",
                                "device.board.move", "device.filaments", "device.board.hotends"]
    private func frames(_ identifiers: [String] = StudioDeviceBoardUITests.tiles) -> [String: CGRect] {
        Dictionary(uniqueKeysWithValues: identifiers.map { ($0, item($0).frame) })
    }
    private func assertUnmoved(_ before: [String: CGRect], _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        for (identifier, frame) in before.sorted(by: { $0.key < $1.key }) {
            let now = item(identifier).frame
            XCTAssertEqual(now.minX, frame.minX, accuracy: 0.5, identifier + ": " + message, file: file, line: line)
            XCTAssertEqual(now.minY, frame.minY, accuracy: 0.5, identifier + ": " + message, file: file, line: line)
            XCTAssertEqual(now.width, frame.width, accuracy: 0.5, identifier + ": " + message, file: file, line: line)
            XCTAssertEqual(now.height, frame.height, accuracy: 0.5, identifier + ": " + message, file: file, line: line)
        }
    }

    /// A saved printer that has not reported yet gets the same board with its tiles empty, so
    /// nothing changes place when the first report arrives.
    func testTheBoardKeepsItsTilesBeforeTheFirstReport() throws {
        launch(fixture: "saved-no-report")
        let window = app.frame
        let empty = ["device.camera.hero", "device.job.card", "device.board.temperature", "device.board.air",
                     "device.board.move", "device.board.filament", "device.board.hotends"]
        for identifier in empty {
            let tile = item(identifier)
            XCTAssertTrue(tile.waitForExistence(timeout: 20), identifier)
            XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(tile.frame), identifier + " is inside the window")
            XCTAssertGreaterThan(tile.frame.height, 120, identifier)
        }
        XCTAssertTrue(item("device.firstReport.waiting").exists, "The print tile waits for the first report")
        XCTAssertFalse(app.buttons["device.stage.tab.print"].exists, "No second layout before the first report")
        XCTAssertTrue(app.staticTexts["device.connection.status"].exists, "The chip says whether the printer is reachable")
        shot("board-before-first-report")
        // The tiles that are named as whole tiles in both states stand exactly where a report puts them.
        let shared = ["device.camera.hero", "device.job.card", "device.board.temperature", "device.board.air", "device.board.move"]
        let before = frames(shared)
        app.terminate()
        launch(fixture: "filament")
        for identifier in shared { XCTAssertTrue(item(identifier).waitForExistence(timeout: 20), identifier) }
        assertUnmoved(before, "the first report moves no tile")
    }

    func testEveryTileIsOnTheBoardAndThereAreNoTabs() throws {
        launch(fixture: "filament")
        let window = app.frame
        for identifier in Self.tiles {
            let tile = item(identifier)
            XCTAssertTrue(tile.waitForExistence(timeout: 20), identifier)
            XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(tile.frame), identifier + " is inside the window")
            XCTAssertGreaterThan(tile.frame.height, 120, identifier)
        }
        XCTAssertFalse(app.buttons["device.stage.tab.print"].exists, "No tabs")
        XCTAssertFalse(app.buttons["device.tab.status"].exists, "No page tabs on the board")
        // Camera and print share the top row; filament and hotends the bottom one.
        XCTAssertEqual(item("device.camera.hero").frame.minY, item("device.job.card").frame.minY, accuracy: 1)
        // These two are named on what the tiles hold, inside margins of their own: the same row, not the same edge.
        XCTAssertEqual(item("device.filaments").frame.maxY, item("device.board.hotends").frame.maxY, accuracy: 16)
        XCTAssertGreaterThan(item("device.filaments").frame.minY, item("device.board.air").frame.maxY, "Filament is the row below Air")
        XCTAssertGreaterThan(item("device.board.hotends").frame.minY, item("device.board.move").frame.maxY)
        // The same margin on both sides: no tile is wider than its place (the Move tile once was, by 12 pt).
        let leftMargin = item("device.board.temperature").frame.minX - window.minX
        for identifier in ["device.board.move", "device.job.card"] {
            XCTAssertEqual(window.maxX - item(identifier).frame.maxX, leftMargin, accuracy: 1, identifier + " ends at the right margin")
        }
        XCTAssertLessThan(item("device.board.temperature").frame.maxX, item("device.board.air").frame.minX)
        XCTAssertLessThan(item("device.board.air").frame.maxX, item("device.board.move").frame.minX)
        XCTAssertTrue(app.buttons["device.details.open"].isHittable, "The printer's name opens its details")
        XCTAssertEqual(app.staticTexts["device.connection.status"].label, "Connected")
        for identifier in ["device.board.files", "device.calibration.open", "device.printOptions.open"] {
            XCTAssertTrue(app.buttons[identifier].isHittable, identifier)
        }
        shot("board-idle")
    }

    func testIdleSaysReadyAndFilesOpensAPageBehindTheBoard() throws {
        launch(fixture: "filament")
        XCTAssertEqual(item("device.job.state").label, "Ready")
        XCTAssertEqual(item("device.job.idle").label, "Nothing is printing")
        XCTAssertFalse(app.buttons["device.job.pause"].exists)
        app.buttons["device.board.files"].tap()
        XCTAssertTrue(item("device.board.page").waitForExistence(timeout: 10))
        XCTAssertFalse(item("device.job.card").exists, "The page takes the board's place")
        XCTAssertTrue(app.buttons["device.tab.hotends"].exists, "The other pages are one tap away")
        XCTAssertFalse(app.buttons["device.tab.status"].exists, "Board is the way back")
        app.buttons["device.board.back"].tap()
        XCTAssertTrue(item("device.job.card").waitForExistence(timeout: 10))
        XCTAssertFalse(item("device.board.page").exists)
    }

    func testGettingReadyNamesTheStepAndListsThePrintersOwnSteps() throws {
        launch(fixture: "preparing")
        let headline = item("device.job.state")
        wait(headline, "exists == true AND label == 'Auto bed leveling'", timeout: 20)
        XCTAssertEqual(headline.value as? String, "Preparing")
        XCTAssertEqual(item("device.job.activity").label, "Step 2 of 6 before the print")
        let steps = item("device.job.steps")
        XCTAssertTrue(steps.exists)
        let expected = [("Homing toolhead", "Done"), ("Auto bed leveling", "In progress"), ("Heating nozzle", "Not started"),
                        ("Calibrating dynamic flow", "Not started"), ("Nozzle offset calibration", "Not started"), ("Printing", "Not started")]
        for (name, state) in expected {
            let row = steps.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value == %@", name, state)).firstMatch
            XCTAssertTrue(row.exists, name + " · " + state)
        }
        XCTAssertEqual(item("device.job.title").label, "3DBenchy")
        XCTAssertEqual(item("device.job.layer").label, "240 layers")
        XCTAssertEqual(item("device.job.remaining").value as? String, "39m remaining")
        XCTAssertTrue(item("controls.motion.locked").exists, "Move waits for the print")
        shot("board-getting-ready")
    }

    func testPrintingShowsTheTimeLeftProgressAndTheJobButtons() throws {
        launch(fixture: "phase3-printing")
        let headline = item("device.job.state")
        wait(headline, "exists == true AND label == 'Printing'", timeout: 20)
        XCTAssertEqual(item("device.job.remaining").value as? String, "1h 26m remaining")
        XCTAssertEqual(item("device.job.progress").value as? String, "42 percent")
        XCTAssertEqual(item("device.job.layer").label, "Layer 84 of 200")
        let pause = app.buttons["device.job.pause"], stop = app.buttons["device.job.stop"]
        XCTAssertTrue(pause.isHittable); XCTAssertTrue(stop.isHittable)
        XCTAssertEqual(pause.frame.midY, stop.frame.midY, accuracy: 1, "One row")
        XCTAssertGreaterThanOrEqual(pause.frame.height, 44); XCTAssertGreaterThanOrEqual(stop.frame.height, 44)
        XCTAssertTrue(item("device.job.card").frame.contains(pause.frame))
        // Stop asks first, floating: the tiles stay where they are.
        let before = frames()
        stop.tap()
        XCTAssertTrue(app.buttons["device.job.confirmStop"].waitForExistence(timeout: 5))
        assertUnmoved(before, "the Stop question must not move a tile")
        app.buttons["device.job.cancelStop"].tap()
        XCTAssertTrue(app.buttons["device.job.confirmStop"].waitForNonExistence(timeout: 5))
        shot("board-printing")
    }

    /// The owner's video of 12 Nov 2026: switching Cooling / Heating made the fan block jump.
    func testSwitchingTheAirModeMovesNothing() throws {
        launch(fixture: "filament", extra: ["STUDIO_UI_TEST_AWAY_SURFACE": "air"])
        let cooling = app.buttons["controls.fan.mode.0"], heating = app.buttons["controls.fan.mode.1"]
        XCTAssertTrue(heating.waitForExistence(timeout: 20))
        XCTAssertTrue(cooling.isSelected)
        XCTAssertTrue(item("controls.fan.2.slider").exists, "Aux is adjustable in Cooling")
        let watched = Self.tiles + ["controls.fan.filter", "controls.fan.1.speed", "controls.fan.mode.0"]
        let before = frames(watched)
        // The heat fan's word changes (Off to Auto), so its width does; its line and right edge must not.
        let heat = item("controls.fan.6.status").frame
        heating.tap()
        wait(heating, "isSelected == true")
        wait(item("controls.fan.2.status"), "exists == true AND label == 'Off'")
        XCTAssertEqual(item("controls.fan.6.status").label, "Auto")
        XCTAssertFalse(item("controls.fan.2.slider").exists, "The printer runs Aux in Heating")
        assertUnmoved(before, "switching the air mode must not move anything")
        XCTAssertEqual(item("controls.fan.6.status").frame.midY, heat.midY, accuracy: 0.5, "The heat fan's row stays on its line")
        XCTAssertEqual(item("controls.fan.6.status").frame.maxX, heat.maxX, accuracy: 0.5, "and keeps its right edge")
        XCTAssertEqual(item("controls.fan.2.status").frame.maxX, heat.maxX, accuracy: 0.5, "Every value shares that edge")
        shot("board-air-heating")
        cooling.tap()
        wait(cooling, "isSelected == true")
        wait(item("controls.fan.2.slider"), "exists == true")
        assertUnmoved(before, "switching back must not move anything either")
    }

    func testTheHomeQuestionFloatsOverTheMoveTile() throws {
        launch(fixture: "filament")
        let home = app.buttons["controls.jog.home"]
        XCTAssertTrue(home.waitForExistence(timeout: 20))
        XCTAssertTrue(home.isEnabled)
        let before = frames()
        home.tap()
        XCTAssertTrue(app.buttons["controls.confirm.home"].waitForExistence(timeout: 5))
        assertUnmoved(before, "the Home question must not move a tile")
        app.buttons["controls.cancel.home"].tap()
        XCTAssertTrue(app.buttons["controls.confirm.home"].waitForNonExistence(timeout: 5))
        assertUnmoved(before, "nor does closing it")
    }

    func testASpoolOpensItsActionsBesideItAndTheBoardStaysPut() throws {
        launch(fixture: "filament")
        let spool = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'device.filaments.slot.' AND label CONTAINS 'PLA Matte'")).firstMatch
        XCTAssertTrue(spool.waitForExistence(timeout: 20))
        let before = frames()
        spool.tap()
        for identifier in ["device.filaments.load", "device.filaments.unload", "device.filaments.edit", "device.filaments.readTag"] {
            XCTAssertTrue(app.buttons[identifier].waitForExistence(timeout: 5), identifier)
        }
        assertUnmoved(before, "a spool's actions must not move a tile")
        shot("board-spool-actions")
    }

    func testTypingATemperatureKeepsEveryTileInPlace() throws {
        launch(fixture: "filament")
        let bed = item("controls.temp.bed")
        XCTAssertTrue(bed.waitForExistence(timeout: 20))
        XCTAssertTrue(item("controls.temperature.diagram").exists, "The full board presents the printer diagram")
        XCTAssertEqual(bed.label, "Bed")
        shot("board-temperature-diagram")
        let before = frames()
        bed.tap()
        XCTAssertTrue(item("controls.temp.field").waitForExistence(timeout: 5))
        XCTAssertTrue(item("controls.temp.hint").exists, "How to send it, beside the caption")
        shot("board-temperature-edit")
        assertUnmoved(before, "opening a temperature must not move a tile")
    }
}
