import XCTest

/// Paint mode: the toolbar's Paint opens the paint bar on the selected cube,
/// a tap paints a dab (the status line says how much), Undo takes the stroke
/// back, the kind tabs switch, and Done leaves.
@MainActor final class StudioPaintUITests: XCTestCase {
    func testPaintBarDabUndoAndDone() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let tool = app.buttons["tool.paint"]
        XCTAssertTrue(tool.waitForExistence(timeout: 120))
        let fit = app.buttons["camera.fit"]
        if fit.waitForExistence(timeout: 5) && fit.isHittable { fit.tap() }
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        if !app.descendants(matching: .any)["selection.bar"].exists {
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: tool)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 15), .completed, "Paint needs the selected cube")
        tool.tap()

        let bar = app.descendants(matching: .any)["paint.bar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 15), "Paint shows its bar")
        for id in ["paint.tab.supports", "paint.tab.colour", "paint.tab.seam", "paint.tool.circle", "paint.tool.sphere",
                   "paint.state.enforce", "paint.state.block", "paint.state.erase", "paint.undo", "paint.done", "paint.fingers"] {
            let control = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(control.exists, "\(id) is on the paint bar")
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, "\(id) is a full-size target")
            XCTAssertTrue(canvas.frame.contains(control.frame), "\(id) is on the canvas: \(control.frame) in \(canvas.frame)")
        }
        let status = app.staticTexts["paint.status"]
        XCTAssertTrue(status.label.hasPrefix("Paint where supports go"), status.label)
        // "Paint with finger" is on the bar, and the hint says how to move the view either way.
        let fingers = app.buttons["paint.fingers"]
        let hint = app.staticTexts["paint.viewHint"]
        let wasOn = fingers.value as? String == "On"
        XCTAssertEqual(hint.label, wasOn ? "Two fingers turn the view, three move it" : "Drag with a finger to move the view")
        fingers.tap()
        XCTAssertTrue(waitUntil(5) { (fingers.value as? String == "On") != wasOn }, "The switch flips")
        XCTAssertEqual(hint.label, wasOn ? "Drag with a finger to move the view" : "Two fingers turn the view, three move it")
        fingers.tap()
        if fingers.value as? String == "On" { fingers.tap() }
        XCTAssertTrue(waitUntil(5) { fingers.value as? String == "Off" })
        let unpainted = status.label
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertFalse(waitUntil(2) { status.label != unpainted }, "Finger painting off also blocks a tap")
        XCTAssertFalse(app.buttons["paint.undo"].isEnabled, "An ignored tap must not create a stroke")
        fingers.tap()
        XCTAssertTrue(waitUntil(5) { fingers.value as? String == "On" })

        // A tap with finger painting on paints one dab.
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(waitUntil(15) { status.label.hasPrefix("Enforced") }, "The dab is painted: \(status.label)")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "paint-supports-dab"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["paint.undo"].tap()
        XCTAssertTrue(waitUntil(10) { status.label.hasPrefix("Paint where supports go") }, "Undo takes the stroke back")

        // Desktop's Section view: ⋯ › Section view shows a slider row; Reset
        // direction and the close button take the cut away again.
        app.buttons["paint.more"].tap()
        let sectionToggle = app.buttons["Section view"].firstMatch
        XCTAssertTrue(sectionToggle.waitForExistence(timeout: 5), "Section view is in the paint menu")
        sectionToggle.tap()
        let slider = app.sliders["paint.section"]
        XCTAssertTrue(slider.waitForExistence(timeout: 5), "The section slider shows")
        let reset = app.buttons["paint.section.reset"]
        XCTAssertFalse(reset.isEnabled, "Nothing to reset at 0 %")
        slider.adjust(toNormalizedSliderPosition: 0.6)
        XCTAssertTrue(waitUntil(5) { reset.isEnabled }, "Reset direction is on once the object is cut")
        XCTAssertTrue(canvas.frame.contains(slider.frame), "The slider is on the canvas: \(slider.frame)")
        for id in ["paint.section.reset", "paint.section.close"] {
            let control = app.descendants(matching: .any)[id].firstMatch
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, "\(id) is a full-size target")
            XCTAssertTrue(canvas.frame.contains(control.frame), "\(id) is on the canvas: \(control.frame) in \(canvas.frame)")
        }
        let sectionShot = XCTAttachment(screenshot: app.screenshot())
        sectionShot.name = "paint-section-view"; sectionShot.lifetime = .keepAlways; add(sectionShot)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            sleep(1)
            let marker = FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt")
            try? "paint-filled-section".write(to: marker, atomically: true, encoding: .utf8)
            sleep(3)
        }
        reset.tap()
        XCTAssertTrue(waitUntil(5) { !reset.isEnabled }, "Reset direction shows the whole object again")
        app.buttons["paint.section.close"].tap()
        XCTAssertTrue(slider.waitForNonExistence(timeout: 5), "Close hides the section row")

        app.buttons["paint.tab.seam"].tap()
        XCTAssertTrue(waitUntil(10) { status.label.contains("seam") }, "The seam tab paints seams: \(status.label)")

        // Colour has desktop's five tools; Fill paints the touched face, and
        // the colour paint stays on the object after Done.
        app.buttons["paint.tab.colour"].tap()
        XCTAssertTrue(waitUntil(10) { !status.label.contains("seam") }, "The colour tab: \(status.label)")
        for id in ["paint.tool.triangle", "paint.tool.height", "paint.tool.fill"] {
            XCTAssertTrue(app.buttons[id].exists, "\(id) is offered for colour")
        }
        app.buttons["paint.tool.fill"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["paint.angle"].waitForExistence(timeout: 5), "Fill shows its angle")
        XCTAssertFalse(app.descendants(matching: .any)["paint.size"].exists, "…instead of the brush size")
        for id in ["paint.filament.1", "paint.state.erase", "paint.tool.circle", "paint.tool.fill", "paint.angle", "paint.undo",
                   "paint.redo", "paint.more"] {
            let control = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(control.exists, "\(id) is on the colour bar")
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, "\(id) is a full-size target")
            XCTAssertTrue(canvas.frame.contains(control.frame), "\(id) is on the canvas: \(control.frame) in \(canvas.frame)")
        }
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(waitUntil(15) { status.label.contains("cm²") }, "The fill is painted: \(status.label)")
        let fillShot = XCTAttachment(screenshot: app.screenshot())
        fillShot.name = "paint-colour-fill"; fillShot.lifetime = .keepAlways; add(fillShot)
        app.buttons["paint.done"].tap()
        XCTAssertTrue(bar.waitForNonExistence(timeout: 10), "Done leaves paint mode")
        XCTAssertTrue(app.descendants(matching: .any)["selection.bar"].waitForExistence(timeout: 5), "…back to the object bar")
        XCTAssertTrue(waitUntil(10) { (canvas.value as? String ?? "").contains("with color paint") },
                      "The colour paint shows on the canvas: \(canvas.value as? String ?? "")")
        let painted = XCTAttachment(screenshot: app.screenshot())
        painted.name = "colour-paint-after-done"; painted.lifetime = .keepAlways; add(painted)
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }
}
