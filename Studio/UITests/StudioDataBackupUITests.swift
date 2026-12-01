import XCTest

@MainActor
final class StudioDataBackupUITests: XCTestCase {
    func testFixtureProjectsBackupAndWeeklyReminder() throws {
        let app = XCUIApplication(), session = UUID().uuidString
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = session
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_HOME"] = "1"
        app.launchEnvironment["STUDIO_UI_TEST_DATA_PROJECTS"] = "1"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let heading = app.descendants(matching: .any)["home.heading"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        let reminder = app.descendants(matching: .any)["home.backupReminder"].firstMatch
        XCTAssertTrue(reminder.waitForExistence(timeout: 10))
        app.buttons["home.settings"].tap()
        let projects = app.descendants(matching: .any)["backup.settings.link"].firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 10)); projects.tap()
        let status = app.descendants(matching: .any)["backup.status"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 10)); XCTAssertTrue(status.label.contains("3 projects"))
        XCTAssertTrue(app.descendants(matching: .any)["backup.history"].firstMatch.waitForExistence(timeout: 10))
        let backup = app.buttons["backup.action"]
        XCTAssertTrue(backup.waitForExistence(timeout: 10)); backup.tap()
        XCTAssertTrue(app.alerts["Backup created"].waitForExistence(timeout: 10))
        app.alerts.buttons["Not sure"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["backup.fixture.error"].firstMatch.exists)
        let evidence = app.descendants(matching: .any)["backup.fixture.evidence"].firstMatch
        XCTAssertTrue(evidence.waitForExistence(timeout: 5))
        let parts = try XCTUnwrap(evidence.value as? String).split(separator: "|")
        guard parts.count == 2 else { return XCTFail("Fixture backup evidence is malformed") }
        XCTAssertEqual(parts.first, "3")
        let seconds = try XCTUnwrap(Double(parts[1])); XCTAssertLessThan(seconds, 10)
        print("DATA_FIXTURE_BACKUP_PROJECTS=3 ELAPSED_SECONDS=\(seconds)")
        XCTAssertTrue(status.label.contains("3 projects"), "Unconfirmed local fixture is not an off-device backup")
        let back = app.navigationBars["Projects & storage"].buttons["App Settings"]
        XCTAssertTrue(back.waitForExistence(timeout: 5)); back.tap()
        let done = app.buttons["app.settings.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5)); done.tap()
        // The reminder's own action leads to the backup page.
        let backUp = app.buttons["home.backupReminder.backUp"]
        XCTAssertTrue(backUp.waitForExistence(timeout: 5)); backUp.tap()
        XCTAssertTrue(app.buttons["backup.action"].waitForExistence(timeout: 10), "Back up… opens the backup page itself")
        XCTAssertTrue(back.waitForExistence(timeout: 5)); back.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5)); done.tap()
        let dismiss = app.buttons["home.backupReminder.dismiss"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5)); dismiss.tap()
        XCTAssertFalse(reminder.exists)
        app.terminate(); app.launch()
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        XCTAssertFalse(reminder.exists, "A dismissed weekly reminder must remain hidden on immediate relaunch")
    }
}
