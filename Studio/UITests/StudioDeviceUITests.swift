import UIKit
import XCTest

@MainActor final class StudioDeviceUITests: XCTestCase {
    /// These drive the Mac controller's prepared-review print flow (frozen
    /// choices, final authorization). Since the redesign, Print opens the
    /// Print sheet (direct home-network print or the Mac route), and nothing
    /// in Prepare opens that review any more, so they can't reach their
    /// subject. The Print sheet's safety rules are covered by
    /// StudioLANPrintTests, StudioRemotePrintTests and StudioLANRecoveryTests.
    private static let supersededPrintReview: Set<String> = [
        "testLostPrintReviewDoesNotRetryOnReentryOrAuthorizePrinting",
        "testMissingPrinterObservationDoesNotHideExactlyBoundReview",
        "testReplacementPreparationCannotPresentOldSameBytesReviewAsCurrent",
        "testBackgroundDuringPreparationDoesNotUploadOrPrepareAgain",
        "testUnknownPrintOffersImmediateSameJobStatusWithoutReplay",
        "testChangeProjectSetupReturnsToPrepareWithoutChangingPreparedReviewOrSubmittingPrint",
        "testSingleFinalPrintDuringStatusCheckConsumesFrozenChoicesOnce",
        "testExpiredFrozenChoicesRequireExplicitRefreshWithoutAutomaticPreparation",
        "testKnownSessionChangeRetiresFrozenChoicesWithoutSendingOrRefreshingThem",
        "testLostFinalAuthorizationShowsOutcomeAndDoesNotRearmPrint",
        "testNativePaintedPackagePreparesAfterExplicitTowerSettingEditWithoutPhysicalSubmission",
        "testNativeSlicePrepareBackgroundReviewAndPrintCheckUseOnePackageAndNeverSubmitPhysicalPrint"]

    override func setUp() async throws {
        if Self.supersededPrintReview.contains(where: { name.contains($0) }) {
            throw XCTSkip("Superseded: Print opens the Print sheet, not the Mac controller's prepared review.")
        }

    }

