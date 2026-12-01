import XCTest

/// Drives the large preserved project through the interactions the owner
/// reported as slow, using synthesized touches (real drags and decelerations,
/// not programmatic offsets), so a profiler attached to the app records the
/// ordinary work behind each one. Diagnostic only: it checks reachability,
/// never timing. Phase markers go to `perf-journey.log` in the runner's
/// temporary directory with wall-clock times for correlating a trace.
@MainActor final class StudioPerformanceJourneyUITests: XCTestCase {
    private var app: XCUIApplication!
    private var markers: [String] = []
    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func mark(_ name: String) {
        let line = String(format: "%.3f %@", Date().timeIntervalSince1970, name)
        markers.append(line); print("PERF-JOURNEY " + line)
    }
    private func ready(_ value: XCUIElement, _ timeout: TimeInterval = 60) -> Bool {
        guard value.waitForExistence(timeout: timeout) else { return false }
        let condition = NSPredicate(format: "enabled == true AND hittable == true")
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: condition, object: value)], timeout: timeout) == .completed
    }
    private func waitFor(_ format: String, _ value: XCUIElement, _ timeout: TimeInterval = 30) -> Bool {
        XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: value)], timeout: timeout) == .completed
    }
    private func shot(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }

    /// The same Prepare sidebar scrolls and page changes on the large preserved
    /// project and on a one-cube project, for telling project-size cost apart
    /// from the sidebar's own. Run each alone with a profiler attached.
    /// Prepare pinches on the large preserved project: slow, medium and fast,
    /// in and out. Diagnostics builds record each one (pinch-*.json).
    func testPreparePinchTimingLargeProject() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Owned simulator projects only")
        #else
        app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0", "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected", "STUDIO_UI_TEST_APPEARANCE": "Light",
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": "owner-preview-qualified", "STUDIO_UI_TEST_HOME": "1"]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in self.app?.terminate() }
        XCTAssertTrue(ready(element("home.continue"), 120))
        sleep(Self.settle)
        element("home.continue").tap()
        XCTAssertTrue(ready(app.buttons["settings.page.process.quality"], 300))
        sleep(5)
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "label == '3D build plate'")).firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 30))
        for (scale, velocity) in [(1.4, 0.3), (0.7, -0.3), (1.6, 1.0), (0.6, -1.0), (2.0, 3.0), (0.5, -3.0)] as [(CGFloat, CGFloat)] {
            mark("pinch.\(scale).begin")
            canvas.pinch(withScale: scale, velocity: velocity)
            mark("pinch.\(scale).end")
            sleep(2)
        }
        #endif
    }

    func testSidebarScrollCostLargeProject() throws { try sidebarScrollCost(fixture: "owner-preview-qualified") }
    func testSidebarScrollCostCube() throws { try sidebarScrollCost(fixture: "cube") }

    private func sidebarScrollCost(fixture: String) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Owned simulator projects only")
        #else
        continueAfterFailure = true
        app = XCUIApplication()
        let large = fixture == "owner-preview-qualified"
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0", "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected", "STUDIO_UI_TEST_APPEARANCE": "Light",
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": fixture]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        if large { app.launchEnvironment["STUDIO_UI_TEST_HOME"] = "1" }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in self.app?.terminate() }
        if large {
            XCTAssertTrue(ready(element("home.continue"), 120))
            sleep(Self.settle)
            element("home.continue").tap()
        } else {
            sleep(Self.settle)
        }
        XCTAssertTrue(ready(app.buttons["settings.page.process.quality"], 300))
        sleep(3)
        let sidebar = app.scrollViews["sidebar"]
        func swipes(_ label: String) {
            mark("scroll." + label + ".begin")
            for _ in 0..<3 { sidebar.swipeUp(velocity: .fast) }
            for _ in 0..<3 { sidebar.swipeDown(velocity: .fast) }
            for _ in 0..<2 { sidebar.swipeUp(velocity: .slow) }
            for _ in 0..<2 { sidebar.swipeDown(velocity: .slow) }
            mark("scroll." + label + ".end")
        }
        func pages(_ tab: String) {
            swipes(tab + ".quality")
            for page in ["others", "strength", "quality"] {
                let button = app.buttons["settings.page.process." + page]
                guard ready(button, 20) else { XCTFail(page); continue }
                mark(tab + ".page." + page + ".begin"); button.tap(); _ = waitFor("selected == true", button, 10)
                sleep(1); mark(tab + ".page." + page + ".end")
                if page != "quality" { swipes(tab + "." + page) }
            }
        }
        // Preview has no settings sidebar: Prepare is where it scrolls.
        pages("prepare")
        let log = XCTAttachment(string: markers.joined(separator: "\n")); log.name = "scroll-cost-markers"; log.lifetime = .keepAlways; add(log)
        #endif
    }

    /// Slices the large preserved project, then drags the layer slider four
    /// times and orbits twice, each gesture 3 s apart so the runner's screen
    /// reads stay outside the app's per-gesture measurement (diagnostic builds
    /// write preview-motion files). Diagnostic only: it never checks timing.
    func testPreviewLayerDragCost() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Owned simulator projects only")
        #else
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString, "STUDIO_UI_TEST_HOME": "1",
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0", "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected", "STUDIO_UI_TEST_APPEARANCE": "Light",
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": "owner-preview-qualified"]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in self.app?.terminate() }
        XCTAssertTrue(ready(element("home.continue"), 120))
        sleep(Self.settle)
        element("home.continue").tap()
        XCTAssertTrue(ready(app.buttons["settings.page.process.quality"], 300))
        let slice = element("slice.plate")
        XCTAssertTrue(ready(slice, 60)); mark("slice.begin"); slice.tap()
        XCTAssertTrue(ready(element("preview.layer"), 600)); mark("preview.ready"); sleep(4)
        let layer = element("preview.layer")
        let top = layer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05))
        let bottom = layer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95))
        for i in 0..<4 {
            mark("layer.\(i)")
            (i % 2 == 0 ? top : bottom).press(forDuration: 0.1, thenDragTo: i % 2 == 0 ? bottom : top,
                                              withVelocity: .slow, thenHoldForDuration: 0.05)
            sleep(3)
        }
        let canvas = app.windows.firstMatch
        for i in 0..<2 {
            mark("orbit.\(i)")
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5)).press(forDuration: 0.05,
                thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: i == 0 ? 0.7 : 0.25, dy: 0.45)),
                withVelocity: .slow, thenHoldForDuration: 0.05)
            sleep(3)
        }
        mark("journey.end")
        let log = XCTAttachment(string: markers.joined(separator: "\n")); log.name = "layer-drag-markers"; log.lifetime = .keepAlways; add(log)
        #endif
    }

    func testLargeProjectInteractionJourney() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Owned simulator projects only")
        #else
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString, "STUDIO_UI_TEST_HOME": "1",
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0", "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected", "STUDIO_UI_TEST_APPEARANCE": "Light",
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": "owner-preview-qualified"]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        XCUIDevice.shared.orientation = .landscapeLeft
        mark("launch.begin")
        app.launch()
        addTeardownBlock { @MainActor in self.app?.terminate() }
        XCTAssertTrue(ready(element("home.continue"), 120))
        mark("launch.home")
        // Give a profiler attached after launch time to start sampling.
        sleep(Self.settle)
        mark("open.begin")
        element("home.continue").tap()
        XCTAssertTrue(ready(element("workspace.prepare"), 300))
        XCTAssertTrue(ready(app.buttons["settings.page.process.quality"], 120))
        mark("open.end")
        sleep(3)
        shot("journey-prepare")

        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.exists)
        func swipes(_ label: String) {
            mark("scroll." + label + ".begin")
            for _ in 0..<3 { sidebar.swipeUp(velocity: .fast) }
            for _ in 0..<3 { sidebar.swipeDown(velocity: .fast) }
            for _ in 0..<2 { sidebar.swipeUp(velocity: .slow) }
            for _ in 0..<2 { sidebar.swipeDown(velocity: .slow) }
            mark("scroll." + label + ".end")
        }
        swipes("quality.cold")
        swipes("quality.warm")

        // Page changes, cold then warm.
        let pages = ["quality", "strength", "speed", "support", "others"]
        for pass in ["cold", "warm"] {
            for page in pages {
                let tab = app.buttons["settings.page.process." + page]
                guard ready(tab, 20) else { XCTFail("Tab " + page); continue }
                mark("page." + pass + "." + page + ".begin")
                tab.tap()
                _ = waitFor("selected == true", tab, 10)
                mark("page." + pass + "." + page + ".end")
                if pass == "cold" { swipes(page) }
            }
        }

        // An ordinary settings edit through the sidebar keypad.
        let strength = app.buttons["settings.page.process.strength"]
        if ready(strength, 20) { strength.tap(); _ = waitFor("selected == true", strength, 10) }
        let walls = app.textFields["settings.wall_loops"]
        if ready(walls, 20) {
            let original = walls.value as? String ?? "2"
            for value in [original == "3" ? "4" : "3", original] {
                mark("edit.wall_loops." + value + ".begin")
                walls.tap()
                if waitFor("exists == true", app.otherElements["numeric.keypad"], 10) {
                    for _ in 0..<4 { app.buttons["numeric.key.delete"].firstMatch.tap() }
                    for character in value { app.buttons["numeric.key." + String(character)].tap() }
                    app.buttons["numeric.done"].tap()
                }
                _ = waitFor("value == '" + value + "'", walls, 20)
                mark("edit.wall_loops." + value + ".typed")
                sleep(4)
                mark("edit.wall_loops." + value + ".settled")
            }
        } else { XCTFail("wall_loops field") }
        shot("journey-edited")

        // Object selection and a typed move, rotation and scale.
        let objectsScope = element("inspector.tab.objects")
        if ready(objectsScope, 20) { objectsScope.tap() }
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'"))
        if ready(rows.firstMatch, 30) {
            mark("select.begin"); rows.firstMatch.tap(); mark("select.end")
            for (id, value) in [("selection.x", "120"), ("selection.rotation", "15"), ("selection.scale", "110")] {
                let field = app.textFields[id]
                guard ready(field, 20) else { XCTFail(id); continue }
                mark("transform." + id + ".begin")
                field.tap(); sleep(1)
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 12) + value + "\n")
                mark("transform." + id + ".typed")
                sleep(3)
                mark("transform." + id + ".settled")
            }
        } else { XCTFail("object rows") }
        let arrange = element("tool.arrange")
        if ready(arrange, 20) {
            mark("arrange.begin"); arrange.tap(); sleep(4); mark("arrange.settled")
        }
        let undo = element("document.undo")
        for step in 0..<3 where ready(undo, 10) {
            mark("undo.\(step).begin"); undo.tap(); sleep(2); mark("undo.\(step).settled")
        }
        shot("journey-transformed")

        // Scroll through the deferred recovery save (10 s idle) after edits.
        let global = element("inspector.tab.process")
        if ready(global, 20) { global.tap() }
        mark("autosave.window.begin")
        let until = Date().addingTimeInterval(16)
        while Date() < until { sidebar.swipeUp(velocity: .slow); sidebar.swipeDown(velocity: .slow) }
        mark("autosave.window.end")

        // Slice and preview navigation.
        let slice = element("slice.plate")
        if ready(slice, 30) {
            mark("slice.begin"); slice.tap()
            XCTAssertTrue(ready(element("preview.layer"), 600))
            mark("slice.preview")
            sleep(4)
            shot("journey-preview")
            let layer = element("preview.layer")
            mark("preview.layer.drag.begin")
            let top = layer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05))
            let bottom = layer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95))
            top.press(forDuration: 0.1, thenDragTo: bottom, withVelocity: .slow, thenHoldForDuration: 0.2)
            bottom.press(forDuration: 0.1, thenDragTo: top, withVelocity: .fast, thenHoldForDuration: 0.2)
            mark("preview.layer.drag.end")
            let canvas = app.otherElements["workspace.preview"].exists ? app.otherElements["workspace.preview"] : app.windows.firstMatch
            mark("preview.orbit.begin")
            let center = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5))
            center.press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.45)),
                         withVelocity: .slow, thenHoldForDuration: 0.1)
            mark("preview.orbit.end")
            let prepare = element("workspace.prepare")
            if ready(prepare, 20) { mark("tab.prepare.begin"); prepare.tap(); sleep(2); mark("tab.prepare.end") }
            let preview = element("workspace.preview")
            if ready(preview, 20) { mark("tab.preview.begin"); preview.tap(); sleep(3); mark("tab.preview.end") }
        } else { XCTFail("slice") }
        mark("journey.end")
        let log = XCTAttachment(string: markers.joined(separator: "\n")); log.name = "perf-journey-markers"; log.lifetime = .keepAlways; add(log)
        #endif
    }

    /// Seconds to wait on Home before opening, for a profiler attaching to the
    /// launched process.
    private static var settle: UInt32 {
        UInt32(ProcessInfo.processInfo.environment["STUDIO_PERF_JOURNEY_SETTLE"] ?? "") ?? 12
    }
}
