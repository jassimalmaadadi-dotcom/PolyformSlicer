import XCTest
import UIKit

/// One real local slice of the UI test cube at an accessibility text size
/// (AX3, Accessibility Extra Large; redesign spec §4.6): the legend is not
/// clipped, its rows stay 44 pt targets, and the layer controls still work.
/// No controller, device, network or physical fixture is used.
@MainActor final class StudioPreviewAccessibilityLargeUITests: XCTestCase {
    func testRealCubePreviewControlsRemainReadableAndInteractiveAtAccessibilityLarge() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator Preview accessibility qualification only.")
        #else
        continueAfterFailure = true
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "preview-ax3-" + name; shot.lifetime = .keepAlways; add(shot)
        }
        func wait(_ format: String, _ element: XCUIElement, _ timeout: TimeInterval = 10, _ message: String) {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)
            XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, message)
        }

        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        wait("value BEGINSWITH 'UI test cube'", app.buttons["document.actions"], 90, "The real cube loads")
        let slice = app.buttons["slice.plate"]
        wait("exists == true AND enabled == true", slice, 30, "The cube can be sliced")
        slice.tap() // One normal local slice, not a preview fixture.
        let slider = app.sliders["preview.layer"]
        wait("exists == true AND enabled == true", slider, 180, "The local slice opens an interactive Preview")
        let canvas = app.otherElements["3D toolpath preview"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 10))
        let legend = app.descendants(matching: .any)["preview.result"].firstMatch
        XCTAssertTrue(legend.waitForExistence(timeout: 10))
        sleep(1)
        capture("01-legend")
        // The legend opens folded to one line; open it to check its rows.
        let summaryLine = app.buttons["preview.legend.summary"]
        if summaryLine.exists {
            XCTAssertGreaterThanOrEqual(summaryLine.frame.height, 44, "The folded legend is a 44 pt target")
            summaryLine.tap()
            XCTAssertTrue(app.buttons["preview.legend.fold"].waitForExistence(timeout: 5))
            sleep(1)
            capture("01b-legend-open")
        }

        // The legend fits the canvas, and every row fits the legend.
        XCTAssertTrue(canvas.frame.contains(legend.frame), "The legend lies inside the canvas")
        XCTAssertLessThanOrEqual(legend.frame.width, 462, "The legend grows to at most 460 pt")
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'preview.legend.'")).allElementsBoundByIndex
        XCTAssertFalse(rows.isEmpty, "The legend lists the slice's line types")
        for row in rows where row.isHittable {
            XCTAssertGreaterThanOrEqual(row.frame.height, 44, "\(row.identifier) stays a 44 pt target")
            XCTAssertGreaterThanOrEqual(row.frame.minX, legend.frame.minX - 1, "\(row.identifier) is not cut on the left")
            XCTAssertLessThanOrEqual(row.frame.maxX, legend.frame.maxX + 1, "\(row.identifier) is not cut on the right")
        }
        let scheme = app.buttons["preview.scheme"]
        XCTAssertTrue(scheme.exists && legend.frame.contains(scheme.frame), "The Colour by menu fits the legend")

        // Text clipping inside the Preview controls (screenshot-derived contrast is covered by the token tests).
        var clipped: [String] = []
        try app.performAccessibilityAudit(for: [.textClipped, .hitRegion]) { issue in
            guard let element = issue.element, element.identifier.hasPrefix("preview.") || element.identifier.hasPrefix("stats.") else {
                return true
            }
            // The native Slider draws no text of its own; its hit region is the system's.
            if element.identifier == "preview.moves" { return true }
            clipped.append("\(issue.auditType) \(element.identifier): \(issue.compactDescription)")
            return false
        }
        let report = XCTAttachment(string: clipped.isEmpty ? "No clipped Preview text." : clipped.joined(separator: "\n"))
        report.name = "preview-ax3-audit"; report.lifetime = .keepAlways; add(report)

        // The layer controls still work at this size.
        let previous = app.buttons["Previous layer"], next = app.buttons["Next layer"]
        let before = slider.value as? String ?? ""
        XCTAssertTrue(previous.isHittable && previous.frame.width >= 44 && previous.frame.height >= 44)
        previous.tap()
        wait("value != '\(before)'", slider, 5, "Previous layer steps down")
        next.tap()
        wait("value == '\(before)'", slider, 5, "Next layer steps back up")
        // A touch drag down the vertical track.
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
            .press(forDuration: 0.1, thenDragTo: slider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)))
        wait("value != '\(before)'", slider, 5, "Dragging the slider changes the layer")
        let travel = app.buttons["preview.travel"]
        XCTAssertTrue(travel.exists, "Travel has an eye row like the line types")
        capture("02-after-layer-controls")
        #endif
    }
}
