import XCTest

@MainActor
final class StudioDataRecoveryUITests: XCTestCase {
    private func launchRecovery() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_HOME"] = "1"
        app.launchEnvironment["STUDIO_UI_TEST_DATA_RECOVERY"] = "1"
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in app.terminate() }
        app.launch()
        return app
    }
    private func fixtureValue(_ id: String, app: XCUIApplication) -> String? {
        app.descendants(matching: .any)[id].firstMatch.value as? String
    }
    private func waitForReady(_ button: XCUIElement, app: XCUIApplication) -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        let ready = NSPredicate { _, _ in button.exists && button.isEnabled && button.isHittable }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: button)], timeout: 10)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        print("DATA_FIXTURE_ACTION_READY_SECONDS=\(elapsed) RESULT=\(result.rawValue)")
        guard result == .completed else {
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = "recovery-action-not-ready"; screenshot.lifetime = .keepAlways; add(screenshot)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "recovery-action-not-ready-hierarchy"; tree.lifetime = .keepAlways; add(tree)
            XCTFail("Recovery action did not become enabled and hittable within 10 seconds")
            return false
        }
        return true
    }
    func testRestoreCardAppearsQuicklyAndUsesOnlyFixtureTransport() throws {
        let app = launchRecovery()
        XCTAssertTrue(app.descendants(matching: .any)["home.heading"].firstMatch.waitForExistence(timeout: 10))
        guard app.staticTexts["recovery.title"].waitForExistence(timeout: 2) else {
            let entry = app.descendants(matching: .any)["recovery.fixture.items"].firstMatch
            let home = app.descendants(matching: .any)["home.heading"].firstMatch
            XCTFail("Recovery card did not appear within two seconds; provider=\(fixtureValue("recovery.fixture.provider", app: app) ?? "missing"), entry=\(fixtureValue("recovery.fixture.entry", app: app) ?? "missing"), task=\(fixtureValue("recovery.fixture.task", app: app) ?? "missing"), flow=\(fixtureValue("recovery.fixture.flow", app: app) ?? "missing"), store=\(fixtureValue("recovery.fixture.discoveries", app: app) ?? "missing"), entryFrame=\(entry.frame), entryVisible=\(entry.isHittable), homeFrame=\(home.frame), homeVisible=\(home.isHittable)")
            return
        }
        XCTAssertTrue(app.staticTexts["recovery.title"].isHittable, "The recovery card must be visible on Home")
        let latencyText = try XCTUnwrap(fixtureValue("recovery.fixture.latency", app: app))
        let latency = try XCTUnwrap(Double(latencyText))
        XCTAssertLessThan(latency, 2.0)
        print("DATA_FIXTURE_CARD_LATENCY_SECONDS=\(latency)")
        XCTAssertFalse(app.descendants(matching: .any)["recovery.fixture.error"].firstMatch.exists)
        XCTAssertEqual(fixtureValue("recovery.fixture.items", app: app), "4")
        XCTAssertEqual(fixtureValue("recovery.fixture.requests", app: app), "0")
        XCTAssertEqual(fixtureValue("recovery.fixture.commands", app: app), "0")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "No characters should be typed")
        let restore = app.buttons["recovery.restore"]
        guard waitForReady(restore, app: app) else { return }
        restore.tap()
        XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 5))
        XCTAssertEqual(fixtureValue("recovery.fixture.requests", app: app), "1")
        XCTAssertEqual(fixtureValue("recovery.fixture.items", app: app), "4")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertEqual(fixtureValue("recovery.fixture.commands", app: app), "0")
        XCTAssertEqual(fixtureValue("recovery.fixture.sentinel", app: app), "preserved")
    }
    func testStartFreshRequiresConfirmationAndCancelKeepsEveryFixtureItem() {
        let app = launchRecovery()
        XCTAssertTrue(app.buttons["recovery.startFresh"].waitForExistence(timeout: 10))
        XCTAssertEqual(fixtureValue("recovery.fixture.items", app: app), "4")
        let startFresh = app.buttons["recovery.startFresh"]
        guard waitForReady(startFresh, app: app) else { return }
        startFresh.tap()
        let confirm = app.buttons["Remove saved connections"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        let popover = app.popovers.firstMatch
        guard popover.waitForExistence(timeout: 5) else {
            XCTFail("The confirmation popover must be visible before dismissing it")
            return
        }
        let heading = app.descendants(matching: .any)["home.heading"].firstMatch
        let dismissal = CGPoint(x: heading.frame.midX, y: heading.frame.midY)
        guard heading.exists, !heading.frame.isEmpty, app.frame.contains(dismissal), !popover.frame.contains(dismissal) else {
            XCTFail("No verified outside-popover dismissal point")
            return
        }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: dismissal.x - app.frame.minX, dy: dismissal.y - app.frame.minY)).tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5), "Tapping outside must cancel confirmation")
        XCTAssertEqual(fixtureValue("recovery.fixture.items", app: app), "4")
        XCTAssertEqual(fixtureValue("recovery.fixture.requests", app: app), "0")
        XCTAssertEqual(fixtureValue("recovery.fixture.commands", app: app), "0")
        app.buttons["recovery.startFresh"].tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5)); confirm.tap()
        let zero = NSPredicate { _, _ in self.fixtureValue("recovery.fixture.items", app: app) == "0" }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: zero, object: app)], timeout: 5), .completed)
        XCTAssertEqual(fixtureValue("recovery.fixture.requests", app: app), "0")
        XCTAssertEqual(fixtureValue("recovery.fixture.commands", app: app), "0")
        XCTAssertEqual(fixtureValue("recovery.fixture.sentinel", app: app), "preserved")
    }
}
