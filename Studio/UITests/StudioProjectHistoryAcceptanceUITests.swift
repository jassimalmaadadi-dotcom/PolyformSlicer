import Foundation
import XCTest

/// Uses the actual history sheet and a fresh simulator-only project library.
@MainActor final class StudioProjectHistoryAcceptanceUITests: XCTestCase {
    func testBothProjectsKeepTheirVersionsAndSettingsShowsHistorySize() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator history fixture only")
        #else
        continueAfterFailure = false
        let versionIDs = (0..<22).map { _ in UUID().uuidString }
        XCTAssertEqual(Set(versionIDs).count, 22)
        let app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString, "STUDIO_UI_TEST_HOME": "1",
            "STUDIO_UI_TEST_HISTORY_PROJECTS": "1", "STUDIO_UI_TEST_HISTORY_VERSION_IDS": versionIDs.joined(separator: ","), "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
            "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0", "STUDIO_UI_TEST_KEYBOARD": "disconnected"]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in app.terminate() }
        app.launch()
        func waitReady(_ element: XCUIElement, _ timeout: TimeInterval = 60) {
            XCTAssertTrue(element.waitForExistence(timeout: timeout))
            let ready = NSPredicate(format: "enabled == true AND hittable == true")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: element)], timeout: timeout), .completed)
        }
        func capture(_ name: String) {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = name; screenshot.lifetime = .keepAlways; add(screenshot)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = name + "-accessibility"; tree.lifetime = .keepAlways; add(tree)
        }
        func tile(_ title: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "home.project.", title)).firstMatch
        }
        func checkHistory(_ title: String, expectedIDs: [String]) {
            let project = tile(title); waitReady(project); project.tap()
            let document = app.buttons["document.actions"]; waitReady(document); document.tap()
            let history = app.buttons["Project history…"]; waitReady(history); history.tap()
            let sheet = app.navigationBars["Project history"]
            XCTAssertTrue(sheet.waitForExistence(timeout: 30))
            let versions = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "history.version."))
            XCTAssertTrue(versions.firstMatch.waitForExistence(timeout: 30))
            XCTAssertTrue(app.staticTexts["Polyform Slicer keeps your automatic and saved versions until you decide what to remove."].exists)
            let expected = Set(expectedIDs.map { "history.version." + $0 })
            var seen = Set<String>()
            let list = app.descendants(matching: .any)["history.list"].firstMatch
            guard list.waitForExistence(timeout: 10), !list.frame.isEmpty else {
                capture(title + "-list-unavailable")
                return XCTFail("The actual history list must have a visible frame")
            }
            for step in 0..<12 {
                let bounds = list.frame.intersection(app.frame)
                for row in versions.allElementsBoundByIndex {
                    let visibleFrame = row.frame.intersection(bounds)
                    guard !visibleFrame.isNull, visibleFrame.contains(CGPoint(x: row.frame.midX, y: row.frame.midY)),
                          visibleFrame.width > 1, visibleFrame.height > 1, row.isHittable else { continue }
                    XCTAssertTrue(row.label.contains(title), "Only the selected project's versions should appear")
                    seen.insert(row.identifier)
                }
                capture(title + "-visible-\(step)")
                if expected.isSubset(of: seen) { break }
                list.swipeUp()
            }
            let originalSeen = seen.intersection(expected)
            print("DATA_HISTORY_VISIBLE_PROJECT=\(title) ORIGINAL=\(originalSeen.count)/\(expected.count) EXTRA=\(seen.subtracting(expected).count)")
            XCTAssertEqual(originalSeen, expected, "Every original version must be visible in its own Project history")
            let done = app.buttons["Done"]; waitReady(done); done.tap()
            let home = app.buttons["home.show"]; waitReady(home); home.tap()
            XCTAssertTrue(app.descendants(matching: .any)["home.heading"].firstMatch.waitForExistence(timeout: 30))
        }
        let settings = app.buttons["home.settings"]; waitReady(settings); settings.tap()
        let projects = app.descendants(matching: .any)["backup.settings.link"].firstMatch; waitReady(projects); projects.tap()
        let size = app.descendants(matching: .any)["backup.history"].firstMatch
        XCTAssertTrue(size.waitForExistence(timeout: 30), "History file size must be shown")
        let display = size.label + " " + ((size.value as? String) ?? "")
        print("DATA_HISTORY_SIZE_DISPLAY=\(display)")
        capture("history-settings-size")
        let number = display.range(of: #"[0-9]+(?:[.,][0-9]+)?"#, options: .regularExpression).map { String(display[$0]).replacingOccurrences(of: ",", with: ".") }
        XCTAssertGreaterThan(Double(number ?? "0") ?? 0, 0, "The fixture has 22 nonempty versions and must display a nonzero size")
        let back = app.navigationBars["Projects & storage"].buttons["App Settings"]; waitReady(back); back.tap()
        let done = app.buttons["app.settings.done"]; waitReady(done); done.tap()
        checkHistory("History A", expectedIDs: Array(versionIDs[0..<10]))
        checkHistory("History B", expectedIDs: Array(versionIDs[10..<22]))
        #endif
    }
}
