import UIKit
import XCTest

#if targetEnvironment(simulator)
@MainActor final class StudioCompanionInvitationUITests: XCTestCase {
    private var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    private enum Host {
        case mac30, mac31, windows75, windows76
        var release: (platform: String, version: String, digest: String) {
            switch self {
            case .mac30: return ("mac", "v0.1 Beta", "0c8fdd36d736f95eee790685b4a20766d7ee55762cf044bac67c37bbd3d210dd")
            case .mac31: return ("mac", "v0.1 Beta", "71214e7161a78fe7ee4b52058fc12be19b5760abe5ca7368b79f82c84dfbbc7f")
            case .windows75: return ("windows", "v0.1 Beta (124.75)", "17b038927d8010bc1b99410b522df3f2c1d033594e4856f1f20ddf05489335d8")
            case .windows76: return ("windows", "v0.1 Beta (124.76)", "797bed029735404549f6b8dc7718325b46ea57c95fb83623d883ceb6b4466aa5")
            }
        }
    }

    private func app(_ host: Host, printer: String = "phase3-remote-idle", home: Bool = true) -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment = [
            "STUDIO_UI_TEST_SESSION": UUID().uuidString, "STUDIO_UI_TEST_HOME": home ? "1" : "0",
            "STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "companion-invitation",
            "STUDIO_UI_TEST_COMPANION_ROLLOUT": "saved",
            "STUDIO_UI_TEST_COMPANION_BUILD": host.release.digest,
            "STUDIO_UI_TEST_COMPANION_VERSION": host.release.version,
            "STUDIO_UI_TEST_COMPANION_DOWNLOAD": host.release.platform,
            "STUDIO_UI_TEST_DEVICE_FIXTURE": printer, "STUDIO_UI_TEST_SUPPORT_URL": "handled",
            "STUDIO_UI_TEST_MAC_AUTORESTORE": "1", "STUDIO_UI_TEST_COMPUTER_DISCOVERY": "none",
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0", "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0",
            "STUDIO_UI_TEST_APPEARANCE": "Dark"
        ]
        addTeardownBlock { @MainActor in app.terminate() }
        return app
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = (phone ? "iphone-" : "ipad-") + name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func unpaired(printer: String? = nil) -> XCUIApplication {
        let app = app(.mac31)
        for key in ["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE", "STUDIO_UI_TEST_COMPANION_BUILD",
                    "STUDIO_UI_TEST_COMPANION_VERSION", "STUDIO_UI_TEST_COMPANION_DOWNLOAD", "STUDIO_UI_TEST_MAC_AUTORESTORE"] {
            app.launchEnvironment.removeValue(forKey: key)
        }
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = printer
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "fresh"
        return app
    }

    private func tap(_ id: String, in app: XCUIApplication) {
        let button = app.buttons[id]
        let scroll = app.scrollViews["companion.reminder.scroll"]
        for _ in 0..<12 where !button.isHittable { scroll.swipeUp() }
        XCTAssertTrue(button.isHittable)
        XCTAssertGreaterThanOrEqual(button.frame.height, 44)
        button.tap()
    }

