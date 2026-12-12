import XCTest
import UIKit

/// Owner's iPad, 2026-10-21: at a large text size the sidebar's right-hand
/// controls ran past its edge under the canvas. At XL, XXL and XXXL every
/// control at the end of a sidebar row stays inside the sidebar.
@MainActor final class StudioLargeTextSidebarUITests: XCTestCase {
    func testRowEndsStayInsideTheSidebarAtLargeText() throws {
        continueAfterFailure = true
        for size in ["UICTContentSizeCategoryXL", "UICTContentSizeCategoryXXL", "UICTContentSizeCategoryXXXL"] {
            let app = XCUIApplication()
            app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
            app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
            app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", size]
            XCUIDevice.shared.orientation = .landscapeLeft
            app.launch()
            let sidebar = app.descendants(matching: .any)["sidebar"]
            XCTAssertTrue(sidebar.waitForExistence(timeout: 120), size)
            XCTAssertTrue(app.buttons["process.options"].waitForExistence(timeout: 60), size)
            let area = sidebar.frame
            func inside(_ id: String) {
                let control = app.descendants(matching: .any)[id].firstMatch
                guard control.exists else { XCTFail("\(id) is shown at \(size)"); return }
                XCTAssertLessThanOrEqual(control.frame.maxX, area.maxX + 0.5, "\(id) stays inside the sidebar at \(size): \(control.frame) in \(area)")
                XCTAssertGreaterThanOrEqual(control.frame.minX, area.minX - 0.5, "\(id) at \(size)")
            }
            // The three inspector tabs share the sidebar's width at every text size.
            for tab in ["printer", "process", "objects"] { inside("inspector.tab." + tab) }
            // AMS sync and Filament settings… moved into the ⋯ and row menus (calm filament rows).
            // Advanced and Search all settings… moved into the Process options menu (inspector tabs).
            let ends: [(StudioInspectorTestTab, [String])] = [
                (.process, ["process.search.toggle", "process.options"]),
                (.printer, ["settings.printer.open", "profiles.printer.sync"]),
                (.filaments, ["profiles.filament.add.open", "profiles.filament.remove", "profiles.filament.manage"])]
            for (tab, ids) in ends {
                XCTAssertTrue(app.showInspector(tab), "\(tab.rawValue) tab opens at \(size)")
                for id in ids { inside(id) }
            }
            // The object bar keeps clear of the camera controls and on the canvas.
            let bar = app.descendants(matching: .any)["selection.bar"]
            let view = app.descendants(matching: .any)["camera.menu"].firstMatch
            let canvas = app.descendants(matching: .any)["canvas"].firstMatch
            XCTAssertTrue(bar.exists && view.exists && canvas.exists, "The cube fixture shows its object bar and the camera controls at \(size)")
            if bar.exists && view.exists && canvas.exists {
                XCTAssertFalse(bar.frame.intersects(view.frame), "The object bar clears the camera controls at \(size): \(bar.frame), \(view.frame)")
                XCTAssertGreaterThanOrEqual(bar.frame.minX, canvas.frame.minX - 0.5, "The object bar stays on the canvas at \(size)")
                XCTAssertLessThanOrEqual(bar.frame.maxX, canvas.frame.maxX + 0.5, "The object bar stays on the canvas at \(size)")
            }
            // On narrow canvases only the editable values scroll. A swipe
            // must reach both ends without moving the object menu or the camera.
            let more = app.buttons["selection.more"]
            XCTAssertTrue(more.isHittable)
            XCTAssertTrue(app.windows.firstMatch.frame.contains(more.frame))
            let values = bar.scrollViews.firstMatch
            if values.exists {
                let menuFrame = more.frame
                let cameraFrame = view.frame
                let x = app.textFields["selection.x"]
                let scale = app.textFields["selection.scale"]
                XCTAssertTrue(x.isHittable)
                values.swipeLeft()
                XCTAssertTrue(scale.isHittable, "Scale must be reachable after swiping the values")
                XCTAssertEqual(more.frame, menuFrame)
                XCTAssertEqual(view.frame, cameraFrame)
                values.swipeRight()
                XCTAssertTrue(x.isHittable, "Return to the first field")
                XCTAssertEqual(more.frame, menuFrame)
            } else {
                XCTAssertTrue(app.textFields["selection.x"].isHittable)
                XCTAssertTrue(app.textFields["selection.scale"].isHittable)
            }
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "sidebar-" + size; shot.lifetime = .keepAlways; add(shot)
            app.terminate()
        }
    }


