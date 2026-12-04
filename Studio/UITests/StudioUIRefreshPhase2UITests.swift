import XCTest
import UIKit

/// Phase 2 stays offline: local cube, slicing and read-only preset comparison.
@MainActor final class StudioUIRefreshPhase2UITests: XCTestCase {
    private var app: XCUIApplication!
    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func wait(_ format: String, _ item: XCUIElement, timeout: TimeInterval = 20,
                      file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: item)], timeout: timeout),
                       .completed, "\(item.identifier): \(format)", file: file, line: line)
    }
    private func waitValue(_ expected: String, _ item: XCUIElement, timeout: TimeInterval = 20) {
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: item)], timeout: timeout),
                       .completed, "\(item.identifier) should show \(expected)")
    }
    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + "-tree"; tree.lifetime = .keepAlways; add(tree)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
            sleep(3)
        }
    }
    private func launch(light: Bool = true, large: Bool = false, realSample: Bool = false, framingFiles: Bool = false) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator only")
        #else
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString,
                                 "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
                                 "STUDIO_UI_TEST_KEYBOARD": "disconnected",
                                 "STUDIO_UI_TEST_APPEARANCE": light ? "Light" : "Dark",
                                 "STUDIO_UI_TEST_PACKAGE_FIXTURE": realSample ? "" : "cube"]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        if framingFiles { app.launchEnvironment["STUDIO_UI_TEST_FRAMING_FILES"] = "1" }
        if realSample { app.launchEnvironment["STUDIO_UI_TEST_REAL_SAMPLE"] = "1" }
        else { app.launchEnvironment["STUDIO_UI_TEST_CUBE_SIZE"] = "20" }
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let launched = app!; addTeardownBlock { @MainActor in launched.terminate() }
        if realSample {
            wait("exists == true AND enabled == true AND hittable == true", app.buttons["document.actions"], timeout: 120)
            app.buttons["document.actions"].tap()
            let sample = app.buttons["Open sample project"]
            XCTAssertTrue(sample.waitForExistence(timeout: 10)); sample.tap()
        } else {
            wait("value BEGINSWITH 'UI test cube'", app.buttons["document.actions"], timeout: 120)
            XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        }
        wait("exists == true AND enabled == true", app.buttons["slice.plate"], timeout: realSample ? 180 : 90)
        #endif
    }
    func testResizeHandleRemainsVisibleAndStationaryDuringDrag() throws {
        try launch()
        assertFraming()
        // The resize handle belongs to the Scale tool (a selected object carries no buttons).
        app.buttons["tool.scale"].tap()
        let knob = element("canvas.knob.resize"), free = element("canvas.free.bounds")
        wait("exists == true", knob)
        let scale = app.textFields["selection.scale"]
        let originalScale = try XCTUnwrap(scale.value as? String)
        let start = knob.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let travel = min(CGFloat(260), free.frame.maxX - knob.frame.midX - 24)
        XCTAssertGreaterThan(travel, 40, "The resize drag has room to enlarge the real model")
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: travel, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        wait("label BEGINSWITH 'Undo Scale'", app.buttons["document.undo"])
        XCTAssertNotEqual(scale.value as? String, originalScale, "The gesture changes the engine-backed scale")
        let record = element("canvas.handle.drag")
        XCTAssertTrue(record.waitForExistence(timeout: 10))
        let values = try XCTUnwrap(record.value as? String).split(separator: "|")
        XCTAssertEqual(values.count, 3)
        XCTAssertGreaterThan(try XCTUnwrap(Int(values[0])), 1, "Observe multiple rendered frames during the actual gesture")
        XCTAssertEqual(try XCTUnwrap(Double(values[1])), 0, accuracy: 0.01, "The grabbed handle never shifts under the finger")
        XCTAssertEqual(try XCTUnwrap(Int(values[2])), 0, "The grabbed handle never disappears during scaling")
        capture("phase3-resize-drag-anchor")
        app.buttons["document.undo"].tap()
        waitValue(originalScale, scale)
        assertFraming(scaleToolActive: true)   // the Scale tool is still on: its handle stays
    }

    private func rotateField(_ axis: String, to value: String) {
        let field = app.textFields["mode.rotate." + axis]
        wait("exists == true AND enabled == true AND hittable == true", field)
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 24) + value + "\n")
        waitValue(value, field)
        wait("exists == true AND enabled == true", app.buttons["document.undo"])
    }

    private func rotationHandle(_ axis: String) -> XCUIElement {
        let knob = element("canvas.knob.rotate." + axis)
        // The parent Metal canvas receives the gesture. Its visible handle
        // is a non-interactive UIKit child, so AX isHittable is not its input contract.
        wait("exists == true", knob)
        XCTAssertGreaterThanOrEqual(knob.frame.width, 44)
        XCTAssertGreaterThanOrEqual(knob.frame.height, 44)
        XCTAssertTrue(element("canvas.free.bounds").frame.contains(knob.frame))
        return knob
    }

    func testRotateShowsThreeDegreeFieldsAndAllNumericAxesUndo() throws {
        try launch()
        XCTAssertFalse(element("canvas.knob.rotate.x").exists, "Select keeps its compact handles.")
        app.buttons["tool.rotate"].tap()
        for axis in ["x", "y", "z"] {
            _ = rotationHandle(axis)
        }
        rotateField("x", to: "20"); rotateField("y", to: "30"); rotateField("z", to: "15")
        let original = ["x": "20", "y": "30", "z": "15"]
        for axis in ["x", "y", "z"] {
            rotateField(axis, to: "42")
            for other in ["x", "y", "z"] where other != axis { waitValue(original[other]!, app.textFields["mode.rotate." + other]) }
            app.buttons["document.undo"].tap()
            for other in ["x", "y", "z"] { waitValue(original[other]!, app.textFields["mode.rotate." + other]) }
        }
        capture("xyz-rotation-numeric-tilted")
        app.buttons["mode.done"].tap()
        XCTAssertFalse(element("canvas.knob.rotate.x").exists)
        XCTAssertFalse(element("canvas.knob.rotate.y").exists)
    }

    func testActualXYZRingDragsOnTiltedObjectCommitOnceAndUndo() throws {
        try launch(light: false)
        app.buttons["tool.rotate"].tap()
        rotateField("x", to: "20"); rotateField("y", to: "30"); rotateField("z", to: "15")
        let original = ["x": "20", "y": "30", "z": "15"]
        for axis in ["x", "y", "z"] {
            let knob = rotationHandle(axis)
            let direction = try XCTUnwrap(knob.value as? String).split(separator: "|").compactMap { Double($0) }
            XCTAssertEqual(direction.count, 2, "Read the displayed ring tangent, without an action hook.")
            let start = knob.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let free = element("canvas.free.bounds").frame.insetBy(dx: 12, dy: 12)
            var distance: CGFloat = 70
            while distance > 20 && !free.contains(CGPoint(x: knob.frame.midX + CGFloat(direction[0]) * distance,
                                                          y: knob.frame.midY + CGFloat(direction[1]) * distance)) { distance -= 5 }
            XCTAssertGreaterThan(distance, 20)
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: CGFloat(direction[0]) * distance,
                                                                               dy: CGFloat(direction[1]) * distance)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                ["x", "y", "z"].contains { self.app.textFields["mode.rotate." + $0].value as? String != original[$0] }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 20), .completed)
            wait("exists == true AND enabled == true", app.buttons["document.undo"])
            capture("xyz-rotation-drag-" + axis)
            app.buttons["document.undo"].tap()
            for component in ["x", "y", "z"] { waitValue(original[component]!, app.textFields["mode.rotate." + component]) }
        }
    }

    func testPrepareAndCompareInLight() throws { try inspect(light: true) }
    func testPrepareAndCompareInDark() throws { try inspect(light: false) }
    /// Review fix 1: editing IDs is not an Open/Import camera request.
    /// Check the original model's actual rendered screen bounds, including
    /// empty-scene Undo, with both automatic and deliberately zoomed cameras.
    func testCloneDeleteAndUndoPreservePrepareCamera() throws {
        try launch()
        app.buttons["inspector.tab.objects"].tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'"))
        func count(_ expected: Int) {
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in rows.count == expected }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 30), .completed)
            // Empty Prepare replaces the toolbar with its Open/Import panel.
            wait("exists == true AND enabled == true", app.buttons[expected == 0 ? "document.undo" : "tool.add"])
        }
        count(1)
        let originalID = rows.element(boundBy: 0).identifier
        let original = app.buttons[originalID]
        original.tap()
        assertFraming()
        for manual in [false, true] {
            if manual {
                let before = element("canvas.selection.bounds").frame
                app.buttons["camera.menu"].tap()
                app.buttons["Zoom in"].tap()
                let zoomed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    self.element("canvas.selection.bounds").frame.height > before.height * 1.05
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [zoomed], timeout: 10), .completed)
            }
            let expected = element("canvas.selection.bounds").frame
            app.buttons["object.duplicate"].tap(); count(2)
            original.tap(); assertBoundsRestored(expected)
            app.buttons["tool.delete"].tap(); count(1)
            wait("label BEGINSWITH 'Undo Delete'", app.buttons["document.undo"])
            app.buttons["document.undo"].tap(); count(2)
            original.tap(); assertBoundsRestored(expected)
            // Undo Clone as well, then delete the last remaining object.
            wait("label BEGINSWITH 'Undo Clone'", app.buttons["document.undo"])
            app.buttons["document.undo"].tap(); count(1)
            original.tap(); assertBoundsRestored(expected)
            app.buttons["tool.delete"].tap(); count(0)
            wait("label BEGINSWITH 'Undo Delete'", app.buttons["document.undo"])
            app.buttons["document.undo"].tap(); count(1)
            original.tap(); assertBoundsRestored(expected)
            capture("phase3-camera-edits-" + (manual ? "manual" : "automatic"))
        }
    }
    /// Review fix A: explicit Open and Add imports must end manual camera
    /// control. Both operations select real STL files in the production picker.
    func testOpenAndImportAfterOrbitFrameNewGeometryAndResetManualCamera() throws {
        try launch(framingFiles: true)
        let session = try XCTUnwrap(app.launchEnvironment["STUDIO_UI_TEST_SESSION"])
        let fixtureFolder = "Phase3 Framing " + session
        let camera = element("canvas.prepare.camera")
        func cameraFields() -> [String] {
            (camera.value as? String ?? "").components(separatedBy: "|")
        }
        func tap(_ item: XCUIElement) {
            wait("exists == true AND enabled == true AND hittable == true", item)
            item.tap()
        }
        func expectObjectCount(_ count: Int) {
            wait("exists == true AND enabled == true", app.buttons["slice.plate"], timeout: 60)
            let plate = app.descendants(matching: .any).matching(NSPredicate(format:
                "label == %@ AND value BEGINSWITH %@", "3D build plate", "\(count) object")).firstMatch
            XCTAssertTrue(plate.waitForExistence(timeout: 30))
        }
        func assertAutomaticFit() throws -> String {
            wait("value BEGINSWITH 'automatic|'", camera)
            let fields = cameraFields()
            XCTAssertEqual(fields.count, 5)
            let selected = try XCTUnwrap(fields.count == 5 ? fields[1] : nil)
            XCTAssertFalse(selected.isEmpty)
            XCTAssertEqual(fields[2], selected, "Only the newly opened/imported object is the fit target")
            assertFraming()
            return selected
        }
        func orbit() throws {
            let before = cameraFields()
            XCTAssertEqual(before.count, 5)
            let free = element("canvas.free.bounds").frame
            let model = element("canvas.selection.bounds").frame
            let candidates = [CGPoint(x: free.minX + 28, y: free.minY + 28),
                              CGPoint(x: free.maxX - 150, y: free.minY + 28),
                              CGPoint(x: free.minX + 28, y: free.maxY - 90),
                              CGPoint(x: free.maxX - 150, y: free.maxY - 90)]
            let startPoint = try XCTUnwrap(candidates.first { point in
                let end = CGPoint(x: point.x + 100, y: point.y + 35)
                return !model.insetBy(dx: -50, dy: -50).contains(point)
                    && !model.insetBy(dx: -50, dy: -50).contains(end)
            }, "The orbit gesture needs clear canvas beside the actual model")
            let endPoint = CGPoint(x: startPoint.x + 100, y: startPoint.y + 35)
            XCTAssertTrue(free.contains(startPoint) && free.contains(endPoint))
            XCTAssertFalse(model.insetBy(dx: -50, dy: -50).contains(startPoint), "Orbit starts away from the model and its handles")
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(dx: startPoint.x - app.frame.minX, dy: startPoint.y - app.frame.minY))
            let end = origin.withOffset(CGVector(dx: endPoint.x - app.frame.minX, dy: endPoint.y - app.frame.minY))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            wait("value BEGINSWITH 'manual|'", camera)
            let after = cameraFields()
            XCTAssertEqual(after.count, 5)
            XCTAssertNotEqual(Array(after.suffix(2)), Array(before.suffix(2)), "The real gesture changes yaw/pitch")
        }
        func location(_ name: String) {
            let button = app.buttons[name].firstMatch
            let cell = app.cells.matching(NSPredicate(format:
                "label == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@", name, name + ",", name + "\n")).firstMatch
            let text = app.staticTexts[name].firstMatch
            func usable(_ item: XCUIElement) -> Bool { item.exists && item.isHittable }
            if name == "On My iPad", !(usable(button) || usable(cell) || usable(text)) {
                let browse = app.buttons["Browse"].firstMatch
                if usable(browse) { browse.tap() }
            }
            if name != "On My iPad", !(usable(button) || usable(cell) || usable(text)) {
                let browser = app.collectionViews.allElementsBoundByAccessibilityElement
                    .filter { $0.exists }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
                for _ in 0..<12 where !(usable(button) || usable(cell) || usable(text)) {
                    guard let browser, browser.exists else { break }
                    browser.swipeUp(velocity: .slow)
                }
            }
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in usable(button) || usable(cell) || usable(text) }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, "Exact local Files location: " + name)
            if usable(button) { button.tap() } else if usable(cell) { cell.tap() } else { text.tap() }
        }
        func chooseFixture(_ basename: String, append: Bool) {
            if append {
                tap(app.buttons["tool.add"])
                tap(app.buttons["Import model…"])
            } else {
                tap(app.buttons["document.actions"])
                tap(app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "document.open", "Open project…")).firstMatch)
                let discard = app.buttons["Discard changes and open"]
                if discard.exists { tap(discard) }
            }
            let cancel = app.buttons["Cancel"].firstMatch
            wait("exists == true AND hittable == true", cancel)
            // A second picker may remember this exact folder. Otherwise enter
            // only the local Studio folder and this run's unique fixture folder.
            let breadcrumb = app.buttons[fixtureFolder + ", Actions Menu"]
            if !breadcrumb.exists {
                location("On My iPad")
                location("Polyform Slicer")
                location(fixtureFolder)
            }
            XCTAssertTrue(breadcrumb.waitForExistence(timeout: 10), "The picker is in this run's isolated local folder")
            let filename = basename + ".stl"
            let cells = app.cells.matching(NSPredicate(format:
                "label == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@ OR label == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@",
                filename, filename + ",", filename + "\n", basename, basename + ",", basename + "\n"))
            XCTAssertTrue(cells.firstMatch.waitForExistence(timeout: 15))
            XCTAssertEqual(cells.count, 1, "Select exactly the real fixture requested")
            tap(cells.firstMatch)
            let open = app.buttons["Open"].firstMatch
            let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                !cancel.exists || (open.exists && open.isEnabled && open.isHittable)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 15), .completed)
            if cancel.exists { tap(open) }
            wait("exists == false", cancel)
        }

        expectObjectCount(1)
        _ = try assertAutomaticFit()
        try orbit()
        chooseFixture("Open cube 80 mm", append: false)
        wait("value BEGINSWITH 'Open cube 80 mm'", app.buttons["document.actions"], timeout: 60)
        expectObjectCount(1)
        let openedID = try assertAutomaticFit()
        capture("phase3-open-after-orbit-framed")

        // Keep the two real solids separate so the larger cube cannot hide the
        // newly imported part in the visual evidence. This is a real Move edit.
        let x = app.textFields["selection.x"]
        tap(x)
        x.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20) + "40\n")
        waitValue("40", x)
        wait("label BEGINSWITH 'Undo Move'", app.buttons["document.undo"])
        try orbit()
        chooseFixture("Added cube 20 mm", append: true)
        expectObjectCount(2)
        let importedID = try assertAutomaticFit()
        XCTAssertNotEqual(importedID, openedID, "Import selects and frames the new object, preserving the opened one")
        wait("value BEGINSWITH 'Open cube 80 mm'", app.buttons["document.actions"])
        tap(app.buttons["inspector.tab.objects"])
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'"))
        XCTAssertEqual(rows.count, 2)
        let openedRow = app.buttons["project.object." + openedID]
        let importedRow = app.buttons["project.object." + importedID]
        wait("value BEGINSWITH '80.0 by 80.0 by 80.0'", openedRow)
        wait("value BEGINSWITH '20.0 by 20.0 by 20.0'", importedRow)
        XCTAssertTrue(importedRow.isSelected, "The actual imported 20 mm object is selected")
        capture("phase3-import-after-orbit-framed")
    }

    func testCompareAtLargestText() throws {
        try launch(large: true)
        try compare(suffix: "largest", large: true)
    }
    func testCompareH2CLongValues() throws {
        try launch(realSample: true)
        wait("value CONTAINS 'H2C'", app.inspectorButton("profiles.printer.open"))
        capture("phase2-h2c-real-sample")
        try compare(suffix: "h2c-long-values", large: false, checkLongVectors: true)
    }
    private func inspect(light: Bool) throws {
        try launch(light: light)
        let suffix = light ? "light" : "dark"
        assertChrome(sliced: false)
        assertFraming()
        capture("phase2-prepare-" + suffix)
        let toggle = app.buttons["sidebar.toggle"]
        XCTAssertEqual(toggle.value as? String, "Shown")
        toggle.tap(); wait("value == 'Hidden'", toggle)
        assertFraming()
        capture("phase2-prepare-sidebar-hidden-" + suffix)
        toggle.tap(); wait("value == 'Shown'", toggle)
        assertFraming()

        let x = app.textFields["selection.x"]
        let original = try XCTUnwrap(x.value as? String)
        let number = try XCTUnwrap(Double(original.replacingOccurrences(of: ",", with: "")))
        x.tap()
        x.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20) + String(number + 10) + "\n")
        wait("label BEGINSWITH 'Undo Move'", app.buttons["document.undo"])
        XCTAssertNotEqual(x.value as? String, original, "The boxed X field edits the object")
        app.buttons["document.undo"].tap()
        waitValue(original, x)
        capture("phase2-field-edit-undone-" + suffix)
        try compare(suffix: suffix, large: false)

        // Both workspaces hide their sidebar, so returning cannot rely on a
        // canvas-size change to restore Prepare's camera.
        toggle.tap(); wait("value == 'Hidden'", toggle)
        assertFraming()
        let prepareBounds = element("canvas.selection.bounds").frame
        app.buttons["slice.plate"].tap()
        wait("exists == true AND enabled == true", app.sliders["preview.layer"], timeout: 300)
        XCTAssertEqual(toggle.value as? String, "Hidden")
        app.buttons["workspace.prepare"].tap()
        wait("exists == true", app.buttons["slice.plate"])
        XCTAssertEqual(toggle.value as? String, "Hidden")
        assertFraming()
        assertBoundsRestored(prepareBounds)
        capture("phase2-prepare-return-hidden-" + suffix)
        toggle.tap(); wait("value == 'Shown'", toggle)
        assertFraming()
        assertChrome(sliced: true)
        XCTAssertEqual(app.buttons["slice.plate"].label, "Sliced")
        capture("phase2-prepare-sliced-" + suffix)

        // A deliberate camera edit must survive the same roundtrip exactly.
        toggle.tap(); wait("value == 'Hidden'", toggle)
        assertFraming()
        let beforeZoom = element("canvas.selection.bounds").frame
        app.buttons["camera.menu"].tap()
        let zoom = app.buttons["Zoom in"]
        XCTAssertTrue(zoom.waitForExistence(timeout: 5)); zoom.tap()
        let enlarged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.element("canvas.selection.bounds").frame.height > beforeZoom.height * 1.05
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [enlarged], timeout: 10), .completed)
        let manualBounds = element("canvas.selection.bounds").frame
        app.buttons["workspace.preview"].tap()
        wait("exists == true", app.sliders["preview.layer"])
        XCTAssertEqual(toggle.value as? String, "Hidden")
        app.buttons["workspace.prepare"].tap()
        assertBoundsRestored(manualBounds)
        capture("phase2-prepare-manual-camera-return-" + suffix)
    }
    private func assertChrome(sliced: Bool) {
        let utility = element("toolbar.utilities")
        XCTAssertTrue(utility.exists)
        for id in ["document.undo", "document.redo", "sidebar.toggle", "app.settings.open"] {
            XCTAssertTrue(utility.frame.contains(element(id).frame), "\(id) belongs to the utilities cluster")
        }
        let middle = element("toolbar.sliceExport")
        for id in sliced ? ["slice.plate", "export.menu"] : ["slice.plate"] {
            let item = element(id)
            XCTAssertTrue(item.exists)
            XCTAssertGreaterThanOrEqual(item.frame.width, 44)
            XCTAssertGreaterThanOrEqual(item.frame.height, 44)
            XCTAssertTrue(middle.frame.contains(item.frame), "\(id) belongs to the slice/export cluster")
        }
        XCTAssertFalse(app.buttons["slice.plate.options"].exists, "The one-plate cube needs only its direct Slice action")
        let printButton = app.buttons["print.plate"]
        XCTAssertTrue(printButton.exists)
        XCTAssertGreaterThanOrEqual(printButton.frame.width, 44)
        XCTAssertGreaterThanOrEqual(printButton.frame.height, 44)
        XCTAssertTrue(app.frame.contains(printButton.frame))
        XCTAssertFalse(app.buttons["print.plate.options"].exists, "Print has only its direct action")
        XCTAssertLessThanOrEqual(utility.frame.maxX, middle.frame.minX)
        XCTAssertLessThanOrEqual(middle.frame.maxX, printButton.frame.minX)
        let canvas = element("canvas"), toolbar = element("canvas.toolbar")
        let tools = ["tool.add", "plate.add", "tool.orient", "tool.arrange", "tool.layerHeight", "tool.move", "tool.rotate",
                     "tool.scale", "tool.layOnFace", "tool.cut", "tool.paint", "tool.measure", "tool.selectMultiple"]
        for id in tools {
            let item = element(id)
            XCTAssertTrue(item.exists, id)
            XCTAssertTrue(canvas.frame.contains(item.frame), "\(id) fits in the canvas")
            XCTAssertTrue(toolbar.frame.contains(item.frame), "\(id) fits without scrolling")
        }
        XCTAssertEqual(element("tool.selectMultiple").label, "Multi-select")
        for id in ["plate.edge.arrange", "plate.edge.lock", "plate.edge.settings"] {
            XCTAssertTrue(element(id).exists)
            XCTAssertTrue(canvas.frame.contains(element(id).frame))
            XCTAssertEqual(element(id).frame.width, element("plate.edge.arrange").frame.width, accuracy: 1,
                           "All plate rail buttons have the same visible width")
        }
        XCTAssertFalse(element("plate.edge.delete").exists)
        XCTAssertFalse(element("plate.edge.orient").exists)
        for id in ["selection.x", "selection.y", "selection.rotation", "selection.scale"] {
            XCTAssertTrue(app.textFields[id].exists)
            XCTAssertTrue(element("selection.bar").frame.contains(app.textFields[id].frame), "\(id) remains inside its boxed object bar")
        }
    }
    private func assertFraming(scaleToolActive: Bool = false) {
        let model = element("canvas.selection.bounds"), free = element("canvas.free.bounds")
        XCTAssertTrue(model.waitForExistence(timeout: 10))
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            free.exists && free.frame.height > 0 && model.frame.height / free.frame.height >= 0.25
                && model.frame.height / free.frame.height <= 0.60
                && free.frame.insetBy(dx: -1, dy: -1).contains(model.frame)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 10), .completed,
                       "20 mm cube fills 25–60% of the free canvas: \(model.frame) in \(free.frame)")
        // Owner, 10 Nov 2026: a selected object carries no resize or rotate
        // button; the toolbar's Scale and Rotate tools and the object bar do that.
        if scaleToolActive {
            XCTAssertTrue(element("canvas.knob.resize").exists, "The Scale tool keeps its resize handle")
            XCTAssertFalse(element("canvas.knob.rotate").exists)
        } else {
            for id in ["canvas.knob.resize", "canvas.knob.rotate"] {
                XCTAssertFalse(element(id).exists, "\(id) is not drawn on a selected object")
            }
        }
    }
    private func assertBoundsRestored(_ expected: CGRect) {
        let model = element("canvas.selection.bounds")
        XCTAssertTrue(model.waitForExistence(timeout: 10))
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let actual = model.frame
            return abs(actual.minX - expected.minX) <= 2 && abs(actual.minY - expected.minY) <= 2
                && abs(actual.width - expected.width) <= 2 && abs(actual.height - expected.height) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 10), .completed,
                       "Prepare restores its model bounds: \(model.frame), expected \(expected)")
    }
    private func compare(suffix: String, large: Bool, checkLongVectors: Bool = false) throws {
        let sidebar = app.scrollViews["sidebar"]
        if app.buttons["sidebar.toggle"].value as? String == "Hidden" {
            app.buttons["sidebar.toggle"].tap()
        }
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10), "Largest text opens the project inspector before scrolling")
        let preset = app.inspectorButton("profiles.process.open")
        for _ in 0..<6 where !preset.isHittable { sidebar.swipeUp() }
        XCTAssertTrue(preset.isHittable)
        let projectPreset = try XCTUnwrap(preset.value as? String)
        preset.tap()
        try chooseMenu(prefix: "profiles.process.", exact: "preset.compare.process")
        let left = element("preset.compare.left"), right = element("preset.compare.right")
        capture("phase2-compare-open-" + suffix)
        XCTAssertTrue(left.waitForExistence(timeout: 10))
        let originalLeft = try XCTUnwrap(left.value as? String)
        right.tap()
        let preferred = checkLongVectors
            ? (originalLeft.localizedCaseInsensitiveContains("0.16mm High Quality") ? "0.20mm Standard" : "0.16mm High Quality")
            : nil
        try chooseMenu(prefix: "preset.compare.right.choice.", excludingLabel: originalLeft, labelContains: preferred)
        wait("exists == true", element(large ? "preset.compare.count" : "preset.compare.heading"), timeout: 30)
        XCTAssertFalse(element("preset.compare.failure").exists)
        let rightValue = try XCTUnwrap(right.value as? String)
        XCTAssertNotEqual(originalLeft, rightValue)
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'preset.compare.row.'"))
        XCTAssertGreaterThan(rows.count, 0)
        let row = rows.firstMatch
        XCTAssertGreaterThan(row.frame.width, 200, "Comparison values use the sheet width")
        XCTAssertGreaterThanOrEqual(row.frame.minX, element("preset.compare.results").frame.minX)
        XCTAssertLessThanOrEqual(row.frame.maxX, element("preset.compare.results").frame.maxX)
        let rowID = row.identifier
        let before = try XCTUnwrap(row.value as? String)
        XCTAssertTrue(before.hasPrefix("Preset A "))
        XCTAssertTrue(before.contains(", Preset B "))
        for item in [left, right, element("preset.compare.swap"), element("preset.compare.close"), row] {
            XCTAssertTrue(app.frame.insetBy(dx: -1, dy: -1).contains(item.frame), "\(item.identifier) stays on screen")
            XCTAssertGreaterThan(item.frame.height, 0)
        }
        if large {
            XCTAssertGreaterThanOrEqual(right.frame.minY, left.frame.maxY, "Large selectors stack")
            let heading = element("preset.compare.right.heading"), swap = element("preset.compare.swap")
            XCTAssertTrue(heading.exists)
            XCTAssertLessThan(heading.frame.maxX, swap.frame.minX)
            XCTAssertLessThan(abs(heading.frame.midY - swap.frame.midY), 2, "Swap sits beside the Preset B label")
            XCTAssertLessThanOrEqual(swap.frame.maxY, right.frame.minY, "Swap is outside the preset menu's touch area")
            XCTAssertFalse(element("preset.compare.heading").exists, "Stacked values need no redundant column heading")
        }
        else { XCTAssertLessThan(left.frame.maxX, right.frame.minX, "Regular selectors sit side by side") }
        capture("phase2-compare-" + suffix)
        element("preset.compare.swap").tap()
        waitValue(rightValue, left)
        XCTAssertEqual(right.value as? String, originalLeft)
        let parts = before.components(separatedBy: ", Preset B ")
        XCTAssertEqual(parts.count, 2)
        let expected = "Preset A " + parts[1] + ", Preset B " + String(parts[0].dropFirst("Preset A ".count))
        waitValue(expected, element(rowID), timeout: 30)
        capture("phase2-compare-swapped-" + suffix)
        if large {
            let results = element("preset.compare.results")
            let firstY = element(rowID).frame.minY
            results.swipeUp()
            XCTAssertTrue(!element(rowID).isHittable || element(rowID).frame.minY < firstY, "Large comparison results scroll")
            XCTAssertTrue(left.isHittable && right.isHittable, "Selectors remain available while results scroll")
            capture("phase2-compare-scrolled-largest")
        }
        if checkLongVectors {
            let results = element("preset.compare.results")
            let vector = element("preset.compare.row.outer_wall_speed")
            let heading = element("preset.compare.heading")
            for _ in 0..<20 {
                if vector.exists && results.frame.contains(vector.frame) && vector.frame.minY >= heading.frame.maxY { break }
                if vector.exists && vector.frame.minY < heading.frame.maxY { results.swipeDown() }
                else { results.swipeUp() }
            }
            capture("phase2-compare-outer-wall-long-values-" + suffix)
            XCTAssertTrue(vector.exists, "The actual H2C presets differ in outer wall speed")
            XCTAssertTrue(results.frame.contains(vector.frame), "The entire long-value row is visible for column review")
            XCTAssertGreaterThanOrEqual(vector.frame.minY, heading.frame.maxY, "The pinned heading does not cover the values")
            let value = try XCTUnwrap(vector.value as? String)
            let sides = value.components(separatedBy: ", Preset B ")
            XCTAssertEqual(sides.count, 2)
            let separators = sides.map { side in
                max(side.components(separatedBy: " / ").count - 1, side.components(separatedBy: ",").count - 1)
            }
            XCTAssertGreaterThanOrEqual(separators.max() ?? 0, 3, "At least one real H2C value contains four or more entries: \(value)")
        }
        element("preset.compare.close").tap()
        wait("exists == false", left)
        XCTAssertEqual(preset.value as? String, projectPreset, "Comparing and swapping never applies a project preset")
    }

    /// Resolve native menu rows inside their real clipping wrapper. Offscreen
    /// cached rows are scrolled into view before tapping their stable identifier.
    private func chooseMenu(prefix: String, exact: String? = nil, excludingLabel: String? = nil, labelContains: String? = nil) throws {
        for _ in 0..<12 {
            let root = try app.snapshot()
            var menus: [(CGRect, [XCUIElementSnapshot])] = []
            func visit(_ node: XCUIElementSnapshot, wrappers: [CGRect]) {
                let ancestors = node.elementType == .other && !node.frame.isEmpty ? wrappers + [node.frame] : wrappers
                if node.elementType == .collectionView {
                    var buttons: [XCUIElementSnapshot] = []
                    func collect(_ child: XCUIElementSnapshot) {
                        guard child.elementType != .collectionView else { return }
                        if child.elementType == .button { buttons.append(child) }
                        child.children.forEach(collect)
                    }
                    node.children.forEach(collect)
                    if buttons.contains(where: { $0.identifier.hasPrefix(prefix) || $0.identifier == exact }),
                       let clip = ancestors.reversed().first(where: {
                           abs($0.minX - node.frame.minX) < 2 && abs($0.minY - node.frame.minY) < 2
                               && abs($0.width - node.frame.width) < 2 && $0.height > 20
                       }) {
                        menus.append((clip.intersection(root.frame.insetBy(dx: 4, dy: 28)), buttons))
                    }
                }
                node.children.forEach { visit($0, wrappers: ancestors) }
            }
            visit(root, wrappers: [])
            let menu = try XCTUnwrap(menus.last, "No native menu for \(prefix)")
            let candidates = menu.1.filter { item in
                item.isEnabled && (exact == nil || item.identifier == exact)
                    && (exact != nil || (item.identifier.hasPrefix(prefix) && item.label != excludingLabel))
                    && (labelContains.map { item.label.localizedCaseInsensitiveContains($0) } ?? true)
            }
            if let visible = candidates.first(where: { menu.0.insetBy(dx: -1, dy: -1).contains($0.frame) }) {
                let choice = app.buttons[visible.identifier]
                XCTAssertTrue(choice.isHittable); choice.tap(); return
            }
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: menu.0.midX, dy: menu.0.minY + menu.0.height * 0.78))
            let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: menu.0.midX, dy: menu.0.minY + menu.0.height * 0.25))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTFail("No reachable menu choice: \(exact ?? prefix)")
    }
}