    private func silent(_ app: XCUIApplication) {
        let receipt = app.descendants(matching: .any)["controller.presentationFixture"].firstMatch
        let connected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "\"store_connected\":true"), object: receipt)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 90), .completed)
        XCTAssertTrue((receipt.value as? String)?.contains("\"network_client_created\":false") == true)
        if !phone { XCTAssertTrue(app.buttons["home.open"].waitForExistence(timeout: 90)) }
        XCTAssertFalse(app.staticTexts["companion.reminder.title"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["companion.invitation.title"].exists)
    }

    private func versions(_ app: XCUIApplication) {
        XCTAssertEqual(app.staticTexts["companion.version.mac"].label, "Mac 31 or later")
        XCTAssertEqual(app.staticTexts["companion.version.windows"].label, "Windows 124.76 or later using Setup")
    }

    private func checkReminder(_ app: XCUIApplication, captureName: String, update: String? = nil,
                               installerResult: String? = nil) {
        let title = app.staticTexts["companion.reminder.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 90))
        XCTAssertEqual(title.label, "Companion updates")
        let message = app.staticTexts["companion.reminder.message"].label
        XCTAssertTrue(message.contains("optional for Direct LAN on the same Wi-Fi"))
        XCTAssertTrue(message.contains("access away from home"))
        versions(app)
        let details = app.staticTexts["companion.reminder.details"].label
        XCTAssertTrue(details.contains("while idle if automatic updates are on"))
        XCTAssertTrue(details.contains("Already updated? You’re all set."))
        XCTAssertTrue(details.contains("Portable Windows copies still need manual updates"))
        XCTAssertFalse(app.staticTexts["usage.invitation.title"].exists)
        XCTAssertFalse(app.staticTexts["companion.invitation.title"].exists)
        XCTAssertFalse(app.buttons["companion.invitation.get"].exists)
        XCTAssertTrue(app.buttons["companion.reminder.downloads"].exists)
        XCTAssertEqual(app.buttons["companion.reminder.done"].label, "Got it")
        if let installerResult {
            let check = app.descendants(matching: .any)["companion.reminder.check"].firstMatch
            let complete = NSPredicate(format: "value == %@", installerResult)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: complete, object: check)],
                                          timeout: 10), .completed)
        }
        if let update {
            let guidance = app.staticTexts["companion.reminder.update"]
            let expected = NSPredicate(format: "label CONTAINS %@", update)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: expected, object: guidance)],
                                          timeout: 10), .completed)
        }
        capture(captureName, in: app)
    }

    private func dismissReminder(_ app: XCUIApplication) {
        tap("companion.reminder.done", in: app)
        XCTAssertTrue(app.staticTexts["companion.reminder.title"].waitForNonExistence(timeout: 8))
    }

    private func reminder(_ app: XCUIApplication, captureName: String, update: String? = nil) {
        checkReminder(app, captureName: captureName, update: update)
        dismissReminder(app)
    }

    private func noReminder(_ app: XCUIApplication) {
        let landing = phone ? app.tabBars.buttons["Printer"] : app.buttons["home.open"]
        XCTAssertTrue(landing.waitForExistence(timeout: 90))
        XCTAssertFalse(app.staticTexts["companion.reminder.title"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.staticTexts["companion.invitation.title"].exists)
    }

    func testSavedPairingRecovers77OnceOnColdLaunch() {
        // A real saved configuration, 124.77's ambiguous false and no
        // live installer. The official download page remains available.
        let app = app(.mac31, printer: "phase3-idle")
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "saved77"
        app.launchEnvironment.removeValue(forKey: "STUDIO_UI_TEST_COMPANION_DOWNLOAD")
        app.launch()
        reminder(app, captureName: "companion-reminder-saved-77")
        silent(app)
        app.terminate()
        app.launch()
        noReminder(app)
        silent(app)
    }

    func testSavedPairingShowsOnceOnIdlePrepare() throws {
        try XCTSkipIf(phone, "Prepare belongs to the iPad workspace")
        let app = app(.windows75, home: false)
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "saved"
        app.launch()
        reminder(app, captureName: "companion-reminder-saved-prepare")
        XCTAssertTrue(app.buttons["workspace.prepare"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["home.open"].exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["workspace.prepare"].waitForExistence(timeout: 90))
        XCTAssertFalse(app.staticTexts["companion.reminder.title"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.staticTexts["companion.invitation.title"].exists)
    }

    func testUpgradeCurrentHostsShowOnceEvenOnDirect() {
        for host in [Host.mac31, .windows76] {
            let app = app(host, printer: host == .mac31 ? "phase3-idle" : "phase3-remote-idle")
            app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "upgrade"
            app.launchEnvironment.removeValue(forKey: "STUDIO_UI_TEST_COMPANION_DOWNLOAD")
            app.launch()
            reminder(app, captureName: "companion-reminder-" + host.release.platform, update: "Using an older Companion?")
            app.terminate()
            app.launch()
            silent(app)
            XCTAssertFalse(app.staticTexts["companion.reminder.title"].exists)
            app.terminate()
        }
    }

    func testUpgradeLegacyHostWithoutDownloadDefersUntilSetupCloses() {
        let app = app(.mac30)
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "upgrade"
        app.launchEnvironment.removeValue(forKey: "STUDIO_UI_TEST_COMPANION_DOWNLOAD")
        app.launchEnvironment["STUDIO_UI_TEST_USAGE_PROTECTED"] = "1"
        app.launch()
        let dismiss = app.buttons[phone ? "connection.page.done" : "Cancel"].firstMatch
        XCTAssertTrue(dismiss.waitForExistence(timeout: 90))
        XCTAssertFalse(app.staticTexts["companion.reminder.title"].waitForExistence(timeout: 6))
        dismiss.tap()
        reminder(app, captureName: "companion-reminder-after-setup")
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "STUDIO_UI_TEST_USAGE_PROTECTED")
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_DOWNLOAD"] = "mac"
        app.launch()
        silent(app)
    }

    func testUpgradeWithoutLiveConnectionAndFreshLaunch() {
        let scenarios: [(String, String?)] = [("fresh", nil), ("upgrade", "saved-no-report")]
        for (migration, printer) in scenarios {
            let app = unpaired(printer: printer)
            app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = migration
            app.launch()
            reminder(app, captureName: "companion-reminder-offline-" + migration, update: "Using an older Companion?")
            app.terminate()
            app.launch()
            noReminder(app)
            app.terminate()
        }
    }

    func testUpgradeWaitsForSeparateUsageChoice() {
        let app = app(.windows75)
        // A saved stop receipt and continuous status polling prevent route
        // changes. Neither should prevent consent or the subsequent reminder.
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "saved77"
        app.launchEnvironment["STUDIO_USAGE_TEST_PORT"] = "65534"
        app.launch()
        declineBeforeReminder(app)
        reminder(app, captureName: "companion-reminder-after-usage")
        noReminder(app)
        silent(app)
    }

    private func declineBeforeReminder(_ app: XCUIApplication) {
        let decline = app.buttons["usage.invitation.decline"]
        XCTAssertTrue(decline.waitForExistence(timeout: 90))
        XCTAssertFalse(app.staticTexts["companion.reminder.title"].exists)
        if !decline.isHittable { app.scrollViews["usage.invitation.scroll"].swipeUp() }
        decline.tap()
    }

    func testPhoneUpgradeDefersFullscreenThenKeepsInlineCameraPlaying() throws {
        try cameraReminder(withConsent: false)
    }

    func testPhoneUsageChoicePrecedesReminderDuringInlineVideo() throws {
        try cameraReminder(withConsent: true)
    }

    private func cameraReminder(withConsent: Bool) throws {
        try XCTSkipUnless(phone, "The iPhone Printer tab hosts inline camera playback")
        let app = app(.mac31, printer: "phase3-idle")
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "saved77"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "phone-away-camera-h264"
        if withConsent { app.launchEnvironment["STUDIO_USAGE_TEST_PORT"] = "65534" }
        app.launch()
        func item(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
        func counters() throws -> [String: Any] {
            let receipt = try XCTUnwrap(item("controller.presentationFixture").value as? String)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(receipt.utf8)) as? [String: Any])
        }
        // A pending saved control protects launch until the fixture makes
        // its terminal receipt available during real fullscreen playback.
        let watch = item("device.camera.watchLive")
        XCTAssertTrue(watch.waitForExistence(timeout: 30))
        XCTAssertEqual(try counters()["camera_stop_reconciled"] as? Bool, false)
        XCTAssertTrue(watch.isHittable)
        watch.tap()
        XCTAssertTrue(item("device.camera.live").waitForExistence(timeout: 15))
        item("device.camera.fullScreen").tap()
        XCTAssertTrue(item("device.camera.fullScreen.image").waitForExistence(timeout: 10))
        let reconciled = NSPredicate(format: "value CONTAINS %@", "\"camera_stop_reconciled\":true")
        let receipt = item("controller.presentationFixture")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: reconciled, object: receipt)], timeout: 15), .completed)
        let frames = try XCTUnwrap(counters()["camera_frames"] as? Int)
        XCTAssertFalse(app.staticTexts["companion.reminder.title"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts["usage.invitation.title"].exists)
        item("device.camera.fullScreen.done").tap()
        if withConsent { declineBeforeReminder(app) }
        reminder(app, captureName: withConsent ? "companion-reminder-inline-after-usage" : "companion-reminder-inline-video")
        XCTAssertTrue(item("device.camera.live").waitForExistence(timeout: 8))
        let final = try counters()
        XCTAssertGreaterThan(try XCTUnwrap(final["camera_frames"] as? Int), frames)
        XCTAssertEqual(final["camera_starts"] as? Int, 1)
        XCTAssertEqual(final["camera_active_leases"] as? Int, 1)
        XCTAssertEqual(final["network_client_created"] as? Bool, false)
        for key in ["camera_releases", "camera_invalid_requests", "physical_submits", "synthetic_task_controls",
                    "synthetic_lamp_posts", "synthetic_motion_posts", "storage_mutation_requests"] {
            XCTAssertEqual(final[key] as? Int, 0, key)
        }
    }

    func testUpgradeDefersWhilePrintingPausedOrAwaitingReport() {
        for printer in ["phase3-remote-printing", "phase3-paused", "phone-awaiting-report"] {
            let app = app(.mac31, printer: printer)
            app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "upgrade"
            app.launch()
            noReminder(app)
            app.terminate()
            app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "phase3-idle"
            app.launch()
            reminder(app, captureName: "companion-reminder-deferred-" + printer)
            app.terminate()
        }
    }

    func testLegacyMacUpdateHasOneDismissalAcrossHostChanges() {
        let app = app(.mac30)
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "upgrade"
        app.launch()
        reminder(app, captureName: "companion-update-mac", update: "A Mac update is available")
        let receipt = app.descendants(matching: .any)["controller.presentationFixture"].firstMatch
        let original = app.launchEnvironment["STUDIO_UI_TEST_SESSION"]!
        XCTAssertTrue((receipt.value as? String)?.contains(original) == true)
        app.terminate()
        let replacement = UUID().uuidString
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ID"] = replacement
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_BUILD"] = Host.windows75.release.digest
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_VERSION"] = Host.windows75.release.version
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_DOWNLOAD"] = "windows"
        app.launch()
        silent(app)
        XCTAssertTrue((receipt.value as? String)?.contains(replacement) == true)
    }

    private func checkDownloads(_ app: XCUIApplication) {
        tap("companion.reminder.downloads", in: app)
        let receipt = app.descendants(matching: .any)["companion.download.testURL"].firstMatch
        XCTAssertTrue(receipt.waitForExistence(timeout: 10))
        XCTAssertEqual(receipt.value as? String, "Ready")
        XCTAssertEqual(app.staticTexts["companion.download.url"].label, "https://polyform.qa/slicer")
        XCTAssertTrue(app.buttons["companion.download.share"].isHittable)
        capture("companion-download", in: app)
        app.buttons["companion.download.copy"].tap()
        XCTAssertEqual(app.buttons["companion.download.copy"].label, "Link copied")
        app.descendants(matching: .any)["companion.download.open"].firstMatch.tap()
        let link = NSPredicate(format: "value == %@", "https://polyform.qa/slicer")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: link, object: receipt)], timeout: 8), .completed)
    }

    func testWindowsGetCompanionFromPrinterAndOpenOfficialInstructions() {
        let app = app(.windows75)
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "upgrade"
        app.launch()
        checkReminder(app, captureName: "companion-update-windows", update: "A Windows update is available")
        checkDownloads(app)
        app.buttons["companion.download.done"].tap()
        XCTAssertTrue(app.staticTexts["companion.download.url"].waitForNonExistence(timeout: 8))
        app.terminate()
        app.launch()
        silent(app)
    }

    func testBeta78DecisionsStillGetFinalNoticeOnce() {
        for migration in ["fresh78", "acknowledged78"] {
            let app = unpaired()
            app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = migration
            app.launch()
            reminder(app, captureName: "companion-reminder-" + migration)
            app.terminate()
            app.launch()
            noReminder(app)
            app.terminate()
        }
    }

    func testDirectWithoutCompanionCanOpenDownloadsAndInterruptedNoticeReturns() {
        let app = unpaired(printer: "phase3-idle")
        app.launch()
        checkReminder(app, captureName: "companion-reminder-direct", update: "Using an older Companion?")
        checkDownloads(app)
        app.terminate()
        app.launch()
        reminder(app, captureName: "companion-reminder-recovered")
        app.terminate()
        app.launch()
        noReminder(app)
    }

    func testPausedCompanionResumesReminderOnFreshIdleInSameLaunch() {
        let app = app(.windows76)
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "pauseThenIdle"
        app.launch()
        let receipt = app.descendants(matching: .any)["controller.presentationFixture"].firstMatch
        let paused = NSPredicate(format: "value CONTAINS %@", "\"reminder_state\":\"paused\"")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: paused, object: receipt)], timeout: 90), .completed)
        XCTAssertFalse(app.staticTexts["companion.reminder.title"].waitForExistence(timeout: 5))
        reminder(app, captureName: "companion-reminder-after-pause")
        XCTAssertTrue((receipt.value as? String)?.contains("\"reminder_state\":\"idle\"") == true)
        XCTAssertTrue((receipt.value as? String)?.contains("\"network_client_created\":false") == true)
    }

    func testOnlyMatchingInstallerCanInvite() {
        let app = app(.mac30)
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "upgrade"
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_DOWNLOAD"] = "windows"
        app.launch()
        checkReminder(app, captureName: "companion-reminder-unverified-installer",
                      update: "Using an older Companion?", installerResult: "unavailable")
        dismissReminder(app)
        silent(app)
    }

    func testClosedRouteFenceAllowsReminderWithoutInstallerClaim() {
        let app = app(.mac30)
        // The saved fixture keeps an active read on an otherwise eligible
        // older Mac. A matching installer is available if checked.
        app.launchEnvironment["STUDIO_UI_TEST_COMPANION_ROLLOUT"] = "saved"
        app.launch()
        checkReminder(app, captureName: "companion-reminder-route-busy",
                      update: "Using an older Companion?", installerResult: "ineligible")
        dismissReminder(app)
        silent(app)
    }

    func testProtectedSetupOrImportDefersInvitation() {
        let app = unpaired()
        app.launchEnvironment["STUDIO_UI_TEST_USAGE_PROTECTED"] = "1"
        app.launch()
        let dismiss = app.buttons[phone ? "setup.close" : "Cancel"].firstMatch
        XCTAssertTrue(dismiss.waitForExistence(timeout: 90))
        XCTAssertFalse(app.staticTexts["companion.reminder.title"].waitForExistence(timeout: 7))
        dismiss.tap()
        reminder(app, captureName: "companion-reminder-unpaired-after-setup")
    }

    func testUsageChoiceGoesFirstWithoutOptingIn() {
        let app = unpaired()
        app.launchEnvironment["STUDIO_USAGE_TEST_PORT"] = "65534"
        app.launch()
        declineBeforeReminder(app)
        reminder(app, captureName: "companion-reminder-unpaired-after-usage")
        app.terminate()
        app.launch()
        noReminder(app)
        XCTAssertFalse(app.staticTexts["usage.invitation.title"].exists)
    }

    func testReminderAtLargestText() {
        let app = unpaired()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        checkReminder(app, captureName: "companion-reminder-largest-text")
        let downloads = app.buttons["companion.reminder.downloads"]
        for _ in 0..<12 where !downloads.isHittable { app.scrollViews["companion.reminder.scroll"].swipeUp() }
        XCTAssertTrue(downloads.isHittable)
        XCTAssertGreaterThanOrEqual(downloads.frame.height, 44)
        capture("companion-reminder-largest-text-actions", in: app)
        dismissReminder(app)
    }
}
#endif
