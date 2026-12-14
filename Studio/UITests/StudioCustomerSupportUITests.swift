import UIKit
import XCTest

@MainActor final class StudioCustomerSupportUITests: XCTestCase {
    private var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    private func launch(configured: Bool, urlFixture: String? = nil, analytics: Bool = false) -> XCUIApplication {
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
        if analytics {
            app.launchEnvironment["STUDIO_USAGE_TEST_PORT"] = ProcessInfo.processInfo.environment["STUDIO_USAGE_TEST_PORT"]
        }
        app.launch()
        if !phone {
            // Opening the fixture can still reposition the Device tab or Settings gear.
            XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        }
        return app
    }

    private func openSettings(urlFixture: String? = nil, analytics: Bool = false) -> XCUIApplication {
        let app = launch(configured: true, urlFixture: urlFixture, analytics: analytics)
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

    func testUsageSharingRequiresFreshConsentAndCanBeStopped() throws {
        guard ProcessInfo.processInfo.environment["STUDIO_USAGE_TEST_PORT"] != nil else {
            throw XCTSkip("Requires isolated local analytics receiver.")
        }
        let app = openSettings(urlFixture: "handled", analytics: true)
        addTeardownBlock { @MainActor in app.terminate() }
        let sharing = app.switches["app.settings.usage-sharing"]
        reveal(sharing, in: app)
        XCTAssertEqual(sharing.label, "Share Analytics")
        XCTAssertEqual(sharing.value as? String, "0")
        assertNoLocalMeasurement(app)
        let explanation = app.staticTexts["app.settings.sharing-explanation"]
        reveal(explanation, in: app)
        assertPlainLanguage(explanation.label)
        capture("sharing-off", app: app)
        func toggle() { sharing.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap() }
        toggle()
        let decline = app.buttons["usage.invitation.decline"]
        XCTAssertTrue(decline.waitForExistence(timeout: 8))
        capture("sharing-explained", app: app)
        decline.tap()
        XCTAssertTrue(decline.waitForNonExistence(timeout: 5))
        XCTAssertEqual(sharing.value as? String, "0")
        toggle()
        let accept = app.buttons["usage.invitation.accept"]
        XCTAssertTrue(accept.waitForExistence(timeout: 8))
        accept.tap()
        let sent = app.staticTexts["app.settings.sharing-state"]
        XCTAssertTrue(sent.waitForExistence(timeout: 8))
        let accepted = XCTNSPredicateExpectation(predicate: NSPredicate(format:"label == 'Daily counts sent'"), object: sent)
        XCTAssertEqual(XCTWaiter.wait(for:[accepted],timeout:20), .completed)
        capture("sharing-on", app: app)
        toggle()
        XCTAssertTrue(sent.waitForNonExistence(timeout: 5))
        XCTAssertEqual(sharing.value as? String, "0")
        assertNoLocalMeasurement(app)
    }

    private func assertNoLocalMeasurement(_ app: XCUIApplication) {
        XCTAssertFalse(app.switches["app.settings.usage-consent"].exists)
        XCTAssertFalse(app.buttons["app.settings.usage-delete"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["app.settings.usage-report"].firstMatch.exists)
    }

    private func assertPlainLanguage(_ text: String) {
        XCTAssertFalse(text.isEmpty)
        for phrase in ["network", "ip address", "provider", "utc", "backup"] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains(phrase), text)
        }
    }

