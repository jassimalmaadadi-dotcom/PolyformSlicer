import XCTest

/// Apple's accessibility audit over the main screens (accessibility.md §6.2).
/// Opt-in with TEST_RUNNER_STUDIO_A11Y_AUDIT=1: it lists every issue in the
/// log ("A11Y <screen> | <type> | <element> | <description>") instead of
/// failing, so the findings can be reviewed and fixed in batches.
@MainActor final class StudioAccessibilityAuditUITests: XCTestCase {
    func testAuditMainScreens() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_A11Y_AUDIT"] == "1", "Run with TEST_RUNNER_STUDIO_A11Y_AUDIT=1")
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = ""
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        func ready(_ e: XCUIElement, _ t: TimeInterval = 120) -> Bool {
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                                                           object: e)], timeout: t) == .completed
        }
        func audit(_ screen: String) {
            var count = 0
            do {
                try app.performAccessibilityAudit(for: [.contrast, .hitRegion, .sufficientElementDescription, .textClipped, .trait]) { issue in
                    count += 1
                    let element = issue.element.map { "\($0.elementType.rawValue) id=\($0.identifier) label=\($0.label)" } ?? "-"
                    print("A11Y \(screen) | \(Self.name(issue.auditType)) | \(element) | \(issue.compactDescription)")
                    return true
                }
            } catch { print("A11Y \(screen) | audit failed | \(error)") }
            print("A11Y \(screen) | total \(count)")
        }
        XCTAssertTrue(ready(app.buttons["document.actions"]))
        sleep(2); audit("start")
        app.buttons["document.actions"].tap()
        let sample = app.buttons["Open sample project"]
        guard sample.waitForExistence(timeout: 5) else { return }
        sample.tap()
        XCTAssertTrue(ready(app.buttons["slice.plate"]))
        sleep(2); audit("prepare")
        let object = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'")).firstMatch
        if object.waitForExistence(timeout: 10) { object.tap(); sleep(2); audit("prepare-selected") }
        app.buttons["slice.plate"].tap()
        let layer = app.descendants(matching: .any)["preview.layer"]
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: layer)],
                           timeout: 300)
        sleep(2); audit("preview")
        app.buttons["workspace.device"].tap(); sleep(3); audit("device")
    }

    private static func name(_ type: XCUIAccessibilityAuditType) -> String {
        switch type {
        case .contrast: return "contrast"
        case .hitRegion: return "hitRegion"
        case .sufficientElementDescription: return "description"
        case .textClipped: return "textClipped"
        case .trait: return "trait"
        case .dynamicType: return "dynamicType"
        default: return String(type.rawValue)
        }
    }
}
