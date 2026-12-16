import XCTest
import UIKit

/// Redesign batch D (docs/specs/redesign.md §2.4, §4.6): the Preview canvas.
/// Geometry against the mockup (legend 14/14 and 360 wide, layer slider 20 pt
/// from the right with 48 × 44 steps, a 64 pt move panel), then the flows:
/// hide a line type, One layer, arrow keys (Shift ×10), Go to layer, Play,
/// and the Slice plate card of an unsliced plate. One local slice of the UI
/// test cube; no printer is contacted. Screenshots use the mockup's names.
@MainActor final class StudioRedesignPreviewUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    private func launch(cube: Bool, slowSlice: Bool = true) {
        app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        // Slices stay open 4 s, so the unsliced card and Stop can be seen.
        if slowSlice { app.launchEnvironment["STUDIO_UI_TEST_SLOW_SLICE"] = "1" }
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        if cube {
            app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
            app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
            app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
            app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        }
        app.launch()
        let launched = app!
        addTeardownBlock { @MainActor in launched.terminate() }
    }

    private func element(_ identifier: String) -> XCUIElement { app.descendants(matching: .any)[identifier].firstMatch }

    @discardableResult
    private func wait(_ format: String, _ element: XCUIElement, _ timeout: TimeInterval = 15, _ message: String = "",
                      file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)
        let ok = XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
        XCTAssertTrue(ok, "\(element) never matched \(format). \(message)", file: file, line: line)
        return ok
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func assertClose(_ value: CGFloat, _ expected: CGFloat, _ message: String, accuracy: CGFloat = 2,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(value, expected, accuracy: accuracy, message, file: file, line: line)
    }

    /// The cube, sliced once, in Preview.
    private func slicedCube(slowSlice: Bool = true) -> XCUIElement {
        launch(cube: true, slowSlice: slowSlice)
        wait("value BEGINSWITH 'UI test cube'", app.buttons["document.actions"], 90, "The test cube loads")
        let slice = app.buttons["slice.plate"]
        wait("exists == true AND enabled == true", slice, 60)
        slice.tap()
        let layer = app.sliders["preview.layer"]
        wait("exists == true AND enabled == true", layer, 180, "The local slice opens Preview")
        wait("selected == true", app.buttons["workspace.preview"])
        return layer
    }

    /// "Layer 12 of 240, 2.4 millimetres" → 12.
    private func layerNumber(_ slider: XCUIElement) -> Int {
        let value = slider.value as? String ?? ""
        guard value.hasPrefix("Layer "), let number = Int(value.dropFirst(6).prefix { $0.isNumber }) else {
            XCTFail("Unexpected layer value \(value)"); return 0
        }
        return number
    }

    private func waitLayer(_ slider: XCUIElement, _ number: Int, _ message: String,
                           file: StaticString = #filePath, line: UInt = #line) {
        wait("value BEGINSWITH 'Layer \(number) of '", slider, 10, message, file: file, line: line)
    }

    // MARK: Geometry and flows

    func testWallEditLiveSlicesWithoutReplacingPreviewControls() throws {
        continueAfterFailure = false
        let layer = slicedCube()
        let print = app.buttons["print.plate"]
        let export = element("export.menu")
        wait("enabled == true", print)

        let edit = app.buttons["preview.results.edit"]
        wait("hittable == true", edit)
        edit.tap()
        let strength = app.buttons["settings.page.process.strength"]
        wait("hittable == true", strength)
        strength.tap()
        let walls = app.textFields["settings.wall_loops"]
        wait("hittable == true", walls)
        let original = try XCTUnwrap(walls.value as? String)
        let changed = original == "3" ? "4" : "3"
        let printFrame = print.frame
        let sliderFrame = layer.frame
        walls.tap()
        let key = app.buttons["numeric.key." + changed]
        wait("hittable == true", key)
        key.tap()
        app.buttons["numeric.done"].tap()

        let updating = element("preview.live.updating")
        wait("exists == true", updating)
        XCTAssertTrue(layer.exists)
        XCTAssertFalse(print.isEnabled)
        XCTAssertFalse(export.isEnabled)
        assertClose(print.frame.minX, printFrame.minX, "Print stays in place")
        assertClose(layer.frame.minX, sliderFrame.minX, "The layer slider stays in place")
        let expectedLayer = layerNumber(layer) - 1
        app.buttons["preview.layer.down"].tap()
        waitLayer(layer, expectedLayer, "The existing layer controls still work")
        shot("Live Slice - updating after wall edit")

        wait("exists == false", updating, 30)
        wait("enabled == true", print)
        XCTAssertTrue(export.isEnabled)
        waitLayer(layer, expectedLayer, "The new result uses the layer chosen during the refresh")
        XCTAssertEqual(walls.value as? String, changed)
        shot("Live Slice - updated at the same layer")
    }

    func testLiveSliceEditReturnsAReadyPreviewWithoutTestHold() throws {
        continueAfterFailure = false
        let layer = slicedCube(slowSlice: false)
        let printButton = app.buttons["print.plate"]
        let edit = app.buttons["preview.results.edit"]
        wait("hittable == true", edit)
        edit.tap()
        let strength = app.buttons["settings.page.process.strength"]
        wait("hittable == true", strength)
        strength.tap()
        let walls = app.textFields["settings.wall_loops"]
        for target in ["3", "4", "3"] {
            wait("hittable == true", walls)
            XCTAssertNotEqual(walls.value as? String, target)
            walls.tap()
            let key = app.buttons["numeric.key." + target]
            wait("hittable == true", key)
            key.tap()
            let started = ProcessInfo.processInfo.systemUptime
            app.buttons["numeric.done"].tap()
            wait("enabled == true", printButton, 6, "The verified preview catches up after the edit")
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            print("LIVE_SLICE_RESPONSE wall_loops=\(target) seconds=\(elapsed)")
            XCTAssertTrue(layer.exists)
            XCTAssertTrue(element("export.menu").isEnabled)
            XCTAssertFalse(element("preview.live.updating").exists)
            XCTAssertEqual(walls.value as? String, target)
        }
    }

    func testPreviewMatchesMockupAndEveryControlWorks() throws {
        let layer = slicedCube()
        let canvas = app.otherElements["3D toolpath preview"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 10))
        let legend = element("preview.result")
        XCTAssertTrue(legend.waitForExistence(timeout: 10))
        sleep(1)
        shot("Preview")
        // Phase 1 keeps four facts visible while the detailed key starts folded.
        let summaryLine = app.buttons["preview.legend.summary"]
        if summaryLine.exists {
            for id in ["time", "filament", "layers", "cost"] {
                XCTAssertTrue(element("stats.summary." + id).exists, "The folded summary retains all four facts")
            }
            // The results column starts with its heading bar (Print preview, the plate, Edit settings).
            let heading = element("preview.results.header")
            assertClose(heading.frame.minY - canvas.frame.minY, 16, "The results heading sits 16 pt from the top edge")
            assertClose(legend.frame.minY - heading.frame.maxY, 8, "The folded legend sits 8 pt under its heading")
            summaryLine.tap()
            XCTAssertTrue(app.buttons["preview.legend.fold"].waitForExistence(timeout: 5), "Tapping the summary opens the legend")
            sleep(1)
            shot("Preview-legend-open")
        }

        // Geometry (±2 pt): Preview.dc.html's layout on the calm design's one 16 pt canvas inset.
        // The chrome sits in the canvas container's safe-area frame; the 3D view itself
        // runs on under the home indicator, so its frame is taller at the bottom.
        let container = element("canvas")
        let area = container.exists ? container.frame : canvas.frame
        assertClose(legend.frame.minX - area.minX, 16, "Legend 16 pt from the canvas's left edge")
        let resultsHeading = element("preview.results.header")
        assertClose(resultsHeading.frame.minY - area.minY, 16, "Results heading 16 pt from the canvas's top edge")
        assertClose(resultsHeading.frame.minX - area.minX, 16, "Results heading 16 pt from the canvas's left edge")
        assertClose(legend.frame.minY - resultsHeading.frame.maxY, 8, "Legend 8 pt under its heading")
        assertClose(legend.frame.width, 360, "Legend is 360 wide")
        let up = app.buttons["preview.layer.up"], down = app.buttons["preview.layer.down"]
        XCTAssertTrue(up.exists && down.exists)
        for button in [up, down] {
            assertClose(button.frame.width, 44, "Layer step buttons are 44 pt circles")
            assertClose(button.frame.height, 44, "Layer step buttons are 44 pt circles")
        }
        // The 96 pt slider column sits 16 pt from the right; the steps are centred in it.
        assertClose(area.maxX - (up.frame.midX + 48), 16, "Layer slider column 16 pt from the right edge")
        assertClose(area.maxX - (layer.frame.midX + 48), 16, "Layer track centred in the same column")
        XCTAssertTrue(up.frame.maxY < layer.frame.minY && layer.frame.maxY < down.frame.minY, "+ above the track, − below")
        let moves = element("preview.moves.panel")
        XCTAssertTrue(moves.exists)
        assertClose(moves.frame.height, 52, "Move panel is a 52 pt bottom bar")
        // The canvas runs on under the home indicator; the 3D view's element is its visible part.
        let viewport = app.otherElements["3D toolpath preview"]
        let visibleBottom = viewport.exists ? viewport.frame.maxY : area.maxY
        assertClose(visibleBottom - moves.frame.maxY, 16, "Move panel 16 pt above the visible bottom edge")
        let oneLayer = app.buttons["preview.oneLayer"], fit = app.buttons["camera.fit"]
        XCTAssertTrue(oneLayer.exists && fit.exists)
        // One layer, Fit and View share one 52 pt capsule at the 16 pt inset (4 pt inside it).
        assertClose(oneLayer.frame.minX - area.minX, 20, "One layer bottom left")
        assertClose(visibleBottom - oneLayer.frame.maxY, 20, "One layer on the bottom bars' baseline")
        XCTAssertGreaterThanOrEqual(oneLayer.frame.height, 44)
        XCTAssertGreaterThanOrEqual(fit.frame.height, 44)
        XCTAssertLessThan(legend.frame.maxY, oneLayer.frame.minY, "The legend never covers One layer and Fit")
        XCTAssertLessThan(legend.frame.maxX, moves.frame.minX, "The move panel starts right of the legend")
        XCTAssertLessThan(moves.frame.maxX, layer.frame.minX, "The move panel ends left of the layer slider")
        XCTAssertEqual(element("preview.scheme").label, "Color by")
        XCTAssertTrue(element("preview.scheme").isHittable, "The labelled colour field remains visible and usable")

        // Hide a line type: the row's value becomes "hidden".
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'preview.legend.role.'"))
        XCTAssertGreaterThan(rows.count, 0, "The legend lists the slice's line types")
        let outerWall = rows.matching(NSPredicate(format: "label BEGINSWITH 'Outer wall'")).firstMatch
        let row = outerWall.exists ? outerWall : rows.firstMatch
        XCTAssertEqual(row.value as? String, "shown")
        XCTAssertGreaterThanOrEqual(row.frame.height, 44, "Legend rows you tap are 44 pt targets")
        XCTAssertGreaterThanOrEqual(row.frame.width, legend.frame.width - 2, "The whole row width is the target")
        row.tap()
        wait("value == 'hidden'", row, 5, "Tapping a legend row hides its lines")
        shot("Preview-outer-wall-hidden")
        row.tap()
        wait("value == 'shown'", row, 5, "Tapping again shows them")

        // Desktop's Speed scheme: a colour range legend with the slice's speeds.
        element("preview.scheme").tap()
        let speed = app.buttons["Speed"].firstMatch
        XCTAssertTrue(speed.waitForExistence(timeout: 5), "The colour menu offers desktop's Speed")
        speed.tap()
        XCTAssertTrue(element("preview.range").waitForExistence(timeout: 5), "Speed shows its range legend")
        XCTAssertTrue(app.staticTexts["Speed (mm/s)"].exists)
        shot("Preview-speed")
        // Desktop's options: retractions as dots, off until switched on.
        let more = app.buttons["preview.legend.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 5), "The legend keeps less common options under More")
        for _ in 0..<4 where !more.isHittable { legend.swipeUp() }
        XCTAssertTrue(more.isHittable, "More can be reached")
        more.tap()
        wait("value == 'Expanded'", more, 5, "More expands independently of its child controls")
        let retract = element("preview.option.1")
        XCTAssertTrue(retract.waitForExistence(timeout: 5), "More reveals Retract")
        // The options sit under the line types; scroll the legend to them.
        for _ in 0..<4 where !retract.isHittable { legend.swipeUp() }
        XCTAssertTrue(retract.isHittable, "Retract can be reached")
        // A tap while the list still glides only stops it: let it settle first.
        sleep(1)
        XCTAssertEqual(retract.value as? String, "hidden", "Retract uses the same eye as the line types and starts hidden")
        retract.tap()
        let switched = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'shown'"), object: retract)
        if XCTWaiter.wait(for: [switched], timeout: 2) != .completed { retract.tap() }
        wait("value == 'shown'", retract, 5, "Retract shows")
        shot("Preview-retract")
        retract.tap()
        element("preview.scheme").tap()
        let summary = app.buttons["Summary"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        summary.tap()

        // One layer on and off.
        XCTAssertEqual(oneLayer.value as? String, "Off")
        oneLayer.tap()
        wait("value == 'On'", oneLayer, 5)
        shot("Preview-one-layer")
        oneLayer.tap()
        wait("value == 'Off'", oneLayer, 5)

        // Arrow keys step the layer; Shift steps ten.
        let top = layerNumber(layer)
        XCTAssertGreaterThan(top, 12, "The cube has enough layers for a Shift step")
        XCTAssertFalse(up.isEnabled, "Preview opens on the top layer")
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        waitLayer(layer, top - 1, "Down arrow steps one layer down")
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: .shift)
        waitLayer(layer, top - 11, "Shift-Down steps ten layers down")
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [])
        waitLayer(layer, top - 10, "Up arrow steps one layer up")
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: .shift)
        waitLayer(layer, top, "Shift-Up steps ten layers up")
        down.tap()
        waitLayer(layer, top - 1, "The − button steps down")
        up.tap()
        waitLayer(layer, top, "The + button steps up")

        // Go to layer.
        let badge = app.buttons["preview.layer.badge"]
        XCTAssertTrue(badge.exists)
        badge.tap()
        let field = app.textFields["preview.layer.goto.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "The badge opens Go to layer")
        shot("Preview-go-to-layer")
        // Go to layer opens focused with the number selected: typing replaces it.
        XCTAssertTrue(field.waitForExistence(timeout: 2))
        // A popover may not take focus on its own; a tap focuses and selects the number.
        sleep(1)
        if (field.value(forKey: "hasKeyboardFocus") as? Bool) != true { field.tap() }
        let focused = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)],
                                     timeout: 5) == .completed
        XCTAssertTrue(focused, "Go to layer opens with its field focused")
        field.typeText("5\n")
        waitLayer(layer, 5, "Go to layer jumps to the typed layer")
        let done = app.buttons["preview.layer.goto.done"]
        if done.exists { done.tap() }
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))

        // Play moves through the layer.
        let slider = app.sliders["preview.moves"]
        XCTAssertTrue(slider.exists)
        XCTAssertEqual(slider.value as? String, "Whole layer")
        app.buttons["preview.moves.play"].tap()
        wait("value != 'Whole layer'", slider, 5, "Play changes the move slider")
        let marker = element("preview.toolPosition")
        wait("label CONTAINS 'Nozzle 1' AND label CONTAINS 'Filament 1'", marker, 5, "Move overlay identifies the cube's tool")
        XCTAssertLessThanOrEqual(marker.frame.maxY, moves.frame.minY)
        XCTAssertGreaterThanOrEqual(marker.frame.minX, legend.frame.maxX)
        XCTAssertLessThanOrEqual(marker.frame.maxX, layer.frame.minX)
        shot("Preview-playing")
        app.buttons["preview.moves.play"].tap()

        // Details keep the desktop statistics.
        let details = app.buttons["preview.details"]
        XCTAssertTrue(details.exists)
        details.tap()
        wait("value == 'Expanded'", details, 5)

        audit()
    }

    /// An unsliced plate in Preview offers Slice plate (backlog §3 "Preview is a dead end").
    func testUnslicedPlateShowsSliceButton() throws {
        // The sample slices slower than the cube, so the automatic slice can be stopped.
        launch(cube: false)
        wait("exists == true AND enabled == true", app.buttons["document.actions"], 90)
        app.buttons["document.actions"].tap()
        let sample = app.buttons["Open sample project"]
        XCTAssertTrue(sample.waitForExistence(timeout: 10))
        sample.tap()
        wait("exists == true AND enabled == true", app.buttons["slice.plate"], 120, "The sample opens and can be sliced")
        // Entering Preview slices on its own (batch A). Watch the tree in single snapshots
        // (the slice can take only seconds): the unsliced card shows its live percent,
        // and stopping the slice leaves the card with its Slice plate button.
        app.buttons["workspace.preview"].tap()
        var sawCard = false, stopped = false
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !stopped {
            guard let root = try? app.snapshot() else { continue }
            var found: [String: XCUIElementSnapshot] = [:]
            func walk(_ node: XCUIElementSnapshot) {
                if ["slice.cancel", "preview.slice.progress", "preview.slice", "preview.layer"].contains(node.identifier) {
                    found[node.identifier] = node
                }
                node.children.forEach(walk)
            }
            walk(root)
            if found["preview.slice.progress"] != nil || found["preview.slice"] != nil { sawCard = true }
            if let cancel = found["slice.cancel"] {
                app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: cancel.frame.midX, dy: cancel.frame.midY)).tap()
                stopped = true
            } else if found["preview.layer"] != nil {
                break
            }
        }
        XCTAssertTrue(sawCard, "Preview shows the unsliced-plate card (with the live percent) until the slice is done")
        let sliceButton = app.buttons["preview.slice"]
        guard stopped, sliceButton.waitForExistence(timeout: 20) else {
            throw XCTSkip("The slice finished before it could be stopped; the card was \(sawCard ? "seen" : "not seen")")
        }
        XCTAssertFalse(app.sliders["preview.layer"].exists)
        XCTAssertGreaterThanOrEqual(sliceButton.frame.height, 44)
        shot("Preview-unsliced")
        wait("enabled == true", sliceButton, 30)
        sliceButton.tap()
        wait("exists == true AND enabled == true", app.sliders["preview.layer"], 240, "Slice plate in Preview slices and shows the layers")
    }

    // MARK: Accessibility audit

    private func audit() {
        let owned = ["preview.", "stats.", "camera.fit", "camera.menu"]
        var lines: [String] = []
        do {
            try app.performAccessibilityAudit(for: [.contrast, .dynamicType, .elementDetection, .hitRegion,
                                                    .sufficientElementDescription, .textClipped, .trait]) { issue in
                guard let element = issue.element else { return true }
                let identifier = element.identifier
                let description = "\(issue.auditType) · \(identifier) · \(element.label) · \(issue.compactDescription)"
                guard owned.contains(where: { identifier.hasPrefix($0) }) else {
                    lines.append("other batches: " + description)
                    return true
                }
                if let reason = Self.allowed(issue) {
                    lines.append("allowed (\(reason)): " + description)
                    return true
                }
                lines.append("FAILED: " + description)
                return false
            }
        } catch {
            XCTFail("Audit could not run: \(error)")
        }
        let report = XCTAttachment(string: lines.isEmpty ? "No audit issues." : lines.joined(separator: "\n"))
        report.name = "preview-audit"
        report.lifetime = .keepAlways
        add(report)
    }

    /// Explicit allow-list (accessibility.md §6.2), each with its reason.
    private static func allowed(_ issue: XCUIAccessibilityAuditIssue) -> String? {
        switch issue.auditType {
        case .contrast, .elementDetection:
            // Screenshot-derived; over the 3D toolpaths the sampled background is the
            // render, not the token pair (asserted in StudioDesignSystemTests).
            return "screenshot-derived audit over the rendered toolpaths"
        case .hitRegion:
            // Accepted deviation from the audit's 44 pt tap areas: read-only legend rows are
            // compact 32 pt (StudioCanvasChrome rowHeight), each the legend's full width;
            // rows you tap are 44 pt (legendRowFace), as are rows at accessibility text sizes.
            let identifier = issue.element?.identifier ?? ""
            if ["stats.feature.", "preview.legend.role.", "preview.legend.tool.", "preview.option.", "stats.filament."].contains(where: { identifier.hasPrefix($0) })
                || ["preview.travel", "preview.shells"].contains(identifier) {
                return "compact full-width legend row"
            }
        case .dynamicType:
            // The native Slider and the system menu label draw their own text.
            if issue.element?.identifier == "preview.moves" || issue.element?.identifier == "camera.menu" {
                return "system control"
            }
        default:
            break
        }
        return nil
    }
}

