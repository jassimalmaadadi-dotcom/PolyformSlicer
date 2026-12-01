import XCTest
import UIKit

/// Uses the production Files importer (canvas Add › Import model…) and an
/// isolated real local cube project. Cancels both picker presentations; no
/// provider file is selected or written.
@MainActor final class StudioProjectImportUITests: XCTestCase {
    func testImportModelPresentsFilesAndCancelPreservesProjectWithoutReplay() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator Files presentation only; no physical-device qualification.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        let deadline = ProcessInfo.processInfo.systemUptime + 100
        var capturedFailure = false
        addTeardownBlock { @MainActor in app.terminate() }

        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "project-import-" + name; shot.lifetime = .keepAlways; add(shot)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "project-import-" + name + "-tree"; tree.lifetime = .keepAlways; add(tree)
        }
        func check(_ condition: Bool, _ message: String) throws {
            guard condition else {
                if !capturedFailure { capturedFailure = true; capture("failure") }
                XCTFail(message)
                throw NSError(domain: "StudioProjectImport", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
        func wait(_ predicate: NSPredicate, on element: XCUIElement,
                  timeout: TimeInterval = 10, _ message: String) throws {
            let remaining = min(timeout, deadline - ProcessInfo.processInfo.systemUptime)
            try check(remaining > 0, "The import journey exceeded its 100-second budget")
            let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: remaining)
            try check(result == .completed, message)
        }
        func tap(_ element: XCUIElement, _ message: String) throws {
            try wait(NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                     on: element, message)
            element.tap()
        }

        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        try wait(NSPredicate(format: "exists == true AND enabled == true"), on: app.buttons["slice.plate"],
                 timeout: 30, "The isolated real cube must finish opening")
        try wait(NSPredicate(format: "exists == true"), on: app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "Saved on this iPad")).firstMatch,
                 "The existing project must have completed recovery before importing")
        try check(app.frame.width > app.frame.height, "Run the import journey in landscape")
        try check(app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "UI test cube")).firstMatch.exists && app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "3D build plate", "1 object")).firstMatch.exists,
                  "The test begins with the actual cube project and one object")
        let undoBefore = app.buttons["document.undo"].isEnabled
        let redoBefore = app.buttons["document.redo"].isEnabled
        let setupIDs = ["profiles.printer.open", "profiles.process.open", "profiles.filament.open"]
        var setupBefore: [String: String] = [:]
        for id in setupIDs {
            let control = app.inspectorButton(id)   // each preset is on its own inspector tab
            try check(control.exists, "The existing setup must be visible before the import: " + id)
            setupBefore[id] = control.label
        }

        let addMenu = app.buttons["tool.add"]
        let importItem = app.buttons["Import model…"]
        let cancel = app.buttons["Cancel"].firstMatch
        let plate = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        // The calm redesign imports from the canvas Add menu (the Project
        // navigator sheet is gone); the Files picker is the same production one.
        func openImport() throws {
            try tap(addMenu, "Open the canvas Add menu")
            try tap(importItem, "One explicit Import model tap must open the production Files picker")
        }
        func checkWorkspace() throws {
            try wait(NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                     on: app.buttons["document.actions"], "The workspace must regain presentation ownership")
            try check(app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "UI test cube")).firstMatch.exists && app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "3D build plate", "1 object")).firstMatch.exists
                && app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "Saved on this iPad")).firstMatch.exists, "Cancel must preserve project title, count and saved state")
            try check(app.buttons["document.undo"].isEnabled == undoBefore
                && app.buttons["document.redo"].isEnabled == redoBefore, "Cancel must not add or discard history")
            try check(app.buttons["workspace.prepare"].isSelected, "Cancel preserves the Prepare workspace")
            for id in setupIDs { try check(app.inspectorButton(id).label == setupBefore[id], "Cancel preserves setup: " + id) }
        }

        let originalPlate = plate.value as? String
        capture("01-before-import")
        for attempt in 1...2 {
            try openImport()
            try wait(NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), on: cancel,
                     "The real system Files importer must appear")
            try check(!importItem.exists, "The Add menu must not stay open under the Files picker")
            capture("02-files-presented-attempt-\(attempt)")
            cancel.tap() // No file selection or provider write.
            try wait(NSPredicate(format: "exists == false"), on: cancel, "Cancel must dismiss the actual Files picker")
            try checkWorkspace()
            try check(plate.value as? String == originalPlate, "Cancel must preserve the plate's objects")
            let replay = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: cancel)
            replay.isInverted = true
            try check(XCTWaiter.wait(for: [replay], timeout: 1) == .completed,
                      "A consumed import intent must not replay later")
        }
        capture("03-workspace-after-two-cancellations")
        #endif
    }

    /// Import STEP (desktop StepMeshDialog): the sheet shows over the cube
    /// project with its detail and split choices; Cancel keeps the project.
    func testImportSTEPSheetCancelKeepsTheProject() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator fixture only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_IMPORT_FIXTURE"] = "step"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let importButton = app.buttons["import.step.import"]
        XCTAssertTrue(importButton.waitForExistence(timeout: 60), "Import STEP's sheet appears over the cube project")
        for detail in ["draft", "standard", "fine"] {
            XCTAssertTrue(app.buttons["import.step.detail." + detail].exists, "Detail " + detail)
        }
        XCTAssertTrue(app.buttons["import.step.detail.standard"].isSelected, "Standard is desktop's default")
        app.buttons["import.step.detail.fine"].tap()
        XCTAssertTrue(app.buttons["import.step.detail.fine"].isSelected)
        XCTAssertTrue(app.switches["import.step.split"].exists)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "import-step-sheet"; attachment.lifetime = .keepAlways; add(attachment)
        app.buttons["import.step.cancel"].tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: importButton)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed, "Cancel closes the sheet")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value BEGINSWITH %@", "3D build plate", "1 object"))
            .firstMatch.waitForExistence(timeout: 10), "The project still has its one object")
        #endif
    }
}
