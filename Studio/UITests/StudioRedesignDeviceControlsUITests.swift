import XCTest

/// Redesign batch E2: the Control card (temperature tiles with the inline
/// editor, lamp switch, speed, fan tiles, movement pad) and the Filament card
/// (unit tabs, slot tiles, Load / Unload / Dry). Owner rule: only Stop and
/// Home ask. Against the simulator-only "filament" test printer.
@MainActor
final class StudioRedesignDeviceControlsUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor
    private func launch(delayFanReport: Bool = false, holdFanReport: Bool = false, delayControlReport: Bool = false, pendingSpeed: Bool = false, largestText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "filament"
        if delayFanReport { app.launchEnvironment["STUDIO_UI_TEST_FAN_REPORT_DELAY"] = "1" }
        if holdFanReport { app.launchEnvironment["STUDIO_UI_TEST_FAN_REPORT_HOLD"] = "1" }
        if delayControlReport { app.launchEnvironment["STUDIO_UI_TEST_CONTROL_REPORT_DELAY"] = "1" }
        if pendingSpeed { app.launchEnvironment["STUDIO_UI_TEST_PENDING_SPEED"] = "1" }
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Dark"
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        sleep(2)
        app.buttons["workspace.device"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["controls.card"].firstMatch.waitForExistence(timeout: 15))
        sleep(2)
        return app
    }

    @MainActor private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func reveal(_ app: XCUIApplication, _ e: XCUIElement) {
        var tries = 0
        let popover = app.popovers.allElementsBoundByIndex.first { $0.isHittable && $0.frame.intersects(app.frame) }
        let scroll = popover?.scrollViews.firstMatch ?? app.scrollViews["device.workspace"]
        while (!e.exists || !e.isHittable) && tries < 6 {
            if let popover {
                // XCTest can report an empty visible frame for this real, on-screen
                // SwiftUI scroll view. Gesture within its clipped popover viewport.
                let viewport = scroll.frame.intersection(popover.frame).intersection(app.frame)
                XCTAssertGreaterThan(viewport.width, 44)
                XCTAssertGreaterThan(viewport.height, 88)
                let origin = app.coordinate(withNormalizedOffset: .zero)
                let start = origin.withOffset(CGVector(dx: viewport.midX - app.frame.minX, dy: viewport.minY - app.frame.minY + viewport.height * 0.75))
                let end = origin.withOffset(CGVector(dx: viewport.midX - app.frame.minX, dy: viewport.minY - app.frame.minY + viewport.height * 0.25))
                start.press(forDuration: 0.05, thenDragTo: end)
            } else {
                scroll.swipeUp(velocity: .slow)
            }
            tries += 1
        }
    }

    @MainActor private func closeControlDetails(_ app: XCUIApplication) {
        let done = app.buttons["controls.details.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertTrue(done.isEnabled)
        XCTAssertGreaterThanOrEqual(done.frame.width, 44)
        XCTAssertGreaterThanOrEqual(done.frame.height, 44)
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
    }

    @MainActor func testContextualMotionOverlayDismissalAndPageLeave() throws {
        try checkContextualMotionOverlay(largestText: false)
    }

    @MainActor func testContextualMotionOverlayAtLargestText() throws {
        try checkContextualMotionOverlay(largestText: true)
    }

    @MainActor private func checkContextualMotionOverlay(largestText: Bool) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator-only contextual control acceptance.")
        #else
        let app = launch(largestText: largestText)
        let motion = app.buttons["controls.tab.motion"]
        reveal(app, motion); motion.tap()
        let done = app.buttons["controls.details.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        let popup = app.popovers.firstMatch
        let state = XCTAttachment(string: "largest_text=\(largestText)\napp=\(app.frame)\npopover=\(popup.frame)\nDone=\(done.frame)\n" + app.debugDescription)
        state.name = "contextual-motion-layout"; state.lifetime = .keepAlways; add(state)
        shot("contextual-motion-" + (largestText ? "largest" : "normal"))
        XCTAssertTrue(popup.exists)
        XCTAssertTrue(app.frame.insetBy(dx: -1, dy: -1).contains(popup.frame))
        for id in ["controls.jog.xPlus10", "controls.jog.home", "controls.jog.bedUp10", "controls.extruder.extrude"] {
            let control = app.buttons[id]
            reveal(app, control)
            XCTAssertTrue(control.exists, id)
            XCTAssertTrue(control.isHittable, id)
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, id)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, id)
            XCTAssertTrue(popup.frame.insetBy(dx: -1, dy: -1).contains(control.frame), id)
        }
        closeControlDetails(app)
        motion.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        // Native popover outside dismissal consumes this workspace-row touch.
        app.buttons["workspace.device"].tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        motion.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["workspace.prepare"].isSelected)
        app.buttons["workspace.device"].tap()
        XCTAssertFalse(done.exists)
        #endif
    }

    private func noQuestion(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let questions = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'controls.confirm.'"))
        XCTAssertEqual(questions.count, 0, "No question", file: file, line: line)
    }

    @MainActor
    func testDisabledSpeedExplainsWithoutSendingAndEnabledLampStillWorks() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator test printer only.")
        #else
        let app = launch()
        let fans = app.buttons["controls.tab.fans"]
        reveal(app, fans); fans.tap()
        // Hittable alone includes partially exposed rows. Keep the complete
        // measured target inside the actual Device scroll viewport before a
        // coordinate tap; this journey verifies behavior, not AX/paint parity.
        let workspace = app.popovers.firstMatch.scrollViews.firstMatch
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))
        func revealWholeTarget(_ target: XCUIElement) {
            func containsWholeControl(_ viewport: CGRect) -> Bool {
                target.exists && target.frame.width > 0 && target.frame.height > 0 &&
                    viewport.contains(target.frame) &&
                    target.descendants(matching: .switch).allElementsBoundByIndex.allSatisfy {
                        viewport.contains($0.frame)
                    }
            }
            for _ in 0..<8 {
                let activePopover = app.popovers.allElementsBoundByIndex.first { $0.isHittable && $0.frame.intersects(app.frame) }
                let scroll = activePopover?.scrollViews.firstMatch ?? workspace
                let viewport = scroll.frame.intersection(app.frame).insetBy(dx: 2, dy: 8)
                if containsWholeControl(viewport) { return }
                let goesDown = !target.exists || target.frame.midY >= viewport.midY
                // Scroll through the outer gutter, away from fan sliders.
                let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: goesDown ? 0.75 : 0.25))
                let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: goesDown ? 0.45 : 0.55))
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            XCTAssertTrue(target.exists)
            let activePopover = app.popovers.allElementsBoundByIndex.first { $0.isHittable && $0.frame.intersects(app.frame) }
            let scroll = activePopover?.scrollViews.firstMatch ?? workspace
            let viewport = scroll.frame.intersection(app.frame).insetBy(dx: 2, dy: 8)
            let diagnostic = XCTAttachment(string: "target=\(target.frame) viewport=\(viewport) scroll=\(scroll.frame)\n" + app.debugDescription)
            diagnostic.name = "control-target-visibility-failure"
            diagnostic.lifetime = .keepAlways
            add(diagnostic)
            shot("control-target-visibility-failure")
            XCTAssertTrue(containsWholeControl(viewport),
                          "The entire measured target and native switch child must be visible: " + target.identifier)
        }
        let sport = app.buttons["controls.speed.sport"]
        revealWholeTarget(sport)
        XCTAssertTrue(sport.exists)
        XCTAssertFalse(sport.isEnabled, "The idle synthetic printer cannot change print speed")
        XCTAssertFalse(sport.isSelected)
        let geometry = XCTAttachment(string: "Sport AX frame: \(sport.frame)\nDevice viewport: \(workspace.frame.intersection(app.frame))\n" + sport.debugDescription)
        geometry.name = "disabled-speed-target-geometry"; geometry.lifetime = .keepAlways; add(geometry)
        shot("disabled-speed-before-coordinate-tap")
        let probe = element(app, "controls.fixture.evidence")
        XCTAssertTrue(probe.waitForExistence(timeout: 5))
        func evidence() -> [String: Any] {
            guard let data = (probe.value as? String)?.data(using: .utf8),
                  let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
            return fields
        }
        let before = evidence()
        XCTAssertEqual(before["transport"] as? String, "synthetic")
        XCTAssertEqual((before["speed_commands"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((before["lamp_commands"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(before["fan_command_count"] as? Int, 0)
        let reportedSpeed = try XCTUnwrap(before["reported_speed"] as? Int)
        let reportedLamp = try XCTUnwrap(before["reported_lamp_on"] as? Bool)
        let reportedFan = try XCTUnwrap(before["reported_parts_fan_step"] as? Int)
        let popover = app.staticTexts["disabled.reason.content"]
        XCTAssertFalse(popover.exists)
        func tapCenter(_ target: XCUIElement) {
            let frame = target.frame
            XCTAssertTrue(app.frame.contains(frame))
            XCTAssertGreaterThan(frame.width, 0)
            XCTAssertGreaterThan(frame.height, 0)
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.midX - app.frame.minX, dy: frame.midY - app.frame.minY)).tap()
        }
        // XCUIElement.tap() rejects disabled controls. A real coordinate tap
        // must reach the transparent explanation overlay, never the action.
        tapCenter(sport)
        XCTAssertTrue(popover.waitForExistence(timeout: 5))
        XCTAssertEqual(popover.label, "This only takes effect during printing.",
                       "Require the actual reason content, not the same persistent hint below Speed")
        XCTAssertTrue(app.popovers.containing(.staticText, identifier: "disabled.reason.content").firstMatch.exists,
                      "The identified reason must be presented inside a native popover")
        shot("disabled-speed-reason-popover")
        let sentWhileDisabled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (evidence()["speed_commands"] as? [[String: Any]])?.isEmpty == false
        }, object: nil)
        sentWhileDisabled.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [sentWhileDisabled], timeout: 2), .completed)
        XCTAssertFalse(sport.isSelected)
        XCTAssertEqual(evidence()["pending_speed"] as? Bool, false)
        XCTAssertEqual(evidence()["reported_speed"] as? Int, reportedSpeed)
        XCTAssertEqual(evidence()["reported_lamp_on"] as? Bool, reportedLamp)
        XCTAssertEqual(evidence()["reported_parts_fan_step"] as? Int, reportedFan)
        XCTAssertEqual((evidence()["speed_commands"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((evidence()["lamp_commands"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(evidence()["fan_command_count"] as? Int, 0)
        noQuestion(app)

        // An outside touch dismisses the explanation; the enabled control
        // then keeps its ordinary gesture and exact command semantics.
        tapCenter(app.buttons["workspace.device"])
        XCTAssertTrue(popover.waitForNonExistence(timeout: 5))
        // Outside dismissal may also close the parent contextual popover.
        // Open it only when its existing Done control confirms it is closed.
        if !app.buttons["controls.details.done"].isHittable {
            reveal(app, fans); fans.tap()
        }
        let lamp = app.switches["controls.light.toggle"]
        XCTAssertTrue(lamp.descendants(matching: .switch).firstMatch.exists,
                      "The fixture must include the native switch child whose frame overflowed")
        revealWholeTarget(lamp)
        XCTAssertTrue(lamp.isEnabled)
        XCTAssertEqual(lamp.value as? String, reportedLamp ? "1" : "0")
        tapCenter(lamp)
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            lamp.value as? String == (reportedLamp ? "0" : "1") &&
                evidence()["reported_lamp_on"] as? Bool == !reportedLamp &&
                (evidence()["lamp_commands"] as? [[String: Any]])?.count == 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 10), .completed)
        let commands = try XCTUnwrap(evidence()["lamp_commands"] as? [[String: Any]])
        XCTAssertEqual(commands.count, 2)
        XCTAssertEqual(Set(commands.compactMap { $0["led_node"] as? String }), ["chamber_light", "chamber_light2"])
        XCTAssertTrue(commands.allSatisfy { $0["led_mode"] as? String == (reportedLamp ? "off" : "on") })
        XCTAssertEqual((evidence()["speed_commands"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(evidence()["reported_speed"] as? Int, reportedSpeed)
        XCTAssertEqual(evidence()["fan_command_count"] as? Int, 0)
        XCTAssertFalse(popover.exists)
        noQuestion(app)
        shot("disabled-reason-dismissed-enabled-lamp-works")
        #endif
    }

    @MainActor
    func testSpeedSelectionRemainsPendingUntilItsScalarReportChanges() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator test printer only.")
        #else
        let app = launch(delayControlReport: true, pendingSpeed: true)
        let fans = app.buttons["controls.tab.fans"]
        reveal(app, fans); fans.tap()
        let sport = app.buttons["controls.speed.sport"]
        reveal(app, sport)
        XCTAssertTrue(sport.isEnabled)
        let probe = element(app, "controls.fixture.evidence")
        func evidence() -> [String: Any] {
            guard let data = (probe.value as? String)?.data(using: .utf8),
                  let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
            return fields
        }
        XCTAssertEqual(evidence()["reported_speed"] as? Int, 2)
        sport.tap()
        let pending = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            sport.isSelected && evidence()["pending_speed"] as? Bool == true &&
                evidence()["reported_speed"] as? Int == 2 &&
                (evidence()["speed_commands"] as? [[String: Any]])?.count == 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [pending], timeout: 3), .completed)
        shot("control-speed-pending-old-report-dark")
        let confirmed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            sport.isSelected && evidence()["pending_speed"] as? Bool == false &&
                evidence()["reported_speed"] as? Int == 3
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [confirmed], timeout: 10), .completed)
        let commands = try XCTUnwrap(evidence()["speed_commands"] as? [[String: Any]])
        XCTAssertEqual(commands.count, 1)
        XCTAssertEqual(commands.first?["param"] as? String, "3")
        for id in ["controls.status.sending", "controls.status.answered", "controls.status.reported", "controls.note"] {
            XCTAssertFalse(element(app, id).exists)
        }
        shot("control-speed-confirmed-dark")
        #endif
    }

    @MainActor
    func testControlCard() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator test printer only.")
        #else
        let app = launch(holdFanReport: true, delayControlReport: true)
        shot("E2-01-control-card")
        // Real reported preset names and quantities must not make the compact
        // tiles ragged or push their actions off screen.
        let viewport = app.scrollViews["device.workspace"].frame.intersection(app.frame)
        let firstTile = element(app, "device.filaments.slot.A1")
        for slot in ["A1", "A2", "A3", "A4"] {
            let tile = element(app, "device.filaments.slot." + slot)
            XCTAssertTrue(tile.exists)
            XCTAssertEqual(tile.frame.height, firstTile.frame.height, accuracy: 1)
        }
        XCTAssertLessThanOrEqual(element(app, "device.filaments").frame.maxY, viewport.maxY - 32,
                                 "Reported names and amounts leave 16pt card padding plus a 16pt outer margin")
        for id in ["device.filaments.load", "device.filaments.unload", "device.ams.dry.0"] {
            let action = element(app, id)
            XCTAssertTrue(action.exists)
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
            XCTAssertTrue(viewport.contains(action.frame), id)
        }
        // Approved two-column temperature grid remains visible above controls.
        let right = element(app, "controls.temp.nozzle.right")
        XCTAssertTrue(right.waitForExistence(timeout: 5))
        let left = element(app, "controls.temp.nozzle.left")
        for id in ["controls.temp.nozzle.left", "controls.temp.nozzle.right", "controls.temp.bed"] {
            let tile = element(app, id)
            XCTAssertGreaterThanOrEqual(tile.frame.height, 104, id)
            XCTAssertGreaterThanOrEqual(tile.frame.width, 44, id)
            XCTAssertTrue(viewport.contains(tile.frame), id)
        }
        let bed = element(app, "controls.temp.bed")
        let chamber = element(app, "controls.temp.chamber")
        XCTAssertTrue(chamber.exists)
        XCTAssertEqual(right.frame.minY, left.frame.minY, accuracy: 1)
        XCTAssertEqual(bed.frame.minY, chamber.frame.minY, accuracy: 1)
        XCTAssertGreaterThanOrEqual(bed.frame.minY, left.frame.maxY)
        XCTAssertGreaterThanOrEqual(chamber.frame.height, 104)
        XCTAssertGreaterThanOrEqual(chamber.frame.width, 44)
        XCTAssertTrue(viewport.contains(chamber.frame))
        XCTAssertFalse(app.buttons["controls.tab.temperature"].exists, "Temperatures are no longer a tab")
        // A tile opens the editor in place; − / + step 5; Set sends without a question.
        right.tap()
        let editor = element(app, "controls.temp.editor")
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertFalse(element(app, "controls.temp.sheet").exists, "No sheet any more")
        let field = app.textFields["controls.temp.field"]
        XCTAssertTrue(field.exists)
        /// The draft as the field shows it (its value, else the spoken "225 degrees").
        func shown() -> Int? {
            for text in [field.value as? String, app.descendants(matching: .any)["controls.temp"].firstMatch.value as? String, field.label] {
                if let digits = text?.split(whereSeparator: { !$0.isNumber }).first, let number = Int(digits) { return number }
            }
            return nil
        }
        let tree = XCTAttachment(string: editor.debugDescription); tree.name = "E2-temperature-editor-tree"; tree.lifetime = .keepAlways; add(tree)
        let before = shown() ?? -1
        app.buttons["controls.temp.increase"].tap()
        XCTAssertEqual(shown(), before + 5, "+ steps 5")
        app.buttons["controls.temp.decrease"].tap()
        XCTAssertEqual(shown(), before, "− steps 5")
        app.buttons["controls.temp.increase"].tap()
        shot("E2-02-temperature-editor")
        app.buttons["controls.temp.set"].tap()
        noQuestion(app)
        for id in ["controls.status.sending", "controls.status.answered", "controls.status.reported", "controls.note"] {
            XCTAssertFalse(element(app, id).exists, "Temperature requests stay quiet: " + id)
        }
        shot("E2-03-temperature-sent")

        let fansTab = app.buttons["controls.tab.fans"]
        reveal(app, fansTab); XCTAssertTrue(fansTab.exists); fansTab.tap()
        // The lamp switch sends with no question.
        let lamp = app.switches["controls.light.toggle"]
        XCTAssertTrue(lamp.exists)
        let originalLampValue = try XCTUnwrap(lamp.value as? String)
        XCTAssertTrue(["0", "1"].contains(originalLampValue))
        let wasOn = originalLampValue == "1"
        let lampReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: lamp)
        XCTAssertEqual(XCTWaiter.wait(for: [lampReady], timeout: 10), .completed, "Lamp proof must not silently skip a busy control")
        do {
            // Touch the measured visible switch, avoiding the nested native
            // switch's cached activation point. This does not qualify VoiceOver.
            let frame = lamp.frame
            XCTAssertTrue(app.frame.contains(frame))
            XCTAssertGreaterThanOrEqual(frame.width, 44)
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.midX - app.frame.minX, dy: frame.midY - app.frame.minY)).tap()
            noQuestion(app)
            let probe = element(app, "controls.fixture.evidence")
            func lampEvidence() -> [String: Any] {
                guard let data = (probe.value as? String)?.data(using: .utf8),
                      let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
                return value
            }
            let pending = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                lamp.value as? String == (wasOn ? "0" : "1") &&
                    lampEvidence()["reported_lamp_on"] as? Bool == wasOn &&
                    lampEvidence()["pending_lamp"] as? Bool == true &&
                    (lampEvidence()["lamp_commands"] as? [[String: Any]])?.count == 2
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [pending], timeout: 3), .completed,
                           "The switch must show the requested value while decoded telemetry still has the old value")
            shot("followup-lamp-pending-old-report")
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                lamp.value as? String == (wasOn ? "0" : "1") &&
                    lampEvidence()["reported_lamp_on"] as? Bool == !wasOn &&
                    lampEvidence()["pending_lamp"] as? Bool == false
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 10), .completed)
            let trace = XCTAttachment(string: String(describing: probe.value) + "\n" + app.debugDescription)
            trace.name = "followup-lamp-after-touch"; trace.lifetime = .keepAlways; add(trace)
            shot("followup-lamp-after-touch")
            let bytes = try XCTUnwrap((probe.value as? String)?.data(using: .utf8))
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let commands = try XCTUnwrap(fields["lamp_commands"] as? [[String: Any]])
            XCTAssertEqual(commands.count, 2, "One gesture sends the existing two-node light command once")
            XCTAssertEqual(Set(commands.compactMap { $0["led_node"] as? String }), ["chamber_light", "chamber_light2"])
            XCTAssertTrue(commands.allSatisfy { $0["led_mode"] as? String == (wasOn ? "off" : "on") })
            XCTAssertEqual(fields["reported_lamp_on"] as? Bool, !wasOn)
            XCTAssertFalse(element(app, "controls.status.reported").exists)
            XCTAssertFalse(element(app, "controls.status.answered").exists)
            XCTAssertFalse(element(app, "controls.note").exists)
        }

        // Speed segments exist (only during printing they send).
        XCTAssertTrue(app.buttons["controls.speed.standard"].exists)
        XCTAssertTrue(element(app, "controls.speed.hint").exists || app.buttons["controls.speed.sport"].isEnabled)

        // Fan controls are directly adjustable inside the Fans & speed contextual popover.
        let fan = app.sliders.matching(NSPredicate(format: "identifier BEGINSWITH 'controls.fan.' AND identifier ENDSWITH '.slider'")).firstMatch
        reveal(app, fan)
        XCTAssertTrue(fan.exists, "An adjustable fan is presented as a slider")
        XCTAssertTrue(fan.isEnabled, "The idle fixture's fan is adjustable")
        XCTAssertGreaterThanOrEqual(fan.frame.height, 44)
        let probe = element(app, "controls.fixture.evidence")
        XCTAssertTrue(probe.waitForExistence(timeout: 5))
        func evidence() -> [String: Any] {
            guard let value = probe.value as? String, let data = value.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
            return parsed
        }
        func captureFanFailure(_ stage: String) {
            let value = element(app, "controls.fan.1.speed")
            let statuses = ["controls.status.reported", "controls.status.waiting", "controls.status.notReported", "controls.status.error"].map { id in
                let node = element(app, id)
                return id + ": " + (node.exists ? node.label : "<absent>")
            }.joined(separator: "\n")
            let summary = "slider=" + String(describing: fan.value) + "\nlabel=" + (value.exists ? value.label : "<absent>")
                + "\nprobe=" + String(describing: probe.value) + "\n" + statuses
            let details = XCTAttachment(string: summary + "\n\n" + app.debugDescription)
            details.name = "phase3-fan-failure-" + stage; details.lifetime = .keepAlways; add(details)
            shot("phase3-fan-failure-" + stage)
        }
        let commandsBefore = try XCTUnwrap(evidence()["fan_command_count"] as? Int)
        let reportedBefore = try XCTUnwrap(evidence()["reported_parts_fan_step"] as? Int)
        XCTAssertNotEqual(reportedBefore, 6, "The pending check needs a different actual starting value")
        let fanValue = element(app, "controls.fan.1.speed")
        fan.adjust(toNormalizedSliderPosition: 0.6)
        let fanPending = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            fanValue.label == "60% · Pending" && evidence()["reported_parts_fan_step"] as? Int == reportedBefore &&
                evidence()["fan_command_count"] as? Int == commandsBefore + 1
        }, object: nil)
        let pendingWait = XCTWaiter.wait(for: [fanPending], timeout: 2)
        if pendingWait != .completed { captureFanFailure("released-pending") }
        XCTAssertEqual(pendingWait, .completed,
                       "The released request must remain visibly pending while the decoded report still shows the old value")
        shot("E2-04a-inline-fan-pending")
        noQuestion(app)
        // Publish telemetry only after observing the real pending/old-report/one-command state.
        // This is the same visible evidence probe, with no extra row or window.
        XCTAssertEqual(probe.elementType, .button)
        XCTAssertTrue(probe.isHittable)
        XCTAssertGreaterThanOrEqual(probe.frame.height, 44)
        XCTAssertTrue(probe.frame.intersection(fan.frame).isEmpty, "The release target must not cover the tested slider")
        probe.tap()
        let fanReported = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            fanValue.label == "60%" && evidence()["reported_parts_fan_step"] as? Int == 6 &&
                evidence()["fan_command_count"] as? Int == commandsBefore + 1
        }, object: nil)
        let reportWait = XCTWaiter.wait(for: [fanReported], timeout: 10)
        if reportWait != .completed { captureFanFailure("released-report") }
        XCTAssertEqual(reportWait, .completed,
                       "One released fan command must be confirmed by the decoded printer report, not just a local draft; label=\(fanValue.label), probe=\(String(describing: probe.value))")
        let command = try XCTUnwrap(evidence()["last_fan_command"] as? [String: Any])
        XCTAssertEqual(command["command"] as? String, "gcode_line")
        XCTAssertEqual(command["param"] as? String, "M106 P1 S153 \n", "The fixture's legacy fan gets exactly the 60% payload")
        for id in ["controls.status.sending", "controls.status.waiting", "controls.status.reported",
                   "controls.status.reportedEarlier", "controls.status.answered", "controls.note"] {
            XCTAssertFalse(element(app, id).exists, "Routine fan changes stay silent: " + id)
        }
        shot("E2-04-inline-fans")
        // Releasing the same value and recreating the tab must not resend.
        fan.adjust(toNormalizedSliderPosition: 0.6)
        closeControlDetails(app)
        app.buttons["controls.tab.motion"].tap()
        closeControlDetails(app)
        fansTab.tap()
        let repeated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (evidence()["fan_command_count"] as? Int ?? commandsBefore + 1) > commandsBefore + 1
        }, object: nil)
        repeated.isInverted = true
        let repeatWait = XCTWaiter.wait(for: [repeated], timeout: 2)
        if repeatWait != .completed || evidence()["fan_command_count"] as? Int != commandsBefore + 1 {
            captureFanFailure("unchanged-release-and-tab-return")
        }
        XCTAssertEqual(repeatWait, .completed)
        XCTAssertEqual(evidence()["fan_command_count"] as? Int, commandsBefore + 1)
        XCTAssertEqual(evidence()["reported_parts_fan_step"] as? Int, 6)
        for speed in ["silent", "standard", "sport", "ludicrous"] {
            XCTAssertFalse(app.buttons["controls.speed." + speed].isSelected, "This fixture has not reported a speed")
        }
        closeControlDetails(app)
        let motionTab = app.buttons["controls.tab.motion"]
        reveal(app, motionTab); XCTAssertTrue(motionTab.exists); motionTab.tap()

        // Movement: the step selector changes the ids; Home asks once inline.
        let x10 = app.buttons["controls.jog.xPlus10"]
        reveal(app, x10)
        XCTAssertTrue(x10.exists)
        for id in ["controls.jog.xPlus10", "controls.jog.home", "controls.jog.bedUp10", "controls.extruder.extrude"] {
            let frame = app.buttons[id].frame
            XCTAssertGreaterThanOrEqual(frame.width, 44, id); XCTAssertGreaterThanOrEqual(frame.height, 44, id)
        }
        app.buttons["controls.jog.step.1"].tap()
        XCTAssertTrue(app.buttons["controls.jog.xPlus1"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["controls.jog.xPlus10"].exists)
        XCTAssertTrue(app.buttons["controls.jog.bedDown1"].exists)
        app.buttons["controls.jog.step.10"].tap()
        let home = app.buttons["controls.jog.home"]
        if home.isEnabled {
            home.tap()
            XCTAssertTrue(app.buttons["controls.confirm.home"].waitForExistence(timeout: 5), "Home asks once")
            shot("E2-05-home-confirm-row")
            app.buttons["controls.cancel.home"].tap()
            XCTAssertTrue(app.buttons["controls.confirm.home"].waitForNonExistence(timeout: 5))
        }
        XCTAssertTrue(element(app, "controls.extruder.active").exists)
        #endif
    }

    @MainActor
    func testFilamentPanel() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator test printer only.")
        #else
        let app = launch()
        let panel = element(app, "device.filaments")
        reveal(app, panel)
        XCTAssertTrue(panel.exists)
        let load = app.buttons["device.filaments.load"], unload = app.buttons["device.filaments.unload"]
        XCTAssertTrue(load.exists, "Load is on the panel"); XCTAssertTrue(unload.exists, "Unload is on the panel")
        XCTAssertFalse(load.isEnabled, "Nothing selected yet")
        XCTAssertGreaterThanOrEqual(load.frame.height, 47.5)
        shot("E2-10-filament-panel")

        // One tap selects and opens the sheet; dismissal keeps the card action target.
        let a1 = app.buttons["device.filaments.slot.A1"]
        reveal(app, a1)
        XCTAssertTrue(a1.exists)
        a1.tap()
        XCTAssertTrue(element(app, "filament.slot.sheet").waitForExistence(timeout: 10), "One tap opens the slot sheet")
        shot("E2-11-slot-sheet")
        app.buttons["filament.slot.close"].firstMatch.tap()
        XCTAssertTrue(element(app, "filament.slot.sheet").waitForNonExistence(timeout: 10))
        XCTAssertTrue(a1.isSelected, "Closing the sheet preserves the panel action target")

        // Context menu: Load and Unload.
        reveal(app, a1)
        a1.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Load"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Unload"].exists)
        shot("E2-12-slot-menu")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        if app.buttons["Edit filament"].exists { app.tap() }
        sleep(1)

        // The owner confirms Load; cancel sends nothing.
        reveal(app, load)
        let loadEnabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: load)
        XCTAssertEqual(XCTWaiter.wait(for: [loadEnabled], timeout: 5), .completed, "A1 is loadable")
        let counter = element(app, "filament.fixture.commandCount")
        XCTAssertEqual(counter.value as? String, "0")
        load.tap()
        let confirm = element(app, "filament.confirm.load")
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertEqual(counter.value as? String, "0")
        app.alerts.buttons["Cancel"].tap()
        XCTAssertEqual(counter.value as? String, "0")
        load.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertEqual(counter.value as? String, "0")
        confirm.tap()
        // A load that was sent says nothing: no "accepted" note; the slot shows the progress.
        let sent = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: counter)
        XCTAssertEqual(XCTWaiter.wait(for: [sent], timeout: 15), .completed, "The load is sent once")
        XCTAssertFalse(element(app, "device.filaments.status").exists)
        shot("E2-13-load-sent")

        // The fixture's AMS HT reports 185 minutes left; its consolidated action opens drying.
        let dryingUnit = app.buttons["device.filaments.unit.128"]
        for _ in 0..<6 where !dryingUnit.isHittable {
            let workspace = app.scrollViews["device.workspace"]
            if dryingUnit.exists && dryingUnit.frame.midY < workspace.frame.midY {
                workspace.swipeDown(velocity: .slow)
            } else {
                workspace.swipeUp(velocity: .slow)
            }
        }
        XCTAssertTrue(dryingUnit.exists); XCTAssertTrue(dryingUnit.isHittable); dryingUnit.tap()
        let dry = app.buttons["device.ams.dry.128"]
        reveal(app, dry)
        XCTAssertTrue(dry.exists)
        XCTAssertTrue(dry.label.contains("Heating for drying"), "The action names the reported drying state")
        XCTAssertTrue(dry.label.contains("3 h 5 min"), "Remaining time comes from the selected unit's report")
        dry.tap()
        XCTAssertTrue(app.buttons["drying.close"].waitForExistence(timeout: 10), "Drying opens its sheet")
        shot("E2-14-drying")
        app.buttons["drying.close"].tap()

        // Units: one at a time.
        let units = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'device.filaments.unit.'"))
        if units.count > 1 {
            units.element(boundBy: 1).tap(); sleep(1)
            shot("E2-15-second-unit")
        }
        #endif
    }
}