// DRAFT ONLY: append to StudioRedesignPreviewUITests.swift to reuse its private
// slicedCube, element, wait, layerNumber, waitLayer and shot helpers. Do not add
// this as a separate target source. The product patch is a separate draft.
import XCTest

@MainActor extension StudioRedesignPreviewUITests {
    func testGoToLayerKeypadClearsPopoverAndKeepsBothDonePaths() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated offline simulator Preview regression only")
        #else
        continueAfterFailure = false
        executionTimeAllowance = 360
        // Existing helper launches a fresh UUID/cube/controller=0 session,
        // blanks device/controller fixtures and completes one real local slice.
        let layer = slicedCube()
        let openingLayer = layerNumber(layer)
        XCTAssertGreaterThan(openingLayer, 5)
        let openingValue = layer.value as? String
        let openingMoves = app.sliders["preview.moves"].value as? String
        let field = app.textFields["preview.layer.goto.field"]
        let pad = element("numeric.keypad")
        let popup = app.popovers.containing(.textField, identifier: "preview.layer.goto.field").firstMatch
        let decrease = app.buttons["preview.layer.goto.decrease"]
        let increase = app.buttons["preview.layer.goto.increase"]
        let popupDone = app.buttons["preview.layer.goto.done"]

        app.buttons["preview.layer.badge"].tap()
        wait("exists == true", field)
        wait("exists == true AND hittable == true", app.buttons["numeric.key.5"])
        recordLayerPopup("Preview-go-to-layer-clearance-open")
        assertLayerKeypadClearance(popup: popup, pad: pad)

