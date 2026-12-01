import XCTest
import UIKit

@MainActor final class StudioWorkflowTests: XCTestCase {
    func testThirdPartyFilamentCreationAndCancelKeepsProjectSlots() throws {
        try inspectThirdPartyFilament(appearance: "Light", inspectAMS: true)
    }

    func testThirdPartyFilamentInDarkMode() throws {
        try inspectThirdPartyFilament(appearance: "Dark", inspectAMS: false)
    }

    func testThirdPartyFilamentCreateCommitsEditedNameWithoutReturn() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator preset-library regression only")
        #else
        try inspectThirdPartyFilament(appearance: "Light", inspectAMS: false, editNameBeforeCreate: true)
        #endif
    }

    private func inspectThirdPartyFilament(appearance: String, inspectAMS: Bool, editNameBeforeCreate: Bool = false) throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = appearance
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = inspectAMS ? "filament" : ""
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        waitEnabled(app.inspectorButton("profiles.filament.manage"), timeout: 120)
        let initialName = "My eSUN PLA+"
        let createdName = editNameBeforeCreate ? "My eSUN PLA+ final draft" : initialName
        func projectSlots() -> [String] {
            app.buttons.matching(NSPredicate(format:
                "identifier == 'profiles.filament.open' OR identifier BEGINSWITH 'profiles.filament.open.'"))
                .allElementsBoundByIndex.filter { $0.exists }.map {
                    $0.identifier + " | " + ($0.value as? String ?? "")
                }.sorted()
        }
        let originalSlots = editNameBeforeCreate ? projectSlots() : []
        if editNameBeforeCreate { XCTAssertFalse(originalSlots.isEmpty) }
        app.inspectorButton("profiles.filament.manage").tap()
        app.buttons["profiles.filament.addDifferent"].tap()
        let vendor = app.buttons["profiles.filament.vendor"]
        XCTAssertTrue(vendor.waitForExistence(timeout: 20))
        XCTAssertEqual(vendor.value as? String, "All vendors", "New slot must not hide other brands")
        XCTAssertEqual(app.buttons["profiles.filament.type"].value as? String, "All materials")
        XCTAssertFalse(app.buttons["profiles.apply"].isEnabled)
        app.buttons["profiles.filament.create"].tap()
        let name = app.textFields["filament.create.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["filament.create.confirm"].isEnabled)
        name.tap(); name.typeText(initialName)
        let startingPreset = app.buttons["filament.create.base"]
        var previousGeometry: [CGRect]?
        var matchingGeometrySamples = 0
        let keyboardAndRowReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard name.exists, name.value as? String == initialName,
                  name.debugDescription.contains("Keyboard Focused"),
                  startingPreset.exists, startingPreset.isEnabled, startingPreset.isHittable else {
                previousGeometry = nil; matchingGeometrySamples = 0
                return false
            }
            let rowFrame = startingPreset.frame
            guard !rowFrame.isEmpty, app.frame.contains(rowFrame) else {
                previousGeometry = nil; matchingGeometrySamples = 0
                return false
            }
            // Native focus can remain valid without a software keyboard in
            // XCTest. Include its presence/frame only when actually exposed.
            var geometry = [rowFrame]
            let keyboard = app.keyboards.firstMatch
            if keyboard.exists {
                let keyboardFrame = keyboard.frame
                guard keyboard.keys.firstMatch.exists, !keyboardFrame.isEmpty,
                      keyboardFrame.intersects(app.frame), rowFrame.maxY <= keyboardFrame.minY else {
                    previousGeometry = nil; matchingGeometrySamples = 0
                    return false
                }
                geometry.append(keyboardFrame)
            }
            // A visibility change also changes this sample's element count,
            // so showing/hiding the keyboard restarts the stability check.
            matchingGeometrySamples = previousGeometry == geometry ? matchingGeometrySamples + 1 : 1
            previousGeometry = geometry
            return matchingGeometrySamples >= 2
        }, object: nil)
        let readyForInitialNavigation = XCTWaiter.wait(for: [keyboardAndRowReady], timeout: 10)
        if readyForInitialNavigation != .completed {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = "third-party-initial-navigation-not-ready-" + appearance
            image.lifetime = .keepAlways; add(image)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "third-party-initial-navigation-not-ready-tree-" + appearance
            tree.lifetime = .keepAlways; add(tree)
        }
        XCTAssertEqual(readyForInitialNavigation, .completed,
                       "The focused complete name and whole Starting preset row must be stable before one tap")
        XCTAssertEqual(name.value as? String, initialName, "Initial typing preserves the complete name")
        startingPreset.tap()
        let baseSearch = app.textFields["filament.create.search"]
        XCTAssertTrue(baseSearch.waitForExistence(timeout: 10))
        baseSearch.tap(); baseSearch.typeText("Generic PLA")
        let base = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'filament.create.base.' AND label == 'Generic PLA'")).firstMatch
        XCTAssertTrue(base.waitForExistence(timeout: 10))
        screenshot("third-party-starting-presets-" + appearance)
        base.tap()
        waitEnabled(app.buttons["filament.create.confirm"])
        screenshot("third-party-create-" + appearance)
        if editNameBeforeCreate {
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5),
                          "Returning from Starting preset must not revive the name keyboard")
            name.tap()
            let nameEditorFocused = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                name.exists && name.debugDescription.contains("Keyboard Focused")
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [nameEditorFocused], timeout: 5), .completed,
                           "The native name editor owns focus before replacing its draft")
            app.typeKey("a", modifierFlags: .command)
            name.typeText(createdName)
            // Tap Create directly: no Return, Done, value-settling wait or
            // screenshot delay between the final edit and this boundary.
        }
        app.buttons["filament.create.confirm"].tap()
        XCTAssertTrue(name.waitForNonExistence(timeout: 30))
        waitEnabled(app.buttons["profiles.apply"])
        XCTAssertTrue(app.staticTexts["profiles.filament.current"].label.contains(createdName))
        if editNameBeforeCreate {
            XCTAssertEqual(app.staticTexts["profiles.filament.current"].value as? String, createdName,
                           "Create stores the full newly edited name, not its earlier form value or a prefix")
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5),
                          "The completed name editor releases its software keyboard")
        }
        screenshot("third-party-created-pending-" + appearance)
        app.buttons["profiles.cancel"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.inspectorButton("profiles.filament.open.2").exists, "Cancel never appends the pending slot")
        if editNameBeforeCreate {
            XCTAssertEqual(projectSlots(), originalSlots,
                           "Cancelling the browser preserves every project slot identity and preset value")
        }
        // The explicitly created library preset remains available after Cancel.
        app.inspectorButton("profiles.filament.open").tap()
        XCTAssertTrue(app.buttons[createdName].waitForExistence(timeout: 10))
        if editNameBeforeCreate { XCTAssertEqual(app.buttons[createdName].label, createdName) }
        app.buttons[createdName].tap()
        waitEnabled(app.inspectorButton("profiles.filament.open"))
        XCTAssertTrue((app.inspectorButton("profiles.filament.open").value as? String ?? "").contains(createdName))
        if editNameBeforeCreate {
            // The row reads the preset's name in full, then how it matches the printer's slots.
            let spoken = app.inspectorButton("profiles.filament.open").value as? String ?? ""
            XCTAssertTrue(spoken == createdName || spoken.hasPrefix(createdName + ", "), spoken)
            XCTAssertFalse(spoken.dropFirst(createdName.count).contains(createdName),
                           "The H2C slot exposes the exact full preset name once; its nozzle side lives in the grouping row")
            XCTAssertEqual(projectSlots().count, originalSlots.count,
                           "The later explicit library selection changes a preset without adding a slot")
        }
        screenshot("third-party-applied-" + appearance)
        if inspectAMS {
            app.buttons["workspace.device"].tap()
            let slot = app.buttons["device.filaments.slot.A3"]
            for _ in 0..<6 where !slot.isHittable { app.scrollViews.firstMatch.swipeUp(velocity: .slow) }
            XCTAssertTrue(slot.waitForExistence(timeout: 10))
            slot.tap()
            let picker = app.buttons["filament.slot.preset"]
            waitEnabled(picker)
            screenshot("third-party-ams-editor")
            picker.tap()
            let search = app.searchFields["Search filaments"]
            XCTAssertTrue(search.waitForExistence(timeout: 10))
            search.tap(); search.typeText("eSUN")
            let generic = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'filament.slot.preset.'")).firstMatch
            XCTAssertTrue(generic.waitForExistence(timeout: 10))
            XCTAssertTrue(generic.label.contains(createdName), generic.label)
            XCTAssertTrue(generic.label.contains("Printer uses Generic PLA"), generic.label)
            screenshot("third-party-ams-search")
            // Selection is a draft only. No Save, load or hardware command.
            generic.tap()
            XCTAssertTrue(picker.waitForExistence(timeout: 10))
            screenshot("third-party-ams-selected")
        }
    }

    /// Redesign review of Device with the simulated monitoring fixture (no printer).
    func testRedesignDeviceCapture() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator design capture only.")
        #else
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "monitoring"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 60))
        app.buttons["workspace.device"].tap(); sleep(3)
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = "05-device-monitoring"; a.lifetime = .keepAlways; add(a)
        app.swipeUp(); sleep(1)
        let b = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); b.name = "06-device-scrolled"; b.lifetime = .keepAlways; add(b)
        #endif
    }

    /// Redesign review: sample project in Prepare (selected), then a fresh slice in Preview, then Device.
    /// Simulator interaction script for CPU profiling: after loading the sample
    /// project it waits 20 s (time to attach the profiler), then scrolls the
    /// sidebar, orbits / zooms the 3D view and switches tabs for about 40 s.
    func testInteractionScrollProfile() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator profiling only.")
        #else
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = ""
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        func ready(_ e: XCUIElement, _ t: TimeInterval = 120) -> Bool {
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: e)], timeout: t) == .completed
        }
        XCTAssertTrue(ready(app.buttons["document.actions"]))
        sleep(2)
        app.buttons["document.actions"].tap()
        let sample = app.buttons["Open sample project"]
        XCTAssertTrue(sample.waitForExistence(timeout: 5)); sample.tap()
        XCTAssertTrue(ready(app.buttons["slice.plate"]))
        sleep(20)  // attach window for the profiler
        let window = app.windows.firstMatch
        func point(_ x: Double, _ y: Double) -> XCUICoordinate { window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
        func drag(_ from: (Double, Double), _ to: (Double, Double)) {
            point(from.0, from.1).press(forDuration: 0.05, thenDragTo: point(to.0, to.1), withVelocity: .default, thenHoldForDuration: 0)
        }
        for _ in 0..<6 { drag((0.12, 0.85), (0.12, 0.25)); drag((0.12, 0.25), (0.12, 0.85)) }
        for _ in 0..<6 { drag((0.55, 0.55), (0.80, 0.45)); drag((0.80, 0.45), (0.55, 0.60)) }
        app.pinch(withScale: 1.6, velocity: 2); app.pinch(withScale: 0.6, velocity: -2)
        let preview = app.buttons["workspace.preview"], prepare = app.buttons["workspace.prepare"]
        for _ in 0..<3 { if preview.exists && preview.isEnabled { preview.tap(); sleep(1) }; if prepare.exists { prepare.tap(); sleep(1) } }
        for _ in 0..<4 { drag((0.12, 0.85), (0.12, 0.25)); drag((0.12, 0.25), (0.12, 0.85)) }
        #endif
    }

    func testRedesignScreensCapture() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator design capture only.")
        #else
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = ""
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
        }
        func ready(_ e: XCUIElement, _ t: TimeInterval = 120) -> Bool {
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: e)], timeout: t) == .completed
        }
        XCTAssertTrue(ready(app.buttons["document.actions"]))
        sleep(3)
        app.buttons["document.actions"].tap()
        let sample = app.buttons["Open sample project"]
        XCTAssertTrue(sample.waitForExistence(timeout: 5))
        shot("00-document-menu")
        sample.tap()
        XCTAssertTrue(ready(app.buttons["slice.plate"]))
        sleep(2); shot("01-prepare-loaded")
        func dismissMenu() { app.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.62)).tap(); sleep(1) }
        if ready(app.inspectorButton("profiles.filament.open"), 20) {
            app.inspectorButton("profiles.filament.open").tap(); sleep(1); shot("01b-filament-menu")
            let vendor = app.buttons["Bambu Lab"]
            if vendor.waitForExistence(timeout: 3) { vendor.tap(); sleep(1); shot("01c-filament-vendor") }
            dismissMenu()
        }
        if ready(app.inspectorButton("profiles.process.open"), 20) {
            app.inspectorButton("profiles.process.open").tap(); sleep(1); shot("01d-process-menu"); dismissMenu()
        }
        if ready(app.inspectorButton("profiles.printer.open"), 20) {
            app.inspectorButton("profiles.printer.open").tap(); sleep(1); shot("01e-printer-menu"); dismissMenu()
        }
        let object = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'")).firstMatch
        if object.waitForExistence(timeout: 10) { object.tap(); sleep(1) }
        shot("02-prepare-selected")
        // Plate tools: add a cube from the Objects section, open its menu, arrange.
        let addMenu = app.descendants(matching: .any)["objects.add"]
        if addMenu.waitForExistence(timeout: 5) {
            addMenu.tap(); sleep(1); shot("02b-add-menu")
            let cube = app.buttons["Cube"]
            if cube.waitForExistence(timeout: 3) { cube.tap() }
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: app.buttons["slice.plate"])], timeout: 60)
            sleep(2); shot("02c-cube-added")
        }
        let menu = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'object.menu.'")).firstMatch
        if menu.waitForExistence(timeout: 5) { menu.tap(); sleep(1); shot("02d-object-menu"); dismissMenu() }
        let arrange = app.buttons["tool.arrange"]
        if arrange.waitForExistence(timeout: 5) && arrange.isEnabled {
            arrange.tap()
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: app.buttons["slice.plate"])], timeout: 60)
            sleep(2); shot("02e-arranged")
        }
        // The sample's own variable layer heights need a prime tower that a
        // plain cube can't share; remove it again with the toolbar's Delete.
        let delete = app.buttons["tool.delete"]
        if delete.waitForExistence(timeout: 5) && delete.isEnabled {
            delete.tap()
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: app.buttons["slice.plate"])], timeout: 60)
            sleep(1); shot("02f-cube-deleted")
        }
        app.buttons["slice.plate"].tap()
        let layer = app.descendants(matching: .any)["preview.layer"]
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: layer)], timeout: 300)
        sleep(2); shot("03-preview")
        app.buttons["workspace.device"].tap(); sleep(2); shot("04-device")
        // Connection settings moved into the Device page's ⋯ menu.
        let deviceMore = app.buttons["device.more"]
        if deviceMore.waitForExistence(timeout: 5) { deviceMore.tap(); sleep(1) }
        let connectionSettings = app.buttons["device.connection.settings"].exists
            ? app.buttons["device.connection.settings"] : app.buttons["Connection settings"]
        if connectionSettings.waitForExistence(timeout: 5) {
            connectionSettings.tap(); sleep(2); shot("04b-connection")
            if app.buttons["connection.page.done"].exists { app.buttons["connection.page.done"].tap(); sleep(1) }
            if app.buttons["Close"].exists { app.buttons["Close"].tap(); sleep(1) }
        }
        app.buttons["workspace.prepare"].tap(); sleep(2)
        let more = app.descendants(matching: .any)["selection.more"]
        if more.waitForExistence(timeout: 5) && more.isEnabled {
            more.tap(); sleep(1)
            let exact = app.buttons["selection.exact"]
            if exact.waitForExistence(timeout: 3) {
                exact.tap(); sleep(2); shot("05-move-sheet")
                if app.buttons["Cancel"].exists { app.buttons["Cancel"].tap(); sleep(1) }
            } else { dismissMenu() }
        }
        let print = app.buttons["print.plate"]
        if print.waitForExistence(timeout: 5) && print.isEnabled {
            print.tap(); sleep(4); shot("06-print-sheet")
        }
        #endif
    }

    /// The Device tab while a print gets ready: current activity, the planned
    /// preparation steps and the filament feeding each nozzle (test printer).
    func testDevicePreparingCapture() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator design capture only.")
        #else
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "preparing"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
        }
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        sleep(2)
        app.buttons["workspace.device"].tap(); sleep(3)
        shot("30-device-preparing")
        let texts = app.staticTexts.allElementsBoundByIndex.prefix(200).map(\.label).joined(separator: " | ")
        let note = XCTAttachment(string: texts); note.name = "30-texts"; note.lifetime = .keepAlways; add(note)
        XCTAssertTrue(texts.contains("Auto bed leveling"), "Current activity is shown")
        app.swipeUp(); sleep(1); shot("31-device-preparing-lower")
        // The slot tiles sit below the job and its steps; read them after scrolling.
        let lower = app.staticTexts.allElementsBoundByIndex.prefix(200).map(\.label).joined(separator: " | ")
        XCTAssertTrue(texts.contains("A1") || lower.contains("A1"), "The filament feeding a nozzle is shown")
        #endif
    }

    /// The Device tab's connection sheet (no printer: shows the empty form and help).
    func testConnectionSheetCapture() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator design capture only.")
        #else
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
        }
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        sleep(2)
        app.buttons["workspace.device"].tap(); sleep(2)
        // Connection settings moved into the Device page's ⋯ menu.
        let deviceMore = app.buttons["device.more"]
        if deviceMore.waitForExistence(timeout: 10) { deviceMore.tap(); sleep(1) }
        let byID = app.buttons["device.connection.settings"]
        let byLabel = app.buttons["Connection settings"]
        let note = XCTAttachment(string: app.buttons.allElementsBoundByIndex.prefix(60).map { "\($0.identifier)=\($0.label)" }.joined(separator: "\n"))
        note.name = "device-buttons"; note.lifetime = .keepAlways; add(note)
        let button = byID.exists ? byID : byLabel
        XCTAssertTrue(button.waitForExistence(timeout: 10), "Connection settings button")
        button.tap(); sleep(2)
        // ⋯ › Connection settings opens Connection; the printer's fields are on its Manual tab.
        let manual = app.segmentedControls.buttons["Manual"]
        if manual.waitForExistence(timeout: 5), !manual.isSelected { manual.tap(); sleep(1) }
        shot("20-connection-empty")
        let host = app.textFields["device.host"]
        if host.waitForExistence(timeout: 5) {
            host.tap(); host.typeText("192.168.1.")
            sleep(1); shot("21-connection-typing")
        }
        #endif
    }

    /// Direct manipulation on the Prepare canvas: drag the selected object to
    /// move it, then use the resize and rotate handles. Each drag is applied
    /// by the engine and shows up in the object bar's typed values.
    func testCanvasDragMoveResizeRotate() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator canvas journey.")
        #else
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = ""
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        func shot(_ name: String) {
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
        }
        func idle(_ timeout: TimeInterval = 60) {
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"),
                                                               object: app.buttons["slice.plate"])], timeout: timeout)
            sleep(1)
        }
        func value(_ identifier: String) -> Double? {
            let field = app.descendants(matching: .any)[identifier]
            guard field.exists, let text = field.value as? String else { return nil }
            let number = text.split(separator: " ").first.map(String.init)?.replacingOccurrences(of: ",", with: "") ?? ""
            return Double(number)
        }
        func changes(_ identifier: String, from old: Double?, _ timeout: TimeInterval = 20) -> Double? {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if let new = value(identifier), let old, abs(new - old) > 0.05 { return new }
                usleep(250_000)
            }
            return value(identifier)
        }
        func at(_ point: CGPoint) -> XCUICoordinate {
            app.windows.firstMatch.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
        }
        let actions = app.buttons["document.actions"]
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                                                           object: actions)], timeout: 180)
        sleep(2)
        // Menu items don't carry custom identifiers on current iPadOS; use the title.
        let sample = app.buttons["Open sample project"]
        // One tap must open the project menu (no retry): a lost first tap is a bug.
        actions.tap()
        XCTAssertTrue(sample.waitForExistence(timeout: 8), "The project menu opens on the first tap")
        sample.tap()
        idle(120)
        // Object rows live in the sidebar's Objects scope now; select on the canvas.
        selectObject(in: app); sleep(1)
        shot("10-selected-with-handles")

        // Owner, 10 Nov 2026: a selected object carries no buttons. The
        // toolbar's Scale tool shows the resize handle; Rotate has its rings.
        let outline = app.descendants(matching: .any)["canvas.selection.bounds"]
        let resize = app.descendants(matching: .any)["canvas.knob.resize"]
        XCTAssertTrue(outline.waitForExistence(timeout: 10), "The selection is outlined")
        XCTAssertFalse(resize.exists, "No resize button on a selected object")
        XCTAssertFalse(app.descendants(matching: .any)["canvas.knob.rotate"].exists, "No rotate button on a selected object")

        // Move: drag from the middle of the object.
        let x0 = value("selection.x")
        let middle = at(CGPoint(x: outline.frame.midX, y: outline.frame.midY))
        middle.press(forDuration: 0.1, thenDragTo: middle.withOffset(CGVector(dx: 160, dy: 0)),
                     withVelocity: .slow, thenHoldForDuration: 0.2)
        let x1 = changes("selection.x", from: x0)
        XCTAssertNotNil(x1)
        if let x0, let x1 { XCTAssertGreaterThan(abs(x1 - x0), 1, "Dragging the object moved it") }
        idle(); shot("11-moved")

        // Resize: the Scale tool shows the corner handle; drag it outwards.
        // The object bar's values are read outside the tool modes.
        let s0 = value("selection.scale")
        app.buttons["tool.scale"].tap()
        XCTAssertTrue(resize.waitForExistence(timeout: 10), "The Scale tool shows the resize handle")
        let grip = at(CGPoint(x: resize.frame.midX, y: resize.frame.midY))
        grip.press(forDuration: 0.1, thenDragTo: grip.withOffset(CGVector(dx: 60, dy: -60)), withVelocity: .slow, thenHoldForDuration: 0.2)
        app.buttons["mode.done"].tap()
        let s1 = changes("selection.scale", from: s0)
        XCTAssertNotNil(s1)
        if let s0, let s1 { XCTAssertGreaterThan(s1, s0, "Dragging the resize handle outwards enlarged it") }
        idle(); shot("12-resized")

        // Rotate: the Rotate tool's upright ring, dragged along the ring.
        let r0 = value("selection.rotation")
        app.buttons["tool.rotate"].tap()
        let ring = app.descendants(matching: .any)["canvas.knob.rotate.z"]
        XCTAssertTrue(ring.waitForExistence(timeout: 10), "The Rotate tool shows its rings")
        let tangent = (ring.value as? String ?? "").split(separator: "|").compactMap { Double($0) }
        XCTAssertEqual(tangent.count, 2, "The ring reports the direction it turns in")
        let knob = at(CGPoint(x: ring.frame.midX, y: ring.frame.midY))
        if tangent.count == 2 {
            knob.press(forDuration: 0.1, thenDragTo: knob.withOffset(CGVector(dx: tangent[0] * 60, dy: tangent[1] * 60)),
                       withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        app.buttons["mode.done"].tap()
        let r1 = changes("selection.rotation", from: r0)
        XCTAssertNotNil(r1)
        if let r0, let r1 { XCTAssertGreaterThan(abs(r1 - r0), 0.5, "Dragging the rotate ring rotated it") }
        idle(); shot("13-rotated")

        // A value typed in the object bar.
        let xField = app.textFields["selection.x"]
        if xField.waitForExistence(timeout: 5) {
            xField.tap(); sleep(1)
            xField.typeText("100\n")
            let typed = changes("selection.x", from: x1 == 100 ? -1 : x1)
            XCTAssertEqual(typed ?? 0, 100, accuracy: 0.1, "Typing X moved the object")
            idle(); shot("14-typed-x")
        }

        // Process scope: the object list, then back to Global.
        let objectsScope = app.buttons["inspector.tab.objects"]
        if objectsScope.waitForExistence(timeout: 5) {
            objectsScope.tap(); sleep(2); shot("15-objects-scope")
            app.buttons["inspector.tab.process"].tap(); sleep(1)
        }
        #endif
    }

    /// One native recovery journey: save a real settings edit, relaunch the
    /// same isolated project, inspect its exact profiles, then slice it again.
    func testNativeSampleSettingsAndExactProfilesRecoverBeforeFreshSlice() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator project continuity only; no physical iPad or printer acceptance.")
        #else
        continueAfterFailure = false
        let session = UUID()
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = session.uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = ""
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        waitEnabled(app.buttons["document.actions"])
        app.buttons["document.actions"].tap()
        // Menu items expose their labels, not identifiers, on this runtime.
        app.buttons["Open sample project"].tap()
        waitEnabled(app.buttons["slice.plate"])
        let expectedTitle = "painted-two-material-bridge"
        waitDocumentState(expectedTitle + ", Saved on this iPad", in: app)

        func exactProfiles() throws -> (printer: String, filaments: [String]) {
            openProfileSheet("profiles.printer.open", item: "Select or remove printers…", in: app)
            waitEnabled(app.buttons["profiles.apply"])
            let printerRow = app.descendants(matching: .any).matching(identifier: "profiles.printer.current").firstMatch
            XCTAssertTrue(printerRow.waitForExistence(timeout: 10))
            let printer = try XCTUnwrap(printerRow.value as? String)
            XCTAssertFalse(printer.isEmpty, "Read the exact printer identity, not only its display alias")
            app.buttons["profiles.section.filament"].tap()
            let slots = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profiles.filament.slot."))
            XCTAssertEqual(slots.count, 2, "The bundled sample has two distinct ordered project filament slots")
            var filaments: [String] = []
            for number in 1...2 {
                let slot = app.buttons["profiles.filament.slot.\(number)"]
                XCTAssertTrue(slot.isHittable)
                slot.tap()
                XCTAssertTrue(slot.isSelected)
                let current = app.staticTexts["profiles.filament.current"]
                XCTAssertTrue(current.waitForExistence(timeout: 10))
                let identity = try XCTUnwrap(current.value as? String)
                XCTAssertFalse(identity.isEmpty, "Every slot retains an exact preset identity")
                filaments.append(identity)
            }
            app.buttons["Cancel"].tap() // Inspection creates no profile transaction.
            XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))
            return (printer, filaments)
        }
        let originalProfiles = try exactProfiles()
        waitEnabled(app.inspectorButton("process.options"))
        app.openAllSettingsSearch()
        let height = app.textFields["settings.layer_height"]
        XCTAssertTrue(height.waitForExistence(timeout: 10))
        let originalText = try XCTUnwrap(height.value as? String)
        let originalHeight = try XCTUnwrap(Double(originalText))
        let changedHeight = originalHeight == 0.18 ? "0.16" : "0.18"
        height.tap()
        XCTAssertTrue(app.buttons["numeric.key.0"].waitForExistence(timeout: 10))
        // This is the already qualified native touch-pad replacement path;
        // no synthetic keyboard shortcut or hardware-keyboard prerequisite.
        for character in changedHeight {
            let key = character == "." ? "decimal" : String(character)
            app.buttons["numeric.key." + key].tap()
        }
        XCTAssertEqual(height.value as? String, changedHeight)
        app.buttons["numeric.done"].tap()
        waitForDraftStatus("1 change", in: app)
        applySettings(in: app)
        XCTAssertEqual(height.value as? String, changedHeight)
        app.buttons["settings.close"].tap()
        XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 10))
        // Recovery is saved on this iPad; the edit isn't in Files yet.
        waitDocumentState("Not saved to Files", in: app)
        screenshot("continuity-01-saved-before-relaunch")

        // Reuse this exact launch environment and UUID. Do not reopen the sample:
        // the second launch must restore the saved project from its own root.
        app.terminate()
        XCTAssertEqual(app.launchEnvironment["STUDIO_UI_TEST_SESSION"], session.uuidString)
        app.launch()
        waitEnabled(app.buttons["document.actions"])
        // The Project menu speaks "<title>, <state>": the title comes from
        // recovery, and recovery remembers the edit was never saved to Files.
        waitDocumentState(expectedTitle + ", Not saved to Files", in: app)
        let restoredProfiles = try exactProfiles()
        XCTAssertEqual(restoredProfiles.printer, originalProfiles.printer,
                       "Relaunch keeps the exact printer preset")
        XCTAssertEqual(restoredProfiles.filaments, originalProfiles.filaments,
                       "Relaunch keeps both exact filament preset IDs in project slot order")
        waitEnabled(app.inspectorButton("process.options"))
        app.openAllSettingsSearch()
        XCTAssertTrue(height.waitForExistence(timeout: 10))
        XCTAssertEqual(height.value as? String, changedHeight,
                       "Relaunch reads the committed layer height, not the sample default")
        waitForDraftStatus("No changes", in: app)
        screenshot("continuity-02-recovered-native-setting")
        app.buttons["settings.close"].tap()
        XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 10))
        waitEnabled(app.buttons["slice.plate"])
        app.buttons["slice.plate"].tap() // One fresh local native slice after recovery.
        let layer = app.descendants(matching: .any)["preview.layer"]
        XCTAssertTrue(layer.waitForExistence(timeout: 180), "The recovered native project must produce a fresh preview")
        waitSelected("preview", in: app)
        XCTAssertTrue(layer.isHittable)
        let beforeLayer = try XCTUnwrap(layer.value as? String)
        waitEnabled(app.buttons["Previous layer"])
        app.buttons["Previous layer"].tap()
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", beforeLayer), object: layer)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed,
                       "The fresh recovered slice exposes interactive native layer preview")
        screenshot("continuity-03-recovered-project-fresh-preview")
        let evidence: [String: Any] = ["isolated_session": session.uuidString,
            "project_title": expectedTitle, "exact_printer_before": originalProfiles.printer,
            "exact_printer_after": restoredProfiles.printer,
            "ordered_filaments_before": originalProfiles.filaments,
            "ordered_filaments_after": restoredProfiles.filaments,
            "layer_height_before": originalText, "layer_height_saved_and_recovered": changedHeight,
            "preview_before_step": beforeLayer, "preview_after_step": layer.value as? String ?? "",
            "test_action_scope": "Bundled sample, native settings Apply, same-UUID relaunch, exact profile inspection, one local slice and layer step. No Files provider, controller or printer action."]
        let receipt = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]), uniformTypeIdentifier: "public.json")
        receipt.name = "native-project-relaunch-continuity"; receipt.lifetime = .keepAlways; add(receipt)
        #endif
    }

    func testWorkspaceAndSetupRowsAcceptEdgeTouchesWithFullSizeTargets() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "sync"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        waitEnabled(app.buttons["workspace.prepare"])
        func edgeTap(_ id: String, lower: Bool = false) {
            let target = app.inspectorButton(id)
            XCTAssertTrue(target.waitForExistence(timeout: 10), id)
            XCTAssertTrue(target.isHittable, id)
            XCTAssertGreaterThanOrEqual(target.frame.height, 43.5, id + " retains a 44-point target")
            XCTAssertGreaterThanOrEqual(target.frame.width, 44, id)
            target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: lower ? 0.94 : 0.06)).tap()
        }
        edgeTap("workspace.preview"); waitSelected("preview", in: app)
        edgeTap("workspace.device", lower: true); waitSelected("device", in: app)
        XCTAssertFalse(app.buttons["controller.open"].exists, "Only the deliberate connection entry remains")
        edgeTap("workspace.prepare"); waitSelected("prepare", in: app)
        // The nozzle tile and plate row are menus (calm spec: one tile per
        // nozzle holds diameter and flow). An edge touch opens the menu;
        // "Nozzle setup…" opens the printer chooser.
        edgeTap("profiles.nozzle.1", lower: true)
        let setup = app.buttons["Nozzle setup…"]
        XCTAssertTrue(setup.waitForExistence(timeout: 10), "An edge touch opens the nozzle menu")
        setup.tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForExistence(timeout: 10))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))
        let plate = app.inspectorButton("profiles.plate.open")
        let currentPlate = try XCTUnwrap(plate.value as? String)
        edgeTap("profiles.plate.open", lower: true)
        let plateChoice = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@",
                                                           currentPlate, "profiles.plate.open")).firstMatch
        XCTAssertTrue(plateChoice.waitForExistence(timeout: 10), "An edge touch opens the plate menu at its current plate")
        // Close the menu without choosing: tap the empty middle of the top bar.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.055)).tap()
        XCTAssertTrue(plateChoice.waitForNonExistence(timeout: 5))
        // Sync is one tap (owner feedback 2026-10-20): an edge touch syncs and
        // answers with the Undo banner, a short result, a nozzle-size choice,
        // or (with no printer) how to connect. No sheet opens.
        edgeTap("profiles.printer.sync")
        let answered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count > 0"),
                                                 object: app.descendants(matching: .any).matching(
                                                    NSPredicate(format: "identifier IN %@ OR identifier BEGINSWITH 'sync.nozzle.'",
                                                                ["sync.result", "sync.connect", "undo.banner"])))
        XCTAssertEqual(XCTWaiter.wait(for: [answered], timeout: 10), .completed, "An edge touch runs Sync")
        screenshot("workspace-setup-full-targets")
    }

    private func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
            sleep(2)
        }
    }
    private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 90) {
        let predicate = NSPredicate(format: "exists == true AND enabled == true")
        expectation(for: predicate, evaluatedWith: element)
        waitForExpectations(timeout: timeout)
    }
    /// B's sidebar: the printer, process and filament entries are menus; their
    /// "…" items open the full profile chooser (menu items expose labels only).
    private func openProfileSheet(_ menuID: String, item: String, in app: XCUIApplication,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let menu = app.inspectorButton(menuID)
        waitEnabled(menu)
        menu.tap()
        let entry = app.buttons[item].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10), menuID + " offers " + item, file: file, line: line)
        entry.tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForExistence(timeout: 15), item + " opens the profile chooser",
                      file: file, line: line)
    }
    /// A `StudioSegmented` extruder segment: buttons `<picker>.<index>` labelled with the extruder title.
    private func extruderSegment(_ picker: String, _ title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@", picker + ".", title)).firstMatch
    }
    /// Filament settings… is in the filament row's menu (calm rows have no
    /// per-row settings button); found by identifier or, as a menu item, label.
    private func openFilamentSettings(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let row = app.inspectorButton("profiles.filament.open")
        waitEnabled(row)
        row.tap()
        let item = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
                                                    "settings.filament.open", "Filament settings…")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 10), "The filament menu offers Filament settings…", file: file, line: line)
        item.tap()
    }
    /// The Project menu (`document.actions`) speaks "<title>, <state>" as its value.
    private func waitDocumentState(_ text: String, in app: XCUIApplication, timeout: TimeInterval = 30,
                                   file: StaticString = #filePath, line: UInt = #line) {
        let menu = app.buttons["document.actions"]
        let predicate = NSPredicate(format: "value CONTAINS %@", text)
        let outcome = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: menu)], timeout: timeout)
        XCTAssertEqual(outcome, .completed, "Project menu value \(String(describing: menu.value)) should contain \(text)",
                       file: file, line: line)
    }
    /// Counts the object rows (`project.object.*`) in the sidebar's Objects scope.
    private func waitObjectCount(_ count: Int, in app: XCUIApplication,
                                 file: StaticString = #filePath, line: UInt = #line) {
        let scope = app.buttons["inspector.tab.objects"]
        if scope.waitForExistence(timeout: 10) { scope.tap() }
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'"))
        let counted = NSPredicate { _, _ in rows.count == count }
        let outcome = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: counted, object: nil)], timeout: 30)
        XCTAssertEqual(outcome, .completed, "Expected \(count) object rows, found \(rows.count)", file: file, line: line)
    }
    /// Selects an object so the selected-object bar and transform tools show.
    /// The numeric Position & size sheet: the object bar's … > Exact position & size…
    /// (the toolbar's Move / Rotate / Scale are canvas tools now), on `tool`'s tab.
    private func openExactSheet(in app: XCUIApplication, tool: String? = nil) {
        selectObject(in: app)
        let more = app.descendants(matching: .any)["selection.more"]
        waitEnabled(more); more.tap()
        let exact = app.buttons["Exact position & size…"]
        if !exact.waitForExistence(timeout: 5) { app.buttons["selection.exact"].tap() } else { exact.tap() }
        // The tool row is the app's light-pill segments: a container of labelled buttons.
        let tools = app.descendants(matching: .any)["transform.tool"]
        XCTAssertTrue(tools.waitForExistence(timeout: 10), "Position & size opens")
        if let tool { tools.buttons.matching(NSPredicate(format: "label == %@", tool)).firstMatch.tap() }
    }
    private func selectObject(in app: XCUIApplication) {
        if app.descendants(matching: .any)["selection.bar"].exists { return }
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'")).firstMatch
        if row.waitForExistence(timeout: 3) && row.isHittable {
            row.tap()
        } else {
            app.descendants(matching: .any)["canvas"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(app.descendants(matching: .any)["selection.bar"].waitForExistence(timeout: 10),
                      "Selecting an object shows its bar")
    }
    private func waitSelected(_ workspace: String, in app: XCUIApplication) {
        expectation(for: NSPredicate(format: "selected == true"),
                    evaluatedWith: app.buttons["workspace." + workspace])
        waitForExpectations(timeout: 5)
    }
    /// B's design keeps every scope in the one centred sheet (the sidebar copy
    /// is hidden while it is open), so a scope change or Review errors must
    /// leave exactly one settings panel, still centred.
    private func waitForSingleSettingsPanel(in app: XCUIApplication) {
        let panels = app.otherElements.matching(identifier: "settings.panel")
        let single = NSPredicate { _, _ in panels.count == 1 }
        expectation(for: single, evaluatedWith: app)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(panels.count, 1, "Scope transitions expose exactly one settings panel\n" + app.debugDescription)
        XCTAssertEqual(panels.element(boundBy: 0).frame.midX, app.frame.midX, accuracy: 8,
                       "Review errors stays in the centred settings sheet")
    }
    @discardableResult private func assertNumericGeometry(_ key: String, in app: XCUIApplication,
                                                          height: CGFloat? = nil,
                                                          file: StaticString = #filePath, line: UInt = #line) -> CGRect {
        let fields = app.textFields.matching(identifier: "settings." + key)
        let controls = app.otherElements.matching(identifier: "settings.value." + key)
        XCTAssertEqual(fields.count, 1, "Each setting has exactly one numeric input: " + key, file: file, line: line)
        XCTAssertEqual(controls.count, 1, "Each numeric input has exactly one value-and-unit control: " + key, file: file, line: line)
        let field = fields.element(boundBy: 0)
        let control = controls.element(boundBy: 0)
        let fieldFrame = field.frame
        let controlFrame = control.frame
        XCTAssertGreaterThanOrEqual(fieldFrame.width, 44, "Numeric inputs retain a 44-point touch target", file: file, line: line)
        XCTAssertGreaterThanOrEqual(fieldFrame.height, 44, "Numeric inputs retain a 44-point touch target", file: file, line: line)
        XCTAssertTrue(controlFrame.insetBy(dx: -1, dy: -1).contains(fieldFrame),
                      "The complete numeric input stays inside its value control", file: file, line: line)
        if let height {
            XCTAssertEqual(fieldFrame.height, height, accuracy: 1,
                           "Revert and validation messages must not stretch numeric inputs", file: file, line: line)
            // B's value box: the container also holds the error line under the
            // box and the steppers' 48 pt hit areas, so measure the box through
            // its steppers, which share the box's centre and never grow.
            for suffix in [".decrease", ".increase"] {
                let stepper = app.buttons["settings." + key + suffix].frame
                XCTAssertEqual(stepper.midY, fieldFrame.midY, accuracy: 1,
                               "Revert and validation messages must not stretch the value box", file: file, line: line)
                XCTAssertLessThanOrEqual(stepper.height, 48.5,
                                         "Revert and validation messages must not stretch the value box", file: file, line: line)
            }
        }
        let font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedDigitSystemFont(ofSize: 15, weight: .regular))
        let textWidth = ceil(((field.value as? String ?? "") as NSString).size(withAttributes: [.font: font]).width)
        XCTAssertGreaterThanOrEqual(fieldFrame.width + 1, textWidth,
                                    "The complete numeric value fits at the standard readable font size: " + key
                                    + " field \(fieldFrame) control \(controlFrame) value \(field.value as? String ?? "")", file: file, line: line)
        // B's value box (StudioValueField): the unit is drawn inside the box and
        // spoken in the field's hint, so it is not a separate element. Its
        // − / + steppers are, and must not cover the number.
        for suffix in [".decrease", ".increase"] {
            let stepper = app.buttons["settings." + key + suffix]
            XCTAssertTrue(stepper.exists, "The value box has its stepper: " + key + suffix, file: file, line: line)
            XCTAssertGreaterThanOrEqual(stepper.frame.height, 44, key + suffix, file: file, line: line)
            XCTAssertGreaterThanOrEqual(stepper.frame.width, 44, key + suffix, file: file, line: line)
            XCTAssertFalse(stepper.frame.insetBy(dx: 6, dy: 6).intersects(fieldFrame.insetBy(dx: 6, dy: 6)),
                           "The stepper does not cover the number: " + key + suffix, file: file, line: line)
        }
        return fieldFrame
    }
    private func assertPairedTemperatureGeometry(in app: XCUIApplication,
                                                file: StaticString = #filePath, line: UInt = #line) {
        let rows = app.otherElements.matching(identifier:
            "settings.desktop-row.filament.filament.nozzle_temperature_initial_layer+nozzle_temperature")
        XCTAssertEqual(rows.count, 1, "Both temperature cells belong to exactly one Nozzle row", file: file, line: line)
        let row = rows.element(boundBy: 0)
        let heading = row.buttons["settings.label.nozzle_temperature_initial_layer"]
        var controls: [CGRect] = []
        for (key, title) in [("nozzle_temperature_initial_layer", "Initial layer"), ("nozzle_temperature", "Other layers")] {
            let sublabels = row.staticTexts.matching(identifier: "settings.sublabel." + key)
            XCTAssertEqual(sublabels.count, 1, "Every paired temperature has its own readable sublabel", file: file, line: line)
            let sublabel = sublabels.element(boundBy: 0)
            XCTAssertEqual(sublabel.label, title, file: file, line: line)
            let font = UIFont.preferredFont(forTextStyle: .caption1)
            let titleWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
            XCTAssertGreaterThanOrEqual(sublabel.frame.width + 1, titleWidth,
                                        "Paired sublabels have room for complete words", file: file, line: line)
            XCTAssertLessThanOrEqual(sublabel.frame.height, ceil(font.lineHeight) + 1,
                                     "Paired sublabels must not wrap into narrow fragments", file: file, line: line)
            let control = row.otherElements["settings.value." + key]
            XCTAssertTrue(row.frame.insetBy(dx: -1, dy: -1).contains(control.frame),
                          "Paired value controls stay within their shared row", file: file, line: line)
            XCTAssertTrue(row.frame.insetBy(dx: -1, dy: -1).contains(sublabel.frame),
                          "Paired sublabels stay within their shared row", file: file, line: line)
            XCTAssertLessThanOrEqual(sublabel.frame.maxY, control.frame.minY,
                                     "Each sublabel stays above its own value control", file: file, line: line)
            XCTAssertFalse(heading.frame.intersects(control.frame), "The Nozzle label does not overlap either value control", file: file, line: line)
            XCTAssertFalse(heading.frame.intersects(sublabel.frame), "The Nozzle label does not overlap either sublabel", file: file, line: line)
            controls.append(control.frame)
        }
        XCTAssertFalse(controls[0].intersects(controls[1]), "Paired value controls must not overlap", file: file, line: line)
        XCTAssertEqual(controls[0].minY, controls[1].minY, accuracy: 1,
                       "Paired value controls keep the same baseline", file: file, line: line)
        XCTAssertLessThan(controls[0].maxX, controls[1].minX,
                          "Initial layer precedes Other layers with space between the controls", file: file, line: line)
    }
    private func chooseScope(_ scope: String, in app: XCUIApplication) {
        waitEnabled(app.buttons["settings.scope"])
        app.buttons["settings.scope"].tap()
        let option = app.buttons["settings.scope." + scope]
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
        XCTAssertTrue(app.buttons["settings.scope"].waitForExistence(timeout: 10))
    }
    private func choosePage(_ page: String, in container: XCUIElement) {
        let button = container.buttons["settings.page." + page]
        let tabs = container.scrollViews["settings.pages"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        for _ in 0..<6 {
            if button.isHittable { break }
            if button.frame.midX < tabs.frame.minX { tabs.swipeRight() }
            else { tabs.swipeLeft() }
        }
        XCTAssertTrue(button.isHittable, "Desktop page can be reached: " + page)
        button.tap()
        expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: button)
        waitForExpectations(timeout: 5)
    }
    @discardableResult private func chooseProcessPage(for key: String, in app: XCUIApplication) -> String {
        let page = ["layer_height": "quality", "initial_layer_print_height": "quality",
                    "wall_loops": "strength", "sparse_infill_density": "strength", "sparse_infill_pattern": "strength",
                    "enable_support": "support", "support_type": "support", "brim_type": "others"][key]!
        choosePage("process." + page, in: app)
        return page
    }
    private func launchSettings(loadSample: Bool = false, hardwareKeyboard: Bool = true,
                                keyboardPolicy: String? = "disconnected", focusTrace: Bool = false,
                                settleSearch: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        if focusTrace { app.launchEnvironment["STUDIO_UI_TEST_FOCUS_TRACE"] = "1" }
        // Deterministic simulator policy coverage is separate from physical
        // Magic Keyboard attachment and the automatic keypress-routing case.
        if let keyboardPolicy { app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = keyboardPolicy }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.buttons["document.actions"])
        // Prime XCTest's shortcut delivery; this does not prove an accessory
        // is attached, and does not override the explicit test policy above.
        if hardwareKeyboard { app.typeKey("1", modifierFlags: .command) }
        if loadSample {
            waitEnabled(app.buttons["document.actions"])
            app.buttons["document.actions"].tap()
            app.buttons["Open sample project"].tap()
            waitEnabled(app.buttons["Slice plate"].firstMatch)
            waitDocumentState("Saved on this iPad", in: app)
            app.buttons["Camera and navigation"].tap()
            app.buttons["Fit model"].tap()
        }
        waitEnabled(app.buttons["process.options"])
        app.openAllSettingsSearch()
        XCTAssertTrue(app.textFields["settings.layer_height"].waitForExistence(timeout: 10))
        if settleSearch { settleSearchFocus(in: app) }
        return app
    }
    private func reveal(_ field: XCUIElement, in container: XCUIElement) {
        // Lazy rows may not exist until scrolled into view. Resolving identifier
        // before checking existence fails before this helper can reveal them.
        if field.exists && field.identifier == "settings.search" {
            XCTAssertTrue(field.isHittable, "Search stays above the scrolling settings\n" + container.debugDescription)
            return
        }
        let scroll = container.scrollViews["settings.scroll"]
        for _ in 0..<16 {
            if field.exists && scroll.frame.insetBy(dx: 0, dy: 4).contains(CGPoint(x: field.frame.midX, y: field.frame.midY)) {
                XCTAssertTrue(field.isHittable,
                              "Visible setting is not hittable: \(field.identifier), field \(field.frame), scroll \(scroll.frame)\n" + container.debugDescription)
                return
            }
            // A full swipe can leap over a row in the shorter popup viewport,
            // then leap back forever. Drag only part of the viewport, aiming
            // the known row toward its center and avoiding numeric controls.
            let viewport = scroll.frame
            let delta = field.exists ? field.frame.midY - viewport.midY : viewport.height * 0.4
            let distance = min(viewport.height * 0.4, max(40, abs(delta)))
            let startY: CGFloat = delta < 0 ? 0.3 : 0.7
            let endY = startY + (delta < 0 ? distance : -distance) / viewport.height
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: startY))
            let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: endY))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        let identifier = field.exists ? field.identifier : "<not instantiated>"
        XCTFail("Setting could not be brought into view: " + identifier + "\n" + container.debugDescription)
    }
    private func replace(_ field: XCUIElement, with value: String, in app: XCUIApplication, within container: XCUIElement? = nil) {
        reveal(field, in: container ?? app)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        // A tap can place the caret at the start or middle of a value. Use the
        // same Select All shortcut as a Magic Keyboard before replacing it.
        app.typeKey("a", modifierFlags: .command)
        field.typeText(value)
        waitForEditedValue(value, in: field)
        if app.buttons["numeric.done"].exists { app.buttons["numeric.done"].tap() }
        XCTAssertEqual(field.value as? String, value, "Ending editing must preserve the complete replacement")
    }
    private func waitForEditedValue(_ value: String, in field: XCUIElement,
                                    file: StaticString = #filePath, line: UInt = #line) {
        // XCTest can return from synthetic typing before accessibility reflects
        // the final key. Observe completion without retyping or repairing input.
        let immediate = field.value as? String
        if immediate != value {
            let started = Date()
            let completion = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: field)
            let outcome = XCTWaiter.wait(for: [completion], timeout: 3)
            let receipt = XCTAttachment(string: "field=\(field.identifier)\nexpected_length=\(value.count)\nimmediate_length=\(immediate?.count ?? -1)\nsettled=\(outcome == .completed)\nelapsed_seconds=\(Date().timeIntervalSince(started))")
            receipt.name = "synthetic-typing-settlement"; receipt.lifetime = .keepAlways; add(receipt)
            XCTAssertEqual(outcome, .completed, "Typing must deliver the complete value without retry", file: file, line: line)
        }
        XCTAssertEqual(field.value as? String, value, file: file, line: line)
    }
    private func search(_ query: String, in app: XCUIApplication, within container: XCUIElement? = nil) {
        let field = (container ?? app).textFields["settings.search"]
        replace(field, with: query, in: app, within: container)
        field.typeText("\n")
    }
    private func waitForDraftStatus(_ value: String, in container: XCUIElement) {
        let status = container.staticTexts["settings.draft-status"]
        expectation(for: NSPredicate(format: "exists == true AND label == %@", value), evaluatedWith: status)
        waitForExpectations(timeout: 30)
    }
    private func applySettings(in app: XCUIApplication) {
        let apply = app.buttons["settings.apply"]
        waitEnabled(apply)
        XCTAssertTrue(apply.isHittable, "Apply remains reachable while a value field is focused")
        apply.tap()
        waitForDraftStatus("No changes", in: app)
        XCTAssertTrue(app.buttons["settings.close"].exists, "Applying keeps the grouped settings panel open")
        XCTAssertFalse(apply.isEnabled)
    }
    private func reopenSettings(in app: XCUIApplication, closeFirst: Bool = true) {
        if closeFirst && app.buttons["settings.close"].exists {
            app.buttons["settings.close"].tap()
            XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 10))
        }
        waitEnabled(app.buttons["process.options"])
        app.openAllSettingsSearch()
        XCTAssertTrue(app.textFields["settings.layer_height"].waitForExistence(timeout: 10))
        settleSearchFocus(in: app)
    }
    /// `settings.open` is Search settings: the sheet opens with its search field
    /// focused (spec 2.2.4). Tests that start from the sheet at rest end that
    /// editing the way a touch user would: tap a value, then Done.
    private func settleSearchFocus(in app: XCUIApplication) {
        guard app.keyboards.firstMatch.waitForExistence(timeout: 2) else { return }
        let field = app.textFields["settings.layer_height"]
        field.tap()
        let done = app.buttons["numeric.done"]
        // With the touch pad the field ends on Done; with a (simulated) hardware
        // keyboard there is no pad, and Return ends editing the same way.
        if done.waitForExistence(timeout: 3) { done.tap() } else { app.typeKey(XCUIKeyboardKey.return, modifierFlags: []) }
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "No software keyboard is left open")
        XCTAssertTrue(app.otherElements["numeric.keypad"].waitForNonExistence(timeout: 5))
    }
    func testTouchNumberPadEditsWithoutAlphabetKeyboard() throws {
        continueAfterFailure = false
        let app = launchSettings(loadSample: true, hardwareKeyboard: false)
        let field = app.textFields["settings.layer_height"]
        let viewport = app.otherElements["3D build plate"]
        XCTAssertTrue(viewport.exists)
        let viewportBefore = viewport.frame
        let panelBefore = app.buttons["settings.apply"].frame
        field.tap()
        XCTAssertTrue(app.buttons["numeric.key.0"].waitForExistence(timeout: 10))
        XCTAssertLessThan(app.buttons["numeric.key.0"].frame.width, 130)
        XCTAssertEqual(app.buttons["settings.apply"].frame.minY, panelBefore.minY, accuracy: 2,
                       "The floating pad must not reserve a bottom keyboard area")
        XCTAssertEqual(viewport.frame, viewportBefore)
        XCTAssertFalse(app.keys["q"].exists, "A numeric setting must not open the alphabet keyboard")
        let valueControl = app.otherElements["settings.value.layer_height"]
        let pad = app.otherElements["numeric.keypad"]
        XCTAssertTrue(valueControl.exists, "The full value-and-unit control has an accessibility container\n" + app.debugDescription)
        XCTAssertTrue(pad.exists, "The floating keypad has an accessibility container\n" + app.debugDescription)
        XCTAssertFalse(valueControl.frame.intersects(pad.frame), "The pad must leave the full value-and-unit control visible")
        screenshot("11-touch-number-pad")
        for key in ["0", "decimal", "1", "8"] { app.buttons["numeric.key." + key].tap() }
        XCTAssertEqual(field.value as? String, "0.18")
        XCTAssertTrue(app.buttons["numeric.done"].exists)
        app.buttons["numeric.done"].tap()
        waitForDraftStatus("1 change", in: app)
        applySettings(in: app)
        XCTAssertEqual(field.value as? String, "0.18")

        field.tap()
        XCTAssertTrue(app.buttons["numeric.done"].waitForExistence(timeout: 5))
        let next = app.textFields["settings.initial_layer_print_height"]
        next.tap()
        XCTAssertTrue(app.buttons["numeric.key.0"].waitForExistence(timeout: 5))
        for key in ["0", "decimal", "2", "4"] { app.buttons["numeric.key." + key].tap() }
        XCTAssertEqual(next.value as? String, "0.24")
        XCTAssertEqual(field.value as? String, "0.18", "Switching fields changes only the new draft")
        let scroll = app.scrollViews["settings.scroll"]
        // Drag on the label side, outside the floating pad.
        scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.8))
            .press(forDuration: 0.05, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.3)))
        XCTAssertTrue(app.buttons["numeric.done"].waitForNonExistence(timeout: 5),
                      "Scrolling dismisses a keypad whose field is moving away")
        waitForDraftStatus("1 change", in: app)
        app.buttons["settings.discard"].tap()
        waitForDraftStatus("No changes", in: app)
        reveal(field, in: app)
        field.tap()
        XCTAssertTrue(app.buttons["numeric.done"].waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeRight
        XCTAssertTrue(app.buttons["numeric.done"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["numeric.done"].isHittable)
        XCTAssertTrue(app.buttons["numeric.key.0"].isHittable)
        XCTAssertEqual(field.value as? String, "0.18")
        app.buttons["settings.close"].tap()
        XCTAssertTrue(app.buttons["numeric.done"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 5))
    }
    func testHardwareKeypressSuppressesFloatingPadDuringNumericEditing() throws {
        continueAfterFailure = false
        // Starts by focusing the value itself, from the focused search field.
        let app = launchSettings(hardwareKeyboard: false, keyboardPolicy: nil, settleSearch: false)
        let field = app.textFields["settings.layer_height"]
        field.tap()
        // Automatic policy may already see a connected keyboard. Either way,
        // a real key event must suppress the touch pad without dropping focus.
        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(app.otherElements["numeric.keypad"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["numeric.key.0"].exists)
        field.typeText("0.18")
        XCTAssertEqual(field.value as? String, "0.18")
        XCTAssertFalse(app.otherElements["numeric.keypad"].exists)
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        waitForDraftStatus("1 change", in: app)
        applySettings(in: app)
        XCTAssertEqual(field.value as? String, "0.18")
    }
    func testSignedNumbersAndPercentModePersist() throws {
        continueAfterFailure = false
        let app = launchSettings()
        search("xy_hole_compensation", in: app)
        let compensation = app.textFields["settings.xy_hole_compensation"]
        replace(compensation, with: "0.1", in: app)
        compensation.tap()
        XCTAssertTrue(app.buttons["numeric.sign"].waitForExistence(timeout: 10))
        app.buttons["numeric.sign"].tap()
        XCTAssertEqual(compensation.value as? String, "-0.1")
        app.buttons["numeric.done"].tap()
        applySettings(in: app)
        XCTAssertEqual(compensation.value as? String, "-0.1")

        search("sparse_infill_anchor", in: app)
        let anchor = app.textFields["settings.sparse_infill_anchor"]
        let mode = app.buttons["settings.mode.sparse_infill_anchor"]
        mode.tap()
        app.buttons["mm"].tap()
        replace(anchor, with: "5", in: app)
        applySettings(in: app)
        mode.tap()
        app.buttons["%"].tap()
        XCTAssertEqual(anchor.value as? String, "5", "Changing units preserves the numeric portion")
        applySettings(in: app)
        reopenSettings(in: app)
        search("sparse_infill_anchor", in: app)
        XCTAssertEqual(anchor.value as? String, "5")
        XCTAssertEqual(mode.value as? String, "%")
        screenshot("12-numeric-percentage-mode")
    }
    func testChangingNumericModeDoesNotRepairMalformedDraft() throws {
        continueAfterFailure = false
        let app = launchSettings()
        search("sparse_infill_anchor", in: app)
        let anchor = app.textFields["settings.sparse_infill_anchor"]
        let mode = app.buttons["settings.mode.sparse_infill_anchor"]
        mode.tap(); app.buttons["%"].tap()
        replace(anchor, with: "5%%", in: app)
        let error = app.staticTexts["settings.error.sparse_infill_anchor"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
        mode.tap(); app.buttons["mm"].tap()
        XCTAssertTrue(error.waitForExistence(timeout: 5),
                      "Changing units must not silently repair malformed numeric input")
        XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
        XCTAssertTrue((anchor.value as? String)?.contains("%") == true)
        screenshot("12-numeric-invalid-mode-keeps-draft")
        app.buttons["settings.reset.sparse_infill_anchor"].tap()
        waitForDraftStatus("No changes", in: app)
    }

    func testReadOnlyPrinterUnitsAndAreaDetailsDoNotChangeDraft() throws {
        continueAfterFailure = false
        let app = launchSettings()
        chooseScope("printer", in: app)
        let expectedArea = "0x0,325x0,325x320,0x320#25x0,330x0,330x320,25x320"
        for index in 0...1 {
            choosePage("printer.extruder.\(index)", in: app)
            var originalValues: [String: String] = [:]
            for (key, unit) in [("nozzle_diameter", "mm"), ("nozzle_volume", "mm³"), ("extruder_printable_height", "mm")] {
                let identifier = "settings.readonly.\(key).\(index)"
                let value = app.staticTexts[identifier]
                reveal(value, in: app)
                let spokenValue = try XCTUnwrap(value.value as? String)
                XCTAssertTrue(spokenValue.hasSuffix(" " + unit), spokenValue)
                XCTAssertNotNil(Double(String(spokenValue.dropLast(unit.count + 1))),
                                "The unit supplements an unchanged scalar value")
                if key == "nozzle_diameter" { XCTAssertEqual(spokenValue, "0.4 mm") }
                XCTAssertFalse(app.buttons[identifier].exists, "Scalar profile values remain read-only information")
                originalValues[identifier] = spokenValue
            }
            let details = app.buttons["settings.readonly.extruder_printable_area"]
            reveal(details, in: app)
            XCTAssertEqual(details.value as? String, "Collapsed")
            details.tap()
            let raw = app.staticTexts["settings.readonly.raw.extruder_printable_area"]
            screenshot("readonly-printer-area-after-open-extruder-\(index)")
            XCTAssertTrue(raw.waitForExistence(timeout: 5))
            XCTAssertEqual(details.value as? String, "Expanded")
            reveal(raw, in: app)
            XCTAssertEqual(raw.value as? String, expectedArea,
                           "Read-only details preserve the complete existing profile serialization")
            XCTAssertFalse(app.keyboards.firstMatch.exists)
            XCTAssertFalse(app.otherElements["numeric.keypad"].exists)
            XCTAssertFalse(app.buttons["settings.complex.extruder_printable_area"].exists)
            XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
            waitForDraftStatus("No changes", in: app)
            screenshot("readonly-printer-area-details-extruder-\(index)")
            reveal(details, in: app)
            details.tap()
            XCTAssertTrue(raw.waitForNonExistence(timeout: 5))
            XCTAssertEqual(details.value as? String, "Collapsed")
            for (identifier, expected) in originalValues {
                let value = app.staticTexts[identifier]
                reveal(value, in: app)
                XCTAssertEqual(value.value as? String, expected,
                               "Opening and closing details cannot change a resolved extruder value")
            }
        }
        screenshot("readonly-printer-units-and-area-details")
    }

    func testProfileManagedSettingsCannotOpenEditor() throws {
        continueAfterFailure = false
        let app = launchSettings()
        chooseScope("all", in: app)
        for key in ["printer_settings_id", "print_settings_id", "filament_settings_id", "nozzle_diameter", "filament_map"] {
            search(key, in: app)
            // The default H2C exposes one protected diameter per physical
            // extruder. Other profile-owned fields remain whole values.
            let controls = key == "nozzle_diameter" ? [key + ".0", key + ".1"] : [key]
            for control in controls {
                let lockedValue = app.staticTexts["settings.readonly." + control]
                XCTAssertTrue(lockedValue.waitForExistence(timeout: 10), control + "\n" + app.debugDescription)
                XCTAssertFalse(app.buttons["settings.readonly." + control].exists, "Profile-managed value is readable information, not an action: " + control)
                let reason = "Profile-managed. Use Print setup to change profiles or nozzle assignments."
                let spokenValue = lockedValue.value as? String ?? ""
                if key == "nozzle_diameter" { XCTAssertEqual(spokenValue, "0.4 mm", "The indexed diameter retains its value and metadata unit") }
                else { XCTAssertFalse(spokenValue.isEmpty, "The locked field still exposes its displayed value: " + control) }
                XCTAssertNotEqual(spokenValue, reason, "The lock reason is a hint, not the field value")
                lockedValue.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                let editable = app.descendants(matching: .any).matching(NSPredicate(
                    format: "identifier == %@ OR identifier BEGINSWITH %@", "settings." + key, "settings." + key + "."))
                XCTAssertEqual(editable.count, 0, "Neither whole nor indexed profile-managed values open an editor: " + key)
                XCTAssertFalse(app.buttons["settings.complex." + key].exists)
                XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
                waitForDraftStatus("No changes", in: app)
                if app.popovers.firstMatch.exists {
                    // A tap beside the narrow read-only value may open its
                    // adjacent About help; it must never become an editor.
                    app.buttons["settings.search.focus"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                    XCTAssertTrue(app.popovers.firstMatch.waitForNonExistence(timeout: 5))
                }
            }
        }
        screenshot("08-profile-managed-setting")
        search("layer_height", in: app)
        replace(app.textFields["settings.layer_height"], with: "0.18", in: app)
        applySettings(in: app)
        XCTAssertEqual(app.textFields["settings.layer_height"].value as? String, "0.18")
        reopenSettings(in: app)
        XCTAssertEqual(app.textFields["settings.layer_height"].value as? String, "0.18")
    }
    func testFilamentSlotsKeepIndependentValuesAcrossScopesAndRecovery() throws {
        continueAfterFailure = false
        let app = launchSettings(loadSample: true)
        let layer = app.textFields["settings.layer_height"]
        let originalLayer = layer.value as? String
        replace(layer, with: "0.18", in: app)
        chooseScope("filament", in: app)
        let temperature = app.textFields["settings.nozzle_temperature"]
        reveal(temperature, in: app)
        XCTAssertTrue(temperature.waitForExistence(timeout: 10))
        let originalTemperature = temperature.value as? String
        replace(temperature, with: "211", in: app)

        func chooseMaterial(_ number: Int) {
            app.buttons["settings.material"].tap()
            let option = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(number) · ")).firstMatch
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.tap()
        }
        chooseMaterial(2)
        XCTAssertNotEqual(temperature.value as? String, "211", "Changing filament 1 must not alter filament 2")
        replace(temperature, with: "231", in: app)
        chooseMaterial(1)
        XCTAssertEqual(temperature.value as? String, "211")
        chooseScope("process", in: app)
        XCTAssertTrue(app.textFields["settings.layer_height"].waitForExistence(timeout: 5))
        XCTAssertEqual(layer.value as? String, "0.18", "Moving between scopes preserves the Process draft")
        // B's design: the sheet keeps Process in place (the sidebar copy is
        // hidden while it is open), so there is exactly one Process field.
        XCTAssertEqual(app.textFields.matching(identifier: "settings.layer_height").count, 1)
        XCTAssertFalse(app.textFields["settings.nozzle_temperature"].exists, "Filament values do not masquerade as process settings")
        chooseScope("printer", in: app)
        XCTAssertTrue(app.textFields["settings.printable_height"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["settings.nozzle_temperature"].exists)
        chooseScope("filament", in: app)
        reveal(temperature, in: app)
        XCTAssertEqual(temperature.value as? String, "211")
        // Both temperatures are entries of one upstream vector setting.
        waitForDraftStatus("2 changes", in: app)
        applySettings(in: app)
        choosePage("filament.cooling", in: app)
        let minimumFan = app.textFields["settings.fan_min_speed"]
        let maximumFan = app.textFields["settings.fan_max_speed"]
        reveal(minimumFan, in: app)
        reveal(maximumFan, in: app)
        XCTAssertEqual(minimumFan.label, "Minimum fan speed")
        XCTAssertEqual(maximumFan.label, "Maximum fan speed")
        reveal(maximumFan, in: app)
        screenshot("12-filament-settings")

        app.buttons["settings.close"].tap()
        waitEnabled(app.buttons["document.undo"])
        app.buttons["document.undo"].tap()
        waitEnabled(app.inspectorButton("process.options"))
        app.openAllSettingsSearch()
        XCTAssertTrue(layer.waitForExistence(timeout: 10))
        XCTAssertEqual(layer.value as? String, originalLayer)
        chooseScope("filament", in: app)
        reveal(temperature, in: app)
        XCTAssertTrue(temperature.waitForExistence(timeout: 10))
        XCTAssertEqual(temperature.value as? String, originalTemperature,
                       "One Undo restores both Process and Filament changes from the popup transaction")
        app.buttons["settings.close"].tap()
        waitEnabled(app.buttons["document.redo"])
        app.buttons["document.redo"].tap()
        waitEnabled(app.inspectorButton("profiles.filament.open"))

        // Same launch environment retains this isolated project across relaunch.
        // Redo starts a deferred recovery write (up to 10 s idle); the Project
        // menu says when that exact revision is on disk.
        waitDocumentState("Not saved to Files", in: app)
        app.terminate(); app.launch()
        openFilamentSettings(in: app)
        reveal(temperature, in: app)
        XCTAssertTrue(temperature.waitForExistence(timeout: 10))
        XCTAssertEqual(temperature.value as? String, "211")
        chooseMaterial(2)
        XCTAssertEqual(temperature.value as? String, "231")
        screenshot("13-second-filament-recovered")
    }

    func testFilamentTextAcceptsFirstTapAndKeyboardSelection() throws {
        continueAfterFailure = false
        let app = launchSettings(loadSample: true)
        chooseScope("filament", in: app)
        let type = app.textFields["settings.filament_type"]
        reveal(type, in: app)
        XCTAssertTrue(type.waitForExistence(timeout: 10))
        XCTAssertTrue(type.isEnabled)
        XCTAssertTrue(type.isHittable)
        type.tap()
        screenshot("43-filament-type-first-tap-before-typing")
        type.typeText("Z")
        XCTAssertTrue((type.value as? String)?.contains("Z") == true,
                      "The first tap must focus ordinary text input before any keyboard shortcut")
        screenshot("44-filament-type-first-tap-typed")
        type.typeKey("a", modifierFlags: .command)
        type.typeText("PLA-CF")
        XCTAssertEqual(type.value as? String, "PLA-CF", "Select All on the focused field replaces its complete value")
        XCTAssertFalse(app.otherElements["numeric.keypad"].exists, "Ordinary text editing never presents the numeric pad")
    }

    func testFilamentTypeAndVendorEditInlinePerSlotAndPersist() throws {
        continueAfterFailure = false
        let app = launchSettings(loadSample: true, focusTrace: true)
        chooseScope("filament", in: app)
        let type = app.textFields["settings.filament_type"]
        let vendor = app.textFields["settings.filament_vendor"]
        reveal(type, in: app)
        reveal(vendor, in: app)
        for key in ["filament_type", "filament_vendor"] {
            XCTAssertEqual(app.textFields.matching(identifier: "settings." + key).count, 1,
                           "Filament metadata is an inline text field")
            XCTAssertFalse(app.buttons["settings.complex." + key].exists,
                           "Type and Vendor do not require another editor screen")
        }
        let originalType = try XCTUnwrap(type.value as? String)
        let originalVendor = try XCTUnwrap(vendor.value as? String)
        func chooseMaterial(_ number: Int) {
            app.buttons["settings.material"].tap()
            let options = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(number) · "))
            XCTAssertEqual(options.count, 1, "Each filament slot has exactly one menu choice")
            options.element(boundBy: 0).tap()
        }
        chooseMaterial(2)
        let otherType = try XCTUnwrap(type.value as? String)
        let otherVendor = try XCTUnwrap(vendor.value as? String)
        chooseMaterial(1)
        XCTAssertNotEqual(originalType, "PLA-CF")
        XCTAssertNotEqual(originalVendor, "POLYFORM")
        replace(type, with: "PLA-CF", in: app)
        XCTAssertFalse(app.otherElements["numeric.keypad"].exists, "Type uses ordinary text editing")
        replace(vendor, with: "POLYFORM", in: app)
        XCTAssertFalse(app.otherElements["numeric.keypad"].exists, "Plain text metadata does not open the numeric pad")
        XCTAssertTrue(app.buttons["settings.close"].isHittable, "Metadata editing stays in the settings panel")
        waitForDraftStatus("2 changes", in: app)
        chooseMaterial(2)
        XCTAssertEqual(type.value as? String, otherType, "Type edits preserve the other filament slot")
        XCTAssertEqual(vendor.value as? String, otherVendor, "Vendor edits preserve the other filament slot")
        chooseMaterial(1)
        XCTAssertEqual(type.value as? String, "PLA-CF")
        XCTAssertEqual(vendor.value as? String, "POLYFORM")
        let revertVendor = app.buttons["settings.reset.filament_vendor"]
        XCTAssertTrue(revertVendor.waitForExistence(timeout: 5))
        revertVendor.tap()
        XCTAssertEqual(vendor.value as? String, originalVendor)
        XCTAssertEqual(type.value as? String, "PLA-CF", "Revert changes only its own field and slot")
        waitForDraftStatus("1 change", in: app)
        replace(vendor, with: "POLYFORM", in: app)
        screenshot("40-filament-inline-type-vendor")
        applySettings(in: app)
        app.buttons["settings.close"].tap()
        openFilamentSettings(in: app)
        XCTAssertTrue(type.waitForExistence(timeout: 10))
        XCTAssertEqual(type.value as? String, "PLA-CF")
        XCTAssertEqual(vendor.value as? String, "POLYFORM")
        // Apply starts a deferred recovery write; wait until it is on disk.
        waitDocumentState("Not saved to Files", in: app)
        app.terminate(); app.launch()
        openFilamentSettings(in: app)
        XCTAssertTrue(type.waitForExistence(timeout: 10))
        XCTAssertEqual(type.value as? String, "PLA-CF", "The committed Type survives project recovery")
        XCTAssertEqual(vendor.value as? String, "POLYFORM", "The committed Vendor survives project recovery")
        chooseMaterial(2)
        XCTAssertEqual(type.value as? String, otherType)
        XCTAssertEqual(vendor.value as? String, otherVendor)
        waitForDraftStatus("No changes", in: app)
    }

    func testPrinterRapidNumericKeyboardReplacementSettlesAndPersists() throws {
        continueAfterFailure = false
        let app = launchSettings(loadSample: true, hardwareKeyboard: false)
        app.buttons["settings.close"].tap()
        app.inspectorButton("settings.printer.open").tap()
        let height = app.textFields["settings.printable_height"]
        XCTAssertTrue(height.waitForExistence(timeout: 10))
        // Include consecutive events with no artificial inter-key delay, values
        // differing only at the end, and both landscape directions. A dropped
        // final character cannot accidentally equal the preceding valid draft.
        for (index, value) in ["251", "259", "258", "257", "256", "243"].enumerated() {
            if index == 3 { XCUIDevice.shared.orientation = .landscapeRight }
            replace(height, with: value, in: app)
            XCTAssertEqual(height.value as? String, value)
        }
        screenshot("printer-repeated-numeric-replacement-before-apply")
        waitEnabled(app.buttons["settings.apply"])
        app.buttons["settings.apply"].tap()
        waitForDraftStatus("No changes", in: app)
        app.buttons["settings.close"].tap()
        // Apply starts a deferred recovery write (up to 10 s idle); the Project
        // menu says when that exact revision is on disk.
        waitDocumentState("Not saved to Files", in: app)
        app.terminate(); app.launch()
        waitEnabled(app.inspectorButton("settings.printer.open"))
        app.inspectorButton("settings.printer.open").tap()
        XCTAssertTrue(height.waitForExistence(timeout: 10))
        XCTAssertEqual(height.value as? String, "243", "The entire final edit must survive Apply and recovery")
        screenshot("printer-repeated-numeric-replacement-recovered")
    }

    func testPrinterAndFilamentPopupsPreserveDraftAndFloatingPad() throws {
        continueAfterFailure = false
        let app = launchSettings(loadSample: true, hardwareKeyboard: false)
        app.buttons["settings.close"].tap()
        openFilamentSettings(in: app)
        let temperature = app.textFields["settings.nozzle_temperature"]
        reveal(temperature, in: app)
        XCTAssertTrue(temperature.waitForExistence(timeout: 10))
        let originalTemperature = temperature.value as? String
        let initialHeight = assertNumericGeometry("nozzle_temperature_initial_layer", in: app).height
        let otherHeight = assertNumericGeometry("nozzle_temperature", in: app).height
        assertPairedTemperatureGeometry(in: app)
        let panel = app.otherElements["settings.panel"]
        XCTAssertLessThan(panel.frame.width, app.frame.width * 0.7, "Settings use a focused popup")
        XCTAssertEqual(panel.frame.midX, app.frame.midX, accuracy: 8)
        let applyBefore = app.buttons["settings.apply"].frame
        temperature.tap()
        XCTAssertTrue(app.buttons["numeric.key.0"].waitForExistence(timeout: 10))
        let pad = app.otherElements["numeric.keypad"]
        XCTAssertFalse(app.otherElements["settings.value.nozzle_temperature"].frame.intersects(pad.frame))
        XCTAssertFalse(app.buttons["settings.apply"].frame.intersects(pad.frame),
                       "The floating pad leaves the complete Apply target visible")
        XCTAssertFalse(app.buttons["settings.close"].frame.intersects(pad.frame),
                       "The floating pad leaves the complete Close target visible")
        XCTAssertEqual(app.buttons["settings.apply"].frame.minY, applyBefore.minY, accuracy: 2)
        XCTAssertFalse(app.keys["q"].exists)
        for identifier in ["settings.close", "settings.apply", "numeric.done", "numeric.key.0"] {
            let target = app.buttons[identifier]
            XCTAssertGreaterThanOrEqual(target.frame.width, 44, identifier + " keeps a 44-point touch target")
            XCTAssertGreaterThanOrEqual(target.frame.height, 44, identifier + " keeps a 44-point touch target")
        }
        for key in ["2", "1", "1"] { app.buttons["numeric.key." + key].tap() }
        XCTAssertEqual(temperature.value as? String, "211")
        XCTAssertTrue(app.buttons["settings.reset.nozzle_temperature"].waitForExistence(timeout: 5))
        assertNumericGeometry("nozzle_temperature_initial_layer", in: app, height: initialHeight)
        assertNumericGeometry("nozzle_temperature", in: app, height: otherHeight)
        assertPairedTemperatureGeometry(in: app)
        screenshot("15-filament-popup-floating-pad")
        XCUIDevice.shared.orientation = .landscapeRight
        XCTAssertTrue(app.buttons["numeric.done"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["numeric.done"].isHittable)
        app.buttons["numeric.done"].tap()
        app.buttons["settings.close"].tap()
        XCTAssertTrue(app.buttons["Keep editing"].waitForExistence(timeout: 5))
        app.buttons["Keep editing"].tap()
        XCTAssertEqual(temperature.value as? String, "211")
        app.buttons["settings.close"].tap()
        app.buttons["Discard changes"].tap()
        openFilamentSettings(in: app)
        reveal(temperature, in: app)
        XCTAssertTrue(temperature.waitForExistence(timeout: 10))
        XCTAssertEqual(temperature.value as? String, originalTemperature)
        app.buttons["settings.close"].tap()

        waitEnabled(app.inspectorButton("settings.printer.open"))
        app.inspectorButton("settings.printer.open").tap()
        let height = app.textFields["settings.printable_height"]
        XCTAssertTrue(height.waitForExistence(timeout: 10))
        XCTAssertLessThan(panel.frame.width, app.frame.width * 0.7)
        XCTAssertEqual(panel.frame.midX, app.frame.midX, accuracy: 8)
        let originalHeight = height.value as? String
        replace(height, with: "250", in: app)
        screenshot("16-printer-popup")
        app.buttons["settings.discard"].tap()
        XCTAssertEqual(height.value as? String, originalHeight)
        chooseScope("process", in: app)
        choosePage("process.strength", in: app)
        let walls = app.textFields["settings.wall_loops"]
        XCTAssertTrue(walls.waitForExistence(timeout: 10))
        XCTAssertEqual(app.textFields.matching(identifier: "settings.wall_loops").count, 1,
                       "Process shows in the same sheet, once")
        replace(walls, with: "1001", in: app)
        chooseScope("filament", in: app)
        reveal(temperature, in: app)
        XCTAssertTrue(temperature.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["settings.apply"].isEnabled, "Hidden invalid Process changes block the complete transaction")
        app.buttons["settings.review-errors"].tap()
        waitForSingleSettingsPanel(in: app)
        XCTAssertTrue(walls.waitForExistence(timeout: 10))
        XCTAssertEqual(walls.value as? String, "1001")
        XCTAssertEqual(app.textFields["settings.search"].value as? String, "wall_loops")
        app.buttons["settings.discard"].tap()
        waitForDraftStatus("No changes", in: app)
        chooseScope("filament", in: app)
        reveal(temperature, in: app)
        XCTAssertTrue(temperature.waitForExistence(timeout: 10))
        app.buttons["settings.material"].tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "2 · ")).firstMatch.tap()
        replace(temperature, with: "999", in: app)
        app.buttons["settings.material"].tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "1 · ")).firstMatch.tap()
        XCTAssertNotEqual(temperature.value as? String, "999")
        app.buttons["settings.review-errors"].tap()
        waitForSingleSettingsPanel(in: app)
        reveal(temperature, in: app)
        XCTAssertTrue(temperature.waitForExistence(timeout: 10))
        XCTAssertEqual(temperature.value as? String, "999", "Review errors selects the invalid filament slot")
        XCTAssertTrue(app.staticTexts["settings.error.nozzle_temperature"].exists)
        screenshot("17-review-invalid-filament")
        assertNumericGeometry("nozzle_temperature_initial_layer", in: app, height: initialHeight)
        assertNumericGeometry("nozzle_temperature", in: app, height: otherHeight)
        assertPairedTemperatureGeometry(in: app)
        let temperatureError = app.staticTexts["settings.error.nozzle_temperature"]
        let temperatureControl = app.otherElements["settings.value.nozzle_temperature"]
        let temperatureRow = app.otherElements["settings.desktop-row.filament.filament.nozzle_temperature_initial_layer+nozzle_temperature"]
        XCTAssertTrue(temperatureError.label.contains("Filament 2"))
        XCTAssertTrue(temperatureError.label.contains("360"), "The complete current range explanation remains available")
        XCTAssertGreaterThanOrEqual(temperatureError.frame.minY, temperatureControl.frame.maxY)
        XCTAssertTrue(temperatureRow.frame.insetBy(dx: -1, dy: -1).contains(temperatureError.frame),
                      "The full validation message remains in the paired row below its own value")
        let nozzleLabel = app.buttons["settings.label.nozzle_temperature_initial_layer"]
        XCTAssertGreaterThanOrEqual(nozzleLabel.frame.width, 115, "The compact All row keeps a readable main label")
        XCTAssertLessThanOrEqual(nozzleLabel.frame.height, 52, "The compact All label must not wrap into one-character columns")
        let materialPicker = app.buttons["settings.material"]
        XCTAssertTrue(materialPicker.label.contains("2 · ") || (materialPicker.value as? String)?.contains("2 · ") == true,
                      "Selected filament: label=\(materialPicker.label), value=\(materialPicker.value ?? "nil")")
        app.buttons["settings.discard"].tap()
        waitForDraftStatus("No changes", in: app)
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    func testSettingsSheetUsesSharedColumnsAndCompactGroupsWithoutChangingValues() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator settings layout qualification only.")
        #else
        continueAfterFailure = false
        let app = launchSettings(hardwareKeyboard: false)
        addTeardownBlock { @MainActor in app.terminate() }
        let panel = app.otherElements["settings.panel"]
        let firstLabel = app.buttons["settings.label.layer_height"]
        let firstValue = app.otherElements["settings.value.layer_height"]
        let initialValue = app.otherElements["settings.value.initial_layer_print_height"]
        XCTAssertTrue(firstLabel.waitForExistence(timeout: 10))
        XCTAssertEqual(firstValue.frame.minX, initialValue.frame.minX, accuracy: 1,
                       "Single controls begin at the same shared value column")
        XCTAssertGreaterThanOrEqual(firstValue.frame.minX - firstLabel.frame.maxX, 8)
        XCTAssertEqual(firstValue.frame.maxX, initialValue.frame.maxX, accuracy: 1,
                       "Compact scalar controls share the trailing edge")
        XCTAssertEqual(firstValue.frame.width, initialValue.frame.width, accuracy: 1,
                       "Layer heights use the same compact painted width")
        let firstRow = app.otherElements["settings.desktop-row.process.quality.layer_height"]
        XCTAssertTrue(firstRow.exists)
        XCTAssertEqual(firstValue.frame.maxX, firstRow.frame.maxX, accuracy: 1,
                       "The compact control is flush with its row's trailing edge")
        // The number box contains the native editor, two 44-point stepper
        // targets and a shared passive-unit/two-mode lane, not the sheet's remaining space.
        let caption = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 12))
        let widestUnit = ["mm/s²", "mm³/s", "per kg", "g/cm³", "layers", "∆°C"].map {
            ceil(($0 as NSString).size(withAttributes: [.font: caption]).width)
        }.max() ?? 0
        let unitBudget = max(44, widestUnit + 2 * caption.pointSize)
        for (key, control) in [("layer_height", firstValue), ("initial_layer_print_height", initialValue)] {
            let field = assertNumericGeometry(key, in: app)
            let decrease = app.buttons["settings." + key + ".decrease"].frame
            let increase = app.buttons["settings." + key + ".increase"].frame
            XCTAssertLessThanOrEqual(control.frame.width, field.width + decrease.width + increase.width + unitBudget + 1,
                                     "Painted numeric boxes stay compact around their contents")
            XCTAssertTrue(panel.frame.insetBy(dx: -1, dy: -1).contains(control.frame))
        }
        let status = app.staticTexts["settings.draft-status"]
        let apply = app.buttons["settings.apply"]
        let discard = app.buttons["settings.discard"]
        XCTAssertEqual(status.frame.midY, apply.frame.midY, accuracy: 2,
                       "Normal-size status and actions share the compact footer row")
        XCTAssertEqual(discard.frame.midY, apply.frame.midY, accuracy: 1)
        for action in [apply, discard] {
            XCTAssertTrue(panel.frame.insetBy(dx: -1, dy: -1).contains(action.frame))
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
        }
        screenshot("settings-layout-shared-process-column")

        chooseScope("printer", in: app)
        // Desktop (TabPrinter::toggle_ams_filament_time_options): Bambu's H2C preset times no AMS
        // type, so the AMS load/unload group is hidden and the plain filament load/unload rows show.
        let plainLoad = app.textFields["settings.machine_load_filament_time"]
        reveal(plainLoad, in: app)
        XCTAssertTrue(plainLoad.isHittable, "The H2C keeps desktop's Filament load time row")
        XCTAssertTrue(app.textFields["settings.machine_unload_filament_time"].exists)
        for key in ["ams_filament_load_time_ams", "ams_filament_unload_time_ams", "ams_filament_load_time_ams_lite"] {
            XCTAssertFalse(app.textFields["settings." + key].exists, key + " has no timing on the H2C, as on desktop")
        }
        XCTAssertFalse(app.staticTexts["settings.default_ams_type.readonly"].exists)
        XCTAssertFalse(app.textFields["settings.default_ams_type"].exists, "Default AMS type is never a number box")
        screenshot("settings-layout-printer-load-times")

        choosePage("printer.motion-ability", in: app)
        let speed = app.otherElements["settings.value.machine_max_speed_x.0"]
        reveal(speed, in: app)
        XCTAssertFalse(app.switches["settings.automatic.machine_max_speed_x.0"].exists)
        XCTAssertFalse(app.buttons["settings.mode.machine_max_speed_x.0"].exists,
                       "An ordinary nullable motion speed has no value-mode menu")
        let speedField = app.textFields["settings.machine_max_speed_x.0"]
        XCTAssertTrue(speedField.exists && speedField.isHittable)
        XCTAssertTrue(speed.frame.contains(speedField.frame), "The native editor stays inside the compact field")
        screenshot("settings-layout-inline-motion-field")

        choosePage("printer.machine-gcode", in: app)
        let start = app.otherElements["settings.desktop-row.printer.machine-gcode.machine_start_gcode"]
        let end = app.otherElements["settings.desktop-row.printer.machine-gcode.machine_end_gcode"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["settings.complex.machine_start_gcode"].exists)
        XCTAssertTrue(app.buttons["settings.label.machine_start_gcode"].exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier:
            "settings.group.printer.machine-gcode.machine-start-g-code").firstMatch.exists)
        XCTAssertLessThanOrEqual(start.frame.height, 56, "A single-script group is one meaningful labeled editor row")
        // Allow the half-point section divider and pixel rounding, while
        // excluding a separate heading row between single-script groups.
        XCTAssertLessThanOrEqual(end.frame.minY - start.frame.maxY, 5,
                                 "Single script groups must not repeat a separate heading row")
        waitForDraftStatus("No changes", in: app)
        XCTAssertFalse(apply.isEnabled)
        screenshot("settings-layout-compact-machine-gcode")
        #endif
    }

    func testDesktopPagesAndPairedFilamentTemperaturesUseFamiliarLayout() throws {
        continueAfterFailure = false
        // A fresh isolated project starts with the actual H2C preset.
        let app = launchSettings(hardwareKeyboard: false)
        let processPages = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.page.process.")).allElementsBoundByIndex
        XCTAssertEqual(processPages.map(\.label), ["Quality", "Strength", "Speed", "Support", "Others"])
        XCTAssertEqual(processPages.map(\.identifier), ["quality", "strength", "speed", "support", "others"].map { "settings.page.process." + $0 })
        XCTAssertTrue(app.buttons["settings.page.process.quality"].isSelected)
        let defaultWidth = app.buttons["settings.label.line_width"]
        reveal(defaultWidth, in: app)
        XCTAssertEqual(defaultWidth.value as? String, "Default", "Line width uses the short desktop row label")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "settings.group.process.quality.line-width").firstMatch.exists)
        screenshot("30-desktop-process-quality")

        choosePage("process.strength", in: app)
        XCTAssertTrue(app.textFields["settings.wall_loops"].waitForExistence(timeout: 10))
        screenshot("31-desktop-process-strength")
        chooseScope("filament", in: app)
        XCTAssertTrue(app.buttons["settings.page.filament.filament"].isSelected)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "settings.group.filament.filament.basic-information").firstMatch.exists)
        let initial = app.textFields["settings.nozzle_temperature_initial_layer"]
        let other = app.textFields["settings.nozzle_temperature"]
        reveal(other, in: app)
        let nozzleRows = app.otherElements.matching(identifier:
            "settings.desktop-row.filament.filament.nozzle_temperature_initial_layer+nozzle_temperature")
        XCTAssertEqual(nozzleRows.count, 1, "There is exactly one paired Nozzle row")
        let nozzleRow = nozzleRows.element(boundBy: 0)
        XCTAssertTrue(nozzleRow.exists, "Both temperature cells belong to the single Nozzle row")
        XCTAssertTrue(nozzleRow.textFields["settings.nozzle_temperature_initial_layer"].exists)
        XCTAssertTrue(nozzleRow.textFields["settings.nozzle_temperature"].exists)
        XCTAssertTrue(nozzleRow.staticTexts["Initial layer"].exists)
        XCTAssertTrue(nozzleRow.staticTexts["Other layers"].exists)
        XCTAssertTrue(initial.isHittable && other.isHittable)
        XCTAssertGreaterThan(try XCTUnwrap(Double(try XCTUnwrap(initial.value as? String))), 0)
        XCTAssertGreaterThan(try XCTUnwrap(Double(try XCTUnwrap(other.value as? String))), 0)
        assertNumericGeometry("nozzle_temperature_initial_layer", in: app)
        assertNumericGeometry("nozzle_temperature", in: app)
        assertPairedTemperatureGeometry(in: app)
        if abs(initial.frame.midX - other.frame.midX) > 8 {
            XCTAssertEqual(initial.frame.minY, other.frame.minY, accuracy: 3, "Paired temperature controls share their row baseline")
            XCTAssertLessThan(initial.frame.midX, other.frame.midX, "Initial layer precedes Other layers")
        } else {
            XCTAssertEqual(initial.frame.minX, other.frame.minX, accuracy: 3, "Narrow popup pairs keep a consistent value column")
            XCTAssertLessThan(initial.frame.maxY, other.frame.minY, "Narrow pairs retain Initial then Other order")
        }
        XCTAssertEqual(app.buttons["settings.label.nozzle_temperature_initial_layer"].value as? String, "Nozzle")
        screenshot("32-desktop-filament-paired-temperature")

        chooseScope("printer", in: app)
        let printerPages = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.page.printer.")).allElementsBoundByIndex
        let identifiers = printerPages.map(\.identifier)
        XCTAssertEqual(printerPages.first?.label, "Basic information")
        let left = try XCTUnwrap(identifiers.firstIndex(of: "settings.page.printer.extruder.0"))
        let right = try XCTUnwrap(identifiers.firstIndex(of: "settings.page.printer.extruder.1"))
        XCTAssertLessThan(left, right)
        XCTAssertEqual(printerPages[left].label, "Left Extruder")
        XCTAssertEqual(printerPages[right].label, "Right Extruder")
        choosePage("printer.extruder.0", in: app)
        screenshot("33-desktop-h2c-left-extruder")
        choosePage("printer.extruder.1", in: app)
        screenshot("34-desktop-h2c-right-extruder")
        waitForDraftStatus("No changes", in: app)
    }

    func testH2CProcessAndMotionExtruderContextsKeepIndependentValues() throws {
        continueAfterFailure = false
        let app = launchSettings()
        func chooseExtruder(_ title: String, selector: String) {
            // Light-pill StudioSegmented: segments are buttons `<selector>.<index>`.
            let option = extruderSegment(selector, title, in: app)
            XCTAssertTrue(option.waitForExistence(timeout: 10), selector + " " + title)
            XCTAssertTrue(option.isHittable)
            option.tap()
            expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: option)
            waitForExpectations(timeout: 5)
        }
        func number(_ field: XCUIElement) throws -> Double {
            reveal(field, in: app)
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            return try XCTUnwrap(Double(try XCTUnwrap(field.value as? String)))
        }

        choosePage("process.speed", in: app)
        let leftSpeed = app.textFields["settings.outer_wall_speed.0"]
        let rightSpeed = app.textFields["settings.outer_wall_speed.1"]
        let originalLeftSpeed = try number(leftSpeed)
        XCTAssertTrue(extruderSegment("settings.process-extruder", "Left nozzle", in: app).isSelected)
        chooseExtruder("Right nozzle", selector: "settings.process-extruder")
        let nextRightSpeed = try number(rightSpeed) + 1
        replace(rightSpeed, with: String(nextRightSpeed), in: app)
        chooseExtruder("Left nozzle", selector: "settings.process-extruder")
        XCTAssertEqual(try number(leftSpeed), originalLeftSpeed, accuracy: 0.0001,
                       "Editing the right Process variant must preserve the left variant")
        chooseExtruder("Right nozzle", selector: "settings.process-extruder")
        XCTAssertEqual(try number(rightSpeed), nextRightSpeed, accuracy: 0.0001)
        screenshot("38-h2c-process-right-extruder-draft")

        chooseScope("printer", in: app)
        choosePage("printer.motion-ability", in: app)
        let leftAcceleration = app.textFields["settings.machine_max_acceleration_x.0"]
        let rightAcceleration = app.textFields["settings.machine_max_acceleration_x.2"]
        let originalLeftAcceleration = try number(leftAcceleration)
        XCTAssertTrue(extruderSegment("settings.motion-extruder", "Left nozzle", in: app).isSelected)
        chooseExtruder("Right nozzle", selector: "settings.motion-extruder")
        let nextRightAcceleration = try number(rightAcceleration) + 1
        let accelerationHeight = assertNumericGeometry("machine_max_acceleration_x.2", in: app).height
        for value in ["123456", "1234567"] {
            replace(rightAcceleration, with: value, in: app)
            XCTAssertEqual(rightAcceleration.value as? String, value, "Long scalar drafts preserve every digit")
            assertNumericGeometry("machine_max_acceleration_x.2", in: app, height: accelerationHeight)
        }
        replace(rightAcceleration, with: String(nextRightAcceleration), in: app)
        assertNumericGeometry("machine_max_acceleration_x.2", in: app, height: accelerationHeight)
        chooseExtruder("Left nozzle", selector: "settings.motion-extruder")
        XCTAssertEqual(try number(leftAcceleration), originalLeftAcceleration, accuracy: 0.0001,
                       "Right Normal motion uses index 2 and must preserve Left Normal at index 0")
        chooseExtruder("Right nozzle", selector: "settings.motion-extruder")
        XCTAssertEqual(try number(rightAcceleration), nextRightAcceleration, accuracy: 0.0001)
        waitForDraftStatus("2 changes", in: app)
        screenshot("39-h2c-motion-right-extruder-draft")
        applySettings(in: app)

        reopenSettings(in: app)
        choosePage("process.speed", in: app)
        chooseExtruder("Left nozzle", selector: "settings.process-extruder")
        XCTAssertEqual(try number(leftSpeed), originalLeftSpeed, accuracy: 0.0001)
        chooseExtruder("Right nozzle", selector: "settings.process-extruder")
        XCTAssertEqual(try number(rightSpeed), nextRightSpeed, accuracy: 0.0001,
                       "The committed right Process cell must survive reopening")
        chooseScope("printer", in: app)
        choosePage("printer.motion-ability", in: app)
        chooseExtruder("Left nozzle", selector: "settings.motion-extruder")
        XCTAssertEqual(try number(leftAcceleration), originalLeftAcceleration, accuracy: 0.0001)
        chooseExtruder("Right nozzle", selector: "settings.motion-extruder")
        XCTAssertEqual(try number(rightAcceleration), nextRightAcceleration, accuracy: 0.0001,
                       "The same commit must preserve the right Motion cell")
        waitForDraftStatus("No changes", in: app)
    }

    func testAllSettingsSearchShowsRelevantContextsAndKeepsIndependentExtruderDrafts() throws {
        continueAfterFailure = false
        // This journey verifies independent setting contexts. Keep its input
        // policy explicit; shortcut routing and the software pad have separate
        // tests, and a synthetic warm-up is not hardware attachment evidence.
        let app = launchSettings(hardwareKeyboard: false, keyboardPolicy: "connected")
        chooseScope("all", in: app)
        choosePage("process.speed", in: app)
        // The extruder pickers are StudioSegmented: present when their segments are.
        let motion = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.motion-extruder.")).firstMatch
        let process = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.process-extruder.")).firstMatch
        let material = app.buttons["settings.material"]
        let scope = app.staticTexts["settings.search.scope"]

        func assertContexts(motion expectedMotion: Bool, process expectedProcess: Bool, material expectedMaterial: Bool) {
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                motion.exists == expectedMotion && process.exists == expectedProcess && material.exists == expectedMaterial
            }, object: app)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed,
                           "Only contexts used by the rendered search results are shown")
            // A mixed search can show both independent nozzle contexts. Their
            // visible captions must explain which values each selector owns.
            let both = expectedMotion && expectedProcess
            for (identifier, caption, expected) in [
                ("settings.motion-extruder", both ? "Show motion values for" : "Show values for", expectedMotion),
                ("settings.process-extruder", both ? "Show process values for" : "Show values for", expectedProcess)
            ] {
                let label = app.staticTexts[identifier + ".caption"]
                XCTAssertEqual(label.exists, expected)
                if expected { XCTAssertEqual(label.label, caption); XCTAssertTrue(label.isHittable) }
            }
            XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format:
                "identifier == %@ AND label == %@", "settings.motion-extruder", "Motion settings for")).firstMatch.exists, expectedMotion)
            XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format:
                "identifier == %@ AND label == %@", "settings.process-extruder", "Process settings for")).firstMatch.exists, expectedProcess)
            XCTAssertEqual(scope.label, "Results from all settings")
            XCTAssertFalse(app.buttons["settings.page.process.quality"].isSelected)
            XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND selected == true", "settings.page.")).count, 0,
                           "Cross-page search must not claim that one page is selected")
        }
        func chooseExtruder(_ title: String, in picker: String) {
            let option = extruderSegment(picker, title, in: app)
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            XCTAssertTrue(option.isHittable)
            option.tap()
            expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: option)
            waitForExpectations(timeout: 5)
        }
        func value(_ key: String) throws -> String {
            let field = app.textFields["settings." + key]
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            reveal(field, in: app)
            let raw = try XCTUnwrap(field.value as? String)
            XCTAssertTrue(try XCTUnwrap(Double(raw)).isFinite, "The actual rendered value is readable: " + key)
            return raw
        }
        func clearSearchToRememberedPage() {
            let clear = app.buttons["settings.search.clear"]
            XCTAssertTrue(clear.waitForExistence(timeout: 5)); clear.tap()
            expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: app.buttons["settings.page.process.speed"])
            waitForExpectations(timeout: 5)
            XCTAssertFalse(scope.exists)
            XCTAssertFalse(app.buttons["settings.page.process.quality"].isSelected)
            XCTAssertFalse(motion.exists)
            XCTAssertFalse(material.exists)
            XCTAssertTrue(process.exists)
        }

        search("machine_max_acceleration_x", in: app)
        assertContexts(motion: true, process: false, material: false)
        let originalMotionLeft = try value("machine_max_acceleration_x.0")
        chooseExtruder("Right nozzle", in: "settings.motion-extruder")
        let originalMotionRight = try value("machine_max_acceleration_x.2")
        let editedMotion = String(try XCTUnwrap(Double(originalMotionRight)) + 1)
        replace(app.textFields["settings.machine_max_acceleration_x.2"], with: editedMotion, in: app)
        waitForDraftStatus("1 change", in: app)

        search("outer_wall_speed", in: app)
        assertContexts(motion: false, process: true, material: false)
        XCTAssertTrue(extruderSegment("settings.process-extruder", "Left nozzle", in: app).isSelected,
                      "Choosing Right Motion must not change the independent Process selection")
        let originalProcessLeft = try value("outer_wall_speed.0")
        let editedProcess = String(try XCTUnwrap(Double(originalProcessLeft)) + 1)
        replace(app.textFields["settings.outer_wall_speed.0"], with: editedProcess, in: app)
        waitForDraftStatus("2 changes", in: app)

        search("nozzle_temperature", in: app)
        assertContexts(motion: false, process: false, material: true)
        let temperature = try value("nozzle_temperature")
        XCTAssertFalse(temperature.isEmpty)
        XCTAssertTrue(material.label.contains("1 · ") || (material.value as? String)?.contains("1 · ") == true,
                      "The visible temperature belongs to the represented project filament")
        waitForDraftStatus("2 changes", in: app)

        // The manifest includes Process speed, Motion speed limits, and
        // per-filament volumetric speed. Their contexts remain independent.
        search("speed", in: app)
        assertContexts(motion: true, process: true, material: true)
        XCTAssertTrue(extruderSegment("settings.motion-extruder", "Right nozzle", in: app).isSelected)
        XCTAssertTrue(extruderSegment("settings.process-extruder", "Left nozzle", in: app).isSelected)
        waitForDraftStatus("2 changes", in: app)
        screenshot("settings-all-search-mixed-labeled-contexts")

        // Narrow again without selecting a replacement context. Read the
        // actual inputs to prove that hiding controls did not rewrite drafts.
        search("machine_max_acceleration_x", in: app)
        assertContexts(motion: true, process: false, material: false)
        XCTAssertTrue(extruderSegment("settings.motion-extruder", "Right nozzle", in: app).isSelected)
        XCTAssertEqual(try value("machine_max_acceleration_x.2"), editedMotion)
        chooseExtruder("Left nozzle", in: "settings.motion-extruder")
        XCTAssertEqual(try value("machine_max_acceleration_x.0"), originalMotionLeft)
        search("outer_wall_speed", in: app)
        assertContexts(motion: false, process: true, material: false)
        XCTAssertTrue(extruderSegment("settings.process-extruder", "Left nozzle", in: app).isSelected)
        XCTAssertEqual(try value("outer_wall_speed.0"), editedProcess)
        waitForDraftStatus("2 changes", in: app)

        clearSearchToRememberedPage()
        XCTAssertEqual(try value("outer_wall_speed.0"), editedProcess)
        app.buttons["settings.discard"].tap()
        waitForDraftStatus("No changes", in: app)
        XCTAssertEqual(try value("outer_wall_speed.0"), originalProcessLeft)
        search("machine_max_acceleration_x", in: app)
        assertContexts(motion: true, process: false, material: false)
        XCTAssertEqual(try value("machine_max_acceleration_x.0"), originalMotionLeft)
        chooseExtruder("Right nozzle", in: "settings.motion-extruder")
        XCTAssertEqual(try value("machine_max_acceleration_x.2"), originalMotionRight)
        waitForDraftStatus("No changes", in: app)
        clearSearchToRememberedPage()
        app.buttons["settings.close"].tap()
        XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 10))
    }

    func testReviewInvalidIndexedProcessAndMotionSelectsOwningExtruder() throws {
        continueAfterFailure = false
        let app = launchSettings()
        let cases = [
            (scope: "process", page: "process.speed", selector: "settings.process-extruder",
             key: "outer_wall_speed", rightIndex: 1),
            (scope: "printer", page: "printer.motion-ability", selector: "settings.motion-extruder",
             key: "machine_max_acceleration_x", rightIndex: 2)
        ]
        func chooseExtruder(_ title: String, selector: String) {
            let option = extruderSegment(selector, title, in: app)
            XCTAssertTrue(option.waitForExistence(timeout: 10))
            XCTAssertTrue(option.isHittable)
            option.tap()
            expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: option)
            waitForExpectations(timeout: 5)
        }

        for item in cases {
            chooseScope(item.scope, in: app)
            choosePage(item.page, in: app)
            chooseExtruder("Left nozzle", selector: item.selector)
            let left = app.textFields["settings." + item.key + ".0"]
            let right = app.textFields["settings." + item.key + ".\(item.rightIndex)"]
            reveal(left, in: app)
            let originalLeft = try XCTUnwrap(left.value as? String)
            chooseExtruder("Right nozzle", selector: item.selector)
            reveal(right, in: app)
            let originalRight = try XCTUnwrap(right.value as? String)
            let invalid = "1..2"
            replace(right, with: invalid, in: app)
            waitForDraftStatus("1 change", in: app)
            XCTAssertFalse(app.buttons["settings.apply"].isEnabled)

            chooseExtruder("Left nozzle", selector: item.selector)
            XCTAssertEqual(left.value as? String, originalLeft)
            XCTAssertFalse(right.exists, "The invalid Right entry is hidden before Review")
            if item.scope == "printer" {
                let panel = app.otherElements.matching(identifier: "settings.panel").firstMatch
                XCTAssertEqual(panel.frame.midX, app.frame.midX, accuracy: 8,
                               "Motion starts in the actual centered Printer sheet")
            }

            app.buttons["settings.review-errors"].tap()
            waitForSingleSettingsPanel(in: app)
            let selected = extruderSegment(item.selector, "Right nozzle", in: app)
            expectation(for: NSPredicate(format: "exists == true AND selected == true"), evaluatedWith: selected)
            waitForExpectations(timeout: 5)
            XCTAssertTrue(right.waitForExistence(timeout: 10))
            XCTAssertTrue(right.isHittable, "Review reveals the owning entry without another selector tap or scroll")
            XCTAssertEqual(right.value as? String, invalid, "Review must preserve the exact invalid raw text")
            XCTAssertTrue(app.staticTexts["settings.error." + item.key + ".\(item.rightIndex)"].exists)
            XCTAssertEqual(app.textFields["settings.search"].value as? String, item.key)
            let unrelatedSelector = item.scope == "process" ? "settings.motion-extruder" : "settings.process-extruder"
            XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", unrelatedSelector + ".")).firstMatch.exists)
            XCTAssertFalse(app.buttons["settings.material"].exists)
            XCTAssertEqual(app.staticTexts["settings.search.scope"].label, "Results from all settings")
            XCTAssertFalse(app.buttons["settings.page.process.quality"].isSelected)
            XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
            waitForDraftStatus("1 change", in: app)
            screenshot("overhaul-review-" + item.scope + "-right-invalid")

            app.buttons["settings.discard"].tap()
            waitForDraftStatus("No changes", in: app)
            XCTAssertEqual(right.value as? String, originalRight)
            chooseExtruder("Left nozzle", selector: item.selector)
            XCTAssertEqual(left.value as? String, originalLeft)
            XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
        }
        app.buttons["settings.close"].tap()
        XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 10),
                      "Discard leaves a clean session that closes without a confirmation")
    }

    func testPrepareProfileEntriesOpenDirectChoicesAndCancelPreservesSlots() throws {
        continueAfterFailure = false
        let app = launchSettings()
        app.buttons["settings.close"].tap()
        // Process, filament and printer entries are menus (spec 2.2); their
        // "…" items open the full chooser on the right section.
        openProfileSheet("profiles.process.open", item: "Browse process presets…", in: app)
        let firstProcess = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profiles.preset.")).firstMatch
        waitEnabled(firstProcess)
        XCTAssertTrue(app.buttons["profiles.section.process"].isSelected)
        XCTAssertTrue(firstProcess.isHittable, "Process entry opens the quality list directly")
        XCTAssertTrue(app.staticTexts["System presets"].exists)
        screenshot("35-prepare-process-chooser")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))

        openProfileSheet("profiles.filament.open", item: "Add or remove filaments…", in: app)
        let firstFilament = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profiles.preset.")).firstMatch
        waitEnabled(firstFilament)
        XCTAssertTrue(app.buttons["profiles.section.filament"].isSelected)
        XCTAssertTrue(firstFilament.isHittable, "Filament entry opens its compatible preset list directly")
        XCTAssertTrue(app.buttons["profiles.filament.slot.1"].isSelected)
        XCTAssertFalse(app.buttons["profiles.filament.slot.2"].exists)
        screenshot("36-prepare-filament-chooser")
        app.buttons["profiles.filament.add"].tap()
        XCTAssertTrue(app.buttons["profiles.filament.slot.2"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["profiles.filament.slot.2"].isSelected)
        XCTAssertFalse(app.buttons["profiles.apply"].isEnabled, "A new empty filament slot blocks Apply")
        firstFilament.tap()
        waitEnabled(app.buttons["profiles.apply"])
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))
        openProfileSheet("profiles.filament.open", item: "Add or remove filaments…", in: app)
        waitEnabled(app.buttons["profiles.filament.add"])
        XCTAssertFalse(app.buttons["profiles.filament.slot.2"].exists, "Cancel must not add the pending slot to the project")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))

        openProfileSheet("profiles.printer.open", item: "Select or remove printers…", in: app)
        waitEnabled(app.buttons["profiles.section.printer"])
        XCTAssertTrue(app.buttons["profiles.section.printer"].isSelected)
        let currentNozzle = app.buttons["profiles.printer.Bambu Lab H2C 0.4 nozzle"]
        let choices = app.descendants(matching: .any).matching(identifier: "profiles.choices").firstMatch
        for _ in 0..<12 {
            if currentNozzle.exists && currentNozzle.isHittable { break }
            // A full swipe skips the expanded model's middle nozzle choices;
            // virtualized List rows then disappear from the element query.
            let downward = currentNozzle.exists && currentNozzle.frame.midY < choices.frame.minY
            let start = choices.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: downward ? 0.3 : 0.7))
            let end = choices.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: downward ? 0.6 : 0.4))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTAssertTrue(currentNozzle.isHittable,
                      "The selected model exposes its real nozzle preset choices; exists=\(currentNozzle.exists)\n" + app.debugDescription)
        XCTAssertTrue(currentNozzle.isSelected || currentNozzle.label.contains("0.4 mm nozzle"))
        XCTAssertTrue(app.staticTexts["Bambu Lab H2C"].exists)
        screenshot("37-prepare-printer-nozzle-chooser")
        app.buttons["Cancel"].tap()
    }

    /// The reviewed chooser path for project filaments (spec 2.2.2): add a
    /// searched preset, replace slot 2 from its own row menu, remove it again,
    /// and slot 1 never changes. The one-tap "+" / "−" with Undo is covered by
    /// StudioRedesignSidebarUITests.testFilamentPlusAddsInOneTapAndMinusExplainsWhenObjectsExist.
    func testProjectFilamentHeaderAddsReplacesAndRemovesWithoutChangingFirstSlot() throws {
        continueAfterFailure = false
        let app = launchSettings(keyboardPolicy: "connected")
        app.buttons["settings.close"].tap()
        let first = app.inspectorButton("profiles.filament.open")
        waitEnabled(first)
        // The filament field's value is its preset name (StudioMenuField).
        let original = try XCTUnwrap(first.value as? String)
        openProfileSheet("profiles.filament.manage", item: "Add or remove filaments…", in: app)
        waitEnabled(app.buttons["profiles.filament.add"]); app.buttons["profiles.filament.add"].tap()
        XCTAssertTrue(app.buttons["profiles.filament.slot.2"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["profiles.filament.slot.2"].isSelected)
        XCTAssertFalse(app.buttons["profiles.apply"].isEnabled, "A new empty filament slot blocks Apply")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(first.value as? String, original)
        XCTAssertFalse(app.inspectorButton("profiles.filament.open.2").exists, "Cancel adds no slot")
        func selectPreset(_ query: String) -> String {
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 10)); search.tap()
            app.typeKey("a", modifierFlags: .command); app.typeText(query)
            let choice = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND enabled == true", "profiles.preset.")).firstMatch
            waitEnabled(choice); let identity = choice.identifier
            choice.tap(); waitEnabled(app.buttons["profiles.apply"])
            return identity
        }
        openProfileSheet("profiles.filament.manage", item: "Add or remove filaments…", in: app)
        waitEnabled(app.buttons["profiles.filament.add"]); app.buttons["profiles.filament.add"].tap()
        XCTAssertTrue(app.buttons["profiles.filament.slot.2"].waitForExistence(timeout: 10))
        let added = selectPreset("Generic PETG")
        app.buttons["profiles.apply"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 30))
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").waitForExistence(timeout: 30))
        XCTAssertEqual(first.value as? String, original)
        // Slot 2's own menu opens the chooser on slot 2.
        openProfileSheet("profiles.filament.open.2", item: "Add or remove filaments…", in: app)
        waitEnabled(app.buttons["profiles.filament.add"])
        XCTAssertTrue(app.buttons["profiles.filament.slot.2"].isSelected)
        XCTAssertTrue(app.buttons[added].isSelected)
        let replacement = selectPreset("Bambu PLA Basic")
        XCTAssertNotEqual(added, replacement)
        app.buttons["profiles.apply"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 30))
        XCTAssertEqual(first.value as? String, original)
        openProfileSheet("profiles.filament.open.2", item: "Add or remove filaments…", in: app)
        waitEnabled(app.buttons["profiles.filament.add"])
        XCTAssertTrue(app.buttons[replacement].isSelected)
        screenshot("overhaul-project-filament-replacement")
        app.buttons["profiles.filament.actions"].tap()
        // The chooser's actions menu item (menu items expose labels only; the
        // sidebar's − shares the `profiles.filament.remove` identifier).
        let remove = app.buttons["Remove filament 2"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5)); XCTAssertTrue(remove.isEnabled); remove.tap()
        XCTAssertFalse(app.buttons["profiles.filament.slot.2"].exists)
        waitEnabled(app.buttons["profiles.apply"]); app.buttons["profiles.apply"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 30))
        XCTAssertEqual(first.value as? String, original)
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").waitForNonExistence(timeout: 10))
        screenshot("overhaul-project-filament-remove-preserves-first")
    }


    func testThirdPartyFilamentSearchKeepsPendingSelectionAndCancelsCleanly() throws {
        continueAfterFailure = false
        let app = launchSettings(hardwareKeyboard: false,keyboardPolicy: "disconnected")
        app.buttons["settings.close"].tap()
        // The default H2C catalogue intentionally has no stock eSUN preset.
        // Select its supported X1 Carbon setup through the same native chooser
        // a person uses; no startup fixture or compatibility override is added.
        openProfileSheet("profiles.printer.open",item: "Select or remove printers…",in: app)
        let printerSearch = app.searchFields["Search printers"]
        XCTAssertTrue(printerSearch.waitForExistence(timeout: 5)); printerSearch.tap()
        printerSearch.typeText("X1 Carbon")
        let model = app.descendants(matching: .any).matching(identifier: "profiles.model.model:Bambu Lab X1 Carbon").firstMatch
        XCTAssertTrue(model.waitForExistence(timeout: 10)); model.tap()
        let printer = app.buttons["profiles.printer.Bambu Lab X1 Carbon 0.4 nozzle"]
        waitEnabled(printer); printer.tap()
        let selectedPrinter = app.descendants(matching: .any).matching(identifier: "profiles.printer.current").firstMatch
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _,_ in
            selectedPrinter.value as? String == "Bambu Lab X1 Carbon 0.4 nozzle"
        },object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected],timeout: 15),.completed, "The supported exact printer setup must be selected")
        waitEnabled(app.buttons["profiles.apply"]); app.buttons["profiles.apply"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 30))
        waitEnabled(app.inspectorButton("profiles.printer.open"))
        XCTAssertTrue((app.inspectorButton("profiles.printer.open").value as? String)?.contains("X1 Carbon") == true)
        let projectSlot = app.inspectorButton("profiles.filament.open")
        waitEnabled(projectSlot)
        let original = try XCTUnwrap(projectSlot.value as? String)
        openProfileSheet("profiles.filament.open",item: "Add or remove filaments…",in: app)
        let current = app.staticTexts["profiles.filament.current"]
        XCTAssertTrue(current.waitForExistence(timeout: 10))
        let pending = current.label
        let vendor = app.buttons["profiles.filament.vendor"]
        waitEnabled(vendor)
        XCTAssertEqual(vendor.value as? String,"Generic", "The saved browse filter must differ from the searched vendor")
        let search = app.searchFields["Search filaments"]
        XCTAssertTrue(search.waitForExistence(timeout: 5)); search.tap()
        search.typeText("eS"); search.typeText("UN")
        XCTAssertEqual(search.value as? String,"eSUN", "Verify the actual native query before checking the projection")
        let match = app.buttons["profiles.preset.eSUN PLA+ @BBL X1C"]
        let found = match.waitForExistence(timeout: 10)
        screenshot("third-party-filament-cached-projection-search")
        XCTAssertTrue(found, "The compatible eSUN X1C preset must remain searchable outside the saved Generic vendor")
        XCTAssertTrue(match.isHittable)
        XCTAssertEqual(current.label,pending, "Typing/filter projection must not select a preset")
        app.buttons["profiles.cancel"].tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 10)); waitEnabled(projectSlot)
        XCTAssertEqual(projectSlot.value as? String,original, "Cancel preserves the applied project slot")
    }

    /// Exercise real on-screen keys, without XCTest's hardware-keyboard text transport.
    private func typeFilamentSoftwareQuery(in app: XCUIApplication, search: XCUIElement) {
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "The software keyboard must be present before typing")
        XCTAssertGreaterThan(keyboard.frame.height, 200)
        for letter in "Bambu pla basic" {
            let key = letter == " " ? keyboard.keys["space"] :
                keyboard.keys.matching(NSPredicate(format: "label ==[c] %@", String(letter))).firstMatch
            XCTAssertTrue(key.waitForExistence(timeout: 5), "Missing software key \(letter)")
            XCTAssertTrue(key.isHittable, "Software key \(letter) must be visible")
            key.tap()
            XCTAssertTrue(keyboard.exists, "The software keyboard must remain open after each key")
        }
        XCTAssertEqual(search.value as? String, "Bambu pla basic", "The actual native query must match all key taps")
        XCTAssertTrue(keyboard.exists)
        XCTAssertGreaterThan(keyboard.frame.height, 200)
    }

    func testFilamentChooserFiltersByMetadataAndSearchesAcrossVendors() throws {
        continueAfterFailure = false
        let app = launchSettings(hardwareKeyboard: false, keyboardPolicy: "disconnected")
        app.buttons["settings.close"].tap()
        openProfileSheet("profiles.filament.open", item: "Add or remove filaments…", in: app)
        let vendor = app.buttons["profiles.filament.vendor"]
        let material = app.buttons["profiles.filament.type"]
        waitEnabled(vendor)
        let current = app.staticTexts["profiles.filament.current"]
        XCTAssertTrue(current.waitForExistence(timeout: 10))
        let currentSelection = current.label
        XCTAssertEqual(vendor.value as? String, "Generic", "The chooser starts with the selected filament's actual vendor")
        XCTAssertEqual(material.value as? String, "PLA", "The chooser starts with the selected filament's actual material")
        for filter in [vendor, material] {
            XCTAssertTrue(filter.isHittable, "Filament filters are immediately reachable")
            XCTAssertGreaterThanOrEqual(filter.frame.width, 44)
            XCTAssertGreaterThanOrEqual(filter.frame.height, 44)
        }
        func resultCount() throws -> Int {
            let count = app.staticTexts["profiles.filament.result-count"]
            XCTAssertTrue(count.waitForExistence(timeout: 5))
            let number = try XCTUnwrap(count.label.split(separator: " ").first)
            return try XCTUnwrap(Int(number))
        }
        let filteredCount = try resultCount()
        XCTAssertGreaterThan(filteredCount, 0)
        screenshot("41-filament-chooser-filtered")
        vendor.tap()
        app.buttons["All vendors"].tap()
        XCTAssertEqual(vendor.value as? String, "All vendors")
        XCTAssertGreaterThan(try resultCount(), filteredCount,
                             "Removing the vendor filter exposes additional compatible PLA presets")
        vendor.tap()
        app.buttons["Generic"].tap()
        XCTAssertEqual(try resultCount(), filteredCount)
        let searchField = app.searchFields["Search filaments"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 5))
        XCTAssertTrue(searchField.isHittable, "The chooser exposes search without scrolling through presets")
        searchField.tap()
        typeFilamentSoftwareQuery(in: app, search: searchField)
        XCTAssertTrue(app.staticTexts["Searching all vendors and materials"].waitForExistence(timeout: 5))
        let matches = app.buttons.matching(NSPredicate(format:
            "identifier BEGINSWITH %@", "profiles.preset.Bambu PLA Basic"))
        expectation(for: NSPredicate { _, _ in matches.count > 0 }, evaluatedWith: app)
        waitForExpectations(timeout: 10)
        XCTAssertGreaterThan(try resultCount(), 0, "Search finds another vendor without changing the saved browse filters")
        XCTAssertTrue(matches.firstMatch.isHittable, "A search match is visible without scrolling past routing controls")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists, "This capture verifies search while the software keyboard is open")
        XCTAssertLessThanOrEqual(matches.firstMatch.frame.maxY, keyboard.frame.minY,
                                 "The complete preset row remains above the software keyboard")
        XCTAssertFalse(app.descendants(matching: .any)["profiles.filament.routing"].exists,
                       "Unrelated routing controls must not displace active search results")
        XCTAssertEqual(current.label, currentSelection, "Filtering and searching do not change the pending filament selection")
        screenshot("42-filament-chooser-global-search")
        // Finish native search before leaving its sheet. A following launch
        // must not inherit an unfinished software-keyboard transition.
        let finishSearch = app.buttons["profiles.search.done"]
        XCTAssertTrue(finishSearch.waitForExistence(timeout: 5))
        finishSearch.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        app.buttons["profiles.cancel"].tap()
        XCTAssertTrue(vendor.waitForNonExistence(timeout: 10))
        waitEnabled(app.inspectorButton("profiles.filament.open"))
    }

    func testFilamentSearchScrollDismissalKeepsCompactStructureUntilDone() throws {
        continueAfterFailure = false
        let app = launchSettings(hardwareKeyboard: false, keyboardPolicy: "disconnected")
        app.buttons["settings.close"].tap()
        openProfileSheet("profiles.filament.open", item: "Add or remove filaments…", in: app)
        let current = app.staticTexts["profiles.filament.current"]
        XCTAssertTrue(current.waitForExistence(timeout: 10))
        let originalPreset = current.value as? String
        let search = app.searchFields["Search filaments"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        let keyboard = app.keyboards.firstMatch
        // XCTest can type through hardware input while Search remains focused.
        // Require actual software keys BEFORE typing, so a simulator keyboard
        // configuration failure cannot be mistaken for scroll-dismissal failure.
        let softwareKeys = keyboard.waitForExistence(timeout: 5)
        if !softwareKeys {
            screenshot("profile-search-missing-software-keyboard-before-typing")
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "profile-search-missing-software-keyboard-before-typing-tree"
            tree.lifetime = .keepAlways; add(tree)
        }
        XCTAssertTrue(softwareKeys,
                      "Native Search requires visible software keys before the dismissal scenario; check Simulator hardware-keyboard connection")
        XCTAssertGreaterThan(keyboard.frame.height, 200, "Exercise real software keys before typing")
        typeFilamentSoftwareQuery(in: app, search: search)
        let matches = app.buttons.matching(NSPredicate(format:
            "identifier BEGINSWITH %@", "profiles.preset.Bambu PLA Basic"))
        XCTAssertTrue(matches.firstMatch.waitForExistence(timeout: 10))
        let anchorID = matches.firstMatch.identifier
        XCTAssertFalse(anchorID.isEmpty)
        let anchor = app.buttons[anchorID]
        let choices = app.collectionViews["profiles.choices"]
        let metadata = app.staticTexts["profiles.filament.result-count"]
        XCTAssertTrue(choices.waitForExistence(timeout: 5))
        XCTAssertTrue(metadata.waitForExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(keyboard.frame.height, 200, "Exercise dismissal of real software keys")
        XCTAssertTrue(anchor.isHittable)
        XCTAssertLessThanOrEqual(anchor.frame.maxY, keyboard.frame.minY)
        XCTAssertFalse(app.buttons["profiles.section.filament"].exists)
        XCTAssertFalse(app.buttons["profiles.filament.create"].exists)
        let listTop = choices.frame.minY
        let navigation = app.navigationBars.firstMatch
        let listTopOffset = listTop - navigation.frame.maxY
        let anchorOffset = anchor.frame.minY - listTop
        let currentTopOffset = current.frame.minY - navigation.frame.maxY
        let countLabel = metadata.label
        screenshot("profile-search-scroll-keyboard")

        // Pull down inside the actual List, starting at its top results.
        // This dismisses the keyboard interactively and lets the top bounce
        // settle; it must not insert browse chrome into the same gesture.
        for _ in 0..<2 where keyboard.exists {
            let listFrame = choices.frame
            let start = CGPoint(x: listFrame.minX + listFrame.width * 0.15,
                                y: listFrame.minY + min(70, listFrame.height * 0.25))
            let endY = min(app.frame.maxY - 60,
                           start.y + max(200, keyboard.frame.height * 0.65))
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: start.x, dy: start.y))
                .press(forDuration: 0.05,
                       thenDragTo: origin.withOffset(CGVector(dx: start.x, dy: endY)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
            _ = keyboard.waitForNonExistence(timeout: 3)
        }
        screenshot("profile-search-scroll-after-drag")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5),
                      "The real scroll gesture must end software-keyboard focus")
        XCTAssertEqual(search.value as? String, "Bambu pla basic")
        XCTAssertFalse(app.buttons["profiles.section.filament"].exists,
                       "Keyboard dismissal must not reinsert the scope tabs")
        XCTAssertFalse(app.buttons["profiles.filament.create"].exists,
                       "Keyboard dismissal must not prepend the New/Import section")
        XCTAssertFalse(app.buttons["profiles.filament.routing"].exists)
        XCTAssertEqual(metadata.label, countLabel)
        XCTAssertEqual(current.value as? String, originalPreset)
        let stablePosition = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            choices.exists && current.exists && anchor.exists && anchor.isHittable &&
            abs((choices.frame.minY - navigation.frame.maxY) - listTopOffset) <= 2 &&
            abs((current.frame.minY - navigation.frame.maxY) - currentTopOffset) <= 2 &&
            abs((anchor.frame.minY - choices.frame.minY) - anchorOffset) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stablePosition], timeout: 5), .completed,
                       "After the top bounce settles, the result and header retain their positions")

        let done = app.buttons["profiles.search.done"]
        XCTAssertTrue(done.exists && done.isHittable,
                      "Explicit Done remains available after keyboard-only dismissal")
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["profiles.section.filament"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["profiles.filament.create"].waitForExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "Bambu pla basic",
                       "Ending search presentation must not clear the query")
        XCTAssertEqual(current.value as? String, originalPreset)
        XCTAssertTrue(anchor.exists)
        screenshot("profile-search-scroll-explicit-done")
        app.buttons["profiles.cancel"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))
    }

    func testFilamentRoutingDisclosurePreservesDraftAcrossSearchAndCancel() throws {
        continueAfterFailure = false
        let app = launchSettings(hardwareKeyboard: false, keyboardPolicy: "disconnected")
        app.buttons["settings.close"].tap()
        openProfileSheet("profiles.filament.open", item: "Add or remove filaments…", in: app)
        let choices = app.collectionViews["profiles.choices"]
        let routing = app.buttons["profiles.filament.routing"]
        let grouping = app.buttons["profiles.filament.grouping"]
        let nozzle = app.buttons["profiles.filament.nozzle"]
        let flow = app.buttons["profiles.filament.flow"]
        let current = app.staticTexts["profiles.filament.current"]
        func captureRouting(_ name: String) {
            screenshot(name)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = name + "-accessibility"; tree.lifetime = .keepAlways; add(tree)
        }
        func reveal(_ control: XCUIElement, towardTopWhenAbsent: Bool = false) {
            XCTAssertTrue(choices.waitForExistence(timeout: 5))
            // The native List creates offscreen routing rows lazily. Reveal a
            // complete real row before touching it; a wait cannot scroll it.
            for _ in 0..<5 {
                // Native List buttons include the full row width.
                // The last row can end exactly at the List's bottom. Excluding
                // two points vertically would reject a fully visible native row.
                let viewport = choices.frame.insetBy(dx: -1, dy: 0)
                if control.exists && control.isHittable && viewport.contains(control.frame) { return }
                let moveDown = control.exists ? control.frame.minY < viewport.minY : towardTopWhenAbsent
                let distance = min(viewport.height * 0.45,
                                   control.exists ? max(50, abs(control.frame.midY - viewport.midY)) : viewport.height * 0.45)
                let startY: CGFloat = moveDown ? 0.28 : 0.72
                let endY = startY + (moveDown ? distance : -distance) / choices.frame.height
                choices.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: startY))
                    .press(forDuration: 0.05, thenDragTo: choices.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: endY)),
                           withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            captureRouting("43-routing-reveal-failure")
            XCTFail("The actual routing control must be fully visible and hittable: " + control.identifier)
        }
        reveal(routing)
        let initialLabel = routing.label
        let originalPreset = current.value as? String
        XCTAssertNotNil(originalPreset)
        XCTAssertFalse(grouping.exists, "A valid setup starts with a compact routing summary")
        routing.tap()
        reveal(grouping); XCTAssertTrue(grouping.isEnabled)
        let originalGroupingLabel = grouping.label
        grouping.tap(); app.buttons["Custom"].tap()
        XCTAssertTrue(grouping.label.hasSuffix(", Custom"), grouping.label)
        captureRouting("43a-routing-custom-before-scroll")
        reveal(nozzle); XCTAssertTrue(nozzle.isEnabled)
        nozzle.tap(); app.buttons["Right Extruder"].tap()
        reveal(nozzle)
        XCTAssertTrue(nozzle.label.hasSuffix(", Right Extruder"), nozzle.label)
        let draftNozzleLabel = nozzle.label
        reveal(flow); XCTAssertTrue(flow.isEnabled)
        let draftFlowLabel = flow.label
        captureRouting("43b-routing-explicit-nozzle-draft")

        let search = app.searchFields["Search filaments"]
        search.tap(); typeFilamentSoftwareQuery(in: app, search: search)
        let match = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profiles.preset.Bambu PLA Basic")).firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: 10)); XCTAssertTrue(match.isHittable)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(match.frame.maxY, keyboard.frame.minY,
                                 "The complete real search result remains above the software keyboard")
        XCTAssertFalse(routing.exists)
        XCTAssertEqual(current.value as? String, originalPreset, "Search must not select a different preset")
        let done = app.buttons["profiles.search.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5)); XCTAssertTrue(done.isHittable)
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "Done dismisses the actual software keyboard")
        XCTAssertEqual(search.value as? String, "Bambu pla basic", "Done ends native focus without clearing the query")
        XCTAssertTrue(match.exists); XCTAssertFalse(routing.exists, "A nonempty query still shows search results")
        XCTAssertEqual(current.value as? String, originalPreset)

        // Clear the native search field, then explicitly finish searching.
        // Clear alone intentionally keeps the compact keyboard-focused layout.
        search.tap()
        let clear = search.buttons["Clear text"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5)); clear.tap()
        XCTAssertFalse(app.staticTexts["Searching all vendors and materials"].exists)
        // The native clear action may already end search presentation. If it
        // retains focus, explicitly finish through the same visible Done action.
        if done.waitForExistence(timeout: 1) { XCTAssertTrue(done.isHittable); done.tap() }
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "Returning to routing leaves no software keyboard over the controls")
        XCTAssertTrue(app.buttons["profiles.apply"].exists, "Done must preserve the profile sheet and its draft")
        // Returning from search starts at the top. Reveal the preserved parent
        // disclosure before looking for its lazily created children below it.
        reveal(routing)
        reveal(grouping)
        XCTAssertTrue(grouping.label.hasSuffix(", Custom"), "Clear and Done restore the exact pending grouping: " + grouping.label)
        reveal(nozzle)
        XCTAssertEqual(nozzle.label, draftNozzleLabel, "The pending Right Extruder assignment survives search")
        reveal(flow)
        XCTAssertEqual(flow.label, draftFlowLabel, "The pending flow survives search")
        XCTAssertEqual(current.value as? String, originalPreset, "Done must not select or apply a preset")
        captureRouting("43-filament-routing-restored-draft")
        app.buttons["profiles.cancel"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))
        openProfileSheet("profiles.filament.open", item: "Add or remove filaments…", in: app)
        reveal(routing)
        XCTAssertEqual(routing.label, initialLabel, "Sheet Cancel leaves the project's original grouping intact")
        XCTAssertEqual(current.value as? String, originalPreset, "Sheet Cancel preserves the original exact preset")
        routing.tap(); reveal(grouping); XCTAssertTrue(grouping.isEnabled)
        XCTAssertEqual(grouping.label, originalGroupingLabel)
        app.buttons["profiles.cancel"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))
    }

    func testDuplicateObjectPersistsAndUndoRestoresCount() throws {
        continueAfterFailure = false
        let app = launchSettings(loadSample: true)
        app.buttons["settings.close"].tap()
        // Clone is on the selected-object bar (redesign spec 2.3.3).
        selectObject(in: app)
        waitEnabled(app.buttons["object.duplicate"])
        app.buttons["object.duplicate"].tap()
        waitObjectCount(2, in: app)
        // The edit is not in Files: "Unsaved changes" until the recovery copy
        // is written, then "Not saved to Files".
        let unsaved = NSPredicate(format: "value CONTAINS %@", "Not saved to Files")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: unsaved, object: app.buttons["document.actions"])],
                                      timeout: 30), .completed, "The Project menu says the copy isn't in Files")
        screenshot("14-duplicate-object")
        let projectRows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "project.object."))
        XCTAssertEqual(projectRows.count, 2)
        XCTAssertEqual(projectRows.allElementsBoundByIndex.filter { $0.isSelected }.count, 1,
                       "The navigator exposes exactly one selected object")
        screenshot("14b-project-object-selection")
        waitEnabled(app.buttons["document.undo"])
        app.buttons["document.undo"].tap()
        waitObjectCount(1, in: app)
        waitEnabled(app.buttons["document.redo"])
        app.buttons["document.redo"].tap()
        waitObjectCount(2, in: app)
        // Redo starts a new deferred recovery write. Visible objects alone do
        // not prove that this exact revision is committed to local recovery.
        waitDocumentState("Not saved to Files", in: app)
        app.terminate(); app.launch()
        waitEnabled(app.buttons["document.actions"])
        waitObjectCount(2, in: app)
    }
    func testWallLoopRangeMatchesCoreAndPreservesInvalidDraft() throws {
        continueAfterFailure = false
        let app = launchSettings()
        choosePage("process.strength", in: app)
        let field = app.textFields["settings.wall_loops"]
        for value in ["0", "21", "1000"] {
            replace(field, with: value, in: app)
            applySettings(in: app)
            XCTAssertEqual(field.value as? String, value)
            reopenSettings(in: app)
            choosePage("process.strength", in: app)
            XCTAssertEqual(field.value as? String, value)
            if value == "1000" { screenshot("10a-wall-loops-upper-bound") }
        }
        replace(field, with: "1001", in: app)
        XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
        screenshot("10-grouped-settings-invalid-range")
        replace(field, with: "invalid", in: app)
        XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
        app.buttons["settings.apply"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertEqual(field.value as? String, "invalid", "Invalid text remains visible for correction")
        app.buttons["settings.discard"].tap()
        waitForDraftStatus("No changes", in: app)
        XCTAssertEqual(field.value as? String, "1000")
        reopenSettings(in: app)
        choosePage("process.strength", in: app)
        XCTAssertEqual(field.value as? String, "1000", "Invalid drafts must not mutate the project")
    }
    func testGroupedSettingsApplyIsOneUndoableTransaction() throws {
        continueAfterFailure = false
        let app = launchSettings(loadSample: true)
        XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
        let initialHeight = try XCTUnwrap(app.textFields["settings.layer_height"].value as? String)
        let initialFirstHeight = try XCTUnwrap(app.textFields["settings.initial_layer_print_height"].value as? String)
        // B's sidebar shows the Process values inline on its Quality page (the
        // old read-only summary is gone): read the project values there.
        func expectSummary(_ key: String, value: String) {
            XCTAssertTrue(app.buttons["settings.page.process.quality"].isSelected, "The sidebar stays on its Quality page")
            let field = app.textFields["settings." + key]
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            expectation(for: NSPredicate(format: "value == %@", value), evaluatedWith: field)
            waitForExpectations(timeout: 10)
            // The sidebar's compact setting rows are 34 pt (StudioSize.compactSettingRow),
            // the same bound StudioRedesignSidebarUITests holds them to.
            XCTAssertGreaterThanOrEqual(field.frame.height, 33)
            XCTAssertLessThan(field.frame.maxX, app.frame.midX, "Process values stay in the landscape left sidebar")
        }
        choosePage("process.quality", in: app)
        app.buttons["settings.close"].tap()
        XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 10))
        choosePage("process.quality", in: app)
        expectSummary("layer_height", value: initialHeight)
        expectSummary("initial_layer_print_height", value: initialFirstHeight)
        screenshot("19-prepare-applied-quality-summary")
        // The grouped transaction is the full sheet (Search settings).
        reopenSettings(in: app)
        XCTAssertTrue(app.textFields["settings.layer_height"].isHittable)
        screenshot("20-process-quality-clean")
        for key in ["layer_height", "initial_layer_print_height", "wall_loops", "sparse_infill_density", "sparse_infill_pattern",
                    "enable_support", "support_type", "brim_type"] {
            let page = chooseProcessPage(for: key, in: app)
            // Row containers aren't exposed on iOS 27; each row's label is.
            let row = app.buttons["settings.label." + key]
            reveal(row, in: app)
            XCTAssertTrue(row.exists, "The desktop page " + page + " exposes " + key + " inline")
        }
        let values = [("layer_height", "0.18"), ("wall_loops", "3"), ("sparse_infill_density", "20")]
        var baseline: [String: String] = [:]
        for (key, value) in values {
            chooseProcessPage(for: key, in: app)
            let field = app.textFields["settings." + key]
            reveal(field, in: app)
            baseline[key] = try XCTUnwrap(field.value as? String)
            XCTAssertNotEqual(baseline[key], value, "Each value must change to exercise the batch")
            replace(field, with: value, in: app)
        }
        waitForDraftStatus("3 changes", in: app)
        screenshot("21-process-cross-page-drafts")
        applySettings(in: app)
        for (key, value) in values {
            chooseProcessPage(for: key, in: app)
            reveal(app.textFields["settings." + key], in: app)
            XCTAssertEqual(app.textFields["settings." + key].value as? String, value)
        }
        reopenSettings(in: app)
        for (key, value) in values {
            chooseProcessPage(for: key, in: app)
            reveal(app.textFields["settings." + key], in: app)
            XCTAssertEqual(app.textFields["settings." + key].value as? String, value,
                           "Reopening must read the committed value for " + key)
        }
        choosePage("process.quality", in: app)
        app.buttons["settings.close"].tap()
        XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 10))
        choosePage("process.quality", in: app)
        expectSummary("layer_height", value: "0.18")
        expectSummary("initial_layer_print_height", value: initialFirstHeight)
        screenshot("22-prepare-summary-applied-project-values")
        waitEnabled(app.buttons["document.undo"])
        app.buttons["document.undo"].tap()
        expectSummary("layer_height", value: initialHeight)
        expectSummary("initial_layer_print_height", value: initialFirstHeight)
        reopenSettings(in: app, closeFirst: false)
        for (key, _) in values {
            chooseProcessPage(for: key, in: app)
            reveal(app.textFields["settings." + key], in: app)
            XCTAssertEqual(app.textFields["settings." + key].value as? String, baseline[key],
                           "One Undo restores every value across the desktop pages")
        }
        waitForDraftStatus("No changes", in: app)
        choosePage("process.quality", in: app)
        app.buttons["settings.close"].tap()
        XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 10))
        waitEnabled(app.buttons["document.redo"]); app.buttons["document.redo"].tap()
        expectSummary("layer_height", value: "0.18")
        expectSummary("initial_layer_print_height", value: initialFirstHeight)
        screenshot("23-prepare-summary-redo-project-values")
    }
    func testSearchAndDiscardPreserveEditingContext() throws {
        continueAfterFailure = false
        let app = launchSettings()
        let panel = app.otherElements.matching(identifier: "settings.panel")
            .containing(.button, identifier: "settings.close").element
        let close = panel.buttons["settings.close"]
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        let baselineLayer = panel.textFields["settings.layer_height"].value as? String
        choosePage("process.strength", in: panel)
        let baselineWalls = panel.textFields["settings.wall_loops"].value as? String
        XCTAssertNotNil(baselineWalls)
        choosePage("process.quality", in: panel)
        replace(panel.textFields["settings.layer_height"], with: "0.18", in: app, within: panel)
        search("wall_loops", in: app, within: panel)
        replace(panel.textFields["settings.wall_loops"], with: "3", in: app, within: panel)
        search("layer_height", in: app, within: panel)
        XCTAssertEqual(panel.textFields["settings.layer_height"].value as? String, "0.18",
                       "Filtering must not discard a hidden draft")
        waitForDraftStatus("2 changes", in: panel)
        panel.buttons["settings.discard"].tap()
        waitForDraftStatus("No changes", in: panel)
        XCTAssertTrue(close.exists)
        XCTAssertEqual(panel.textFields["settings.search"].value as? String, "layer_height",
                       "Discard keeps the user's search context")
        XCTAssertEqual(panel.textFields["settings.layer_height"].value as? String, baselineLayer)
        search("wall_loops", in: app, within: panel)
        XCTAssertEqual(panel.textFields["settings.wall_loops"].value as? String, baselineWalls,
                       "Discard restores hidden drafts as well as the visible field")
        replace(panel.textFields["settings.wall_loops"], with: "3", in: app, within: panel)
        close.tap()
        XCTAssertTrue(app.buttons["Keep editing"].waitForExistence(timeout: 10))
        app.buttons["Keep editing"].tap()
        XCTAssertEqual(panel.textFields["settings.wall_loops"].value as? String, "3")
        XCTAssertEqual(panel.textFields["settings.search"].value as? String, "wall_loops")
        close.tap()
        XCTAssertTrue(app.buttons["Discard changes"].waitForExistence(timeout: 10))
        app.buttons["Discard changes"].tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        app.openAllSettingsSearch()
        choosePage("process.strength", in: panel)
        XCTAssertTrue(panel.textFields["settings.wall_loops"].waitForExistence(timeout: 10))
        XCTAssertEqual(panel.textFields["settings.wall_loops"].value as? String, baselineWalls,
                       "Closing with Discard must leave the engine value unchanged")
        waitForDraftStatus("No changes", in: panel)
    }
    func testSettingsCommandFFocusesSearchWithoutDiscardingNumericOrTextDrafts() throws {
        continueAfterFailure = false
        let app = launchSettings(keyboardPolicy: "connected")
        let height = app.textFields["settings.layer_height"]
        replace(height, with: "0.18", in: app)
        app.typeKey("f", modifierFlags: .command)
        app.typeText("wall_loops")
        let query = app.textFields["settings.search"]
        XCTAssertEqual(query.value as? String, "wall_loops", "Cmd-F moves actual keyboard focus to settings search")
        XCTAssertFalse(app.otherElements["numeric.keypad"].exists)
        search("layer_height", in: app)
        XCTAssertEqual(app.textFields["settings.layer_height"].value as? String, "0.18")
        chooseScope("filament", in: app)
        search("filament_vendor", in: app)
        let vendor = app.textFields["settings.filament_vendor"]
        replace(vendor, with: "Studio test vendor", in: app)
        app.typeKey("f", modifierFlags: .command)
        app.typeKey("a", modifierFlags: .command)
        app.typeText("filament_type")
        XCTAssertEqual(query.value as? String, "filament_type")
        search("filament_vendor", in: app)
        XCTAssertEqual(app.textFields["settings.filament_vendor"].value as? String, "Studio test vendor")
        XCTAssertTrue(app.buttons["settings.apply"].isEnabled)
        screenshot("overhaul-settings-search-keeps-drafts")
    }

    func testTransformToolsOpenTheirOwnFieldsAndCancelProtectsChanges() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "connected"
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        waitEnabled(app.buttons["document.actions"]); app.buttons["document.actions"].tap()
        app.buttons["Open sample project"].tap()
        // The canvas toolbar's transform tools need a selection (spec 2.3.1).
        waitEnabled(app.buttons["slice.plate"]); selectObject(in: app)
        openExactSheet(in: app, tool: "Scale")
        let scale = app.textFields["transform.scale.uniform"]
        XCTAssertTrue(scale.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["transform.position.x"].exists)
        let apply = app.buttons["transform.apply"]
        XCTAssertFalse(apply.isEnabled, "Inspecting an unchanged transform must not create an edit")
        XCTAssertGreaterThanOrEqual(scale.frame.width, 44)
        XCTAssertGreaterThanOrEqual(scale.frame.height, 44)
        scale.tap(); scale.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: (scale.value as? String ?? "").count) + "0")
        XCTAssertEqual(scale.value as? String, "0")
        XCTAssertFalse(apply.isEnabled, "The no-change guard must preserve positive-scale validation")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "transform.validation").firstMatch.exists)
        scale.typeText(XCUIKeyboardKey.delete.rawValue + "120")
        XCTAssertEqual(scale.value as? String, "120")
        XCTAssertTrue(apply.isEnabled, "A valid changed transform still enables Apply")
        let tools = app.descendants(matching: .any)["transform.tool"]
        XCTAssertTrue(tools.exists); tools.buttons["transform.tool.rotate"].tap()
        XCTAssertTrue(app.textFields["transform.rotation.x"].waitForExistence(timeout: 5))
        tools.buttons["transform.tool.move"].tap()
        XCTAssertTrue(app.textFields["transform.position.x"].waitForExistence(timeout: 5))
        tools.buttons["transform.tool.scale"].tap()
        XCTAssertEqual(app.textFields["transform.scale.uniform"].value as? String, "120")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["Keep editing"].waitForExistence(timeout: 5))
        app.buttons["Keep editing"].tap()
        XCTAssertEqual(app.textFields["transform.scale.uniform"].value as? String, "120")
        screenshot("overhaul-transform-scale-draft")
        app.buttons["Cancel"].tap(); app.buttons["Discard changes"].tap()
        openExactSheet(in: app, tool: "Scale")
        XCTAssertEqual(app.textFields["transform.scale.uniform"].value as? String, "100")
        XCTAssertFalse(apply.isEnabled, "Reopening the discarded transform has no pending change")
        app.buttons["Cancel"].tap()
        openExactSheet(in: app, tool: "Rotate")
        XCTAssertTrue(app.textFields["transform.rotation.x"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["transform.position.x"].exists)
        XCTAssertFalse(apply.isEnabled, "Opening Rotate alone must not enable a transaction")
        app.buttons["Cancel"].tap()
    }

    func testChangedProfileDraftSurvivesGestureDismissAndCancelDiscardsIt() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        XCUIDevice.shared.orientation = .landscapeLeft; app.launch()
        openProfileSheet("profiles.filament.open", item: "Add or remove filaments…", in: app)
        waitEnabled(app.buttons["profiles.filament.add"]); app.buttons["profiles.filament.add"].tap()
        XCTAssertTrue(app.buttons["profiles.filament.slot.2"].waitForExistence(timeout: 5))
        let bar = app.navigationBars.firstMatch
        bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).press(forDuration: 0.1,
            thenDragTo: bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 6)))
        XCTAssertTrue(app.buttons["profiles.apply"].exists)
        XCTAssertTrue(app.buttons["profiles.filament.slot.2"].exists)
        app.buttons["Cancel"].tap()
        openProfileSheet("profiles.filament.open", item: "Add or remove filaments…", in: app)
        XCTAssertTrue(app.staticTexts["profiles.filament.current"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["profiles.filament.slot.2"].exists)
        app.buttons["Cancel"].tap()
    }

    func testImportEditSliceAndLandscapeLayout() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let documents = app.buttons["document.actions"]
        waitEnabled(documents)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        screenshot("01-empty-landscape")
        documents.tap()
        app.buttons["Open sample project"].tap()
        let slice = app.buttons["Slice plate"].firstMatch
        waitEnabled(slice)
        waitDocumentState("Saved on this iPad", in: app)
        screenshot("02-prepare-landscape")
        let fit = app.buttons["camera.fit"]
        XCTAssertTrue(fit.isHittable, "Fit is directly available on the canvas")
        XCTAssertGreaterThanOrEqual(fit.frame.height, 44)
        fit.tap()
        screenshot("02b-prepare-fit-model")
        // Move is a canvas toolbar tool; it needs a selected object.
        openExactSheet(in: app)
        let x = app.textFields["transform.position.x"]
        XCTAssertTrue(x.waitForExistence(timeout: 10))
        x.tap()
        app.typeKey("a", modifierFlags: .command)
        x.typeText("130")
        XCTAssertEqual(Double(x.value as? String ?? ""), 130)
        app.buttons["Apply"].tap()
        waitEnabled(app.buttons["document.undo"])
        app.buttons["document.undo"].tap()
        waitEnabled(slice)
        slice.tap()
        // Slicing opens Preview; the layer slider is an Other element on iOS 27.
        let layer = app.descendants(matching: .any)["preview.layer"]
        XCTAssertTrue(layer.waitForExistence(timeout: 180), app.debugDescription)
        screenshot("03-preview-landscape")
        app.buttons["Previous layer"].tap()
        screenshot("04-preview-layer-step")
        documents.tap()
        // Export G-code… sits in the Project menu's Export submenu.
        let export = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
                                                      "document.export-gcode", "Export G-code…")).firstMatch
        // Preview has its own Export button; open the Project menu's submenu by identity.
        if !export.waitForExistence(timeout: 3) { app.studioDocumentExportSubmenu.tap() }
        waitEnabled(export)
        export.tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 15))
        screenshot("04b-gcode-files-export")
        app.buttons["Cancel"].tap()
        // Files is a remote controller; keyboard focus returns only after its
        // dismissal, which can finish after the Cancel tap reports idle.
        XCTAssertTrue(app.buttons["Cancel"].waitForNonExistence(timeout: 10))
        expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: documents)
        waitForExpectations(timeout: 10)
        app.typeKey("1", modifierFlags: .command)
        waitSelected("prepare", in: app)
        openExactSheet(in: app)
        XCTAssertTrue(app.buttons["Apply"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Apply"].isEnabled, "Inspecting an unchanged transform must preserve the current slice")
        // The changed-transform invalidation check must make a real edit.
        // A no-op Apply is intentionally disabled; Cancel preservation has
        // separate coverage in StudioKeyboardTests.
        XCTAssertTrue(x.waitForExistence(timeout: 10))
        x.tap()
        app.typeKey("a", modifierFlags: .command)
        x.typeText("130")
        XCTAssertEqual(Double(x.value as? String ?? ""), 130)
        waitEnabled(app.buttons["Apply"])
        screenshot("04c-changed-transform-before-apply")
        app.buttons["Apply"].tap()
        XCTAssertTrue(app.buttons["transform.apply"].waitForNonExistence(timeout: 10))
        waitEnabled(slice)
        // A committed edit invalidates the old slice: the split button no
        // longer reads "Sliced". Preview then slices again on entry.
        XCTAssertEqual(slice.label, "Slice plate", "A committed edit must invalidate the old slice")
        app.typeKey("2", modifierFlags: .command)
        waitSelected("preview", in: app)
        XCTAssertTrue(layer.waitForExistence(timeout: 180), "Entering Preview slices the edited plate again")
        app.buttons["workspace.prepare"].tap()
        XCUIDevice.shared.orientation = .landscapeRight
        XCTAssertTrue(app.buttons["process.options"].waitForExistence(timeout: 10))
        XCTAssertGreaterThan(app.frame.width, app.frame.height, "The workspace remains landscape")
        screenshot("05-prepare-landscape-right")
        app.typeKey("3", modifierFlags: .command)
        waitSelected("device", in: app)
        screenshot("07-device-status")
        XCTAssertTrue(app.buttons["Back to Prepare"].exists)
        XCUIDevice.shared.orientation = .landscapeLeft
    }
}
