import XCTest

@MainActor final class StudioProfileRecoveryUITests: XCTestCase {
    private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 90) {
        expectation(for: NSPredicate(format: "exists == true AND enabled == true"), evaluatedWith: element)
        waitForExpectations(timeout: timeout)
    }

    private func launch(failFirstCompatibilityCheck: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        if failFirstCompatibilityCheck {
            app.launchEnvironment["STUDIO_UI_TEST_PROFILE_COMPATIBILITY_FAILURE"] = "once"
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        waitEnabled(app.inspectorButton("profiles.printer.open"))
        return app
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        let choices = app.descendants(matching: .any).matching(identifier: "profiles.choices").firstMatch
        XCTAssertTrue(choices.waitForExistence(timeout: 10))
        var dragged = false
        for attempt in 0..<18 {
            // Entirely inside the List: the last row can sit flush with its bottom edge.
            let viewport = choices.frame
            if element.exists && viewport.contains(element.frame) && element.isHittable {
                // A tap while the List still glides only stops the glide: let it settle first.
                if dragged { Thread.sleep(forTimeInterval: 1) }
                return
            }
            dragged = true
            // A partially clipped row can be hittable while its center is
            // outside the List. Bring the complete target into view first.
            // A row the List hasn't built yet may be above (the list keeps
            // its scroll across sections): look up first, then down.
            let delta = element.exists ? element.frame.midY - viewport.midY : viewport.height * (attempt < 6 ? -0.3 : 0.3)
            let distance = min(viewport.height * 0.3, max(44, abs(delta)))
            let startY: CGFloat = delta < 0 ? 0.3 : 0.7
            let endY = startY + (delta < 0 ? distance : -distance) / choices.frame.height
            let start = choices.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: startY))
            let end = choices.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: endY))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "profile-prerequisite-unreachable"; hierarchy.lifetime = .keepAlways; add(hierarchy)
        XCTFail("Profile control could not be fully revealed: " + (element.exists ? element.identifier : "missing control"))
    }

    /// A tap right after a menu closes can be swallowed: tap the section
    /// tab until it is selected (twice at most).
    private func openSection(_ identifier: String, in app: XCUIApplication) {
        let tab = app.buttons[identifier]
        for _ in 0..<2 {
            tab.tap()
            let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: tab)
            if XCTWaiter.wait(for: [selected], timeout: 3) == .completed { return }
        }
        XCTFail(identifier + " did not open")
    }

    private func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func expandDisclosure(_ header: XCUIElement, in app: XCUIApplication, name: String,
                                  verifyEdges: Bool = false) {
        reveal(header, in: app)
        func capture(_ suffix: String) {
            screenshot(name + suffix)
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.name = name + suffix + "-accessibility"
            hierarchy.lifetime = .keepAlways; add(hierarchy)
        }
        capture("-before")
        let expanded = header.images.matching(identifier: "expanded").firstMatch
        XCTAssertFalse(expanded.exists, "The prerequisite starts collapsed: " + name)
        XCTAssertGreaterThanOrEqual(header.frame.height, 44)
        // A normal header-center tap must work. Never substitute the tiny
        // native chevron when the full visible label fails to toggle.
        header.tap()
        capture("-after-center")
        XCTAssertTrue(expanded.waitForExistence(timeout: 5),
                      "One header-center tap must expand the disclosure before child lookup: " + name)
        if verifyEdges {
            // These blank label areas are away from both text and chevron.
            header.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.08)).tap()
            capture("-after-top-edge")
            XCTAssertTrue(header.images.matching(identifier: "collapsed").firstMatch.waitForExistence(timeout: 5),
                          "The top edge of the full header collapses it")
            XCTAssertFalse(expanded.exists)
            header.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.92)).tap()
            capture("-after-bottom-edge")
            XCTAssertTrue(expanded.waitForExistence(timeout: 5),
                          "The bottom edge reopens the same pending nozzle configuration")
        }
    }

    func testCompatibilityRetryPreservesEditedPlateExactSelectionsAndCancel() throws {
        continueAfterFailure = false
        let app = launch(failFirstCompatibilityCheck: true)
        openMenuItem("profiles.printer.open", "Select or remove printers…", in: app)
        let retry = app.buttons["profiles.compatibility.retry"]
        waitEnabled(retry)
        XCTAssertTrue(retry.isHittable, "Recovery appears before the printer catalog")
        XCTAssertFalse(app.buttons["profiles.apply"].isEnabled)
        XCTAssertFalse(app.buttons["profiles.review"].exists,
                       "An unchecked catalog must not be described as an incompatible selection")
        let printer = app.descendants(matching: .any).matching(identifier: "profiles.printer.current").firstMatch
        let exactPrinter = try XCTUnwrap(printer.value as? String)
        XCTAssertEqual(exactPrinter, "Bambu Lab H2C 0.4 nozzle")
        let plate = app.buttons["profiles.plate"]
        reveal(plate, in: app)
        let originalPlate = plate.label
        plate.tap(); app.buttons["Engineering Plate"].tap()
        XCTAssertTrue(plate.label.hasSuffix(", Engineering Plate"), plate.label)

        openSection("profiles.section.process", in: app)
        let process = app.buttons["profiles.preset.0.20mm Standard @BBL H2C"]
        reveal(process, in: app)
        XCTAssertTrue(process.isSelected)
        let exactProcess = process.identifier
        openSection("profiles.section.filament", in: app)
        let material = app.staticTexts["profiles.filament.current"]
        XCTAssertTrue(material.waitForExistence(timeout: 10))
        let exactMaterial = try XCTUnwrap(material.value as? String)
        XCTAssertEqual(exactMaterial, "Generic PLA @BBL H2C 0.4 nozzle")
        openSection("profiles.section.printer", in: app)
        reveal(retry, in: app)
        XCTAssertFalse(app.buttons["profiles.apply"].isEnabled)
        retry.tap() // The sole explicit retry in this pending transaction.
        waitEnabled(app.buttons["profiles.apply"])
        XCTAssertFalse(retry.exists)
        XCTAssertFalse(app.buttons["profiles.review"].exists)
        reveal(plate, in: app)
        XCTAssertTrue(plate.label.hasSuffix(", Engineering Plate"), "Retry retains the edited plate: " + plate.label)
        XCTAssertEqual(printer.value as? String, exactPrinter)
        openSection("profiles.section.process", in: app)
        reveal(app.buttons[exactProcess], in: app)
        XCTAssertTrue(app.buttons[exactProcess].isSelected, "Retry retains the exact process preset")
        openSection("profiles.section.filament", in: app)
        XCTAssertEqual(material.value as? String, exactMaterial, "Retry retains the exact filament preset")
        screenshot("profile-retry-keeps-pending-setup")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))
        openMenuItem("profiles.printer.open", "Select or remove printers…", in: app)
        waitEnabled(retry)
        reveal(plate, in: app)
        XCTAssertEqual(plate.label, originalPlate, "Cancel leaves the project plate unchanged")
        XCTAssertEqual(printer.value as? String, exactPrinter)
        openSection("profiles.section.process", in: app)
        reveal(app.buttons[exactProcess], in: app)
        XCTAssertTrue(app.buttons[exactProcess].isSelected)
        openSection("profiles.section.filament", in: app)
        XCTAssertEqual(material.value as? String, exactMaterial)
        app.buttons["Cancel"].tap()
    }

    func testReviewRevealsCollapsedRoutingAndPreservesUnavailableFlow() throws {
        continueAfterFailure = false
        let app = launch()
        openMenuItem("profiles.filament.open", "Add or remove filaments…", in: app)
        waitEnabled(app.buttons["profiles.apply"])
        let routing = app.descendants(matching: .any).matching(identifier: "profiles.filament.routing").firstMatch
        reveal(routing, in: app)
        routing.tap()
        let grouping = app.buttons["profiles.filament.grouping"]
        waitEnabled(grouping)
        let originalGrouping = grouping.label
        grouping.tap(); app.buttons["Custom"].tap()
        expectation(for: NSPredicate(format: "label ENDSWITH %@", ", Custom"), evaluatedWith: grouping)
        waitForExpectations(timeout: 5)
        let nozzle = app.buttons["profiles.filament.nozzle"]
        // Custom adds rows below the grouping picker. Reveal this prerequisite
        // in the lazy List before waiting for its native control to exist.
        reveal(nozzle, in: app)
        waitEnabled(nozzle); nozzle.tap(); app.buttons["Right Extruder"].tap()
        let flow = app.buttons["profiles.filament.flow"]
        reveal(flow, in: app)
        XCTAssertTrue(flow.label.hasSuffix(", Standard"), flow.label)
        let material = app.staticTexts["profiles.filament.current"]
        let originalMaterial = try XCTUnwrap(material.value as? String)
        reveal(routing, in: app)
        routing.tap()
        XCTAssertFalse(grouping.exists)

        openSection("profiles.section.printer", in: app)
        let nozzles = app.buttons.matching(identifier: "profiles.nozzle.configuration").firstMatch
        expandDisclosure(nozzles, in: app, name: "profile-routing-nozzle-disclosure", verifyEdges: true)
        XCTAssertEqual(app.buttons.matching(identifier: "profiles.nozzle.configuration").count, 1,
                       "Only the outer disclosure header owns its identifier")
        let leftFlow = app.buttons["profiles.nozzle.1.flow"]
        reveal(leftFlow, in: app)
        XCTAssertTrue(leftFlow.isHittable, "The outer nozzle disclosure is expanded before locating Right")
        XCTAssertEqual(app.buttons.matching(identifier: "profiles.nozzle.1.flow").count, 1)
        XCTAssertTrue(leftFlow.label.hasSuffix(", Standard"), leftFlow.label)
        let expanded = XCTAttachment(string: app.debugDescription)
        expanded.name = "profile-routing-expanded-nozzle-controls"; expanded.lifetime = .keepAlways; add(expanded)
        let rightConfiguration = app.buttons["profiles.nozzle.2.configuration"]
        expandDisclosure(rightConfiguration, in: app, name: "profile-routing-right-disclosure")
        XCTAssertEqual(app.buttons.matching(identifier: "profiles.nozzle.2.configuration").count, 1,
                       "Only the Right disclosure header owns its identifier")
        let rightFlow = app.buttons["profiles.nozzle.2.flow"]
        reveal(rightFlow, in: app)
        XCTAssertEqual(app.buttons.matching(identifier: "profiles.nozzle.2.flow").count, 1)
        XCTAssertTrue(rightFlow.label.hasSuffix(", Standard"), rightFlow.label)
        rightFlow.tap(); app.buttons["High Flow"].tap()
        XCTAssertTrue(rightFlow.label.hasSuffix(", High Flow"), rightFlow.label)
        openSection("profiles.section.filament", in: app)
        XCTAssertFalse(grouping.exists, "The invalid draft was introduced after grouping was collapsed")
        XCTAssertTrue(app.buttons["profiles.filament.slot.1"].isSelected)
        XCTAssertFalse(app.buttons["profiles.apply"].isEnabled)
        let review = app.buttons["profiles.review"]
        reveal(review, in: app)
        review.tap()
        expectation(for: NSPredicate(format: "exists == true AND hittable == true"), evaluatedWith: flow)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(grouping.isHittable)
        XCTAssertTrue(nozzle.isHittable, "Review reveals repair controls without a manual scroll")
        XCTAssertTrue(nozzle.label.hasSuffix(", Right Extruder"), nozzle.label)
        XCTAssertTrue(flow.label.contains("Standard (unavailable)"),
                      "Review preserves the invalid selection until an explicit repair: " + flow.label)
        XCTAssertEqual(material.value as? String, originalMaterial)
        XCTAssertFalse(app.buttons["profiles.apply"].isEnabled)
        screenshot("profile-review-reveals-retained-invalid-routing")
        flow.tap(); app.buttons["High Flow"].tap()
        waitEnabled(app.buttons["profiles.apply"])
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))
        openMenuItem("profiles.filament.open", "Add or remove filaments…", in: app)
        waitEnabled(app.buttons["profiles.apply"])
        reveal(routing, in: app); routing.tap()
        XCTAssertEqual(grouping.label, originalGrouping, "Cancel preserves the project's original grouping")
        XCTAssertEqual(material.value as? String, originalMaterial)
        app.buttons["Cancel"].tap()
    }

    /// Profile entries are menus since the sidebar redesign: open the chooser
    /// through the named menu item (menu items expose labels, not identifiers).
    private func openMenuItem(_ menuID: String, _ item: String, in app: XCUIApplication) {
        let menu = app.inspectorButton(menuID, timeout: 90)
        XCTAssertTrue(menu.waitForExistence(timeout: 90))
        menu.tap()
        let entry = app.buttons[item].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10), menuID + " offers " + item)
        entry.tap()
    }
}
