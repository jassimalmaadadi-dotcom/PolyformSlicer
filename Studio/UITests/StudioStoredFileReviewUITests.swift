import XCTest

/// The simulator-only filament transport and in-memory USB stick. These tests
/// open review and ask for a synthetic recommendation; they never tap Print.
@MainActor final class StudioStoredFileReviewUITests: XCTestCase {
    func testStoredRightNozzleReviewRequestsHotendsWithoutPrinting() throws {
        try review(largestText: false)
    }
    func testStoredRightNozzleReviewAtLargestTextWithoutPrinting() throws {
        try review(largestText: true)
    }

    private func review(largestText: Bool) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator-only storage and MQTT fixtures.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "filament"
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
        func reveal(_ target: XCUIElement, upward: Bool = true) {
            for _ in 0..<12 where !target.isHittable {
                if upward { app.swipeUp() } else { app.swipeDown() }
            }
            XCTAssertTrue(target.isHittable, "Control must be reachable at this text size: \(target.identifier)")
        }
        func waitEnabled(_ target: XCUIElement, timeout: TimeInterval = 15) {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: target)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed)
        }
        func shot(_ label: String) {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            let name = (largestText ? "stored-large-" : "stored-default-") + label
            attachment.name = name
            attachment.lifetime = .keepAlways; add(attachment)
            if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
                try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
                sleep(3)
            }
        }

        let device = app.buttons["workspace.device"]
        XCTAssertTrue(device.waitForExistence(timeout: 120)); device.tap()
        let storage = element("device.tab.storage")
        XCTAssertTrue(storage.waitForExistence(timeout: 20)); reveal(storage); storage.tap()
        let benchy = element("storage.item.Benchy.gcode.3mf")
        XCTAssertTrue(benchy.waitForExistence(timeout: 20)); reveal(benchy); benchy.tap()
        let plateTwo = element("storage.detail.plate.2")
        XCTAssertTrue(plateTwo.waitForExistence(timeout: 30), "Auto-download must parse both synthetic plates")
        reveal(plateTwo); plateTwo.tap()
        let entry = element("storage.detail.print")
        XCTAssertTrue(entry.waitForExistence(timeout: 10)); reveal(entry)
        waitEnabled(entry)
        shot("01-entry-needs-hotends")
        entry.tap()
        XCTAssertTrue(element("storage.print.review").waitForExistence(timeout: 10))
        let confirm = element("storage.print.confirm")
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        XCTAssertFalse(confirm.isEnabled, "Review entry is available, but print requires the printer assignment")
        let query = element("storage.print.hotends.query")
        XCTAssertTrue(query.waitForExistence(timeout: 10)); reveal(query); waitEnabled(query)
        shot("02-before-assignment")
        query.tap() // Read-only fake get_auto_nozzle_mapping; no physical command.
        let choice = element("storage.print.hotend.1")
        XCTAssertTrue(choice.waitForExistence(timeout: 15), "The second project filament gets a reviewed physical hotend")
        let slot = element("storage.print.slot.1")
        XCTAssertTrue(slot.waitForExistence(timeout: 5))
        if app.windows.firstMatch.frame.width >= 1000 {
            XCTAssertGreaterThanOrEqual(choice.frame.minX, slot.frame.maxX - 1,
                                        "The iPad shows the AMS slot and hotend together, in that order.")
            XCTAssertGreaterThan(min(slot.frame.maxY, choice.frame.maxY) - max(slot.frame.minY, choice.frame.minY), 0,
                                 "Both choices must occupy the same row in the iPad sheet.")
        }
        reveal(choice)
        XCTAssertTrue(choice.isEnabled)
        shot("03-assigned-review")
        choice.tap()
        let selectedHotend = app.buttons["Right toolhead"].firstMatch
        XCTAssertTrue(selectedHotend.waitForExistence(timeout: 5))
        selectedHotend.tap()
        XCTAssertTrue(selectedHotend.waitForNonExistence(timeout: 5))
        XCTAssertTrue((choice.value as? String ?? "").contains("Right toolhead"))
        reveal(confirm); waitEnabled(confirm)
        shot("04-print-ready-not-pressed")
        let cancel = element("storage.print.cancel")
        reveal(cancel); cancel.tap()
        XCTAssertTrue(element("storage.print.review").waitForNonExistence(timeout: 10))
        XCTAssertFalse(element("storage.detail.job").exists, "Requesting/reviewing hotends must not create a print job")
        let done = element("storage.detail.close")
        XCTAssertTrue(done.waitForExistence(timeout: 10)); reveal(done, upward: false); done.tap()
        #endif
    }
}
