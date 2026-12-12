import XCTest

@MainActor final class StudioHomeUITests: XCTestCase {
    private var app: XCUIApplication!
    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func wait(_ value: XCUIElement, timeout: TimeInterval = 100) {
        XCTAssertTrue(value.waitForExistence(timeout: timeout), value.identifier)
        let condition = NSPredicate(format: "enabled == true AND hittable == true")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: condition, object: value)], timeout: timeout), .completed, value.identifier)
    }
    private func tap(_ id: String) { let value = element(id); wait(value); value.tap() }
    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + "-tree"; tree.lifetime = .keepAlways; add(tree)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
            sleep(3)
        }
    }
    private func launch(dark: Bool = false, large: Bool = false, fixture: String? = nil, realSample: Bool = false, showLabels: Bool = false) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Owned simulator projects only")
        #else
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString, "STUDIO_UI_TEST_HOME": "1",
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0", "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected", "STUDIO_UI_TEST_APPEARANCE": dark ? "Dark" : "Light"]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        if let fixture { app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = fixture }
        if realSample { app.launchEnvironment["STUDIO_UI_TEST_REAL_SAMPLE"] = "1" }
        if showLabels { app.launchArguments += ["-canvas.showLabels", "YES"] }
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in self.app?.terminate() }
        wait(element("home.new"))
        #endif
    }
    private func tapNativeMenuAction(_ label: String) {
        // Keep the native label locator; identify its owned menu viewport
        // before scrolling so an exaggerated collection frame cannot hit Home.
        let action = app.buttons[label]
        XCTAssertTrue(action.waitForExistence(timeout: 10), label)
        if action.isHittable, action.frame.width > 0, action.frame.height > 0, app.frame.contains(action.frame) { action.tap(); return }
        for _ in 0..<8 {
            guard let snapshot = try? app.snapshot() else { XCTFail("Menu snapshot unavailable"); return }
            func menu(_ node: XCUIElementSnapshot, wrappers: [CGRect]) -> (viewport: CGRect, row: CGRect)? {
                if node.elementType == .collectionView {
                    var row: CGRect?
                    func owned(_ child: XCUIElementSnapshot) {
                        if child.elementType == .collectionView { return }
                        if child.elementType == .button && child.label == label { row = child.frame }
                        child.children.forEach(owned)
                    }
                    node.children.forEach(owned)
                    if let row, let bounds = wrappers.reversed().first(where: {
                        abs($0.minX - node.frame.minX) <= 2 && abs($0.minY - node.frame.minY) <= 2 &&
                        abs($0.width - node.frame.width) <= 2 && $0.height > 20
                    }) { return (node.frame.intersection(bounds).intersection(snapshot.frame), row) }
                }
                let next = node.elementType == .other ? wrappers + [node.frame] : wrappers
                for child in node.children { if let found = menu(child, wrappers: next) { return found } }
                return nil
            }
            guard let found = menu(snapshot, wrappers: []), found.viewport.width > 40, found.viewport.height > 100 else {
                XCTFail("No owned native menu viewport for " + label); return
            }
            if found.viewport.insetBy(dx: -1, dy: -1).contains(found.row) { wait(action, timeout: 10); action.tap(); return }
            let rect = found.viewport, lower = found.viewport.maxY - 35
            let upper = max(rect.minY + 35, lower - 265), up = found.row.minY >= rect.minY
            let origin = app.coordinate(withNormalizedOffset: .zero), offset = app.frame.origin
            origin.withOffset(CGVector(dx: rect.midX - offset.x, dy: (up ? lower : upper) - offset.y))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: rect.midX - offset.x,
                    dy: (up ? upper : lower) - offset.y)), withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        capture("home-native-menu-action-unreachable")
        XCTFail("Menu action was not reachable after bounded scrolling: " + label)
    }
    private func sample() {
        // UIKit's native menu exposes the visible label, not the SwiftUI ID.
        tap("document.actions"); tapNativeMenuAction("Open sample project")
        wait(element("home.show")); wait(element("slice.plate"))
        tap("home.show"); wait(element("home.continue"))
    }

    func testProductionSampleCreatesOneFriendlyHomeTile() throws {
        try launch(realSample: true)
        tap("home.new"); wait(element("workspace.prepare"))
        sample()
        let tiles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'home.project.'"))
        XCTAssertEqual(tiles.count, 1, "The sample's intermediate import and final setup share one project")
        XCTAssertTrue(tiles.firstMatch.label.contains("Sample bridge in two colors"))
        XCTAssertFalse(tiles.firstMatch.label.localizedCaseInsensitiveContains("fixture"))
        XCTAssertFalse(tiles.firstMatch.label.localizedCaseInsensitiveContains("parity"))
        capture("home-production-sample-light")
        tiles.firstMatch.tap(); wait(element("workspace.prepare"))
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }
    func testHomeOwnsTwoProjectsAndOpensTileWithoutFilesOrUnsavedQuestion() throws {
        try launch()
        XCTAssertTrue(element("home.empty").exists)
        XCTAssertFalse(element("workspace.prepare").exists)
        XCTAssertEqual(app.buttons.matching(identifier: "home.open").count, 1)
        XCTAssertTrue(app.buttons["home.open"].isHittable)
        capture("home-empty-light")
        tap("home.new"); wait(element("workspace.prepare"))
        sample()
        let tiles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'home.project.'"))
        XCTAssertEqual(tiles.count, 1)
        let firstID = tiles.element(boundBy: 0).identifier
        tap("home.new"); wait(element("workspace.prepare")); sample()
        XCTAssertEqual(tiles.count, 2)
        capture("home-projects-light")
        tap(firstID); wait(element("workspace.prepare"))
        XCTAssertFalse(app.sheets.firstMatch.exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        tap("home.show"); wait(element("home.continue"))
        XCTAssertEqual(tiles.count, 2)
        tap("home.search"); element("home.search").typeText("unmatchable project")
        XCTAssertEqual(tiles.count, 0)
        capture("home-search-empty")
    }
    func testCurrentEmptyProjectResumesWithoutLosingUndo() throws {
        try launch()
        tap("home.new"); wait(element("workspace.prepare"))
        tap("inspector.tab.objects"); tap("objects.add"); tap("Cube")
        let objects = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'"))
        wait(objects.firstMatch)
        let cubeID = objects.firstMatch.identifier
        for useTile in [false, true] {
            tap(cubeID); tap("tool.delete")
            let empty = NSPredicate { _, _ in objects.count == 0 }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: empty, object: nil)], timeout: 60), .completed)
            tap("home.show"); wait(element("home.continue"))
            let tiles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'home.project.'"))
            XCTAssertEqual(tiles.count, 1)
            capture(useTile ? "home-current-empty-tile" : "home-current-empty-continue")
            tap(useTile ? tiles.firstMatch.identifier : "home.continue")
            wait(element("workspace.prepare")); tap("document.undo")
            wait(element(cubeID))
            XCTAssertEqual(objects.count, 1, "Resuming current empty work must preserve its live Undo stack")
        }
    }
    func testHomePrinterNavigationDoesNotRequireProject() throws {
        try launch()
        XCTAssertTrue(element("home.empty").exists)
        tap("home.printer"); wait(element("device.workspace"))
        XCTAssertFalse(element("home.projects").exists)
        capture("home-printer-without-project")
        tap("home.show"); wait(element("home.new"))
        XCTAssertTrue(element("home.empty").exists)
        XCTAssertFalse(element("home.continue").exists)
    }
    func testLargePreservedProjectSlicesAndRendersLosslessOverview() throws {
        try launch(fixture: "owner-preview-qualified", showLabels: true)
        tap("home.continue"); wait(element("workspace.prepare"))
        capture("large-project-prepare")
        tap("slice.plate")
        wait(element("preview.layer"), timeout: 300)
        capture("large-project-lossless-preview")
        tap("preview.scheme"); tapNativeMenuAction("Line type")
        capture("large-project-line-type-preview")
        XCTAssertFalse(app.buttons["preview.fullDetail"].exists, "A complete overview must not offer the simplified-view fallback")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testObjectsSelectAndTwoStageMergeWithReview() throws {
        try launch()
        tap("home.new"); wait(element("workspace.prepare"))
        tap("inspector.tab.objects")
        for _ in 0..<2 {
            tap("objects.add")
            // The Add menu's item, not the first object's row (it is also named "Cube").
            let item = app.buttons.matching(NSPredicate(format: "label == 'Cube' AND NOT (identifier BEGINSWITH 'project.object.')"))
            let hittable = NSPredicate { _, _ in item.allElementsBoundByIndex.contains { $0.isHittable } }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: hittable, object: nil)], timeout: 30), .completed)
            item.allElementsBoundByIndex.first { $0.isHittable }?.tap()
        }
        let objects = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'"))
        XCTAssertEqual(objects.count, 2)
        tap("objects.selectMultiple")
        let first = objects.element(boundBy: 0); wait(first); first.tap()
        XCTAssertEqual(element("objects.selectionCount").label, "2 selected")
        first.tap(); XCTAssertEqual(element("objects.selectionCount").label, "1 selected")
        first.tap(); capture("objects-multiple-selection")
        tap("objects.merge"); wait(element("objects.mergeParts"))
        XCTAssertEqual(objects.count, 1)
        capture("objects-multipart-assembly")
        tap("objects.mergeParts")
        XCTAssertTrue(app.staticTexts["Merge into a single part?"].waitForExistence(timeout: 5))
        capture("objects-merge-parts-review")
        let confirm = app.buttons.matching(NSPredicate(format: "label == 'Merge parts'")).allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(confirm); confirm?.tap()
        let removed = NSPredicate { _, _ in !self.element("objects.mergeParts").exists }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: removed, object: nil)], timeout: 60), .completed)
        XCTAssertEqual(objects.count, 1)
        capture("objects-single-part")
    }
    func testHomeLargestTextDarkEntryAndResume() throws {
        try launch(dark: true, large: true)
        capture("home-empty-dark-largest-text")
        tap("home.new"); wait(element("workspace.prepare"))
        sample()
        capture("home-project-dark-largest-text")
        let continueButton = element("home.continue")
        XCTAssertGreaterThanOrEqual(continueButton.frame.height, 44)
        XCTAssertLessThanOrEqual(continueButton.frame.maxX, app.frame.maxX)
        tap("home.continue"); wait(element("workspace.prepare"))
    }
}