// Overnight layout and input verification, isolated simulator fixtures only.
@MainActor final class StudioRotationInputDiagnosticUITests: XCTestCase {
    private let deletes = String(repeating: XCUIKeyboardKey.delete.rawValue, count: 24)
    private var deadline = TimeInterval.zero
    private var records: [[String: Any]] = []

    private struct Outcome {
        let submittedValue: String
        let reachedTwenty: Bool
        let undoWasAvailable: Bool
        let undoRestoredZero: Bool
    }

    func testRotationOriginalBatchThenBeforeReturnCheckpoints() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator diagnostic only.")
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1",
                          "Use the isolated root-controlled diagnostic runner.")
        continueAfterFailure = true
        deadline = ProcessInfo.processInfo.systemUptime + 240

        // Run the original sequence first. No diagnostic checkpoint is inserted
        // between tap and its single delete + digits + Return typeText call.
        let original = try launchRotationFixture()
        let originalField = original.textFields["mode.rotate.x"]
        originalField.tap()
        originalField.typeText(deletes + "20\n")
        checkpoint("01-original-batch-returned", original)
        let batch = finishAndUndo(original, prefix: "02-original")
        original.terminate()

        // A distinct session prevents the first attempt's document, selection,
        // pending action or Undo stack from carrying into this comparison.
        let split = try launchRotationFixture()
        let splitField = split.textFields["mode.rotate.x"]
        splitField.tap()
        checkpoint("03-split-focused-before-input", split)
        splitField.typeText(deletes + "20")
        checkpoint("04-split-text-before-return", split)
        let beforeReturn = text(of: splitField)
        splitField.typeText("\n")
        checkpoint("05-split-returned", split)
        let separated = finishAndUndo(split, prefix: "06-split")
        split.terminate()

        attachJSON("rotation-input-diagnostic-timeline", ["checkpoints": records])
        // Outcome assertions happen only after both attempts and Undo evidence
        // are retained. A lost digit remains a failure, never a tolerated pass.
        XCTAssertTrue(batch.reachedTwenty,
                      "Original batched input ended at '\(batch.submittedValue)', expected 20. See checkpoints 01/02.")
        XCTAssertTrue(batch.undoWasAvailable, "Original attempt produced no enabled Undo action.")
        XCTAssertTrue(batch.undoRestoredZero, "Original attempt's Undo did not restore X to 0.")
        XCTAssertEqual(beforeReturn, "20", "Trailing digit was already missing before Return. See checkpoint 04.")
        XCTAssertTrue(separated.reachedTwenty,
                      "Separate Return ended at '\(separated.submittedValue)', expected 20. See checkpoints 04/05/06.")
        XCTAssertTrue(separated.undoWasAvailable, "Separate-Return attempt produced no enabled Undo action.")
        XCTAssertTrue(separated.undoRestoredZero, "Separate-Return attempt's Undo did not restore X to 0.")
        #endif
    }

    private func launchRotationFixture() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment = [
            "STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected",
            "STUDIO_UI_TEST_APPEARANCE": "Light",
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube",
            "STUDIO_UI_TEST_CUBE_SIZE": "20"
        ]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        try require(wait("value BEGINSWITH 'UI test cube'", app.buttons["document.actions"], seconds: 90),
                    "Local cube document did not load", app)
        try require(wait("exists == true", app.buttons["selection.more"], seconds: 30),
                    "Local cube selection did not load", app)
        try require(wait("exists == true AND enabled == true", app.buttons["slice.plate"], seconds: 30),
                    "Fixture did not become ready", app)
        app.buttons["tool.rotate"].tap()
        // Match the original test's three visible-ring checks before typing.
        for axis in ["x", "y", "z"] {
            let knob = app.descendants(matching: .any)["canvas.knob.rotate." + axis].firstMatch
            try require(wait("exists == true", knob, seconds: 10), "Missing rotation ring " + axis, app)
            let free = app.descendants(matching: .any)["canvas.free.bounds"].firstMatch
            try require(knob.frame.width >= 44 && knob.frame.height >= 44 && free.frame.contains(knob.frame),
                        "Rotation ring is outside the canvas: " + axis, app)
        }
        try require(wait("exists == true AND enabled == true AND hittable == true",
                         app.textFields["mode.rotate.x"], seconds: 10), "X field is not editable", app)
        return app
    }

    private func finishAndUndo(_ app: XCUIApplication, prefix: String) -> Outcome {
        let field = app.textFields["mode.rotate.x"]
        let reachedTwenty = wait("value == '20'", field, seconds: 20)
        let submitted = text(of: field)
        checkpoint(prefix + "-settled-after-return", app, details: ["reachedTwenty": reachedTwenty])
        let undo = app.buttons["document.undo"]
        let undoAvailable = wait("exists == true AND enabled == true", undo, seconds: 10)
        var restoredZero = false
        if undoAvailable {
            undo.tap()
            restoredZero = wait("value == '0'", field, seconds: 10)
        }
        checkpoint(prefix + "-after-undo", app,
                   details: ["undoInvoked": undoAvailable, "restoredZero": restoredZero])
        return Outcome(submittedValue: submitted, reachedTwenty: reachedTwenty,
                       undoWasAvailable: undoAvailable, undoRestoredZero: restoredZero)
    }

    private func wait(_ format: String, _ element: XCUIElement, seconds: TimeInterval) -> Bool {
        let remaining = min(seconds, deadline - ProcessInfo.processInfo.systemUptime)
        guard remaining > 0 else { return false }
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: remaining) == .completed
    }

    private func require(_ condition: Bool, _ message: String, _ app: XCUIApplication) throws {
        guard condition else {
            checkpoint("fixture-unavailable", app, details: ["reason": message])
            throw NSError(domain: "StudioRotationInputDiagnostic", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func text(of element: XCUIElement) -> String {
        element.exists ? (element.value as? String ?? "<non-string>") : "<missing>"
    }

    private func checkpoint(_ name: String, _ app: XCUIApplication, details: [String: Any] = [:]) {
        var record: [String: Any] = ["checkpoint": name,
                                   "uptime": ProcessInfo.processInfo.systemUptime,
                                   "details": details]
        do {
            // One coherent AX snapshot records all fields and Undo together.
            let root = try app.snapshot()
            var all: [XCUIElementSnapshot] = []
            func collect(_ item: XCUIElementSnapshot) {
                all.append(item)
                for child in item.children { collect(child) }
            }
            collect(root)
            let ids = Set(["mode.rotate.x", "mode.rotate.y", "mode.rotate.z", "document.undo",
                           "document.actions", "mode.notice", "mode.panel", "numeric.keypad"])
            record["elements"] = all.filter { ids.contains($0.identifier) }.map { item in
                ["id": item.identifier, "label": item.label,
                 "value": item.value.map { String(describing: $0) } ?? "",
                 "enabled": item.isEnabled, "frame": String(describing: item.frame)] as [String: Any]
            }
            record["keyboardCount"] = all.filter { $0.elementType == .keyboard }.count
        } catch {
            record["snapshotError"] = String(describing: error)
        }
        records.append(record)
        attachJSON(name + "-state", record)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-tree"; tree.lifetime = .keepAlways; add(tree)
    }

    private func attachJSON(_ name: String, _ value: [String: Any]) {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? "Could not encode diagnostic state"
        let attachment = XCTAttachment(string: text)
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}

// DRAFT: append to Studio/UITests/StudioUIRefreshPhase2UITests.swift for access
// to its existing private isolated launch/wait/capture helpers. Keep the original
// testRotateShowsThreeDegreeFieldsAndAllNumericAxesUndo and rotateField unchanged.
import XCTest
import UIKit

@MainActor extension StudioUIRefreshPhase2UITests {
    func testNativeRotateFieldsRemainCompactWithSystemKeyboardAtNormalAndLargestText() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1",
                         "Use the isolated visual capture runner")
        executionTimeAllowance = 240
        for large in [false, true] {
            try launch(light: false, large: large)
            app.buttons["tool.rotate"].tap()
            let fields = ["x", "y", "z"].map { app.textFields["mode.rotate." + $0] }
            for (axis, field) in zip(["X", "Y", "Z"], fields) {
                wait("exists == true AND enabled == true AND hittable == true", field)
                XCTAssertEqual(field.label, axis + " in degrees")
                XCTAssertEqual(field.value as? String, "0")
                XCTAssertEqual(field.frame.height, 44, accuracy: 0.5)
                XCTAssertGreaterThanOrEqual(field.frame.width, 43.5)
                XCTAssertLessThanOrEqual(field.frame.width, 200,
                                        "Even if accessibility merges an axis/unit wrapper, the field stays compact")
            }
            let state = large ? "largest-dark" : "normal-dark"
            capture("native-rotate-geometry-" + state)
            fields[0].tap()
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
            XCTAssertFalse(element("numeric.keypad").exists, "Compact bars preserve the system keyboard")
            for field in fields {
                XCTAssertFalse(keyboard.frame.intersects(field.frame))
                XCTAssertTrue(field.isHittable, "The keyboard leaves each axis visible and tappable")
            }
            XCTAssertFalse(keyboard.frame.intersects(app.buttons["mode.done"].frame))
            XCTAssertTrue(app.buttons["mode.done"].isHittable, "The mode's Done stays clear of the keyboard")
            let geometry = fields.map { "\($0.identifier): \($0.frame), label=\($0.label), value=\($0.value ?? "nil")" }.joined(separator: "\n")
            let receipt = XCTAttachment(string: geometry + "\nkeyboard: \(keyboard.frame)")
            receipt.name = "native-rotate-measured-" + state; receipt.lifetime = .keepAlways; add(receipt)
            capture("native-rotate-keyboard-" + state)
            fields[0].typeText("\n")
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
            app.terminate()
        }
    }
}


// DRAFT ONLY: append to Studio/UITests/StudioUIRefreshPhase2UITests.swift after
// the E1 freeze. Reuses its private isolated launch/element/wait/waitValue helpers.
// Does not use capture(), whose tour marker has a sleep. These checkpoints have
// no sleep, Return, keyboard dismissal, or compensating value rewrite.
import XCTest
import UIKit

@MainActor extension StudioUIRefreshPhase2UITests {
    func testRotateDoneCommitsUnsubmittedXOnceAndUndoRestoresCube() throws {
        try inspectRotationExitCommit(exitButton: "mode.done", expectedNextField: nil, name: "done")
    }

    func testSwitchFromRotateToMoveCommitsUnsubmittedXOnceAndUndoRestoresCube() throws {
        // StudioBarField documents leaving a changed field as a commit, and
        // toggleCanvasMode(.move) replaces Rotate's controls directly.
        try inspectRotationExitCommit(exitButton: "tool.move", expectedNextField: "mode.move.x", name: "switch-to-move")
    }

    private func inspectRotationExitCommit(exitButton: String, expectedNextField: String?, name: String) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated cube simulator regression only")
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1",
                         "Use the isolated visual capture runner")
        executionTimeAllowance = 180
        try launch(light: false) // Fresh UUID, real local cube, controller0, system keyboard fixture.
        let undo = app.buttons["document.undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        XCTAssertFalse(undo.isEnabled, "A fresh cube starts with no undoable edit")
        let objects = app.buttons["inspector.tab.objects"]
        wait("exists == true AND enabled == true AND hittable == true", objects)
        objects.tap()
        wait("selected == true", objects)
        let originalObjectID = rotationExitCubeIdentity()

        app.buttons["tool.rotate"].tap()
        let x = app.textFields["mode.rotate.x"]
        wait("exists == true AND enabled == true AND hittable == true", x)
        waitValue("0", x)
        x.tap()
        let keyboard = app.keyboards.firstMatch
        let keyboardReady = keyboard.waitForExistence(timeout: 5)
        if !keyboardReady { rotationExitCheckpoint("rotate-exit-" + name + "-keyboard-not-ready") }
        XCTAssertTrue(keyboardReady, "Establish the real system keyboard before the no-Return input")
        // Exact input shape of the original regression, minus Return only.
        x.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 24) + "20")
        waitValue("20", x)
        // E3's actual tree shows X20 Keyboard Focused and Undo disabled even
        // when XCTest reports no software Keyboard. Observe the editor's focus,
        // not the optional keyboard surface, to prove this draft is unsubmitted.
        rotationExitCheckpoint("rotate-exit-" + name + "-focused-draft")
        XCTAssertTrue(x.debugDescription.contains("Keyboard Focused"),
                      "The native editor must retain focus before the exit action")
        XCTAssertFalse(undo.isEnabled, "Typing alone has not committed the draft")
        rotationExitCheckpoint("rotate-exit-" + name + "-before")

        let exit = app.buttons[exitButton]
        wait("exists == true AND enabled == true AND hittable == true", exit)
        exit.tap() // No Return, outside tap, or explicit endEditing before this action.
        let leftRotate = x.waitForNonExistence(timeout: 10)
        let enteredExpectedMode: Bool
        if let expectedNextField {
            enteredExpectedMode = app.textFields[expectedNextField].waitForExistence(timeout: 10)
        } else {
            enteredExpectedMode = app.buttons["mode.done"].waitForNonExistence(timeout: 10)
        }
        rotationExitCheckpoint("rotate-exit-" + name + "-after-exit")
        // Capture the actual exit state before an assertion could end this test.
        XCTAssertTrue(leftRotate, "The chosen action must remove Rotate's original editor")
        XCTAssertTrue(enteredExpectedMode)

        wait("exists == true AND enabled == true AND hittable == true", app.buttons["tool.rotate"])
        app.buttons["tool.rotate"].tap()
        XCTAssertTrue(x.waitForExistence(timeout: 10))
        let restoredEdit = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "20"), object: x)
        let committedTwenty = XCTWaiter.wait(for: [restoredEdit], timeout: 10) == .completed
        let rotationUndo = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND label BEGINSWITH 'Undo Rotate'"), object: undo)
        let hasRotationUndo = XCTWaiter.wait(for: [rotationUndo], timeout: 10) == .completed
        let reopenedY = app.textFields["mode.rotate.y"].value as? String
        let reopenedZ = app.textFields["mode.rotate.z"].value as? String
        let reopenedObjectID = rotationExitCubeIdentity()
        rotationExitCheckpoint("rotate-exit-" + name + "-reopened")

        var zeroAfterSingleUndo = false
        var undoEmptyAfterSingleUndo = false
        if hasRotationUndo {
            undo.tap() // Exactly one Undo; never loop until the display becomes favorable.
            let zero = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                ["x", "y", "z"].allSatisfy { self.app.textFields["mode.rotate." + $0].value as? String == "0" }
            }, object: nil)
            zeroAfterSingleUndo = XCTWaiter.wait(for: [zero], timeout: 10) == .completed
            let emptyUndo = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false"), object: undo)
            undoEmptyAfterSingleUndo = XCTWaiter.wait(for: [emptyUndo], timeout: 10) == .completed
        }
        let finalObjectID = rotationExitCubeIdentity()
        rotationExitCheckpoint("rotate-exit-" + name + "-after-one-undo")
        // Report functional acceptance only after all reachable evidence is kept.
        XCTAssertTrue(committedTwenty, "Leaving Rotate must retain X20 when the tool is reopened")
        XCTAssertTrue(hasRotationUndo, "The retained draft must be one real undoable rotation")
        XCTAssertEqual(reopenedY, "0"); XCTAssertEqual(reopenedZ, "0")
        XCTAssertTrue(zeroAfterSingleUndo, "One Undo restores all three original zero angles")
        XCTAssertTrue(undoEmptyAfterSingleUndo, "The edit must not create an additional Undo step")
        XCTAssertEqual(reopenedObjectID, originalObjectID)
        XCTAssertEqual(finalObjectID, originalObjectID)
        #endif
    }

    private func rotationExitCubeIdentity() -> String {
        // Objects scope is mounted before the input sequence and never toggled
        // during focus/exit, so inspecting it cannot itself end the active edit.
        let section = element("objects.section")
        XCTAssertTrue(section.waitForExistence(timeout: 10))
        let rows = section.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'"))
        let present = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in rows.count > 0 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [present], timeout: 10), .completed)
        XCTAssertEqual(rows.count, 1, "The original single-object scene remains intact")
        let row = rows.firstMatch
        XCTAssertTrue(row.label.contains("UI test cube"))
        XCTAssertEqual(section.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.volume.'")).count, 0,
                       "No extra part, modifier or negative volume was introduced")
        return row.identifier
    }

    private func rotationExitCheckpoint(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-tree"; tree.lifetime = .keepAlways; add(tree)
    }
}