    func testNormalSidebarSettingsShareTrailingEdgeAndStayInline() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline settings geometry qualification only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Light"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 120))
        let quality = app.buttons["settings.page.process.quality"]
        let deadline = ProcessInfo.processInfo.systemUptime + 240
        func viewport() -> CGRect {
            let bounds = sidebar.frame.intersection(app.frame)
            let top = max(bounds.minY, quality.exists ? quality.frame.maxY : bounds.minY) + 3
            return CGRect(x: bounds.minX + 1, y: top, width: bounds.width - 2, height: max(0, bounds.maxY - top - 3))
        }
        func reveal(_ elements: [XCUIElement], hitTargets: [XCUIElement]) throws {
            for _ in 0..<40 {
                XCTAssertLessThan(ProcessInfo.processInfo.systemUptime, deadline, "Inspection remains bounded")
                let visible = viewport()
                let present = elements.allSatisfy(\.exists)
                let target = present ? elements.reduce(CGRect.null) { $0.union($1.frame) } : CGRect.null
                // The numeric wrapper is a passive accessibility container.
                // Keep its whole frame visible, and hit-test its actual controls.
                if present && visible.contains(target) && hitTargets.allSatisfy(\.isHittable) { return }
                let delta = target.isNull ? visible.height : target.midY - visible.midY
                let distance = min(visible.height * 0.6, max(55, abs(delta)))
                let startY = visible.midY + (delta < 0 ? -distance / 2 : distance / 2)
                let endY = startY + (delta < 0 ? distance : -distance)
                let start = sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.985,
                    dy: (startY - sidebar.frame.minY) / sidebar.frame.height))
                let end = sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.985,
                    dy: (endY - sidebar.frame.minY) / sidebar.frame.height))
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            XCTFail("Complete row cannot be revealed below the pinned header: " + elements.map(\.identifier).joined(separator: ", "))
            throw NSError(domain: "StudioSettingsGeometry", code: 1)
        }
        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = name; shot.lifetime = .keepAlways; add(shot)
            if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
                try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                    atomically: true, encoding: .utf8)
                sleep(3)
            }
        }
        XCTAssertTrue(app.setAdvancedSettings(true), "Advanced settings is in the Process options menu")
        quality.tap()
        var edges: [CGFloat] = []
        var receipts: [[String: Any]] = []
        for (key, type) in [
            ("layer_height", "number"), ("seam_position", "enum"), ("seam_placement_away_from_overhangs", "bool"),
            ("scarf_angle_threshold", "number"), ("xy_hole_compensation", "number"), ("wall_sequence", "enum"),
            ("is_infill_first", "bool"), ("bridge_flow", "number"),
            // Bambu Studio's own rules hide a sub-setting until its parent is on:
            // "Avoid crossing wall" is switched on here to bring its distance row in.
            ("reduce_crossing_wall", "bool"), ("max_travel_detour_distance", "mode")
        ] {
            let label = app.buttons["settings.label." + key]
            let control = type == "bool" ? app.switches["settings." + key]
                : type == "enum" ? app.buttons["settings." + key]
                : app.otherElements["settings.value." + key]
            let field = app.textFields["settings." + key]
            let plus = app.buttons["settings." + key + ".increase"]
            let minus = app.buttons["settings." + key + ".decrease"]
            let mode = app.buttons["settings.mode." + key]
            let elements = [label, control] + (type == "number" || type == "mode" ? [field] : [])
                + (type == "mode" ? [mode] : [])
            let hitTargets = type == "number" || type == "mode"
                ? [label, field] + (type == "mode" ? [mode] : []) : [label, control]
            try reveal(elements, hitTargets: hitTargets)
            if key == "reduce_crossing_wall", control.value as? String == "0" {
                let knob = control.switches.firstMatch
                (knob.exists ? knob : control).coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)).tap()
                let on = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: control)
                XCTAssertEqual(XCTWaiter.wait(for: [on], timeout: 15), .completed, "Avoid crossing wall turns on")
            }
            let original = (type == "number" || type == "mode" ? field : control).value as? String
            let edge = control.frame.maxX
            edges.append(edge - sidebar.frame.minX)
            print("SETTINGS-ROW \(key) label=\(label.frame) control=\(control.frame) edge=\(edge)")
            if key == "seam_placement_away_from_overhangs" { capture("settings-right-aligned-seam-labels") }
            if key == "seam_slope_start_height" { capture("settings-right-aligned-first-unit") }
            if key == "wall_sequence" { capture("settings-right-aligned-wall-order") }
            XCTAssertEqual(edge, sidebar.frame.maxX - 20, accuracy: 1, key + " shares the trailing control edge")
            XCTAssertLessThanOrEqual(label.frame.maxX + 2, control.frame.minX, key + " keeps label and input separate")
            XCTAssertGreaterThanOrEqual(control.frame.midY, label.frame.minY, key + " stays beside its label")
            XCTAssertLessThanOrEqual(control.frame.midY, label.frame.maxY, key + " avoids needless stacking")
            if key == "wall_sequence" {
                XCTAssertLessThanOrEqual(label.frame.union(control.frame).height, 52, "Order of walls stays one compact row")
            }
            if type == "number" || type == "mode" {
                // The number's lane is as wide as its card's numbers need (owner, 11 Nov 2026:
                // − and + sat too far from the number), and never narrower than a touch target.
                XCTAssertGreaterThanOrEqual(field.frame.width, 44, "The number is a full touch target wide")
                XCTAssertLessThanOrEqual(field.frame.minX - minus.frame.maxX, 4, "− sits right beside the number's lane")
                XCTAssertGreaterThanOrEqual(field.frame.height, 33, "A compact row is 34 pt")
                // The inspector's rows carry light − and + signs (owner, 10 Nov 2026).
                XCTAssertTrue(plus.exists && minus.exists, key + " has its − and + signs")
                XCTAssertLessThan(minus.frame.midX, field.frame.midX, "− sits before the number")
                XCTAssertGreaterThan(plus.frame.midX, field.frame.midX, "+ sits after the number")
                XCTAssertEqual(plus.frame.maxX, edge, accuracy: 1, "+ ends on the shared trailing edge")
                XCTAssertTrue(control.frame.insetBy(dx: -1, dy: -1).contains(field.frame))
            }
            if type == "number" || type == "mode" || type == "enum" {
                XCTAssertLessThanOrEqual(control.frame.width, type == "enum" ? 220 : 280, "Shared fields remain compact: \(control.frame)")
            }
            if type == "mode" {
                XCTAssertGreaterThanOrEqual(mode.frame.width, 44)
                XCTAssertGreaterThanOrEqual(mode.frame.height, 33)
                XCTAssertLessThanOrEqual(field.frame.maxX, mode.frame.minX + 0.5)
                XCTAssertTrue(control.frame.insetBy(dx: -1, dy: -1).contains(mode.frame),
                              "The complete unit menu target stays in the compact box")
            }
            receipts.append(["key": key, "label": String(describing: label.frame),
                "control": String(describing: control.frame), "edge": edge, "value": original ?? ""])
            if key == "seam_placement_away_from_overhangs" {
                XCTAssertLessThanOrEqual(label.frame.height, 52, "Long switch labels can use the space before the switch")
            }
            if key == "seam_slope_gap" { capture("settings-right-aligned-seam") }
            if key == "max_travel_detour_distance" { capture("settings-right-aligned-advanced") }
            XCTAssertEqual((type == "number" || type == "mode" ? field : control).value as? String, original)
            if key == "bridge_flow", let original {
                let changed = String(try XCTUnwrap(Double(original)) + 0.05)
                try enterSidebarValue(changed, field: field, app: app)
                XCTAssertNotEqual(field.value as? String, original)
                XCTAssertTrue(app.buttons["settings.presetReset." + key].waitForExistence(timeout: 15),
                              "Ending numeric entry commits the changed value")
                XCTAssertEqual(control.frame.maxX, edge, accuracy: 1, "Edited/reset state never shifts the right edge")
                try enterSidebarValue(original, field: field, app: app)
                XCTAssertEqual(field.value as? String, original, "Typed round trip preserves the original value")
                XCTAssertTrue(app.buttons["settings.presetReset." + key].waitForNonExistence(timeout: 15))
                XCTAssertEqual(control.frame.maxX, edge, accuracy: 1)
            }
        }
        XCTAssertLessThanOrEqual((edges.max() ?? 0) - (edges.min() ?? 0), 1, "All four input kinds share one right edge")
        let receipt = XCTAttachment(data: try JSONSerialization.data(withJSONObject: receipts, options: [.prettyPrinted, .sortedKeys]),
            uniformTypeIdentifier: "public.json")
        receipt.name = "settings-right-aligned-geometry"; receipt.lifetime = .keepAlways; add(receipt)
        // Tap at the unit menu's trailing edge: opening it must not change the number.
        let key = "max_travel_detour_distance"
        let mode = app.buttons["settings.mode." + key]
        let field = app.textFields["settings." + key]
        let original = field.value as? String
        let originalMode = mode.value as? String
        mode.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        let percent = app.buttons["%"]
        XCTAssertTrue(percent.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, original, "Opening unit menu never steps the number")
        percent.tap()
        XCTAssertEqual(mode.value as? String, "%")
        XCTAssertEqual(field.value as? String, original, "Unit change preserves the number")
        if originalMode != "%" {
            field.tap()
            mode.tap()
            let absolute = app.buttons[originalMode ?? "mm"]
            XCTAssertTrue(absolute.waitForExistence(timeout: 5))
            absolute.tap()
        }
        XCTAssertEqual(mode.value as? String, originalMode)
        XCTAssertEqual(field.value as? String, original)
        // Longer passive units and a five-digit value keep enough room too.
        app.buttons["settings.page.process.speed"].tap()
        for base in ["initial_layer_speed", "default_acceleration"] {
            let value = app.textFields.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings." + base)).firstMatch
            if base == "initial_layer_speed" {
                // A new category starts with its context and first row visible;
                // no corrective swipe is allowed to conceal a retained offset.
                XCTAssertTrue(value.waitForExistence(timeout: 10))
                XCTAssertTrue(value.isHittable)
                // The cube fixture intentionally uses the single-nozzle X1C.
                XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@",
                    "settings.process-extruder.")).firstMatch.exists)
                XCTAssertTrue(viewport().contains(value.frame))
                capture("settings-speed-category-start")
            } else {
                // Later lazy rows are materialized by normal user scrolling.
                try reveal([value], hitTargets: [value])
            }
            let key = String(value.identifier.dropFirst("settings.".count))
            let label = app.buttons["settings.label." + key]
            let box = app.otherElements["settings.value." + key]
            let plus = app.buttons["settings." + key + ".increase"]
            let minus = app.buttons["settings." + key + ".decrease"]
            try reveal([label, box, value], hitTargets: [label, value])
            XCTAssertFalse(app.switches["settings.automatic." + key].exists, "Nullable values use the number field")
            capture("settings-compact-" + base)
            XCTAssertEqual(box.frame.maxX, sidebar.frame.maxX - 20, accuracy: 1)
            XCTAssertLessThanOrEqual(label.frame.maxX + 2, box.frame.minX)
            XCTAssertGreaterThanOrEqual(box.frame.midY, label.frame.minY)
            XCTAssertLessThanOrEqual(box.frame.midY, label.frame.maxY)
            // As above: the lane fits the card's numbers and stays a full touch target wide.
            XCTAssertGreaterThanOrEqual(value.frame.width, 44)
            XCTAssertGreaterThanOrEqual(value.frame.height, 33)
            XCTAssertTrue(plus.exists && minus.exists, key + " has its − and + signs")
            XCTAssertTrue(box.frame.insetBy(dx: -1, dy: -1).contains(value.frame))
            XCTAssertTrue(viewport().contains(box.frame), "Complete long-unit control stays on screen")
        }
        #endif
    }

    func testCategoryNavigationKeepsDualNozzleContextAndFirstRowVisible() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator category navigation qualification only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Light"
        // The isolated default project is H2C. The cube fixture would replace
        // it with a single-nozzle X1C and could not qualify the nozzle context.
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 120))
        let quality = app.buttons["settings.page.process.quality"]
        for _ in 0..<8 where !quality.exists || !quality.isHittable { sidebar.swipeUp(velocity: .slow) }
        XCTAssertTrue(quality.exists && quality.isHittable)
        quality.tap()
        let firstQuality = app.textFields["settings.layer_height"]
        XCTAssertTrue(firstQuality.waitForExistence(timeout: 10))
        XCTAssertTrue(firstQuality.isHittable)
        // Leave the start of Quality through ordinary scrolling; a new page
        // must not inherit this offset. The trailing inset has no controls.
        for _ in 0..<6 {
            let start = sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: 0.85))
            let end = sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: 0.35))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTAssertFalse(firstQuality.exists && firstQuality.isHittable && sidebar.frame.contains(firstQuality.frame),
                       "The test must actually leave the first Quality row before changing category")
        let speed = app.buttons["settings.page.process.speed"]
        XCTAssertTrue(speed.exists && speed.isHittable)
        speed.tap()
        let firstSpeed = app.textFields.matching(NSPredicate(format: "identifier BEGINSWITH %@",
            "settings.initial_layer_speed.")).firstMatch
        XCTAssertTrue(firstSpeed.waitForExistence(timeout: 10))
        XCTAssertTrue(firstSpeed.isHittable, "No corrective swipe is permitted after changing category")
        let left = app.buttons["settings.process-extruder.0"]
        let right = app.buttons["settings.process-extruder.1"]
        for nozzle in [left, right] {
            XCTAssertTrue(nozzle.exists && nozzle.isHittable)
            // The nozzle switch belongs to the fixed Process header: it stays
            // in view above the rows however far they are scrolled.
            XCTAssertGreaterThanOrEqual(nozzle.frame.minX, sidebar.frame.minX - 1, "\(nozzle.frame) in \(sidebar.frame)")
            XCTAssertLessThanOrEqual(nozzle.frame.maxX, sidebar.frame.maxX + 1, "\(nozzle.frame) in \(sidebar.frame)")
            XCTAssertLessThanOrEqual(nozzle.frame.maxY, sidebar.frame.minY + 1, "The nozzle switch sits above the scrolling rows")
            XCTAssertGreaterThanOrEqual(firstSpeed.frame.minY, nozzle.frame.maxY)
        }
        let caption = app.staticTexts["settings.process-extruder.caption"]
        XCTAssertEqual(caption.label, "Show values for")
        XCTAssertGreaterThanOrEqual(caption.frame.minX, sidebar.frame.minX - 1)
        XCTAssertLessThanOrEqual(caption.frame.maxX, sidebar.frame.maxX + 1)
        XCTAssertTrue(sidebar.frame.intersection(app.frame).contains(firstSpeed.frame))
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "settings-dual-nozzle-category-start"; image.lifetime = .keepAlways; add(image)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? "settings-dual-nozzle-category-start\n".write(
                to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                atomically: true, encoding: .utf8)
            sleep(3)
        }
        #endif
    }

    private func enterSidebarValue(_ value: String, field: XCUIElement, app: XCUIApplication) throws {
        field.tap()
        XCTAssertTrue(app.otherElements["numeric.keypad"].waitForExistence(timeout: 10))
        for character in value {
            let key = app.buttons["numeric.key." + (character == "." ? "decimal" : String(character))]
            XCTAssertTrue(key.exists && key.isHittable)
            key.tap()
        }
        XCTAssertEqual(field.value as? String, value)
        app.buttons["numeric.done"].tap()
        XCTAssertTrue(app.otherElements["numeric.keypad"].waitForNonExistence(timeout: 10))
    }

    func testLargestTextEmbeddedLabelsAndValueModeFitTheActualSidebar() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator sidebar geometry qualification only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Dark"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        let setup = app.buttons["sidebar.toggle"]
        XCTAssertTrue(setup.waitForExistence(timeout: 120))
        setup.tap()
        let navigation = app.navigationBars["Print setup"]
        XCTAssertTrue(navigation.waitForExistence(timeout: 10))
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        let deadline = ProcessInfo.processInfo.systemUptime + 210
        func viewport() -> CGRect {
            let bounds = sidebar.frame.intersection(app.frame)
            let top = max(bounds.minY, navigation.frame.maxY) + 2
            return CGRect(x: bounds.minX + 1, y: top, width: bounds.width - 2, height: bounds.maxY - top - 2)
        }
        func reveal(_ element: XCUIElement, companions: [XCUIElement] = [], hitTargets: [XCUIElement]? = nil) throws {
            var firstPresent: String?, lastPresent: String?
            func record(_ name: String, _ detail: String) {
                let evidence = XCTAttachment(string: detail)
                evidence.name = name; evidence.lifetime = .keepAlways; add(evidence)
            }
            for _ in 0..<36 {
                XCTAssertLessThan(ProcessInfo.processInfo.systemUptime, deadline, "Sidebar inspection remains bounded")
                let visible = viewport()
                let elements = [element] + companions
                let present = elements.allSatisfy(\.exists)
                let target = present ? elements.reduce(CGRect.null) { $0.union($1.frame) } : CGRect.null
                let interactive = hitTargets ?? elements
                if present {
                    let detail = "viewport=\(visible) union=\(target)\n" + elements.map {
                        "\($0.identifier) frame=\($0.frame) hittable=\($0.isHittable)"
                    }.joined(separator: "\n")
                    if firstPresent == nil { firstPresent = detail }
                    lastPresent = detail
                    if interactive.allSatisfy(\.isHittable) && visible.contains(target) {
                        record("sidebar-revealed-" + element.identifier, detail)
                        return
                    }
                }
                let delta = target.isNull ? visible.height : target.midY - visible.midY
                let distance = min(visible.height * 0.65, max(50, abs(delta)))
                let startY = visible.midY + (delta < 0 ? -distance / 2 : distance / 2)
                let endY = startY + (delta < 0 ? distance : -distance)
                // The trailing sidebar inset has no setting controls.
                let start = sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.985,
                    dy: (startY - sidebar.frame.minY) / sidebar.frame.height))
                let end = sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.985,
                    dy: (endY - sidebar.frame.minY) / sidebar.frame.height))
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            let failure = XCTAttachment(screenshot: app.screenshot())
            failure.name = "sidebar-largest-settings-unreachable"; failure.lifetime = .keepAlways; add(failure)
            record("sidebar-reveal-candidates", "first present:\n\(firstPresent ?? "none")\nlast present:\n\(lastPresent ?? "none")")
            let detail = element.exists ? element.identifier + " " + String(describing: element.frame) : "requested setting not present"
            XCTFail("Complete sidebar content is unreachable: " + detail)
            throw NSError(domain: "StudioLargestTextSidebar", code: 1)
        }
        // The tabs and the Process header are fixed above the scrolling rows.
        XCTAssertTrue(app.showInspector(.process))
        XCTAssertTrue(app.setAdvancedSettings(true), "Advanced settings is in the Process options menu")
        let pages = app.buttons["settings.pages.menu"]
        XCTAssertTrue(pages.waitForExistence(timeout: 10) && pages.isHittable, "The page menu stays in the fixed Process header")
        pages.tap()
        let identifiedQuality = app.buttons["settings.page.process.quality"]
        let quality = identifiedQuality.exists ? identifiedQuality : app.buttons["Quality"].firstMatch
        XCTAssertTrue(quality.waitForExistence(timeout: 5))
        quality.tap()

        // Bambu Studio's own rule hides the detour distance until "Avoid
        // crossing wall" is on.
        // At this text size the switch sits under its label: bring both fully
        // into view, then tap the switch's own knob.
        let parentLabel = app.buttons["settings.label.reduce_crossing_wall"]
        try reveal(parentLabel)
        let parent = app.switches["settings.reduce_crossing_wall"]
        XCTAssertTrue(parent.waitForExistence(timeout: 10))
        if parent.value as? String == "0" {
            let knob = parent.switches.firstMatch
            if knob.exists { try reveal(parentLabel, companions: [knob], hitTargets: [parentLabel, knob]) }
            (knob.exists ? knob : parent).coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)).tap()
            let on = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: parent)
            XCTAssertEqual(XCTWaiter.wait(for: [on], timeout: 15), .completed, "Avoid crossing wall turns on")
        }
        let key = "max_travel_detour_distance"
        // E2 exposes these actual controls for this profile, but does not
        // expose the embedded desktop-row wrapper as an Other element.
        let label = app.buttons["settings.label." + key]
        let control = app.otherElements["settings.value." + key]
        let field = app.textFields["settings." + key]
        let mode = app.buttons["settings.mode." + key]
        try reveal(control, companions: [label, field, mode], hitTargets: [label, field, mode])
        XCTAssertTrue(label.exists && control.exists && field.exists && mode.exists)
        let initial = try XCTUnwrap(field.value as? String)
        let initialMode = try XCTUnwrap(mode.value as? String)
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        // desktopLabel uses @ScaledMetric followed by Font.system. scaledFont
        // rounds this size to44pt; the actual scaled metric is43.5pt. H's
        // screenshot and font receipt confirm the two complete rendered lines.
        let labelFont = UIFont.systemFont(ofSize: UIFontMetrics(forTextStyle: .subheadline)
            .scaledValue(for: 15, compatibleWith: traits), weight: .regular)
        let captionFont = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 12), compatibleWith: traits)
        let shownLabel = try XCTUnwrap(label.value as? String)
        let measuredLabel = (shownLabel as NSString).boundingRect(with: CGSize(width: label.frame.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: labelFont], context: nil)
        // Save the actual rendered state before any geometry assertion can stop
        // this test. Font comparisons are diagnostics only; the oracle below
        // deliberately remains unchanged until these pixels can be reviewed.
        let screenshot = app.screenshot()
        let shot = XCTAttachment(screenshot: screenshot)
        shot.name = "sidebar-largest-settings-wrap-and-mode"; shot.lifetime = .keepAlways; add(shot)
        let scaledPointSize = UIFontMetrics(forTextStyle: .subheadline)
            .scaledValue(for: 15, compatibleWith: traits)
        let scaledValueFont = UIFont.systemFont(ofSize: scaledPointSize, weight: .regular)
        let spokenModifiedSuffix = ", changed from preset"
        let hasSpokenModifiedSuffix = shownLabel.hasSuffix(spokenModifiedSuffix)
        // desktopLabel appends this suffix to accessibilityValue only, not Text.
        let visibleText = hasSpokenModifiedSuffix
            ? String(shownLabel.dropLast(spokenModifiedSuffix.count)) : shownLabel
        func frameReceipt(_ frame: CGRect) -> [String: Double] {
            ["x": Double(frame.minX), "y": Double(frame.minY),
             "width": Double(frame.width), "height": Double(frame.height)]
        }
        func fontReceipt(_ font: UIFont) -> [String: Any] {
            ["font_name": font.fontName, "family_name": font.familyName,
             "point_size": Double(font.pointSize), "line_height": Double(font.lineHeight),
             "ascender": Double(font.ascender), "descender": Double(font.descender),
             "leading": Double(font.leading), "cap_height": Double(font.capHeight),
             "x_height": Double(font.xHeight),
             "descriptor": String(describing: font.fontDescriptor),
             "descriptor_traits": String(describing: font.fontDescriptor.fontAttributes[.traits])]
        }
        func textMeasurements(_ text: String, font: UIFont) -> [String: Any] {
            let size = CGSize(width: label.frame.width, height: .greatestFiniteMagnitude)
            let withLeading = (text as NSString).boundingRect(with: size,
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil)
            let withoutLeading = (text as NSString).boundingRect(with: size,
                options: [.usesLineFragmentOrigin], attributes: [.font: font], context: nil)
            return ["with_font_leading": frameReceipt(withLeading),
                    "without_font_leading": frameReceipt(withoutLeading),
                    "ceil_height_with_font_leading": Double(ceil(withLeading.height)),
                    "ceil_height_without_font_leading": Double(ceil(withoutLeading.height))]
        }
        let image = screenshot.image
        let pixelWidth = image.cgImage?.width ?? Int(image.size.width * image.scale)
        let pixelHeight = image.cgImage?.height ?? Int(image.size.height * image.scale)
        let receipt: [String: Any] = [
            // Keep the original receipt keys available to existing inspection tools.
            "sidebar": String(describing: sidebar.frame),
            "label_control_union": String(describing: label.frame.union(control.frame)),
            "label": String(describing: label.frame), "control": String(describing: control.frame),
            "mode": String(describing: mode.frame), "value": initial, "value_mode": initialMode,
            "requested_content_size_category": traits.preferredContentSizeCategory.rawValue,
            "runner_bold_text_enabled": UIAccessibility.isBoldTextEnabled,
            "runner_bold_text_scope": "UI test runner reading the system accessibility preference",
            "screenshot_pixel_width": pixelWidth, "screenshot_pixel_height": pixelHeight,
            "screenshot_image_scale": Double(image.scale),
            "pixels_per_app_point_x": Double(pixelWidth) / Double(max(app.frame.width, 1)),
            "label_accessibility_label": label.label, "label_accessibility_value": shownLabel,
            "has_spoken_modified_suffix": hasSpokenModifiedSuffix,
            "visible_text_for_diagnostics": visibleText,
            "visible_text_basis": "desktopLabel Text without its spoken-only modified suffix",
            "frames": ["app": frameReceipt(app.frame), "viewport": frameReceipt(viewport()),
                       "navigation": frameReceipt(navigation.frame), "sidebar": frameReceipt(sidebar.frame),
                       "label": frameReceipt(label.frame), "control": frameReceipt(control.frame),
                       "field": frameReceipt(field.frame), "mode": frameReceipt(mode.frame)],
            "fonts": ["scaled_font": fontReceipt(labelFont), "scaled_value_system_font": fontReceipt(scaledValueFont),
                      "caption_scaled_font": fontReceipt(captionFont)],
            "measurements": [
                "accessibility_value_scaled_font": textMeasurements(shownLabel, font: labelFont),
                "visible_text_scaled_font": textMeasurements(visibleText, font: labelFont),
                "visible_text_scaled_value_system_font": textMeasurements(visibleText, font: scaledValueFont)],
            "current_assertion_unrounded_height": Double(measuredLabel.height),
            "current_assertion_ceil_height": Double(ceil(measuredLabel.height)),
            "current_assertion_actual_height_plus_one": Double(label.frame.height + 1)
        ]
        let geometry = XCTAttachment(data: try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]),
                                     uniformTypeIdentifier: "public.json")
        geometry.name = "sidebar-largest-settings-geometry"; geometry.lifetime = .keepAlways; add(geometry)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? "sidebar-largest-settings-wrap-and-mode\n".write(
                to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                atomically: true, encoding: .utf8)
            sleep(3)
        }
        XCTAssertGreaterThan(label.frame.height, ceil(labelFont.lineHeight), "The long label wraps into readable full lines")
        XCTAssertGreaterThanOrEqual(label.frame.height + 1, ceil(measuredLabel.height), "The complete long label is visible")
        XCTAssertLessThanOrEqual(label.frame.maxY, control.frame.minY + 1, "Largest text stacks the complete label above its value")
        for element in [label, control, field, mode] {
            XCTAssertTrue(viewport().insetBy(dx: -1, dy: -1).contains(element.frame),
                          "The actual sidebar contains " + element.identifier + " " + String(describing: element.frame))
        }
        for element in [field, mode] {
            XCTAssertTrue(control.frame.insetBy(dx: -1, dy: -1).contains(element.frame),
                          "The complete numeric input and mode stay in their actual value control")
        }
        XCTAssertGreaterThanOrEqual(mode.frame.width, ceil((initialMode as NSString).size(withAttributes: [.font: captionFont]).width)
            + ceil(UIFontMetrics(forTextStyle: .caption1).scaledValue(for: 11, compatibleWith: traits)) + 4,
                                   "The mode label and chevron fit on one line")
        XCTAssertGreaterThanOrEqual(mode.frame.height, max(44, ceil(captionFont.lineHeight)))
        XCTAssertEqual(field.value as? String, initial, "Layout inspection must not alter the value")
        XCTAssertEqual(mode.value as? String, initialMode)
        #endif
    }

}
