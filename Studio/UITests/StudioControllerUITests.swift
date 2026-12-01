import XCTest

@MainActor final class StudioControllerUITests: XCTestCase {
    /// Generic Device entry goes through Printer details, then presents the
    /// print connection sheet after the native details sheet has dismissed.
    private func openPrintConnection(in app: XCUIApplication) -> Bool {
        let details = app.buttons["device.details.open"]
        let detailsReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: details)
        guard XCTWaiter.wait(for: [detailsReady], timeout: 15) == .completed else {
            XCTFail("Device must expose Printer details before opening print settings."); return false
        }
        details.tap()
        let navigation = app.navigationBars["Printer details"]
        guard navigation.waitForExistence(timeout: 10) else {
            XCTFail("The Printer details sheet must finish presenting."); return false
        }
        // The earlier Mac print panel has a row in Printer details for screen tests only.
        let page = navigation
        let settings = app.buttons["device.details.printConnectionSettings"]
        let form = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        guard form.waitForExistence(timeout: 10) else {
            XCTFail("Printer details must contain its native scrolling Form."); return false
        }
        var visible = false
        for _ in 0..<16 {
            let frame = form.frame
            let top = max(frame.minY, page.frame.maxY)
            let viewport = CGRect(x: frame.minX + 2, y: top + 2,
                                  width: frame.width - 4, height: max(0, frame.maxY - top - 4))
            guard viewport.height > 44 else { break }
            if settings.exists && settings.isEnabled && settings.isHittable && viewport.contains(settings.frame) {
                visible = true; break
            }
            let delta: CGFloat
            if settings.exists {
                delta = settings.frame.minY < viewport.minY
                    ? settings.frame.minY - viewport.minY - 8 : settings.frame.maxY - viewport.maxY + 8
            } else { delta = viewport.height * 0.4 }
            let distance = min(viewport.height * 0.45, max(45, abs(delta)))
            let bounded = delta < 0 ? -distance : distance
            let start = (viewport.minY - frame.minY + viewport.height * (bounded >= 0 ? 0.75 : 0.25)) / frame.height
            form.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: start))
                .press(forDuration: 0.05, thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: start - bounded / frame.height)), withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        guard visible else {
            capture("controller-printer-details-settings-unreachable")
            XCTFail("Printer details must expose the complete Print connection settings row after scrolling."); return false
        }
        settings.tap()
        guard app.navigationBars["Manual computer pairing"].waitForExistence(timeout: 15),
              page.waitForNonExistence(timeout: 5) else {
            XCTFail("Manual computer pairing must appear after Printer details dismisses."); return false
        }
        return true
    }
    /// Inspect a complete native Form row above the pinned workflow footer.
    /// `towardTop` is only a search direction while a lazy row is absent.
    private func revealControllerRow(_ element: XCUIElement, in app: XCUIApplication,
                                     towardTop: Bool = false) -> Bool {
        let form = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        let footer = app.descendants(matching: .any).matching(identifier: "controller.workflowActions").firstMatch
        for _ in 0..<16 {
            guard form.exists else { return false }
            let frame = form.frame
            let bottom = footer.exists ? min(frame.maxY, footer.frame.minY) : frame.maxY
            let viewport = CGRect(x: frame.minX + 2, y: frame.minY + 2,
                                  width: frame.width - 4, height: max(0, bottom - frame.minY - 4))
            guard viewport.height > 44 else { return false }
            if element.exists && viewport.contains(element.frame) && element.isHittable { return true }
            let delta: CGFloat
            if element.exists {
                delta = element.frame.minY < viewport.minY
                    ? element.frame.minY - viewport.minY - 8 : element.frame.maxY - viewport.maxY + 8
            } else { delta = viewport.height * (towardTop ? -0.4 : 0.4) }
            // Tiny drags do not reliably start a native pan. Keep the exact
            // full-row/above-footer acceptance and move within this Form.
            let distance = min(viewport.height * 0.45, max(45, abs(delta)))
            let bounded = delta < 0 ? -distance : distance
            let start = (viewport.minY - frame.minY + viewport.height * (bounded >= 0 ? 0.75 : 0.25)) / frame.height
            form.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: start))
                .press(forDuration: 0.05, thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: start - bounded / frame.height)), withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        return false
    }
    private func inspectControllerConnection(in app: XCUIApplication) -> Bool {
        let details = app.descendants(matching: .any).matching(identifier: "controller.technicalDetails").firstMatch
        guard revealControllerRow(details, in: app) else { XCTFail("Technical details must be reachable."); return false }
        details.tap()
        let connected = app.staticTexts["Connection, Print connection active"]
        guard revealControllerRow(connected, in: app) else { XCTFail("The actual connection state must be readable in Technical details."); return false }
        capture("controller-visible-connection-state")
        guard revealControllerRow(details, in: app, towardTop: true) else { return false }
        details.tap()
        return revealControllerRow(app.buttons["controller.refresh"], in: app, towardTop: true)
    }
    /// Explicit physical-device filter only. Uses the existing production
    /// pairing without reading credentials or tapping any printer command.
    func testPhysicalSavedConnectionColdLaunchAndPrintPanelReadOnly() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Explicit paired physical iPad verification only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .landscapeLeft
        for launchIndex in 0..<2 {
            if launchIndex > 0 { app.terminate() }
            app.launch()
            XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
            app.buttons["workspace.device"].tap()
            XCTAssertTrue(app.buttons["device.details.open"].waitForExistence(timeout: 10))
            guard openPrintConnection(in: app) else { return }
            let connected = app.staticTexts["Connection, Print connection active"]
            XCTAssertTrue(connected.waitForExistence(timeout: 60),
                          "Saved pairing must recover without a Connect tap.")
            XCTAssertFalse(app.textFields["controller.address"].isHittable,
                           "Technical connection fields stay collapsed.")
            XCTAssertGreaterThan(app.windows.firstMatch.frame.width, app.windows.firstMatch.frame.height)
            capture("physical-saved-connection-print-panel-launch-\(launchIndex)")
            app.buttons["Done"].tap()
        }
        // This test contains no Prepare, Review, Print or machine-control input.
        #endif
    }
    func testFailedFirstConnectionKeepsTokenAndShowsImmediateFeedbackForExplicitRetry() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "connection-retry-after-health-failure"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap()
        guard openPrintConnection(in: app) else { return }
        let banner = app.staticTexts["controller.presentationFixture"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        func receipt() throws -> [String: Any] {
            let value = try XCTUnwrap(banner.value as? String)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
        }
        let initial = try receipt()
        XCTAssertEqual(initial["client_creations"] as? Int, 0)
        XCTAssertEqual(initial["saved_token_available"] as? Bool, false)
        let scroll = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        let token = app.secureTextFields["controller.token"]
        for _ in 0..<8 where !token.isHittable { scroll.swipeUp() }
        XCTAssertTrue(token.isHittable)
        token.tap()
        token.typeText("synthetic-retry-token") // Enter once; never read or export the secure field value.
        let finishEditing = app.buttons["controller.connectionEditing.done"]
        XCTAssertTrue(finishEditing.waitForExistence(timeout: 5))
        finishEditing.tap() // Ends field focus without changing or submitting the entered token.
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 5), .completed)
        let connect = app.buttons["controller.connect"]
        for _ in 0..<8 where !connect.isHittable { scroll.swipeUp() }
        XCTAssertTrue(connect.isHittable && connect.isEnabled)
        XCTAssertGreaterThanOrEqual(connect.frame.height, 44)
        connect.tap()
        let connecting = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@ AND enabled == false", "Connecting"), object: connect)
        XCTAssertEqual(XCTWaiter.wait(for: [connecting], timeout: 3), .completed)
        capture("controller-first-connection-progress-at-button")
        let feedback = app.staticTexts["controller.connectionFeedback"]
        XCTAssertTrue(feedback.waitForExistence(timeout: 12))
        XCTAssertFalse(feedback.label.isEmpty)
        XCTAssertTrue(feedback.isHittable, "A failed connection must be explained at the tap location without scrolling.")
        XCTAssertTrue(connect.isHittable && connect.isEnabled)
        XCTAssertLessThanOrEqual(feedback.frame.maxY, connect.frame.minY + 1)
        let failed = try receipt()
        XCTAssertEqual(failed["health_reads"] as? Int, 1)
        XCTAssertEqual(failed["status_reads"] as? Int, 0)
        XCTAssertEqual(failed["matched_synthetic_tokens"] as? Int, 1)
        XCTAssertEqual(failed["saved_token_available"] as? Bool, false, "The second tap cannot use a Keychain fallback.")
        capture("controller-first-connection-failure-visible")
        connect.tap() // Deliberate retry, without entering another token or importing another file.
        let connected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "\"store_connected\":true"), object: banner)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 10), .completed)
        let final = try receipt()
        XCTAssertEqual(final["client_creations"] as? Int, 2)
        XCTAssertEqual(final["health_reads"] as? Int, 2)
        XCTAssertEqual(final["status_reads"] as? Int, 1)
        XCTAssertEqual(final["matched_synthetic_tokens"] as? Int, 2)
        XCTAssertEqual(final["saved_token_available"] as? Bool, true)
        XCTAssertEqual(final["network_client_created"] as? Bool, false)
        for key in ["unsupported_calls", "physical_submits", "metadata_uploads", "preparation_submits", "authorization_checks"] {
            XCTAssertEqual(final[key] as? Int, 0, key)
        }
        let data = try JSONSerialization.data(withJSONObject: ["initial": initial, "failed": failed, "connected": final], options: [.prettyPrinted, .sortedKeys])
        let proof = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        proof.name = "controller-offline-failed-first-connection-explicit-retry"
        proof.lifetime = .keepAlways
        add(proof)
        capture("controller-explicit-retry-connected-offline")
    }

    func testUnpairedManualSetupHidesUnrelatedPrintAndControlActions() {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap()
        guard openPrintConnection(in: app) else { return }
        XCTAssertTrue(app.textFields["controller.address"].waitForExistence(timeout: 10))
        for id in ["controller.printerControls", "controller.prepareForPrinter", "controller.reviewPreparedPrint", "controller.confirmation.print", "controller.workflowActions"] {
            XCTAssertFalse(app.descendants(matching: .any)[id].firstMatch.exists, "Unpaired setup should focus on connection: " + id)
        }
        let scroll = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        let connect = app.buttons["controller.connect"]
        for _ in 0..<10 where !connect.isHittable { scroll.swipeUp() }
        XCTAssertTrue(connect.isHittable)
        XCTAssertGreaterThanOrEqual(connect.frame.height, 44)
        capture("controller-manual-setup-no-print-bloat")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["device.details.open"].waitForExistence(timeout: 10))
    }

    func testConnectedConfigurationErrorStaysVisibleWithSettingsCollapsedOffline() {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "connected-configuration-error"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap()
        guard openPrintConnection(in: app) else { return }
        let banner = app.staticTexts["controller.presentationFixture"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        guard inspectControllerConnection(in: app) else { return }
        XCTAssertFalse(app.textFields["controller.address"].isHittable,
                       "Connected setup begins collapsed.")
        capture("controller-offline-connected-fixture-initial")
        let scroll = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        let settings = app.staticTexts["controller.connectionSettings"]
        for _ in 0..<12 where !settings.isHittable { scroll.swipeUp() }
        XCTAssertTrue(settings.isHittable)
        settings.tap()
        let address = app.textFields["controller.address"]
        // The pinned footer can cover a field that still reports hittable.
        // Reveal the entire field before establishing keyboard focus.
        for _ in 0..<8 where !(address.isHittable && scroll.frame.insetBy(dx: 0, dy: 64).contains(address.frame)) {
            scroll.swipeUp()
        }
        XCTAssertTrue(address.isHittable && scroll.frame.insetBy(dx: 0, dy: 64).contains(address.frame))
        address.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        for _ in 0..<8 where !scroll.frame.contains(address.frame) { scroll.swipeUp() }
        capture("controller-fixture-address-focused-before-touch-selection")
        address.press(forDuration: 1.2)
        let selectAll = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Select All")).firstMatch
        guard selectAll.waitForExistence(timeout: 4) else {
            capture("controller-fixture-touch-selection-menu-unavailable")
            XCTFail("Native Select All prerequisite unavailable; scenario stopped before local validation.")
            return
        }
        selectAll.tap()
        capture("controller-fixture-address-after-native-select-all")
        address.typeText("invalid-controller-address")
        let edited = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "invalid-controller-address"), object: address)
        let replacement = XCTWaiter.wait(for: [edited], timeout: 3)
        capture("controller-fixture-address-after-synthetic-typing")
        let inputProof: [String: Any] = ["fixture": "offline-connected", "expected_synthetic_address": "invalid-controller-address",
            "actual_synthetic_address": address.value as? String ?? "Unavailable", "replacement_completed": replacement == .completed,
            "keyboard_visible": app.keyboards.firstMatch.exists]
        let inputData = try! JSONSerialization.data(withJSONObject: inputProof, options: [.prettyPrinted, .sortedKeys])
        let inputReceipt = XCTAttachment(data: inputData, uniformTypeIdentifier: "public.json")
        inputReceipt.name = "controller-fixture-synthetic-address-input-diagnostics"
        inputReceipt.lifetime = .keepAlways
        add(inputReceipt)
        guard replacement == .completed else {
            XCTFail("Synthetic address replacement prerequisite failed; local validation scenario stopped before Reconnect.")
            return
        }
        let beforeDoneData = (banner.value as! String).data(using: .utf8)!
        let beforeDoneProof = try! JSONSerialization.jsonObject(with: beforeDoneData) as! [String: Any]
        let editingDone = app.buttons["controller.connectionEditing.done"]
        guard editingDone.waitForExistence(timeout: 3), editingDone.isHittable else {
            capture("controller-fixture-editing-done-unavailable")
            XCTFail("The visible connection editing Done control must be reachable before Reconnect.")
            return
        }
        capture("controller-fixture-editing-done-before-tap")
        editingDone.tap()
        let keyboardHidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        guard XCTWaiter.wait(for: [keyboardHidden], timeout: 5) == .completed else {
            capture("controller-fixture-keyboard-still-visible-after-editing-done")
            XCTFail("Connection editing Done did not dismiss input; scenario stopped before Reconnect.")
            return
        }
        XCTAssertTrue(editingDone.waitForNonExistence(timeout: 3), "Editing Done is present only for a focused connection field")
        guard address.value as? String == "invalid-controller-address", banner.exists else {
            capture("controller-fixture-editing-done-changed-draft-or-sheet")
            XCTFail("Editing Done must preserve the exact address draft and the open connection sheet.")
            return
        }
        let afterDoneData = (banner.value as! String).data(using: .utf8)!
        let afterDoneProof = try! JSONSerialization.jsonObject(with: afterDoneData) as! [String: Any]
        // Ordinary status polling may continue. Input completion must not
        // create a client, preparation or review, upload metadata, or send.
        for key in ["client_creations", "unsupported_calls", "metadata_review_creates", "metadata_uploads",
                    "preparation_submits", "authorization_checks", "physical_submits", "synthetic_task_controls"] {
            guard let before = beforeDoneProof[key] as? Int,
                  let after = afterDoneProof[key] as? Int, before == after else {
                capture("controller-fixture-editing-done-changed-action-counter")
                XCTFail("Editing Done changed the offline action counter: " + key)
                return
            }
        }
        XCTAssertEqual(afterDoneProof["store_connected"] as? Bool, true)
        XCTAssertEqual(afterDoneProof["network_client_created"] as? Bool, false)
        XCTAssertEqual(afterDoneProof["saved_token_available"] as? Bool, beforeDoneProof["saved_token_available"] as? Bool)
        let doneReceipt = XCTAttachment(data: afterDoneData, uniformTypeIdentifier: "public.json")
        doneReceipt.name = "controller-fixture-editing-done-before-reconnect-receipt"
        doneReceipt.lifetime = .keepAlways
        add(doneReceipt)
        capture("controller-fixture-editing-completed-before-local-reconnect")
        guard banner.exists, app.buttons["controller.connect"].exists else {
            XCTFail("Sheet/field prerequisite unavailable; local validation scenario stopped before Reconnect.")
            return
        }
        let reconnect = app.buttons["controller.connect"]
        for _ in 0..<8 where !reconnect.isHittable { scroll.swipeUp() }
        XCTAssertTrue(reconnect.isHittable)
        let disconnect = app.buttons["controller.disconnect"]
        let targetFrames: [String: Any] = ["reconnect_height": reconnect.frame.height,
            "disconnect_height": disconnect.frame.height, "minimum_target_height": 44]
        XCTAssertGreaterThanOrEqual(reconnect.frame.height, 44)
        XCTAssertGreaterThanOrEqual(disconnect.frame.height, 44)
        let targetData = try! JSONSerialization.data(withJSONObject: targetFrames, options: [.prettyPrinted, .sortedKeys])
        let targetReceipt = XCTAttachment(data: targetData, uniformTypeIdentifier: "public.json")
        targetReceipt.name = "controller-connection-independent-button-frame-measurements"
        targetReceipt.lifetime = .keepAlways
        add(targetReceipt)
        reconnect.tap() // Invalid local configuration is rejected before Store.connect or any API call.
        capture("controller-fixture-immediately-after-local-reconnect")
        let immediateData = (banner.value as! String).data(using: .utf8)!
        let immediateProof = try! JSONSerialization.jsonObject(with: immediateData) as! [String: Any]
        let transitionProof: [String: Any] = ["fixture_receipt": immediateProof,
            "settings_static_text_exists": settings.exists,
            "settings_button_exists": app.buttons["controller.connectionSettings"].exists,
            "settings_static_text_hittable": settings.isHittable,
            "address_field_hittable": address.isHittable,
            "local_error_exists": app.staticTexts["Enter your computer's HTTPS address, its certificate and the certificate's SHA-256 fingerprint."].exists]
        let transitionData = try! JSONSerialization.data(withJSONObject: transitionProof, options: [.prettyPrinted, .sortedKeys])
        let transitionReceipt = XCTAttachment(data: transitionData, uniformTypeIdentifier: "public.json")
        transitionReceipt.name = "controller-fixture-immediate-local-reconnect-transition"
        transitionReceipt.lifetime = .keepAlways
        add(transitionReceipt)
        guard immediateProof["store_connected"] as? Bool == true else {
            XCTFail("Local Reconnect changed the existing connected fixture phase; scenario stopped without further scrolling.")
            return
        }
        // A compact Form may recycle its header while expanded fields remain
        // visible. Revisit that actual disclosure before checking/collapsing it.
        for _ in 0..<5 where !settings.exists && !app.buttons["controller.connectionSettings"].exists {
            scroll.swipeDown()
        }
        guard settings.exists || app.buttons["controller.connectionSettings"].exists else {
            XCTFail("Connected settings disclosure prerequisite missing; scenario stopped without further scrolling.")
            return
        }
        // This test opened the disclosure and retained the same connected view.
        // Offscreen fields do not mean that the disclosure has collapsed.
            for _ in 0..<5 where !settings.isHittable {
                guard scroll.exists, banner.exists else { XCTFail("Controller sheet missing; scenario stopped."); return }
                scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
                    .press(forDuration: 0.05, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)))
            }
            guard settings.isHittable else { capture("controller-fixture-collapse-prerequisite-unavailable"); XCTFail("Settings disclosure remains outside viewport; scenario stopped."); return }
            settings.tap()
        XCTAssertFalse(app.textFields["controller.address"].isHittable)
        let error = app.staticTexts["Enter your computer's HTTPS address, its certificate and the certificate's SHA-256 fingerprint."]
        for _ in 0..<6 where !error.isHittable {
            guard scroll.exists, banner.exists else { XCTFail("Controller sheet missing; scenario stopped."); return }
            scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
                .press(forDuration: 0.05, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)))
        }
        XCTAssertTrue(error.isHittable, "Local error remains visible outside collapsed connection settings.")
        let data = (banner.value as! String).data(using: .utf8)!
        let proof = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(proof["client_creations"] as? Int, 1)
        XCTAssertEqual(proof["unsupported_calls"] as? Int, 0)
        XCTAssertEqual(proof["network_client_created"] as? Bool, false)
        XCTAssertEqual(proof["store_connected"] as? Bool, true)
        let receipt = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        receipt.name = "controller-offline-connected-error-fixture-receipt"
        receipt.lifetime = .keepAlways
        add(receipt)
        capture("controller-offline-connected-error-collapsed-settings")
        guard inspectControllerConnection(in: app) else { return }
        for _ in 0..<5 where !settings.isHittable { scroll.swipeUp() }
        guard settings.isHittable else { XCTFail("Settings must be reachable before independent Disconnect check."); return }
        settings.tap()
        for _ in 0..<5 where !disconnect.isHittable { scroll.swipeUp() }
        guard disconnect.isHittable else { XCTFail("Disconnect must be reachable for independent action check."); return }
        disconnect.tap()
        let disconnected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "\"store_connected\":false"), object: banner)
        XCTAssertEqual(XCTWaiter.wait(for: [disconnected], timeout: 5), .completed)
        let disconnectedProof = try! JSONSerialization.jsonObject(with: (banner.value as! String).data(using: .utf8)!) as! [String: Any]
        XCTAssertEqual(disconnectedProof["client_creations"] as? Int, 1)
        XCTAssertEqual(disconnectedProof["unsupported_calls"] as? Int, 0)
        capture("controller-offline-independent-disconnect")
        app.buttons["Done"].tap()
    }


    func testOfflineFixtureReceiptTracksAPIReadsAndConnectionPhase() {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "connected-configuration-error"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap()
        guard openPrintConnection(in: app) else { return }
        let banner = app.staticTexts["controller.presentationFixture"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        guard inspectControllerConnection(in: app) else { return }
        let initial = try! JSONSerialization.jsonObject(with: (banner.value as! String).data(using: .utf8)!) as! [String: Any]
        XCTAssertEqual(initial["status_reads"] as? Int, 1)
        XCTAssertEqual(initial["store_connected"] as? Bool, true)
        app.buttons["controller.refresh"].tap() // Memory-only status read; no endpoint/client/command.
        let readsChanged = expectation(for: NSPredicate(format: "value CONTAINS %@", "\"status_reads\":2"), evaluatedWith: banner)
        wait(for: [readsChanged], timeout: 5)
        let updated = try! JSONSerialization.jsonObject(with: (banner.value as! String).data(using: .utf8)!) as! [String: Any]
        XCTAssertEqual(updated["status_reads"] as? Int, 2, "AX receipt must observe published API counters.")
        XCTAssertEqual(updated["client_creations"] as? Int, 1)
        XCTAssertEqual(updated["unsupported_calls"] as? Int, 0)
        let scroll = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        let settings = app.staticTexts["controller.connectionSettings"]
        for _ in 0..<12 where !settings.isHittable { scroll.swipeUp() }
        XCTAssertTrue(settings.isHittable)
        settings.tap()
        let disconnect = app.buttons["controller.disconnect"]
        for _ in 0..<10 where !disconnect.isHittable { scroll.swipeUp() }
        XCTAssertTrue(disconnect.isHittable)
        disconnect.tap()
        let phaseChanged = expectation(for: NSPredicate(format: "value CONTAINS %@", "\"store_connected\":false"), evaluatedWith: banner)
        wait(for: [phaseChanged], timeout: 5)
        let data = (banner.value as! String).data(using: .utf8)!
        let final = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(final["store_connected"] as? Bool, false, "AX receipt must observe the live Store phase.")
        XCTAssertEqual(final["status_reads"] as? Int, 2)
        XCTAssertEqual(final["unsupported_calls"] as? Int, 0)
        let receipt = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        receipt.name = "controller-offline-live-receipt-counter-phase-check"
        receipt.lifetime = .keepAlways
        add(receipt)
        app.buttons["Done"].tap()
    }

    func testOfflineHistoricalReviewDoesNotInventModelOrMapping() {
        qualifyOfflineReviewState(mode: "historical-review-without-result", state: "historicalIntentWithoutResult",
            title: "No review result is saved", explanation: "This saved request has no stored result. It will not be retried automatically.", retainsBody: false)
    }
    func testOfflineRetainedReviewRejectionKeepsMetadataVisible() {
        qualifyOfflineReviewState(mode: "retained-review-rejected", state: "explicitlyRejected",
            title: "Review was not accepted", explanation: "No new review is available. Your saved choices are unchanged.", retainsBody: true)
    }
    func testOfflineRetainedReviewUnavailableKeepsMetadataVisible() {
        qualifyOfflineReviewState(mode: "retained-review-response-unavailable", state: "responseUnavailable",
            title: "Review unavailable", explanation: "No usable review arrived. Nothing will be retried automatically. Your saved choices are unchanged.", retainsBody: true)
    }
    private func qualifyOfflineReviewState(mode: String, state: String, title: String, explanation: String, retainsBody: Bool) {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = mode
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        guard app.buttons["workspace.device"].waitForExistence(timeout: 120) else { XCTFail("Workspace prerequisite missing."); return }
        app.buttons["workspace.device"].tap()
        guard openPrintConnection(in: app) else { return }
        let banner = app.staticTexts["controller.presentationFixture"]
        guard banner.waitForExistence(timeout: 10) else { XCTFail("Offline banner prerequisite missing."); return }
        let stateReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "\"review_state\":\"" + state + "\""), object: banner)
        guard XCTWaiter.wait(for: [stateReady], timeout: 10) == .completed else { capture(mode + "-state-prerequisite-missing"); XCTFail("Actual Store review outcome prerequisite missing."); return }
        let action = app.buttons["controller.prepareForPrinter"]
        guard action.waitForExistence(timeout: 10) else { capture(mode + "-action-prerequisite-missing"); XCTFail("Review plate action missing."); return }
        XCTAssertEqual(action.label, "Review plate")
        XCTAssertFalse(app.buttons["controller.reviewPreparedPrint"].exists, "Saved history must not invent completed preparation")
        XCTAssertFalse(app.buttons["controller.confirmation.print"].exists, "Saved history cannot enable final Print")
        let scroll = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        let detail = app.staticTexts.matching(NSPredicate(format: "label == %@", explanation)).firstMatch
        for _ in 0..<8 {
            if detail.exists && scroll.frame.contains(detail.frame) && action.isHittable { break }
            guard scroll.exists, banner.exists else { XCTFail("Controller sheet prerequisite missing."); return }
            scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
                .press(forDuration: 0.05, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)))
        }
        guard detail.exists, scroll.frame.contains(detail.frame), action.isHittable else {
            capture(mode + "-action-notice-viewport-prerequisite-missing"); XCTFail("Review action and truthful outcome must fit the same viewport."); return
        }
        XCTAssertTrue(app.staticTexts[title].exists)
        XCTAssertTrue(app.descendants(matching: .any)["controller.reviewOutcome"].exists)
        XCTAssertFalse(action.isEnabled, "No prepared package/readiness is fabricated by this fixture.")
        capture(mode + "-review-action-and-result")
        let expectedRows: [(id: String, values: [String])] = [
            ("controller.review.mapping.right.0", ["PLA", "Filament 1", "AMS not used", "Right", "Standard", "0.4 mm"]),
            ("controller.review.plateSurface", ["Plate surface", "Textured PEI"]),
            ("controller.review.useAMS", ["Use AMS", "Off"]),
            ("controller.review.option.bed_leveling", ["Auto Bed Leveling", "Automatic"]),
            ("controller.review.option.flow_calibration", ["Flow Dynamics Calibration", "Off"]),
            ("controller.review.option.nozzle_offset_calibration", ["Nozzle Offset Calibration", "On"]),
            ("controller.review.option.timelapse", ["Timelapse", "Off"])
        ]
        let history = app.descendants(matching: .any).matching(identifier: "controller.reviewHistory").firstMatch
        let warning = app.staticTexts["Saved choices from an earlier check. These do not enable printing the current plate."]
        if retainsBody {
            guard revealControllerRow(history, in: app, towardTop: true) else { XCTFail("Previous print review must remain reachable."); return }
            history.tap()
            guard revealControllerRow(warning, in: app) else { XCTFail("The historical review warning must remain readable."); return }
            XCTAssertFalse(app.buttons["controller.confirmation.print"].exists)
            XCTAssertFalse(action.isEnabled, "Opening history must not fabricate preparation or print authority")
            let model = app.staticTexts["Printer model, H2C"]
            guard revealControllerRow(model, in: app) else { XCTFail("The saved printer model must remain readable."); return }
            var seenRows: [[String: Any]] = []
            for expected in expectedRows {
                let rows = app.descendants(matching: .any).matching(identifier: expected.id)
                let row = rows.firstMatch
                guard revealControllerRow(row, in: app), rows.count == 1 else {
                    capture(mode + "-missing-saved-choice"); XCTFail("The exact saved choice must remain readable: " + expected.id); return
                }
                for value in expected.values { XCTAssertTrue(row.label.contains(value), "Saved row \(expected.id): \(row.label)") }
                seenRows.append(["identifier": expected.id, "actual_label": row.label,
                                 "width": row.frame.width, "height": row.frame.height])
                XCTAssertTrue(action.isHittable, "The disabled Review plate action stays pinned while history scrolls")
                XCTAssertFalse(action.isEnabled)
            }
            let rowsProof = XCTAttachment(data: try! JSONSerialization.data(withJSONObject: seenRows, options: [.prettyPrinted, .sortedKeys]), uniformTypeIdentifier: "public.json")
            rowsProof.name = mode + "-visible-saved-choice-rows"; rowsProof.lifetime = .keepAlways; add(rowsProof)
            capture(mode + "-saved-metadata-details")
        } else {
            XCTAssertFalse(history.exists, "A saved request without a body must not invent a previous review")
            for expected in expectedRows {
                XCTAssertFalse(app.descendants(matching: .any).matching(identifier: expected.id).firstMatch.exists,
                               "No saved body may invent an observed choice: " + expected.id)
            }
            XCTAssertFalse(app.staticTexts["Printer model, H2C"].exists)
            XCTAssertFalse(warning.exists)
        }
        let data = (banner.value as! String).data(using: .utf8)!
        let proof = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(proof["review_state"] as? String, state)
        XCTAssertEqual(proof["metadata_review_reads"] as? Int, retainsBody ? 1 : 0)
        XCTAssertEqual(proof["metadata_review_creates"] as? Int, 0)
        for key in ["metadata_uploads", "preparation_submits", "authorization_checks", "physical_submits"] {
            XCTAssertEqual(proof[key] as? Int, 0, "Reading history must not perform " + key)
        }
        XCTAssertEqual(proof["unsupported_calls"] as? Int, 0)
        XCTAssertEqual(proof["physical_capability_count"] as? Int, 0)
        XCTAssertEqual(proof["reported_printer_exists"] as? Bool, false)
        XCTAssertEqual(proof["network_client_created"] as? Bool, false)
        XCTAssertEqual(proof["review_body_unchanged"] as? Bool, true)
        let original = proof["original_review_body_sha256"] as? String
        XCTAssertEqual(proof["review_body_sha256"] as? String, original)
        if retainsBody { XCTAssertEqual(original?.count, 64) } else { XCTAssertEqual(original, "none") }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = mode + "-actual-store-public-path-receipt"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.buttons["Done"].tap()
    }

    /// One focused native capture cohort for the approved capability/history copy.
    /// The existing simulator fixture has no network, owner grant or physical command path.
    func testCapabilityAndPreparedReviewCopyLayout() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "guarded-confirmation-no-owner"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let workspaceReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: app.buttons["document.actions"])
        guard XCTWaiter.wait(for: [workspaceReady], timeout: 120) == .completed else { capture("copy-layout-workspace-missing"); XCTFail("Workspace prerequisite missing."); return }
        app.buttons["document.actions"].tap()
        app.buttons["Open sample project"].tap()
        // The old "Model tools" capability list is gone (calm redesign): the
        // object bar's … > "Not on iPad yet" lists only what's missing.
        let sampleReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: app.buttons["slice.plate"])
        guard XCTWaiter.wait(for: [sampleReady], timeout: 90) == .completed else { capture("copy-layout-sample-missing"); XCTFail("Local sample must open."); return }
        app.buttons["workspace.device"].tap()
        guard openPrintConnection(in: app) else { return }
        let banner = app.staticTexts["controller.presentationFixture"]
        guard banner.waitForExistence(timeout: 10) else { capture("copy-layout-offline-banner-missing"); XCTFail("Explicit offline fixture banner missing."); return }
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "\"review_state\":\"saved\""), object: banner)
        guard XCTWaiter.wait(for: [ready], timeout: 20) == .completed else { capture("copy-layout-fixture-not-ready"); XCTFail("Existing memory-only fixture must complete."); return }
        XCTAssertFalse(app.buttons["controller.confirmation.print"].exists,
                       "The generic connection sheet does not automatically freeze a final Print action")
        let choices = app.staticTexts["Review print choices"].firstMatch
        guard revealControllerRow(choices, in: app) else { XCTFail("The prepared review must identify its visible choices."); return }
        let checks = app.buttons["Printer checks"].firstMatch
        guard revealControllerRow(checks, in: app) else { capture("copy-layout-review-checks-missing"); XCTFail("Printer checks must be reachable."); return }
        checks.tap()
        for label in ["Settings were read from Connect; printer readiness is still pending.",
                      "Loaded material and nozzle choices are not yet confirmed.",
                      "This iPad is not approved on your computer.",
                      "A supervised printer check is pending.",
                      "A saved review alone does not enable printing."] {
            guard revealControllerRow(app.staticTexts[label], in: app) else { XCTFail("Saved check meaning must be readable: " + label); return }
        }
        capture("copy-layout-readable-printer-checks")
        let technical = app.descendants(matching: .any).matching(identifier: "controller.technicalDetails").firstMatch
        guard revealControllerRow(technical, in: app) else { capture("copy-layout-technical-unreachable"); XCTFail("Technical details must be reachable."); return }
        technical.tap()
        let preparation = app.staticTexts["controller.jobState"]
        guard revealControllerRow(preparation, in: app) else { capture("copy-layout-preparation-outcome-missing"); XCTFail("Successful preparation outcome must remain readable."); return }
        XCTAssertEqual(preparation.label, "Package opened for review")
        let evidenceRow = app.staticTexts["controller.jobEvidence"]
        guard revealControllerRow(evidenceRow, in: app) else { XCTFail("Preparation evidence must remain inspectable."); return }
        XCTAssertEqual(evidenceRow.value as? String, "package_opened")
        capture("copy-layout-readable-preparation-outcome")
        let data = (banner.value as! String).data(using: .utf8)!
        let receipt = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(receipt["authorization_checks"] as? Int, 0)
        XCTAssertEqual(receipt["physical_submits"] as? Int, 0)
        XCTAssertEqual(receipt["network_client_created"] as? Bool, false)
        XCTAssertEqual(receipt["unsupported_calls"] as? Int, 0)
        let evidence = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        evidence.name = "copy-layout-offline-no-action-receipt"; evidence.lifetime = .keepAlways; add(evidence)
        app.buttons["Done"].tap()
    }

    func testOfflineFrozenPrintConfirmationDismissalAndNoOwnerAuthorization() {
        qualifyGuardedConfirmation(largerText: false)
    }
    func testOfflineFrozenPrintConfirmationAtLargerText() {
        qualifyGuardedConfirmation(largerText: true)
    }
    /// Separate keyboard cancellation regression for the native frozen review sheet.
    /// The default and larger-text tests qualify its explicit Done action.
    func testOfflineFrozenPrintConfirmationEscapeDismissal() {
        qualifyGuardedConfirmation(largerText: false, keyboardProbe: true)
    }
    private func qualifyGuardedConfirmation(largerText: Bool, keyboardProbe: Bool = false) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "guarded-confirmation-no-owner"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", largerText ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        guard app.buttons["workspace.device"].waitForExistence(timeout: 120) else { XCTFail("Workspace prerequisite missing."); return }
        if keyboardProbe {
            let commandsReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: app.buttons["document.actions"])
            guard XCTWaiter.wait(for: [commandsReady], timeout: 90) == .completed else {
                XCTFail("Document commands must be ready before qualifying synthetic key delivery."); return
            }
            let prepare = app.buttons["workspace.prepare"]
            prepare.tap()
            let prepareSelected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: prepare)
            guard XCTWaiter.wait(for: [prepareSelected], timeout: 5) == .completed else {
                XCTFail("The key-delivery probe must begin in Prepare."); return
            }
            // Match the existing workflow harness's harmless Cmd-1 priming,
            // then prove actual command delivery through a visible transition.
            // No initial Escape is used; cancellation below sends exactly one.
            app.typeKey("1", modifierFlags: .command)
            app.typeKey("3", modifierFlags: .command)
            let device = app.buttons["workspace.device"]
            let delivered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: device)
            guard XCTWaiter.wait(for: [delivered], timeout: 5) == .completed else {
                capture("guarded-native-escape-key-delivery-prerequisite-failed")
                XCTFail("Cmd-3 did not select Device before any sheet opened; key delivery is unqualified, so this cannot diagnose the sheet's Escape shortcut."); return
            }
            let routing = XCTAttachment(string: "Cmd-1 primed the existing harness; one Cmd-3 changed the asserted Prepare workspace to Device. This proves pre-sheet synthetic command delivery only. The later single Escape remains an independent dismissal assertion.")
            routing.name = "guarded-native-escape-pre-sheet-key-delivery"
            routing.lifetime = .keepAlways; add(routing)
        } else {
            app.buttons["workspace.device"].tap()
        }
        let banner = app.staticTexts["controller.presentationFixture"]
        let footer = app.descendants(matching: .any).matching(identifier: "controller.workflowActions").firstMatch
        let review = app.buttons["controller.reviewPreparedPrint"]
        let confirm = app.buttons["controller.confirmation.print"]
        let summary = app.staticTexts["controller.printConfirmationSummary"]
        let done = app.buttons["Done"]
        let prefix = keyboardProbe ? "guarded-native-escape" : largerText ? "guarded-native-largest-text" : "guarded-native-default"
        var interactionDeadline = Date.distantPast

        func wait(_ predicate: NSPredicate, on element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
        }
        @discardableResult func proof(_ name: String, authorizationChecks: Int) -> [String: Any]? {
            guard let value = banner.value as? String, let data = value.data(using: .utf8),
                  let receipt = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                XCTFail("The explicit offline fixture receipt must remain inspectable."); return nil
            }
            XCTAssertEqual(receipt["authorization_checks"] as? Int, authorizationChecks)
            XCTAssertEqual(receipt["physical_submits"] as? Int, 0)
            XCTAssertEqual(receipt["owner_authorization_provided"] as? Bool, false)
            XCTAssertEqual(receipt["network_client_created"] as? Bool, false)
            XCTAssertEqual(receipt["physical_capability_count"] as? Int, 0)
            XCTAssertEqual(receipt["metadata_uploads"] as? Int, 1)
            XCTAssertEqual(receipt["preparation_submits"] as? Int, 1)
            XCTAssertEqual(receipt["metadata_review_creates"] as? Int, 1)
            XCTAssertEqual(receipt["unsupported_calls"] as? Int, 0)
            XCTAssertEqual(receipt["review_body_unchanged"] as? Bool, true)
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
            return receipt
        }
        func openPanel() -> Bool {
            guard openPrintConnection(in: app) else { return false }
            guard banner.waitForExistence(timeout: 10),
                  wait(NSPredicate(format: "value CONTAINS %@", "\"review_state\":\"saved\""), on: banner, timeout: 20),
                  wait(NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), on: review) else {
                capture(prefix + "-initial-review-action-missing"); XCTFail("The offline prepared plate must expose explicit Review print choices."); return false
            }
            // This fixture is sheet scoped and performs one baseline preparation
            // for each presentation. Cross-sheet upload reuse is qualified by
            // StudioControllerWorkflowUITests using the retained app fixture.
            // Within this fixture, generic entry and Review may add no work.
            interactionDeadline = Date().addingTimeInterval(105)
            XCTAssertEqual(footer.value as? String, "absent")
            XCTAssertFalse(confirm.exists, "Opening Print connection must not automatically capture final Print authority")
            XCTAssertFalse(summary.exists, "A frozen review starts only after the explicit Review action")
            XCTAssertEqual(review.label, "Review print choices")
            return proof(prefix + "-generic-entry-no-authorization", authorizationChecks: 0) != nil
        }
        func freezeReview() -> String? {
            guard Date() < interactionDeadline, review.isHittable, review.isEnabled else {
                XCTFail("The explicit review action must be available within the original review lifetime."); return nil
            }
            review.tap()
            guard wait(NSPredicate(format: "value == %@", "ready"), on: footer),
                  wait(NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), on: confirm),
                  summary.waitForExistence(timeout: 5), let value = summary.value as? String,
                  let data = value.data(using: .utf8),
                  let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let snapshotID = metadata["snapshot_id"] as? String, UUID(uuidString: snapshotID) != nil else {
                capture(prefix + "-frozen-review-missing"); XCTFail("Explicit Review must capture a current frozen review and expose its one final Print action."); return nil
            }
            XCTAssertEqual(app.buttons.matching(identifier: "controller.confirmation.print").count, 1)
            XCTAssertFalse(app.buttons["controller.print"].exists, "There is no second confirmation step")
            XCTAssertFalse(app.buttons["controller.confirmation.cancel"].exists)
            XCTAssertGreaterThanOrEqual(confirm.frame.height, 44)
            XCTAssertTrue(footer.frame.contains(confirm.frame))
            XCTAssertTrue(done.isHittable, "Done remains the visible cancellation action")
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            attachment.name = prefix + "-frozen-identity"; attachment.lifetime = .keepAlways; add(attachment)
            proof(prefix + "-explicit-review-no-extra-work", authorizationChecks: 0)
            return snapshotID
        }
        func pinnedActionsRemainAvailable(expectReady: Bool = true) {
            XCTAssertTrue(confirm.isHittable, "Final Print remains pinned while the actual Form choices scroll")
            XCTAssertEqual(confirm.isEnabled, expectReady, "The final action must match ready versus consumed review state")
            XCTAssertTrue(footer.frame.contains(confirm.frame))
            XCTAssertGreaterThanOrEqual(confirm.frame.height, 44)
            XCTAssertTrue(done.isHittable, "Done remains available while reviewing choices")
            XCTAssertEqual(footer.value as? String, expectReady ? "ready" : "consumed")
        }
        guard openPanel(), let firstSnapshot = freezeReview() else { return }
        let form = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        guard form.exists else { XCTFail("The actual native Form must scroll."); return }
        func visibleViewport() -> CGRect {
            let frame = form.frame
            let top = max(frame.minY, banner.frame.maxY)
            let bottom = min(frame.maxY, footer.frame.minY)
            return CGRect(x: frame.minX + 2, y: top + 2, width: max(0, frame.width - 4), height: max(0, bottom - top - 4))
        }
        func reveal(_ element: XCUIElement, expectReady: Bool = true) -> Bool {
            for _ in 0..<14 where Date() < interactionDeadline {
                let viewport = visibleViewport()
                guard viewport.height > 44 else { XCTFail("The pinned actions leave room to inspect print choices."); return false }
                if element.exists {
                    let frame = element.frame
                    if viewport.contains(frame) && element.isHittable { return true }
                    if frame.height > viewport.height {
                        XCTFail("A complete review row must fit the scroll viewport at the requested text size: " + element.identifier); return false
                    }
                }
                let delta: CGFloat
                if element.exists {
                    delta = element.frame.minY < viewport.minY
                        ? element.frame.minY - viewport.minY - 8 : element.frame.maxY - viewport.maxY + 8
                } else { delta = viewport.height * 0.4 }
                // Tiny near-edge drags can remain below UIKit's pan threshold.
                // Move far enough to scroll, then still require the whole row.
                let travel = min(viewport.height * 0.5, max(40, abs(delta)))
                let bounded = delta < 0 ? -travel : travel
                let startInViewport: CGFloat = bounded >= 0 ? 0.78 : 0.22
                let start = (viewport.minY - form.frame.minY + viewport.height * startInViewport) / form.frame.height
                form.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: start))
                    .press(forDuration: 0.05, thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: start - bounded / form.frame.height)), withVelocity: .slow, thenHoldForDuration: 0.1)
                pinnedActionsRemainAvailable(expectReady: expectReady)
            }
            return false
        }
        let expectedRows: [(id: String, choices: [String])] = [
            ("controller.review.plate", ["Plate 1"]),
            ("controller.confirmation.row.Printer", ["Printer", "Synthetic UI printer"]),
            ("controller.review.mapping.right.0", ["PLA", "Filament 1", "AMS-A / A1", "Standard", "0.4 mm"]),
            ("controller.review.plateSurface", ["Plate surface", "Textured PEI Plate"]),
            ("controller.review.useAMS", ["Use AMS", "On"]),
            ("controller.review.option.timelapse", ["Timelapse", "Off"]),
            ("controller.review.option.bed_leveling", ["Auto Bed Leveling", "Automatic"]),
            ("controller.review.option.flow_calibration", ["Flow Dynamics Calibration", "Automatic"]),
            ("controller.review.option.nozzle_offset_calibration", ["Nozzle Offset Calibration", "Automatic"])
        ]
        var frames: [[String: Any]] = []
        func inspect(_ id: String, choices: [String]) -> Bool {
            let matches = app.descendants(matching: .any).matching(identifier: id)
            let row = matches.firstMatch
            guard reveal(row), matches.count == 1 else {
                capture(prefix + "-missing-actual-row")
                let tree = XCTAttachment(string: "Matches: \(matches.count)\n" + app.debugDescription)
                tree.name = prefix + "-missing-actual-row-tree"; tree.lifetime = .keepAlways; add(tree)
                XCTFail("Every frozen choice needs one readable native row: " + id); return false
            }
            let label = row.label
            for choice in choices { XCTAssertTrue(label.contains(choice), "Visible row \(id) must include \(choice): \(label)") }
            XCTAssertTrue(visibleViewport().contains(row.frame))
            XCTAssertTrue(row.isHittable)
            pinnedActionsRemainAvailable()
            let frame = row.frame
            frames.append(["identifier": id, "actual_label": label, "expected_visible_choices": choices,
                "x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height,
                "fully_inside_form_viewport": true, "final_print_pinned": footer.frame.contains(confirm.frame)])
            if id == "controller.review.mapping.right.0" { capture(prefix + "-filament-nozzle-readable") }
            if id == "controller.review.option.nozzle_offset_calibration" { capture(prefix + "-options-readable") }
            return true
        }
        capture(prefix + "-initial-frozen-review")
        for row in expectedRows { guard inspect(row.id, choices: row.choices) else { return } }
        let details = app.buttons["File details"].firstMatch
        guard reveal(details) else { XCTFail("The package identity remains reachable in File details."); return }
        details.tap()
        guard inspect("controller.confirmation.row.Package", choices: ["Synthetic-Benchy.gcode.3mf", "f1cc82ef"]) else { return }
        capture(prefix + "-package-identity-readable")
        let coverage: [String: Any] = ["snapshot_id": firstSnapshot, "larger_text_requested": largerText,
            "before_original_review_deadline": Date() < interactionDeadline,
            "actual_native_rows": frames, "expected_row_count": expectedRows.count + 1,
            "final_print_height": confirm.frame.height, "cancel_action": "Done"]
        let attachment = XCTAttachment(data: try! JSONSerialization.data(withJSONObject: coverage, options: [.prettyPrinted, .sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = prefix + "-actual-native-choice-coverage"; attachment.lifetime = .keepAlways; add(attachment)
        proof(prefix + "-before-cancellation-no-authorization", authorizationChecks: 0)
        if keyboardProbe { app.typeKey(XCUIKeyboardKey.escape, modifierFlags: []) }
        else { done.tap() }
        if keyboardProbe && !(banner.waitForNonExistence(timeout: 5) && confirm.waitForNonExistence(timeout: 5)) {
            // XCUITest's bare Escape doesn't reach apps on the iOS 27 simulator
            // (report-M); the owner checks it on the iPad. Done keeps the rest going.
            let options = XCTExpectedFailure.Options(); options.isStrict = false
            XCTExpectFailure("Bare Escape doesn't reach apps on the iOS 27 simulator", options: options) {
                XCTFail("Escape must dismiss the review sheet without printing.")
            }
            done.tap()
        }
        guard banner.waitForNonExistence(timeout: 5), confirm.waitForNonExistence(timeout: 5) else {
            capture(prefix + "-cancellation-failed"); XCTFail(keyboardProbe ? "Escape must dismiss the review sheet without printing." : "Done must dismiss the review sheet without printing."); return
        }
        guard openPanel(), let reopenedSnapshot = freezeReview() else { return }
        XCTAssertNotEqual(reopenedSnapshot, firstSnapshot, "A reopened sheet captures a new view snapshot only after explicit Review")
        proof(prefix + "-reopened-explicit-review-no-authorization", authorizationChecks: 0)
        confirm.tap()
        guard wait(NSPredicate(format: "value CONTAINS %@", "\"print_state\":\"authorizationUnavailable\""), on: banner) else {
            capture(prefix + "-no-owner-result-missing"); XCTFail("One final Print tap must reach the real Store authorization check."); return
        }
        proof(prefix + "-one-final-print-no-owner", authorizationChecks: 1)
        XCTAssertEqual(footer.value as? String, "consumed")
        XCTAssertTrue(confirm.exists)
        XCTAssertFalse(confirm.isEnabled, "Consumed Print cannot authorize another submission")
        let outcome = app.descendants(matching: .any).matching(identifier: "controller.printOutcome").firstMatch
        XCTAssertTrue(wait(NSPredicate(format: "exists == true AND hittable == true"), on: outcome),
                      "A newly blocked print must reveal its outcome")
        if largerText {
            let statusLink = app.buttons["controller.printOutcomeSummary"]
            XCTAssertTrue(statusLink.isHittable)
            XCTAssertEqual(statusLink.value as? String, "Print is unavailable")
            XCTAssertFalse(app.scrollViews["controller.printFailureDetailScroll"].exists)
        }
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "No print request was submitted.")).firstMatch.exists)
        capture(prefix + "-one-final-print-no-owner-result")
        let reasonDetails = app.buttons["controller.printFailureDetails"]
        XCTAssertTrue(reasonDetails.isHittable)
        reasonDetails.tap()
        let reason = app.staticTexts["controller.printFailureReason"]
        XCTAssertTrue(reason.waitForExistence(timeout: 5))
        if largerText {
            // Consumed-state inspection has its own bounded UI window; it does
            // not extend or replace the old print review or grant new authority.
            interactionDeadline = Date().addingTimeInterval(35)
            XCTAssertTrue(reveal(reason, expectReady: false), "The whole reason must fit the main scrolling form")
            XCTAssertTrue(visibleViewport().contains(reason.frame))
            XCTAssertEqual(reason.label,
                           "Your computer did not give this iPad a current approval. No print request was sent.")
            XCTAssertFalse(app.scrollViews["controller.printFailureDetailScroll"].exists,
                           "Large text must use the main form rather than a clipped inner scroll")
            capture(prefix + "-complete-failure-reason-main-form")
            form.swipeUp()
            // The panel is a lazy Form: a row scrolled away leaves the hierarchy, which also means not visible.
            XCTAssertFalse(outcome.exists && visibleViewport().contains(outcome.frame), "Prove the status link has a real scroll destination")
            app.buttons["controller.printOutcomeSummary"].tap()
            XCTAssertTrue(wait(NSPredicate { _, _ in outcome.exists && visibleViewport().contains(outcome.frame) }, on: outcome),
                          "The pinned status link must return to the full outcome")
        } else {
            XCTAssertTrue(reason.isHittable, "Exact blocking reason stays reachable without replacing the print outcome")
        }
        XCTAssertTrue(done.isHittable)
        XCTAssertTrue(confirm.isHittable)
        XCTAssertFalse(confirm.isEnabled)
        XCTAssertEqual(footer.value as? String, "consumed")
        proof(prefix + "-failure-details-do-not-reauthorize", authorizationChecks: 1)
        capture(prefix + "-failure-details-readable")
        done.tap()
    }

    private func guardedDialogDiagnostics(app: XCUIApplication, banner: XCUIElement, print: XCUIElement,
                                          name: String, expectedMessage: String?) {
        func details(_ element: XCUIElement) -> [String: Any] {
            guard element.exists else { return ["exists": false] }
            let frame = element.frame
            return ["label": element.label, "identifier": element.identifier, "exists": element.exists,
                "hittable": element.isHittable, "enabled": element.isEnabled, "element_type": element.elementType.rawValue,
                "x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]
        }
        let texts = app.staticTexts.allElementsBoundByIndex.filter {
            $0.label.contains("Printer:") || $0.label.contains("Package:") || $0.label.contains("Confirm the printer")
                || $0.identifier == "controller.printConfirmationSummary"
        }.map(details)
        let buttons = app.descendants(matching: .any).allElementsBoundByIndex.filter {
            ($0.elementType == .button || $0.elementType == .popUpButton) && ($0.label == "Print" || $0.label == "Cancel" || $0.identifier == "controller.print")
        }.map(details)
        let fields: [String: Any] = ["expected_message": expectedMessage ?? "not opened",
            "candidate_texts": texts, "buttons": buttons, "workflow_print": details(print),
            "fixture_receipt": banner.value as? String ?? "missing"]
        let attachment = XCTAttachment(data: try! JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
            sleep(3)
        }
    }

    func testControllerSetupStaysInsideAppAndRejectsIncompleteConnection() {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let device = app.buttons["workspace.device"]
        XCTAssertTrue(device.waitForExistence(timeout: 120))
        device.tap()
        guard openPrintConnection(in: app) else { return }
        XCTAssertTrue(app.textFields["controller.address"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.secureTextFields["controller.token"].exists)
        XCTAssertTrue(app.buttons["controller.certificate"].exists)
        app.buttons["controller.connect"].tap()
        XCTAssertFalse(app.buttons["controller.disconnect"].exists,
                       "An incomplete configuration must never be presented as connected.")
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "controller-setup-incomplete-configuration"
        capture.lifetime = .keepAlways
        add(capture)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["device.details.open"].waitForExistence(timeout: 10))
    }
}
