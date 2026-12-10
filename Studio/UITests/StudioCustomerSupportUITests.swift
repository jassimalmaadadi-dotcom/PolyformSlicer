import UIKit
import XCTest

@MainActor final class StudioCustomerSupportUITests: XCTestCase {
    private var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    private func launch(configured: Bool, urlFixture: String? = nil) -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment = [
            "STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_UI_TEST_COMPUTER_DISCOVERY": "none",
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube",
            "STUDIO_UI_TEST_APPEARANCE": "Dark",
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0"
        ]
        if configured { app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "monitoring" }
        app.launchEnvironment["STUDIO_UI_TEST_SUPPORT_URL"] = urlFixture
        app.launch()
        if !phone {
            // Opening the fixture can still reposition the Device tab or Settings gear.
            XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        }
        return app
    }

    private func openSettings(urlFixture: String? = nil) -> XCUIApplication {
        let app = launch(configured: true, urlFixture: urlFixture)
        let settings = phone ? app.tabBars.buttons["Tools"] : app.buttons["app.settings.open"]
        XCTAssertTrue(settings.waitForExistence(timeout: 90))
        settings.tap()
        if !phone {
            XCTAssertTrue(app.buttons["app.settings.done"].waitForExistence(timeout: 15),
                          "The App Settings sheet must be open before scrolling")
        }
        return app
    }

    private func reveal(_ item: XCUIElement, in app: XCUIApplication) {
        guard !item.isHittable else { return }
        let form = app.collectionViews[phone ? "phone.settings" : "app.settings.form"]
        XCTAssertTrue(form.waitForExistence(timeout: 10), "Expected the scrollable Settings form")
        for _ in 0..<8 where !item.isHittable {
            form.swipeUp()
        }
        XCTAssertTrue(item.isHittable)
    }

    private func capture(_ name: String, app: XCUIApplication) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = (phone ? "iphone-" : "ipad-") + name
        image.lifetime = .keepAlways
        add(image)
    }

    func testUsageMeasurementStartsOffAndCanBeDeleted() {
        let app = openSettings(urlFixture: "handled")
        addTeardownBlock { @MainActor in app.terminate() }
        let consent = app.switches["app.settings.usage-consent"]
        reveal(consent, in: app)
        XCTAssertEqual(consent.value as? String, "0")
        let erase = app.buttons["app.settings.usage-delete"]
        XCTAssertFalse(erase.exists)
        consent.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: consent)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 8), .completed)
        reveal(erase, in: app)
        erase.tap()
        let disabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '0'"), object: consent)
        XCTAssertEqual(XCTWaiter.wait(for: [disabled], timeout: 8), .completed)
        XCTAssertFalse(erase.exists)
    }

    func testDownloadIsAvailableBeforeAnyPairingCode() {
        let app = launch(configured: false)
        if phone {
            let start = app.buttons["phone.setup.start"]
            XCTAssertTrue(start.waitForExistence(timeout: 90))
            start.tap()
        } else {
            let device = app.buttons["workspace.device"]
            XCTAssertTrue(device.waitForExistence(timeout: 90))
            device.tap()
            let start = app.buttons["device.empty.connect"]
            XCTAssertTrue(start.waitForExistence(timeout: 15))
            start.tap()
        }
        let entry = app.buttons["companion.download.entry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        let scroll = app.scrollViews["connection.scroll"]
        for _ in 0..<4 where !entry.isHittable { scroll.swipeUp() }
        XCTAssertTrue(entry.isHittable)
        capture("before-pairing", app: app)
        entry.tap()
        XCTAssertTrue(app.staticTexts["companion.download.url"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["pairing.key.1"].exists)
    }

    func testGetCompanionFromSettings() {
        let app = openSettings()
        let entry = app.buttons["companion.download.entry"]
        reveal(entry, in: app)
        entry.tap()
        XCTAssertTrue(app.staticTexts["companion.download.url"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["companion.download.url"].label, "https://polyform.qa/slicer")
        XCTAssertTrue(app.descendants(matching: .any)["companion.download.open"].firstMatch.exists)
        XCTAssertTrue(app.buttons["companion.download.share"].isHittable)
        capture("get-companion", app: app)
        app.buttons["companion.download.copy"].tap()
        XCTAssertEqual(app.buttons["companion.download.copy"].label, "Link copied")
        let share = app.buttons["companion.download.share"]
        let originalSheets = app.sheets.count
        let originalPopovers = app.popovers.count
        share.tap()
        // iPhone can present a sheet and iPad can anchor a popover. System activity
        // labels and installed share destinations differ across simulator images.
        let presented = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.sheets.count > originalSheets || app.popovers.count > originalPopovers
                || app.descendants(matching: .any)["ActivityListView"].firstMatch.exists
                || !share.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [presented], timeout: 8), .completed)
    }
    func testOpenOfficialCompanionDownloadPage() {
        let app = openSettings(urlFixture: "handled")
        let entry = app.buttons["companion.download.entry"]
        reveal(entry, in: app)
        entry.tap()
        let receipt = app.descendants(matching: .any)["companion.download.testURL"].firstMatch
        XCTAssertTrue(receipt.waitForExistence(timeout: 10))
        XCTAssertEqual(receipt.value as? String, "Ready")
        app.descendants(matching: .any)["companion.download.open"].firstMatch.tap()
        assertCaptured("https://polyform.qa/slicer", by: receipt)
    }

    private func assertCaptured(_ url: String, by receipt: XCUIElement) {
        let captured = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", url), object: receipt)
        XCTAssertEqual(XCTWaiter.wait(for: [captured], timeout: 5), .completed)
    }

    func testFeedbackAndBugButtonsOpenAddressedDrafts() {
        let app = openSettings(urlFixture: "handled")
        let receipt = app.descendants(matching: .any)["support.testURL"].firstMatch
        XCTAssertTrue(receipt.waitForExistence(timeout: 10))
        XCTAssertEqual(receipt.value as? String, "Ready")
        for (id, subject) in [("support.feedback", "feedback"), ("support.bug", "bug%20report")] {
            let button = app.buttons[id]
            reveal(button, in: app)
            button.tap()
            assertCaptured("mailto:info@polyform.qa?subject=Polyform%20Slicer%20" + subject, by: receipt)
        }
    }

    func testUnavailableMailShowsCopyableAddress() {
        let app = openSettings(urlFixture: "unavailable")
        let receipt = app.descendants(matching: .any)["support.testURL"].firstMatch
        XCTAssertTrue(receipt.waitForExistence(timeout: 10))
        XCTAssertEqual(receipt.value as? String, "Ready")
        let feedback = app.buttons["support.feedback"]
        reveal(feedback, in: app)
        feedback.tap()
        assertCaptured("mailto:info@polyform.qa?subject=Polyform%20Slicer%20feedback", by: receipt)
        let copy = app.buttons["support.copyEmail"]
        reveal(copy, in: app)
        let message = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Email could not open. Copy the address above"))
            .firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertEqual(copy.value as? String, "info@polyform.qa")
        copy.tap()
        XCTAssertEqual(copy.value as? String, "Copied")
    }

    func testSupportAddressAndDraftChoices() {
        let app = openSettings()
        let copy = app.buttons["support.copyEmail"]
        reveal(copy, in: app)
        XCTAssertTrue(app.buttons["support.feedback"].isHittable)
        XCTAssertTrue(app.buttons["support.bug"].isHittable)
        XCTAssertEqual(copy.value as? String, "info@polyform.qa")
        capture("feedback-and-bug-report", app: app)
        copy.tap()
        XCTAssertEqual(copy.value as? String, "Copied")
    }
}
