import XCTest

@MainActor extension XCUIApplication {
    /// iOS menu rows can expose their title instead of a custom identifier.
    /// Keep that fallback distinct from the top-bar slice-format Export menu.
    var studioDocumentExportSubmenu: XCUIElement {
        buttons.matching(NSPredicate(format:
            "identifier == %@ OR (label == %@ AND identifier != %@)",
            "document.export-menu", "Export", "export.menu")).element
    }
}

/// Project menu › Export, in desktop's File › Export order: the STL and
/// STL exports work with objects; toolpaths wait for a slice.
@MainActor final class StudioExportUITests: XCTestCase {
    func testExportMenuOffersDesktopsExports() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline export qualification is simulator only.")
        #endif
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let documents = app.buttons["document.actions"]
        XCTAssertTrue(documents.waitForExistence(timeout: 120))
        XCTAssertTrue(app.buttons["tool.paint"].waitForExistence(timeout: 60), "The cube project is open")

        func item(_ id: String, _ title: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", id, title)).firstMatch
        }
        func openExportMenu() {
            let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: documents)
            XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 30), .completed)
            documents.tap()
            let export = app.studioDocumentExportSubmenu
            XCTAssertTrue(export.waitForExistence(timeout: 5), "The Project menu has Export")
            export.tap()
        }
        openExportMenu()
        let oneSTL = item("document.export-stl", "Export all objects as one STL…")
        XCTAssertTrue(oneSTL.waitForExistence(timeout: 5))
        XCTAssertTrue(oneSTL.isEnabled, "One STL works with objects")
        XCTAssertTrue(item("document.export-stls", "Export all objects as STLs…").isEnabled)
        XCTAssertFalse(item("document.export-3mf", "Export generic 3MF…").exists, "Generic 3MF was removed; project copies remain in the Project menu")
        let toolpaths = item("document.export-toolpaths", "Export toolpaths as OBJ…")
        XCTAssertTrue(toolpaths.exists)
        XCTAssertFalse(toolpaths.isEnabled, "Toolpaths wait for a slice")
        let menuShot = XCTAttachment(screenshot: app.screenshot())
        menuShot.name = "export-menu"; menuShot.lifetime = .keepAlways; add(menuShot)

        // One STL goes to Files; Cancel leaves the project as it was.
        oneSTL.tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 60), "Files opens to save the STL")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 15))
        XCTAssertFalse(app.alerts.firstMatch.exists, "No error after cancelling")
    }

    /// Desktop's View › Show Overhang and Show Labels, in Prepare's View menu.
    func testViewMenuShowsOverhangAndLabels() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let view = app.buttons["camera.menu"].firstMatch
        XCTAssertTrue(view.waitForExistence(timeout: 120))
        XCTAssertTrue(app.buttons["tool.paint"].waitForExistence(timeout: 60))
        view.tap()
        let overhang = app.buttons["Show overhang"].firstMatch
        XCTAssertTrue(overhang.waitForExistence(timeout: 5), "View has Show overhang")
        overhang.tap()
        view.tap()
        let labels = app.buttons["Show labels"].firstMatch
        XCTAssertTrue(labels.waitForExistence(timeout: 5), "View has Show labels")
        labels.tap()
        sleep(1)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "view-overhang-labels"; shot.lifetime = .keepAlways; add(shot)
        // Both stay between launches; turn them off again.
        view.tap(); XCTAssertTrue(overhang.waitForExistence(timeout: 5)); overhang.tap()
        view.tap(); XCTAssertTrue(labels.waitForExistence(timeout: 5)); labels.tap()
    }
}
