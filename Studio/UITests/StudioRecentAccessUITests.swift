import Foundation
import UIKit
import XCTest

/// DESIGN25: Recent stays on Home and in the project menu, off empty Prepare.
/// The simulator app seeds six real STL files under a fresh isolated session.
@MainActor final class StudioRecentAccessUITests: XCTestCase {
    func testRecentAccessFromProjectMenuAndHomePreservesOwnedCube() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator fixture only")
        #else
        continueAfterFailure = false
        let session = UUID()
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = session.uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_RECENT_FILES"] = "1"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Light"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in app.terminate() }
        app.launch()

        let document = app.buttons["document.actions"]
        let cube = app.buttons.matching(NSPredicate(format:
            "identifier == %@ AND value CONTAINS %@ AND value CONTAINS %@",
            "document.actions", "UI test cube", "Saved on this iPad")).firstMatch
        let objectsTab = app.buttons["inspector.tab.objects"]
        let objects = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "project.object."))
        let missing = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "isn't where it was any more"))
        var savedCubeRetained = false
        func capture(_ phase: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = phase; shot.lifetime = .keepAlways; add(shot)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = phase + "-accessibility"; tree.lifetime = .keepAlways; add(tree)
            let state: [String: Any] = ["phase": phase, "session": session.uuidString,
                "recentCanvasExists": app.descendants(matching: .any)["recent.list"].firstMatch.exists,
                "missingFileMessageCount": missing.count, "savedCubeRetained": savedCubeRetained,
                "objectRowCount": objects.count]
            let data = try! JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
            let receipt = XCTAttachment(string: String(decoding: data, as: UTF8.self))
            receipt.name = phase + "-state.json"; receipt.lifetime = .keepAlways; add(receipt)
        }
        func check(_ condition: Bool, _ message: String, phase: String,
                   file: StaticString = #filePath, line: UInt = #line) {
            if !condition { capture(phase + "-failure") }
            XCTAssertTrue(condition, message, file: file, line: line)
        }
        func oneObject(_ phase: String) {
            check(objectsTab.waitForExistence(timeout: 20), "Objects scope is available", phase: phase + "-scope")
            objectsTab.tap()
            check(objects.firstMatch.waitForExistence(timeout: 30) && objects.count == 1,
                  "The opened real project retains exactly one object", phase: phase + "-one-object")
            check(missing.count == 0, "No Recent file is missing", phase: phase + "-files-present")
        }
        func home(_ phase: String) {
            let button = app.buttons["home.show"]
            check(button.waitForExistence(timeout: 20), "Home is available", phase: phase + "-home-button")
            button.tap()
        }
        func revealHome(_ target: XCUIElement, phase: String) {
            let scroll = app.scrollViews["home.projects"]
            check(scroll.exists, "Use the actual Home scrolling surface", phase: phase + "-scroll")
            for _ in 0..<6 where !target.exists || !target.isHittable { scroll.swipeUp() }
            check(target.waitForExistence(timeout: 30), "The intended Home entry is retained", phase: phase + "-exists")
            check(target.isHittable, "The intended Home entry is reachable", phase: phase + "-reachable")
        }

        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: app.buttons["slice.plate"])
        check(XCTWaiter.wait(for: [ready], timeout: 120) == .completed, "The real cube finishes loading", phase: "01-ready")
        check(cube.waitForExistence(timeout: 10), "The original cube is saved on this iPad", phase: "02-saved-cube")
        oneObject("03-original-cube")
        document.tap()
        // Native menus expose the visible action label.
        let newProject = app.buttons["New project"]
        check(newProject.waitForExistence(timeout: 10), "Project menu offers New project", phase: "04-new-command")
        newProject.tap()
        check(app.staticTexts["Start with a model"].waitForExistence(timeout: 60), "New project reaches empty Prepare", phase: "05-empty-prepare")
        check(!app.descendants(matching: .any)["recent.list"].firstMatch.exists &&
              !app.buttons.matching(NSPredicate(format: "identifier == %@", "recent.item")).firstMatch.exists,
              "DESIGN25 removes Recent cards from the empty canvas", phase: "06-no-canvas-recent")

        capture("06-empty-prepare-clear")
        document.tap()
        let openRecent = app.buttons["Open recent"]
        check(openRecent.waitForExistence(timeout: 10), "Project menu keeps Open recent", phase: "07-recent-menu")
        openRecent.tap()
        let sixth = app.buttons["Overflow 6"]
        check(sixth.waitForExistence(timeout: 5), "The actual Recent submenu is ready", phase: "08-recent-ready")
        let seeded = app.buttons.matching(NSPredicate(format: "label MATCHES %@", "Overflow [1-6]"))
        let recentCube = app.buttons["UI test cube"]
        check(seeded.count == 6 && recentCube.exists, "Six real seeded files plus the cube remain in Recent (7)", phase: "08-seven-recents")
        capture("08-seven-recents-preserved")
        check(sixth.isHittable, "Open recent reaches Overflow 6", phase: "09-menu-overflow6")
        sixth.tap()
        let sixthOpened = app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "Overflow 6")).firstMatch
        check(sixthOpened.waitForExistence(timeout: 90), "Overflow 6 actually opens", phase: "10-opened-overflow6")
        oneObject("11-overflow6")

        home("12-original-home")
        let original = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "home.project.", "UI test cube")).firstMatch
        revealHome(original, phase: "13-owned-cube")
        let ownedCubeID = original.identifier
        savedCubeRetained = true
        capture("14-owned-cube-retained")
        original.tap()
        check(cube.waitForExistence(timeout: 60), "Home's owned tile reopens the saved original cube", phase: "15-cube-reopened")
        oneObject("16-cube-preserved")

        home("17-files-recent")
        let fifth = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@", "home.recent.", "Open Overflow 5 from Files")).firstMatch
        revealHome(fifth, phase: "18-home-overflow5")
        check(app.staticTexts["Recently opened in Files"].exists, "Home retains its Files Recent section", phase: "19-home-files-heading")
        fifth.tap()
        let fifthOpened = app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@", "document.actions", "Overflow 5")).firstMatch
        check(fifthOpened.waitForExistence(timeout: 90), "Home's Files Recent opens Overflow 5", phase: "20-opened-overflow5")
        oneObject("21-overflow5")
        home("22-final-home")
        let retained = app.buttons[ownedCubeID]
        revealHome(retained, phase: "23-saved-cube-retained")
        savedCubeRetained = retained.exists
        check(savedCubeRetained && missing.count == 0, "The original owned cube survives both Recent paths with zero missing-file errors", phase: "24-final-preservation")
        capture("24-final-preservation")
        #endif
    }
}