    func testSyntheticDeviceLampOnOffUsesOneRequestEachAndRestoresReportedState() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator lamp UI coverage only; no physical lamp input is authorized.")
        #else
        runSyntheticLampCycle(lostReply: false)
        #endif
    }

    func testSyntheticDeviceLampLostReplyUsesSameJobGETWithoutResending() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator lamp UI recovery only; no physical lamp input is authorized.")
        #else
        runSyntheticLampCycle(lostReply: true)
        #endif
    }

    func testSyntheticDeviceLampRemainsUsableAtLargestTextSize() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator accessibility coverage only; no physical lamp input is authorized.")
        #else
        runSyntheticLampCycle(lostReply: false, largestText: true)
        #endif
    }

    private func runSyntheticLampCycle(lostReply: Bool, largestText: Bool = false) {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        // Mac route only: with a home-network printer connected, Device shows
        // the iPad's own controls (controls.light.toggle) instead of the Mac's.
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "lamp-controls-offline"
        app.launchEnvironment["STUDIO_UI_TEST_LAMP_LOST_REPLY"] = lostReply ? "1" : "0"
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        XCTAssertFalse(app.switches["device.lamp.toggle"].exists, "The fixture does not connect or expose lamp actions automatically")
        let connect = app.buttons["device.connection.open"]
        waitEnabled(connect); connect.tap() // Connects only to the explicit in-memory fixture API.
        let route = app.staticTexts["device.connection.status"]
        let connected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", "Connected"), object: route)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 20), .completed)
        let fansTab = app.buttons["controls.tab.fans"]
        revealSyntheticLampElement(fansTab, in: app); waitEnabled(fansTab); fansTab.tap()
        // Redesign: one switch (device.lamp.toggle) replaces On / Off and the state label.
        let lamp = app.switches["device.lamp.toggle"]
        let on = lamp, off = lamp
        waitEnabled(on)
        if largestText {
            guard revealLargestTextLampSwitch(on, in: app) != nil else { return }
        } else {
            revealSyntheticLampElement(on, in: app)
        }
        waitSyntheticLampState("Off", in: app)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Light state from your computer")).firstMatch.exists,
                      "The UI describes reported state, not physical illumination")
        let prefix = largestText ? "synthetic-lamp-largest-text" : (lostReply ? "synthetic-lamp-recovery" : "synthetic-lamp")
        capture(prefix + "-01-initial-off", in: app)
        // The system switch: iOS 26 draws it 28 pt tall and gives it its own touch slop.
        XCTAssertGreaterThanOrEqual(lamp.frame.height, 28)
        XCTAssertTrue(app.frame.insetBy(dx: -1, dy: -1).contains(lamp.frame))

        if largestText {
            guard tapLargestTextLampSwitch(on, in: app, name: "on") else { return }
        } else { on.tap() }
        // A lost response may be reconciled by the unchanged foreground
        // observer. Waiting never issues another On or any explicit retry.
        waitSyntheticLampState("On", in: app)
        waitEnabled(off)
        capture(prefix + "-02-reported-on", in: app)
        let first = syntheticLampEvidence(in: app)
        XCTAssertEqual(first["synthetic_lamp_posts"] as? Int, 1)
        XCTAssertEqual(first["synthetic_lamp_desired_states"] as? [String], ["on"])
        let requestIDs = first["synthetic_lamp_request_ids"] as? [String] ?? []
        XCTAssertEqual(requestIDs.count, 1)
        XCTAssertNotNil(requestIDs.first.flatMap(UUID.init(uuidString:)))
        XCTAssertEqual(first["lamp_pending_request_id"] as? String, "none")
        XCTAssertEqual(first["lamp_last_job_id"] as? String, requestIDs.first)
        XCTAssertEqual(first["lamp_last_job_state"] as? String, "succeeded")
        let reads = first["synthetic_lamp_job_reads"] as? [String] ?? []
        XCTAssertEqual(first["synthetic_lamp_lost_replies"] as? Int, lostReply ? 1 : 0)
        if lostReply {
            XCTAssertFalse(reads.isEmpty, "Lost POST reply must recover through an actual same-UUID GET")
            XCTAssertTrue(reads.allSatisfy { $0 == requestIDs.first })
        } else { XCTAssertTrue(reads.isEmpty) }

        // Fans & speed is a popover since the control card redesign; reading
        // the evidence in Printer details closed it. Open it again.
        if !lamp.waitForExistence(timeout: 2) {
            revealSyntheticLampElement(fansTab, in: app); waitEnabled(fansTab); fansTab.tap()
        }
        if largestText {
            waitEnabled(off)
            guard tapLargestTextLampSwitch(off, in: app, name: "off") else { return }
        } else {
            revealSyntheticLampElement(off, in: app)
            waitEnabled(off); off.tap()
        }
        waitSyntheticLampState("Off", in: app)
        waitEnabled(on)
        capture(prefix + "-03-restored-reported-off", in: app)
        let final = syntheticLampEvidence(in: app)
        XCTAssertEqual(final["synthetic_lamp_posts"] as? Int, 2)
        XCTAssertEqual(final["synthetic_lamp_desired_states"] as? [String], ["on", "off"])
        let finalIDs = final["synthetic_lamp_request_ids"] as? [String] ?? []
        XCTAssertEqual(finalIDs.count, 2); XCTAssertEqual(Set(finalIDs).count, 2)
        XCTAssertEqual(finalIDs.first, requestIDs.first)
        XCTAssertEqual(final["synthetic_lamp_state"] as? String, "off")
        XCTAssertEqual(final["lamp_pending_request_id"] as? String, "none")
        XCTAssertEqual(final["lamp_last_job_id"] as? String, finalIDs.last)
        XCTAssertEqual(final["lamp_last_job_state"] as? String, "succeeded")
        let finalReads = final["synthetic_lamp_job_reads"] as? [String] ?? []
        XCTAssertEqual(Array(finalReads.prefix(reads.count)), reads)
        if lostReply {
            XCTAssertGreaterThanOrEqual(finalReads.count, reads.count)
            XCTAssertTrue(finalReads.allSatisfy { $0 == requestIDs.first },
                          "Recovery may poll the original On UUID only; the explicit Off needs no reconciliation")
        } else { XCTAssertTrue(finalReads.isEmpty) }
    }

    /// The largest-text simulator switch has an invalid AX activation point.
    /// Inspect its actual frame without asking isHittable; this is touch coverage,
    /// not a claim that VoiceOver or accessibility activation has been qualified.
    private func revealLargestTextLampSwitch(_ lamp: XCUIElement, in app: XCUIApplication) -> CGRect? {
        let scroll = app.scrollViews["device.workspace"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 10))
        for _ in 0..<8 {
            let viewport = scroll.frame.intersection(app.frame)
            if lamp.exists {
                let frame = lamp.frame
                let clearance = CGRect(x: frame.minX, y: frame.midY - max(44, frame.height) / 2,
                                       width: frame.width, height: max(44, frame.height))
                if frame.width >= 44, frame.height >= 28,
                   viewport.contains(frame), viewport.contains(clearance) {
                    XCTAssertTrue(lamp.isEnabled)
                    XCTAssertTrue(app.frame.contains(frame))
                    XCTAssertGreaterThanOrEqual(clearance.height, 44)
                    return frame
                }
                if frame.midY < viewport.minY + 22 { scroll.swipeDown(velocity: .slow) }
                else { scroll.swipeUp(velocity: .slow) }
            } else { scroll.swipeUp(velocity: .slow) }
        }
        XCTFail("The largest-text lamp switch must be visible, at least 44 pt wide and 28 pt drawn height, with a clear 44 pt touch envelope")
        return nil
    }

    private func tapLargestTextLampSwitch(_ lamp: XCUIElement, in app: XCUIApplication, name: String) -> Bool {
        guard let frame = revealLargestTextLampSwitch(lamp, in: app) else { return false }
        // Use the measured switch centre, never a guessed screen point or a model/API call.
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let receipt: [String: Any] = [
            "input_method": "touch at measured switch centre", "accessibility_activation_qualified": false,
            "switch_frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height],
            "touch_clearance_height": max(44, frame.height), "tap": ["x": point.x, "y": point.y]]
        let evidence = XCTAttachment(data: try! JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]),
                                     uniformTypeIdentifier: "public.json")
        evidence.name = "synthetic-lamp-largest-text-touch-" + name
        evidence.lifetime = .keepAlways; add(evidence)
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x - app.frame.minX, dy: point.y - app.frame.minY)).tap()
        return true
    }

    private func waitSyntheticLampState(_ state: String, in app: XCUIApplication) {
        let observed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value == %@", state == "On" ? "1" : "0"),
                                                object: app.switches["device.lamp.toggle"])
        XCTAssertEqual(XCTWaiter.wait(for: [observed], timeout: 30), .completed)
    }

    private func syntheticLampEvidence(in app: XCUIApplication) -> [String: Any] {
        // Fans & speed is a popover (a sheet at large text): close it before using the page behind it.
        let closeControls = app.buttons["controls.details.done"]
        if closeControls.exists && closeControls.isHittable { closeControls.tap() }
        revealSyntheticLampElement(app.buttons["device.details.open"], in: app, towardTop: true)
        openPrintConnection(in: app)
        XCTAssertTrue(app.staticTexts["controller.presentationFixture"].waitForExistence(timeout: 10))
        let fields = fixtureFields(in: app)
        XCTAssertEqual(fields["fixture"] as? String, "lamp-controls-offline")
        XCTAssertEqual(fields["client_creations"] as? Int, 1)
        XCTAssertEqual(fields["network_client_created"] as? Bool, false)
        XCTAssertEqual(fields["owner_authorization_provided"] as? Bool, false)
        for key in ["physical_submits", "synthetic_task_controls", "authorization_checks", "metadata_uploads",
                    "preparation_submits", "metadata_review_creates", "unsupported_calls"] {
            XCTAssertEqual(fields[key] as? Int, 0, "The isolated lamp flow must not invoke another operation: " + key)
        }
        XCTAssertEqual(fields["credentials"] as? String, "memory-only")
        XCTAssertEqual(fields["persistence"] as? String, "memory-only")
        let evidence = try! JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys])
        let receipt = XCTAttachment(data: evidence, uniformTypeIdentifier: "public.json")
        receipt.name = "synthetic-lamp-no-hardware-post-count-\(fields["synthetic_lamp_posts"] as? Int ?? -1)"
        receipt.lifetime = .keepAlways; add(receipt)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["device.details.open"].waitForExistence(timeout: 10))
        return fields
    }

    private func revealSyntheticLampElement(_ element: XCUIElement, in app: XCUIApplication, towardTop: Bool = false) {
        // The Device page's own scroll region (Prepare's sidebar stays mounted, hidden, behind it).
        let scroll = app.scrollViews["device.workspace"].exists ? app.scrollViews["device.workspace"] : app.scrollViews.firstMatch
        for _ in 0..<8 {
            let viewport = scroll.frame.intersection(app.frame)
            if element.exists && element.isHittable && element.frame.minY >= viewport.minY && element.frame.maxY <= viewport.maxY { return }
            // Fixed chrome above the scroll region (the printer bar's details button).
            if element.exists && element.isHittable && !scroll.frame.intersects(element.frame) { return }
            if towardTop { scroll.swipeDown(velocity: .slow) } else { scroll.swipeUp(velocity: .slow) }
        }
        XCTFail("The synthetic lamp control could not be revealed: " + element.description)
    }

    func testMQTTAwayPausedStopRechecksCancelsAndConfirmsOnce() throws {
        #if targetEnvironment(simulator)
        let app = launch(deviceFixture: "stop-away-paused", layout: "2")
        addTeardownBlock { @MainActor in app.terminate() }
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        let evidence = app.staticTexts["device.stop.evidence"]
        let stop = app.buttons["device.job.stop"], confirm = app.buttons["device.job.confirmStop"]
        waitEnabled(app.buttons["device.job.resume"], timeout: 15)
        waitEnabled(stop, timeout: 15)
        XCTAssertTrue(evidence.waitForExistence(timeout: 5))
        XCTAssertEqual(evidence.value as? String, "away;PAUSE;reads=1;commands=0")
        capture("mqtt-away-01-paused-at-zero", in: app)
        stop.tap(); waitEnabled(confirm, timeout: 5)
        capture("mqtt-away-02-confirm-stop", in: app)
        app.buttons["device.job.cancelStop"].tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        XCTAssertTrue((evidence.value as? String)?.hasSuffix("commands=0") == true)
        stop.tap(); waitEnabled(confirm, timeout: 5); confirm.tap()
        expectation(for: NSPredicate(format: "value BEGINSWITH 'away;stopped;' AND value ENDSWITH 'commands=1'"), evaluatedWith: evidence)
        waitForExpectations(timeout: 10)
        XCTAssertFalse(app.buttons["device.job.resume"].exists)
        XCTAssertFalse(stop.exists)
        let headline = app.staticTexts["device.job.state"]
        let last = app.descendants(matching: .any)["device.idle.lastPrint"].firstMatch
        XCTAssertTrue(headline.waitForExistence(timeout: 5))
        XCTAssertEqual(headline.label, "Stopped")
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        XCTAssertTrue(last.label.contains("Synthetic bracket") && last.label.contains("Stopped"), last.label)
        XCTAssertFalse(last.label.localizedCaseInsensitiveContains("failed"))
        capture("mqtt-away-03-stopped", in: app)
        #else
        throw XCTSkip("Synthetic MQTT fixtures require a simulator.")
        #endif
    }

    func testNativeTaskControlsPauseResumeAndConfirmedStopUseOneTaskWithoutPhysicalOperations() {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "task-controls"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "task-controls-offline"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        // Same initial event-routing setup as launch() and StudioKeyboardTests.
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        let connect = app.buttons["device.connection.open"]; waitEnabled(connect); connect.tap()
        let pause = app.buttons["device.job.pause"]; waitEnabled(pause)
        capture("task-controls-01-printing", in: app)
        pause.tap()
        let resume = app.buttons["device.job.resume"]; waitEnabled(resume)
        XCTAssertEqual(app.staticTexts["device.job.state"].label, "Paused")
        capture("task-controls-02-paused", in: app)
        resume.tap(); waitEnabled(pause)
        XCTAssertEqual(app.staticTexts["device.job.state"].label, "Printing")
        let stop = app.buttons["device.job.stop"]; waitEnabled(stop); stop.tap()
        let confirm = app.buttons["device.job.confirmStop"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10)); capture("task-controls-03-stop-confirmation", in: app)
        let keepPrinting = app.buttons["device.job.cancelStop"]
        XCTAssertTrue(keepPrinting.exists); keepPrinting.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["device.job.state"].label, "Printing")
        stop.tap(); XCTAssertTrue(confirm.waitForExistence(timeout: 10)); confirm.tap()
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Stopped"), object: app.staticTexts["device.job.state"])
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 15), .completed)
        XCTAssertFalse(app.buttons["device.job.pause"].exists); XCTAssertFalse(app.buttons["device.job.resume"].exists)
        capture("task-controls-04-stopped", in: app)
        openPrintConnection(in: app)
        XCTAssertTrue(app.staticTexts["controller.presentationFixture"].waitForExistence(timeout: 10))
        let fields = fixtureFields(in: app)
        XCTAssertEqual(fields["synthetic_task_controls"] as? Int, 3)
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
        XCTAssertEqual(fields["network_client_created"] as? Bool, false)
    }

    func testControllerOnlyTaskControlsWorkWithoutAnyLANFixture() {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "task-controls-offline"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        // Same initial event-routing setup as launch() and StudioKeyboardTests.
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        let connect = app.buttons["device.connection.open"]; waitEnabled(connect); connect.tap()
        let connectionStatus = app.staticTexts["device.connection.status"]
        let connected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", "Connected"), object: connectionStatus)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 10), .completed)
        // The header keeps Connect Mac visible until the paired transport is fresh.
        XCTAssertTrue(app.buttons["device.connection.open"].waitForNonExistence(timeout: 10),
                      "The paired Mac must finish connecting; local telemetry alone is not enough")
        XCTAssertEqual(connectionStatus.label, "Connected")
        capture("controller-only-after-connect", in: app)
        let pause = app.buttons["device.job.pause"]; waitEnabled(pause)
        capture("controller-only-task-01-printing", in: app)
        pause.tap()
        let resume = app.buttons["device.job.resume"]; waitEnabled(resume)
        XCTAssertEqual(app.staticTexts["device.controllerPrint.state"].label, "Paused")
        capture("controller-only-task-02-paused", in: app)
        resume.tap(); waitEnabled(pause)
        XCTAssertEqual(app.staticTexts["device.controllerPrint.state"].label, "Printing")
        let stop = app.buttons["device.job.stop"]; waitEnabled(stop); stop.tap()
        let confirm = app.buttons["device.job.confirmStop"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10)); capture("controller-only-task-03-stop-confirmation", in: app)
        let keepPrinting = app.buttons["device.job.cancelStop"]
        XCTAssertTrue(keepPrinting.exists); keepPrinting.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["device.controllerPrint.state"].label, "Printing")
        stop.tap(); XCTAssertTrue(confirm.waitForExistence(timeout: 10)); confirm.tap()
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Stopped"), object: app.staticTexts["device.controllerPrint.state"])
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 15), .completed)
        XCTAssertFalse(app.buttons["device.job.pause"].exists); XCTAssertFalse(app.buttons["device.job.resume"].exists)
        capture("controller-only-task-04-stopped", in: app)
        openPrintConnection(in: app)
        XCTAssertTrue(app.staticTexts["controller.presentationFixture"].waitForExistence(timeout: 10))
        let fields = fixtureFields(in: app)
        XCTAssertEqual(fields["synthetic_task_controls"] as? Int, 3)
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
        XCTAssertEqual(fields["network_client_created"] as? Bool, false)
    }

    // Retained as a separate regression: Escape currently fails in this
    // simulator. Passing the touch flow must not claim keyboard acceptance.
    func testTaskControlStopConfirmationEscapeKeepsTaskActive() {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "task-controls"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "task-controls-offline"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        let connect = app.buttons["device.connection.open"]; waitEnabled(connect); connect.tap()
        let stop = app.buttons["device.job.stop"]; waitEnabled(stop); stop.tap()
        let confirm = app.buttons["device.job.confirmStop"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        // XCUITest's bare Escape doesn't reach apps on the iOS 27 simulator
        // (report-M); ⌘ keys do. The owner checks Escape on the iPad.
        XCTExpectFailure("Bare Escape doesn't reach apps on the iOS 27 simulator", options: Self.nonStrict) {
            XCTAssertTrue(confirm.waitForNonExistence(timeout: 3))
        }
        XCTAssertTrue(stop.isEnabled, "Task expiry cannot count as Escape dismissal.")
        openPrintConnection(in: app)
        XCTAssertTrue(app.staticTexts["controller.presentationFixture"].waitForExistence(timeout: 10))
        XCTAssertEqual(fixtureFields(in: app)["synthetic_task_controls"] as? Int, 0)
    }

    func testPrintPanelUsesMatchingFreshLANStateAndRetiresItWithoutChangingCommandAuthority() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "monitoring-expiring"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "native-package-workflow-no-owner"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        let workspaceDevice = app.buttons["workspace.device"]
        XCTAssertTrue(workspaceDevice.waitForExistence(timeout: 120))
        let liveBadge = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "printer online"), object: workspaceDevice)
        XCTAssertEqual(XCTWaiter.wait(for: [liveBadge], timeout: 20), .completed, "The real workspace tab exposes its current live value")
        workspaceDevice.tap(); waitSelected("device", in: app)
        waitEnabled(app.buttons["device.connection.open"]); app.buttons["device.connection.open"].tap()
        let connectionStatus = app.staticTexts["device.connection.status"]
        let connected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", "Connected"), object: connectionStatus)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 20), .completed)
        // The header keeps Connect Mac visible until the paired transport is fresh.
        XCTAssertTrue(app.buttons["device.connection.open"].waitForNonExistence(timeout: 20),
                      "The paired Mac must finish connecting; local telemetry alone is not enough")
        XCTAssertEqual(connectionStatus.label, "Connected")
        // This is a status/freshness contract; no package is needed to show
        // the printer summary. Avoid an unrelated slice round trip consuming
        // the single report's real 30-second lifetime before observing it.
        // Independent real-package journeys cover preparation/authorization.
        openPrintConnection(in: app)
        let state = app.descendants(matching: .any)["controller.reportedPrinterState"].firstMatch
        XCTAssertTrue(state.waitForExistence(timeout: 10))
        XCTAssertEqual(state.value as? String, "Printing")
        let warning = app.staticTexts["controller.activeJobWarning"]
        XCTAssertTrue(warning.waitForExistence(timeout: 3))
        XCTAssertEqual(warning.label, "The printer is busy with another job.")
        XCTAssertFalse(app.buttons["controller.confirmation.print"].exists)
        let before = fixtureFields(in: app)
        let untouchedCounters = ["metadata_uploads", "preparation_submits", "metadata_review_creates", "metadata_review_reads",
                               "authorization_checks", "physical_submits", "unsupported_calls", "synthetic_task_controls", "synthetic_lamp_posts"]
        for key in untouchedCounters { XCTAssertEqual(before[key] as? Int, 0, key) }
        capture("print-status-01-matching-current-LAN-observation", in: app)
        // This transport sends ONE synthetic report. Neither periodic Connect
        // polling nor rendering may keep its LAN state alive indefinitely.
        let expired = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Not reported"), object: state)
        XCTAssertEqual(XCTWaiter.wait(for: [expired], timeout: 35), .completed)
        XCTAssertTrue(warning.waitForNonExistence(timeout: 3))
        XCTAssertFalse(app.buttons["controller.confirmation.print"].exists)
        revealWorkflowButton("controller.technicalDetails", in: app).tap()
        XCTAssertNotEqual(app.staticTexts["controller.printerStateSource"].label, "From local printer connection")
        let fields = fixtureFields(in: app)
        for key in untouchedCounters {
            XCTAssertEqual(fields[key] as? Int, 0, key)
            XCTAssertEqual(fields[key] as? Int, before[key] as? Int, key)
        }
        XCTAssertEqual(fields["network_client_created"] as? Bool, false)
        XCTAssertEqual(fields["owner_authorization_provided"] as? Bool, false)
        capture("print-status-02-expired-LAN-observation-no-command", in: app)
    }

    func testUnqualifiedPrimeTowerPackageFailsInsidePrintWorkflowWithoutSubmittingPreparation() throws {
        // Current packages include prime-tower geometry. Print plate now opens
        // the local Print sheet. Package model and Print sheet tests cover those paths.
        throw XCTSkip("Prime-tower packages are supported; this guarded-panel refusal no longer applies.")
    }
    func testNativePaintedPackagePreparesAfterExplicitTowerSettingEditWithoutPhysicalSubmission() {
        continueAfterFailure = false
        let app=XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"]=UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"]="monitoring"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"]="native-package-workflow-no-owner"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout:120))
        app.buttons["workspace.device"].tap(); waitSelected("device",in:app)
        waitEnabled(app.buttons["device.connection.open"]); app.buttons["device.connection.open"].tap()
        let connectionStatus = app.staticTexts["device.connection.status"]
        let connected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", "Connected"), object: connectionStatus)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 20), .completed)
        // The header keeps Connect Mac visible until the paired transport is fresh.
        XCTAssertTrue(app.buttons["device.connection.open"].waitForNonExistence(timeout: 20),
                      "The paired Mac must finish connecting; local telemetry alone is not enough")
        XCTAssertEqual(connectionStatus.label, "Connected")
        app.buttons["workspace.prepare"].tap(); waitSelected("prepare",in:app)
        app.buttons["document.actions"].tap(); XCTAssertTrue(app.buttons["Open sample project"].waitForExistence(timeout:10))
        app.buttons["Open sample project"].tap(); waitEnabled(app.buttons["slice.plate"])
        // Edit the real source-backed setting through the ordinary native UI.
        // The tower remains a separately unqualified package feature; this
        // positive paint test deliberately disables it, never bypassing it.
        waitEnabled(app.buttons["process.options"]); app.openAllSettingsSearch()
        let search = app.textFields["settings.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10)); search.tap()
        search.typeText("enable_prime_tower\n")
        let tower = app.switches["settings.enable_prime_tower"]
        XCTAssertTrue(tower.waitForExistence(timeout: 10)); XCTAssertEqual(tower.value as? String, "1")
        // As with Preview Travel, SwiftUI exposes a containing switch whose
        // center can be outside the visible native thumb. Tap that descendant.
        let nativeTower = tower.switches.firstMatch
        XCTAssertTrue(nativeTower.waitForExistence(timeout: 5))
        XCTAssertTrue(nativeTower.isEnabled && nativeTower.isHittable)
        XCTAssertTrue(tower.frame.insetBy(dx: -2, dy: -2).contains(nativeTower.frame),
                      "The chosen native switch must belong to the actual prime-tower setting")
        capture("native-workflow-painted-tower-before-native-tap", in: app)
        nativeTower.tap() // Exactly one ordinary native toggle action; no fallback or retry.
        let off = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "0"), object: tower)
        let turnedOff = XCTWaiter.wait(for: [off], timeout: 5)
        capture("native-workflow-painted-tower-after-native-tap", in: app)
        XCTAssertEqual(turnedOff, .completed, "The actual source-backed prime-tower setting must turn Off")
        XCTAssertEqual(tower.value as? String, "0")
        let apply = app.buttons["settings.apply"]; waitEnabled(apply); apply.tap()
        let committed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "No changes"),
                                                 object: app.staticTexts["settings.draft-status"])
        XCTAssertEqual(XCTWaiter.wait(for: [committed], timeout: 30), .completed)
        XCTAssertEqual(tower.value as? String, "0", "Apply must retain the explicit Off value")
        capture("native-workflow-painted-setting-tower-disabled", in: app)
        app.buttons["settings.close"].tap(); waitEnabled(app.buttons["slice.plate"])
        // Reopen the ordinary editor to prove this is committed project state,
        // not just a changed switch or an uncommitted local draft.
        waitEnabled(app.buttons["process.options"]); app.openAllSettingsSearch()
        XCTAssertTrue(search.waitForExistence(timeout: 10)); search.tap()
        search.typeText("enable_prime_tower\n")
        XCTAssertTrue(tower.waitForExistence(timeout: 10))
        let reopenedOff = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "0"), object: tower)
        let retainedOff = XCTWaiter.wait(for: [reopenedOff], timeout: 5)
        capture("native-workflow-painted-tower-reopened-committed-off", in: app)
        XCTAssertEqual(retainedOff, .completed, "Reopening must read the actual committed Off setting")
        XCTAssertEqual(tower.value as? String, "0")
        XCTAssertEqual(app.staticTexts["settings.draft-status"].label, "No changes")
        XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
        app.buttons["settings.close"].tap(); waitEnabled(app.buttons["slice.plate"])
        app.buttons["slice.plate"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["preview.layer"].waitForExistence(timeout: 180))
        app.buttons["print.plate"].tap()
        waitFixtureField("preparation_submits", equals: 1, in: app, timeout: 90)
        waitFixtureField("metadata_review_creates", equals: 1, in: app, timeout: 30)
        waitEnabled(app.buttons["controller.confirmation.print"])
        let fields = fixtureFields(in: app)
        XCTAssertEqual(fields["metadata_uploads"] as? Int, 1)
        XCTAssertEqual(fields["preparation_submits"] as? Int, 1)
        XCTAssertEqual(fields["metadata_review_creates"] as? Int, 1)
        XCTAssertEqual(fields["authorization_checks"] as? Int, 0)
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
        XCTAssertFalse(app.staticTexts["controller.packagePreparationError"].exists)
        capture("native-workflow-painted-package-prepared-no-physical", in: app)
    }
    func testNativeSlicePrepareBackgroundReviewAndPrintCheckUseOnePackageAndNeverSubmitPhysicalPrint() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "monitoring"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "native-package-workflow-no-owner"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        waitEnabled(app.buttons["device.connection.open"]); app.buttons["device.connection.open"].tap()
        let connectionStatus = app.staticTexts["device.connection.status"]
        let connected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", "Connected"), object: connectionStatus)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 20), .completed)
        // The header keeps Connect Mac visible until the paired transport is fresh.
        XCTAssertTrue(app.buttons["device.connection.open"].waitForNonExistence(timeout: 20),
                      "The paired Mac must finish connecting; local telemetry alone is not enough")
        XCTAssertEqual(connectionStatus.label, "Connected")
        app.buttons["workspace.prepare"].tap(); waitSelected("prepare", in: app)
        waitEnabled(app.buttons["slice.plate"]); app.buttons["slice.plate"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["preview.layer"].waitForExistence(timeout:180))
        capture("native-workflow-01-local-slice", in:app)
        waitEnabled(app.buttons["print.plate"]); app.buttons["print.plate"].tap()
        XCTAssertTrue(app.staticTexts["controller.presentationFixture"].waitForExistence(timeout:10))
        XCTAssertFalse(app.textFields["controller.address"].exists)
        XCTAssertFalse(app.buttons["controller.preparePackage"].exists)
        XCTAssertEqual(app.descendants(matching: .any)["controller.projectTitle"].firstMatch.value as? String, "UI test cube")
        XCTAssertEqual(app.steppers.count, 0)
        waitFixtureField("preparation_submits", equals:1, in:app, timeout:60)
        waitFixtureField("metadata_review_creates", equals:1, in:app, timeout:30)
        let print = app.buttons["controller.confirmation.print"]
        waitEnabled(print)
        XCTAssertGreaterThanOrEqual(print.frame.height, 44)
        XCTAssertTrue(print.isHittable, "Review action stays visible without scrolling to a technical step")
        XCTAssertFalse(app.buttons["controller.prepareForPrinter"].isHittable)
        var prepared = fixtureFields(in: app)
        XCTAssertEqual(prepared["authorization_checks"] as? Int, 0)
        XCTAssertEqual(prepared["physical_submits"] as? Int, 0)
        capture("native-workflow-02-prepared",in:app)
        XCTAssertFalse(app.buttons["controller.print"].exists, "There is no intermediate Print popup step")
        XCTAssertTrue(app.descendants(matching: .any)["controller.printConfirmationSummary"].firstMatch.exists)
        app.buttons["Done"].tap() // Leave the review without consenting to Print.
        waitEnabled(app.buttons["print.plate"]); app.buttons["print.plate"].tap()
        waitEnabled(app.buttons["controller.confirmation.print"])
        XCTAssertEqual(fixtureFields(in: app)["metadata_review_creates"] as? Int, 1,
                       "Foreground sheet re-entry reuses the exact current review")
        app.buttons["Done"].tap()
        XCUIDevice.shared.press(.home); app.activate()
        XCTAssertTrue(app.buttons["print.plate"].waitForExistence(timeout:30)); app.buttons["print.plate"].tap()
        waitFixtureField("metadata_review_creates", equals: 2, in: app, timeout: 30)
        waitEnabled(app.buttons["controller.confirmation.print"])
        prepared = fixtureFields(in: app)
        XCTAssertEqual(prepared["metadata_uploads"] as? Int, 1)
        XCTAssertEqual(prepared["preparation_submits"] as? Int, 1)
        XCTAssertEqual(prepared["metadata_review_creates"] as? Int, 2,
                       "Backgrounding expires review permission; a new explicit entry refreshes choices without preparing again")
        XCTAssertEqual(prepared["authorization_checks"] as? Int, 0, "Cancelling a review does not authorize a print")
        capture("native-workflow-03-resumed-preparation",in:app)
        XCTAssertTrue(app.buttons["controller.confirmation.print"].waitForExistence(timeout:10))
        XCTAssertEqual(app.descendants(matching: .any)["controller.projectTitle"].firstMatch.value as? String, "UI test cube")
        capture("native-workflow-04-exact-print-confirmation",in:app)
        app.buttons["controller.confirmation.print"].tap()
        waitFixtureField("authorization_checks",equals:1,in:app,timeout:30)
        let fields=fixtureFields(in:app)
        XCTAssertEqual(fields["metadata_uploads"] as? Int,1)
        XCTAssertEqual(fields["preparation_submits"] as? Int,1)
        XCTAssertEqual(fields["physical_submits"] as? Int,0)
        XCTAssertEqual(fields["network_client_created"] as? Bool,false)
        XCTAssertEqual(fields["owner_authorization_provided"] as? Bool,false)
        XCTAssertEqual(fields["print_state"] as? String,"authorizationUnavailable")
        capture("native-workflow-05-owner-unavailable-no-print",in:app)
    }
    func testLostPrintReviewDoesNotRetryOnReentryOrAuthorizePrinting() {
        let app = launchGuidedReview(failure: "lost-review")
        waitFixtureField("metadata_review_creates", equals: 1, in: app, timeout: 90)
        XCTAssertTrue(app.descendants(matching: .any)["controller.printFlowStopped"].firstMatch.waitForExistence(timeout: 10))
        capture("guided-review-lost-response", in: app)
        app.buttons["Done"].tap()
        waitEnabled(app.buttons["print.plate"]); app.buttons["print.plate"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["controller.printFlowStopped"].firstMatch.waitForExistence(timeout: 10))
        var fields = fixtureFields(in: app)
        XCTAssertEqual(fields["metadata_review_creates"] as? Int, 1)
        XCTAssertEqual(fields["metadata_uploads"] as? Int, 1)
        XCTAssertEqual(fields["preparation_submits"] as? Int, 1)
        XCTAssertEqual(fields["authorization_checks"] as? Int, 0)
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
        XCTAssertFalse(app.buttons["controller.confirmation.print"].exists)
        let retry = app.buttons["controller.reviewPreparedPrint"]
        waitEnabled(retry); retry.tap() // A deliberate metadata retry, never a physical request.
        waitFixtureField("metadata_review_creates", equals: 2, in: app, timeout: 30)
        fields = fixtureFields(in: app)
        XCTAssertEqual(fields["metadata_uploads"] as? Int, 1)
        XCTAssertEqual(fields["preparation_submits"] as? Int, 1)
        XCTAssertEqual(fields["authorization_checks"] as? Int, 0)
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
        capture("guided-review-explicit-retry", in: app)
    }

    func testMissingPrinterObservationDoesNotHideExactlyBoundReview() {
        let app = launchGuidedReview(failure: "missing-printer-after-review")
        waitFixtureField("metadata_review_creates", equals: 1, in: app, timeout: 90)
        waitEnabled(app.buttons["controller.confirmation.print"])
        let refresh = app.buttons["controller.refresh"]
        waitEnabled(refresh); refresh.tap()
        let missing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.fixtureFields(in: app)["reported_printer_exists"] as? Bool == false
                && self.fixtureFields(in: app)["busy"] as? Bool == false
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [missing], timeout: 20), .completed)
        XCTAssertTrue(app.staticTexts["Review print choices"].exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "AMS-A / A1")).firstMatch.exists)
        XCTAssertFalse(app.buttons["Previous print review"].exists)
        waitEnabled(app.buttons["controller.confirmation.print"])
        let fields = fixtureFields(in: app)
        XCTAssertEqual(fields["metadata_review_creates"] as? Int, 1)
        XCTAssertEqual(fields["metadata_uploads"] as? Int, 1)
        XCTAssertEqual(fields["preparation_submits"] as? Int, 1)
        XCTAssertEqual(fields["authorization_checks"] as? Int, 0)
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
        capture("guided-review-missing-live-observation", in: app)
    }

    func testReplacementPreparationCannotPresentOldSameBytesReviewAsCurrent() {
        let app = launchGuidedReview(failure: "replacement-review-preflight")
        waitFixtureField("metadata_review_creates", equals: 1, in: app, timeout: 90)
        waitEnabled(app.buttons["controller.confirmation.print"])
        let originalChoices = frozenSummary(in: app)
        let technical = app.buttons["controller.technicalDetails"]
        revealWorkflowButton("controller.technicalDetails", in: app).tap()
        XCTAssertTrue(technical.exists)
        let replace = revealWorkflowButton("controller.prepareForPrinter", in: app)
        waitEnabled(replace); replace.tap()
        waitFixtureField("preparation_submits", equals: 2, in: app, timeout: 90)
        XCTAssertTrue(app.descendants(matching: .any)["controller.printFlowStopped"].firstMatch.waitForExistence(timeout: 20))
        let fields = fixtureFields(in: app)
        XCTAssertEqual(fields["metadata_uploads"] as? Int, 2)
        XCTAssertEqual(fields["metadata_review_creates"] as? Int, 1, "Failed preflight must not manufacture a replacement review")
        XCTAssertEqual(fields["authorization_checks"] as? Int, 0)
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
        XCTAssertFalse(app.buttons["controller.confirmation.print"].isEnabled)
        XCTAssertTrue(app.descendants(matching: .any)["controller.reviewRetired"].firstMatch.isHittable)
        XCTAssertEqual(frozenSummary(in: app), originalChoices,
                       "A replacement receipt retires the frozen choices without relabelling them as current")
        capture("guided-review-old-receipt-is-retired", in: app)
    }

    func testBackgroundDuringPreparationDoesNotUploadOrPrepareAgain() {
        let app = launchGuidedReview(failure: "delayed-preparation")
        waitFixtureField("preparation_submits", equals: 1, in: app, timeout: 90)
        XCTAssertEqual(fixtureFields(in: app)["metadata_review_creates"] as? Int, 0)
        capture("guided-review-preparation-in-progress", in: app)
        app.buttons["Done"].tap()
        XCUIDevice.shared.press(.home); app.activate()
        waitEnabled(app.buttons["print.plate"]); app.buttons["print.plate"].tap()
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.fixtureFields(in: app)["preparation_job_state"] as? String == "succeeded"
                && self.fixtureFields(in: app)["busy"] as? Bool == false
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 60), .completed)
        let fields = fixtureFields(in: app)
        XCTAssertEqual(fields["metadata_uploads"] as? Int, 1)
        XCTAssertEqual(fields["preparation_submits"] as? Int, 1)
        XCTAssertEqual(fields["authorization_checks"] as? Int, 0)
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
        XCTAssertGreaterThan(fields["preparation_job_reads"] as? Int ?? 0, 0)
        // Backgrounding intentionally retires an unfinished preparation's local
        // binding. Reopening must not infer reuse authority or prepare again.
        app.buttons["Done"].tap()
        waitEnabled(app.buttons["print.plate"]); app.buttons["print.plate"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["controller.printFlowStopped"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(fixtureFields(in: app)["metadata_review_creates"] as? Int, 0)
        XCTAssertEqual(fixtureFields(in: app)["preparation_submits"] as? Int, 1)
        let checkAgain = app.buttons["controller.prepareForPrinter"]
        XCTAssertEqual(checkAgain.label, "Check plate again")
        XCTAssertTrue(checkAgain.isHittable)
        capture("guided-review-recovered-preparation-needs-deliberate-check", in: app)
        checkAgain.tap()
        waitFixtureField("preparation_submits", equals: 2, in: app, timeout: 30)
        waitFixtureField("metadata_review_creates", equals: 1, in: app, timeout: 60)
        waitEnabled(app.buttons["controller.confirmation.print"])
        XCTAssertEqual(fixtureFields(in: app)["metadata_uploads"] as? Int, 2)
        XCTAssertEqual(fixtureFields(in: app)["physical_submits"] as? Int, 0)
        capture("guided-review-deliberate-replacement-ready", in: app)
    }

    func testUnknownPrintOffersImmediateSameJobStatusWithoutReplay() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "uncertain-print-offline"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        openPrintConnection(in: app)
        let check = app.buttons["controller.reconcile"]
        waitEnabled(check)
        XCTAssertEqual(check.label, "Check status")
        XCTAssertTrue(check.isHittable, "Recovery must be visible without scrolling")
        XCTAssertFalse(app.buttons["controller.changeProjectSetup"].exists, "Unknown outcomes keep the same-job recovery path")
        let outcome = app.descendants(matching: .any)["controller.printOutcome"].firstMatch
        XCTAssertTrue(outcome.isHittable)
        let before = fixtureFields(in: app)
        let request = before["original_request_id"] as? String
        XCTAssertNotNil(request); XCTAssertNotEqual(request, "none")
        XCTAssertEqual(before["uncertain_job_reads"] as? [String], [])
        XCTAssertEqual(before["attempt_unchanged"] as? Bool, true)
        XCTAssertEqual(before["persisted_attempt_unchanged"] as? Bool, true)
        check.tap()
        let read = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (self.fixtureFields(in: app)["uncertain_job_reads"] as? [String]) == [request!]
                && self.fixtureFields(in: app)["busy"] as? Bool == false
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [read], timeout: 10), .completed)
        let after = fixtureFields(in: app)
        for key in ["attempt_unchanged", "persisted_attempt_unchanged", "review_body_unchanged"] {
            XCTAssertEqual(after[key] as? Bool, true, key)
        }
        for key in ["metadata_uploads", "preparation_submits", "metadata_review_creates", "authorization_checks", "physical_submits", "unsupported_calls"] {
            XCTAssertEqual(after[key] as? Int, 0, key)
        }
        XCTAssertEqual(after["print_state"] as? String, "uncertain")
        XCTAssertFalse(app.buttons["controller.confirmation.print"].exists)
        XCTAssertFalse(app.buttons["controller.prepareForPrinter"].exists)
        XCTAssertFalse(app.buttons["controller.changeProjectSetup"].exists)
        XCTAssertTrue(outcome.isHittable)
        capture("unknown-print-same-job-check-no-replay", in: app)
    }

    private func openPrintConnection(in app: XCUIApplication) {
        let details = app.buttons["device.details.open"]
        XCTAssertTrue(details.waitForExistence(timeout: 10)); details.tap()
        XCTAssertTrue(app.navigationBars["Printer details"].waitForExistence(timeout: 10))
        // The earlier Mac print panel has a row in Printer details for screen tests only.
        let settings = app.buttons["device.details.printConnectionSettings"]
        let form = app.collectionViews.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 5))
        func visibleFormBounds() -> CGRect {
            let bounds = form.frame.intersection(app.frame)
            let top = max(bounds.minY, app.navigationBars["Printer details"].frame.maxY)
            return CGRect(x: bounds.minX, y: top, width: bounds.width,
                          height: max(0, bounds.maxY - top))
        }
        // Larger text naturally puts Connection below the reported-printer
        // sections. Reveal the actual row; do not assume lazy cells exist yet.
        // Exclude the real navigation bar, not an arbitrary bottom inset: the
        // final row legitimately rests near the bottom of this scrollable form.
        for _ in 0..<10 {
            let viewport = visibleFormBounds()
            if settings.exists && settings.isHittable && viewport.contains(settings.frame) { break }
            form.swipeUp(velocity: .slow)
        }
        capture("printer-details-connection-action-revealed", in: app)
        XCTAssertTrue(settings.exists && settings.isHittable)
        XCTAssertTrue(visibleFormBounds().contains(settings.frame))
        settings.tap()
        XCTAssertTrue(app.buttons["device.details.close"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["Manual computer pairing"].waitForExistence(timeout: 10))
    }

    private func launchGuidedReview(failure: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "native-package-workflow-no-owner"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_WORKFLOW_FAILURE"] = failure
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        waitEnabled(app.buttons["device.connection.open"]); app.buttons["device.connection.open"].tap()
        let connectionStatus = app.staticTexts["device.connection.status"]
        let connected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", "Connected"), object: connectionStatus)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 20), .completed)
        // The header keeps Connect Mac visible until the paired transport is fresh.
        XCTAssertTrue(app.buttons["device.connection.open"].waitForNonExistence(timeout: 20),
                      "The paired Mac must finish connecting; local telemetry alone is not enough")
        XCTAssertEqual(connectionStatus.label, "Connected")
        app.buttons["workspace.prepare"].tap(); waitSelected("prepare", in: app)
        waitEnabled(app.buttons["slice.plate"]); app.buttons["slice.plate"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["preview.layer"].waitForExistence(timeout: 180))
        waitEnabled(app.buttons["print.plate"]); app.buttons["print.plate"].tap()
        XCTAssertTrue(app.staticTexts["controller.presentationFixture"].waitForExistence(timeout: 10))
        XCTAssertEqual(fixtureFields(in: app)["network_client_created"] as? Bool, false)
        return app
    }

    private func frozenSummary(in app: XCUIApplication) -> String {
        let summary = app.descendants(matching: .any)["controller.printConfirmationSummary"].firstMatch
        let form = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        // Technical details can scroll this lazy header out of the hierarchy.
        // Bring the same visible saved review back before comparing its identity.
        for _ in 0..<8 where !summary.exists { form.swipeDown(velocity: .slow) }
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        let value = summary.value as? String ?? ""
        XCTAssertFalse(value.isEmpty, "The isolated fixture exposes the actual frozen choices for comparison")
        return value
    }

    func testChangeProjectSetupReturnsToPrepareWithoutChangingPreparedReviewOrSubmittingPrint() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The isolated native preparation fixture is simulator only.")
        #else
        let app = launchGuidedReview(failure: "")
        let print = app.buttons["controller.confirmation.print"]
        waitEnabled(print)
        let beforeText = frozenSummary(in: app)
        let before = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(beforeText.utf8)) as? [String: Any])
        let beforeFields = fixtureFields(in: app)
        XCTAssertEqual(before["project_title"] as? String, "UI test cube")
        let choices = try XCTUnwrap(before["summary"] as? [[String: String]])
        for (label, value) in [("Printer", "Synthetic UI printer"), ("Plate", "1"),
                               ("AMS slot", "AMS-A / A1"), ("Nozzle", "Right · Standard · 0.4 mm"),
                               ("Timelapse", "Off")] {
            XCTAssertEqual(choices.filter { $0["label"] == label }.map { $0["value"] ?? "" }, [value])
        }
        for key in ["metadata_uploads", "preparation_submits", "metadata_review_creates"] {
            XCTAssertEqual(beforeFields[key] as? Int, 1, key)
        }
        for key in ["authorization_checks", "physical_submits", "unsupported_calls"] {
            XCTAssertEqual(beforeFields[key] as? Int, 0, key)
        }
        XCTAssertEqual(beforeFields["review_body_unchanged"] as? Bool, true)
        XCTAssertEqual(beforeFields["preparation_job_state"] as? String, "succeeded")
        XCTAssertEqual(beforeFields["network_client_created"] as? Bool, false)
        let change = app.buttons["controller.changeProjectSetup"]
        guard revealReviewBodyElement(change, in: app) else {
            capture("change-project-setup-route-not-visible", in: app)
            XCTFail("The setup route must be reachable below the frozen choices."); return
        }
        XCTAssertTrue(change.isEnabled)
        XCTAssertGreaterThanOrEqual(change.frame.height, 44)
        XCTAssertTrue(app.buttons["Done"].isHittable, "The existing cancellation action remains available")
        capture("change-project-setup-before-return", in: app)
        change.tap() // Navigation only. Never tap final Print in this test.
        let workflow = app.descendants(matching: .any)["controller.workflowActions"].firstMatch
        XCTAssertTrue(workflow.waitForNonExistence(timeout: 10))
        waitSelected("prepare", in: app)
        XCTAssertFalse(print.exists)
        XCTAssertFalse(app.descendants(matching: .any)["controller.printConfirmationSummary"].exists)
        // A bounded negative assertion proves the closed review does not return
        // itself. Cumulative fixture counters are checked after explicit reentry.
        let noAutomaticReturn = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            workflow.exists || print.exists || !app.buttons["workspace.prepare"].isSelected
        }, object: app)
        noAutomaticReturn.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [noAutomaticReturn], timeout: 3), .completed)
        capture("change-project-setup-prepare-idle", in: app)

        app.buttons["workspace.preview"].tap(); waitSelected("preview", in: app)
        waitEnabled(app.buttons["print.plate"]); app.buttons["print.plate"].tap()
        waitEnabled(print)
        let afterText = frozenSummary(in: app)
        let after = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(afterText.utf8)) as? [String: Any])
        XCTAssertNotEqual(try XCTUnwrap(after["snapshot_id"] as? String), try XCTUnwrap(before["snapshot_id"] as? String),
                          "A new visible snapshot is captured only after the separate explicit Print plate entry")
        for key in ["project_title", "preparation_id", "artifact_id", "summary_sha256"] {
            XCTAssertEqual(try XCTUnwrap(after[key] as? String), try XCTUnwrap(before[key] as? String), key)
        }
        XCTAssertEqual(try XCTUnwrap(after["project_revision"] as? Int), try XCTUnwrap(before["project_revision"] as? Int))
        XCTAssertEqual(try XCTUnwrap(after["summary"] as? [[String: String]]), choices)
        let afterFields = fixtureFields(in: app)
        for key in ["metadata_uploads", "preparation_submits", "metadata_review_creates", "metadata_review_reads",
                    "authorization_checks", "physical_submits", "unsupported_calls"] {
            XCTAssertEqual(try XCTUnwrap(afterFields[key] as? Int), try XCTUnwrap(beforeFields[key] as? Int),
                           "Neither idle navigation nor explicit unchanged reentry may add " + key)
        }
        for key in ["review_body_sha256", "original_review_body_sha256", "preparation_job_state", "review_state"] {
            XCTAssertEqual(try XCTUnwrap(afterFields[key] as? String), try XCTUnwrap(beforeFields[key] as? String), key)
        }
        XCTAssertEqual(afterFields["review_body_unchanged"] as? Bool, true)
        XCTAssertEqual(afterFields["network_client_created"] as? Bool, false)
        XCTAssertEqual(afterFields["owner_authorization_provided"] as? Bool, false)
        let receipt: [String: Any] = ["before_summary": before, "after_summary": after,
            "before_fixture": beforeFields, "after_fixture": afterFields, "idle_seconds": 3,
            "explicit_setup_return_taps": 1, "explicit_print_plate_reentry_taps": 1, "final_print_taps": 0]
        let proof = XCTAttachment(data: try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]),
                                  uniformTypeIdentifier: "public.json")
        proof.name = "change-project-setup-explicit-navigation-no-work"; proof.lifetime = .keepAlways; add(proof)
        capture("change-project-setup-explicit-return-same-choices", in: app)
        app.buttons["Done"].tap()
        #endif
    }

    private func revealReviewBodyElement(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        let form = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        let footer = app.descendants(matching: .any)["controller.workflowActions"].firstMatch
        for _ in 0..<12 {
            guard form.exists else { return false }
            let frame = form.frame
            let bottom = footer.exists ? min(frame.maxY, footer.frame.minY) : frame.maxY
            let viewport = CGRect(x: frame.minX + 2, y: frame.minY + 2,
                                  width: frame.width - 4, height: max(0, bottom - frame.minY - 4))
            guard viewport.height > 44 else { return false }
            if element.exists && element.isHittable && viewport.contains(element.frame) { return true }
            let delta = element.exists && element.frame.minY < viewport.minY ? -viewport.height * 0.4 : viewport.height * 0.4
            let start = (viewport.minY - frame.minY + viewport.height * (delta > 0 ? 0.75 : 0.25)) / frame.height
            form.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: start))
                .press(forDuration: 0.05, thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: start - delta / frame.height)), withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        return false
    }

    func testSingleFinalPrintDuringStatusCheckConsumesFrozenChoicesOnce() {
        let app = launchGuidedReview(failure: "slow-status-after-review")
        let print = app.buttons["controller.confirmation.print"]
        waitEnabled(print)
        let before = frozenSummary(in: app)
        XCTAssertEqual(fixtureFields(in: app)["authorization_checks"] as? Int, 0)
        if fixtureFields(in: app)["delayed_status_reads"] as? Int == 0 {
            app.buttons["controller.refresh"].tap()
        }
        waitFixtureField("delayed_status_reads", equals: 1, in: app, timeout: 10)
        XCTAssertEqual(fixtureFields(in: app)["busy"] as? Bool, true)
        XCTAssertTrue(print.isEnabled, "An ordinary observation must not swallow a deliberate final Print")
        XCTAssertEqual(frozenSummary(in: app), before)
        print.doubleTap()
        waitFixtureField("authorization_checks", equals: 1, in: app, timeout: 30)
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.fixtureFields(in: app)["busy"] as? Bool == false
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 15), .completed)
        let fields = fixtureFields(in: app)
        for key in ["metadata_uploads", "preparation_submits", "metadata_review_creates", "authorization_checks"] {
            XCTAssertEqual(fields[key] as? Int, 1, key)
        }
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
        XCTAssertEqual(fields["print_state"] as? String, "authorizationUnavailable")
        XCTAssertEqual(frozenSummary(in: app), before)
        XCTAssertFalse(print.isEnabled)
        let scope = app.staticTexts["controller.reviewEditingScope"]
        XCTAssertTrue(revealReviewBodyElement(scope, in: app), "Inspect the materialized row where the setup shortcut would appear")
        XCTAssertFalse(app.buttons["controller.changeProjectSetup"].exists, "A consumed final action must not expose the setup shortcut")
        capture("single-final-print-busy-check-double-tap-one-intent", in: app)
    }

    func testExpiredFrozenChoicesRequireExplicitRefreshWithoutAutomaticPreparation() {
        let app = launchGuidedReview(failure: "expiring-review")
        let print = app.buttons["controller.confirmation.print"]
        waitEnabled(print)
        let before = frozenSummary(in: app)
        let retired = app.descendants(matching: .any)["controller.reviewRetired"].firstMatch
        XCTAssertTrue(retired.waitForExistence(timeout: 30))
        XCTAssertFalse(print.isEnabled)
        XCTAssertEqual(frozenSummary(in: app), before, "Expired choices remain visibly frozen, not silently refreshed")
        var fields = fixtureFields(in: app)
        XCTAssertEqual(fields["metadata_review_creates"] as? Int, 1)
        XCTAssertEqual(fields["metadata_uploads"] as? Int, 1)
        XCTAssertEqual(fields["preparation_submits"] as? Int, 1)
        XCTAssertEqual(fields["authorization_checks"] as? Int, 0)
        capture("single-review-expired-no-automatic-refresh", in: app)
        let refresh = app.buttons["controller.reviewPreparedPrint"]
        waitEnabled(refresh); refresh.tap()
        waitFixtureField("metadata_review_creates", equals: 2, in: app, timeout: 30)
        waitEnabled(print)
        fields = fixtureFields(in: app)
        XCTAssertEqual(fields["metadata_uploads"] as? Int, 1)
        XCTAssertEqual(fields["preparation_submits"] as? Int, 1)
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
    }

    func testKnownSessionChangeRetiresFrozenChoicesWithoutSendingOrRefreshingThem() {
        let app = launchGuidedReview(failure: "changed-session-after-review")
        let print = app.buttons["controller.confirmation.print"]
        waitEnabled(print)
        let before = frozenSummary(in: app)
        app.buttons["controller.refresh"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["controller.reviewRetired"].firstMatch.waitForExistence(timeout: 20))
        XCTAssertFalse(print.isEnabled)
        XCTAssertEqual(frozenSummary(in: app), before)
        let fields = fixtureFields(in: app)
        XCTAssertEqual(fields["metadata_uploads"] as? Int, 1)
        XCTAssertEqual(fields["preparation_submits"] as? Int, 1)
        XCTAssertEqual(fields["metadata_review_creates"] as? Int, 1)
        XCTAssertEqual(fields["authorization_checks"] as? Int, 0)
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
        capture("single-review-session-change-retains-choices-without-authority", in: app)
    }

    func testLostFinalAuthorizationShowsOutcomeAndDoesNotRearmPrint() {
        let app = launchGuidedReview(failure: "lost-authorization")
        let print = app.buttons["controller.confirmation.print"]
        waitEnabled(print); let before = frozenSummary(in: app)
        print.tap()
        waitFixtureField("authorization_checks", equals: 1, in: app, timeout: 30)
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.fixtureFields(in: app)["busy"] as? Bool == false
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 15), .completed)
        XCTAssertTrue(app.descendants(matching: .any)["controller.printOutcome"].firstMatch.isHittable)
        XCTAssertFalse(print.isEnabled)
        XCTAssertEqual(frozenSummary(in: app), before)
        let fields = fixtureFields(in: app)
        XCTAssertEqual(fields["metadata_review_creates"] as? Int, 1)
        XCTAssertEqual(fields["preparation_submits"] as? Int, 1)
        XCTAssertEqual(fields["physical_submits"] as? Int, 0)
        XCTAssertNotEqual(fields["print_state"] as? String, "none")
        capture("single-final-print-lost-authorization-no-rearm", in: app)
    }

    private func fixtureFields(in app: XCUIApplication) -> [String:Any] {
        guard let text=app.staticTexts["controller.presentationFixture"].value as? String,
              let data=text.data(using:.utf8),let fields=try? JSONSerialization.jsonObject(with:data) as? [String:Any]
        else { XCTFail("Expected explicit offline fixture diagnostics"); return [:] }
        return fields
    }
    private func waitFixtureField(_ field:String, equals expected:Int, in app:XCUIApplication, timeout:TimeInterval) {
        let value=app.staticTexts["controller.presentationFixture"]
        let predicate=NSPredicate { _,_ in (self.fixtureFields(in:app)[field] as? Int)==expected }
        let result=XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:predicate,object:value)],timeout:timeout)
        if result != .completed { capture("native-workflow-timeout-"+field,in:app) }
        XCTAssertEqual(result,.completed)
    }
    private func revealWorkflowButton(_ identifier:String,in app:XCUIApplication) -> XCUIElement {
        let button=app.buttons[identifier]
        let scroll=app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        func visibleViewport() -> CGRect {
            let frame = scroll.frame
            let footer = app.descendants(matching: .any)["controller.workflowActions"].firstMatch
            guard footer.exists else { return frame }
            return CGRect(x: frame.minX, y: frame.minY, width: frame.width,
                          height: max(1, min(frame.maxY, footer.frame.minY) - frame.minY))
        }
        for _ in 0..<12 {
            if button.exists {
                let viewport = visibleViewport(), frame = button.frame
                if viewport.contains(frame), button.isHittable { break }
                let delta = max(-viewport.height * 0.4, min(viewport.height * 0.4, frame.midY - viewport.midY))
                let start = delta >= 0 ? 0.75 : 0.25
                scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: start))
                    .press(forDuration: 0.1, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: start - delta / viewport.height)))
            } else { scroll.swipeUp() }
        }
        XCTAssertTrue(visibleViewport().contains(button.frame), identifier + " must be visible above the pinned actions")
        XCTAssertTrue(button.isHittable,identifier)
        return button
    }
    func testOneButtonRestoresSavedPrintConnectionWithoutShowingSetupFields() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "monitoring"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        // Isolated sessions count every Mac call, so the background restore is asked for here.
        app.launchEnvironment["STUDIO_UI_TEST_MAC_AUTORESTORE"] = "1"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        // The printer is connected: one word, and no separate action for the saved Mac link.
        // Studio restores that link in the background.
        let connectionStatus = app.staticTexts["device.connection.status"]
        XCTAssertTrue(connectionStatus.waitForExistence(timeout: 20))
        XCTAssertEqual(connectionStatus.label, "Connected")
        let connect = app.buttons["device.connection.open"]
        XCTAssertFalse(connect.exists, "Nothing to tap while connected")
        XCTAssertFalse(app.buttons["Connect Mac"].exists)
        capture("connection-once-01-saved-pairing", in: app)
        openPrintConnection(in: app)
        let evidence = app.staticTexts["controller.presentationFixture"]
        XCTAssertTrue(evidence.waitForExistence(timeout: 10))
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let value = evidence.value as? String, let data = value.data(using: .utf8),
                  let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return fields["store_connected"] as? Bool == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 20), .completed, "The saved Mac link came back by itself")
        app.navigationBars["Manual computer pairing"].buttons["Done"].tap()
        XCTAssertTrue(connectionStatus.waitForExistence(timeout: 10))
        XCTAssertEqual(connectionStatus.label, "Connected")
        XCTAssertFalse(app.textFields["device.host"].exists)
        XCTAssertFalse(app.textFields["controller.address"].exists)
        XCTAssertFalse(app.secureTextFields["controller.token"].exists)
        capture("connection-once-02-connected-without-forms", in: app)
        openConnectionSettings(in: app)
        XCTAssertTrue(app.staticTexts["device.saved-code"].waitForExistence(timeout: 10))
        capture("connection-once-03-settings-separated", in: app)
    }

    func testRemoteAccessIsInsidePrinterSettingsWithoutExtraAppOrMainScreenFields() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "monitoring"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        XCTAssertFalse(app.descendants(matching: .any)["pairing.code"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["pairing.searching"].exists)
        app.buttons["app.settings.open"].tap()
        XCTAssertTrue(app.buttons["app.settings.connection"].waitForExistence(timeout: 10))
        app.buttons["app.settings.connection"].tap()
        waitEnabled(app.buttons["printers.connection"])
        app.buttons["printers.connection"].tap()
        XCTAssertTrue(app.navigationBars["Connection"].waitForExistence(timeout: 10))
        // Pairing with the Mac is the Automatic tab of the one Connection page: a printer set up
        // without a Mac shows its status there, with "Pair a computer" for away from home.
        XCTAssertFalse(app.segmentedControls["connection.tab"].exists)
        let pair = app.buttons["setup.pairMac"]
        if pair.waitForExistence(timeout: 10) { pair.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["pairing.searching"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.secureTextFields["controller.token"].exists)
        XCTAssertFalse(app.textFields["device.host"].exists)
        capture("remote-access-native-pairing-settings", in: app)
    }

    func testPrinterAndAMSFollowAutomaticallyWithOnePrintersDestination() {
        let app = launch(deviceFixture: "sync")
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        XCTAssertTrue(app.staticTexts["device.fixture.notice"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["device.filaments.syncToProject"].exists)
        app.buttons["workspace.prepare"].tap(); waitSelected("prepare", in: app)
        let printer = app.inspectorButton("profiles.printer.open")
        let automatic = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS 'H2C'"), object: printer)
        XCTAssertEqual(XCTWaiter.wait(for: [automatic], timeout: 35), .completed)
        let filament = app.inspectorButton("profiles.filament.open")
        capture("automatic-01-prepare", in: app)
        let printers = app.inspectorButton("profiles.printer.sync")
        waitEnabled(printers)
        XCTAssertEqual(printers.label, "Printers")
        printers.tap()
        XCTAssertTrue(app.navigationBars["Printers"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["sync.apply"].exists)
        XCTAssertFalse(app.switches["sync.ams"].exists)
        XCTAssertFalse(app.switches["sync.hardware"].exists)
        let connection = app.buttons["printers.connection"], addPrinter = app.buttons["app.settings.printers.add"]
        for (element, label) in [(connection, "Connection and remote access"), (addPrinter, "Add printer")] {
            waitEnabled(element)
            XCTAssertEqual(element.label, label)
            XCTAssertTrue(element.isHittable)
            XCTAssertGreaterThanOrEqual(element.frame.height, 44)
            XCTAssertLessThanOrEqual(element.frame.height, 88, "A management action must not fill the visible list.")
        }
        let status = app.descendants(matching: .any)["printers.automatic.status"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        XCTAssertTrue(status.isHittable, "The automatic project status should be visible without scrolling")
        print("Synthetic H2C project status", status.label)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '1 AMS slot'"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed, status.label)
        XCTAssertTrue(status.label.contains("H2C"), status.label)
        XCTAssertTrue(status.label.contains("1 AMS slot"), status.label)
        let hotends = app.descendants(matching: .any)["printers.project.hotends"].firstMatch
        XCTAssertTrue(hotends.waitForExistence(timeout: 10))
        XCTAssertEqual(hotends.label, "Standard hotends")
        XCTAssertEqual(hotends.value as? String, "1 left · 2 right")
        let color = app.descendants(matching: .any)["printers.project.filament.1"].firstMatch
        XCTAssertTrue(color.waitForExistence(timeout: 10))
        XCTAssertTrue(color.label.contains("#218959"), color.label)
        XCTAssertTrue(color.label.contains("Bambu PLA Basic"), color.label)
        XCTAssertTrue(color.label.contains("AMS-A · A1"), color.label)
        XCTAssertFalse(app.descendants(matching: .any)["printers.ams.0:0"].firstMatch.exists)
        capture("automatic-02-printers", in: app)
        app.buttons["printers.done"].tap()
        XCTAssertTrue(printers.waitForExistence(timeout: 10))
        XCTAssertFalse(app.navigationBars["Printers"].exists)
        let material = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS 'Bambu PLA Basic'"), object: filament)
        XCTAssertEqual(XCTWaiter.wait(for: [material], timeout: 35), .completed)
    }

    func testPrinterDetailsKeepsExactReportedFileAndReturnsToDevice() {
        let app = launch(deviceFixture: "monitoring")
        app.buttons["workspace.device"].tap(); waitSelected("device", in: app)
        let details = app.buttons["device.details.open"]
        XCTAssertTrue(details.waitForExistence(timeout: 10))
        details.tap()
        XCTAssertTrue(app.staticTexts["Bracket sample"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Printing now"].exists || app.staticTexts["Last print"].exists, "The print's section is named plainly")
        capture("device-20-printer-details", in: app)
        app.buttons["device.details.close"].tap()
        XCTAssertTrue(details.waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["device.job.state"].label, "Printing")
    }

    private func waitEnabled(_ element: XCUIElement) {
        let enabled = NSPredicate(format: "exists == true AND enabled == true")
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: element)], timeout: 20)
        // The query's description: reading .identifier of a missing element throws.
        if result != .completed { capture("wait-enabled-failed", in: XCUIApplication()) }
        XCTAssertEqual(result, .completed, "Waiting for " + element.description)
    }
    func testIPadWorkspaceNavigatesInBothLandscapeOrientations() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .landscapeLeft }
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        waitEnabled(app.buttons["Import model"].firstMatch, timeout: 120)
        for (orientation, workspace) in [(UIDeviceOrientation.landscapeLeft, "device"), (.landscapeRight, "prepare")] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertEqual(XCUIDevice.shared.orientation, orientation)
            app.buttons["workspace." + workspace].tap()
            waitSelected(workspace, in: app)
            let window = app.windows.firstMatch.frame
            XCTAssertGreaterThan(window.width, window.height)
        }
    }

    func testSyntheticMonitoringInventoryInBothLandscapeDirections() {
        let app = launch(deviceFixture: "monitoring")
        app.buttons["workspace.device"].tap()
        waitSelected("device", in: app)
        XCTAssertTrue(app.staticTexts["device.fixture.notice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["device.connection.status"].exists)
        XCTAssertEqual(app.staticTexts["device.connection.status"].label, "Connected")
        XCTAssertFalse(app.buttons["device.connection.open"].exists, "The ready route is shown once in the status label")
        XCTAssertFalse(app.buttons["Set up printing"].exists, "A working home-network connection needs no Mac setup.")
        XCTAssertEqual(app.staticTexts["device.job.state"].label, "Printing")
        // Redesign: one AMS unit at a time, chosen from the Filament card's unit tabs.
        XCTAssertTrue(app.buttons["AMS 2 Pro 1"].exists)
        XCTAssertTrue(app.buttons["AMS HT 1"].exists)
        XCTAssertTrue(app.staticTexts["Filament"].exists)
        // Temperature tiles carry both the reported current and target values.
        let bedTile = app.descendants(matching: .any)["controls.temp.bed"].firstMatch
        XCTAssertTrue(bedTile.exists)
        XCTAssertEqual(bedTile.label, "Bed")
        XCTAssertTrue((bedTile.value as? String ?? "").contains("Current 59 degrees"))
        XCTAssertTrue((bedTile.value as? String ?? "").contains("Target 60°"))
        XCTAssertFalse(app.staticTexts["device.report.stale"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["device.report.age"].exists,
                       "Healthy status has no ticking connection-age counter")
        XCTAssertEqual(app.staticTexts["device.job.remaining"].label, "1h 26m remaining")
        XCTAssertFalse(app.staticTexts["Extruder 0"].exists)
        XCTAssertFalse(app.staticTexts["Slot 0"].exists)
        XCTAssertFalse(app.staticTexts["External · 254"].exists)
        assertWithinWindow(app.staticTexts["device.connection.status"], in: app)
        XCTAssertGreaterThanOrEqual(app.buttons["device.details.open"].frame.height, 44, "Printer details remains the header touch target")
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        // Use the actual surface geometry, rather than a fixed controls width.
        assertDeviceLandscapeColumns(in: app)
        capture("device-08-fixture-monitoring-left", in: app)

        // Redesign: Status shows one hotend line; the full table is on the Hotends tab.
        let workspace = app.scrollViews.firstMatch
        let review = app.buttons["device.hotendRack.review"]
        XCTAssertTrue(review.exists, "Unconfirmed rack information asks for review")
        XCTAssertFalse(app.staticTexts["Tungsten Carbide"].exists, "The hotend table is not on Status")
        review.tap()
        XCTAssertTrue(app.descendants(matching: .any)["hotends.page"].firstMatch.waitForExistence(timeout: 10))
        let rackTiles = (1...6).map { app.descendants(matching: .any)["hotends.rack.slot.\($0)"].firstMatch }
        for tile in rackTiles { XCTAssertTrue(tile.exists); XCTAssertGreaterThan(tile.frame.height, 0) }
        let rowAHeight = rackTiles[0].frame.height, rowBHeight = rackTiles[1].frame.height
        for index in [2, 4] { XCTAssertEqual(rackTiles[index].frame.height, rowAHeight, accuracy: 1) }
        for index in [3, 5] { XCTAssertEqual(rackTiles[index].frame.height, rowBHeight, accuracy: 1) }
        XCTAssertGreaterThanOrEqual(app.buttons["hotends.rack.readAll"].frame.height, 44)
        capture("device-09-fixture-hotends-tab", in: app)
        app.buttons["device.tab.status"].tap()
        XCTAssertTrue(app.staticTexts["device.job.state"].waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeRight
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        workspace.swipeDown()
        assertWithinWindow(app.staticTexts["device.connection.status"], in: app)
        assertDeviceLandscapeColumns(in: app)
        capture("device-10-fixture-monitoring-right", in: app)

        openConnectionSettings(in: app)
        XCTAssertTrue(app.staticTexts["device.saved-code"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["device.disconnect"].exists)
        XCTAssertEqual(app.buttons["device.connect"].label, "Reconnect")
        capture("device-11-fixture-saved-connection", in: app)
        let editedHost = app.textFields["device.host"]
        editedHost.tap(); editedHost.typeText("9")
        XCTAssertEqual(app.buttons["device.connect"].label, "Update connection")
        capture("device-11b-fixture-edited-connection", in: app)
        // Close discards the unsent edit; opening again must restore retained intent.
        closeConnection(in: app)
        openConnectionSettings(in: app)
        XCTAssertTrue(app.buttons["device.disconnect"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["device.connect"].label, "Reconnect")
        app.buttons["device.disconnect"].tap()
        closeConnection(in: app)
        assertDisconnected(in: app)
        // Owner, 12 Nov 2026: no connection commentary on the screen. The red dot and
        // "Not connected" in the header are the whole story; the values keep their plain words.
        XCTAssertFalse(app.staticTexts["device.report.stale"].exists)
        XCTAssertEqual(app.staticTexts["device.job.state"].label, "Printing")
        XCTAssertEqual(app.staticTexts["device.job.remaining"].label, "1h 26m remaining")
        XCTAssertFalse(app.staticTexts["Last reported temperatures"].exists)
        let retainedDrying = app.buttons["device.ams.dry.0"]
        XCTAssertTrue(retainedDrying.exists)
        XCTAssertFalse(retainedDrying.label.contains("Reported"))
        XCTAssertFalse(retainedDrying.isEnabled, "A retained drying report must not enable a printer action")
        XCTAssertEqual(app.buttons["device.connection.open"].label, "Reconnect")
        capture("device-12-fixture-last-known-values", in: app)
        openConnectionSettings(in: app)
        XCTAssertEqual(app.buttons["device.connect"].label, "Reconnect")
        XCTAssertFalse(app.buttons["device.disconnect"].exists)
        closeConnection(in: app)
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    // An app-local accessibility category exercises the real stacked branch
    // without changing the simulator's global text size or claiming VoiceOver.
    func testMonitoringInventoryRemainsReadableWhenDeviceSectionsStack() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "monitoring"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        // Same app-local AX category as the existing Settings/Preview journeys.
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["document.actions"])
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.buttons["workspace.device"].tap()
        waitSelected("device", in: app)
        assertWithinWindow(app.staticTexts["device.connection.status"], in: app)
        XCTAssertEqual(app.staticTexts["device.connection.status"].label, "Connected")
        XCTAssertFalse(app.buttons["device.connection.open"].exists)
        XCTAssertGreaterThanOrEqual(app.buttons["device.details.open"].frame.height, 44)
        XCTAssertTrue(app.staticTexts["device.fixture.notice"].exists)
        XCTAssertEqual(app.staticTexts["device.job.state"].label, "Printing")
        let hero = app.descendants(matching: .any)["device.camera.hero"].firstMatch
        let camera = app.descendants(matching: .any)["device.camera.availability"].firstMatch
        let stackedPrint = app.descendants(matching: .any)["device.job.card"].firstMatch
        let stackedControls = app.descendants(matching: .any)["controls.card"].firstMatch
        let inventory = app.descendants(matching: .any)["device.filaments"].firstMatch
        capture("device-stacked-sections-before-assertions", in: app)
        let sectionEvidence: [[String: Any]] = [
            ("device.camera.hero", hero), ("device.camera.availability", camera),
            ("device.job.card", stackedPrint), ("controls.card", stackedControls),
            ("device.filaments", inventory)
        ].map { identifier, section in
            let exists = section.exists
            var evidence: [String: Any] = ["identifier": identifier, "exists": exists]
            if exists {
                let frame = section.frame
                evidence["frame"] = ["x": frame.minX, "y": frame.minY,
                                     "width": frame.width, "height": frame.height]
            }
            return evidence
        }
        if let data = try? JSONSerialization.data(withJSONObject: sectionEvidence, options: [.sortedKeys]) {
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            attachment.name = "device-stacked-sections-before-assertions-state"
            attachment.lifetime = .keepAlways; add(attachment)
        }
        for section in [hero, camera, stackedPrint, stackedControls, inventory] {
            XCTAssertTrue(section.exists); XCTAssertGreaterThan(section.frame.height, 0)
        }
        XCTAssertEqual(hero.frame.minX, stackedControls.frame.minX, accuracy: 1)
        XCTAssertEqual(hero.frame.width, stackedControls.frame.width, accuracy: 1)
        // Camera availability includes the placeholder; it does not require a live image.
        XCTAssertTrue(hero.frame.insetBy(dx: -1, dy: -1).contains(camera.frame))
        XCTAssertTrue(hero.frame.insetBy(dx: -1, dy: -1).contains(stackedPrint.frame),
                      "The job summary remains inside the stacked hero")
        XCTAssertLessThanOrEqual(camera.frame.maxY, stackedPrint.frame.minY + 1,
                                 "At accessibility sizes the job summary sits below the image")
        XCTAssertLessThanOrEqual(hero.frame.maxY, stackedControls.frame.minY,
                                 "The full camera hero precedes Controls")
        XCTAssertLessThanOrEqual(stackedControls.frame.maxY, inventory.frame.minY,
                                 "Filament follows Controls in the stacked layout")
        capture("device-14-stacked-report-heading", in: app)

        let workspace = app.scrollViews.firstMatch
        // Cards can exceed one viewport at accessibility sizes; inspect a concrete control.
        // Open the contextual Motion controls before checking their selected state.
        let motionTab = app.buttons["controls.tab.motion"]
        scrollToRead(motionTab, in: workspace, app: app)
        motionTab.tap()
        XCTAssertTrue(motionTab.isSelected)
        let controlsDone = app.buttons["controls.details.done"]
        waitEnabled(controlsDone)
        controlsDone.tap()
        XCTAssertTrue(controlsDone.waitForNonExistence(timeout: 20))
        let geometry: [String: Any] = ["content_size_category": "UICTContentSizeCategoryAccessibilityL",
            "camera": ["x": camera.frame.minX, "y": camera.frame.minY, "width": camera.frame.width, "height": camera.frame.height],
            "hero": ["x": hero.frame.minX, "y": hero.frame.minY, "width": hero.frame.width, "height": hero.frame.height],
            "controls": ["x": stackedControls.frame.minX, "y": stackedControls.frame.minY, "width": stackedControls.frame.width, "height": stackedControls.frame.height],
            "inventory": ["x": inventory.frame.minX, "y": inventory.frame.minY, "width": inventory.frame.width, "height": inventory.frame.height]]
        let receipt = XCTAttachment(data: try! JSONSerialization.data(withJSONObject: geometry, options: [.sortedKeys]),
                                    uniformTypeIdentifier: "public.json")
        receipt.name = "device-stacked-layout-frame-evidence"; receipt.lifetime = .keepAlways; add(receipt)
        capture("device-14b-stacked-camera-controls-filament", in: app)
        let ams = app.buttons["AMS 2 Pro 1"]
        scrollToRead(ams, in: workspace, app: app)
        assertWithinWindow(ams, in: app)
        capture("device-15-stacked-ams", in: app)
        let ht = app.buttons["AMS HT 1"]
        ht.tap()
        assertWithinWindow(ht, in: app)
        capture("device-16-stacked-ht", in: app)
        let review = app.buttons["device.hotendRack.review"]
        // The hotend line is inside Controls, above Filament: scroll back up first.
        for _ in 0..<12 where !(review.exists && review.isHittable) { workspace.swipeDown(velocity: .slow) }
        XCTAssertTrue(review.isHittable)
        review.tap()
        XCTAssertTrue(app.descendants(matching: .any)["hotends.page"].firstMatch.waitForExistence(timeout: 10))
        capture("device-17-stacked-hotends-tab", in: app)
    }

    private func scrollToRead(_ element: XCUIElement, in workspace: XCUIElement, app: XCUIApplication) {
        for _ in 0..<12 {
            let viewport = workspace.frame.intersection(app.frame)
            if element.exists && element.isHittable && element.frame.minY >= viewport.minY
                && element.frame.maxY <= viewport.maxY { return }
            workspace.swipeUp(velocity: .slow)
        }
        XCTFail("The reported device detail could not be brought fully into view: " + element.label)
    }

    func testSyntheticUnknownInventoryDoesNotInventHardwareOrRemaining() {
        let app = launch(deviceFixture: "unknown")
        app.buttons["workspace.device"].tap()
        waitSelected("device", in: app)
        XCTAssertTrue(app.staticTexts["device.fixture.notice"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["device.job.state"].label, "Completed")
        XCTAssertFalse(app.staticTexts["0m remaining"].exists)
        XCTAssertFalse(app.staticTexts["0% remaining"].exists)
        XCTAssertFalse(app.staticTexts["≈0% remaining"].exists)
        XCTAssertFalse(app.staticTexts["FUTURE_MODEL"].exists)
        XCTAssertFalse(app.staticTexts["Extruder 0"].exists)
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        assertWithinWindow(app.staticTexts["device.connection.status"], in: app)
        XCTAssertEqual(app.staticTexts["device.connection.status"].label, "Connected")
        XCTAssertFalse(app.buttons["device.connection.open"].exists)
        capture("device-13-fixture-unknown-values", in: app)
    }

    func testOfflineDeviceValidationPreservesPrepareProject() {
        let app = launch()
        app.buttons["document.actions"].tap()
        let sample = app.buttons["Open sample project"]
        XCTAssertTrue(sample.waitForExistence(timeout: 10))
        sample.tap()
        waitEnabled(app.buttons["slice.plate"])
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "Saved on this iPad")).firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "3D build plate", "1 object")).firstMatch.exists)

        app.buttons["workspace.device"].tap()
        waitSelected("device", in: app)
        assertDisconnected(in: app)
        XCTAssertFalse(app.buttons["slice.plate"].exists, "Device must offer a connection action, not slicing.")
        XCTAssertFalse(app.buttons["device.connection.open"].exists, "Nothing set up: no second Connect in the bar")
        XCTAssertTrue(app.staticTexts["Join your printer’s network to see its status. You can still prepare, slice and save to USB without a connection."].exists)
        // The calm empty page has no "What Connect does" explainer any more.
        // The empty page has its own Connect button, not only Back to Prepare.
        XCTAssertEqual(app.buttons["device.empty.connect"].label, "Add printer")
        capture("device-01-offline", in: app)

        app.buttons["device.empty.connect"].tap()
        openManualSetup(in: app)
        let host = app.textFields["device.host"]
        let serial = app.textFields["device.serial"]
        let code = app.secureTextFields["device.access-code"]
        XCTAssertTrue(host.waitForExistence(timeout: 10))
        XCTAssertTrue(serial.exists)
        XCTAssertTrue(code.exists)
        XCTAssertEqual(app.buttons["device.connect"].label, "Connect")
        capture("device-02-connection-form", in: app)

        // The documentation address is outside the private/link-local allowlist.
        // StudioDeviceStore validates it before creating a transport. All values
        // are synthetic; the UUID launch uses memory-only printer credentials.
        host.tap(); host.typeText("203.0.113.12")
        code.tap(); code.typeText("NOT-A-REAL-CODE")
        // The serial field owns Go. The access-code field advances to it.
        serial.tap(); serial.typeText("TESTPRINTER01")
        let connect = app.buttons["device.connect"]
        waitEnabled(connect, timeout: 10)
        let go = app.keyboards.buttons["Go"].firstMatch
        if connect.isHittable {
            connect.tap()
        } else if go.exists && go.isHittable {
            go.tap()
        } else {
            serial.typeText("\n")
        }

        let message = app.staticTexts["device.form.message"]
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        // The message is in the thin bar at the bottom of the page; a failure is spoken as one.
        XCTAssertEqual(message.label, "Error: Enter the printer's private or link-local IP address from its network settings.")
        XCTAssertTrue(host.exists, "Local validation keeps the form open for correction.")
        XCTAssertEqual(host.value as? String, "203.0.113.12")
        XCTAssertEqual(serial.value as? String, "TESTPRINTER01")
        XCTAssertTrue(connect.isEnabled)
        XCTAssertEqual(connect.label, "Connect")
        XCTAssertFalse(app.buttons["device.disconnect"].exists, "Rejected local input must not start a session.")
        capture("device-03-local-validation", in: app)

        closeConnection(in: app)
        assertDisconnected(in: app)
        XCTAssertEqual(app.buttons["device.details.open"].label, "No printer",
                       "Rejected input must not become a saved printer.")
        let back = app.buttons["Back to Prepare"]
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.tap()
        waitSelected("prepare", in: app)
        waitEnabled(app.buttons["slice.plate"], timeout: 10)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "3D build plate", "1 object")).firstMatch.exists, "The existing project survives Device navigation and rejected input.")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "Saved on this iPad")).firstMatch.exists)
        XCTAssertFalse(app.buttons["device.connection.open"].exists)
        capture("device-04-prepare-preserved", in: app)
    }

    func testKeyboardDeviceNavigationAndConnectionToolbarInLandscape() {
        // Deterministic shortcut/policy coverage; a physical Magic Keyboard
        // attachment remains a separate on-device acceptance check.
        let app = launch(keyboardPolicy: "connected")
        app.typeKey("3", modifierFlags: .command)
        waitSelected("device", in: app)
        assertDisconnected(in: app)
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        XCTAssertFalse(app.buttons["slice.plate"].exists)
        // Nothing set up: the empty state holds the one Connect action.
        let connection = app.buttons["device.empty.connect"]
        XCTAssertTrue(connection.isHittable)
        XCTAssertEqual(connection.label, "Add printer")
        XCTAssertFalse(app.buttons["device.connection.open"].exists, "No second Connect in the bar")
        capture("device-05-keyboard-navigation", in: app)

        connection.tap()
        openManualSetup(in: app)
        XCTAssertTrue(app.textFields["device.host"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.secureTextFields["device.access-code"].exists)
        XCTAssertTrue(app.buttons["setup.close"].isHittable)
        capture("device-06-keyboard-connection-form", in: app)
        closeConnection(in: app)
        waitSelected("device", in: app)
        assertDisconnected(in: app)

        // The sheet has relinquished focus before command navigation resumes.
        app.typeKey("1", modifierFlags: .command)
        waitSelected("prepare", in: app)
        XCTAssertFalse(app.buttons["device.connection.open"].exists)
        XCUIDevice.shared.orientation = .landscapeRight
        app.typeKey("3", modifierFlags: .command)
        waitSelected("device", in: app)
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        XCTAssertTrue(connection.isHittable)
        connection.tap()
        openManualSetup(in: app)
        XCTAssertTrue(app.textFields["device.host"].waitForExistence(timeout: 10))
        closeConnection(in: app)
        assertDisconnected(in: app)
        capture("device-07-landscape-right", in: app)
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    private func launch(keyboardPolicy: String? = nil, deviceFixture: String? = nil, layout: String? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = layout ?? StudioDeviceLayoutChoice.value
        if let keyboardPolicy { app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = keyboardPolicy }
        if let deviceFixture { app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = deviceFixture }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["document.actions"])
        // Establish XCTest keyboard-event routing, as in StudioKeyboardTests.
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        return app
    }

    private func assertDeviceLandscapeColumns(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let camera = app.descendants(matching: .any)["device.camera.hero"].firstMatch
        let controls = app.descendants(matching: .any)["controls.card"].firstMatch
        XCTAssertTrue(camera.exists, file: file, line: line); XCTAssertTrue(controls.exists, file: file, line: line)
        let left = camera.frame, right = controls.frame
        XCTAssertGreaterThanOrEqual(right.width, 360, file: file, line: line)
        XCTAssertGreaterThan(left.width, right.width, file: file, line: line)
        XCTAssertEqual(left.width / (left.width + right.width), 0.70, accuracy: 0.04, file: file, line: line)
        XCTAssertEqual(right.minX - left.maxX, 16, accuracy: 2, file: file, line: line)
        XCTAssertEqual(left.minY, right.minY, accuracy: 1, file: file, line: line)
        XCTAssertGreaterThan(left.height, 0, file: file, line: line)
    }

    private func assertWithinWindow(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(element.isHittable)
        XCTAssertGreaterThanOrEqual(element.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(element.frame.maxX, app.frame.maxX)
        XCTAssertGreaterThanOrEqual(element.frame.minY, app.frame.minY)
        XCTAssertLessThanOrEqual(element.frame.maxY, app.frame.maxY)
    }

    private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 90) {
        expectation(for: NSPredicate(format: "exists == true AND enabled == true"), evaluatedWith: element)
        waitForExpectations(timeout: timeout)
    }

    private func waitSelected(_ workspace: String, in app: XCUIApplication) {
        expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: app.buttons["workspace." + workspace])
        waitForExpectations(timeout: 10)
    }

    private func assertDisconnected(in app: XCUIApplication) {
        let status = app.staticTexts["device.connection.status"]
        if status.waitForExistence(timeout: 10) {
            XCTAssertEqual(status.label, "Not connected")
        } else {
            // Nothing set up: the bar names no printer and the empty state
            // holds the only Connect action (calm redesign).
            XCTAssertEqual(app.buttons["device.details.open"].label, "No printer")
            XCTAssertFalse(app.buttons["device.connection.open"].exists)
        }
        XCTAssertFalse(app.buttons["Set up printing"].exists)
    }

    private func openManualSetup(in app: XCUIApplication) {
        let firstRun = app.buttons["connection.manualFallback"]
        let manual = app.buttons["connection.editPrinter"]
        let open = firstRun.exists ? firstRun : manual
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        XCTAssertTrue(app.textFields["device.host"].waitForExistence(timeout: 10))
    }

    private func openConnectionSettings(in app: XCUIApplication) {
        app.buttons["app.settings.open"].tap()
        XCTAssertTrue(app.buttons["app.settings.connection"].waitForExistence(timeout: 10))
        app.buttons["app.settings.connection"].tap()
        XCTAssertTrue(app.buttons["printers.connection"].waitForExistence(timeout: 10))
        app.buttons["printers.connection"].tap()
        let manual = app.buttons["connection.editPrinter"]
        XCTAssertTrue(manual.waitForExistence(timeout: 10))
        manual.tap()
        XCTAssertTrue(app.textFields["device.host"].waitForExistence(timeout: 10))
    }

    private func closeConnection(in app: XCUIApplication) {
        // First setup offers Not now; an existing setup closes with Done.
        let later = app.buttons["setup.close"], done = app.buttons["connection.page.done"]
        let close = later.exists ? later : done
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertTrue(close.isHittable)
        let returningToPrinters = done.exists
        close.tap()
        if returningToPrinters {
            XCTAssertTrue(app.buttons["printers.done"].waitForExistence(timeout: 10))
            app.buttons["printers.done"].tap()
        }
        XCTAssertTrue(app.textFields["device.host"].waitForNonExistence(timeout: 10))
        // Connected headers retain their exact route and usable printer-details action.
        // Disconnected/unconfigured states still offer the existing Connect alternatives.
        let bar = app.buttons["device.connection.open"], empty = app.buttons["device.empty.connect"]
        let route = app.staticTexts["device.connection.status"], details = app.buttons["device.details.open"]
        let back = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let readyHeader = route.exists && route.label == "Connected"
                && details.exists && details.isEnabled && details.isHittable && app.frame.contains(details.frame)
            return readyHeader || (bar.exists && bar.isHittable) || (empty.exists && empty.isHittable)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [back], timeout: 10), .completed, "Closing returns to a ready printer header or a usable Connect")
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name; screenshot.lifetime = .keepAlways; add(screenshot)
        let accessibility = XCTAttachment(string: app.debugDescription)
        accessibility.name = name + "-accessibility"; accessibility.lifetime = .keepAlways; add(accessibility)
    }

    static var nonStrict: XCTExpectedFailure.Options { let options = XCTExpectedFailure.Options(); options.isStrict = false; return options }
}
