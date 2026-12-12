import Foundation
import UIKit
import XCTest

/// Approved empty-Prepare layout after New Project; the UUID-isolated Recent data remains saved.
@MainActor final class StudioEmptyProjectLayoutUITests: XCTestCase {
    func testNewProjectKeepsPlateClearInLightMode() throws {
        try checkLayout(category: "UICTContentSizeCategoryL", name: "light")
    }

    func testNewProjectKeepsPlateClearAtLargestText() throws {
        try checkLayout(category: "UICTContentSizeCategoryAccessibilityXXXL", name: "largest-text")
    }

    private func checkLayout(category: String, name: String) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator layout fixture only")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Light"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", category]
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in app.terminate() }
        app.launch()

        let menu = app.buttons["document.actions"]
        let readySlice = app.buttons["slice.plate"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: readySlice)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 120), .completed, "Cube fixture must finish opening")
        let savedCube = app.buttons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS %@ AND value CONTAINS %@", "document.actions", "UI test cube", "Saved on this iPad")).firstMatch
        XCTAssertTrue(savedCube.waitForExistence(timeout: 10), "The isolated cube and its recovery must be ready before New project")
        let camera = app.descendants(matching: .any)["canvas.prepare.camera"].firstMatch
        XCTAssertTrue(camera.waitForExistence(timeout: 10), "Capture the rendered cube camera before New project")
        let beforeCamera = camera.value as? String ?? ""
        let beforeFields = beforeCamera.components(separatedBy: "|")
        XCTAssertEqual(beforeFields.count, 5)
        XCTAssertEqual(beforeFields.first, "automatic")
        XCTAssertFalse(beforeFields.count > 2 ? beforeFields[2].isEmpty : true, "Cube import must have a fitted object")
        // The selection menu used to extend past the iPad mini’s right edge.
        let more = app.buttons["selection.more"]
        let fit = app.buttons["camera.fit"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        XCTAssertTrue(fit.waitForExistence(timeout: 10))
        XCTAssertTrue(more.isHittable)
        XCTAssertGreaterThanOrEqual(more.frame.width, 44)
        XCTAssertGreaterThanOrEqual(more.frame.height, 44)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(more.frame), "Keep the entire More button on screen")
        let selection = app.descendants(matching: .any)["selection.bar"].firstMatch
        XCTAssertTrue(selection.exists)
        XCTAssertFalse(selection.frame.intersects(fit.frame), "The object bar must leave Fit accessible")
        XCTAssertTrue(menu.isEnabled)
        menu.tap()
        let newProject = app.buttons["New project"]
        XCTAssertTrue(newProject.waitForExistence(timeout: 10))
        newProject.tap()
        // The fixture normally opens saved. If a confirmation appears, do not
        // discard work or bypass it: capture the actual state and stop.
        let emptyTitle = app.staticTexts["Start with a model"]
        let shown = emptyTitle.waitForExistence(timeout: 60)
        let heading = app.staticTexts["Recent"].firstMatch
        let list = app.descendants(matching: .any)["recent.list"].firstMatch
        let item = app.buttons["recent.item"].firstMatch
        let importButton = app.buttons["Import model"].firstMatch
        let openButton = app.buttons["Open project"].firstMatch
        let plate = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "3D build plate")).firstMatch
        let title = app.staticTexts["UI test cube"].firstMatch
        // The relative date is localized; obtain the actual exposed child text
        // instead of assuming a particular day or language.
        let childTexts = item.staticTexts.allElementsBoundByIndex
        let date = childTexts.first { $0.label != "UI test cube" && !$0.label.isEmpty }

        func record(_ element: XCUIElement?) -> [String: Any] {
            guard let element, element.exists else { return ["exists": false] }
            let r = element.frame
            return ["exists": true, "hittable": element.isHittable,
                    "x": Double(r.minX), "y": Double(r.minY), "width": Double(r.width), "height": Double(r.height)]
        }
        let headingFrame = heading.exists ? heading.frame : .null
        let itemFrame = item.exists ? item.frame : .null
        let geometry: [String: Any] = ["category": category, "screen": record(app), "heading": record(heading),
            "recentList": record(list), "firstCard": record(item), "captionTitle": record(title), "captionDate": record(date),
            "import": record(importButton), "open": record(openButton), "viewport": record(plate),
            "cameraBefore": beforeCamera, "cameraAfter": camera.value as? String ?? "unavailable",
            "headingToCardGap": headingFrame.isNull || itemFrame.isNull ? NSNull() : Double(itemFrame.minY - headingFrame.maxY)]
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "empty-project-\(name)-screenshot"; screenshot.lifetime = .keepAlways; add(screenshot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "empty-project-\(name)-accessibility"; tree.lifetime = .keepAlways; add(tree)
        let json = try JSONSerialization.data(withJSONObject: geometry, options: [.prettyPrinted, .sortedKeys])
        let receipt = XCTAttachment(data: json, uniformTypeIdentifier: "public.json")
        receipt.name = "empty-project-\(name)-geometry.json"; receipt.lifetime = .keepAlways; add(receipt)

        XCTAssertTrue(shown, "New project must reach the empty canvas without discarding the fixture")
        XCTAssertFalse(heading.exists || list.exists || item.exists,
                       "Approved DESIGN-25 keeps Recent on Home and in the project menu, outside empty Prepare")
        XCTAssertTrue(importButton.isHittable && openButton.isHittable, "Both empty-project actions remain usable")
        XCTAssertTrue(plate.exists && !plate.frame.isEmpty)
        let fittedPlate = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", "automatic|||"), object: camera)
        XCTAssertEqual(XCTWaiter.wait(for: [fittedPlate], timeout: 10), .completed,
                       "New project must replace the prior object fit with the empty plate fit")
        let fittedScreenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        fittedScreenshot.name = "empty-project-\(name)-plate-fit"; fittedScreenshot.lifetime = .keepAlways; add(fittedScreenshot)
        XCTAssertTrue(plate.frame.contains(importButton.frame) && plate.frame.contains(openButton.frame),
                      "Both entry actions remain inside the usable canvas")
        #endif
    }
}