    private func invitationApp(large: Bool = false) throws -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        guard let port = ProcessInfo.processInfo.environment["STUDIO_USAGE_TEST_PORT"] else {
            throw XCTSkip("Use the isolated local analytics test site.")
        }
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        app.launchEnvironment = [
            "STUDIO_UI_TEST_SESSION": UUID().uuidString, "STUDIO_USAGE_TEST_PORT": port,
            "STUDIO_UI_TEST_HOME": "1", "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
            "STUDIO_UI_TEST_COMPUTER_DISCOVERY": "none", "STUDIO_UI_TEST_APPEARANCE": large ? "Dark" : "Light"
        ]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        addTeardownBlock { @MainActor in app.terminate() }
        return app
    }

    private func landing(_ app: XCUIApplication) -> XCUIElement {
        phone ? app.buttons["phone.setup.start"] : app.buttons["home.open"]
    }

    private func invite(_ app: XCUIApplication, large: Bool = false) {
        let title = app.staticTexts["usage.invitation.title"]
        // Startup and profile loading are variable. Start the bound at the
        // first usable landing screen, or at the sheet if it covers that screen.
        let ready = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ OR (identifier == %@ AND enabled == true)",
            "usage.invitation.title", phone ? "phone.setup.start" : "home.open")).firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 90))
        XCTAssertTrue(title.waitForExistence(timeout: 2), "Offer sharing as soon as the landing screen is usable")
        XCTAssertEqual(title.label, "Help me improve Polyform Slicer")
        XCTAssertEqual(app.staticTexts["usage.invitation.message"].label,
            "I built Polyform Slicer, and sharing basic usage stats helps me see what’s working and what needs fixing. That includes slice activity, confirmed print starts, and whether a print was started locally or remotely. Your models and print files aren’t shared. It’s optional, and you can change your choice in Settings.")
        assertPlainLanguage(app.staticTexts["usage.invitation.details"].label)
        let yes = app.buttons["usage.invitation.accept"], no = app.buttons["usage.invitation.decline"]
        let scroll = app.scrollViews["usage.invitation.scroll"]
        capture(large ? "invite-large" : "invite", app: app)
        for _ in 0..<10 where !no.isHittable { scroll.swipeUp() }
        XCTAssertEqual(yes.label, "Share Analytics")
        XCTAssertEqual(no.label, "Not Now")
        XCTAssertTrue(no.isHittable)
        XCTAssertTrue(yes.isHittable)
        XCTAssertGreaterThanOrEqual(min(no.frame.height, yes.frame.height),44)
        XCTAssertEqual(no.frame.width, yes.frame.width, accuracy:1)
        XCTAssertEqual(no.frame.height, yes.frame.height, accuracy:1)
        XCTAssertFalse(no.frame.intersects(yes.frame))
        if large { capture("invite-large-actions",app:app) }
    }

    func testPrivacyPolicyFromInvitationAndSettings() throws {
        let app = try invitationApp()
        app.launch()
        let policy = app.buttons["app.settings.privacy-policy"]
        func readPolicy(_ name: String) {
            XCTAssertTrue(policy.waitForExistence(timeout: 10))
            policy.tap()
            let scroll = app.scrollViews["privacy.policy.scroll"]
            XCTAssertTrue(scroll.waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts["Polyform Slicer Privacy Policy"].exists)
            let migration = app.staticTexts["If you used an earlier version"]
            for _ in 0..<12 where !migration.isHittable { scroll.swipeUp() }
            XCTAssertTrue(migration.isHittable, "Show the bundled, revised policy")
            capture("privacy-" + name, app: app)
            app.buttons["privacy.policy.done"].tap()
            XCTAssertTrue(scroll.waitForNonExistence(timeout: 10))
        }
        XCTAssertTrue(app.staticTexts["usage.invitation.title"].waitForExistence(timeout: 90))
        readPolicy("invitation")
        let decline = app.buttons["usage.invitation.decline"]
        XCTAssertTrue(decline.waitForExistence(timeout: 10))
        if !decline.isHittable { app.scrollViews["usage.invitation.scroll"].swipeUp() }
        decline.tap()
        let settings = phone ? app.tabBars.buttons["Tools"] : app.buttons["home.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        let sharing = app.switches["app.settings.usage-sharing"]
        reveal(sharing, in: app)
        XCTAssertEqual(sharing.value as? String, "0")
        reveal(policy, in: app)
        readPolicy("settings")
        XCTAssertFalse(app.staticTexts["usage.invitation.title"].exists)
    }

    func testInvitationDeclineAndRelaunch() throws {
        let app = try invitationApp()
        app.launch()
        invite(app)
        app.buttons["usage.invitation.decline"].tap()
        XCTAssertTrue(landing(app).waitForExistence(timeout: 12))
        app.terminate()
        app.launch()
        XCTAssertTrue(landing(app).waitForExistence(timeout: 90))
        XCTAssertFalse(app.staticTexts["usage.invitation.title"].waitForExistence(timeout: 9))
        app.terminate()
        app.launchEnvironment["STUDIO_USAGE_FIXTURE_BUILD"] = "next"
        app.launch()
        invite(app)
        app.buttons["usage.invitation.decline"].tap()
    }

    func testInvitationUpgradeFromLocalOnlyAcceptRevokeAndRelaunch() throws {
        let app = try invitationApp()
        let settings = phone ? app.tabBars.buttons["Tools"] : app.buttons["home.settings"]
        app.launchEnvironment["STUDIO_UI_TEST_USAGE_LEGACY"] = "1"
        app.launch()
        app.launchEnvironment.removeValue(forKey: "STUDIO_UI_TEST_USAGE_LEGACY")
        invite(app)
        app.buttons["usage.invitation.accept"].tap()
        XCTAssertTrue(app.buttons["usage.invitation.accept"].waitForNonExistence(timeout:8))
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        let sharing = app.switches["app.settings.usage-sharing"]
        reveal(sharing,in:app)
        XCTAssertEqual(sharing.value as? String,"1")
        assertNoLocalMeasurement(app)
        let sent = app.staticTexts["app.settings.sharing-state"]
        let received = XCTNSPredicateExpectation(predicate: NSPredicate(format:"label == 'Daily counts sent'"), object:sent)
        XCTAssertEqual(XCTWaiter.wait(for:[received],timeout:20), .completed)
        app.terminate()
        app.launchEnvironment["STUDIO_USAGE_FIXTURE_BUILD"] = "next"
        app.launch()
        XCTAssertTrue(landing(app).waitForExistence(timeout:90))
        XCTAssertFalse(app.staticTexts["usage.invitation.title"].waitForExistence(timeout:9))
        settings.tap()
        reveal(sharing,in:app)
        XCTAssertEqual(sharing.value as? String,"1", "Sharing stays on after an update")
        sharing.coordinate(withNormalizedOffset: CGVector(dx:0.94,dy:0.5)).tap()
        XCTAssertTrue(sent.waitForNonExistence(timeout:8))
        XCTAssertEqual(sharing.value as? String,"0")
        app.terminate()
        app.launchEnvironment["STUDIO_USAGE_FIXTURE_BUILD"] = "after-revocation"
        app.launch()
        XCTAssertTrue(landing(app).waitForExistence(timeout:90))
        XCTAssertFalse(app.staticTexts["usage.invitation.title"].waitForExistence(timeout:9))
    }

    func testInvitationAtLargestText() throws {
        let app = try invitationApp(large:true)
        app.launch()
        invite(app,large:true)
        app.buttons["usage.invitation.decline"].tap()
    }

    func testInvitationDefersForSetupOrImport() throws {
        let app = try invitationApp()
        app.launchEnvironment["STUDIO_UI_TEST_USAGE_PROTECTED"] = "1"
        app.launch()
        let dismiss = app.buttons[phone ? "setup.close" : "Cancel"].firstMatch
        XCTAssertTrue(dismiss.waitForExistence(timeout:90))
        XCTAssertFalse(app.staticTexts["usage.invitation.title"].waitForExistence(timeout:8))
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 10))
        invite(app)
        app.buttons["usage.invitation.decline"].tap()
    }

    func testInvitationStaysAwayFromActivePrinter() throws {
        let app = try invitationApp()
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "monitoring-expiring"
        app.launch()
        let ready = phone ? app.descendants(matching:.any)["device.job.progress"].firstMatch : landing(app)
        XCTAssertTrue(ready.waitForExistence(timeout:90))
        XCTAssertFalse(app.staticTexts["usage.invitation.title"].waitForExistence(timeout:9))
    }

    func testUsageChoicesUnavailableWithoutSharingConfiguration() {
        let app = openSettings(urlFixture: "handled")
        addTeardownBlock { @MainActor in app.terminate() }
        reveal(app.buttons["support.feedback"], in: app)
        assertNoLocalMeasurement(app)
        XCTAssertFalse(app.switches["app.settings.usage-sharing"].exists)
        XCTAssertFalse(app.staticTexts["usage.invitation.title"].exists)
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

    func testOptionalBugPreviewStaysLocalAndCanBeCancelled() {
        let app = openSettings(urlFixture: "handled")
        let receipt = app.descendants(matching: .any)["support.testURL"].firstMatch
        let details = app.switches["support.includeDetails"]
        reveal(details, in: app)
        XCTAssertEqual(details.value as? String, "0")
        details.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        let preview = app.descendants(matching: .any)["support.preview"].firstMatch
        reveal(preview, in: app)
        XCTAssertTrue(preview.label.contains(phone ? "iPhone" : "iPad"))
        XCTAssertTrue(preview.label.contains("Polyform Slicer"))
        XCTAssertFalse(preview.label.contains("Studio test printer"))
        XCTAssertEqual(receipt.value as? String, "Ready")
        let form = app.collectionViews[phone ? "phone.settings" : "app.settings.form"]
        for _ in 0..<5 where !details.isHittable { form.swipeDown() }
        XCTAssertTrue(details.isHittable)
        details.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 5))
        XCTAssertEqual(receipt.value as? String, "Ready")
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