        // The previously obscured minus target is operated by its semantic ID.
        // Stepping may end text focus; it must still move exactly one layer.
        XCTAssertTrue(decrease.isEnabled && decrease.isHittable)
        decrease.tap()
        waitLayer(layer, openingLayer - 1, "The popup minus steps one layer")
        XCTAssertTrue(increase.isEnabled && increase.isHittable)
        increase.tap()
        waitLayer(layer, openingLayer, "The popup plus restores the layer")

        field.tap()
        wait("exists == true AND hittable == true", app.buttons["numeric.key.5"])
        app.buttons["numeric.key.5"].tap()
        // The value field exposes the committed layer to accessibility while
        // editing. Capture the draft, then verify its value after Done commits.
        recordLayerPopup("Preview-go-to-layer-clearance-typed")
        assertLayerKeypadClearance(popup: popup, pad: pad)
        app.buttons["numeric.done"].tap()
        waitLayer(layer, 5, "Keypad Done keeps the existing focus-loss commit behavior")
        wait("value == '5'", field, 5, "The keypad replacement is exposed after its commit")
        XCTAssertTrue(pad.waitForNonExistence(timeout: 5))
        XCTAssertTrue(popupDone.exists && popupDone.isHittable,
                      "Keypad Done dismisses the keypad while the layer popup remains available")
        recordLayerPopup("Preview-go-to-layer-keypad-done")
        popupDone.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))

        // Restore the opening display layer using the other Done path while
        // editing. No model transforms, marker, export or printer action occurs.
        app.buttons["preview.layer.badge"].tap()
        wait("exists == true", field)
        wait("exists == true AND hittable == true", app.buttons["numeric.key.5"])
        XCTAssertEqual(field.value as? String, "5")
        for digit in String(openingLayer) {
            let key = app.buttons["numeric.key.\(digit)"]
            XCTAssertTrue(key.exists && key.isHittable)
            key.tap()
        }
        // This draft is likewise verified through the committed layer below;
        // its accessibility value still represents the preceding layer here.
        recordLayerPopup("Preview-go-to-layer-clearance-before-popup-done")
        assertLayerKeypadClearance(popup: popup, pad: pad)
        popupDone.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertTrue(pad.waitForNonExistence(timeout: 5))
        waitLayer(layer, openingLayer, "Popup Done preserves the commit-on-dismiss behavior")
        XCTAssertEqual(layer.value as? String, openingValue)
        XCTAssertEqual(app.sliders["preview.moves"].value as? String, openingMoves)
        XCTAssertTrue(element("preview.result").exists)
        recordLayerPopup("Preview-go-to-layer-restored")
        #endif
    }

    private func assertLayerKeypadClearance(popup: XCUIElement, pad: XCUIElement,
                                            file: StaticString = #filePath, line: UInt = #line) {
        // Called only after recording the full-screen image and tree so a
        // baseline failure still supplies the actual overlap evidence.
        XCTAssertTrue(popup.exists && pad.exists, file: file, line: line)
        XCTAssertFalse(popup.frame.isEmpty || pad.frame.isEmpty, file: file, line: line)
        XCTAssertTrue(app.frame.contains(popup.frame), "Whole layer popup is on screen", file: file, line: line)
        XCTAssertTrue(app.frame.contains(pad.frame), "Whole keypad is on screen", file: file, line: line)
        XCTAssertFalse(popup.frame.intersects(pad.frame),
                       "The keypad must clear the entire popup, including its hint and steppers", file: file, line: line)
        let hint = popup.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Layers 1 to ")).firstMatch
        let controls = [hint, app.textFields["preview.layer.goto.field"],
                        app.buttons["preview.layer.goto.decrease"], app.buttons["preview.layer.goto.increase"],
                        app.buttons["preview.layer.goto.done"]]
        for control in controls {
            XCTAssertTrue(control.exists && !control.frame.isEmpty, file: file, line: line)
            XCTAssertTrue(popup.frame.contains(control.frame), "Popup contains its complete content", file: file, line: line)
            XCTAssertFalse(pad.frame.intersects(control.frame),
                           "Keypad clears " + control.identifier, file: file, line: line)
        }
        XCTAssertTrue(app.buttons["preview.layer.goto.done"].isHittable, file: file, line: line)
        XCTAssertTrue(app.buttons["numeric.done"].isHittable, file: file, line: line)
    }

    private func recordLayerPopup(_ marker: String) {
        shot(marker) // Existing helper attaches XCUIScreen.main, not a crop.
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = marker + "-tree"; tree.lifetime = .keepAlways; add(tree)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? (marker + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                       atomically: true, encoding: .utf8)
            sleep(3)
        }
    }
}


