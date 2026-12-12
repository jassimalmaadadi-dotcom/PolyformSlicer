import XCTest

/// Phase 0 only. Fixtures and local slicing; no physical-device operations.
@MainActor final class StudioUIRefreshPhase0UITests: XCTestCase {
    func testSharedGroundworkInLight() throws { try inspect(light: true, large: false) }
    func testSharedGroundworkInDark() throws { try inspect(light: false, large: false) }
    func testSharedGroundworkAtLargestText() throws { try inspect(light: true, large: true) }

    private func launch(light: Bool, large: Bool, device: Bool = false) throws -> XCUIApplication {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator fixtures only")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = light ? "Light" : "Dark"
        if device { app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "filament" }
        else { app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube" }
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        if !device { XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120)) }
        return app
        #endif
    }

    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                   atomically: true, encoding: .utf8)
            sleep(3)
        }
    }

    private func targetGeometry(_ id: String, _ app: XCUIApplication, requireHittable: Bool = false) {
        let target = app.buttons[id]
        XCTAssertTrue(target.waitForExistence(timeout: 10))
        let frame = target.frame, window = app.frame
        let values = [frame.minX, frame.minY, frame.width, frame.height,
                      window.minX, window.minY, window.width, window.height]
        let receipt = XCTAttachment(string: "\(id) frame=\(frame) app=\(window) enabled=\(target.isEnabled) hittable=\(target.isHittable)")
        receipt.name = id + "-geometry"; receipt.lifetime = .keepAlways; add(receipt)
        XCTAssertTrue(values.allSatisfy { $0.isFinite }, "Target and app frames must be finite: " + id)
        XCTAssertGreaterThanOrEqual(frame.width, 44)
        XCTAssertGreaterThanOrEqual(frame.height, 44)
        XCTAssertTrue(window.contains(frame), "Complete target must fit the app: " + id)
        if requireHittable {
            XCTAssertTrue(target.isEnabled, "Target must be enabled: " + id)
            XCTAssertTrue(target.isHittable, "Target must be hittable: " + id)
        }
    }

    private func singleAction(_ id: String, _ app: XCUIApplication, requireHittable: Bool = false) {
        targetGeometry(id, app, requireHittable: requireHittable)
        XCTAssertFalse(app.buttons[id + ".options"].exists, "A single action has no duplicate options target")
    }

    // Resolve the native menu from one accessibility snapshot, as in the UX tour.
    // Its collection frame protects the complete menu, including offscreen rows.
    private func exportPopupFrame(_ root: XCUIElementSnapshot) throws -> CGRect? {
        let keys = ["export.plate", "export.gcode", "export.toolpaths"]
        let labels = ["Sliced plate (.3mf)", "G-code (.gcode)", "Toolpaths (.obj)"]
        var candidates: [(frame: CGRect, depth: Int)] = []
        func finite(_ rect: CGRect) -> Bool {
            [rect.minX, rect.minY, rect.width, rect.height].allSatisfy { $0.isFinite } &&
                rect.width > 0 && rect.height > 0
        }
        func visit(_ node: XCUIElementSnapshot, depth: Int, wrappers: [CGRect], screen: CGRect) {
            let screen = node.elementType == .window && finite(node.frame) ? screen.intersection(node.frame) : screen
            let wrappers = node.elementType == .other && finite(node.frame) ? wrappers + [node.frame] : wrappers
            if node.elementType == .collectionView, finite(node.frame) {
                var rows: [(id: String, label: String, frame: CGRect)] = []
                func owned(_ child: XCUIElementSnapshot) {
                    if child.elementType == .collectionView { return }
                    if child.elementType == .button { rows.append((child.identifier, child.label, child.frame)) }
                    child.children.forEach(owned)
                }
                node.children.forEach(owned)
                let ownBounds = wrappers.reversed().first { bounds in
                    abs(bounds.minX - node.frame.minX) <= 2 && abs(bounds.minY - node.frame.minY) <= 2 &&
                        abs(bounds.width - node.frame.width) <= 2 && bounds.height > 20
                }
                let viewport = (ownBounds?.intersection(screen) ?? .null).intersection(root.frame.insetBy(dx: 4, dy: 28))
                let matches = rows.contains { row in
                    finite(row.frame) && viewport.insetBy(dx: -1, dy: -1).contains(row.frame) &&
                        (keys.contains(row.id) || labels.contains(row.label))
                }
                if finite(viewport), viewport.width > 40, viewport.height > 20, matches {
                    candidates.append((node.frame, depth))
                }
            }
            node.children.forEach { visit($0, depth: depth + 1, wrappers: wrappers, screen: screen) }
        }
        guard finite(root.frame) else { return nil }
        visit(root, depth: 0, wrappers: [], screen: root.frame)
        guard let depth = candidates.map(\.depth).max() else { return nil }
        let deepest = candidates.filter { $0.depth == depth }
        // Fail closed on ambiguity rather than tapping near an unidentified menu.
        guard deepest.count == 1 else { throw ExportPopupError.ambiguous }
        return deepest[0].frame
    }

    private enum ExportPopupError: Error { case ambiguous }

    private func dismissExportPopup(_ app: XCUIApplication) throws {
        let snapshot = try app.snapshot()
        let menu = try XCTUnwrap(exportPopupFrame(snapshot), "Identify the Export popup before dismissal")
        let bounds = snapshot.frame
        let points = [CGPoint(x: bounds.minX + 12, y: bounds.midY), CGPoint(x: bounds.maxX - 12, y: bounds.midY),
                      CGPoint(x: bounds.minX + 12, y: bounds.minY + 44), CGPoint(x: bounds.maxX - 12, y: bounds.minY + 44)]
        let point = try XCTUnwrap(points.first { bounds.contains($0) && !menu.contains($0) },
                                  "No measured outside-menu point")
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x - bounds.minX, dy: point.y - bounds.minY)).tap()
        let retired = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let current = try? app.snapshot() else { return false }
            do { return try self.exportPopupFrame(current) == nil } catch { return false }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [retired], timeout: 5), .completed, "Export popup must retire")
        for id in ["export.plate", "export.gcode", "export.toolpaths"] {
            XCTAssertTrue(app.buttons[id].waitForNonExistence(timeout: 5), "Export choice remains: \(id)")
        }
    }

    private func inspect(light: Bool, large: Bool) throws {
        let suffix = large ? "largest" : light ? "light" : "dark"
        let app = try launch(light: light, large: large)
        singleAction("slice.plate", app)
        singleAction("print.plate", app)
        XCTAssertEqual(app.textFields["selection.rotation"].value as? String, "0")
        XCTAssertEqual(app.textFields["selection.scale"].value as? String, "100")
        capture("phase0-prepare-" + suffix, app)

        XCTAssertFalse(app.buttons["export.menu"].exists, "Export appears after the real cube is sliced")
        let slice = app.buttons["slice.plate"]
        XCTAssertTrue(slice.isEnabled)
        XCTAssertTrue(slice.isHittable)
        slice.tap()
        let exported = app.buttons["export.menu"]
        XCTAssertTrue(exported.waitForExistence(timeout: 120), "Local cube slicing finishes")
        XCTAssertTrue(app.buttons["workspace.preview"].isSelected)
        XCTAssertFalse(app.buttons["slice.plate"].exists, "Preview has no redundant Sliced button")
        XCTAssertFalse(app.buttons["slice.plate.options"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "export.menu").count, 1)
        singleAction("print.plate", app, requireHittable: true)
        targetGeometry("export.menu", app, requireHittable: true)
        targetGeometry("preview.results.edit", app, requireHittable: true)
        targetGeometry("preview.results.saveUSB", app, requireHittable: true)
        let edit = app.buttons["preview.results.edit"], save = app.buttons["preview.results.saveUSB"]
        XCTAssertFalse(edit.frame.intersects(save.frame))
        if large {
            XCTAssertLessThanOrEqual(edit.frame.maxY, save.frame.minY)
            XCTAssertTrue(app.frame.contains(save.frame))
        }
        let preview = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        preview.name = "preview-actions-" + suffix
        preview.lifetime = .keepAlways
        add(preview)
        exported.tap()
        for id in ["export.plate", "export.gcode", "export.toolpaths"] {
            XCTAssertTrue(app.buttons[id].waitForExistence(timeout: 5), "Export retains \(id)")
        }
        XCTAssertFalse(app.buttons["export.allPlatesSliced"].exists, "A one-plate project needs only its plate export")
        XCTAssertTrue(app.buttons["export.plate"].isEnabled)
        try dismissExportPopup(app)
        capture("phase0-sliced-" + suffix, app)
        let prepare = app.buttons["workspace.prepare"]
        XCTAssertTrue(prepare.isHittable, "Prepare must be available after Export closes")
        prepare.tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: prepare)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed, "Prepare must be selected")
        singleAction("slice.plate", app)
        singleAction("print.plate", app)

        app.buttons["app.settings.open"].tap()
        XCTAssertTrue(app.buttons["app.settings.done"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["app.settings.currency"].exists, "Owner chose a shared price unit with no currency setup")
        capture("phase0-app-settings-" + suffix, app)
        app.buttons["app.settings.done"].tap()
        app.terminate()

        let device = try launch(light: light, large: large, device: true)
        device.buttons["workspace.device"].tap()
        let hotends = device.buttons["device.tab.hotends"]
        XCTAssertTrue(hotends.waitForExistence(timeout: 15)); hotends.tap()
        let read = device.buttons["hotends.rack.readAll"]
        XCTAssertTrue(read.waitForExistence(timeout: 20))
        for _ in 0..<5 where !read.isHittable { device.swipeUp() }
        XCTAssertTrue(read.isHittable)
        capture("phase0-hotends-" + suffix, device)
        // Do not tap Read All, Home rack or any hardware action, even in this fixture.
        device.terminate()
    }
}
