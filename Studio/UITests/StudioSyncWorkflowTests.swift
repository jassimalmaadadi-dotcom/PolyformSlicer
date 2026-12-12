import XCTest
import UIKit

/// Isolated simulator workflow using the existing frozen-time AMS report.
/// No live transport, controller connection or printer operation is exercised.
@MainActor final class StudioSyncWorkflowTests: XCTestCase {
    private let manualPreset = "Generic PLA Silk @BBL H2C 0.4 nozzle"

    func testDownloadedA1ProjectSyncsToH2CWithOneTapAndKeepsDesignColours() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Private import fixture and synthetic printer are simulator-only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync-mixed-nozzles"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "owner-a1-sync"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let sync = app.buttons["profiles.printer.sync"]
        let offer = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Use H2C' AND hittable == true"), object: sync)
        XCTAssertEqual(XCTWaiter.wait(for: [offer], timeout: 45), .completed,
                       "Opening a different printer’s project offers Use H2C before any navigation")
        let printer = app.buttons["profiles.printer.open"]
        waitEnabled(printer)
        func record(_ name: String) {
            if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
                try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
                Thread.sleep(forTimeInterval: 1.2)
            }
            capture(name, in: app)
        }
        let imported = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (printer.value as? String ?? "").contains("A1 mini")
        }, object: printer)
        XCTAssertEqual(XCTWaiter.wait(for: [imported], timeout: 45), .completed)
        record("imported-a1-before-sync")
        waitEnabled(app.inspectorButton("profiles.printer.sync")).tap()
        let adapted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (printer.value as? String ?? "").contains("H2C")
        }, object: printer)
        XCTAssertEqual(XCTWaiter.wait(for: [adapted], timeout: 45), .completed)
        XCTAssertFalse(app.staticTexts["Which nozzle size?"].exists)
        let left = waitEnabled(app.inspectorButton("profiles.nozzle.1"))
        let right = waitEnabled(app.inspectorButton("profiles.nozzle.2"))
        XCTAssertTrue((left.value as? String ?? "").contains("0.4"))
        XCTAssertTrue((right.value as? String ?? "").contains("0.4"))
        record("imported-h2c-after-one-sync")
        #endif
    }

    func testOriginalP2SLampOpenedFromFilesOffersH2CAndUndoRestoresP2S() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated printer fixture is simulator-only.")
        #else
        guard let path = ProcessInfo.processInfo.environment["STUDIO_TEST_P2S_PROJECT"] else {
            throw XCTSkip("The import regression runner supplies the original MakerWorld lamp.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync-mixed-nozzles"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        app.open(URL(fileURLWithPath: path))

        let printer = app.buttons["profiles.printer.open"]
        let use = app.buttons["profiles.printer.sync"]
        func waitForModel(_ name: String) {
            let predicate = NSPredicate(format: "exists == YES AND value CONTAINS %@", name)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: printer)],
                                          timeout: 45), .completed)
        }
        waitForModel("P2S")
        XCTAssertEqual(waitEnabled(use).label, "Use H2C")
        capture("lamp-p2s-before-one-tap", in: app)
        use.tap()
        waitForModel("H2C")
        capture("lamp-h2c-after-one-tap", in: app)
        waitEnabled(app.buttons["undo.banner.undo"]).tap()
        waitForModel("P2S")
        XCTAssertEqual(waitEnabled(use).label, "Use H2C")
        #endif
    }

    func testDownloadedA1ProjectSyncsToActiveSingleNozzleP1SWithClosestColours() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Private import fixture and synthetic printer are simulator-only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync-active-p1s"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "owner-a1-sync"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let printer = app.inspectorButton("profiles.printer.open")
        waitEnabled(printer)
        let imported = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (printer.value as? String ?? "").contains("A1 mini")
        }, object: printer)
        XCTAssertEqual(XCTWaiter.wait(for: [imported], timeout: 45), .completed)
        waitEnabled(app.inspectorButton("profiles.printer.sync")).tap()
        let adapted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (printer.value as? String ?? "").contains("P1S")
        }, object: printer)
        XCTAssertEqual(XCTWaiter.wait(for: [adapted], timeout: 45), .completed)
        XCTAssertFalse(app.staticTexts["Which nozzle size?"].exists)
        XCTAssertFalse(app.inspectorButton("profiles.nozzle.2").exists)
        XCTAssertTrue((waitEnabled(app.inspectorButton("profiles.nozzle.1")).value as? String ?? "").contains("0.4"))
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? "imported-active-p1s-nearest-colours\n".write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
            Thread.sleep(forTimeInterval: 1.2)
        }
        capture("imported-active-p1s-nearest-colours", in: app)
        #endif
    }

    func testDeviceSyncReviewsProjectOnlyAndCancelPreservesSettingsWithoutCommands() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator Device Sync qualification only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["document.actions"])
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        let originalPreset = waitEnabled(app.inspectorButton("profiles.filament.open")).presetText
        setLayerHeight("0.24", in: app)

        waitEnabled(app.buttons["workspace.device"]).tap()
        XCTAssertTrue(app.staticTexts["device.fixture.notice"].waitForExistence(timeout: 10))
        assertDeviceSyncSentNoCommands(in: app)
        XCTAssertEqual(app.buttons["device.filaments.syncToProject"].label, "Use these filaments in the project")
        waitEnabled(app.buttons["device.filaments.syncToProject"]).tap()
        let reportedPreset = waitEnabled(app.buttons["sync.slot.0:0"]).label
        XCTAssertTrue(reportedPreset.contains("Bambu PLA Basic"))
        chooseManualPreset(in: app)
        capture("device-sync-01-project-review", in: app)
        waitEnabled(app.buttons["sync.cancel"]).tap()
        waitEnabled(app.buttons["device.filaments.syncToProject"])
        XCTAssertTrue(app.buttons["workspace.device"].isSelected, "Cancel returns to the originating Device page")
        waitEnabled(app.buttons["workspace.prepare"]).tap()
        XCTAssertEqual(waitEnabled(app.inspectorButton("profiles.filament.open")).presetText, originalPreset)
        assertLayerHeight("0.24", in: app)

        waitEnabled(app.buttons["workspace.device"]).tap()
        waitEnabled(app.buttons["device.filaments.syncToProject"]).tap()
        XCTAssertEqual(waitEnabled(app.buttons["sync.slot.0:0"]).label, reportedPreset,
                       "Cancel did not alter the loaded spool report or save its manual project mapping")
        chooseManualPreset(in: app)
        waitEnabled(app.buttons["sync.apply"]).tap()
        waitEnabled(app.buttons["device.filaments.syncToProject"])
        XCTAssertTrue(app.buttons["workspace.device"].isSelected, "Apply returns to Device without navigating or sending a printer command")

        // Reopening reads the same original physical spool after the project
        // adopted a different preset. No status query is needed by this entry.
        waitEnabled(app.buttons["device.filaments.syncToProject"]).tap()
        let afterApply = waitEnabled(app.buttons["sync.slot.0:0"]).label
        XCTAssertTrue(afterApply.contains("Bambu PLA Basic"), "The printer still reports its original spool preset")
        XCTAssertTrue(afterApply.contains("Replaces Generic PLA Silk"), "The reviewed replacement is compared with the new project preset")
        let report = syncFixtureFields(in: app)
        XCTAssertEqual(report["fixture"] as? String, "sync")
        XCTAssertEqual(report["status_requests"] as? Int, 0)
        XCTAssertEqual(report["full_reports"] as? Int, 1)
        XCTAssertEqual(report["network_client_created"] as? Bool, false)
        waitEnabled(app.buttons["sync.cancel"]).tap()
        waitEnabled(app.buttons["workspace.prepare"]).tap()
        XCTAssertTrue(waitEnabled(app.inspectorButton("profiles.filament.open")).presetText.contains("Generic PLA Silk"))
        assertLayerHeight("0.24", in: app)
        waitEnabled(app.buttons["workspace.device"]).tap()
        assertDeviceSyncSentNoCommands(in: app)
        capture("device-sync-02-project-only-result", in: app)
        #endif
    }

    func testDeviceSyncReviewsProjectOnlyAndCancelPreservesSettingsWithoutCommandsAtAccessibilityLarge() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator Accessibility Large Device Sync qualification only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        var step = "launch", capturedFailure = false
        let deadline = ProcessInfo.processInfo.systemUptime + 230
        func check(_ condition: Bool, _ message: String) throws {
            guard condition else {
                if !capturedFailure {
                    capturedFailure = true
                    capture("device-sync-ax-failure-" + step, in: app)
                }
                XCTFail(message)
                throw NSError(domain: "StudioDeviceSyncAccessibilityLarge", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
        func wait(_ element: XCUIElement, _ predicate: String = "exists == true AND enabled == true AND hittable == true",
                  timeout: TimeInterval = 10) throws {
            let remaining = min(timeout, deadline - ProcessInfo.processInfo.systemUptime)
            try check(remaining > 0, "Device Sync exceeded its bounded interaction budget at " + step)
            let condition = NSPredicate(format: predicate)
            // Already-settled controls need no polling interval. Keep the
            // identical bounded expectation for an actual UI transition.
            if condition.evaluate(with: element) { return }
            let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: condition, object: element)], timeout: remaining)
            // An exists-false expectation can succeed after the element is
            // removed. Reading its identifier merely to build a diagnostic
            // would then request a missing accessibility snapshot.
            try check(result == .completed, "Expected queried control to satisfy " + predicate + " at " + step)
        }
        func tap(_ element: XCUIElement) throws { try wait(element); element.tap() }
        func keyboardTop() -> CGFloat? {
            guard app.keyboards.firstMatch.exists else { return nil }
            var top = app.keyboards.firstMatch.frame.minY
            // XCTest's Keyboard frame excludes the native assistant strip.
            // The retained native screenshot/tree exposes this separate view.
            let assistant = app.otherElements["SystemInputAssistantView"].firstMatch
            if assistant.exists && assistant.frame.width > 0 && assistant.frame.height > 0
                && app.frame.intersects(assistant.frame) {
                top = min(top, assistant.frame.minY)
            }
            return top
        }
        func whole(_ element: XCUIElement, inside bounds: CGRect? = nil) throws {
            try wait(element)
            try check(element.frame.width > 0 && element.frame.height > 0
                && (bounds ?? app.frame).insetBy(dx: -1, dy: -1).contains(element.frame),
                "The complete control must be visible: " + element.identifier)
            if let top = keyboardTop() {
                try check(element.frame.maxY <= top,
                          "The keyboard must not obscure " + element.identifier)
            }
        }
        // These sheets expose SwiftUI List/Form as an unlabelled native
        // CollectionView. Assert the named sheet and exactly one hittable list;
        // never choose an arbitrary scroll view or an underlying hidden sheet.
        func sheetList(_ title: String) throws -> XCUIElement {
            try wait(app.navigationBars[title], "exists == true AND hittable == true")
            if app.collectionViews.allElementsBoundByIndex.filter({ $0.isHittable }).count != 1 {
                let remaining = min(10, deadline - ProcessInfo.processInfo.systemUptime)
                try check(remaining > 0, "Native list exceeded the interaction budget at " + step)
                let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    app.collectionViews.allElementsBoundByIndex.filter { $0.isHittable }.count == 1
                }, object: app)
                try check(XCTWaiter.wait(for: [ready], timeout: remaining) == .completed, "Wait for the active native list in " + title)
            }
            let lists = app.collectionViews.allElementsBoundByIndex.filter { $0.isHittable }
            try check(lists.count == 1, "Expected one active native list in " + title)
            return lists[0]
        }
        func reveal(_ target: XCUIElement, in scroll: XCUIElement, below navigation: XCUIElement? = nil,
                    above footer: XCUIElement? = nil, towardStartIfMissing: Bool = false) throws {
            try wait(scroll, "exists == true AND hittable == true")
            for _ in 0..<12 {
                try check(ProcessInfo.processInfo.systemUptime < deadline, "Scrolling exceeded the interaction budget")
                let frame = scroll.frame.intersection(app.frame)
                let top = max(frame.minY, navigation?.frame.maxY ?? frame.minY) + 2
                var bottom = min(frame.maxY, footer?.frame.minY ?? frame.maxY) - 2
                if let keyboard = keyboardTop() { bottom = min(bottom, keyboard - 2) }
                let viewport = CGRect(x: frame.minX, y: top, width: frame.width, height: bottom - top)
                try check(viewport.width > 60 && viewport.height > 60, "The actual scroll region must have usable space")
                if target.exists && target.isHittable && viewport.contains(target.frame) { return }
                if target.exists { try check(target.frame.height <= viewport.height, "The whole target must fit: " + target.identifier) }
                let delta = target.exists ? target.frame.midY - viewport.midY : viewport.height * (towardStartIfMissing ? -1 : 1)
                let startY = viewport.minY + viewport.height * (delta < 0 ? 0.28 : 0.72)
                let distance = min(viewport.height * 0.44, max(45, abs(delta)))
                let endY = startY + (delta < 0 ? distance : -distance)
                // All coordinates derive from this identified scroll region.
                // A short drag on its leading inset reveals rows without taps.
                let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: (startY - scroll.frame.minY) / scroll.frame.height))
                let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: (endY - scroll.frame.minY) / scroll.frame.height))
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            try check(false, "Could not reveal the complete target through its actual scroll region at " + step)
        }
        func openSetupTarget(_ identifier: String) throws -> XCUIElement {
            try tap(app.buttons["sidebar.toggle"])
            let nav = app.navigationBars["Print setup"]
            try wait(nav, "exists == true")
            let target = app.inspectorButton(identifier)
            try wait(target, "exists == true")
            let candidates = app.scrollViews.containing(.button, identifier: identifier).allElementsBoundByIndex
            guard let inspector = candidates.max(by: { $0.frame.height < $1.frame.height }) else {
                try check(false, "Setup must expose its actual vertical inspector"); return target
            }
            try reveal(target, in: inspector, below: nav)
            return target
        }
        // The filament row is a menu field whose value is the preset's name.
        func projectPreset() throws -> String {
            let button = try openSetupTarget("profiles.filament.open")
            let name = button.presetText
            try check(!name.isEmpty, "Read the project filament preset")
            try tap(app.navigationBars["Print setup"].buttons["Done"])
            try wait(app.navigationBars["Print setup"], "exists == false")
            try wait(app.buttons["sidebar.toggle"])
            return name
        }
        func layerHeight(set value: String? = nil) throws {
            // Process rows are inline in the Print setup inspector and apply
            // by themselves (redesign 2.2.5); no Apply step.
            try tap(app.buttons["sidebar.toggle"])
            let nav = app.navigationBars["Print setup"]
            try wait(nav, "exists == true")
            app.showInspector(.process)   // the settings rows live on the Process tab
            let field = app.textFields["settings.layer_height"]
            try reveal(field, in: app.scrollViews["sidebar"], below: nav)
            if let value {
                try tap(field)
                try wait(app.otherElements["numeric.keypad"], "exists == true")
                for character in value {
                    try tap(app.buttons["numeric.key." + (character == "." ? "decimal" : String(character))])
                }
                try check(field.value as? String == value, "The touch pad must enter exactly 0.24 once")
                try tap(app.buttons["numeric.done"])
                try wait(app.buttons["settings.presetReset.layer_height"], "exists == true", timeout: 30)
            }
            try check(field.value as? String == "0.24", "Sync must preserve the process override of 0.24 mm")
            try tap(nav.buttons["Done"])
            try wait(app.buttons["sidebar.toggle"])
        }
        let deviceScroll = app.scrollViews["device.workspace"]
        let deviceSync = app.buttons["device.filaments.syncToProject"]
        func deviceSyncReady() throws { try reveal(deviceSync, in: deviceScroll); try whole(deviceSync) }
        func controllerCounters() throws {
            let details = app.buttons["device.details.open"]
            // Printer details sits in the fixed printer bar, above the scroll region.
            try wait(details, "exists == true")
            if !details.isHittable { try reveal(details, in: deviceScroll) }
            try tap(details)
            // The earlier Mac print panel has a row in Printer details for screen tests only.
            let settings = app.buttons["device.details.printConnectionSettings"]
            try reveal(settings, in: sheetList("Printer details"), below: app.navigationBars["Printer details"])
            try tap(settings)
            let evidence = app.staticTexts["controller.presentationFixture"]
            // The fixture receipt is a fixed banner outside the controller Form.
            try wait(evidence, "exists == true")
            guard let value = evidence.value as? String, let data = value.data(using: .utf8),
                  let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                try check(false, "Expected explicit isolated controller evidence"); return
            }
            try check(fields["fixture"] as? String == "saved-connection-one-button", "Use the isolated controller fixture")
            try check(fields["network_client_created"] as? Bool == false, "No network client may be created")
            for counter in ["client_creations", "metadata_uploads", "metadata_review_creates", "preparation_submits",
                            "authorization_checks", "physical_submits", "synthetic_task_controls", "unsupported_calls"] {
                try check(fields[counter] as? Int == 0, "Device Sync must not invoke a controller operation: " + counter)
            }
            try tap(app.navigationBars["Manual computer pairing"].buttons["Done"])
            try deviceSyncReady()
        }
        let syncNav = app.navigationBars["Sync AMS filaments"]
        let row = app.buttons["sync.slot.0:0"]
        let apply = app.buttons["sync.apply"], cancel = app.buttons["sync.cancel"]
        func reviewReady() throws {
            try reveal(row, in: sheetList("Sync AMS filaments"), below: syncNav, above: apply)
            try whole(row); try whole(apply); try whole(cancel, inside: syncNav.frame)
            try check(!row.frame.intersects(apply.frame) && !row.frame.intersects(cancel.frame)
                && !apply.frame.intersects(cancel.frame), "The complete spool row, Apply and Cancel must not overlap")
            try check(apply.frame.height >= 44 && apply.frame.width >= 44, "Apply retains its complete 44-point target")
        }
        func chooseManualPreset(_ captureName: String, verifySearchDone: Bool = false) throws {
            try reviewReady(); try tap(row)
            let nav = app.navigationBars["Filament 1 preset"]
            let list = try sheetList("Filament 1 preset")
            let search = app.searchFields["Search filaments, material or vendor"]
            try tap(search); typeSearchUsingSoftwareKeyboard("Generic PLA Silk", field: search, in: app)
            try wait(app.keyboards.firstMatch, "exists == true")
            let preset = app.buttons["sync.preset." + manualPreset]
            try reveal(preset, in: list, below: nav)
            // This is keyboard-open qualification, not a hidden-keyboard fallback.
            try check(app.keyboards.firstMatch.exists, "The preset must remain reachable with the search keyboard open")
            try whole(preset)
            let exact = preset.staticTexts[manualPreset]
            try whole(exact, inside: preset.frame)
            try check(exact.label == manualPreset, "The complete exact preset identity must remain available")
            let caption = UIFont.preferredFont(forTextStyle: .caption1,
                compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityLarge))
            let bounds = (manualPreset as NSString).boundingRect(with: CGSize(width: exact.frame.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: caption], context: nil)
            try check(exact.frame.height + 2 >= ceil(bounds.height), "The full scaled preset identity must wrap without clipping")
            let chooserCancel = nav.buttons["Cancel"]
            try whole(chooserCancel, inside: nav.frame)
            try check(!preset.frame.intersects(chooserCancel.frame), "The preset result must not overlap Cancel")
            if verifySearchDone {
                let wasSelected = preset.isSelected
                let done = app.buttons["sync.search.done"]
                try whole(done, inside: nav.frame); try tap(done)
                try wait(app.keyboards.firstMatch, "exists == false")
                try check(search.value as? String == "Generic PLA Silk", "Done preserves the search query")
                try check(preset.isSelected == wasSelected, "Finishing search must not select or apply a preset")
                try tap(search)
                try wait(app.keyboards.firstMatch, "exists == true")
                try reveal(preset, in: list, below: nav)
                try whole(preset); try whole(exact, inside: preset.frame)
            }
            capture(captureName, in: app)
            try tap(preset) // One selection; no retry or corrective mutation.
            try wait(search, "exists == false")
            try wait(row, "exists == true AND label CONTAINS 'Generic PLA Silk'")
            try reviewReady()
        }

        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = ""
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        try wait(app.buttons["document.actions"], timeout: 30)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        step = "initial-project-settings"
        let originalPreset = try projectPreset()
        try layerHeight(set: "0.24")
        try tap(app.buttons["workspace.device"])
        try wait(app.staticTexts["device.fixture.notice"], "exists == true")
        try controllerCounters()
        try check(deviceSync.label == "Use these filaments in the project", "The sync action must identify the project as its destination")
        try tap(deviceSync)
        try reviewReady()
        let reportedPreset = row.label
        try check(reportedPreset.contains("Bambu PLA Basic"), "Read the fixture's physical spool preset")
        step = "cancel-review"
        try chooseManualPreset("device-sync-ax-01-search-before-cancel", verifySearchDone: true)
        capture("device-sync-ax-02-project-review-before-cancel", in: app)
        try tap(cancel)
        try deviceSyncReady()
        try check(app.buttons["workspace.device"].isSelected, "Cancel returns to the originating Device page")
        try tap(app.buttons["workspace.prepare"])
        let afterCancel = try projectPreset()
        try check(afterCancel == originalPreset, "Cancel preserves the project preset")
        try layerHeight()

        step = "apply-review"
        try tap(app.buttons["workspace.device"]); try deviceSyncReady(); try tap(deviceSync)
        try reviewReady()
        try check(row.label == reportedPreset, "Cancel did not alter the loaded spool report or save its manual project mapping")
        try chooseManualPreset("device-sync-ax-03-search-before-apply")
        capture("device-sync-ax-04-project-review-before-apply", in: app)
        try tap(apply) // Apply exactly once.
        try deviceSyncReady()
        try check(app.buttons["workspace.device"].isSelected, "Apply stays on Device without sending a printer command")
        step = "reopen-after-apply"
        try tap(deviceSync); try reviewReady()
        try check(row.label.contains("Bambu PLA Basic"), "The printer still reports its original spool preset")
        try check(row.label.contains("Replaces Generic PLA Silk"), "Compare the physical spool with the newly saved project preset")
        // Status is at the top of this same native List; reveal it if lazy rows
        // have removed it before reading its unchanged fixture evidence.
        let status = app.descendants(matching: .any)["sync.report-status"].firstMatch
        try reveal(status, in: sheetList("Sync AMS filaments"), below: syncNav, above: apply, towardStartIfMissing: true)
        let report = syncFixtureFields(in: app)
        try check(report["fixture"] as? String == "sync", "Read the isolated sync fixture")
        try check(report["status_requests"] as? Int == 0, "Device Sync does not request printer status")
        try check(report["full_reports"] as? Int == 1, "Reuse the one unchanged physical-spool report")
        try check(report["network_client_created"] as? Bool == false, "Sync creates no network client")
        try reviewReady()
        capture("device-sync-ax-05-reopened-physical-report", in: app)
        try tap(cancel)
        try tap(app.buttons["workspace.prepare"])
        let afterApply = try projectPreset()
        try check(afterApply.contains("Generic PLA Silk"), "Apply saves the selected project preset")
        try layerHeight()
        try tap(app.buttons["workspace.device"])
        step = "final-zero-operation-counters"
        try controllerCounters()
        capture("device-sync-ax-06-project-only-result", in: app)
        #endif
    }

    private func assertDeviceSyncSentNoCommands(in app: XCUIApplication) {
        waitEnabled(app.buttons["device.details.open"]).tap()
        XCTAssertTrue(app.navigationBars["Printer details"].waitForExistence(timeout: 10))
        // The earlier Mac print panel has a row in Printer details for screen tests only.
        let settings = app.buttons["device.details.printConnectionSettings"]
        let form = app.collectionViews.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 10))
        func visibleBounds() -> CGRect {
            let bounds = form.frame.intersection(app.frame)
            let top = max(bounds.minY, app.navigationBars["Printer details"].frame.maxY)
            return CGRect(x: bounds.minX, y: top, width: bounds.width, height: max(0, bounds.maxY - top))
        }
        for _ in 0..<10 {
            if settings.exists && settings.isHittable && visibleBounds().contains(settings.frame) { break }
            form.swipeUp(velocity: .slow)
        }
        waitEnabled(settings)
        XCTAssertTrue(visibleBounds().contains(settings.frame))
        settings.tap()
        let evidence = app.staticTexts["controller.presentationFixture"]
        XCTAssertTrue(evidence.waitForExistence(timeout: 10))
        guard let value = evidence.value as? String, let data = value.data(using: .utf8),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            XCTFail("Expected explicit isolated controller evidence"); return
        }
        XCTAssertEqual(fields["fixture"] as? String, "saved-connection-one-button")
        XCTAssertEqual(fields["network_client_created"] as? Bool, false)
        for counter in ["client_creations", "metadata_uploads", "metadata_review_creates", "preparation_submits",
                        "authorization_checks", "physical_submits", "synthetic_task_controls", "unsupported_calls"] {
            XCTAssertEqual(fields[counter] as? Int, 0, "Device Sync must not invoke a controller operation: " + counter)
        }
        waitEnabled(app.navigationBars["Manual computer pairing"].buttons["Done"]).tap()
        waitEnabled(app.buttons["device.filaments.syncToProject"])
    }

    func testManualAMSChoiceSurvivesRefreshCancelAndApplyPreservesProjectSettings() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["document.actions"])
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        // Verify that the requested synthetic store, rather than a saved owner
        // connection, is the source of this test's printer report.
        waitEnabled(app.buttons["workspace.device"]).tap()
        XCTAssertTrue(app.staticTexts["device.fixture.notice"].waitForExistence(timeout: 10))
        waitEnabled(app.buttons["workspace.prepare"]).tap()

        // The fixture has one physical spool. A second project filament makes
        // preservation observable instead of accepting a one-slot happy path.
        waitEnabled(app.inspectorButton("profiles.filament.add.open")).tap()
        waitEnabled(app.inspectorButton("profiles.filament.open.2"))
        let originalFirst = app.inspectorButton("profiles.filament.open").presetText
        let originalExtra = app.inspectorButton("profiles.filament.open.2").presetText
        XCTAssertEqual(originalExtra, originalFirst, "+ adds a copy of the last filament")

        setLayerHeight("0.24", in: app)

        openSync(in: app)
        XCTAssertTrue(app.buttons["sync.slot.0:0"].label.contains("Bambu PLA Basic"),
                      "The fixture initially matches Bambu PLA Basic, before the explicit manual override")
        chooseManualPreset(in: app)
        XCTAssertTrue(app.buttons["sync.slot.0:0"].label.contains("Generic PLA Silk"))
        waitEnabled(app.buttons["sync.refresh"]).tap()
        waitEnabled(app.buttons["sync.apply"])
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 1)
        XCTAssertEqual(syncFixtureFields(in: app)["full_reports"] as? Int, 2,
                       "Same-spool retention must consume a newly emitted full report")

        // Reopen the chooser and inspect the exact preset's selected trait.
        // The summary alone could still display an obsolete pending label.
        waitEnabled(app.buttons["sync.slot.0:0"]).tap()
        let retained = findManualPreset(in: app)
        XCTAssertTrue(retained.isSelected, "Refreshing the same physical spool must retain the explicit exact-name choice")
        retained.tap()
        waitEnabled(app.buttons["sync.apply"])
        capture("sync-manual-01-retained-after-refresh", in: app)
        waitEnabled(app.buttons["sync.cancel"]).tap()
        returnToPrepare(in: app)
        XCTAssertEqual(app.inspectorButton("profiles.filament.open").presetText, originalFirst,
                       "Cancel must not apply the reviewed preset")
        XCTAssertEqual(app.inspectorButton("profiles.filament.open.2").presetText, originalExtra)
        assertLayerHeight("0.24", in: app)

        openSync(in: app)
        chooseManualPreset(in: app)
        capture("sync-manual-02-ready-to-apply", in: app)
        waitEnabled(app.buttons["sync.apply"]).tap()
        returnToPrepare(in: app)
        XCTAssertFalse(app.buttons["sync.apply"].exists)
        XCTAssertTrue(app.inspectorButton("profiles.filament.open").presetText.contains("Generic PLA Silk"),
                      "Apply commits the manually reviewed preset")
        XCTAssertEqual(app.inspectorButton("profiles.filament.open.2").presetText, originalExtra,
                       "A physical report with one spool must not replace or remove the extra project filament")
        assertLayerHeight("0.24", in: app)
        capture("sync-manual-03-project-preserved-after-apply", in: app)
    }

    func testOneRefreshAdoptsDelayedInventoryAndRetainsOnlyUnchangedSpoolChoices() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync-delayed-report"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["document.actions"])
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        waitEnabled(app.buttons["workspace.device"]).tap()
        XCTAssertTrue(app.staticTexts["device.fixture.notice"].waitForExistence(timeout: 10))
        waitEnabled(app.buttons["workspace.prepare"]).tap()
        setLayerHeight("0.24", in: app)
        openSync(in: app)
        let unchanged = app.buttons["sync.slot.0:0"]
        let replaced = app.buttons["sync.slot.0:1"]
        waitEnabled(replaced)

        // A contains two Bambu PLA Basic spools. Both are deliberately overridden.
        chooseDelayedSyncPreset(manualPreset, search: "Generic PLA Silk", slot: "0:0", in: app)
        chooseDelayedSyncPreset(manualPreset, search: "Generic PLA Silk", slot: "0:1", in: app)
        XCTAssertTrue(unchanged.label.contains("Generic PLA Silk"))
        XCTAssertTrue(replaced.label.contains("Generic PLA Silk"))
        waitEnabled(app.buttons["sync.refresh"]).tap() // The only explicit refresh.

        // Either the sheet adopted B, or the live-vs-reviewed equality guard now
        // reports changed inventory. Both prove B reached the real Store reducer.
        let arrived = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            replaced.label.contains("PETG") || app.staticTexts["sync.inventory-error"].exists
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [arrived], timeout: 20), .completed)
        if app.staticTexts["sync.inventory-error"].exists {
            XCTAssertFalse(app.buttons["sync.apply"].isEnabled, "A must not apply against B")
        }
        capture("sync-delayed-01-report-arrived-apply-blocked", in: app)

        // Batch06 reproduced this failure: B reached the Store while the
        // sheet retained A. The requested full report must now be adopted.
        let adopted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "PETG"), object: replaced)
        XCTAssertEqual(XCTWaiter.wait(for: [adopted], timeout: 12), .completed,
            "One Refresh must eventually review the requested complete B report")
        XCTAssertTrue(unchanged.label.contains("Generic PLA Silk"))
        XCTAssertFalse(replaced.label.contains("Generic PLA Silk"))
        // B's spool uses the owner's own preset: desktop sync_ams_list falls back
        // to Generic PETG and says so; A's manual choice never carries over.
        XCTAssertTrue(replaced.label.contains("Generic PETG"))
        XCTAssertTrue(replaced.label.contains("doesn't have this spool's preset"), "The fallback is noted on the row")

        waitEnabled(unchanged).tap()
        let retained = findManualPreset(in: app)
        XCTAssertTrue(retained.isSelected, "The exact manual preset survives only the unchanged physical spool")
        retained.tap()
        chooseDelayedSyncPreset("Generic PETG @BBL H2C 0.4 nozzle", search: "Generic PETG", slot: "0:1", in: app)
        waitEnabled(app.buttons["sync.apply"])
        capture("sync-delayed-02-B-reviewed-after-explicit-spool-choice", in: app)
        app.buttons["sync.apply"].tap()
        returnToPrepare(in: app)
        XCTAssertTrue(app.inspectorButton("profiles.filament.open").presetText.contains("Generic PLA Silk"))
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").presetText.contains("Generic PETG"))
        assertLayerHeight("0.24", in: app)
        capture("sync-delayed-03-only-B-applied", in: app)
    }

    func testRefreshAdoptsAlreadyObservedFullReportWithoutAnotherQuery() {
        let app = launchSyncFixture("sync-report-before-refresh")
        let original = app.inspectorButton("profiles.filament.open").presetText
        openSync(in: app)
        let unchanged = app.buttons["sync.slot.0:0"]
        let replaced = app.buttons["sync.slot.0:1"]
        chooseDelayedSyncPreset(manualPreset, search: "Generic PLA Silk", slot: "0:0", in: app)
        chooseDelayedSyncPreset(manualPreset, search: "Generic PLA Silk", slot: "0:1", in: app)
        // Selecting the second A slot triggers one unsolicited synthetic B.
        // Merely observing B must not silently replace the reviewed choices.
        waitSyncFixtureField("full_reports", equals: 2, in: app)
        XCTAssertTrue(app.staticTexts["sync.inventory-error"].waitForExistence(timeout: 5))
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 0)
        XCTAssertTrue(unchanged.label.contains("Generic PLA Silk"))
        XCTAssertTrue(replaced.label.contains("Generic PLA Silk"))
        XCTAssertFalse(replaced.label.contains("PETG"))
        XCTAssertFalse(app.buttons["sync.apply"].isEnabled)
        capture("sync-already-observed-B-still-reviewing-A", in: app)

        waitEnabled(app.buttons["sync.refresh"]).tap() // One normal action; zero query.
        let adopted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "PETG"), object: replaced)
        XCTAssertEqual(XCTWaiter.wait(for: [adopted], timeout: 15), .completed)
        XCTAssertTrue(unchanged.label.contains("Generic PLA Silk"))
        XCTAssertFalse(replaced.label.contains("Generic PLA Silk"))
        XCTAssertTrue(replaced.label.contains("Generic PETG"), "The owner's custom PETG preset falls back to Generic PETG")
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 0,
                       "The fixture cannot reply to a query; only the already-observed B can pass")
        XCTAssertEqual(syncFixtureFields(in: app)["full_reports"] as? Int, 2)
        XCTAssertEqual(syncFixtureFields(in: app)["network_client_created"] as? Bool, false)
        capture("sync-already-observed-B-adopted-with-zero-query", in: app)
        waitEnabled(app.buttons["sync.cancel"]).tap()
        returnToPrepare(in: app)
        XCTAssertEqual(app.inspectorButton("profiles.filament.open").presetText, original)
    }

    func testRefreshIgnoresTemperatureAndNozzleDeltasUntilCompleteReport() {
        let app = launchSyncFixture("sync-deltas-before-report")
        openSync(in: app)
        let second = app.buttons["sync.slot.0:1"]
        waitEnabled(second)
        waitEnabled(app.buttons["sync.refresh"]).tap()
        waitSyncFixtureField("delta_reports", equals: 2, in: app)
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 1)
        XCTAssertEqual(syncFixtureFields(in: app)["full_reports"] as? Int, 1)
        XCTAssertTrue(app.staticTexts["sync.refresh-waiting"].exists,
                      "Nozzle-only inventory generation must not complete AMS refresh")
        XCTAssertFalse(app.buttons["sync.apply"].isEnabled)
        XCTAssertTrue(app.buttons["sync.cancel"].isEnabled)
        XCTAssertFalse(second.label.contains("PETG"))
        capture("sync-refresh-deltas-still-waiting", in: app)
        waitEnabled(app.buttons["sync.fixture.release"]).tap()
        let arrived = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "PETG"), object: second)
        XCTAssertEqual(XCTWaiter.wait(for: [arrived], timeout: 20), .completed)
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 1)
        XCTAssertEqual(syncFixtureFields(in: app)["full_reports"] as? Int, 2)
        XCTAssertTrue(second.label.contains("Generic PETG"), "The new custom-preset spool falls back to Generic PETG")
        capture("sync-refresh-full-report-adopted-after-deltas", in: app)
        waitEnabled(app.buttons["sync.cancel"]).tap()
    }

    func testNoRefreshResponseKeepsPreviousChoicesBlockedAndCancelAvailable() {
        let app = launchSyncFixture("sync-no-response")
        let original = app.inspectorButton("profiles.filament.open").presetText
        setLayerHeight("0.24", in: app)
        openSync(in: app)
        chooseManualPreset(in: app)
        waitEnabled(app.buttons["sync.refresh"]).tap()
        XCTAssertTrue(app.staticTexts["sync.refresh-waiting"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["sync.cancel"].isEnabled)
        XCTAssertFalse(app.buttons["sync.apply"].isEnabled)
        let failure = app.staticTexts["sync.refresh-failed"]
        XCTAssertTrue(failure.waitForExistence(timeout: 30))
        XCTAssertTrue(failure.label.contains("No update from the printer"))
        XCTAssertTrue(app.buttons["sync.slot.0:0"].label.contains("Generic PLA Silk"))
        XCTAssertFalse(app.buttons["sync.apply"].isEnabled,
                       "Fresh cached A must not become applicable after a missing response")
        waitEnabled(app.buttons["sync.refresh"])
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 1)
        XCTAssertEqual(syncFixtureFields(in: app)["full_reports"] as? Int, 1)
        capture("sync-refresh-no-response-retains-blocked-draft", in: app)
        // An explicit retry is allowed; Cancel can retire it while waiting.
        waitEnabled(app.buttons["sync.refresh"]).tap()
        XCTAssertTrue(app.staticTexts["sync.refresh-waiting"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["sync.apply"].isEnabled)
        waitEnabled(app.buttons["sync.cancel"]).tap()
        returnToPrepare(in: app)
        XCTAssertEqual(app.inspectorButton("profiles.filament.open").presetText, original)
        assertLayerHeight("0.24", in: app)
    }

    func testLimitedRefreshShowsDeferredNoticeAndKeepsApplyBlocked() {
        let app = launchSyncFixture("sync-no-response", limited: true)
        openSync(in: app)
        waitEnabled(app.buttons["sync.refresh"]).tap()
        let failure = app.staticTexts["sync.refresh-failed"]
        XCTAssertTrue(failure.waitForExistence(timeout: 10))
        XCTAssertTrue(failure.label.contains("fresh report is scheduled"))
        XCTAssertFalse(app.buttons["sync.apply"].isEnabled)
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 0)
        waitEnabled(app.buttons["sync.cancel"]).tap()
    }

    private func launchSyncFixture(_ name: String, limited: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = name
        if limited { app.launchEnvironment["STUDIO_UI_TEST_STATUS_LIMITER"] = "p1" }
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["document.actions"])
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        waitEnabled(app.buttons["workspace.device"]).tap()
        XCTAssertTrue(app.staticTexts["device.fixture.notice"].waitForExistence(timeout: 10))
        waitEnabled(app.buttons["workspace.prepare"]).tap()
        return app
    }

    private func syncFixtureFields(in app: XCUIApplication) -> [String: Any] {
        let status = app.descendants(matching: .any)["sync.report-status"].firstMatch
        guard status.exists, let value = status.value as? String,
              let data = value.data(using: .utf8),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return fields
    }
    private func waitSyncFixtureField(_ field: String, equals value: Int, in app: XCUIApplication) {
        let condition = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.syncFixtureFields(in: app)[field] as? Int == value
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [condition], timeout: 10), .completed)
    }

    private func chooseDelayedSyncPreset(_ name: String, search query: String, slot: String, in app: XCUIApplication) {
        waitEnabled(app.buttons["sync.slot." + slot]).tap()
        let search = app.searchFields["Search filaments, material or vendor"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        if search.buttons["Clear text"].exists { search.buttons["Clear text"].tap() }
        search.tap(); typeSearchUsingSoftwareKeyboard(query, field: search, in: app)
        waitEnabled(app.buttons["sync.preset." + name]).tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: search)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed,
            "Selecting a preset must dismiss its chooser before checking the review")
        waitEnabled(app.buttons["sync.slot." + slot])
    }

    /// The review sheet opens from the Device page; the sidebar's sync
    /// button applies the AMS in one tap with an Undo notice instead.
    func testA1MiniVersionOnlyShowsFourSpoolsAndAppliesInPrepare() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync-a1-mini"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["document.actions"])
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        waitEnabled(app.inspectorButton("profiles.printer.open"))
        let printer = app.inspectorButton("profiles.printer.open")
        if !(printer.value as? String ?? "").contains("A1 mini") {
            waitEnabled(app.inspectorButton("profiles.printer.sync")).tap()
            let adapted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (printer.value as? String ?? "").contains("A1 mini")
            }, object: printer)
            XCTAssertEqual(XCTWaiter.wait(for: [adapted], timeout: 20), .completed)
        }
        waitEnabled(app.buttons["workspace.device"]).tap()
        waitEnabled(app.buttons["device.filaments.syncToProject"]).tap()
        for index in 0..<4 {
            XCTAssertTrue(app.buttons["sync.slot.0:\(index)"].waitForExistence(timeout: 10))
        }
        XCTAssertTrue(app.staticTexts["Bambu Lab A1 mini"].exists)
        waitEnabled(app.buttons["sync.cancel"]).tap()
        assertDeviceSyncSentNoCommands(in: app)
        waitEnabled(app.buttons["device.filaments.syncToProject"]).tap()
        for index in 0..<4 {
            let row = waitEnabled(app.buttons["sync.slot.0:\(index)"])
            if row.label.contains("Selection required") {
                row.tap()
                let search = app.searchFields.firstMatch
                if search.waitForExistence(timeout: 5) {
                    search.tap()
                    typeSearchUsingSoftwareKeyboard("Generic PLA", field: search, in: app)
                }
                let preset = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sync.preset.Generic PLA")).firstMatch
                waitEnabled(preset).tap()
            }
        }
        waitEnabled(app.buttons["sync.apply"]).tap()
        waitEnabled(app.buttons["device.filaments.syncToProject"])
        assertDeviceSyncSentNoCommands(in: app)
        waitEnabled(app.buttons["workspace.prepare"]).tap()
        XCTAssertTrue(waitEnabled(app.inspectorButton("profiles.filament.open")).exists)
        #else
        throw XCTSkip("Synthetic A1 mini fixture is simulator-only.")
        #endif
    }

    func testCapturedA1ReviewsOnlyLoadedSlotsOnDirectAndCompanion() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        for name in ["sync-a1-capture", "sync-a1-capture-companion"] {
            let app = XCUIApplication()
            defer { app.terminate() }
            app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
            app.launchEnvironment["STUDIO_UI_TEST_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
            app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = name
            app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
            app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
            XCUIDevice.shared.orientation = .landscapeLeft
            app.launch()
            waitEnabled(app.buttons["document.actions"])
            app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
            let printer = waitEnabled(app.inspectorButton("profiles.printer.open"))
            waitEnabled(app.inspectorButton("profiles.printer.sync")).tap()
            let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let value = printer.value as? String ?? ""
                return value.contains("A1") && !value.contains("A1 mini")
            }, object: printer)
            XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 25), .completed, name)
            waitEnabled(app.buttons["workspace.device"]).tap()
            waitEnabled(app.buttons["device.filaments.syncToProject"]).tap()
            XCTAssertTrue(app.staticTexts["Bambu Lab A1"].exists)
            for (slot, material) in [(0, "PLA"), (1, "PETG")] {
                let row = waitEnabled(app.buttons["sync.slot.0:\(slot)"])
                if row.label.contains("Selection required") {
                    row.tap()
                    let search = app.searchFields.firstMatch
                    XCTAssertTrue(search.waitForExistence(timeout: 5))
                    search.tap()
                    typeSearchUsingSoftwareKeyboard("Generic " + material, field: search, in: app)
                    let candidates = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@",
                        "sync.preset.Generic " + material))
                    waitEnabled(candidates.firstMatch).tap()
                }
            }
            XCTAssertFalse(app.buttons["sync.slot.0:2"].exists)
            XCTAssertFalse(app.buttons["sync.slot.0:3"].exists)
            waitEnabled(app.buttons["sync.apply"]).tap()
            waitEnabled(app.buttons["device.filaments.syncToProject"])
            assertDeviceSyncSentNoCommands(in: app)
            waitEnabled(app.buttons["workspace.prepare"]).tap()
            XCTAssertTrue(waitEnabled(app.inspectorButton("profiles.filament.open")).exists, name)
        }
        #else
        throw XCTSkip("Captured A1 replay uses the simulator fixture transport.")
        #endif
    }

    func testCapturedP1SAllowsReadOnlyAMSReviewWithoutRawModelCode() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync-p1s-capture"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["document.actions"])
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        let printer = waitEnabled(app.inspectorButton("profiles.printer.open"))
        waitEnabled(app.inspectorButton("profiles.printer.sync")).tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (printer.value as? String ?? "").contains("P1S")
        }, object: printer)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 25), .completed)
        waitEnabled(app.buttons["workspace.device"]).tap()
        waitEnabled(app.buttons["device.filaments.syncToProject"]).tap()
        for slot in [0, 1, 3] { waitEnabled(app.buttons["sync.slot.0:\(slot)"]) }
        XCTAssertTrue(app.staticTexts["Bambu Lab P1S"].exists)
        XCTAssertFalse(app.buttons["sync.slot.0:2"].exists)
        waitEnabled(app.buttons["sync.cancel"]).tap()
        assertDeviceSyncSentNoCommands(in: app)
        #else
        throw XCTSkip("The P1S replay uses the simulator fixture transport.")
        #endif
    }

    func testP2SClearedSpoolShowsActionableSyncErrorAndKeepsPreparePreset() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync-p2s-cleared"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["document.actions"])
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        let printer = waitEnabled(app.inspectorButton("profiles.printer.open"))
        let originalPrinter = try XCTUnwrap(printer.value as? String)
        waitEnabled(app.buttons["workspace.device"]).tap()
        waitEnabled(app.buttons["device.filaments.syncToProject"]).tap()
        let notice = app.staticTexts["sync.notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertTrue(notice.label.contains("Set them on the printer"))
        XCTAssertTrue(notice.label.contains("Project filaments are kept"))
        XCTAssertFalse(app.buttons["sync.slot.0:0"].exists)
        let apply = app.buttons["sync.apply"]
        if apply.exists { XCTAssertFalse(apply.isEnabled) }
        waitEnabled(app.buttons["sync.cancel"]).tap()
        assertDeviceSyncSentNoCommands(in: app)
        waitEnabled(app.buttons["workspace.prepare"]).tap()
        XCTAssertEqual(waitEnabled(app.inspectorButton("profiles.printer.open")).value as? String, originalPrinter)
        #else
        throw XCTSkip("The P2S replay uses the simulator fixture transport.")
        #endif
    }

    func testA1MiniProjectIdentifiersWithoutProductSupportAMSLiteSync() throws {
        #if targetEnvironment(simulator)
        let app = launchSyncFixture("sync-a1-mini-projects")
        let preset = waitEnabled(app.inspectorButton("profiles.printer.open"))
        if !(preset.value as? String ?? "").contains("A1 mini") {
            // Identity is valid, but a different project preset must still block Apply.
            waitEnabled(app.buttons["workspace.device"]).tap()
            waitEnabled(app.buttons["device.filaments.syncToProject"]).tap()
            XCTAssertTrue(app.buttons["sync.slot.0:0"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Sync printer information first"))
                .firstMatch.waitForExistence(timeout: 10))
            XCTAssertFalse(app.buttons["sync.apply"].isEnabled)
            waitEnabled(app.buttons["sync.cancel"]).tap()
            waitEnabled(app.buttons["workspace.prepare"]).tap()
            waitEnabled(app.inspectorButton("profiles.printer.sync")).tap()
            let adapted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "A1 mini"), object: preset)
            XCTAssertEqual(XCTWaiter.wait(for: [adapted], timeout: 40), .completed)
        }
        openSync(in: app)
        for slot in 0..<4 {
            XCTAssertTrue(app.buttons["sync.slot.0:\(slot)"].waitForExistence(timeout: 10))
        }
        XCTAssertFalse(app.staticTexts["sync.identity.conflict"].exists)
        capture("a1-mini-two-projects-sync", in: app)
        waitEnabled(app.buttons["sync.apply"]).tap()
        XCTAssertTrue(app.buttons["sync.apply"].waitForNonExistence(timeout: 30))
        #else
        throw XCTSkip("Synthetic report is simulator-only.")
        #endif
    }

    func testA1MiniConflictingIdentityKeepsSyncBlockedWithRefresh() throws {
        #if targetEnvironment(simulator)
        let app = launchSyncFixture("sync-a1-mini-conflict")
        waitEnabled(app.buttons["workspace.device"]).tap()
        waitEnabled(app.buttons["device.filaments.syncToProject"]).tap()
        let issue = app.descendants(matching: .any)["sync.identity.conflict"].firstMatch
        XCTAssertTrue(issue.waitForExistence(timeout: 20))
        XCTAssertTrue(issue.label.contains("conflicting model information"))
        XCTAssertFalse(app.buttons["sync.apply"].isEnabled)
        XCTAssertFalse(app.buttons["sync.slot.0:0"].exists)
        capture("a1-mini-conflict-sync", in: app)
        waitEnabled(app.buttons["sync.identity.refresh"]).tap()
        XCTAssertFalse(app.buttons["sync.apply"].isEnabled)
        waitEnabled(app.buttons["sync.cancel"]).tap()
        #else
        throw XCTSkip("Synthetic report is simulator-only.")
        #endif
    }

    func testA1MiniPrintReviewWithCorroboratedProjectIdentifiers() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini-projects")
    }

    func testA1MiniPrintReviewEnablesDirectPrintAfterMatchingTheProfile() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini")
    }

    func testA1MiniPrintReviewRequiresConfirmationForAnExternalSpoolWithNoAMS() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini-external", externalSpool: true)
    }

    func testA1MiniPrintReviewStillRequiresMatchingPrinterProfile() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini", blockedBy: "This plate is set up for", adoptPrinter: false)
    }

    func testA1MiniFileOnlyConfirmationSavesWithoutStarting() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini", blockedBy: "Choose a slot for each filament", fileOnly: true)
    }

    func testA1MiniPrintReviewCanSaveLocallyWithoutStarting() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini", blockedBy: "Choose a slot for each filament", saveLocally: true)
    }

    func testA1MiniConflictingIdentityBlocksBothPrintAndFileOnly() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini-conflict", blockedBy: "conflicting model information", adoptPrinter: false, fileOnly: false)
    }

    func testH3CPrintReviewMatchesTheAMS3HAndOffersRecoveryForAChangedFeed() throws {
        try verifyRackPrintReview(model: "H3C", ams: "AMS 3H", readyFixture: "sync-h3c-rack",
                                  blockedFixture: "sync-h3c-rack-mismatch", recovery: "compatible, calibrated hotend")
    }

    func testP3CPrintReviewOffersManualLoadAndRefreshBeforeSending() throws {
        try verifyRackPrintReview(model: "P3C", ams: "AMS 3P", readyFixture: "sync-p3c-rack",
                                  blockedFixture: "sync-p3c-rack-unloaded", recovery: "Load each filament")
    }

    private func verifyRackPrintReview(model: String, ams: String, readyFixture: String,
                                       blockedFixture: String, recovery: String) throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        XCUIDevice.shared.orientation = .landscapeLeft
        for compatible in [true, false] {
            app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
            app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = compatible ? readyFixture : blockedFixture
            app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
            app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
            app.launchEnvironment["STUDIO_UI_TEST_CUBE_SIZE"] = "20"
            app.launch()
            let document = waitEnabled(app.buttons["document.actions"], timeout: 90)
            let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", "UI test cube"), object: document)
            XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 90), .completed)
            XCTAssertTrue((waitEnabled(app.inspectorButton("profiles.printer.open")).value as? String ?? "").contains(model))
            waitEnabled(app.buttons["slice.plate"], timeout: 90).tap()
            waitEnabled(app.buttons["print.plate"], timeout: 120).tap()
            let send = app.buttons["print.sheet.send"]
            XCTAssertTrue(send.waitForExistence(timeout: 20))
            if compatible {
                waitEnabled(send, timeout: 30)
                XCTAssertTrue(app.staticTexts["Ready to print"].exists)
                XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", ams)).firstMatch.exists)
                capture(model.lowercased() + "-print-ready", in: app)
                send.tap()
                XCTAssertTrue(app.staticTexts["Printing"].waitForExistence(timeout: 20))
            } else {
                XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", recovery))
                    .firstMatch.waitForExistence(timeout: 30))
                XCTAssertFalse(send.isEnabled)
                XCTAssertTrue(app.buttons["Refresh printer"].exists)
                XCTAssertTrue(waitEnabled(app.buttons["print.sheet.saveSlicedFile"]).exists)
                capture(model.lowercased() + "-print-check-feed", in: app)
            }
            app.terminate()
        }
        #else
        throw XCTSkip("Synthetic tool changer report is simulator-only.")
        #endif
    }

    private func verifyA1MiniPrintReview(fixture: String, blockedBy: String? = nil, adoptPrinter: Bool = true,
                                        fileOnly: Bool? = nil, saveLocally: Bool = false, externalSpool: Bool = false) throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = fixture
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        if fileOnly != nil { app.launchEnvironment["STUDIO_UI_TEST_FILE_TRANSFER"] = "1" }
        if blockedBy == nil {
            // Use a single-PLA model that fits the A1 mini build plate.
            app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
            app.launchEnvironment["STUDIO_UI_TEST_CUBE_SIZE"] = "20"
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let document = waitEnabled(app.buttons["document.actions"], timeout: 90)
        if blockedBy == nil {
            let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", "UI test cube"), object: document)
            XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 90), .completed)
        } else {
            document.tap()
            waitEnabled(app.buttons["Open sample project"]).tap()
        }
        if adoptPrinter {
            let profile = waitEnabled(app.inspectorButton("profiles.printer.open"))
            if !(profile.value as? String ?? "").contains("A1 mini") {
                waitEnabled(app.inspectorButton("profiles.printer.sync")).tap()
                let adopted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "A1 mini"), object: profile)
                XCTAssertEqual(XCTWaiter.wait(for: [adopted], timeout: 40), .completed)
            }
        }
        waitEnabled(app.buttons["slice.plate"], timeout: 90).tap()
        waitEnabled(app.buttons["print.plate"], timeout: 120).tap()
        let send = app.buttons["print.sheet.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 20))
        if let blockedBy {
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", blockedBy)).firstMatch
                .waitForExistence(timeout: 60))
            XCTAssertFalse(send.isEnabled)
            if fixture == "sync-a1-mini-conflict" {
                XCTAssertTrue(app.descendants(matching: .any)["print.sheet.identity.conflict"].firstMatch.exists)
                XCTAssertFalse(app.staticTexts["Ready"].exists)
                XCTAssertFalse(app.staticTexts["Ready to print"].exists)
                XCTAssertFalse(app.staticTexts["print.sheet.slots.waiting"].exists)
                XCTAssertFalse(app.staticTexts["print.report-refresh-notice"].exists)
                XCTAssertFalse(app.staticTexts["Waiting for the printer's report to match filaments to AMS slots."].exists)
                XCTAssertTrue(app.buttons["print.sheet.saveSlicedFile"].isEnabled)
                capture("a1-mini-conflict-review", in: app)
                waitEnabled(app.buttons["print.sheet.identity.refresh"]).tap()
                XCTAssertFalse(send.isEnabled)
            }
        } else {
            if externalSpool {
                XCTAssertFalse(send.isEnabled)
                let choose = waitEnabled(app.buttons["print.sheet.externalSpool"])
                choose.tap()
                let confirmation = app.alerts["Print from the external spool?"]
                XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
                confirmation.buttons["Cancel"].tap()
                XCTAssertFalse(send.isEnabled)
                waitEnabled(choose).tap()
                waitEnabled(confirmation.buttons["Filament is loaded"]).tap()
                XCTAssertTrue(app.staticTexts["print.sheet.externalSpool.selected"].exists)
                capture("a1-mini-external-spool", in: app)
            }
            waitEnabled(send, timeout: 30)
            XCTAssertTrue(app.staticTexts["Ready to print"].exists)
            capture("a1-mini-print-ready", in: app)
        }
        let file = app.buttons["print.sheet.sendFileOnly"]
        XCTAssertTrue(file.exists)
        XCTAssertFalse(app.buttons["print.sheet.connect"].exists)
        if externalSpool {
            waitEnabled(send).tap()
            XCTAssertTrue(app.staticTexts["Printing"].waitForExistence(timeout: 20))
        }
        if saveLocally {
            let export = waitEnabled(app.buttons["print.sheet.saveSlicedFile"])
            XCTAssertTrue(export.label.hasPrefix("Save sliced file"))
            export.tap()
            let save = waitEnabled(app.buttons["export.local.save"], timeout: 60)
            XCTAssertTrue(app.textFields["export.filename"].exists)
            save.tap()
            XCTAssertTrue(save.waitForNonExistence(timeout: 30))
            XCTAssertTrue(app.buttons["workspace.preview"].isSelected)
        }
        if let fileOnly {
            if fileOnly {
                waitEnabled(file).tap()
                let review = app.alerts["Send file without printing?"]
                XCTAssertTrue(review.waitForExistence(timeout: 10))
                review.buttons["Cancel"].tap()
                XCTAssertFalse(app.staticTexts["File saved"].exists)
                waitEnabled(file).tap()
                waitEnabled(review.buttons["Send file only"]).tap()
                XCTAssertTrue(app.staticTexts["File saved"].waitForExistence(timeout: 20))
                XCTAssertTrue(app.staticTexts["Saved to printer storage. It has not been started."].exists)
                XCTAssertTrue(send.exists)
                XCTAssertFalse(app.staticTexts["Printing"].exists)
            } else {
                XCTAssertFalse(file.isEnabled)
                XCTAssertFalse(app.staticTexts["File saved"].exists)
            }
        }
        #else
        throw XCTSkip("Synthetic A1 mini fixture is simulator-only.")
        #endif
    }

    private func openSync(in app: XCUIApplication) {
        waitEnabled(app.buttons["workspace.device"]).tap()
        waitEnabled(app.buttons["device.filaments.syncToProject"]).tap()
        waitEnabled(app.buttons["sync.slot.0:0"])
        waitEnabled(app.buttons["sync.apply"])
        XCTAssertFalse(app.staticTexts["sync.validation"].exists)
    }

    private func chooseManualPreset(in app: XCUIApplication) {
        waitEnabled(app.buttons["sync.slot.0:0"]).tap()
        findManualPreset(in: app).tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "Generic PLA Silk"),
                                                object: app.buttons["sync.slot.0:0"])
        let result = XCTWaiter.wait(for: [selected], timeout: 10)
        if result != .completed { capture("sync-manual-selection-did-not-return", in: app) }
        XCTAssertEqual(result, .completed, "One tap selects the row and returns to the sync review")
        waitEnabled(app.buttons["sync.apply"])
    }

    private func findManualPreset(in app: XCUIApplication) -> XCUIElement {
        let search = app.searchFields["Search filaments, material or vendor"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        if search.buttons["Clear text"].exists { search.buttons["Clear text"].tap() }
        search.tap(); typeSearchUsingSoftwareKeyboard("Generic PLA Silk", field: search, in: app)
        return waitEnabled(app.buttons["sync.preset." + manualPreset])
    }

    /// Exercise the visible search keyboard, preserving the exact query and open-keyboard coverage.
    private func typeSearchUsingSoftwareKeyboard(_ query: String, field: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(app.studioWaitForKeyboard(visible: true, timeout: 5),
                      "Preset search requires a visible software keyboard")
        guard let keyboard = app.studioVisibleKeyboard else {
            XCTFail("The search keyboard must intersect the app")
            return
        }
        for character in query {
            let label = character == " " ? "space" : String(character)
            if character.isLetter && !keyboard.keys[label].exists {
                let shift = keyboard.keys["shift"].firstMatch
                XCTAssertTrue(shift.exists && shift.isHittable, "The on-screen Shift key must be available")
                shift.tap()
            }
            let key: XCUIElement
            if character == " " {
                let space = NSPredicate(format: "label BEGINSWITH[c] 'space' OR identifier BEGINSWITH[c] 'space' OR label == ' ' OR identifier == ' '")
                key = keyboard.keys.matching(space).firstMatch
            } else {
                key = keyboard.keys[label].firstMatch
            }
            guard key.exists && key.isHittable else {
                let keyboardTree = XCTAttachment(string: keyboard.debugDescription)
                keyboardTree.name = "preset-search-keyboard"
                keyboardTree.lifetime = .keepAlways
                add(keyboardTree)
                return XCTFail("The on-screen search key for '\(label)' must be available")
            }
            key.tap()
        }
        XCTAssertEqual(field.value as? String, query, "Software keys must enter the exact existing search query once")
    }

    /// The sidebar's inline Layer height row applies by itself once the
    /// field ends (redesign 2.2.5).
    private func setLayerHeight(_ value: String, in app: XCUIApplication) {
        app.showInspector(.process)   // the settings rows live on the Process tab
        let field = app.textFields["settings.layer_height"]
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        field.tap()
        app.typeKey("a", modifierFlags: .command)
        field.typeText(value)
        waitForValue(value, in: field)
        if app.buttons["numeric.done"].exists { app.buttons["numeric.done"].tap() } else { field.typeText("\n") }
        XCTAssertTrue(app.buttons["settings.presetReset.layer_height"].waitForExistence(timeout: 30),
                      "The edit is applied and marked as changed from the preset")
    }

    /// Cancel and Apply return to Device; project checks happen on Prepare.
    private func returnToPrepare(in app: XCUIApplication) {
        waitEnabled(app.buttons["workspace.prepare"]).tap()
        waitEnabled(app.inspectorButton("profiles.filament.open"))
    }

    private func assertLayerHeight(_ value: String, in app: XCUIApplication) {
        app.showInspector(.process)
        let field = app.textFields["settings.layer_height"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        waitForValue(value, in: field)
        XCTAssertEqual(field.value as? String, value, "Sync preserves the existing process override")
    }

    private func waitForValue(_ value: String, in field: XCUIElement) {
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed,
                       "Synthetic typing must settle without a retry or corrective edit")
    }

    @discardableResult private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 30) -> XCUIElement {
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: element)
        let result = XCTWaiter.wait(for: [ready], timeout: timeout)
        if result != .completed { capture("sync-blocked-" + (element.exists ? element.identifier : "missing-control"), in: XCUIApplication()) }
        XCTAssertEqual(result, .completed)
        return element
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name; screenshot.lifetime = .keepAlways; add(screenshot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-accessibility"; tree.lifetime = .keepAlways; add(tree)
    }
}

private extension XCUIElement {
    /// The preset a sidebar filament menu shows: its spoken value (redesign
    /// `StudioMenuField`: label "Filament 1", value "<preset>, <slot>").
    var presetText: String {
        if let value = value as? String, !value.isEmpty { return value }
        return label
    }
}