extension StudioHomeUITests {
    private func deleteProjectJourney(dark: Bool, large: Bool) throws {
        try launch(dark: dark, large: large)
        tap("home.new"); wait(element("workspace.prepare")); sample()
        let tiles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'home.project.'"))
        XCTAssertEqual(tiles.count, 1)
        let tile = tiles.firstMatch, id = String(tile.identifier.dropFirst("home.project.".count))
        let actionID = "home.projectActions." + id
        let actions = element(actionID); wait(actions)
        XCTAssertGreaterThanOrEqual(actions.frame.width, 44); XCTAssertGreaterThanOrEqual(actions.frame.height, 44)
        tap(actionID); tapNativeMenuAction("Delete project…")
        let confirmation = app.alerts["Delete project?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
        XCTAssertTrue(confirmation.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Recently deleted'")).firstMatch.exists)
        XCTAssertTrue(confirmation.staticTexts.containing(NSPredicate(format: "label CONTAINS 'closes the open project' AND label CONTAINS 'Undo history'")).firstMatch.exists)
        capture(dark ? "home-delete-confirm-dark-largest" : "home-delete-confirm-light")
        confirmation.buttons["Cancel"].tap()
        XCTAssertEqual(tiles.count, 1); XCTAssertTrue(element("home.continue").exists)
        tap(actionID); tapNativeMenuAction("Delete project…")
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10)); confirmation.buttons["Delete project"].tap()
        wait(element("home.delete.undo"))
        XCTAssertEqual(tiles.count, 0); XCTAssertFalse(element("home.continue").exists)
        capture(dark ? "home-deleted-dark-largest" : "home-deleted-light")
        tap("home.delete.undo")
        wait(element("home.project." + id)); XCTAssertEqual(tiles.count, 1)
        XCTAssertFalse(element("home.deletedNotice").exists)
        tap("home.project." + id); wait(element("workspace.prepare"))
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }
    func testHomeDeleteCancelUndoAndReopenLight() throws { try deleteProjectJourney(dark: false, large: false) }
    func testHomeDeleteCancelUndoAndReopenLargestDark() throws { try deleteProjectJourney(dark: true, large: true) }
}
