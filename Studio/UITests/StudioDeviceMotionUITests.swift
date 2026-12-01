import XCTest

/// Explicit simulator-only fake reports and in-memory controller API. This does
/// not qualify hardware movement, grant access, or connect to any endpoint.
@MainActor final class StudioDeviceMotionUITests: XCTestCase {
    /// Diagnostic only: no Home, jog or final-action tap. Keep both the original
    /// viewport and one bounded scroll so identifier loss and visibility differ.
    func testDiagnoseConnectedMotionAccessibilityWithoutInput() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator accessibility diagnostic only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "motion-idle"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "motion-controls-offline"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap()
        let connect = app.buttons["device.connection.open"]
        XCTAssertTrue(connect.waitForExistence(timeout: 15))
        XCTAssertTrue(connect.isEnabled)
        connect.tap() // In-memory fixture connection only.
        let motionTab = app.buttons["controls.tab.motion"]
        XCTAssertTrue(motionTab.waitForExistence(timeout: 10)); motionTab.tap()
        let connection = app.staticTexts["device.connection.status"]
        let connected = XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label CONTAINS[cd] 'connected' AND NOT label CONTAINS[cd] 'disconnected'"),
            object: connection)], timeout: 10)
        func record(_ suffix: String) {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "motion-accessibility-" + suffix + "-full-app-tree"
            tree.lifetime = .keepAlways; add(tree)
            let counts: [String: Any] = [
                "connected_wait_completed": connected == .completed,
                "motion_input_taps": 0,
                "home_button_identifier": app.buttons.matching(identifier: "device.motion.home").count,
                "home_any_identifier": app.descendants(matching: .any).matching(identifier: "device.motion.home").count,
                "home_button_exact_label": app.buttons.matching(NSPredicate(format: "label == %@", "Review Home toolhead and bed")).count,
                "home_any_label_contains": app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[cd] %@", "Home")).count,
                "panel_button_identifier": app.buttons.matching(identifier: "device.motion.panel").count,
                "panel_any_identifier": app.descendants(matching: .any).matching(identifier: "device.motion.panel").count,
                "x_plus_button_identifier": app.buttons.matching(identifier: "device.motion.x.plus").count,
                "x_plus_button_exact_label": app.buttons.matching(NSPredicate(format: "label == %@", "Toolhead X +1 mm")).count,
                "movement_text": app.staticTexts.matching(NSPredicate(format: "label == %@", "Movement")).count]
            let data = try! JSONSerialization.data(withJSONObject: counts, options: [.prettyPrinted, .sortedKeys])
            let query = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            query.name = "motion-accessibility-" + suffix + "-query-counts"
            query.lifetime = .keepAlways; add(query)
            capture("motion-accessibility-" + suffix + "-native-screen")
        }
        record("01-connected")
        let scroll = app.scrollViews.firstMatch
        if scroll.exists {
            scroll.swipeUp(velocity: .slow)
            record("02-one-scroll")
        }
        #endif
    }

    func testHomeCancelAndOneMillimeterJogLostReplyRemainOneUnknownRequest() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator motion UI only; physical movement is not authorized.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        // Mac route only: with a home-network printer connected, Device shows
        // the iPad's own movement pad (controls.jog.*) instead of the Mac's.
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "motion-controls-offline"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap()
        wait(app.buttons["workspace.device"], "selected == true", timeout: 10)
        let connect = app.buttons["device.connection.open"]
        wait(connect, "exists == true AND enabled == true"); connect.tap()
        let motionTab = app.buttons["controls.tab.motion"]
        wait(motionTab, "exists == true AND enabled == true"); motionTab.tap()
        let home = app.buttons["device.motion.home"], jog = app.buttons["device.motion.x.plus"]
        wait(home, "exists == true AND enabled == true")
        XCTAssertEqual(app.buttons.matching(identifier: "device.motion.home").count, 1)
        XCTAssertEqual(app.buttons.matching(identifier: "device.motion.x.plus").count, 1)
        XCTAssertEqual(app.buttons.matching(identifier: "device.motion.panel").count, 0,
                       "A container identifier must not replace individual movement identifiers")
        reveal(home, in: app)
        XCTAssertEqual(jog.label, "Toolhead X +1 mm")
        app.buttons["device.motion.step.10"].tap()
        XCTAssertEqual(app.buttons["device.motion.x.plus.10"].label, "Toolhead X +10 mm")
        XCTAssertFalse(jog.exists, "The step selector changes the exact displayed action")
        app.buttons["device.motion.step.1"].tap()
        XCTAssertEqual(jog.label, "Toolhead X +1 mm")
        XCTAssertTrue(app.frame.width > app.frame.height)
        for control in [home, jog] {
            XCTAssertGreaterThanOrEqual(control.frame.width, 44)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            XCTAssertTrue(app.frame.insetBy(dx: -1, dy: -1).contains(control.frame))
        }
        XCTAssertFalse(home.frame.intersects(jog.frame))
        capture("synthetic-motion-01-ready-one-mm")

        home.tap()
        let confirm = app.buttons["device.motion.home.confirm"]
        let reviewPresented = confirm.waitForExistence(timeout: 10)
        if !reviewPresented {
            capture("synthetic-motion-home-review-missing")
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "synthetic-motion-home-review-missing-tree"
            tree.lifetime = .keepAlways; add(tree)
        }
        XCTAssertTrue(reviewPresented)
        XCTAssertEqual(confirm.label, "Home toolhead and bed")
        capture("synthetic-motion-02-home-review-no-input")
        app.buttons["device.motion.home.close"].tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 10))
        let cancelled = evidence(in: app)
        XCTAssertEqual(cancelled["synthetic_motion_posts"] as? Int, 0)
        XCTAssertEqual(cancelled["synthetic_motion_job_reads"] as? [String], [])
        XCTAssertGreaterThanOrEqual(cancelled["synthetic_motion_report_pulses"] as? Int ?? 0, 1)

        let refreshAfterCancel = app.buttons["device.motion.refresh"]
        reveal(refreshAfterCancel, in: app)
        wait(refreshAfterCancel, "exists == true AND enabled == true"); refreshAfterCancel.tap()
        reveal(jog, in: app)
        wait(jog, "exists == true AND enabled == true")
        XCTAssertEqual(jog.label, "Toolhead X +1 mm")
        jog.tap() // The sole movement POST in this entirely synthetic journey.
        wait(jog, "exists == true AND enabled == false")
        let refresh = app.buttons["device.motion.refresh"]
        reveal(refresh, in: app)
        wait(refresh, "exists == true AND enabled == true"); refresh.tap() // GET by retained UUID only.
        let outcome = app.staticTexts["device.motion.outcome"]
        wait(outcome, "exists == true AND label CONTAINS[cd] 'unknown'")
        capture("synthetic-motion-03-unknown-no-repeat")
        let first = evidence(in: app)
        assertOneUnknownRequest(first)
        let ids = first["synthetic_motion_request_ids"] as? [String] ?? []
        let reviews = first["synthetic_motion_reviews"] as? [[String: Any]] ?? []
        XCTAssertEqual(reviews.count, 1)
        let review = try XCTUnwrap(reviews.first)
        XCTAssertEqual(Set(review.keys), ["schema_version", "provider_id", "adapter_session_id", "selection_generation", "hardware_generation", "snapshot_id"])
        XCTAssertEqual(review["schema_version"] as? Int, 1)
        for key in ["provider_id", "adapter_session_id", "snapshot_id"] {
            XCTAssertNotNil((review[key] as? String).flatMap(UUID.init(uuidString:)), "Exact source reference: " + key)
        }
        XCTAssertEqual(review["selection_generation"] as? Int, 1)
        XCTAssertEqual(review["hardware_generation"] as? Int, 1)
        XCTAssertEqual((first["synthetic_motion_parameters"] as? [[String: Any]])?.first?["axis"] as? String, "x")
        XCTAssertEqual((first["synthetic_motion_parameters"] as? [[String: Any]])?.first?["distance_mm"] as? Int, 1)

        for axis in ["x", "y", "z"] {
            for sign in ["minus", "plus"] {
                let direction = app.buttons["device.motion.\(axis).\(sign)"]
                reveal(direction, in: app)
                XCTAssertFalse(direction.isEnabled, "Uncertain movement blocks every repeat/direction")
            }
        }
        reveal(home, in: app); XCTAssertFalse(home.isEnabled)
        reveal(refresh, in: app); wait(refresh, "exists == true AND enabled == true"); refresh.tap()
        let final = evidence(in: app)
        assertOneUnknownRequest(final)
        XCTAssertEqual(final["synthetic_motion_request_ids"] as? [String], ids)
        XCTAssertEqual(final["synthetic_motion_reviews"] as? NSArray, first["synthetic_motion_reviews"] as? NSArray)
        XCTAssertGreaterThan(final["synthetic_motion_report_pulses"] as? Int ?? 0,
                             cancelled["synthetic_motion_report_pulses"] as? Int ?? 0,
                             "Independent reports continue while the unresolved operation stays blocked")
        reveal(jog, in: app); XCTAssertFalse(jog.isEnabled)
        capture("synthetic-motion-04-new-reports-same-unknown-request")
        #endif
    }

    private func assertOneUnknownRequest(_ fields: [String: Any]) {
        XCTAssertEqual(fields["synthetic_motion_posts"] as? Int, 1)
        XCTAssertEqual(fields["synthetic_motion_lost_replies"] as? Int, 1)
        let ids = fields["synthetic_motion_request_ids"] as? [String] ?? []
        XCTAssertEqual(ids.count, 1); XCTAssertNotNil(ids.first.flatMap(UUID.init(uuidString:)))
        let reads = fields["synthetic_motion_job_reads"] as? [String] ?? []
        XCTAssertFalse(reads.isEmpty)
        XCTAssertTrue(reads.allSatisfy { $0 == ids.first }, "Recovery uses only durable GET of the original UUID")
        XCTAssertEqual(fields["motion_pending_request_id"] as? String, ids.first)
        XCTAssertEqual(fields["motion_last_job_id"] as? String, ids.first)
        XCTAssertEqual(fields["motion_last_job_state"] as? String, "uncertain")
    }
    private func evidence(in app: XCUIApplication) -> [String: Any] {
        let details = app.buttons["device.details.open"]
        reveal(details, in: app, towardTop: true); details.tap()
        XCTAssertTrue(app.navigationBars["Printer details"].waitForExistence(timeout: 10))
        // The earlier Mac print panel has a row in Printer details for screen tests only.
        let settings = app.buttons["device.details.printConnectionSettings"], form = app.collectionViews.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 5))
        for _ in 0..<10 {
            let viewport = form.frame.intersection(app.frame).insetBy(dx: 0, dy: 64)
            if settings.exists && settings.isHittable && viewport.contains(settings.frame) { break }
            form.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(settings.exists && settings.isHittable); settings.tap()
        XCTAssertTrue(app.navigationBars["Manual computer pairing"].waitForExistence(timeout: 10))
        let banner = app.staticTexts["controller.presentationFixture"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        guard let raw = banner.value as? String, let data = raw.data(using: .utf8),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            XCTFail("Expected isolated motion fixture diagnostics"); return [:]
        }
        XCTAssertEqual(fields["fixture"] as? String, "motion-controls-offline")
        XCTAssertEqual(fields["network_client_created"] as? Bool, false)
        XCTAssertEqual(fields["owner_authorization_provided"] as? Bool, false)
        XCTAssertEqual(fields["client_creations"] as? Int, 1)
        XCTAssertEqual(fields["credentials"] as? String, "memory-only")
        XCTAssertEqual(fields["persistence"] as? String, "memory-only")
        for key in ["physical_submits", "synthetic_task_controls", "synthetic_lamp_posts", "authorization_checks", "metadata_uploads", "preparation_submits", "metadata_review_creates", "unsupported_calls"] {
            XCTAssertEqual(fields[key] as? Int, 0, "Unrelated or physical operation: " + key)
        }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "synthetic-motion-evidence-posts-\(fields["synthetic_motion_posts"] as? Int ?? -1)"
        attachment.lifetime = .keepAlways; add(attachment)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["device.details.open"].waitForExistence(timeout: 10))
        return fields
    }
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, towardTop: Bool = false) {
        // Movement is a popover since the control card redesign; reading the
        // evidence in Printer details closes it. Open it again for its controls.
        if !element.exists, element.description.contains("device.motion") {
            let tab = app.buttons["controls.tab.motion"]
            if tab.waitForExistence(timeout: 5), tab.isHittable { tab.tap() }
            _ = element.waitForExistence(timeout: 5)
        }
        let scroll = app.scrollViews["device.workspace"] // not the hidden mounted sidebar
        for _ in 0..<8 {
            let viewport = scroll.exists ? scroll.frame.intersection(app.frame) : app.frame
            if element.exists && element.isHittable && viewport.contains(element.frame) { return }
            // Fixed chrome above the scroll region (the printer bar's details button).
            if element.exists && element.isHittable && scroll.exists && !scroll.frame.intersects(element.frame) { return }
            guard scroll.exists else { break }
            if towardTop { scroll.swipeDown(velocity: .slow) } else { scroll.swipeUp(velocity: .slow) }
        }
        XCTFail("Expected motion journey control to be visible")
    }
    private func wait(_ element: XCUIElement, _ predicate: String, timeout: TimeInterval = 30) {
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: element)], timeout: timeout)
        // The query's description: reading .identifier of a missing element throws.
        if result != .completed {
            capture("wait-failed")
            let tree = XCTAttachment(string: XCUIApplication().debugDescription)
            tree.name = "wait-failed-tree"; tree.lifetime = .keepAlways; add(tree)
        }
        XCTAssertEqual(result, .completed, "Waiting for " + element.description + ": " + predicate)
    }
    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
