import XCTest

/// Calm redesign review: screenshots of the main screens with the sample open,
/// kept in the result bundle (docs/specs/calm-redesign.md, "Done means").
@MainActor
final class StudioCalmCaptureUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["document.actions"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 90), .completed)
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func settle() {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: 1.5)
    }

    func testCaptureCalmScreens() {
        settle(); shot("calm-01-empty")
        app.buttons["document.actions"].tap()
        app.buttons["Open sample project"].tap()
        let slice = app.buttons["slice.plate"]
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"),
                                                                       object: slice)], timeout: 120), .completed)
        settle(); shot("calm-02-prepare")
        let objects = app.buttons["inspector.tab.objects"]
        if objects.exists { objects.tap(); settle(); shot("calm-03-objects"); app.buttons["inspector.tab.process"].tap() }
        let tool = app.buttons["tool.layOnFace"]
        if tool.exists && tool.isEnabled { tool.tap(); settle(); shot("calm-04-lay-flat"); tool.tap() }
        slice.tap()
        _ = app.descendants(matching: .any)["preview.layer"].waitForExistence(timeout: 120)
        settle(); shot("calm-05-preview")
        app.buttons["workspace.device"].tap()
        settle(); shot("calm-06-device")
        app.buttons["workspace.prepare"].tap()
        let header = app.buttons["Process"].firstMatch
        if header.exists { header.tap(); settle(); shot("calm-07-process-collapsed"); header.tap() }
    }
}