extension StudioRedesignPreviewUITests {
    func testWarningDockAndSeamDefaultNormalLight() throws {
        try qualifyWarningDockAndSeamDefault(large: false)
    }

    func testWarningDockAndSeamDefaultLargestDark() throws {
        try qualifyWarningDockAndSeamDefault(large: true)
    }

    private func qualifyWarningDockAndSeamDefault(large: Bool) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("UUID-isolated offline simulator warning fixture only")
        #else
        continueAfterFailure = false
        executionTimeAllowance = 240
        app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_UI_TEST_KEYBOARD": "disconnected", "STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube",
            "STUDIO_UI_TEST_PREVIEW_WARNINGS": "floating-regions", "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
            "STUDIO_UI_TEST_DEVICE_FIXTURE": "", "STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "",
            "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0", "STUDIO_UI_TEST_APPEARANCE": large ? "Dark" : "Light"]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let launched = app!; addTeardownBlock { @MainActor in launched.terminate() }
        wait("value BEGINSWITH 'UI test cube'", app.buttons["document.actions"], 90)
        let slice = app.buttons["slice.plate"]
        wait("exists == true AND enabled == true", slice, 30); slice.tap()
        let layer = app.sliders["preview.layer"]
        wait("exists == true AND enabled == true", layer, 180)
        let canvas = element("canvas"), legend = element("preview.result"), warning = element("preview.warnings")
        XCTAssertTrue(warning.waitForExistence(timeout: 10), "Real warnings stay visible before opening the legend")
        let message = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'preview.warning.' AND label CONTAINS[c] 'floating'")).firstMatch
        XCTAssertTrue(message.exists && message.label.count > 20, "Retain the actual full slicer message")
        let mode = large ? "largest-dark" : "normal-light"
        func capture(_ state: String) {
            let name = "preview-warning-" + mode + "-" + state
            let frame = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            frame.name = name; frame.lifetime = .keepAlways; add(frame)
            if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
                try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                             atomically: true, encoding: .utf8)
                sleep(3)
            }
        }
        func checkDock(_ context: String, avoid: [XCUIElement] = []) {
            let all = app.descendants(matching: .any).matching(identifier: "preview.warnings")
            XCTAssertEqual(all.count, 1, "One persistent card: " + context)
            XCTAssertEqual(legend.descendants(matching: .any).matching(identifier: "preview.warnings").count, 0)
            XCTAssertTrue(canvas.frame.insetBy(dx: -1, dy: -1).contains(warning.frame), context)
            XCTAssertGreaterThan(warning.frame.width, 200)
            XCTAssertFalse(warning.frame.intersects(legend.frame), "Warning stays outside legend: " + context)
            for control in [element("preview.moves.panel"), app.sliders["preview.layer"], app.buttons["preview.oneLayer"]] + avoid where control.exists {
                XCTAssertFalse(warning.frame.intersects(control.frame), "No chrome/editor overlap: " + context + " / " + control.identifier)
            }
        }
        func reveal(_ id: String) -> XCUIElement {
            let control = element(id)
            for _ in 0..<8 {
                if control.exists && control.isHittable && legend.frame.insetBy(dx: -1, dy: -1).contains(control.frame) { return control }
                // Scroll toward the row: an earlier reveal (Details, at the bottom) can leave it above the view.
                if control.exists && control.frame.minY < legend.frame.minY { legend.swipeDown() } else { legend.swipeUp() }
            }
            XCTFail("Bounded legend reveal failed: " + id); return control
        }
        checkDock("legend folded"); capture("folded")
        if app.buttons["preview.legend.summary"].exists { app.buttons["preview.legend.summary"].tap() }
        let more = reveal("preview.legend.more"); more.tap()
        wait("value == 'Expanded'", more, 5)
        let seam = reveal("preview.option.3")
        XCTAssertEqual(seam.value as? String, "shown", "Seams start enabled on the actual sliced fixture")
        XCTAssertTrue(seam.isSelected); checkDock("More expanded"); capture("more-seams-default")
        seam.tap(); wait("value == 'hidden'", seam, 5)
        let details = reveal("preview.details"); details.tap()
        wait("value == 'Expanded'", details, 5)
        checkDock("Details expanded"); capture("details-expanded")
        let badge = app.buttons["preview.layer.badge"]
        XCTAssertTrue(badge.isHittable); badge.tap()
        let keypad = element("numeric.keypad")
        XCTAssertTrue(keypad.waitForExistence(timeout: 5))
        // The card may move temporarily to another bottom/right free region;
        // measured native editor bounds must never be covered.
        checkDock("Go to layer", avoid: [keypad, element("preview.layer.goto.panel")])
        capture("goto-keypad")
        app.buttons["preview.layer.goto.done"].tap()
        XCTAssertTrue(keypad.waitForNonExistence(timeout: 5))
        let off = reveal("preview.option.3")
        XCTAssertEqual(off.value as? String, "hidden", "Opening Details and Go to layer never resets an explicit off choice")
        XCTAssertFalse(off.isSelected); checkDock("explicit off retained"); capture("seams-off-retained")

        // Separate actual slicer messages, then read every line through the
        // bounded scroll body. Accessibility label metadata alone is not proof
        // that the end of a long warning is reachable at large text sizes.
        let messages = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'preview.warning.'"))
        XCTAssertEqual(messages.count, 2, "This real slice contains two independent warnings")
        let fullMessages = messages.allElementsBoundByIndex.map(\.label)
        let firstMessage = app.staticTexts["preview.warning.0"]
        let lastMessage = app.staticTexts["preview.warning.1"]
        let body = element("preview.warnings.content")
        XCTAssertTrue(body.exists)
        if !large {
            XCTAssertGreaterThanOrEqual(lastMessage.frame.minY - firstMessage.frame.maxY, 24,
                                        "A full-width divider has clear space on both sides")
        }
        capture("separate-warning-sections")
        var reachedLastLine = false
        for index in 0..<10 {
            let viewport = body.frame.intersection(warning.frame).intersection(canvas.frame)
            XCTAssertGreaterThan(viewport.height, 44)
            if lastMessage.frame.maxY <= viewport.maxY + 2 && lastMessage.frame.maxY > viewport.minY {
                reachedLastLine = true; break
            }
            // Half a viewport per gesture leaves overlapping reading coverage.
            body.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                .press(forDuration: 0.05, thenDragTo: body.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
            checkDock("warning body scroll")
            capture("warning-scroll-" + String(index + 1))
        }
        XCTAssertTrue(reachedLastLine, "The final line of the final warning must be visible after bounded real scrolling")
        XCTAssertEqual(messages.allElementsBoundByIndex.map(\.label), fullMessages, "No message is shortened or replaced")
        capture("last-warning-line-visible")
        if !large {
            let focus = app.buttons["preview.warning.focus.1"]
            wait("hittable == true", focus)
            let priorLayer = layerNumber(layer)
            focus.tap()
            wait("selected == true", focus)
            XCTAssertLessThan(layerNumber(layer), priorLayer, "The viewfinder moves to the reported layer range")
            capture("warning-focus")
        }
        let warningToggle = app.buttons["preview.warnings.toggle"]
        warningToggle.tap(); wait("value == 'Collapsed'", warningToggle, 5)
        XCTAssertTrue(body.waitForNonExistence(timeout: 5)); checkDock("warning collapsed")
        XCTAssertTrue(warningToggle.label.contains("2 warnings")); capture("warnings-collapsed")
        warningToggle.tap(); wait("value == 'Expanded'", warningToggle, 5)
        XCTAssertTrue(body.waitForExistence(timeout: 5)); checkDock("warning reopened")
        XCTAssertEqual(messages.allElementsBoundByIndex.map(\.label), fullMessages)
        XCTAssertEqual(off.value as? String, "hidden", "Warning interactions do not reset Seams")
        capture("warnings-reopened")
        #endif
    }
}
