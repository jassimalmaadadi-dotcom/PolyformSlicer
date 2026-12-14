import XCTest
import UIKit

/// A visual tour for hands-on review, run only with TEST_RUNNER_STUDIO_QA_TOUR=1.
/// At each stop it writes the stop's name to `qa-marker.txt` in its temporary
/// folder and waits, so a script outside the simulator can take a full-screen
/// `simctl io screenshot` (XCTest's own screenshots come out rotated and cropped).
@MainActor final class StudioQATourUITests: XCTestCase {
    func testRemoteReadinessAndTextSheet() throws {
        try remoteReadinessAndTextSheet(large: ProcessInfo.processInfo.environment["STUDIO_QA_TOUR_TEXT"])
    }

    func testRemoteReadinessAndTextSheetAtLargestText() throws {
        try remoteReadinessAndTextSheet(large: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    func testObjectMenuAndTextSheetAtLargestText() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Run the visual capture harness")
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        try inspectObjectMenuAndTextSheet(app)
    }

    private func remoteReadinessAndTextSheet(large: String?) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Run the visual capture harness")
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "filament"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        if let large, !large.isEmpty {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", large]
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        // Importing the real-core cube finishes by selecting Prepare. Wait
        // for that selection before navigating away from the launch screen.
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        app.buttons["workspace.device"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["controls.card"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["device.report.age"].exists)
        stop("remote-ready-device-status")
        app.buttons["device.details.open"].tap()
        XCTAssertTrue(app.buttons["device.details.close"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["device.details.connection"].exists)
        stop("remote-ready-printer-details")
        app.buttons["device.details.close"].tap()
        app.buttons["app.settings.open"].tap()
        app.buttons["app.settings.connection"].tap()
        XCTAssertTrue(app.navigationBars["Connection"].waitForExistence(timeout: 10))
        let away = app.buttons["setup.way.homeAndAway"]
        XCTAssertTrue(away.waitForExistence(timeout: 10))
        stop("remote-ready-settings-top")
        XCTAssertFalse(app.descendants(matching: .any)["connection.headline"].exists, "First setup asks how Studio is used, not a status for a pairing that does not exist")
        let home = app.buttons["setup.way.home"]
        XCTAssertTrue(home.isHittable && away.isHittable, "Both boxes fit the sheet without scrolling")
        stop("remote-ready-settings-bottom")
        // Relaunch keeps this review in the isolated fixture and closes the sheet.
        app.terminate(); app.launch()
        try inspectObjectMenuAndTextSheet(app)
    }

    private func inspectObjectMenuAndTextSheet(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        // The real-core fixture restores asynchronously. Capture the settled
        // selection before opening its menu, rather than tapping mid-restore.
        stop("text-sheet-before-menu")
        XCTAssertTrue(app.buttons["selection.more"].isEnabled)
        XCTAssertTrue(app.buttons["selection.more"].isHittable)
        app.buttons["selection.more"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        stop("text-sheet-open-menu")
        tapScrollableObjectMenuItem("Add to object", in: app)
        tapScrollableObjectMenuItem("Text…", in: app)
        let field = app.textFields["text.value"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["text.add"].isEnabled)
        stop("text-sheet-disabled-button")
        field.tap(); field.typeText("Studio")
        XCTAssertTrue(app.buttons["text.add"].isEnabled)
        stop("text-sheet-enabled-button")
    }

    private func tapScrollableObjectMenuItem(_ title: String, in app: XCUIApplication) {
        let item = app.buttons[title]
        let menu = app.collectionViews.firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        for _ in 0..<10 where !item.isHittable {
            // UIKit exposes the menu's full content height, including below
            // its clipped window. Keep gestures above the menu's anchor.
            let frame = menu.frame
            let bottom = min(frame.maxY, app.buttons["selection.more"].frame.maxY)
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: frame.midX, dy: bottom - 60))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(
                    CGVector(dx: frame.midX, dy: max(frame.minY + 60, bottom - 320))),
                    withVelocity: .slow, thenHoldForDuration: 0)
        }
        XCTAssertTrue(item.isHittable, "The menu must scroll to \(title)")
        item.tap()
    }

    func testPreparePrimeTowerFromRealCore() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Run the visual capture harness")
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_PRIME_TOWER"] = "1"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["tool.add"].waitForExistence(timeout: 120))
        app.buttons["camera.menu"].tap()
        app.buttons["Isometric"].tap()
        // The canvas exposes one element, not its projected annotation labels.
        // Review the captured pixels alongside the core/geometry unit checks.
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch.exists)
        stop("prime-tower-prepare")
        // This location is the visible tower in the deterministic isometric
        // two-colour cube fixture (verified in the retained full-screen tour).
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        let towerPoint = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.64, dy: 0.55))
        towerPoint.tap()
        stop("prime-tower-tapped")
        let x = app.textFields["tower.x"], y = app.textFields["tower.y"]
        XCTAssertTrue(x.waitForExistence(timeout: 5), "Tapping the visible tower selects its own controls")
        let initialX = try XCTUnwrap(x.value as? String), initialY = try XCTUnwrap(y.value as? String)
        towerPoint.press(forDuration: 0.05, thenDragTo: towerPoint.withOffset(CGVector(dx: -24, dy: -18)),
                         withVelocity: .slow, thenHoldForDuration: 0.1)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            x.value as? String != initialX || y.value as? String != initialY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 10), .completed)
        stop("prime-tower-moved")
        app.buttons["document.undo"].tap()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            x.value as? String == initialX && y.value as? String == initialY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 10), .completed)
        let rotation = app.textFields["tower.rotation"]
        rotation.tap(); rotation.typeText("30\n")
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '30'"), object: rotation)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 10), .completed)
        app.buttons["tower.done"].tap()
        stop("prime-tower-rotated")
        app.buttons["workspace.preview"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D toolpath preview")).firstMatch.waitForExistence(timeout: 10))
        stop("prime-tower-preview-without-estimate")
    }

    func testBooleanDifferenceKeepsPreservationChoiceVisible() throws {
        try inspectBooleanPreservation(category: .large, appearance: "Light", sourceCount: 2)
    }

    func testBooleanDifferenceKeepsPreservationChoiceVisibleAtLargestText() throws {
        try inspectBooleanPreservation(category: .accessibilityExtraExtraExtraLarge, appearance: "Dark", sourceCount: 2)
    }

    func testBooleanPreservationStaysPinnedForLongSelectionAtLargestText() throws {
        try inspectBooleanPreservation(category: .accessibilityExtraExtraExtraLarge, appearance: "Dark", sourceCount: 8)
    }

    private func inspectBooleanPreservation(category: UIContentSizeCategory, appearance: String, sourceCount: Int) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Offline visual capture only")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = appearance
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", category.rawValue]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120))
        for _ in 1..<sourceCount {
            let add = app.buttons["tool.add"]
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: add)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
            add.tap()
            XCTAssertTrue(app.buttons["Cube"].waitForExistence(timeout: 5)); app.buttons["Cube"].tap()
            XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 15))
        }
        XCTAssertTrue(app.buttons["tool.selectMultiple"].waitForExistence(timeout: 15))
        app.buttons["tool.selectMultiple"].tap()
        XCTAssertTrue(app.buttons["multiselect.all"].waitForExistence(timeout: 5)); app.buttons["multiselect.all"].tap()
        let sources = app.staticTexts["group.title"]
        XCTAssertTrue(sources.waitForExistence(timeout: 10))
        XCTAssertEqual(sources.label, "\(sourceCount) objects")
        XCTAssertTrue(app.buttons["group.more"].waitForExistence(timeout: 10)); app.buttons["group.more"].tap()
        XCTAssertTrue(app.buttons["group.boolean"].waitForExistence(timeout: 5)); app.buttons["group.boolean"].tap()
        let sheet = app.descendants(matching: .any)["boolean.sheet"].firstMatch
        let review = app.descendants(matching: .any)["boolean.review"].firstMatch
        let keep = app.switches["boolean.keep"]
        let keepRow = app.descendants(matching: .any)["boolean.keep.row"].firstMatch
        let labelQuery = keepRow.children(matching: .staticText).matching(NSPredicate(format: "label == %@", "Keep original models"))
        let keepLabel = labelQuery.element(boundBy: 0)
        let nativeQuery = keep.children(matching: .switch)
        let nativeSwitch = nativeQuery.element(boundBy: 0)
        let cancel = app.buttons["boolean.cancel"]
        let operations = [("union", "Union"), ("intersection", "Intersection"), ("difference", "Difference")]
        let font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: .systemFont(ofSize: 13, weight: .semibold),
            compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
        let suffix = "\(category.rawValue)-\(appearance.lowercased())-\(sourceCount)"
        var bounds: [String] = []
        var lastTree = ""
        addTeardownBlock { @MainActor in
            let evidence = XCTAttachment(string: bounds.joined(separator: "\n") + "\n\n" + lastTree)
            evidence.name = "boolean-full-AX-bounds-" + suffix; evidence.lifetime = .keepAlways; self.add(evidence)
            if let run = self.testRun, run.failureCount > 0 {
                let failure = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                failure.name = "boolean-failure-" + suffix; failure.lifetime = .keepAlways; self.add(failure)
            }
        }

        struct BooleanSample {
            let root: XCUIElementSnapshot
            let sheet: XCUIElementSnapshot
            let review: XCUIElementSnapshot
            let row: XCUIElementSnapshot
            let host: XCUIElementSnapshot
            let label: XCUIElementSnapshot
            let native: XCUIElementSnapshot
        }
        func matching(_ root: XCUIElementSnapshot, id: String, type: XCUIElement.ElementType) -> [XCUIElementSnapshot] {
            var found: [XCUIElementSnapshot] = []
            func walk(_ node: XCUIElementSnapshot) {
                if node.identifier == id && node.elementType == type { found.append(node) }
                node.children.forEach(walk)
            }
            walk(root)
            return found
        }
        func one(_ root: XCUIElementSnapshot, id: String, type: XCUIElement.ElementType) throws -> XCUIElementSnapshot {
            let found = matching(root, id: id, type: type)
            XCTAssertEqual(found.count, 1, "One current AX owner: " + id)
            return try XCTUnwrap(found.first, id)
        }
        func describe(_ node: XCUIElementSnapshot, depth: Int = 0) -> String {
            let line = String(repeating: "  ", count: depth) + "\(node.elementType) id=\(node.identifier) label=\(node.label) frame=\(node.frame) value=\(String(describing: node.value))"
            return ([line] + node.children.map { describe($0, depth: depth + 1) }).joined(separator: "\n")
        }
        func sample() throws -> BooleanSample {
            let root = try app.snapshot()
            let row = try one(root, id: "boolean.keep.row", type: .other)
            let host = try one(root, id: "boolean.keep", type: .switch)
            let ownedHosts = row.children.filter { $0.elementType == .switch && $0.identifier == "boolean.keep" }
            XCTAssertEqual(ownedHosts.count, 1, "The preservation row directly owns its identified Switch host")
            let labels = row.children.filter { $0.elementType == .staticText && $0.label == "Keep original models" }
            XCTAssertEqual(labels.count, 1, "One actual label-side AX target belongs directly to the row")
            let natives = host.children.filter { $0.elementType == .switch }
            XCTAssertEqual(natives.count, 1, "One actual native Switch belongs directly to the semantic Switch host")
            return BooleanSample(root: root,
                sheet: try one(root, id: "boolean.sheet", type: .other),
                review: try one(root, id: "boolean.review", type: .collectionView),
                row: row, host: host,
                label: try XCTUnwrap(labels.first), native: try XCTUnwrap(natives.first))
        }
        @discardableResult
        func visibleBounds(_ node: XCUIElementSnapshot, in sample: BooleanSample, name: String,
                           label: String? = nil) -> CGRect {
            let rect = node.frame
            bounds.append("\(name): id=\(node.identifier); label=\(node.label); frame=\(rect); value=\(String(describing: node.value))")
            if let label { XCTAssertEqual(node.label, label) }
            XCTAssertTrue([rect.minX, rect.minY, rect.width, rect.height].allSatisfy { $0.isFinite })
            XCTAssertGreaterThan(rect.width, 0, name + " has a real frame")
            XCTAssertGreaterThan(rect.height, 0, name + " has a real frame")
            XCTAssertTrue(sample.root.frame.insetBy(dx: -1, dy: -1).contains(rect), name + " fits fully on screen: \(rect)")
            XCTAssertTrue(sample.sheet.frame.insetBy(dx: -1, dy: -1).contains(rect), name + " fits fully in the sheet: \(rect)")
            return rect
        }
        @discardableResult
        func visibleTarget(_ id: String, label: String, in sample: BooleanSample) throws -> XCUIElementSnapshot {
            let node = try one(sample.root, id: id, type: .button)
            let rect = visibleBounds(node, in: sample, name: id, label: label)
            XCTAssertTrue(app.buttons[id].isHittable, "Visible target: " + label)
            XCTAssertGreaterThanOrEqual(rect.width, 44, label + " target width")
            XCTAssertGreaterThanOrEqual(rect.height, 44, label + " target height")
            return node
        }
        func preservationTargets(in sample: BooleanSample) throws {
            let row = visibleBounds(sample.row, in: sample, name: "Preservation row")
            let host = visibleBounds(sample.host, in: sample, name: "Semantic Switch host", label: "Keep original models")
            let label = visibleBounds(sample.label, in: sample, name: "Actual label-side target", label: "Keep original models")
            let native = visibleBounds(sample.native, in: sample, name: "Actual native Switch")
            XCTAssertGreaterThanOrEqual(row.width, 44, "Preservation row target width")
            XCTAssertGreaterThanOrEqual(row.height, 44, "Preservation row target height")
            XCTAssertGreaterThanOrEqual(host.width, 44, "The semantic Switch retains its full host width")
            XCTAssertTrue(row.insetBy(dx: -1, dy: -1).contains(host), "The identified Switch host stays inside its actual row")
            XCTAssertGreaterThanOrEqual(label.width, 44, "The actual label-side target is at least 44 points wide")
            XCTAssertGreaterThanOrEqual(label.height, 44, "The actual label-side target is at least 44 points high")
            XCTAssertTrue(row.insetBy(dx: -1, dy: -1).contains(label), "The complete actual label target stays inside the row")
            XCTAssertGreaterThanOrEqual(native.width, 44, "The actual native Switch retains its full intrinsic width")
            XCTAssertTrue(row.contains(CGPoint(x: native.midX, y: native.midY)), "The native control's actual center is inside the row")
            XCTAssertFalse(label.intersects(native), "The actual label and native Switch have separate bounds")
            XCTAssertGreaterThanOrEqual(native.minX, label.maxX, "The actual native Switch follows the complete label-side target")
            // Q38 records a real 2-point native AX outset at the right. Its complete
            // frame must fit screen/sheet; do not invent a larger parent AX frame.
            bounds.append("Native right outset beyond host: \(max(0, native.maxX - host.maxX)); label/native gap: \(native.minX - label.maxX)")
            let hostValue = try XCTUnwrap(sample.host.value as? String)
            let nativeValue = try XCTUnwrap(sample.native.value as? String)
            XCTAssertTrue(["0", "1"].contains(hostValue), "The identified Switch exposes its actual value")
            XCTAssertEqual(nativeValue, hostValue, "The actual native Switch and its semantic host agree")
            XCTAssertTrue(keep.isHittable, "The semantic Switch host is hittable")
            XCTAssertEqual(labelQuery.count, 1, "One live actual label-side target")
            XCTAssertEqual(nativeQuery.count, 1, "One live actual native Switch")
            XCTAssertTrue(keepLabel.isHittable && nativeSwitch.isHittable, "Both distinct actual targets are hittable")
        }
        @discardableResult
        func fixedTargets(includeOperations: Bool) throws -> BooleanSample {
            let current = try sample()
            lastTree = describe(current.root)
            bounds.append("Coherent sample: sheet=\(current.sheet.frame); review=\(current.review.frame)")
            try preservationTargets(in: current)
            var targets: [(id: String, frame: CGRect)] = [("boolean.keep.row", current.row.frame)]
            for (id, label) in [("boolean.cancel", "Cancel"), ("boolean.execute", "Combine")] {
                targets.append((id, try visibleTarget(id, label: label, in: current).frame))
            }
            if includeOperations {
                for (id, label) in operations {
                    let node = try visibleTarget("boolean.operation." + id, label: label, in: current)
                    let title = (label as NSString).size(withAttributes: [.font: font])
                    XCTAssertGreaterThanOrEqual(node.frame.width + 1, ceil(title.width) + 16,
                                                label + " fits at the requested font size without a broken word")
                    XCTAssertGreaterThanOrEqual(node.frame.height + 1, ceil(font.lineHeight) + 16,
                                                label + " fits at full text height")
                    targets.append((node.identifier, node.frame))
                }
            }
            for i in targets.indices {
                for j in targets.indices where j > i {
                    XCTAssertFalse(targets[i].frame.insetBy(dx: 1, dy: 1).intersects(targets[j].frame.insetBy(dx: 1, dy: 1)),
                                   targets[i].id + " must not overlap " + targets[j].id)
                }
            }
            return current
        }
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(review.exists)
        stop("whole-app-boolean-initial-" + suffix)
        let initial = try fixedTargets(includeOperations: true)
        let original = try XCTUnwrap(initial.host.value as? String)
        let changed = original == "0" ? "1" : "0"
        func waitForPreservation(_ value: String, _ message: String) throws {
            let toggled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: keep)
            XCTAssertEqual(XCTWaiter.wait(for: [toggled], timeout: 5), .completed, message)
            let current = try fixedTargets(includeOperations: true)
            XCTAssertEqual(current.host.value as? String, value)
            XCTAssertEqual(current.native.value as? String, value)
        }
        // The identified Switch is a semantic row-sized host, not the thumb.
        keep.tap()
        try waitForPreservation(changed, "The semantic preservation Switch accepts touch")
        keepLabel.tap()
        try waitForPreservation(original, "The actual 44-point label-side target toggles the preservation choice")
        nativeSwitch.tap()
        try waitForPreservation(changed, "The distinct actual native Switch toggles the same preservation binding")
        let difference = app.buttons["boolean.operation.difference"]
        difference.tap()
        XCTAssertTrue(difference.isSelected)
        try fixedTargets(includeOperations: true)
        XCTAssertEqual(keep.value as? String, changed, "Changing operations retains the user's preservation draft")
        stop("whole-app-boolean-difference-" + suffix)

        if sourceCount > 2 {
            let firstA = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
                                                         "boolean.group.", ".A")).firstMatch
            let firstB = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
                                                         "boolean.group.", ".B")).firstMatch
            let entry = try fixedTargets(includeOperations: false)
            let footer = entry.row.frame, native = entry.native.frame
            var revealedSample: BooleanSample?
            for _ in 0..<18 {
                let current = try fixedTargets(includeOperations: false)
                XCTAssertEqual(current.row.frame, footer, "Preservation row stays fixed while revealing source controls")
                XCTAssertEqual(current.native.frame, native, "Actual native Switch stays fixed while revealing source controls")
                XCTAssertEqual(current.host.value as? String, changed)
                let viewport = current.review.frame.intersection(current.root.frame).insetBy(dx: 2, dy: 2)
                XCTAssertGreaterThan(viewport.height, 60, "The object review has a usable scroll viewport")
                let a = firstA.exists ? matching(current.root, id: firstA.identifier, type: .button) : []
                let b = firstB.exists ? matching(current.root, id: firstB.identifier, type: .button) : []
                XCTAssertLessThanOrEqual(a.count, 1, "The first A control has one AX owner")
                XCTAssertLessThanOrEqual(b.count, 1, "The first B control has one AX owner")
                let pair = a.count == 1 && b.count == 1 ? a[0].frame.union(b[0].frame) : CGRect.null
                if !pair.isNull && firstA.isHittable && firstB.isHittable && viewport.contains(pair) {
                    revealedSample = current
                    break
                }
                if !pair.isNull && pair.height > viewport.height {
                    XCTFail("The complete A/B controls cannot fit inside the review viewport")
                    break
                }
                let delta = pair.isNull ? viewport.height : pair.midY - viewport.midY
                let distance = min(viewport.height * 0.6, max(44, abs(delta)))
                let startY = viewport.midY + (delta < 0 ? -distance / 2 : distance / 2)
                let endY = startY + (delta < 0 ? distance : -distance)
                let origin = app.coordinate(withNormalizedOffset: .zero)
                // Scroll the review's empty leading inset, away from active A/B controls.
                origin.withOffset(CGVector(dx: viewport.minX + 8, dy: startY))
                    .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: viewport.minX + 8, dy: endY)),
                           withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            XCTAssertNotNil(revealedSample, "Complete A/B targets are reachable by bounded review scrolling")
            let revealed = try XCTUnwrap(revealedSample)
            let firstAID = firstA.identifier, firstBID = firstB.identifier
            let a = try visibleTarget(firstAID, label: "A", in: revealed)
            let b = try visibleTarget(firstBID, label: "B", in: revealed)
            XCTAssertFalse(a.frame.intersects(b.frame), "A and B retain separate touch targets")
            let initialRow = a.frame
            var latest = revealed
            for _ in 0..<6 {
                review.swipeUp()
                latest = try fixedTargets(includeOperations: false)
                XCTAssertEqual(latest.row.frame, footer, "Only the selected-object review scrolls")
                XCTAssertEqual(latest.native.frame, native, "Actual native Switch stays fixed as the selected list scrolls")
                XCTAssertEqual(latest.host.value as? String, changed)
            }
            let finalA = matching(latest.root, id: firstAID, type: .button)
            XCTAssertTrue(!app.buttons[firstAID].isHittable || (finalA.count == 1 && finalA[0].frame != initialRow),
                          "The long object list actually scrolled")
            stop("whole-app-boolean-long-selection-" + suffix)
            for _ in 0..<6 { review.swipeDown() }
        }
        for (id, _) in operations where id != "difference" {
            let button = app.buttons["boolean.operation." + id]
            XCTAssertTrue(button.isHittable); button.tap()
            XCTAssertTrue(button.isSelected)
            try fixedTargets(includeOperations: true)
            XCTAssertEqual(keep.value as? String, changed)
        }
        // Review only. Never tap Combine in these layout and draft checks.
        cancel.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["group.more"].waitForExistence(timeout: 10), "Cancel retains the original selection")
        XCTAssertEqual(sources.label, "\(sourceCount) objects", "Cancel retains every source object; no Boolean was committed")
    }

    func testTourOfTheNewTools() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Run with TEST_RUNNER_STUDIO_QA_TOUR=1")
        let large = ProcessInfo.processInfo.environment["STUDIO_QA_TOUR_TEXT"] ?? ""
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        if !large.isEmpty { app.launchArguments += ["-UIPreferredContentSizeCategoryName", large] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["tool.add"].waitForExistence(timeout: 120))
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        let bar = app.descendants(matching: .any)["selection.bar"]
        if !bar.exists {
            let fit = app.buttons["camera.fit"]
            if fit.waitForExistence(timeout: 5) && fit.isHittable { fit.tap() }
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        stop("01-selected")

        app.buttons["selection.more"].tap()
        stop("02-object-menu")
        let addTo = app.buttons["Add to object"]
        if addTo.waitForExistence(timeout: 5) { addTo.tap(); stop("03-add-to-object") }
        dismissMenus(app)

        // Painting: supports, then colour with Fill, then the ⋯ menu.
        let paint = app.buttons["tool.paint"]
        if paint.waitForExistence(timeout: 5) {
            paint.tap()
            _ = app.descendants(matching: .any)["paint.bar"].waitForExistence(timeout: 10)
            stop("04-paint-supports")
            // Section view: the slider row above the bar, the cube cut half way.
            app.buttons["paint.more"].tap()
            let section = app.buttons["Section view"].firstMatch
            if section.waitForExistence(timeout: 3) {
                section.tap()
                let slider = app.sliders["paint.section"]
                if slider.waitForExistence(timeout: 3) { slider.adjust(toNormalizedSliderPosition: 0.5); sleep(1); stop("04b-paint-section") }
                if app.buttons["paint.section.close"].exists { app.buttons["paint.section.close"].tap() }
            } else { dismissMenus(app) }
            // The wireframe over the painted object.
            app.buttons["paint.more"].tap()
            let wireframe = app.buttons["Show wireframe"].firstMatch
            if wireframe.waitForExistence(timeout: 3) {
                wireframe.tap(); sleep(1); stop("04c-paint-wireframe")
                app.buttons["paint.more"].tap()
                if wireframe.waitForExistence(timeout: 3) { wireframe.tap() } else { dismissMenus(app) }
            } else { dismissMenus(app) }
            app.buttons["paint.tab.colour"].tap()
            app.buttons["paint.tool.fill"].tap()
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            stop("05-paint-colour-fill")
            app.buttons["paint.more"].tap()
            stop("06-paint-more")
            dismissMenus(app)
            app.buttons["paint.tab.fuzzy"].tap()
            stop("07-paint-fuzzy")
            app.buttons["paint.done"].tap()
            _ = bar.waitForExistence(timeout: 10)
            stop("08-after-paint")
        }

        // Cut: connectors (a plug at the centre, a snap), then Dovetail.
        let cut = app.buttons["tool.cut"]
        if cut.waitForExistence(timeout: 5), cut.isEnabled {
            cut.tap()
            stop("09a-cut")
            let edit = app.buttons["cut.connectors.edit"]
            if edit.waitForExistence(timeout: 10) {
                edit.tap()
                let kinds = app.descendants(matching: .any)["cut.connector.type"]
                if kinds.waitForExistence(timeout: 5) {
                    kinds.buttons["Plug"].tap()
                    app.buttons["cut.connector.addCentre"].tap()
                    stop("09b-cut-plug")
                    kinds.buttons["Snap"].tap()
                    stop("09c-cut-snap")
                    // Scroll the Cut card (a swipe on the canvas would turn the view).
                    let card = app.descendants(matching: .any)["cut.card"].firstMatch
                    (card.exists ? card : app).swipeUp(); sleep(1)
                    stop("09d-cut-editor-lower")
                    app.buttons["cut.connector.cancel"].firstMatch.tap()
                }
                let byLine = app.buttons["cut.byLine"]
                if byLine.waitForExistence(timeout: 3) { byLine.tap(); stop("09e-cut-by-line"); byLine.tap() }
                let face = app.buttons["cut.pickFace"]
                if face.waitForExistence(timeout: 3) { face.tap(); stop("09e2-cut-face"); face.tap() }
                let pieces = app.buttons["cut.pieces.find"]
                if pieces.waitForExistence(timeout: 3) { pieces.tap(); sleep(3); stop("09f-cut-pieces") }
                app.descendants(matching: .any)["cut.mode"].buttons["Dovetail"].tap()
                stop("10-cut-dovetail")
            }
            app.buttons["mode.done"].firstMatch.tap()
        }

        // Height range and its settings.
        app.buttons["selection.more"].tap()
        if addTo.waitForExistence(timeout: 5) {
            addTo.tap()
            let range = app.buttons["Height range modifier"]
            if range.waitForExistence(timeout: 5) { range.tap(); sleep(2); stop("11-height-range") }
        }
        dismissMenus(app)

        // A modifier, picked: only it has the rim, and a drag moves just it.
        app.buttons["selection.more"].tap()
        if addTo.waitForExistence(timeout: 5) {
            addTo.tap()
            let modifier = app.buttons["Add modifier"]
            if modifier.waitForExistence(timeout: 5) {
                modifier.tap()
                let shape = app.buttons["Cube"]
                if shape.waitForExistence(timeout: 5) { shape.tap(); sleep(2); stop("11b-modifier-picked") }
                let from = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 70, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.2)
                sleep(2); stop("11c-modifier-moved")
            }
        }
        dismissMenus(app)

        // Text sheet.
        app.buttons["selection.more"].tap()
        if addTo.waitForExistence(timeout: 5) {
            addTo.tap()
            let text = app.buttons["Text…"]
            if text.waitForExistence(timeout: 5) {
                text.tap()
                if app.textFields["text.value"].waitForExistence(timeout: 10) {
                    stop("12-text-sheet")
                    // Where I tap: the sheet closes and the canvas waits for the tap.
                    let place = app.descendants(matching: .any)["text.place"]
                    if place.exists, place.buttons["Where I tap"].exists {
                        place.buttons["Where I tap"].tap(); sleep(1); stop("12b-text-where-i-tap")
                        // The field starts empty and Add stays off until there is text.
                        let value = app.textFields["text.value"]
                        value.tap(); value.typeText("Text")
                        app.buttons["text.add"].tap(); sleep(2); stop("12c-text-pending")
                        let dismissPending = app.buttons["text.pending.cancel"].firstMatch
                        if dismissPending.waitForExistence(timeout: 3) { dismissPending.tap() }
                    }
                }
                let cancel = app.buttons["Cancel"].firstMatch
                if cancel.exists { cancel.tap() }
            }
        }
        dismissMenus(app)

        // Brim ears after Auto-generate.
        app.buttons["selection.more"].tap()
        let tools = app.buttons["Tools"]
        if tools.waitForExistence(timeout: 5) { tools.tap() }
        let brim = app.buttons["Brim ears…"]
        if brim.waitForExistence(timeout: 5) {
            brim.tap()
            let more = app.buttons["brim.more"]
            if more.waitForExistence(timeout: 10) {
                more.tap()
                let auto = app.buttons["Auto-generate"].firstMatch
                if auto.waitForExistence(timeout: 5) { auto.tap() } else { dismissMenus(app) }
                sleep(2); stop("13-brim-ears")
            }
            app.buttons["mode.done"].firstMatch.tap()
        }

        // Two objects: the group bar.
        let addTool = app.buttons["tool.add"]
        addTool.tap()
        let cube = app.buttons["Cube"]
        if cube.waitForExistence(timeout: 5) { cube.tap() }
        sleep(2)
        let select = app.buttons["tool.selectMultiple"]
        if select.waitForExistence(timeout: 5) {
            select.tap()
            let all = app.buttons["multiselect.all"]
            if all.waitForExistence(timeout: 5) { all.tap(); sleep(1); stop("14-group-bar") }
            app.buttons["group.more"].tap()
            stop("15-group-more")
            let boolean = app.buttons["group.boolean"]
            if boolean.waitForExistence(timeout: 3) {
                boolean.tap(); sleep(2); stop("15b-mesh-boolean")
                app.buttons["boolean.operation.difference"].tap(); sleep(1); stop("15c-mesh-boolean-difference")
                XCTAssertTrue(app.switches["boolean.keep"].isHittable,
                              "Keep originals stays visible when reviewing a two-object difference")
                app.buttons["Cancel"].firstMatch.tap()
            } else { dismissMenus(app) }
        }
    }

    /// The rest of the app: the sample project, the preset menus and sheets,
    /// plates, Preview after a slice, Device and the Print sheet.
    func testTourOfTheApp() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline UI tour qualification is simulator only.")
        #endif
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Run with TEST_RUNNER_STUDIO_QA_TOUR=1")
        let large = ProcessInfo.processInfo.environment["STUDIO_QA_TOUR_TEXT"] ?? ""
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = ""
        // The tour shows what the owner sees: the real sample on the current printer.
        app.launchEnvironment["STUDIO_UI_TEST_REAL_SAMPLE"] = "1"
        if !large.isEmpty { app.launchArguments += ["-UIPreferredContentSizeCategoryName", large] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        func ready(_ e: XCUIElement, _ t: TimeInterval = 120) -> Bool {
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                                                           object: e)], timeout: t) == .completed
        }
        func idle(_ t: TimeInterval = 120) {
            // Slice is deliberately unavailable on the new empty plate.
            XCTAssertTrue(ready(app.buttons["tool.add"], t), "The engine finishes its work")
        }
        XCTAssertTrue(ready(app.buttons["document.actions"]))
        sleep(2); stop("20-start")
        app.buttons["document.actions"].tap()
        let sample = app.buttons["Open sample project"]
        guard sample.waitForExistence(timeout: 5) else { return }
        stop("21-project-menu")
        sample.tap()
        XCTAssertTrue(ready(app.buttons["slice.plate"]))
        sleep(2); stop("22-sample-loaded")
        // View › Show overhang: the steep undersides red, the plate contact light blue.
        let viewMenu = app.buttons["camera.menu"].firstMatch
        if viewMenu.waitForExistence(timeout: 3) {
            viewMenu.tap()
            let overhang = app.buttons["Show overhang"].firstMatch
            if overhang.waitForExistence(timeout: 3) {
                overhang.tap(); sleep(2); stop("22b-show-overhang")
                viewMenu.tap()
                if overhang.waitForExistence(timeout: 3) { overhang.tap() } else { dismissMenus(app) }
                viewMenu.tap()
                let labels = app.buttons["Show labels"].firstMatch
                if labels.waitForExistence(timeout: 3) {
                    labels.tap(); sleep(2); stop("22c-show-labels")
                    viewMenu.tap()
                    if labels.waitForExistence(timeout: 3) { labels.tap() } else { dismissMenus(app) }
                } else { dismissMenus(app) }
            } else { dismissMenus(app) }
        }

        for (id, name) in [("profiles.printer.open", "23-printer-menu"), ("profiles.filament.open", "24-filament-menu"),
                           ("profiles.process.open", "25-process-menu")] where ready(app.buttons[id], 20) {
            app.buttons[id].tap(); stop(name); dismissMenus(app)
        }
        // Printer settings sheet.
        let printerSettings = app.inspectorButton("settings.printer.open")
        if ready(printerSettings, 10) {
            printerSettings.tap(); sleep(2); stop("26-printer-settings")
            let close = app.buttons["settings.close"]
            if close.exists { close.tap() } else if app.buttons["Cancel"].exists { app.buttons["Cancel"].firstMatch.tap() }
            sleep(1)
        }
        // Process: Strength page, then Objects scope.
        let strength = app.buttons["Strength"].firstMatch
        if strength.waitForExistence(timeout: 5) && strength.isHittable { strength.tap(); sleep(1); stop("27-process-strength") }
        let support = app.buttons["Support"].firstMatch
        if support.waitForExistence(timeout: 5) && support.isHittable { support.tap(); sleep(1); stop("28-process-support") }
        // A changed setting, then another process preset: the keep-your-changes sheet.
        if strength.exists && strength.isHittable { strength.tap(); sleep(1) }
        let walls = app.textFields["settings.wall_loops"]
        if walls.waitForExistence(timeout: 5) && walls.isHittable {
            walls.tap()
            app.typeKey("a", modifierFlags: .command)
            walls.typeText("5")
            if app.buttons["numeric.done"].exists { app.buttons["numeric.done"].tap() }
            sleep(1)
            if ready(app.inspectorButton("profiles.process.open"), 10) {
                app.inspectorButton("profiles.process.open").tap()
                let other = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '0.16mm'")).firstMatch
                if other.waitForExistence(timeout: 3) {
                    other.tap()
                    if app.buttons["preset.switch.keep"].waitForExistence(timeout: 15) {
                        stop("28a-switch-sheet")
                        app.buttons["preset.switch.keep"].tap(); sleep(2); stop("28b-switch-kept")
                    }
                } else { dismissMenus(app) }
            }
        }
        // Compare Presets from the process preset's menu.
        if ready(app.inspectorButton("profiles.process.open"), 10) {
            app.inspectorButton("profiles.process.open").tap()
            let compare = app.buttons["Compare presets…"]
            if compare.waitForExistence(timeout: 3) {
                compare.tap(); sleep(3); stop("29-compare-presets")
                let done = app.buttons["Done"].firstMatch
                if done.exists { done.tap() } else if app.buttons["Close"].exists { app.buttons["Close"].firstMatch.tap() }
                sleep(1)
            } else { dismissMenus(app) }
        }
        // A second plate.
        let addPlate = app.buttons["Add plate"].firstMatch
        if addPlate.waitForExistence(timeout: 5) && addPlate.isEnabled { addPlate.tap(); idle(); sleep(2); stop("30-two-plates") }
        // The plate menu (a long press on its chip), with Move plate to.
        let plateTwo = app.descendants(matching: .any)["plate.chip.2"]
        if plateTwo.waitForExistence(timeout: 5) && plateTwo.isHittable {
            plateTwo.press(forDuration: 1.2); sleep(1); stop("30b-plate-menu")
            let move = app.buttons["Move plate to"].firstMatch
            if move.waitForExistence(timeout: 2) { move.tap(); sleep(1); stop("30c-plate-move") }
            // The submenu and the menu each take a tap outside (the submenu
            // replaces the menu's rows, so don't test for them).
            dismissMenus(app); dismissMenus(app)
        }

        // Slice the first plate and look at Preview.
        if ready(app.buttons["workspace.prepare"], 5) { app.buttons["workspace.prepare"].tap() }
        let plateOne = app.descendants(matching: .any)["plate.chip.1"]
        if plateOne.waitForExistence(timeout: 5) {
            for _ in 0..<3 where !plateOne.isSelected { plateOne.tap(); idle(); sleep(1) }
        }
        app.buttons["slice.plate"].tap()
        let layer = app.descendants(matching: .any)["preview.layer"]
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: layer)],
                           timeout: 300)
        sleep(3); stop("31-preview")
        let legendSummary = app.buttons["preview.legend.summary"]
        if legendSummary.waitForExistence(timeout: 3) && legendSummary.isHittable { legendSummary.tap(); sleep(1); stop("31b-preview-legend") }
        let details = app.buttons["preview.details"]
        if details.waitForExistence(timeout: 5) && details.isHittable { details.tap(); sleep(2); stop("32-preview-details"); dismissMenus(app) }
        let moves = app.buttons["preview.moves"]
        if moves.waitForExistence(timeout: 5) && moves.isHittable { moves.tap(); sleep(2); stop("33-preview-moves") }
        let moveSlider = app.sliders["preview.moves"]
        if moveSlider.waitForExistence(timeout: 5) && moveSlider.isHittable {
            moveSlider.adjust(toNormalizedSliderPosition: 0.5); sleep(2); stop("33b-tool-position")
        }
        let shells = app.descendants(matching: .any)["preview.shells"].firstMatch
        if shells.waitForExistence(timeout: 3) {
            for _ in 0..<4 where !shells.isHittable { app.descendants(matching: .any)["preview.result"].firstMatch.swipeUp() }
            if shells.isHittable { sleep(1); shells.tap(); sleep(2); stop("33c-shells"); shells.tap() }
        }
        // Project menu › Export: Export toolpaths as OBJ is on once Preview has toolpaths.
        app.buttons["document.actions"].tap()
        let export = app.studioDocumentExportSubmenu
        guard export.waitForExistence(timeout: 5) else { XCTFail("The Project Export submenu is required"); return }
        export.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
            "document.export-stl", "Export all objects as one STL…")).element.waitForExistence(timeout: 5),
            "The intended Project export submenu opened")
        sleep(1); stop("33d-export-menu")
        dismissMenus(app)

        // Device.
        app.buttons["workspace.device"].tap(); sleep(3); stop("34-device")
        let deviceMore = app.buttons["device.more"]
        if deviceMore.waitForExistence(timeout: 5) { deviceMore.tap(); sleep(1); stop("35-device-more"); dismissMenus(app) }

        // The Print sheet.
        app.buttons["workspace.prepare"].tap(); sleep(2)
        let print = app.buttons["print.plate"]
        if print.waitForExistence(timeout: 5) && print.isEnabled {
            print.tap(); sleep(4); stop("36-print-sheet")
            let close = app.buttons["print.sheet.close"]
            if close.exists { close.tap(); sleep(1) }
        }
    }

    /// The Device page with a printing test printer: status, filaments,
    /// controls, the ⋯ menu, and every tab.
    func testTourOfTheDevice() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Run with TEST_RUNNER_STUDIO_QA_TOUR=1")
        let large = ProcessInfo.processInfo.environment["STUDIO_QA_TOUR_TEXT"] ?? ""
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "monitoring"
        if !large.isEmpty { app.launchArguments += ["-UIPreferredContentSizeCategoryName", large] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let device = app.buttons["workspace.device"]
        guard device.waitForExistence(timeout: 120) else { return }
        device.tap(); sleep(4); stop("40-device-status")
        app.swipeUp(); sleep(2); stop("41-device-status-lower")
        app.swipeDown(); sleep(1)
        let slot = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'device.filaments.slot.'")).firstMatch
        if slot.waitForExistence(timeout: 5) && slot.isHittable {
            slot.tap(); sleep(2); stop("42a-device-slot-selected")
            slot.tap(); sleep(2); stop("42b-device-slot-sheet")
            let close = app.buttons["filament.slot.close"]
            if close.exists { close.tap() } else { dismissMenus(app) }
            sleep(1)
        }
        let more = app.buttons["device.more"]
        if more.waitForExistence(timeout: 5) {
            more.tap(); sleep(1); stop("43-device-more")
            let options = app.buttons["device.printOptions.open"]
            if options.waitForExistence(timeout: 3) {
                options.tap(); sleep(2); stop("44-device-print-options")
                let done = app.buttons["Done"].firstMatch
                if done.exists { done.tap() } else { dismissMenus(app) }
                sleep(1)
            } else { dismissMenus(app) }
        }
        for (id, name) in [("device.tab.storage", "45-device-storage"), ("device.tab.update", "46-device-firmware"),
                           ("device.tab.assistant", "47-device-assistant"), ("device.tab.hotends", "48-device-hotends")] {
            let tab = app.descendants(matching: .any)[id]
            if tab.waitForExistence(timeout: 3) && tab.isHittable { tab.tap(); sleep(3); stop(name) }
        }
    }

    /// The print flow with an idle test H2C (one PLA spool): a new project,
    /// a cube, Slice, the Print sheet's slot matching, and Sync info.
    func testTourOfPrinting() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Run with TEST_RUNNER_STUDIO_QA_TOUR=1")
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync"
        // A project with a cube, so there is something to slice and print.
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        func idle(_ t: TimeInterval = 120) {
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: app.buttons["slice.plate"])],
                               timeout: t)
        }
        XCTAssertTrue(app.buttons["document.actions"].waitForExistence(timeout: 120))
        sleep(3)
        idle(); sleep(2); stop("50-new-cube")
        let sync = app.inspectorButton("profiles.printer.sync")
        if sync.waitForExistence(timeout: 5) && sync.isHittable {
            sync.tap(); sleep(4); stop("51-sync-info")
            if app.buttons["printers.done"].exists { app.buttons["printers.done"].tap() }
            else if app.buttons["setup.close"].exists { app.buttons["setup.close"].tap() }
        }
        app.buttons["slice.plate"].tap()
        let layer = app.descendants(matching: .any)["preview.layer"]
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: layer)],
                           timeout: 300)
        sleep(2); stop("52-sliced")
        // The legend opens folded to one line; its "Colour by" menu is inside.
        let foldedLegend = app.buttons["preview.legend.summary"]
        if foldedLegend.waitForExistence(timeout: 3) && foldedLegend.isHittable { foldedLegend.tap(); sleep(1) }
        // Desktop's Speed colours on the slice.
        let scheme = app.descendants(matching: .any)["preview.scheme"].firstMatch
        if scheme.waitForExistence(timeout: 5) {
            scheme.tap()
            let speed = app.buttons["Speed"].firstMatch
            if speed.waitForExistence(timeout: 3) { speed.tap(); sleep(2); stop("52b-preview-speed") } else { dismissMenus(app) }
        }
        let print = app.buttons["print.plate"]
        if print.waitForExistence(timeout: 10) && print.isEnabled {
            print.tap(); sleep(5); stop("53-print-sheet")
            app.swipeUp(); sleep(1); stop("54-print-sheet-lower")
            let done = app.buttons["Done"].firstMatch
            if done.exists { done.tap() } else { dismissMenus(app) }
            sleep(1)
        }
        // Desktop's Calibration menu.
        let menu = app.buttons["document.actions"]
        if menu.waitForExistence(timeout: 5) {
            menu.tap()
            let calibration = app.buttons["Calibration…"].firstMatch
            if calibration.waitForExistence(timeout: 3) {
                calibration.tap(); sleep(2); stop("55-calibration")
                let picker = app.descendants(matching: .any)["calibration.test"].firstMatch
                if picker.exists {
                    picker.tap(); sleep(1); stop("56-calibration-tests")
                    let flowrate = app.buttons["Max flowrate"].firstMatch
                    if flowrate.waitForExistence(timeout: 3) { flowrate.tap(); sleep(1); stop("56b-calibration-max-flowrate") } else { dismissMenus(app) }
                }
            } else { dismissMenus(app) }
        }
    }

    /// Prints the Device page's accessibility tree for the "filament" test printer (diagnosis).
    func testDeviceTreeDump() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Run with TEST_RUNNER_STUDIO_QA_TOUR=1")
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "filament"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        sleep(2)
        app.buttons["workspace.device"].tap()
        sleep(6)
        stop("49-device-filament-fixture")
        print("TREE-BEGIN\n" + app.debugDescription + "\nTREE-END")
    }

    /// Names this stop for the screenshot script, then holds still.
    /// The import sheets (Import STEP, Colours) and the object ⋯ menu's Tools,
    /// on the cube project.
    func testTourOfImports() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline UI tour qualification is simulator only.")
        #endif
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Run with TEST_RUNNER_STUDIO_QA_TOUR=1")
        let large = ProcessInfo.processInfo.environment["STUDIO_QA_TOUR_TEXT"] ?? ""
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_IMPORT_FIXTURE"] = "step"
        if !large.isEmpty { app.launchArguments += ["-UIPreferredContentSizeCategoryName", large] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let importButton = app.buttons["import.step.import"]
        if importButton.waitForExistence(timeout: 120) {
            sleep(1); stop("60-import-step-sheet")
            app.buttons["import.step.detail.fine"].tap(); sleep(1); stop("61-import-step-fine")
            app.buttons["import.step.cancel"].tap(); sleep(1)
        }
        // The object menu: the compact Copy · Cut · Paste row and Tools.
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        let bar = app.descendants(matching: .any)["selection.bar"]
        if !bar.exists { canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        if bar.waitForExistence(timeout: 10) {
            app.buttons["selection.more"].tap(); sleep(1); stop("62-object-menu")
            let tools = app.buttons["Tools"].firstMatch
            if tools.waitForExistence(timeout: 3) { tools.tap(); sleep(1); stop("63-object-tools") }
            dismissMenus(app); dismissMenus(app)
        }
        // Project menu › Export, and New project's question.
        app.buttons["document.actions"].tap()
        let export = app.studioDocumentExportSubmenu
        guard export.waitForExistence(timeout: 5) else { XCTFail("The Project Export submenu is required"); return }
        export.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
            "document.export-stl", "Export all objects as one STL…")).element.waitForExistence(timeout: 5),
            "The intended Project export submenu opened")
        sleep(1); stop("64-export-menu")
        dismissMenus(app); dismissMenus(app)
    }

    private func stop(_ name: String) {
        sleep(2)
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt")
        try? (name + "\n").write(to: marker, atomically: true, encoding: .utf8)
        sleep(3)
    }

    private func dismissMenus(_ app: XCUIApplication) {
        // A tap outside closes an open menu: on the empty ground between the top
        // capsules (the bottom corner is canvas now, where a tap deselects).
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.28, dy: 0.06)).tap()
        sleep(1)
    }
}
