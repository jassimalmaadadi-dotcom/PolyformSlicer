import XCTest

/// Phase 1's offline Preview journey. Real local slicing; no printer operations.
@MainActor final class StudioUIRefreshPhase1UITests: XCTestCase {
    private var app: XCUIApplication!
    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func wait(_ format: String, _ e: XCUIElement, timeout: TimeInterval = 20,
                      file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: e)], timeout: timeout), .completed,
                       "\(e.identifier): \(format)", file: file, line: line)
    }
    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + "-tree"; tree.lifetime = .keepAlways; add(tree)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
            sleep(3)
        }
    }
    private func launch(light: Bool = true, large: Bool = false, multiple: Bool = false, sampled: Bool = false) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator only")
        #else
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString,
                                 "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
                                 "STUDIO_UI_TEST_KEYBOARD": "disconnected",
                                 "STUDIO_UI_TEST_APPEARANCE": light ? "Light" : "Dark",
                                 "STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        if multiple {
            app.launchEnvironment["STUDIO_UI_TEST_PRIME_TOWER"] = "1"
            app.launchEnvironment["STUDIO_UI_TEST_PREVIEW_MISSING_PRICE"] = "1"
        }
        if sampled { app.launchEnvironment["STUDIO_UI_TEST_PREVIEW_SAMPLED"] = "1" }
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let launched = app!; addTeardownBlock { @MainActor in launched.terminate() }
        wait("value BEGINSWITH 'UI test cube'", app.buttons["document.actions"], timeout: 120)
        if multiple {
            // Fixture completion deselects both objects after arranging.
            wait("exists == false", app.buttons["selection.more"], timeout: 90)
        } else { XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120)) }
        wait("exists == true AND enabled == true", app.buttons["slice.plate"], timeout: 90)
        #endif
    }
    private func slice() {
        app.buttons["slice.plate"].tap()
        wait("exists == true AND enabled == true", app.sliders["preview.layer"], timeout: 300)
        wait("exists == true", element("stats.summary.cost"))
    }
    func testPreviewInLight() throws { try inspect(light: true, large: false) }
    func testPreviewInDark() throws { try inspect(light: false, large: false) }
    func testPreviewAtLargestText() throws { try inspect(light: true, large: true) }
    private func inspect(light: Bool, large: Bool) throws {
        try launch(light: light, large: large)
        let suffix = large ? "largest" : light ? "light" : "dark"
        slice()
        XCTAssertFalse(app.buttons["slice.plate"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "export.menu").count, 1)
        XCTAssertFalse(app.scrollViews["sidebar"].exists)
        XCTAssertFalse(element("preview.gcodeWindow").exists)
        XCTAssertFalse(element("preview.fullDetail").exists, "The complete small cube needs no simplified-view chip")
        XCTAssertEqual(element("preview.scheme").value as? String, "Line type")
        XCTAssertTrue(app.buttons["preview.legend.summary"].exists)
        let facts = ["time", "filament", "layers", "cost"].map { element("stats.summary." + $0) }
        for fact in facts { XCTAssertTrue(fact.exists); XCTAssertTrue(app.frame.contains(fact.frame)) }
        XCTAssertLessThan(facts[0].frame.minY, facts[2].frame.minY)
        if large {
            for index in 1..<facts.count { XCTAssertGreaterThan(facts[index].frame.minY, facts[index-1].frame.minY) }
        } else {
            XCTAssertLessThan(facts[0].frame.minX, facts[1].frame.minX)
            XCTAssertLessThan(facts[2].frame.minX, facts[3].frame.minX)
        }
        XCTAssertTrue(facts[1].staticTexts.allElementsBoundByIndex.contains { $0.label.hasSuffix(" g") })
        XCTAssertTrue(facts[3].staticTexts.allElementsBoundByIndex.contains { $0.label.hasPrefix("≈") })
        capture("phase1-folded-" + suffix)
        app.buttons["preview.legend.summary"].tap()
        XCTAssertTrue(app.buttons["preview.legend.fold"].waitForExistence(timeout: 5))
        for fact in facts { XCTAssertTrue(fact.exists) }
        XCTAssertGreaterThan(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'stats.feature.' OR identifier BEGINSWITH 'preview.legend.role.'")).count, 0)
        capture("phase1-unfolded-" + suffix)
        if large {
            let legend = element("preview.result")
            for _ in 0..<5 where !element("preview.details").isHittable { legend.swipeUp() }
            XCTAssertTrue(element("preview.details").isHittable, "The whole legend scrolls to its details at largest text")
            capture("phase1-legend-scrolled-largest")
            for _ in 0..<6 where !app.buttons["preview.legend.fold"].isHittable { legend.swipeDown() }
        }
        app.buttons["preview.legend.fold"].tap()
        app.buttons["preview.moves.gcode"].tap()
        XCTAssertTrue(element("preview.gcodeWindow").waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(element("preview.gcodeWindow").frame.minY, element("preview.result").frame.maxY)
        XCTAssertTrue(app.frame.contains(element("preview.gcodeWindow").frame), "The dock stays on screen")
        capture("phase1-gcode-" + suffix)
        app.buttons["preview.moves.gcode"].tap()
        app.buttons["export.menu"].tap()
        for id in ["export.plate", "export.gcode", "export.toolpaths"] {
            XCTAssertTrue(app.buttons[id].waitForExistence(timeout: 5), id)
        }
        XCTAssertFalse(app.buttons["export.allPlatesSliced"].exists, "A one-plate project has no redundant all-plates action")
        capture("phase1-export-" + suffix)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.6)).tap()
    }
    func testResultsAndSettingsUseOnePanelAcrossRepeatedSwitches() throws {
        try launch()
        slice()
        let edit = app.buttons["preview.results.edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["document.undo"].exists, "Preview must retain named Undo")
        for cycle in 0..<6 {
            edit.tap()
            let back = app.buttons["preview.results.back"]
            XCTAssertTrue(back.waitForExistence(timeout: 5))
            XCTAssertTrue(app.scrollViews["sidebar"].exists)
            XCTAssertFalse(element("preview.result").exists, "Settings must replace results, not crowd the model")
            XCTAssertTrue(app.sliders["preview.layer"].exists, "Editing settings keeps layer navigation available")
            back.tap()
            XCTAssertTrue(edit.waitForExistence(timeout: 5))
            XCTAssertTrue(element("preview.result").exists)
            XCTAssertFalse(app.scrollViews["sidebar"].exists)
            if cycle == 0 || cycle == 5 { capture("results-settings-cycle-\(cycle)") }
        }
        let camera = app.buttons["camera.menu"]
        let moves = app.sliders["preview.moves"]
        XCTAssertLessThanOrEqual(camera.frame.maxX, moves.frame.minX, "View and playback controls must not overlap")
    }

    func testCompactResultsReturnClosesInspector() throws {
        try launch(large: true)
        slice()
        let edit = app.buttons["preview.results.edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        edit.tap()
        let back = app.buttons["preview.results.back"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        wait("exists == false", back)
        XCTAssertTrue(edit.isHittable, "Back to results must dismiss the compact inspector")
        capture("results-return-largest")
    }

    func testSidebarMemoryAndKeyboardNavigation() throws {
        try launch()
        XCTAssertEqual(app.buttons["sidebar.toggle"].value as? String, "Shown")
        slice()
        let toggle = app.buttons["sidebar.toggle"]
        XCTAssertEqual(toggle.value as? String, "Hidden")
        toggle.tap(); wait("value == 'Shown'", toggle)
        XCTAssertTrue(app.scrollViews["sidebar"].waitForExistence(timeout: 5))
        capture("phase1-sidebar-shown")
        app.buttons["workspace.prepare"].tap()
        XCTAssertEqual(toggle.value as? String, "Shown")
        toggle.tap(); wait("value == 'Hidden'", toggle)
        app.buttons["workspace.preview"].tap()
        XCTAssertEqual(toggle.value as? String, "Shown", "Prepare and Preview remember separate choices")
        app.typeKey(XCUIKeyboardKey.tab, modifierFlags: .shift)
        wait("value == 'Hidden'", toggle)
        let layer = app.sliders["preview.layer"]
        let initialLayer = layer.value as? String
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        wait("value != %@".replacingOccurrences(of: "%@", with: "'\(initialLayer ?? "")'"), layer)
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [])
        wait("value == '\(initialLayer ?? "")'", layer)
        let move = app.sliders["preview.moves"]
        XCTAssertEqual(move.value as? String, "Whole layer")
        app.typeKey(XCUIKeyboardKey.leftArrow, modifierFlags: .shift)
        wait("value != 'Whole layer'", move)
        capture("phase1-keyboard-moves")
        app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: .shift)
        wait("value == 'Whole layer'", move)
        app.buttons["preview.moves.play"].tap()
        wait("label == 'Pause'", app.buttons["preview.moves.play"])
        app.typeKey(XCUIKeyboardKey.leftArrow, modifierFlags: [])
        wait("label == 'Play this layer'", app.buttons["preview.moves.play"])
        let stopped = move.value as? String
        sleep(1)
        XCTAssertEqual(move.value as? String, stopped, "Keyboard stepping stops playback")
        app.buttons["workspace.prepare"].tap()
        XCTAssertEqual(toggle.value as? String, "Hidden")
        app.typeKey(XCUIKeyboardKey.tab, modifierFlags: .shift)
        wait("value == 'Shown'", toggle)
    }
    func testColourChoiceSurvivesRealReslice() throws {
        try launch()
        slice()
        element("preview.scheme").tap()
        let speed = app.buttons["Speed"]
        XCTAssertTrue(speed.waitForExistence(timeout: 5)); speed.tap()
        wait("value == 'Speed'", element("preview.scheme"))
        app.buttons["workspace.prepare"].tap()
        let x = app.textFields["selection.x"]
        XCTAssertTrue(x.waitForExistence(timeout: 5))
        x.tap()
        x.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20) + "140\n")
        wait("label == 'Slice plate'", app.buttons["slice.plate"])
        slice()
        XCTAssertEqual(element("preview.scheme").value as? String, "Speed", "A new real slice preserves the chosen colour scheme")
        capture("phase2-preview-choice-after-reslice")
    }
    func testMultipleFilamentsAndMissingPriceLink() throws {
        try launch(multiple: true)
        slice()
        XCTAssertEqual(element("preview.scheme").value as? String, "Filament")
        let add = app.buttons["preview.cost.addPrice"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        app.buttons["preview.legend.summary"].tap()
        capture("phase1-two-materials")
        add.tap()
        XCTAssertTrue(app.buttons["settings.close"].waitForExistence(timeout: 10))
        let prices = app.textFields.matching(NSPredicate(format: "identifier BEGINSWITH 'settings.filament_cost'"))
        XCTAssertEqual(prices.count, 1, "The link shows the matching filament's price field")
        XCTAssertEqual(prices.firstMatch.value as? String, "0", "The missing second price opens, not the priced first slot")
        capture("phase1-add-price")
        app.buttons["settings.close"].tap()
    }
    func testAllPlatesExportFromEmptyActivePlate() throws {
        try launch()
        app.buttons["plate.add"].tap()
        let empty = app.buttons["plate.chip.2"]
        XCTAssertTrue(empty.waitForExistence(timeout: 10))
        wait("selected == true", empty)
        XCTAssertTrue(empty.label.localizedCaseInsensitiveContains("empty"))
        app.buttons["workspace.preview"].tap()
        XCTAssertTrue(app.buttons["export.menu"].waitForExistence(timeout: 10))
        app.buttons["export.menu"].tap()
        let all = app.buttons["export.allPlatesSliced"]
        XCTAssertTrue(all.waitForExistence(timeout: 10)); XCTAssertTrue(all.isEnabled)
        XCTAssertFalse(app.buttons["export.plate"].isEnabled)
        XCTAssertFalse(app.buttons["export.gcode"].isEnabled)
        capture("phase1-empty-plate-export")
        all.tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 180))
        capture("phase1-all-plates-files")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 20))
        XCTAssertTrue(app.buttons["workspace.preview"].isSelected)
    }
    func testSimplifiedChipAndFullLayerReturn() throws {
        try launch(sampled: true)
        slice()
        let chip = app.buttons["preview.fullDetail"]
        XCTAssertTrue(chip.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(chip.frame.minX, element("preview.result").frame.maxX)
        capture("phase1-simplified")
        chip.tap()
        let full = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '· full detail'")).firstMatch
        XCTAssertTrue(full.waitForExistence(timeout: 60), "The real layer archive is loaded")
        XCTAssertFalse(chip.exists)
        XCTAssertTrue(app.buttons["preview.detail.cancel"].exists)
        capture("phase1-full-layer")
        app.buttons["preview.detail.cancel"].tap()
        XCTAssertTrue(chip.waitForExistence(timeout: 10))
    }
}
