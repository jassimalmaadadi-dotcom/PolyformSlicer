import XCTest
import UIKit

/// Simulator fixture only: measures the actual temperature editor, including
/// its native text frame, without sending a temperature command.
@MainActor final class StudioValueFieldAccessibilityUITests: XCTestCase {
    func testTemperatureValueKeepsDefaultHeightAndEditing() throws {
        try inspect(category: .large, launchCategory: "UICTContentSizeCategoryL", suffix: "default")
    }

    func testTemperatureValueFitsLargestTextAndRemainsEditable() throws {
        try inspect(category: .accessibilityExtraExtraExtraLarge,
                    launchCategory: "UICTContentSizeCategoryAccessibilityXXXL", suffix: "largest")
    }

    private func inspect(category: UIContentSizeCategory, launchCategory: String, suffix: String) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator fixture only; no physical printer commands.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString,
                                 "STUDIO_UI_TEST_KEYBOARD": "disconnected",
                                 "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
                                 "STUDIO_UI_TEST_DEVICE_FIXTURE": "filament"]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", launchCategory]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        let device = app.buttons["workspace.device"]
        XCTAssertTrue(device.waitForExistence(timeout: 120)); device.tap()
        func item(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
        let scroll = app.scrollViews["device.workspace"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 30))
        func reveal(_ element: XCUIElement, searchUpward: Bool = false) {
            for _ in 0..<12 {
                let visible = scroll.frame.intersection(app.frame).insetBy(dx: 0, dy: 12)
                if element.exists {
                    let frame = element.frame
                    if element.isHittable && visible.contains(frame) { return }
                    if frame.minY < visible.minY { scroll.swipeDown(velocity: .slow) }
                    else { scroll.swipeUp(velocity: .slow) }
                } else if searchUpward {
                    // Lazy tiles above the current viewport have no AX frame.
                    scroll.swipeDown(velocity: .slow)
                } else {
                    scroll.swipeUp(velocity: .slow)
                }
            }
            let visible = scroll.frame.intersection(app.frame).insetBy(dx: 0, dy: 12)
            XCTAssertTrue(element.exists && element.isHittable && visible.contains(element.frame),
                          element.identifier + " must be entirely inside the visible Device scroll area")
        }
        // The largest layout places controls below the hero in a lazy stack;
        // scroll before requiring the tile to have an accessibility element.
        let tile = item("controls.temp.nozzle.right")
        reveal(tile); tile.tap()
        let field = app.textFields["controls.temp.field"]
        reveal(field); XCTAssertTrue(field.exists)
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        // StudioFont.value is 15 pt regular tabular text, scaled as subheadline.
        let font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: 15, weight: .regular), compatibleWith: traits)
        if category == .large {
            XCTAssertEqual(field.frame.height, 44, accuracy: 1, "Default control density is unchanged")
        } else {
            XCTAssertGreaterThan(font.lineHeight, 44, "This category exercises the old clipping constraint")
            XCTAssertGreaterThanOrEqual(field.frame.height + 1, ceil(font.lineHeight),
                                       "The native number must fit vertically without font shrinking")
        }
        XCTAssertGreaterThanOrEqual(field.frame.height, 44)
        XCTAssertGreaterThanOrEqual(field.frame.width, 44)
        for id in ["controls.temp.decrease", "controls.temp.increase"] {
            XCTAssertGreaterThanOrEqual(item(id).frame.height, 44)
            XCTAssertGreaterThanOrEqual(item(id).frame.width, 44)
        }
        func number() -> Int? {
            (field.value as? String)?.split(whereSeparator: { !$0.isNumber }).first.flatMap { Int($0) }
        }
        let original = try XCTUnwrap(number())
        item("controls.temp.increase").tap()
        XCTAssertEqual(number(), original + 5)
        item("controls.temp.decrease").tap()
        XCTAssertEqual(number(), original)
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "The scaled field remains focusable by touch")
        // Select the numeric word by touch and replace it through the native
        // text-input path. Do not depend on a cached keyboard-key frame or on
        // an assumed caret offset in the right-aligned field.
        field.doubleTap()
        field.typeText("215")
        let edited = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in number() == 215 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [edited], timeout: 10), .completed)
        let captureName = "phase3-value-field-" + suffix
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = captureName
        shot.lifetime = .keepAlways; add(shot)
        let evidence = XCTAttachment(string: "category=\(launchCategory)\nfontLineHeight=\(font.lineHeight)\nfieldFrame=\(field.frame)\n" + item("controls.temp.editor").debugDescription)
        evidence.name = "phase3-value-field-metrics-" + suffix; evidence.lifetime = .keepAlways; add(evidence)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? (captureName + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
            sleep(3)
        }
        let close = item("controls.temp.close"); reveal(close); close.tap()
        XCTAssertFalse(field.exists, "Closing discards the local draft")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 10), "Closing the editor also dismisses its keyboard")
        reveal(tile, searchUpward: true); tile.tap()
        reveal(field)
        XCTAssertEqual(number(), original, "Typing and stepping must not send a target automatically")
        item("controls.temp.close").tap()
        #endif
    }
}
