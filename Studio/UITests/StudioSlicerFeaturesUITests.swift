import XCTest

/// Multi-plate, plate settings, placement tools and slice statistics with the
/// bundled sample project. Local engine only; no printer or network.
final class StudioSlicerFeaturesUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    func testPlatesPlacementAndStatistics() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator capture only.")
        #else
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
        }
        func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
        func idle(_ timeout: TimeInterval = 120) {
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"),
                                                               object: app.buttons["slice.plate"])], timeout: timeout)
            sleep(1)
        }

        // Open the bundled sample project.
        let actions = app.buttons["document.actions"]
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                                                           object: actions)], timeout: 180)
        sleep(2)
        let sample = app.buttons["Open sample project"]
        // One tap must open the project menu (no retry): a lost first tap is a bug.
        actions.tap()
        XCTAssertTrue(sample.waitForExistence(timeout: 8), "The project menu opens on the first tap")
        sample.tap()
        idle()
        shot("70-prepare-one-plate")

        // A second plate.
        let addPlate = element("plate.add")
        XCTAssertTrue(addPlate.waitForExistence(timeout: 10), "The plate strip offers Add plate")
        addPlate.tap(); idle()
        XCTAssertTrue(element("plate.chip.2").waitForExistence(timeout: 10), "Plate 2 exists")
        shot("71-two-plates")

        // Plate 1's settings (Bambu's plate settings dialog).
        element("plate.chip.1").tap()
        let customize = app.buttons["Customize plate…"]
        if customize.waitForExistence(timeout: 5) {
            customize.tap()
            XCTAssertTrue(element("plate.settings.ok").waitForExistence(timeout: 10))
            sleep(1); shot("72-plate-settings")
            element("plate.settings.ok").tap(); idle()
        }

        // Placement panel for the selected object.
        if app.buttons["Open sample project"].exists == false {
            let canvas = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5))
            canvas.tap(); sleep(1)
        }
        let more = element("selection.more")
        if more.waitForExistence(timeout: 5) { more.tap(); sleep(1); shot("73-object-menu"); app.swipeDown(); sleep(1) }

        // Slice plate 1 and show its statistics.
        let slice = app.buttons["slice.plate"]
        if slice.exists && slice.isEnabled { slice.tap() }
        _ = element("preview.result").waitForExistence(timeout: 180)
        idle(240)
        sleep(2); shot("74-preview-statistics")
        // The legend opens folded to one line; its statistics are inside.
        let legendSummary = app.buttons["preview.legend.summary"]
        if legendSummary.exists { legendSummary.tap(); sleep(1) }
        let details = app.buttons["preview.details"]
        if details.exists && details.value as? String == "Collapsed" { details.tap(); sleep(1) }
        let filament = element("stats.section.filament")
        if filament.exists { filament.tap(); sleep(1); shot("75-statistics-filament") }
        #endif
    }
}
