import XCTest

/// Simulator fixture only. The command-count evidence is produced by the
/// synthetic transport; it never forwards to a printer or network.
final class StudioFilamentConfirmationMatrixUITests: XCTestCase {
    @MainActor func testAvailableFilamentEntriesConfirmBeforeSending() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic printer only")
        #else
        struct Case { let entry: String; let action: String; let slot: String }
        let cases: [Case] = [
            .init(entry: "card", action: "load", slot: "A1"),
            .init(entry: "card", action: "unload", slot: "A2"),
            .init(entry: "menu", action: "load", slot: "A1"),
            .init(entry: "menu", action: "unload", slot: "A2"),
            .init(entry: "menu", action: "readTag", slot: "HT-A"),
            .init(entry: "sheet", action: "load", slot: "A1"),
            .init(entry: "sheet", action: "unload", slot: "A2"),
            .init(entry: "sheet", action: "readTag", slot: "HT-A")
        ]
        for item in cases {
            let app = XCUIApplication()
            app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
            app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
            app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
            app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "filament"
            XCUIDevice.shared.orientation = .landscapeLeft
            app.launch()
            XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
            app.buttons["workspace.device"].tap()
            // The right nozzle starts with A2 loaded, so its A1 RFID action
            // correctly stays blocked. AMS HT-A feeds the empty left nozzle.
            if item.slot == "HT-A" {
                let unit = app.buttons["device.filaments.unit.128"]
                XCTAssertTrue(unit.waitForExistence(timeout: 15), "\(item): select the RFID-capable idle fixture unit")
                unit.tap()
            }
            let slot = app.descendants(matching: .any)["device.filaments.slot." + item.slot].firstMatch
            XCTAssertTrue(slot.waitForExistence(timeout: 15), "\(item)")
            if item.entry != "menu" {
                slot.tap()
                XCTAssertTrue(app.descendants(matching: .any)["filament.slot.sheet"].firstMatch.waitForExistence(timeout: 10))
                if item.entry == "card" { app.buttons["filament.slot.close"].tap() }
            }
            func count() -> String? { app.descendants(matching: .any)["filament.fixture.commandCount"].firstMatch.value as? String }
            func openPrompt() {
                if item.entry == "menu" {
                    slot.press(forDuration: 1)
                    app.collectionViews.buttons[item.action == "readTag" ? "Read RFID" : item.action == "load" ? "Load" : "Unload"].tap()
                } else {
                    let id = item.entry == "card" ? "device.filaments." + item.action : "filament.slot." + item.action
                    app.descendants(matching: .any)[id].firstMatch.tap()
                }
            }
            XCTAssertEqual(count(), "0", "\(item): before action")
            openPrompt()
            let confirm = app.descendants(matching: .any)["filament.confirm." + item.action].firstMatch
            XCTAssertTrue(confirm.waitForExistence(timeout: 5), "\(item): confirmation")
            XCTAssertEqual(count(), "0", "\(item): no command before confirm")
            app.alerts.buttons["Cancel"].tap()
            XCTAssertEqual(count(), "0", "\(item): cancel sends nothing")
            openPrompt()
            XCTAssertTrue(confirm.waitForExistence(timeout: 5))
            XCTAssertEqual(count(), "0", "\(item): still no command before confirm")
            confirm.tap()
            let one = NSPredicate { _, _ in count() == "1" }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: one, object: app)], timeout: 10), .completed,
                           "\(item): confirm sends exactly once")
            app.terminate()
        }
        // RFID has no card action; it is available in the menu and slot sheet.
        #endif
    }
}