// DRAFT ONLY. Add as a new file in Studio/UITests after the source freeze is lifted.
// Uses the existing isolated cube fixture and actual UI Add Cube; no new fixture.
// The paired hosted-engine tests prove all poses, rigid group geometry, and Undo count.
import XCTest
import UIKit

@MainActor final class StudioGroupRotationFieldBoundaryUITests: XCTestCase {
    private var app: XCUIApplication!

    func testGroupRotateDoneCommitsUnsubmittedX20ForBothObjectsAndOneUndoRestoresBoth() throws {
        try inspectBoundary(exit: "mode.done", expectedNextField: nil, name: "done")
    }

    func testGroupRotateToMoveCommitsUnsubmittedX20ForBothObjectsAndOneUndoRestoresBoth() throws {
        try inspectBoundary(exit: "tool.move", expectedNextField: "mode.move.x", name: "move")
    }

    private func wait(_ predicate: String, _ element: XCUIElement, timeout: TimeInterval = 15,
                      file: StaticString = #filePath, line: UInt = #line) {
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: timeout), .completed,
                       element.identifier + ": " + predicate, file: file, line: line)
    }

    private func waitValue(_ value: String, _ element: XCUIElement) {
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 15), .completed, element.identifier + " should show " + value)
    }

    private func tap(_ element: XCUIElement) {
        wait("exists == true AND enabled == true AND hittable == true", element)
        element.tap()
    }

    private func checkpoint(_ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name; image.lifetime = .keepAlways; add(image)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-tree"; tree.lifetime = .keepAlways; add(tree)
    }

    private var objectRows: XCUIElementQuery {
        app.descendants(matching: .any)["objects.section"].firstMatch.buttons
            .matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'"))
    }

    private func leaveTool() {
        let done = app.buttons["mode.done"]
        if done.exists {
            tap(done)
            XCTAssertTrue(done.waitForNonExistence(timeout: 15))
        }
    }

    private func assertObjectRotation(_ identifier: String, x: String, checkpointName: String) {
        leaveTool()
        // Sidebar rows call selectObject, so each read is an absolute single-object
        // rotation. Reading the group's relative zero fields would prove nothing.
        let row = objectRows.matching(identifier: identifier).firstMatch
        tap(row)
        wait("selected == true", row)
        tap(app.buttons["tool.rotate"])
        let fields = ["x", "y", "z"].map { app.textFields["mode.rotate." + $0] }
        for field in fields { wait("exists == true AND enabled == true AND hittable == true", field) }
        waitValue(x, fields[0]); waitValue("0", fields[1]); waitValue("0", fields[2])
        checkpoint(checkpointName)
        // Nothing is typed or focused during observation; closing is not a repair.
        leaveTool()
    }

    private func inspectBoundary(exit: String, expectedNextField: String?, name: String) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated cube simulator regression only")
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1",
                         "Use the authorized isolated visual capture runner")
        continueAfterFailure = false
        executionTimeAllowance = 240
        app = XCUIApplication()
        app.launchEnvironment = [
            "STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected",
            "STUDIO_UI_TEST_APPEARANCE": "Dark",
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube",
            "STUDIO_UI_TEST_CUBE_SIZE": "20"
        ]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let launched = app!; addTeardownBlock { @MainActor in launched.terminate() }
        wait("value BEGINSWITH 'UI test cube'", app.buttons["document.actions"], timeout: 120)
        wait("exists == true AND enabled == true", app.buttons["slice.plate"], timeout: 90)
        let undo = app.buttons["document.undo"]
        XCTAssertFalse(undo.isEnabled, "The fresh cube fixture has no edit history")
        tap(app.buttons["tool.add"])
        tap(app.buttons["Cube"])
        wait("exists == true AND enabled == true", undo)
        let originalUndoTitle = undo.label
        XCTAssertTrue(originalUndoTitle.hasPrefix("Undo Add"), originalUndoTitle)
        tap(app.buttons["inspector.tab.objects"])
        wait("selected == true", app.buttons["inspector.tab.objects"])
        let twoObjects = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.objectRows.count == 2 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [twoObjects], timeout: 15), .completed)
        let identities = objectRows.allElementsBoundByIndex.map(\.identifier)
        XCTAssertEqual(Set(identities).count, 2)
        for (index, identity) in identities.enumerated() {
            assertObjectRotation(identity, x: "0", checkpointName: "group-exit-" + name + "-original-\(index)")
        }
        XCTAssertEqual(undo.label, originalUndoTitle, "Inspecting untouched controls adds no edit")

        tap(app.buttons["tool.selectMultiple"])
        tap(app.buttons["multiselect.all"])
        wait("label == '2 selected'", app.staticTexts["multiselect.count"])
        wait("label == '2 objects'", app.staticTexts["group.title"])
        tap(app.buttons["tool.rotate"])
        let x = app.textFields["mode.rotate.x"]
        wait("exists == true AND enabled == true AND hittable == true", x)
        waitValue("0", x)
        x.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "Use the real system keyboard")
        x.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 24) + "20")
        waitValue("20", x)
        // E3 proves software keyboard absence does not imply lost native focus.
        XCTAssertTrue(x.debugDescription.contains("Keyboard Focused"),
                      "The exit action must encounter an active unsubmitted editor")
        XCTAssertEqual(undo.label, originalUndoTitle, "Typing alone must not commit")
        checkpoint("group-exit-" + name + "-pending20")

        tap(app.buttons[exit]) // No Return, outside tap, keyboard dismissal, or corrective rewrite.
        XCTAssertTrue(x.waitForNonExistence(timeout: 15), "The chosen action leaves Rotate")
        if let expectedNextField {
            wait("exists == true AND enabled == true", app.textFields[expectedNextField])
        } else {
            XCTAssertTrue(app.buttons["mode.done"].waitForNonExistence(timeout: 15))
        }
        wait("label == 'Undo Rotate 2 Objects' AND enabled == true", undo)
        checkpoint("group-exit-" + name + "-after-boundary")
        for (index, identity) in identities.enumerated() {
            assertObjectRotation(identity, x: "20", checkpointName: "group-exit-" + name + "-committed-\(index)")
        }
        XCTAssertEqual(Set(objectRows.allElementsBoundByIndex.map(\.identifier)), Set(identities))
        XCTAssertEqual(undo.label, "Undo Rotate 2 Objects", "Readback must not create another edit")

        tap(undo) // Exactly one Undo; the earlier Add Cube intentionally remains in history.
        let restoredHistory = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", originalUndoTitle), object: undo)
        XCTAssertEqual(XCTWaiter.wait(for: [restoredHistory], timeout: 15), .completed)
        for (index, identity) in identities.enumerated() {
            assertObjectRotation(identity, x: "0", checkpointName: "group-exit-" + name + "-one-undo-\(index)")
        }
        XCTAssertEqual(Set(objectRows.allElementsBoundByIndex.map(\.identifier)), Set(identities), "Both original objects survive one Undo")
        XCTAssertEqual(undo.label, originalUndoTitle)
        #endif
    }
}
