import XCTest
import UIKit

/// Navigation-only visual review with isolated simulator data. Never launches
/// a real controller, retrieves credentials or sends a physical operation.
@MainActor final class StudioUXSurfaceTourUITests: XCTestCase {
    private var forceLight = false
    // Every document-root label stays valid when the first/target rows scroll away.
    private var documentHistoryPopupContext: PopupEvidence {
        .labels(["New project", "Open project…", "Open recent", "Import model…", "Open G-code…",
                 "Open sample project", "Calibration…", "Save", "Save project copy…",
                 "Project history…", "Export", "Print plate…", "About PolyformSlicer"])
    }
    private func launch(device: String? = nil, grouping: Bool = false, large: Bool = false, surface: String? = nil, light: Bool = false, dropdownLongStream: Bool = false, withCube: Bool = false, sampled: Bool = false, emptyProject: Bool = false, deferGroupingReady: Bool = false) throws -> XCUIApplication {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Use the isolated visual capture runner")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        if sampled { app.launchEnvironment["STUDIO_UI_TEST_PREVIEW_SAMPLED"] = "1" }
        if let surface { app.launchEnvironment["STUDIO_UI_TEST_AWAY_SURFACE"] = surface }
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = light || forceLight ? "Light" : "Dark"
        if let device { app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = device }
        else if !grouping && !emptyProject { app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube" }
        if withCube { app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube" }
        if device == "dropdown-stream" { app.launchEnvironment["STUDIO_UI_TEST_DROPDOWN_REPORTS"] = "1" }
        if device == "dropdown-stream" && dropdownLongStream {
            app.launchEnvironment["STUDIO_UI_TEST_DROPDOWN_LONG_STREAM"] = "1"
        }
        if grouping { app.launchEnvironment["STUDIO_UI_TEST_GROUPING_FIXTURE"] = "1" }
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch(); addTeardownBlock { @MainActor in app.terminate() }
        if surface != nil { XCTAssertTrue(app.navigationBars.firstMatch.waitForExistence(timeout: 120)); return app }
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        if (device == nil && !grouping && !emptyProject) || withCube { XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 120)) }
        if grouping && !deferGroupingReady {
            // Process is the tab open at launch; the grouping summary lives on Printer & filaments.
            app.revealInspectorControl("grouping.summary")
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: app.buttons["grouping.summary"])
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 120), .completed)
        }
        return app
    }
    private func element(_ id: String, _ app: XCUIApplication) -> XCUIElement {
        // A sidebar control sits on one inspector tab: open that tab first.
        app.revealInspectorControl(id)
        return app.descendants(matching: .any)[id].firstMatch
    }
    private func tap(_ id: String, _ app: XCUIApplication, scroll: Bool = false) {
        let e = element(id, app)
        if scroll {
            _ = e.waitForExistence(timeout: 2)
            for _ in 0..<10 where !e.exists || !e.isHittable { app.swipeUp() }
        }
        XCTAssertTrue(e.waitForExistence(timeout: 20), id)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: e)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed, id)
        if scroll { for _ in 0..<8 where !e.isHittable { app.swipeUp() } }
        XCTAssertTrue(e.isHittable, id); e.tap()
    }
    private func tapMenu(_ title: String, _ app: XCUIApplication, context: PopupEvidence? = nil) {
        for _ in 0..<12 {
            do {
                // isHittable alone is insufficient for an overflowing native menu:
                // XCTest may then auto-scroll to an offscreen cached cell.
                let snapshot = try app.snapshot()
                if let popup = try popupSample(.labels([title]), root: snapshot) {
                    let visible = popup.visible.filter { ($0.id == title || $0.label == title) && $0.enabled }
                    if visible.count > 1 { XCTFail("Ambiguous visible menu choice: " + title); return }
                    if !visible.isEmpty {
                        let matches = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", title, title))
                            .allElementsBoundByIndex.filter {
                                $0.exists && $0.isEnabled && $0.isHittable
                            }
                        if matches.count > 1 { XCTFail("Ambiguous hittable menu choice: " + title); return }
                        if let item = matches.first {
                            // The coherent snapshot above proves the whole row is
                            // inside its popup. Do not mix in a separate live frame:
                            // let XCTest resolve this exact semantic target again
                            // after its own quiescence wait, instead of saving a point.
                            item.tap()
                            return
                        }
                        // Snapshot-visible but temporarily nonhittable/moving is
                        // not evidence of overflow. Retry without scrolling it away.
                        popupPause(0.3)
                        continue
                    }
                }
                guard let popup = try popupSample(context ?? .labels([title]), app: app) else {
                    recordPopupFailure("missing-choice-" + title, app: app)
                    XCTFail("No identified current popup for \(title); supply semantic submenu context")
                    return
                }
                guard popup.hasScrollBar else { XCTFail("Choice absent/disabled in a nonoverflowing popup: " + title); return }
                let known = popup.rows.first { $0.id == title || $0.label == title }
                let moveUp = known.map { $0.frame.minY >= popup.viewport.minY } ?? true
                popupDrag(popup, app: app, up: moveUp)
                popupPause(0.3)
            } catch { XCTFail("Cannot resolve popup for \(title): \(error)"); return }
        }
        XCTFail("Menu choice not reachable after bounded scrolling: " + title)
    }
    private func stop(_ name: String, _ app: XCUIApplication) {
        sleep(1)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + "-tree"; tree.lifetime = .keepAlways; add(tree)
        try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
        sleep(3)
    }

    func testLargestPaintGuidanceAndCutControlsRemainInsideTheirPanels() throws {
        executionTimeAllowance = 420
        let app = try launch(large: true, withCube: true)
        func contained(_ id: String, in owner: XCUIElement, minimumTarget: Bool = false) throws {
            let node = element(id, app)
            XCTAssertTrue(node.waitForExistence(timeout: 10), id)
            XCTAssertTrue(node.isHittable, id)
            let frame = node.frame, bounds = owner.frame.insetBy(dx: -1, dy: -1)
            XCTAssertTrue(bounds.contains(frame), "Full control stays inside its panel: " + id)
            if minimumTarget {
                XCTAssertGreaterThanOrEqual(frame.width, 44, id)
                XCTAssertGreaterThanOrEqual(frame.height, 44, id)
            }
        }
        tap("tool.paint", app)
        let paint = element("paint.bar", app), capsule = element("paint.capsule", app)
        XCTAssertTrue(paint.waitForExistence(timeout: 15))
        for kind in ["supports", "colour", "fuzzy"] {
            tap("paint.tab." + kind, app)
            let status = element("paint.status", app), hint = element("paint.viewHint", app)
            XCTAssertTrue(status.waitForExistence(timeout: 10) && hint.exists)
            let screen = app.frame.insetBy(dx: 1, dy: 1)
            XCTAssertTrue(screen.contains(status.frame) && screen.contains(hint.frame))
            XCTAssertGreaterThanOrEqual(status.frame.minY, capsule.frame.maxY + 3)
            XCTAssertGreaterThanOrEqual(hint.frame.minY, status.frame.maxY - 1)
            XCTAssertLessThanOrEqual(hint.frame.maxY + 8, paint.frame.minY,
                                      "Readable guidance must leave the paint controls unobscured")
            stop("q36-paint-guidance-" + kind, app)
        }
        tap("paint.more", app)
        tapMenu("Section view", app, context: .labels(["Section view", "Erase all painting", "Show wireframe"]))
        let section = element("paint.sectionRow", app)
        XCTAssertTrue(section.waitForExistence(timeout: 10))
        try contained("paint.section", in: section)
        try contained("paint.section.reset", in: section, minimumTarget: true)
        try contained("paint.section.close", in: section, minimumTarget: true)
        XCTAssertGreaterThanOrEqual(element("paint.section.reset", app).frame.minY,
                                    element("paint.section", app).frame.maxY,
                                    "Reset moves beneath the slider at largest text")
        XCTAssertLessThan(element("paint.viewHint", app).frame.maxY, paint.frame.minY)
        stop("q36-paint-section-complete", app)
        tap("paint.section.close", app); tap("paint.done", app)
        tap("tool.cut", app)
        let card = element("cut.card", app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        let scroll = card.scrollViews.firstMatch
        XCTAssertTrue(scroll.exists)
        _ = revealContainedControl("cut.pickFace", in: app, container: scroll)
        try contained("cut.pickFace", in: card, minimumTarget: true)
        tap("cut.pickFace", app)
        try contained("cut.pickFace", in: card, minimumTarget: true)
        stop("q36-cut-face-cancel", app)
        tap("cut.pickFace", app)
        for axis in ["x", "y", "z"] {
            let id = "cut.rotation." + axis
            _ = revealContainedControl(id, in: app, container: scroll)
            try contained(id, in: card, minimumTarget: true)
            XCTAssertEqual(element(id, app).label, axis.uppercased() + " in degrees")
            stop("q36-cut-rotation-" + axis, app)
        }
        _ = revealContainedControl("cut.pieces.find", in: app, container: scroll)
        try contained("cut.pieces.find", in: card, minimumTarget: true)
        let piecesTitle = card.staticTexts["Pieces"].firstMatch
        XCTAssertTrue(piecesTitle.isHittable && card.frame.contains(piecesTitle.frame))
        let caption = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 12),
            compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge))
        let piecesWidth = ("Pieces" as NSString).size(withAttributes: [.font: caption]).width
        XCTAssertGreaterThanOrEqual(piecesTitle.frame.width + 1, ceil(piecesWidth))
        XCTAssertFalse(piecesTitle.frame.intersects(element("cut.pieces.find", app).frame),
                       "Pieces title and Choose sides need separate complete space")
        stop("q38-cut-pieces-header", app)
        try contained("cut.connectors.edit", in: card, minimumTarget: true)
        tap("cut.connectors.edit", app)
        for kind in ["plug", "dowel", "snap", "thread"] {
            let id = "cut.connector.type." + kind
            _ = revealContainedControl(id, in: app, container: scroll)
            try contained(id, in: card, minimumTarget: true)
            XCTAssertEqual(element(id, app).label, kind.capitalized)
            tap(id, app)
            XCTAssertTrue(app.buttons[id].isSelected)
        }
        stop("q36-cut-type-rows", app)
        _ = revealContainedControl("cut.connector.type.plug", in: app, container: scroll)
        tap("cut.connector.type.plug", app)
        _ = revealContainedControl("cut.connector.addCentre", in: app, container: scroll)
        try contained("cut.connector.addCentre", in: card, minimumTarget: true)
        tap("cut.connector.addCentre", app)
        try contained("cut.connector.clear", in: card, minimumTarget: true)
        let heading = app.staticTexts["Connectors"].firstMatch
        XCTAssertTrue(heading.isHittable && card.frame.contains(heading.frame))
        XCTAssertFalse(heading.frame.intersects(element("cut.connector.clear", app).frame),
                       "Connectors heading and Remove all must stay separate")
        stop("q36-cut-centre", app)
        _ = revealContainedControl("cut.connector.flip", in: app, container: scroll)
        try contained("cut.connector.flip", in: card, minimumTarget: true)
        try contained("cut.connector.cancel", in: card, minimumTarget: true)
        try contained("cut.connector.confirm", in: card, minimumTarget: true)
        stop("q36-cut-flip-and-footer", app)
        tap("cut.connector.cancel", app); tap("mode.done", app)
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 15))
    }

    func testDeviceOverviewLayoutInLightAndDark() throws {
        for light in [true, false] {
            let app = try launch(device: "filament", light: light)
            tap("workspace.device", app)
            XCTAssertTrue(element("controls.card", app).waitForExistence(timeout: 30))
            stop("device-overview-" + (light ? "light" : "dark"), app)
            tap("device.tab.hotends", app)
            stop("device-hotends-" + (light ? "light" : "dark"), app)
            app.terminate()
        }
    }

    func testAwayAllSettingsTabsInLightMode() throws {
        forceLight = true
        try testSettingsScopesAndPages()
    }
    func testAwayDevicePagesInLightMode() throws {
        forceLight = true
        try testDevicePreferencesAndInlineControls()
    }
    func testAwayFilamentAndStoragePagesInLightMode() throws {
        forceLight = true
        try testFilamentSetupAndDryingSurfaces()
        try testCalibrationAssistantAndStorageSurfaces()
    }

    func testAwayCameraAndDedicatedSyncAndSkipStates() throws {
        let camera = try launch(surface: "camera", light: true)
        XCTAssertTrue(element("device.camera.fullScreen", camera).waitForExistence(timeout: 15))
        stop("away-simulated-camera", camera)
        tap("device.camera.fullScreen", camera)
        XCTAssertTrue(element("device.camera.fullScreen.image", camera).waitForExistence(timeout: 10))
        stop("away-simulated-camera-fullscreen", camera)
        tap("device.camera.fullScreen.done", camera)
        camera.terminate()
        let sync = try launch(device: "filament", surface: "sync", light: true)
        stop("away-dedicated-sync", sync); sync.terminate()
        let skip = try launch(device: "task-controls", surface: "skip", light: true)
        stop("away-skip-without-file-transport", skip); skip.terminate()
    }

    func testAwaySVGEditorsAndColourImportInLightMode() throws {
        for surface in ["svg", "svg-edit", "colors"] {
            let app = try launch(surface: surface, light: true)
            stop("away-light-" + surface, app)
            app.buttons["Cancel"].firstMatch.tap()
            XCTAssertTrue(app.buttons["workspace.prepare"].waitForExistence(timeout: 10))
            app.terminate()
        }
    }

    func testAwayRemoteSetupStatesInLightMode() throws {
        for state in ["remote-pairing", "remote-saved", "remote-recovery"] {
            let app = try launch(surface: state, light: true)
            if state == "remote-pairing" { XCTAssertTrue(element("pairing.searching", app).waitForExistence(timeout: 15)) }
            if state == "remote-saved" {
                XCTAssertTrue(element("connection.headline", app).waitForExistence(timeout: 15))
                XCTAssertTrue(app.buttons["connection.reset"].exists)
            }
            if state == "remote-recovery" { XCTAssertTrue(element("setup.recovery", app).waitForExistence(timeout: 15)) }
            stop("away-" + state, app)
            app.terminate()
        }
    }

    func testAwayStructuredPointEditorAndCancel() throws {
        let app = try launch(grouping: true, light: true)
        app.openAllSettingsSearch()
        let search = app.textFields["settings.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10)); search.tap(); search.typeText("printable_area")
        stop("away-point-setting-search", app)
        tap("settings.complex.printable_area", app, scroll: true)
        stop("away-point-editor", app)
        let x = app.textFields["settings.structured.0.0"]
        XCTAssertTrue(x.waitForExistence(timeout: 10)); x.tap(); x.typeText("-")
        stop("away-point-editor-keyboard", app)
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertFalse(element("settings.structured.0.0", app).exists)
        stop("away-point-editor-cancelled", app)
    }

    func testAwayLightAppearanceAndAppSettings() throws {
        let app = try launch()
        stop("away-dark-prepare", app)
        tap("app.settings.open", app)
        XCTAssertTrue(app.buttons["Light"].waitForExistence(timeout: 10)); app.buttons["Light"].tap()
        stop("away-light-app-settings", app)
        tap("app.settings.connection", app) // App Settings › Connection
        XCTAssertTrue(app.navigationBars["Connection"].waitForExistence(timeout: 10))
        stop("away-light-remote-setup", app)
        let host = app.textFields["device.host"]
        let manualFallback = app.buttons["connection.manualFallback"]
        if manualFallback.exists {
            tap("connection.manualFallback", app)
        } else if !host.exists {
            let setup = element("connection.tab", app)
            let manual = setup.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Manual")).firstMatch
            XCTAssertTrue(manual.waitForExistence(timeout: 5))
            manual.tap()
        }
        XCTAssertTrue(host.waitForExistence(timeout: 10))
        stop("away-light-printer-setup", app)
        let back = app.navigationBars["Connection"].buttons["BackButton"]
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.tap()
        tap("app.settings.done", app)
        stop("away-light-prepare", app)
        tap("workspace.preview", app)
        XCTAssertTrue(element("preview.result", app).waitForExistence(timeout: 180))
        stop("away-light-preview", app)
        tap("workspace.device", app)
        stop("away-light-device", app)
        tap("app.settings.open", app)
        app.buttons["Dark"].tap(); stop("away-dark-app-settings", app)
        tap("app.settings.done", app)
        tap("workspace.prepare", app)
        stop("away-dark-prepare-restored", app)
        tap("app.settings.open", app)
        app.buttons["System"].tap(); stop("away-system-app-settings", app)
    }

    func testAwayLargestAppSettingsAndHistory() throws {
        let app = try launch(large: true)
        tap("app.settings.open", app); app.buttons["Light"].tap()
        stop("away-largest-app-settings", app)
        tap("app.settings.connection", app, scroll: true) // App Settings › Connection
        XCTAssertTrue(app.navigationBars["Connection"].waitForExistence(timeout: 10))
        stop("away-largest-remote-setup", app)
        app.navigationBars["Connection"].buttons.element(boundBy: 0).tap() // Connection › App Settings
        tap("app.settings.done", app)
        tap("document.actions", app); tapMenu("Project history…", app, context: documentHistoryPopupContext)
        stop("away-largest-project-history", app)
        tap("history.save", app)
        let saved = app.staticTexts["Saved version"].firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 60))
        stop("away-largest-saved-version", app)
    }

    func testAwayFullLayerDetailAndHistoryRestore() throws {
        let app = try launch(sampled: true)
        tap("document.actions", app); tapMenu("Project history…", app, context: documentHistoryPopupContext)
        tap("history.save", app)
        XCTAssertTrue(app.staticTexts["Saved version"].firstMatch.waitForExistence(timeout: 60))
        stop("away-project-history", app)
        app.buttons["Done"].firstMatch.tap()
        tap("workspace.preview", app)
        XCTAssertTrue(element("preview.result", app).waitForExistence(timeout: 180))
        tap("preview.fullDetail", app, scroll: true)
        stop("away-detail-requested", app)
        let full = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '· full detail'")).firstMatch
        XCTAssertTrue(full.waitForExistence(timeout: 60))
        stop("away-full-layer-detail", app)
        tap("preview.detail.cancel", app, scroll: true)
        stop("away-preview-overview", app)
        tap("document.actions", app); tapMenu("Project history…", app, context: documentHistoryPopupContext)
        let saved = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'history.version.'")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 20)); saved.tap()
        stop("away-history-restore-confirmation", app)
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(element("history.save", app).exists)
    }

    /// Visual drying controls change only a draft; a separate review still
    /// precedes any command. All states here come from the offline fixture.
    func testGraphicalDryingDraftAndReviewInLightAndDark() throws {
        for light in [true, false] {
            let suffix = light ? "light" : "dark"
            let app = try launch(device: "filament", light: light)
            tap("workspace.device", app)
            tap("device.filaments.unit.128", app, scroll: true)
            tap("device.ams.dry.128", app, scroll: true)
            XCTAssertTrue(element("drying.timeLeft", app).waitForExistence(timeout: 10))
            XCTAssertFalse(element("drying.next", app).exists)
            stop("drying-graphic-active-" + suffix, app)
            tap("drying.close", app)
            tap("device.filaments.unit.0", app, scroll: true)
            tap("device.ams.dry.0", app, scroll: true)
            let temperature = app.textFields["drying.temperature"]
            let duration = app.textFields["drying.hours"]
            XCTAssertTrue(temperature.waitForExistence(timeout: 10))
            let presetsReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "45"), object: temperature)
            XCTAssertEqual(XCTWaiter.wait(for: [presetsReady], timeout: 20), .completed)
            XCTAssertEqual(duration.value as? String, "12")
            for id in ["drying.temperature.decrement", "drying.temperature.increment", "drying.hours.decrement", "drying.hours.increment"] {
                let button = app.buttons[id]
                XCTAssertTrue(button.isHittable)
                XCTAssertGreaterThanOrEqual(button.frame.width, 43.5)
                XCTAssertGreaterThanOrEqual(button.frame.height, 43.5)
            }
            XCTAssertTrue(app.buttons["drying.next"].isHittable)
            stop("drying-graphic-idle-" + suffix, app)
            tap("drying.temperature.increment", app)
            XCTAssertEqual(temperature.value as? String, "46")
            XCTAssertFalse(app.buttons["drying.next"].isEnabled, "PLA heat limit still blocks review")
            XCTAssertTrue(element("drying.validation", app).exists)
            stop("drying-graphic-material-limit-" + suffix, app)
            tap("drying.temperature.decrement", app)
            // The edge of the stepper strip must work, not only its plus glyph.
            app.buttons["drying.hours.increment"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            XCTAssertEqual(temperature.value as? String, "45")
            XCTAssertEqual(duration.value as? String, "13")
            tap("drying.next", app)
            XCTAssertTrue(app.buttons["drying.start"].waitForExistence(timeout: 10))
            for slot in ["A1", "A2", "A3", "A4"] {
                XCTAssertTrue(element("drying.slot." + slot, app).exists, "Every reported spool remains identifiable")
            }
            stop("drying-graphic-review-" + suffix, app)
            let reviewTop = app.navigationBars.firstMatch.buttons.allElementsBoundByIndex.map { $0.frame.maxY }.max() ?? 0
            let reviewBottom = app.buttons["drying.start"].frame.minY - 12
            for id in ["drying.summary.temperature", "drying.summary.duration", "drying.rotate"] {
                let choice = element(id, app)
                XCTAssertTrue(choice.exists && choice.isHittable, "Review choices fit without scrolling: " + id)
                XCTAssertGreaterThanOrEqual(choice.frame.minY, reviewTop)
                XCTAssertLessThanOrEqual(choice.frame.maxY, reviewBottom,
                                        "The complete review choice stays above the pinned action: " + id)
            }
            // Never tap Start or Stop, even though the fixture is isolated.
            tap("drying.back", app)
            XCTAssertEqual(duration.value as? String, "13", "Back preserves the chosen duration")
            tap("drying.preset", app)
            tap("drying.preset.cancel", app)
            XCTAssertEqual(duration.value as? String, "13", "Cancelling the chooser preserves the drying draft")
            XCTAssertEqual(temperature.value as? String, "45")
            tap("drying.close", app)
            app.terminate()
        }
    }

    func testGraphicalDryingControlsRemainReachableAtLargestText() throws {
        let app = try launch(device: "filament", large: true, surface: "drying", light: true)
        let scroll = app.scrollViews["drying.content"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 20))
        XCTAssertTrue(element("drying.diagram", app).exists)
        stop("drying-graphic-largest-spools", app)
        _ = revealContainedControl("drying.temperature", in: app, container: scroll)
        stop("drying-graphic-largest-temperature", app)
        _ = revealContainedControl("drying.hours.increment", in: app, container: scroll)
        stop("drying-graphic-largest-duration", app)
        tap("drying.next", app)
        XCTAssertTrue(app.buttons["drying.start"].waitForExistence(timeout: 10))
        _ = revealContainedControl("drying.rotate", in: app, container: scroll)
        stop("drying-graphic-largest-review", app)
        tap("drying.back", app)
        XCTAssertTrue(app.buttons["drying.next"].waitForExistence(timeout: 10))
    }

    func testGraphicalDryingBlockedOutletInNormalAndLargestText() throws {
        for large in [false, true] {
            let app = try launch(device: "filament", large: large, surface: "drying-blocked", light: true)
            XCTAssertTrue(element("drying.blocked", app).waitForExistence(timeout: 15))
            XCTAssertFalse(app.buttons["drying.next"].exists)
            XCTAssertFalse(app.buttons["drying.start"].exists)
            stop("drying-graphic-outlet-" + (large ? "largest-top" : "normal"), app)
            let unload = revealContainedControl("drying.unload", in: app, container: app.scrollViews["drying.content"])
            XCTAssertGreaterThanOrEqual(unload.frame.width, 43.5)
            XCTAssertGreaterThanOrEqual(unload.frame.height, 43.5)
            stop("drying-graphic-outlet-" + (large ? "largest-control" : "control"), app)
            // The fixture exposes the action; the test deliberately never invokes it.
            app.terminate()
        }
    }

    func testGraphicalDryingMixedMaterialsKeepStartBlocked() throws {
        let app = try launch(device: "filament", surface: "drying", light: true)
        tap("drying.preset", app)
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap(); search.typeText("Bambu PETG HF")
        tap("filament.slot.preset.GFG02", app)
        let temperature = app.textFields["drying.temperature"]
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (Int(temperature.value as? String ?? "") ?? 0) > 45
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 10), .completed)
        tap("drying.next", app)
        XCTAssertTrue(element("drying.guide.remove", app).waitForExistence(timeout: 10))
        for slot in ["A1", "A2"] {
            XCTAssertTrue(element("drying.slot." + slot, app).label.contains("withdraw filament"))
        }
        XCTAssertFalse(app.buttons["drying.start"].isEnabled, "Mixed PLA spools still block the hotter PETG drying cycle")
        stop("drying-graphic-review-mixed-materials", app)
        XCTAssertLessThanOrEqual(app.buttons["drying.start"].frame.maxY - app.navigationBars.firstMatch.frame.minY, 620,
                                "Returning from the preset list must not retain an oversized review sheet")
        let footerTop = app.buttons["drying.start"].frame.minY - 12
        for id in ["drying.summary.temperature", "drying.summary.duration", "drying.rotate"] {
            let choice = element(id, app)
            XCTAssertTrue(choice.isHittable)
            XCTAssertLessThanOrEqual(choice.frame.maxY, footerTop)
        }
        // Review only. Never start, stop or unload.
        tap("drying.back", app)
    }

    func testGraphicalDryingNumericInputKeepsInvalidDraftVisible() throws {
        let app = try launch(device: "filament", surface: "drying", light: true)
        XCTAssertTrue(app.textFields["drying.temperature"].waitForExistence(timeout: 15))
        replaceFormValue("drying.temperature", with: "100", in: app)
        XCTAssertGreaterThan(app.keyboards.firstMatch.frame.height, 200,
                             "This capture must include real keyboard keys, not only an accessory bar")
        XCTAssertEqual(app.textFields["drying.temperature"].value as? String, "100")
        XCTAssertTrue(app.buttons["drying.temperature.decrement"].isEnabled)
        XCTAssertFalse(app.buttons["drying.temperature.increment"].isEnabled,
                       "The controls must validate the displayed100, not an older10")
        XCTAssertFalse(app.buttons["drying.next"].isEnabled)
        XCTAssertTrue(element("drying.validation", app).exists)
        stop("drying-graphic-typed-temperature-keyboard", app)
        let done = app.buttons["drying.keyboardDone"]
        if done.exists && done.isHittable { done.tap() }
        else { app.navigationBars.firstMatch.staticTexts.firstMatch.tap() }
        XCTAssertEqual(app.textFields["drying.temperature"].value as? String, "100",
                       "Dismissing the keyboard must preserve every entered digit")
        XCTAssertFalse(app.buttons["drying.next"].isEnabled)
        stop("drying-graphic-typed-temperature-invalid", app)
        replaceFormValue("drying.temperature", with: "45", in: app)
        app.buttons["drying.keyboardDone"].tap()
        XCTAssertEqual(app.textFields["drying.temperature"].value as? String, "45")
        XCTAssertTrue(app.buttons["drying.next"].isEnabled)

        replaceFormValue("drying.hours", with: "1.5", in: app)
        app.buttons["drying.keyboardDone"].tap()
        XCTAssertEqual(app.textFields["drying.hours"].value as? String, "1.5",
                       "Invalid fractional input must remain visible rather than use an older valid value")
        XCTAssertFalse(app.buttons["drying.next"].isEnabled)
        XCTAssertTrue(element("drying.validation", app).label.contains("whole number of hours"))
        stop("drying-graphic-typed-duration-invalid", app)
        replaceFormValue("drying.hours", with: "12", in: app)
        app.buttons["drying.keyboardDone"].tap()
        XCTAssertEqual(app.textFields["drying.hours"].value as? String, "12")
        XCTAssertTrue(app.buttons["drying.next"].isEnabled)
        // Invalid input remains a draft; never invoke a hardware operation.
    }

    func testFilamentSetupAndDryingSurfaces() throws {
        let app = try launch(device: "filament")
        tap("workspace.device", app)
        tap("device.filaments.slot.A3", app, scroll: true)
        XCTAssertTrue(element("filament.slot.sheet", app).waitForExistence(timeout: 10))
        stop("ux-third-party-filament", app)
        tap("filament.slot.preset", app)
        stop("ux-filament-preset-choices", app)
        // Closing and reopening the app exits any system menu without a write.
        app.terminate(); app.launch(); tap("workspace.device", app)
        tap("device.filaments.amsSettings", app, scroll: true)
        stop("ux-ams-settings", app)
        tap("ams.settings.close", app)
        tap("device.filaments.unit.128", app)
        tap("device.ams.dry.128", app, scroll: true)
        stop("ux-ams-drying-active", app)
        tap("drying.close", app)
        tap("device.filaments.unit.0", app)
        tap("device.ams.dry.0", app, scroll: true)
        stop("ux-ams-drying-idle", app)
        tap("drying.next", app)
        stop("ux-ams-drying-review-top", app)
        let start = app.buttons["drying.start"]
        for _ in 0..<8 where !start.isHittable { app.swipeUp() }
        XCTAssertTrue(start.exists && start.isHittable)
        stop("ux-ams-drying-review", app) // Review only; never start drying.
        tap("drying.close", app)
    }

    func testCalibrationAssistantAndStorageSurfaces() throws {
        let app = try launch(device: "filament")
        tap("workspace.device", app)
        tap("device.more", app); tap("device.calibration.open", app)
        XCTAssertTrue(element("calibration.sheet", app).waitForExistence(timeout: 10))
        stop("ux-printer-calibration", app)
        tap("calibration.history.refresh", app, scroll: true) // Fake read-only history.
        sleep(2); stop("ux-flow-history", app)
        let edits = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'calibration.history.edit.'"))
        XCTAssertTrue(edits.firstMatch.waitForExistence(timeout: 10))
        for _ in 0..<5 where !edits.firstMatch.isHittable { app.swipeUp() }
        app.swipeUp(); stop("ux-flow-history-rows", app)
        edits.firstMatch.tap(); stop("ux-flow-profile-edit", app)
        let editBar = app.navigationBars["Edit flow dynamics profile"]
        let cancelEdit = editBar.buttons["calibration.edit.cancel"]
        XCTAssertTrue(cancelEdit.waitForExistence(timeout: 10))
        cancelEdit.tap()
        let editDismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: editBar)
        XCTAssertEqual(XCTWaiter.wait(for: [editDismissed], timeout: 10), .completed)
        let calibrationBar = app.navigationBars["Calibration"]
        let close = calibrationBar.buttons["calibration.close"]
        let closeReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: close)
        XCTAssertEqual(XCTWaiter.wait(for: [closeReady], timeout: 10), .completed)
        close.tap()
        let calibrationDismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: calibrationBar)
        XCTAssertEqual(XCTWaiter.wait(for: [calibrationDismissed], timeout: 10), .completed)
        tap("device.tab.assistant", app)
        tap("assistant.fixture.inject.0300800A", app, scroll: true)
        app.swipeDown(); app.swipeDown(); stop("ux-assistant-notice", app)
        tap("device.tab.storage", app)
        XCTAssertTrue(element("storage.item.Benchy.gcode.3mf", app).waitForExistence(timeout: 20))
        stop("ux-storage-files", app)
        tap("storage.item.Benchy.gcode.3mf", app)
        XCTAssertTrue(element("storage.detail.plate.2", app).waitForExistence(timeout: 30))
        stop("ux-storage-file-detail", app)
        tap("storage.detail.plate.2", app)
        tap("storage.detail.print", app, scroll: true)
        XCTAssertTrue(element("storage.print.review", app).waitForExistence(timeout: 10))
        stop("ux-storage-print-review", app)
        tap("storage.print.cancel", app)
        tap("storage.detail.close", app)
    }

    func testProfileAndGroupingSurfaces() throws {
        let app = try launch(grouping: true)
        tap("profiles.printer.open", app)
        stop("ux-printer-menu", app)
        tapMenu("Select or remove printers…", app, context: .identifierPrefix("profiles.printer.model."))
        XCTAssertTrue(element("profiles.cancel", app).waitForExistence(timeout: 10))
        stop("ux-printer-profile-browser", app)
        tap("profiles.cancel", app)
        tap("grouping.summary", app)
        stop("ux-nozzle-grouping", app)
        tap("grouping.done", app)
        tap("profiles.filament.open", app)
        tapMenu("Add or remove filaments…", app, context: .identifierPrefix("profiles.filament.0."))
        stop("ux-filament-profile-browser", app)
        tap("profiles.cancel", app)
        tap("profiles.filament.manage", app)
        tapMenu("Flushing volumes…", app)
        XCTAssertTrue(app.buttons["flush.done"].waitForExistence(timeout: 20))
        stop("ux-flushing-volumes", app)
        app.buttons["Cancel"].firstMatch.tap()
    }

    func testFlushingMatrixAtLargestTextScrollsHeadersAndKeepsPresetGroupingOnCancel() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Local simulator grouping fixture only")
        #else
        executionTimeAllowance = 300
        let deadline = ProcessInfo.processInfo.systemUptime + 300
        // Only this new largest-text case defers the grouping gate until the
        // compact Print setup inspector is open. Normal journeys keep their gate.
        let app = try launch(grouping: true, large: true, light: true, deferGroupingReady: true)
        defer { app.terminate() }
        func budget() throws {
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime, deadline, "Flushing layout journey remains bounded")
            if ProcessInfo.processInfo.systemUptime >= deadline { throw RemainingMenuFailure.failed("flushing layout budget") }
        }
        func wait(_ reason: String, seconds: TimeInterval = 15, _ predicate: @escaping () -> Bool) throws {
            try budget()
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in predicate() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: min(seconds, deadline - ProcessInfo.processInfo.systemUptime)),
                           .completed, reason)
            try budget()
        }
        func one(_ root: XCUIElementSnapshot, _ id: String, type: XCUIElement.ElementType? = nil) throws -> XCUIElementSnapshot {
            var matches: [XCUIElementSnapshot] = []
            func walk(_ node: XCUIElementSnapshot) {
                if node.identifier == id && (type == nil || node.elementType == type) { matches.append(node) }
                node.children.forEach(walk)
            }
            walk(root)
            XCTAssertEqual(matches.count, 1, "One current semantic owner: " + id)
            return try XCTUnwrap(matches.first, id)
        }
        let printer = element("profiles.printer.open", app)
        if !printer.exists {
            let sidebar = app.buttons["sidebar.toggle"]
            try wait("Compact Sidebar entry is reachable") { sidebar.exists && sidebar.isEnabled && sidebar.isHittable }
            if sidebar.value as? String == "Hidden" { sidebar.tap() }
        }
        try wait("Local three-filament grouping fixture finishes", seconds: 120) {
            self.element("profiles.filament.open.3", app).exists &&
                self.element("profiles.filament.open.3", app).isEnabled && self.element("grouping.summary", app).exists
        }
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        _ = revealContainedControl("grouping.summary", in: app, container: sidebar)
        let stateIDs = ["profiles.printer.open", "profiles.filament.open", "profiles.filament.open.2",
                        "profiles.filament.open.3", "grouping.summary"]
        func presetAndGroupingState() throws -> [String: String] {
            let root = try app.snapshot()
            return try Dictionary(uniqueKeysWithValues: stateIDs.map { id in
                let node = try one(root, id, type: .button)
                let value = try XCTUnwrap(node.value as? String, "Read the actual preset/grouping value: " + id)
                XCTAssertFalse(value.isEmpty, "A missing value cannot prove Cancel preservation: " + id)
                return (id, node.label + "|" + value)
            })
        }
        let original = try presetAndGroupingState()
        XCTAssertFalse(try one(app.snapshot(), "grouping.summary", type: .button).label.isEmpty)
        _ = revealContainedControl("profiles.filament.manage", in: app, container: sidebar)
        tap("profiles.filament.manage", app)
        tapMenu("Flushing volumes…", app, context: .labels([
            "Add a different filament…", "Import filament presets…", "Use AMS materials and colors",
            "Add or remove filaments…", "Flushing volumes…"
        ]))
        try wait("Flushing table loads") { app.buttons["flush.done"].exists && app.buttons["flush.done"].isEnabled }
        let vertical = app.scrollViews["flush.content.scroll"]
        let horizontal = app.scrollViews["flush.matrix.scroll"]
        XCTAssertTrue(vertical.waitForExistence(timeout: 10) && horizontal.exists)
        _ = revealContainedControl("flush.cell.2.1", in: app, container: vertical)
        // Expose the last source chip before measuring the whole three-row
        // fixture; viewport assertions below must prove the full column fits.
        _ = revealContainedControl("flush.row.3", in: app, container: vertical)

        struct MatrixSample {
            let viewport: CGRect
            let nodes: [String: XCUIElementSnapshot]
        }
        let nodeIDs = ["flush.axis.to", "flush.axis.from", "flush.column.1", "flush.column.2", "flush.column.3",
                       "flush.row.1", "flush.row.2", "flush.row.3",
                       "flush.cell.2.1", "flush.cell.1.3", "flush.cell.2.3"]
        func sample() throws -> MatrixSample {
            try budget()
            let root = try app.snapshot()
            let outer = try one(root, "flush.content.scroll", type: .scrollView)
            let owner = try one(root, "flush.matrix.scroll", type: .scrollView)
            let navigation = try one(root, "Flushing volumes", type: .navigationBar)
            var visible = owner.frame.intersection(outer.frame).intersection(root.frame)
            let top = max(visible.minY, navigation.frame.maxY + 2)
            visible = CGRect(x: visible.minX, y: top, width: visible.width, height: max(0, visible.maxY - top))
            let nodes = try Dictionary(uniqueKeysWithValues: nodeIDs.map { id in (id, try one(owner, id)) })
            return MatrixSample(viewport: visible, nodes: nodes)
        }
        func assertVisible(_ id: String, in sample: MatrixSample) throws {
            let node = try XCTUnwrap(sample.nodes[id])
            XCTAssertTrue(sample.viewport.insetBy(dx: -1, dy: -1).contains(node.frame),
                          "The complete header/control is in its actual matrix viewport: " + id)
        }
        let initial = try sample()
        XCTAssertGreaterThan(initial.viewport.width, 100)
        XCTAssertGreaterThan(initial.viewport.height, 60)
        let frozenIDs = ["flush.axis.to", "flush.axis.from", "flush.row.1", "flush.row.2", "flush.row.3"]
        for id in frozenIDs + ["flush.column.1", "flush.cell.2.1"] {
            try assertVisible(id, in: initial)
        }
        let to = try XCTUnwrap(initial.nodes["flush.axis.to"])
        let from = try XCTUnwrap(initial.nodes["flush.axis.from"])
        XCTAssertEqual(to.label, "To →"); XCTAssertEqual(from.label, "From ↓")
        XCTAssertGreaterThanOrEqual(from.frame.minY, to.frame.maxY + 1)
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let captionSize = UIFontMetrics(forTextStyle: .caption1).scaledValue(for: 12, compatibleWith: traits)
        let captionFont = UIFont.systemFont(ofSize: captionSize)
        for node in [to, from] {
            let required = (node.label as NSString).size(withAttributes: [.font: captionFont])
            XCTAssertGreaterThanOrEqual(node.frame.width + 1, ceil(required.width), "No lone wrapped arrow")
            XCTAssertLessThanOrEqual(node.frame.height, ceil(captionFont.lineHeight) + 2)
        }
        let firstHeader = try XCTUnwrap(initial.nodes["flush.column.1"])
        let firstCell = try XCTUnwrap(initial.nodes["flush.cell.2.1"])
        XCTAssertEqual(firstHeader.frame.midX, firstCell.frame.midX, accuracy: 1.5)
        XCTAssertEqual(try XCTUnwrap(initial.nodes["flush.row.2"]).frame.midY, firstCell.frame.midY, accuracy: 1.5)
        XCTAssertGreaterThanOrEqual(firstCell.frame.height, 43.5)
        XCTAssertGreaterThanOrEqual(firstCell.frame.width, 43.5)
        let lastBefore = try XCTUnwrap(initial.nodes["flush.column.3"])
        XCTAssertGreaterThan(lastBefore.frame.maxX, initial.viewport.maxX + 2,
                             "Largest-text fixture has measured horizontal overflow, not a no-op swipe")
        remainingCapture("flush-largest-left-headers")
        var current = initial
        var movements: [[String: Any]] = []
        for attempt in 0..<4 {
            let last = try XCTUnwrap(current.nodes["flush.column.3"])
            if current.viewport.insetBy(dx: -1, dy: -1).contains(last.frame) { break }
            try budget()
            // Drag only in the noneditable column-header band, within this
            // measured horizontal owner; never start on a numeric TextField.
            let y = try XCTUnwrap(current.nodes["flush.column.1"]).frame.midY
            XCTAssertTrue(y > current.viewport.minY && y < current.viewport.maxY)
            let distance = min(320, current.viewport.width * 0.65)
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let beforeX = last.frame.midX
            origin.withOffset(CGVector(dx: current.viewport.midX + distance / 2, dy: y))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(
                    CGVector(dx: current.viewport.midX - distance / 2, dy: y)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
            current = try sample()
            let afterX = try XCTUnwrap(current.nodes["flush.column.3"]).frame.midX
            XCTAssertLessThan(afterX, beforeX - 8, "Actual header geometry must advance on every horizontal drag")
            XCTAssertEqual(current.viewport.minX, initial.viewport.minX, accuracy: 2)
            XCTAssertEqual(current.viewport.width, initial.viewport.width, accuracy: 2)
            movements.append(["attempt": attempt + 1, "beforeLastHeaderX": beforeX, "afterLastHeaderX": afterX,
                              "viewport": String(describing: current.viewport)])
        }
        try assertVisible("flush.column.3", in: current)
        try assertVisible("flush.cell.1.3", in: current)
        try assertVisible("flush.cell.2.3", in: current)
        for id in frozenIDs {
            try assertVisible(id, in: current)
            let before = try XCTUnwrap(initial.nodes[id])
            let after = try XCTUnwrap(current.nodes[id])
            XCTAssertEqual(after.label, before.label, "Horizontal movement preserves source identity: " + id)
            XCTAssertEqual(after.frame.minX, before.frame.minX, accuracy: 1.5,
                           "Actual AX source-column bounds stay pinned: " + id)
        }
        for row in 1...3 {
            XCTAssertEqual(try XCTUnwrap(current.nodes["flush.row.\(row)"]).label, "Filament \(row)")
        }
        for row in 1...2 {
            let source = try XCTUnwrap(current.nodes["flush.row.\(row)"])
            let destination = try XCTUnwrap(current.nodes["flush.cell.\(row).3"])
            XCTAssertEqual(destination.label, "From filament \(row) to filament 3")
            XCTAssertEqual(source.frame.midY, destination.frame.midY, accuracy: 1.5,
                           "Pinned source key shares its actual destination row height")
            XCTAssertGreaterThanOrEqual(destination.frame.minX, source.frame.maxX + 7,
                                        "Fully visible destination cells do not overlap their source keys")
        }
        let finalHeader = try XCTUnwrap(current.nodes["flush.column.3"])
        let finalCell = try XCTUnwrap(current.nodes["flush.cell.1.3"])
        XCTAssertEqual(finalHeader.frame.midX, finalCell.frame.midX, accuracy: 1.5)
        XCTAssertEqual(finalCell.label, "From filament 1 to filament 3")
        XCTAssertGreaterThanOrEqual(finalCell.frame.width, 43.5)
        XCTAssertGreaterThanOrEqual(finalCell.frame.height, 43.5)
        XCTAssertFalse(movements.isEmpty)
        let motion = XCTAttachment(string: String(describing: movements))
        motion.name = "flush-largest-real-horizontal-progress"; motion.lifetime = .keepAlways; add(motion)
        remainingCapture("flush-largest-right-headers")
        _ = revealContainedControl("flush.auto", in: app, container: vertical)
        let root = try app.snapshot()
        let label = try one(root, "flush.multiplier.label")
        let multiplier = try one(root, "flush.multiplier", type: .textField)
        let automatic = try one(root, "flush.auto", type: .button)
        let content = try one(root, "flush.content.scroll", type: .scrollView).frame.intersection(root.frame)
        for node in [label, multiplier, automatic] {
            XCTAssertTrue(content.contains(node.frame), "Full stacked action/control is visible")
        }
        XCTAssertGreaterThanOrEqual(multiplier.frame.minY, label.frame.maxY + 11)
        XCTAssertGreaterThanOrEqual(automatic.frame.minY, multiplier.frame.maxY + 11)
        XCTAssertGreaterThanOrEqual(multiplier.frame.height, 43.5)
        // The unchanged numeric editor has 8pt horizontal padding; AX may
        // expose either that container or its inner field bounds.
        XCTAssertGreaterThanOrEqual(multiplier.frame.minX + 1, label.frame.minX)
        XCTAssertLessThanOrEqual(multiplier.frame.minX - label.frame.minX, 9)
        XCTAssertEqual(automatic.label, "Auto-calculate")
        XCTAssertTrue(app.buttons["flush.auto"].isHittable && app.textFields["flush.multiplier"].isHittable)
        remainingCapture("flush-largest-stacked-actions")
        let cancel = app.navigationBars["Flushing volumes"].buttons["Cancel"]
        XCTAssertTrue(cancel.exists && cancel.isHittable)
        cancel.tap()
        try wait("Cancel closes without changing settings") { !app.buttons["flush.done"].exists }
        _ = revealContainedControl("grouping.summary", in: app, container: sidebar)
        XCTAssertEqual(try presetAndGroupingState(), original,
                       "Read-only matrix navigation and Cancel preserve exact printer/filament presets and grouping")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        try budget()
        #endif
    }

    func testH2CProcessNozzleSelectorStaysVisibleBelowPinnedSpeedTabs() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator settings qualification only")
        #else
        // The normal isolated empty project uses the bundled H2C profile.
        // Loading the cube fixture would replace it with the single-nozzle X1.
        let app = try launch(light: true, emptyProject: true)
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 120))
        XCTAssertTrue(app.setAdvancedSettings(true, timeout: 60))
        let speed = app.buttons["settings.page.process.speed"]
        for _ in 0..<8 where !speed.isHittable { sidebar.swipeUp(velocity: .slow) }
        XCTAssertTrue(speed.isHittable); speed.tap()
        let left = app.buttons["settings.process-extruder.0"]
        let right = app.buttons["settings.process-extruder.1"]
        XCTAssertTrue(left.waitForExistence(timeout: 30))
        XCTAssertTrue(right.waitForExistence(timeout: 30), "The fixture must really expose two nozzle contexts")
        for _ in 0..<3 { sidebar.swipeUp(velocity: .slow) }
        func assertVisibleSelector() {
            let viewport = sidebar.frame.intersection(app.frame)
            XCTAssertTrue(speed.exists && speed.isHittable)
            for option in [left, right] {
                XCTAssertTrue(option.exists && option.isHittable)
                XCTAssertGreaterThanOrEqual(option.frame.height, 44)
                XCTAssertTrue(viewport.contains(option.frame), "Complete nozzle control stays inside the visible sidebar")
                XCTAssertGreaterThanOrEqual(option.frame.minY, speed.frame.maxY - 1,
                                            "Nozzle controls remain below the pinned page tabs")
            }
        }
        assertVisibleSelector()
        let pinnedY = left.frame.minY
        sidebar.swipeUp(velocity: .slow)
        assertVisibleSelector()
        XCTAssertEqual(left.frame.minY, pinnedY, accuracy: 1, "The nozzle selector stays with its pinned Process header")
        right.tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: right)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 10), .completed)
        assertVisibleSelector()
        stop("settings-h2c-pinned-right-nozzle-speed-light", app)
        left.tap()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: left)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 10), .completed)
        assertVisibleSelector()
        stop("settings-h2c-pinned-left-nozzle-speed-light", app)
        #endif
    }

    func testUniformSettingsFieldsQualityAndSpeedNormalLight() throws {
        try inspectUniformSettingsFields(large: false)
    }

    func testUniformSettingsFieldsQualityAndSpeedLargestDark() throws {
        try inspectUniformSettingsFields(large: true)
    }

    private func inspectUniformSettingsFields(large: Bool) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator settings qualification only")
        #else
        let app = try launch(large: large, light: !large)
        if large {
            tap("sidebar.toggle", app)
            XCTAssertTrue(app.navigationBars["Print setup"].waitForExistence(timeout: 10))
        }
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 30))
        let quality = app.buttons["settings.page.process.quality"]
        XCTAssertTrue(app.setAdvancedSettings(true))
        let deadline = ProcessInfo.processInfo.systemUptime + 600
        func viewport() -> CGRect {
            let bounds = sidebar.frame.intersection(app.frame)
            // Large text has no pinned header; it can leave the lazy tree.
            // Do not read its frame even as an unused fallback on that path.
            var top = bounds.minY + 3
            if !large {
                let processNozzle = app.descendants(matching: .any).matching(identifier: "settings.process-extruder").firstMatch
                let motionNozzle = app.descendants(matching: .any).matching(identifier: "settings.motion-extruder").firstMatch
                let headerBottom = quality.exists ? quality.frame.maxY : bounds.minY
                let contextBottom = [processNozzle, motionNozzle].filter(\.exists).map { $0.frame.maxY }.max() ?? headerBottom
                top = max(bounds.minY, headerBottom, contextBottom) + 3
            }
            return CGRect(x: bounds.minX + 1, y: top, width: bounds.width - 2,
                          height: max(0, bounds.maxY - top - 3))
        }
        func reveal(_ elements: [XCUIElement]) throws {
            for _ in 0..<40 {
                XCTAssertLessThan(ProcessInfo.processInfo.systemUptime, deadline)
                let visible = viewport()
                let present = elements.allSatisfy(\.exists)
                let target = present ? elements.reduce(CGRect.null) { $0.union($1.frame) } : CGRect.null
                if present && visible.contains(target) && elements.allSatisfy(\.isHittable) { return }
                let delta = target.isNull ? visible.height : target.midY - visible.midY
                let distance = min(visible.height * 0.6, max(55, abs(delta)))
                let startY = visible.midY + (delta < 0 ? -distance / 2 : distance / 2)
                let endY = startY + (delta < 0 ? distance : -distance)
                sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: (startY - sidebar.frame.minY) / sidebar.frame.height))
                    .press(forDuration: 0.05, thenDragTo: sidebar.coordinate(withNormalizedOffset:
                        CGVector(dx: 0.985, dy: (endY - sidebar.frame.minY) / sidebar.frame.height)),
                           withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            XCTFail("Setting cannot be fully revealed: " + elements.map(\.identifier).joined(separator: ", "))
            throw NSError(domain: "StudioUniformSettings", code: 1)
        }
        func selectPage(_ name: String) {
            let page = app.buttons["settings.page.process." + name]
            for _ in 0..<25 where !page.isHittable { sidebar.swipeDown() }
            XCTAssertTrue(page.isHittable); page.tap()
        }
        var widths: [CGFloat] = []
        var rightEdges: [CGFloat] = []
        var nullableKey: String?
        var floatPercentKey: String?
        for (page, keys) in [("quality", ["layer_height", "seam_position", "seam_slope_gap", "bridge_flow"]),
                             ("speed", ["initial_layer_speed", "small_perimeter_speed", "default_acceleration"])] {
            selectPage(page)
            for base in keys {
                let dropdown = base == "seam_position"
                let field = app.textFields.matching(NSPredicate(format: "identifier == %@ OR identifier BEGINSWITH %@",
                    "settings." + base, "settings." + base + ".")).firstMatch
                let key: String
                if dropdown { key = base }
                else {
                    XCTAssertTrue(field.waitForExistence(timeout: 10))
                    key = String(field.identifier.dropFirst("settings.".count))
                }
                let label = app.buttons["settings.label." + key]
                let box = dropdown ? app.buttons["settings." + key] : app.otherElements["settings.value." + key]
                let plus = app.buttons["settings." + key + ".increase"]
                let minus = app.buttons["settings." + key + ".decrease"]
                try reveal([label, box] + (dropdown ? [] : [field]))
                XCTAssertFalse(app.switches["settings.automatic." + key].exists, "Nullable numbers have no Custom switch")
                widths.append(box.frame.width)
                rightEdges.append(box.frame.maxX - sidebar.frame.minX)
                print("UNIFORM-SETTINGS " + key + " frame=" + String(describing: box.frame) + " label=" + String(describing: label.frame))
                XCTAssertTrue(viewport().contains(box.frame), "Complete painted field remains visible")
                if large {
                    XCTAssertLessThanOrEqual(label.frame.maxY, box.frame.minY + 1, "Large labels stack above their fields")
                } else {
                    XCTAssertLessThanOrEqual(label.frame.maxX + 2, box.frame.minX)
                    XCTAssertGreaterThanOrEqual(label.frame.width, 112, "Compact fields retain a useful label lane")
                    XCTAssertLessThanOrEqual(box.frame.width, 220, "All fields stay compact at ordinary text size")
                    XCTAssertGreaterThanOrEqual(box.frame.midY, label.frame.minY)
                    XCTAssertLessThanOrEqual(box.frame.midY, label.frame.maxY)
                }
                if !dropdown {
                    XCTAssertGreaterThanOrEqual(field.frame.width, 54)
                    XCTAssertGreaterThanOrEqual(field.frame.height, 44)
                    XCTAssertFalse(plus.exists, "Embedded settings use typing at both text sizes")
                    XCTAssertFalse(minus.exists)
                    XCTAssertTrue(box.frame.insetBy(dx: -1, dy: -1).contains(field.frame))
                    let expectsMode = ["seam_slope_gap", "small_perimeter_speed"].contains(base)
                    let mode = app.buttons["settings.mode." + key]
                    XCTAssertEqual(mode.exists, expectsMode, "Only float_or_percent has a mode selector: " + key)
                    if base == "initial_layer_speed" { nullableKey = key }
                    if base == "small_perimeter_speed" { floatPercentKey = key }
                    if expectsMode {
                        XCTAssertGreaterThanOrEqual(mode.frame.width, 44)
                        XCTAssertLessThanOrEqual(field.frame.maxX, mode.frame.minX + 0.5)
                        XCTAssertGreaterThanOrEqual(mode.frame.height, 44)
                        XCTAssertTrue(box.frame.insetBy(dx: -1, dy: -1).contains(mode.frame),
                                      "The two-choice unit menu stays inside the compact box")
                    }
                }
                stop("settings-uniform-" + (large ? "largest-dark-" : "normal-light-") + base, app)
            }
        }
        XCTAssertLessThanOrEqual((widths.max() ?? 0) - (widths.min() ?? 0), 1, "All numeric and dropdown painted widths match")
        XCTAssertLessThanOrEqual((rightEdges.max() ?? 0) - (rightEdges.min() ?? 0), 1, "All fields share the trailing edge")
        let key = try XCTUnwrap(nullableKey, "The real Speed page exposes an ordinary nullable speed")
        let field = app.textFields["settings." + key]
        try reveal([field])
        XCTAssertFalse(app.buttons["settings.mode." + key].exists,
                       "An ordinary nullable speed has no value-mode menu or chevron")
        let original = try XCTUnwrap(field.value as? String)
        // The production native field selects its contents on focus. Use its
        // actual custom keypad, with no menu action or injected model value.
        func typeNumber(_ target: XCUIElement, _ value: String) {
            target.tap()
            for character in value {
                tap(character == "." ? "numeric.key.decimal" : "numeric.key." + String(character), app)
            }
            tap("numeric.done", app)
            XCTAssertEqual(target.value as? String, value)
        }
        field.tap(); tap("numeric.done", app)
        XCTAssertEqual(field.value as? String, original, "Focus/dismiss preserves a number or the N/A sentinel")
        let replacement = original == "125" ? "126" : "125"
        typeNumber(field, replacement)
        let conflict = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Print setup changed while these edits were pending")).firstMatch
        let noFalseConflict = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: conflict)
        noFalseConflict.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [noFalseConflict], timeout: 3), .completed,
                       "Autosave must not replace controls with a self-conflict warning")
        XCTAssertEqual(field.value as? String, replacement)
        if original == "N/A" {
            tap("settings.presetReset." + key, app)
        } else {
            typeNumber(field, original)
        }
        XCTAssertEqual(field.value as? String, original)
        stop("settings-direct-numeric-round-trip-" + (large ? "largest-dark" : "normal-light"), app)

        let percentKey = try XCTUnwrap(floatPercentKey, "The pinned Speed page exposes Small perimeters")
        let percentField = app.textFields["settings." + percentKey]
        let modeID = "settings.mode." + percentKey
        let mode = app.buttons[modeID]
        try reveal([percentField, mode])
        let originalNumber = try XCTUnwrap(percentField.value as? String)
        let originalMode = try XCTUnwrap(mode.value as? String)
        typeNumber(percentField, "25")
        let evidence = PopupEvidence.identifierPrefix(modeID + ".")
        func inspectTwoUnitChoices() throws {
            XCTAssertTrue(app.buttons[modeID + ".percent"].waitForExistence(timeout: 5))
            let popup = try XCTUnwrap(try popupSample(evidence, root: app.snapshot()))
            XCTAssertEqual(popup.rows.map(\.id), [modeID + ".absolute", modeID + ".percent"])
            XCTAssertEqual(popup.rows.map(\.label), ["mm/s", "%"],
                           "The absolute speed choice must keep its dimensional unit")
            XCTAssertEqual(popup.visible.count, 2, "Both choices fit their owned native popup")
            XCTAssertTrue(popup.visible.allSatisfy(\.enabled))
            XCTAssertFalse(popup.rows.contains { ["Enter value", "N/A", "mm"].contains($0.label) })
        }
        mode.tap(); try inspectTwoUnitChoices()
        XCTAssertEqual(percentField.value as? String, "25", "Opening the menu cannot edit the number")
        stop("settings-two-real-speed-units-" + (large ? "largest-dark" : "normal-light"), app)
        tapMenu("mm/s", app, context: evidence)
        XCTAssertEqual(mode.value as? String, "mm/s")
        mode.tap(); try inspectTwoUnitChoices(); tapMenu("%", app, context: evidence)
        XCTAssertEqual(mode.value as? String, "%")
        XCTAssertEqual(percentField.value as? String, "25", "Switching units preserves the numeric portion")
        typeNumber(percentField, "37")
        XCTAssertEqual(mode.value as? String, "%", "Native typing keeps the actual percent mode")
        selectPage("quality"); selectPage("speed")
        try reveal([percentField, mode])
        XCTAssertEqual(percentField.value as? String, "37")
        XCTAssertEqual(mode.value as? String, "%", "Percent mode survives real control replacement and autosave")
        if originalNumber == "N/A" {
            tap("settings.presetReset." + percentKey, app)
        } else {
            typeNumber(percentField, originalNumber)
            if (mode.value as? String) != originalMode {
                mode.tap(); tapMenu(originalMode, app, context: evidence)
            }
        }
        XCTAssertEqual(percentField.value as? String, originalNumber)
        XCTAssertEqual(mode.value as? String, originalMode)
        stop("settings-percent-native-round-trip-" + (large ? "largest-dark" : "normal-light"), app)
        #endif
    }

    func testSettingsScopesAndPages() throws {
        let app = try launch()
        app.openAllSettingsSearch()
        XCTAssertTrue(app.buttons["settings.close"].waitForExistence(timeout: 10))
        for scope in ["printer", "filament", "process"] {
            tap("settings.scope", app); tap("settings.scope." + scope, app)
            let pages = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.page." + scope + "."))
            let ids = pages.allElementsBoundByIndex.map(\.identifier)
            XCTAssertFalse(ids.isEmpty)
            for id in ids {
                let page = app.buttons[id]
                for _ in 0..<5 where !page.isHittable { app.scrollViews["settings.pages"].swipeLeft() }
                XCTAssertTrue(page.isHittable, id); page.tap()
                stop("ux-" + id.replacingOccurrences(of: ".", with: "-"), app)
                let scroll = app.scrollViews["settings.scroll"]
                if scroll.exists { scroll.swipeUp(); stop("ux-" + id.replacingOccurrences(of: ".", with: "-") + "-lower", app) }
            }
        }
        tap("settings.close", app)
    }

    /// One real, scrollable native settings menu. Selection edits only the
    /// sheet draft; Close > Discard proves that nothing reaches the project.
    func testPrepareDropdownFamiliesStayOpenDuringReports() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic simulator reports only.")
        #else
        let app = try launch(device: "dropdown-stream", light: true, dropdownLongStream: true, withCube: true)
        try additionalDropdownStartReports(app)
        let probe = app.staticTexts["device.dropdownFixture.evidence"]
        XCTAssertTrue(probe.waitForExistence(timeout: 10))
        tap("workspace.prepare", app)
        var intervals: [(String, TimeInterval, TimeInterval)] = []
        continueAfterFailure = true
        func hold(_ id: String, evidence: PopupEvidence) throws {
            additionalDropdownTap(id, app)
            let interval = try holdSampledPopup(evidence, id: id, app: app)
            intervals.append((id, interval.start, interval.end))
            stop("dropdown-hold-" + id.replacingOccurrences(of: ".", with: "-"), app)
            try dismissPopup(evidence, app: app)
        }
        let families: [(String, PopupEvidence)] = [
            ("profiles.printer.open", .identifierPrefix("profiles.printer.")),
            ("profiles.plate.open", .identifierPrefix("profiles.plate.choice.")),
            ("profiles.nozzle.1", .identifierPrefix("profiles.nozzle.1.")),
            ("profiles.filament.manage", .identifierPrefix("profiles.filament.")),
            ("profiles.filament.open", .identifierPrefix("profiles.filament.0.")),
            ("profiles.process.open", .identifierPrefix("profiles.process.")),
            ("camera.menu", .labels(["Isometric", "Top", "Front"]))
        ]
        for (id, evidence) in families { try hold(id, evidence: evidence) }

        continueAfterFailure = false
        let filament = element("profiles.filament.open", app)
        let original = filament.value as? String
        filament.tap()
        tapMenu("Generic", app, context: .labels(["Bambu Lab", "Generic"]))
        let evidence = PopupEvidence.identifierPrefix("profiles.filament.0.system.Generic.")
        let interval = try scrollAndHoldPopup(evidence, id: "nested-generic-scroll", app: app)
        intervals.append((interval.id, interval.start, interval.end))
        stop("dropdown-generic-scrolled-during-reports", app)
        try dismissPopup(evidence, app: app, alsoAvoid: [.labels(["Bambu Lab", "Generic"])])
        // A submenu can collapse back to the root; dismiss that semantic root too.
        try dismissPopup(.labels(["Bambu Lab", "Generic"]), app: app)
        XCTAssertEqual(filament.value as? String, original, "Browsing cannot change the project filament")
        tap("workspace.device", app)
        XCTAssertTrue(probe.waitForExistence(timeout: 10))
        let text = try XCTUnwrap(probe.value as? String)
        let report = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let times = (report["report_times"] as? [NSNumber] ?? []).map(\.doubleValue)
        for (id, start, end) in intervals {
            XCTAssertGreaterThanOrEqual(times.filter { $0 >= start && $0 <= end }.count, 3, id + " needs overlapping reports")
        }
        XCTAssertEqual(report["network_client_created"] as? Bool, false)
        XCTAssertEqual(report["rejected_commands"] as? Int, 0)
        #endif
    }

    /// Keep the potentially slow system document menu in its own bounded stream.
    func testDocumentMenuHoldsDuringReportsWithoutInvokingProjectActions() throws {
        let app = try additionalDropdownLaunch(["STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"], ready: "document.actions")
        let originalObject = assertSingleCubeScene(in: app)
        try additionalDropdownStartReports(app)
        additionalDropdownTap("workspace.prepare", app)
        let evidence = PopupEvidence.labels(["New project", "Open project…", "Project history…"])
        additionalDropdownTap("document.actions", app)
        let held = try holdSampledPopup(evidence, id: "document-actions", app: app,
                                       requiredLabels: ["New project", "Open project…"], minimumRows: 2)
        stop("dropdown-hold-document-actions", app)
        try dismissPopup(evidence, app: app)
        _ = assertSingleCubeScene(in: app, expectedObjectID: originalObject)
        additionalDropdownTap("workspace.device", app)
        try additionalDropdownCheckOverlap([held], app: app)
    }

    func testFlatSettingsMenuKeepsScrollPositionDuringReportsAndDiscardsSelection() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator menu and synthetic reports only.")
        #else
        let app = try launch(device: "dropdown-stream", light: true, dropdownLongStream: true)
        let fieldID = "settings.sparse_infill_pattern"
        let choicePrefix = fieldID + ".choice."
        let field = app.scrollViews["settings.scroll"].buttons[fieldID].firstMatch
        func openStrengthSettings() {
            app.openAllSettingsSearch()
            XCTAssertTrue(app.buttons["settings.close"].waitForExistence(timeout: 10))
            let strength = app.buttons["settings.page.process.strength"]
            if !strength.exists {
                tap("settings.scope", app); tap("settings.scope.process", app)
            }
            if !strength.isSelected { tap("settings.page.process.strength", app) }
            let scroll = app.scrollViews["settings.scroll"]
            XCTAssertTrue(scroll.waitForExistence(timeout: 10))
            for _ in 0..<8 {
                if field.exists && field.isHittable && visibleViewport(of: scroll, in: app).contains(field.frame) { break }
                let bounds = visibleViewport(of: scroll, in: app)
                XCTAssertGreaterThan(bounds.height, 120)
                let origin = app.coordinate(withNormalizedOffset: .zero)
                origin.withOffset(CGVector(dx: bounds.minX + 8, dy: bounds.maxY - 40))
                    .press(forDuration: 0.05, thenDragTo: origin.withOffset(
                        CGVector(dx: bounds.minX + 8, dy: bounds.minY + 40)),
                           withVelocity: .slow, thenHoldForDuration: 0.2)
            }
            XCTAssertTrue(field.exists && field.isHittable)
            XCTAssertTrue(visibleViewport(of: scroll, in: app).contains(field.frame))
        }
        // Load the catalogue and page before starting the bounded report stream.
        openStrengthSettings()
        let original = try XCTUnwrap(field.value as? String)
        XCTAssertGreaterThanOrEqual(field.frame.width, 44)
        XCTAssertGreaterThanOrEqual(field.frame.height, 44)
        tap("settings.close", app)
        tap("workspace.device", app)
        let probe = app.staticTexts["device.dropdownFixture.evidence"]
        XCTAssertTrue(probe.waitForExistence(timeout: 10))
        func evidence() -> [String: Any]? {
            guard probe.exists, let text = probe.value as? String, let data = text.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        let reportsStarted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (evidence()?["reports"] as? Int ?? 0) >= 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reportsStarted], timeout: 10), .completed)
        let before = try XCTUnwrap(evidence())
        XCTAssertEqual(before["fixture"] as? String, "dropdown-stream")
        XCTAssertEqual(before["transport"] as? String, "synthetic")
        XCTAssertEqual(before["network_client_created"] as? Bool, false)
        XCTAssertEqual(before["rejected_commands"] as? Int, 0)
        tap("workspace.prepare", app)
        openStrengthSettings()
        XCTAssertEqual(field.value as? String, original)
        field.tap()
        let menu = app.collectionViews.firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        let choices = menu.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", choicePrefix))
        XCTAssertGreaterThan(choices.count, 5, "The actual enum actions must be exposed, not a background list")
        func menuViewport() -> CGRect {
            let bar = menu.otherElements.matching(NSPredicate(format: "label BEGINSWITH 'Vertical scroll bar'")).firstMatch
            XCTAssertTrue(bar.exists, "This regression needs a genuinely overflowing menu")
            let bounds = menu.frame
            let viewport = CGRect(x: bounds.minX, y: bar.frame.minY, width: bounds.width, height: bar.frame.height)
                .intersection(app.frame.insetBy(dx: 4, dy: 28))
            XCTAssertGreaterThan(viewport.width, 80); XCTAssertGreaterThan(viewport.height, 160)
            return viewport
        }
        func visibleChoices() -> [XCUIElement] {
            let viewport = menuViewport().insetBy(dx: -1, dy: 1)
            return choices.allElementsBoundByIndex.filter { $0.exists && $0.isHittable && viewport.contains($0.frame) }
        }
        func dragMenu(up: Bool) {
            let viewport = menuViewport()
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let lower = viewport.maxY - 40, upper = viewport.minY + 40
            origin.withOffset(CGVector(dx: viewport.midX, dy: up ? lower : upper))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: viewport.midX, dy: up ? upper : lower)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        let openedAt = Date().timeIntervalSinceReferenceDate
        let initialIDs = visibleChoices().map(\.identifier)
        XCTAssertFalse(initialIDs.isEmpty)
        dragMenu(up: true)
        let scrolledChoices = visibleChoices()
        XCTAssertFalse(scrolledChoices.isEmpty)
        XCTAssertNotEqual(scrolledChoices.map(\.identifier), initialIDs,
                          "A real menu scroll must change visible options before stability is assessed")
        let anchor = scrolledChoices[scrolledChoices.count / 2]
        let anchorID = anchor.identifier
        let offset = anchor.frame.minY - menuViewport().minY
        let settledAt = Date().timeIntervalSinceReferenceDate
        var disappeared = false
        var moved = false
        let stayed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard menu.exists, anchor.exists, anchor.isHittable else { disappeared = true; return true }
            if abs(anchor.frame.minY - menuViewport().minY - offset) > 2 { moved = true; return true }
            return Date().timeIntervalSinceReferenceDate - settledAt >= 4
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stayed], timeout: 8), .completed)
        XCTAssertFalse(disappeared, "The same opening must remain visible after the gesture")
        XCTAssertFalse(moved, "The same option must retain its settled position inside the menu")
        XCTAssertEqual(anchor.identifier, anchorID)
        XCTAssertEqual(field.value as? String, original, "Scrolling must not select an option")
        stop("flat-enum-menu-scrolled-stable", app)
        let targetValue = original == "Gyroid" ? "grid" : "gyroid"
        let targetLabel = targetValue == "gyroid" ? "Gyroid" : "Grid"
        let target = menu.buttons[choicePrefix + targetValue]
        func revealTarget() {
            func visible() -> Bool {
                target.exists && target.isHittable && menuViewport().insetBy(dx: -1, dy: 0).contains(target.frame)
            }
            // UIKit virtualizes offscreen actions. Absence does not tell us
            // which way to scroll: first rewind, then search from the top.
            for _ in 0..<6 {
                if visible() { return }
                dragMenu(up: false)
            }
            for _ in 0..<8 {
                if visible() { return }
                dragMenu(up: true)
            }
            XCTAssertTrue(visible(), "The chosen action must be completely visible before tapping")
        }
        revealTarget()
        let closedAt = Date().timeIntervalSinceReferenceDate
        target.tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", targetLabel), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
        field.tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        revealTarget()
        let selected = (target.value as? String)?.lowercased()
        XCTAssertTrue(target.isSelected || selected == "1" || selected == "true", "The selected choice must reopen with its native checkmark")
        stop("flat-enum-menu-reopened-selection", app)
        // The first tap may dismiss only the UIKit popup; either result must
        // reach the same existing discard confirmation without using Apply.
        app.buttons["settings.close"].tap()
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5))
        if !app.alerts.firstMatch.exists { tap("settings.close", app) }
        let discard = app.alerts.buttons["Discard changes"]
        XCTAssertTrue(discard.waitForExistence(timeout: 5)); discard.tap()
        XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 5))
        openStrengthSettings()
        XCTAssertEqual(field.value as? String, original, "Discard must leave the project setting unchanged")
        stop("flat-enum-menu-discarded", app)
        tap("settings.close", app)
        tap("workspace.device", app)
        XCTAssertTrue(probe.waitForExistence(timeout: 5))
        let after = try XCTUnwrap(evidence())
        let times = (after["report_times"] as? [NSNumber] ?? []).map(\.doubleValue)
        XCTAssertGreaterThanOrEqual(times.filter { $0 >= openedAt && $0 <= closedAt }.count, 4,
                                   "Several real synthetic reports must overlap the actual open menu; an exhausted stream is not a pass")
        XCTAssertEqual(after["network_client_created"] as? Bool, false)
        XCTAssertEqual(after["rejected_commands"] as? Int, 0)
        #endif
    }

    func testPlateTransformAndCalibrationGenerator() throws {
        let app = try launch()
        tap("plate.edge.settings", app)
        XCTAssertTrue(app.buttons["plate.settings.ok"].waitForExistence(timeout: 10))
        stop("ux-plate-settings", app)
        app.buttons["Cancel"].firstMatch.tap()
        tap("selection.more", app)
        tapMenu("Exact position & size…", app)
        XCTAssertTrue(app.buttons["transform.apply"].waitForExistence(timeout: 10))
        stop("ux-exact-transform", app)
        tap("transform.tool.rotate", app); stop("ux-exact-rotate", app)
        tap("transform.tool.scale", app); stop("ux-exact-scale", app)
        app.buttons["Cancel"].firstMatch.tap()
        tap("document.actions", app)
        tap("Calibration…", app)
        XCTAssertTrue(app.buttons["calibration.create"].waitForExistence(timeout: 10))
        stop("ux-calibration-generator", app)
        app.buttons["Cancel"].firstMatch.tap()
    }

    /// Form geometry and draft recovery, using the local cube/SVG fixtures only.
    func testBoundedTextAndSVGFormsInLightAndDark() throws {
        for light in [true, false] {
            let appearance = light ? "light" : "dark"
            let svg = try launch(surface: "svg", light: light)
            XCTAssertTrue(svg.textFields["svg.width"].waitForExistence(timeout: 120))
            for id in ["svg.width", "svg.depth", "svg.rotation"] { assertCompactNumber(id, in: svg) }
            XCTAssertTrue(svg.buttons["svg.place.surface"].isHittable, "Placement is visible when Add SVG opens")
            XCTAssertLessThanOrEqual(svg.navigationBars.firstMatch.frame.width, 640)
            stop("forms-svg-" + appearance, svg)
            replaceFormValue("svg.width", with: "0", in: svg)
            stop("forms-svg-invalid-draft-" + appearance, svg)
            tap("svg.add", svg)
            stop("forms-svg-invalid-submitted-" + appearance, svg)
            XCTAssertTrue(svg.buttons["svg.add"].exists, "Validation keeps the SVG editor open")
            _ = revealFormControl("svg.problem", in: svg)
            XCTAssertEqual(svg.textFields["svg.width"].value as? String, "0", "Invalid input stays available to correct")
            svg.buttons["Cancel"].firstMatch.tap()
            XCTAssertTrue(svg.buttons["selection.more"].waitForExistence(timeout: 10))
            _ = assertSingleCubeScene(in: svg)
            svg.terminate()

            let app = try launch(light: light)
            let originalObjectID = assertSingleCubeScene(in: app)
            tap("selection.more", app); tapMenu("Add to object", app, context: .labels(["Copy", "Auto orient", "Lay on largest face", "Mirror", "Place on plate", "Tools", "Exact position & size…"])); tapMenu("Text…", app, context: .labels(["Add part", "Add negative part", "Add modifier", "Add support blocker", "Add support enforcer", "SVG…", "Text…", "Height range modifier"]))
            XCTAssertTrue(app.textFields["text.value"].waitForExistence(timeout: 10))
            for id in ["text.size", "text.depth", "text.spacing", "text.rotation"] { assertCompactNumber(id, in: app) }
            XCTAssertTrue(app.buttons["text.place.surface"].isHittable, "Placement fits with all four size fields")
            XCTAssertLessThanOrEqual(app.navigationBars.firstMatch.frame.width, 640)
            stop("forms-text-" + appearance, app)
            tap("text.value", app); app.textFields["text.value"].typeText("Unsaved letters")
            stop("forms-text-keyboard-" + appearance, app)
            XCTAssertTrue(app.buttons["text.add"].isHittable)
            app.buttons["Cancel"].firstMatch.tap()
            XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 10))
            _ = assertSingleCubeScene(in: app, expectedObjectID: originalObjectID)
            tap("selection.more", app); tapMenu("Add to object", app, context: .labels(["Copy", "Auto orient", "Lay on largest face", "Mirror", "Place on plate", "Tools", "Exact position & size…"])); tapMenu("Text…", app, context: .labels(["Add part", "Add negative part", "Add modifier", "Add support blocker", "Add support enforcer", "SVG…", "Text…", "Height range modifier"]))
            XCTAssertTrue(app.textFields["text.value"].waitForExistence(timeout: 10))
            XCTAssertNotEqual(app.textFields["text.value"].value as? String, "Unsaved letters")
            app.buttons["Cancel"].firstMatch.tap()
            app.terminate()
        }
    }

    func testPartAxesAndHeightRangeKeepCompactDrafts() throws {
        let app = try launch(light: true)
        tap("selection.more", app); tapMenu("Add to object", app, context: .labels(["Copy", "Auto orient", "Lay on largest face", "Mirror", "Place on plate", "Tools", "Exact position & size…"])); tapMenu("Add modifier", app, context: .labels(["Add part", "Add negative part", "Add modifier", "Add support blocker", "Add support enforcer", "SVG…", "Text…", "Height range modifier"])); tapMenu("Cube", app)
        let menus = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'volume.menu.'"))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in menus.count == 2 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        menus.element(boundBy: 1).tap(); tapMenu("Move, rotate, scale…", app)
        XCTAssertTrue(app.buttons["volume.transform.apply"].waitForExistence(timeout: 10))
        for kind in ["position", "rotation", "scale"] {
            let fields = ["x", "y", "z"].map { app.textFields["volume.transform.\(kind).\($0)"] }
            for field in fields {
                XCTAssertTrue(field.isHittable, "All axes are visible together: " + field.identifier)
                // UIKit reports the native text line separately from the
                // full focus tile. Check the actual target and exercise its
                // padding below, rather than treating a glyph frame as a hit area.
                let target = element(field.identifier + ".target", app)
                XCTAssertTrue(target.exists && target.isHittable)
                XCTAssertGreaterThanOrEqual(target.frame.height, 43.5)
                XCTAssertGreaterThanOrEqual(target.frame.width, 43.5)
                XCTAssertTrue(target.frame.contains(field.frame))
            }
            XCTAssertEqual(fields[0].frame.midY, fields[1].frame.midY, accuracy: 2)
            XCTAssertEqual(fields[1].frame.midY, fields[2].frame.midY, accuracy: 2)
            XCTAssertLessThan(fields[0].frame.maxX, fields[1].frame.minX)
            XCTAssertLessThan(fields[1].frame.maxX, fields[2].frame.minX)
        }
        let initialFields = ["position", "rotation", "scale"].flatMap { kind in
            ["x", "y", "z"].map { app.textFields["volume.transform.\(kind).\($0)"] }
        }
        let initialized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            initialFields.allSatisfy { Double($0.value as? String ?? "") != nil }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [initialized], timeout: 5), .completed,
                       "All transform drafts are populated before editing")
        let original = app.textFields["volume.transform.position.x"].value as? String
        stop("forms-part-axes", app)
        assertAxisPaddingFocus("volume.transform.position.x", edge: 0.05, in: app)
        assertAxisPaddingFocus("volume.transform.rotation.y", edge: 0.95, in: app)
        assertAxisPaddingFocus("volume.transform.scale.z", edge: 0.05, in: app)
        replaceFormValue("volume.transform.position.x", with: "7.5", in: app)
        app.buttons["Cancel"].firstMatch.tap()
        menus.element(boundBy: 1).tap(); tapMenu("Move, rotate, scale…", app)
        XCTAssertTrue(app.textFields["volume.transform.position.x"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.textFields["volume.transform.position.x"].value as? String, original,
                       "Cancel does not move the modifier")
        app.buttons["Cancel"].firstMatch.tap()
        tap("selection.more", app); tapMenu("Add to object", app, context: .labels(["Copy", "Auto orient", "Lay on largest face", "Mirror", "Place on plate", "Tools", "Exact position & size…"])); tapMenu("Height range modifier", app, context: .labels(["Add part", "Add negative part", "Add modifier", "Add support blocker", "Add support enforcer", "SVG…", "Text…", "Height range modifier"]))
        let ranges = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'range.menu.'"))
        XCTAssertTrue(ranges.firstMatch.waitForExistence(timeout: 20)); ranges.firstMatch.tap()
        tapMenu("Change heights…", app)
        XCTAssertTrue(app.buttons["range.apply"].waitForExistence(timeout: 10))
        assertCompactNumber("range.from", in: app); assertCompactNumber("range.to", in: app)
        stop("forms-height-range", app)
        replaceFormValue("range.from", with: "3", in: app)
        stop("forms-height-range-invalid-draft", app)
        tap("range.apply", app)
        stop("forms-height-range-invalid-submitted", app)
        _ = revealFormControl("range.problem", in: app)
        XCTAssertEqual(app.textFields["range.from"].value as? String, "3")
        app.buttons["Cancel"].firstMatch.tap()
        ranges.firstMatch.tap(); tapMenu("Change heights…", app)
        XCTAssertTrue(app.textFields["range.from"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.textFields["range.from"].value as? String, "0")
        app.buttons["Cancel"].firstMatch.tap()
    }

    func testBoundedFormsRemainReachableAtLargestText() throws {
        let svg = try launch(large: true, surface: "svg", light: true)
        XCTAssertTrue(svg.textFields["svg.width"].waitForExistence(timeout: 120))
        for id in ["svg.width", "svg.depth", "svg.rotation", "svg.place.surface"] {
            let control = revealFormControl(id, in: svg)
            XCTAssertGreaterThanOrEqual(control.frame.height, 43.5)
            XCTAssertTrue(svg.frame.contains(control.frame), "Larger text stays within the window: " + id)
        }
        assertLargeStyleNames("svg.style", in: svg)
        stop("forms-svg-largest-text-lower", svg)
        XCTAssertTrue(svg.buttons["svg.add"].isHittable)
        svg.buttons["Cancel"].firstMatch.tap(); svg.terminate()

        let app = try launch(large: true)
        tap("selection.more", app); tapMenu("Add to object", app, context: .labels(["Copy", "Auto orient", "Lay on largest face", "Mirror", "Place on plate", "Tools", "Exact position & size…"])); tapMenu("Text…", app, context: .labels(["Add part", "Add negative part", "Add modifier", "Add support blocker", "Add support enforcer", "SVG…", "Text…", "Height range modifier"]))
        XCTAssertTrue(app.textFields["text.value"].waitForExistence(timeout: 10))
        assertLargeStyleNames("text.style", in: app)
        stop("forms-text-largest-text-top", app)
        for id in ["text.size", "text.depth", "text.spacing", "text.rotation", "text.place.surface"] {
            let control = revealFormControl(id, in: app)
            XCTAssertGreaterThanOrEqual(control.frame.height, 43.5)
            XCTAssertTrue(app.frame.contains(control.frame), "Larger text stays within the window: " + id)
        }
        stop("forms-text-largest-text-lower", app)
        app.buttons["Cancel"].firstMatch.tap()
        tap("selection.more", app); tapMenu("Add to object", app, context: .labels(["Copy", "Auto orient", "Lay on largest face", "Mirror", "Place on plate", "Tools", "Exact position & size…"])); tapMenu("Add modifier", app, context: .labels(["Add part", "Add negative part", "Add modifier", "Add support blocker", "Add support enforcer", "SVG…", "Text…", "Height range modifier"])); tapMenu("Cube", app)
        // Accessibility text uses the compact shell. The object rows are
        // inside Print setup, not the canvas that remains after adding a part.
        tap("sidebar.toggle", app)
        XCTAssertTrue(app.navigationBars["Print setup"].waitForExistence(timeout: 10))
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        let objects = app.buttons["inspector.tab.objects"]
        for _ in 0..<8 where !objects.isHittable { sidebar.swipeUp() }
        XCTAssertTrue(objects.isHittable, "Choose Objects before looking for part controls")
        objects.tap()
        let menus = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'volume.menu.'"))
        for _ in 0..<8 where menus.count < 2 || !menus.element(boundBy: 1).isHittable { sidebar.swipeUp() }
        stop("forms-part-largest-text-sidebar", app)
        XCTAssertEqual(menus.count, 2, "The cube and modifier have distinct part menus")
        XCTAssertTrue(menus.element(boundBy: 1).isHittable)
        menus.element(boundBy: 1).tap(); tapMenu("Move, rotate, scale…", app)
        XCTAssertTrue(app.buttons["volume.transform.apply"].waitForExistence(timeout: 10))
        stop("forms-part-largest-text-top", app)
        for kind in ["position", "rotation", "scale"] {
            for axis in ["x", "y", "z"] {
                let id = "volume.transform.\(kind).\(axis)"
                let field = revealFormControl(id, in: app)
                XCTAssertGreaterThanOrEqual(field.frame.height, 43.5)
                XCTAssertTrue(app.frame.contains(field.frame), "Larger text field fits: " + id)
                XCTAssertEqual(field.label, "\(kind) \(axis.uppercased())", "Axis keeps its group context")
                let label = app.staticTexts[id + ".label"]
                XCTAssertTrue(label.exists)
                XCTAssertGreaterThanOrEqual(field.frame.minY, label.frame.maxY - 1, "Axis label stacks above its value")
            }
        }
        stop("forms-part-largest-text-lower", app)
        XCTAssertTrue(app.buttons["volume.transform.apply"].isHittable)
        app.buttons["Cancel"].firstMatch.tap()
    }

    private func assertLargeStyleNames(_ id: String, in app: XCUIApplication) {
        _ = revealFormControl(id, in: app)
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13, weight: .semibold),
                                                                    compatibleWith: traits)
        var lastBottom: CGFloat?
        for (value, title) in [("raised", "Raised"), ("engraved", "Engraved"), ("modifier", "Modifier")] {
            let option = app.buttons[id + "." + value]
            XCTAssertTrue(option.exists && option.isHittable)
            XCTAssertGreaterThanOrEqual(option.frame.width, ceil((title as NSString).size(withAttributes: [.font: font]).width) + 32,
                                       "The complete style word has room without splitting")
            if let lastBottom { XCTAssertGreaterThanOrEqual(option.frame.minY, lastBottom) }
            lastBottom = option.frame.maxY
        }
        stop(id.replacingOccurrences(of: ".", with: "-") + "-largest-complete-words", app)
    }

    /// Inspect the mounted Objects scope, not the absence of rows in Global.
    @discardableResult private func assertSingleCubeScene(in app: XCUIApplication, expectedObjectID: String? = nil) -> String {
        let sidebar = app.scrollViews["sidebar"]
        let openedSetup = !sidebar.exists
        if openedSetup {
            tap("sidebar.toggle", app)
            XCTAssertTrue(app.navigationBars["Print setup"].waitForExistence(timeout: 10))
        }
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        let objects = revealContainedControl("inspector.tab.objects", in: app, container: sidebar)
        objects.tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: objects)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
        let section = element("objects.section", app)
        XCTAssertTrue(section.waitForExistence(timeout: 10), "The actual Objects contents must be mounted")
        let rows = section.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.object.'"))
        let rendered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in rows.count > 0 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rendered], timeout: 10), .completed)
        XCTAssertEqual(rows.count, 1, "Cancellation preserves the original one-object fixture")
        let original = rows.firstMatch
        XCTAssertTrue(original.label.contains("UI test cube"), "The remaining object is the original cube fixture")
        let id = original.identifier
        _ = revealContainedControl(id, in: app, container: sidebar)
        if let expectedObjectID { XCTAssertEqual(id, expectedObjectID, "Cancellation preserves the original object identity") }
        // StudioSidebar mounts every part row when an object has >1 volume.
        // With Objects selected and its one object mounted, zero rows now
        // proves the original single-volume object did not gain a hidden part.
        XCTAssertEqual(section.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'project.volume.'")).count, 0,
                       "Cancellation leaves no extra part, modifier or negative volume")
        if openedSetup { app.navigationBars["Print setup"].buttons["Done"].tap() }
        return id
    }

    private func revealFormControl(_ id: String, in app: XCUIApplication) -> XCUIElement {
        if id.hasPrefix("drying.") {
            // Native inputs are exposed through UIKit's hosting subtree, which
            // can also appear under the background sidebar in XCTest's tree.
            // Scroll the known presented panel, never the view behind its sheet.
            let content = app.scrollViews["drying.content"]
            XCTAssertTrue(content.waitForExistence(timeout: 5))
            return revealContainedControl(id, in: app, container: content)
        }
        if id.hasSuffix(".problem") {
            // Validation is pinned below the toolbar, outside scrolling Form
            // content. It must already be visible, including with the keyboard.
            let notice = element(id, app)
            XCTAssertTrue(notice.waitForExistence(timeout: 10) && notice.isHittable)
            let navigation = app.navigationBars.firstMatch
            XCTAssertTrue(navigation.exists)
            // The bar's accessibility frame may include the safe-area inset
            // containing this notice. Use the visible toolbar controls as the
            // lower edge, rather than counting the notice as its own occluder.
            let toolbarButtons = navigation.buttons.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
            XCTAssertFalse(toolbarButtons.isEmpty)
            let toolbarBottom = toolbarButtons.map { $0.frame.maxY }.max() ?? navigation.frame.maxY
            let bottom = app.keyboards.firstMatch.exists ? app.keyboards.firstMatch.frame.minY : app.frame.maxY
            let viewport = CGRect(x: navigation.frame.minX, y: toolbarBottom,
                width: navigation.frame.width, height: max(0, bottom - toolbarBottom))
            XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(notice.frame),
                          "The complete validation notice is immediately visible below the toolbar: " + id
                          + " notice=" + String(describing: notice.frame) + " viewport=" + String(describing: viewport))
            return notice
        }
        let containers = app.collectionViews.allElementsBoundByIndex + app.tables.allElementsBoundByIndex
            + app.scrollViews.allElementsBoundByIndex
        let containing = containers.filter { $0.descendants(matching: .any).matching(identifier: id).firstMatch.exists }
        let navigation = app.navigationBars.firstMatch
        // A virtualized row may not exist yet. In that case identify the
        // presented Form by the current navigation bar's horizontal bounds.
        let candidates = containing.isEmpty ? containers.filter { candidate in
            guard candidate.frame.height > 80 else { return false }
            guard navigation.exists else { return candidate.isHittable }
            return abs(candidate.frame.minX - navigation.frame.minX) < 32
                && abs(candidate.frame.width - navigation.frame.width) < 64
        } : containing
        guard let form = candidates.min(by: {
            visibleViewport(of: $0, in: app).height < visibleViewport(of: $1, in: app).height
        }) else {
            XCTFail("Find the containing visible Form before scrolling to " + id)
            return element(id, app)
        }
        return revealContainedControl(id, in: app, container: form)
    }

    private func visibleViewport(of container: XCUIElement, in app: XCUIApplication) -> CGRect {
        var visible = container.frame.intersection(app.frame).insetBy(dx: 2, dy: 2)
        for navigation in app.navigationBars.allElementsBoundByIndex where navigation.exists {
            let frame = navigation.frame
            if frame.minX <= visible.midX && frame.maxX >= visible.midX && frame.maxY > visible.minY && frame.minY < visible.maxY {
                let bottom = visible.maxY
                visible.origin.y = frame.maxY + 2
                visible.size.height = max(0, bottom - visible.minY)
            }
        }
        for keyboard in app.keyboards.allElementsBoundByIndex where keyboard.exists && keyboard.frame.intersects(visible) {
            let frame = keyboard.frame
            let above = CGRect(x: visible.minX, y: visible.minY, width: visible.width,
                               height: max(0, frame.minY - 2 - visible.minY))
            let below = CGRect(x: visible.minX, y: max(visible.minY, frame.maxY + 2), width: visible.width,
                               height: max(0, visible.maxY - frame.maxY - 2))
            visible = above.height >= below.height ? above : below
        }
        return visible
    }

    private func revealContainedControl(_ id: String, in app: XCUIApplication, container: XCUIElement) -> XCUIElement {
        let control = element(id, app)
        let label = app.staticTexts[id + ".label"]
        for _ in 0..<18 {
            let visible = visibleViewport(of: container, in: app)
            guard visible.width > 40 && visible.height > 60 else {
                stop("form-viewport-too-small-" + id.replacingOccurrences(of: ".", with: "-"), app)
                XCTFail("The visible scroll viewport is too small for " + id + ": " + String(describing: visible))
                return control
            }
            let target = control.exists ? (label.exists ? control.frame.union(label.frame) : control.frame) : CGRect.null
            if control.exists && control.isHittable && (!label.exists || label.isHittable) && visible.contains(target) {
                XCTAssertTrue(visible.contains(control.frame), "The complete control is inside its visible scroll viewport: " + id)
                if label.exists { XCTAssertTrue(visible.contains(label.frame), "The complete label is inside the same viewport: " + id) }
                return control
            }
            if !target.isNull && target.height > visible.height {
                XCTFail("The complete label/control cannot fit its visible viewport: " + id
                        + " target=" + String(describing: target) + " viewport=" + String(describing: visible))
                return control
            }
            let delta = target.isNull ? visible.height : target.midY - visible.midY
            let distance = min(visible.height * 0.6, max(44, abs(delta)))
            let startY = visible.midY + (delta < 0 ? -distance / 2 : distance / 2)
            let endY = startY + (delta < 0 ? distance : -distance)
            let origin = app.coordinate(withNormalizedOffset: .zero)
            // Use the Form/sidebar's empty leading inset, not a live field.
            origin.withOffset(CGVector(dx: visible.minX + 8, dy: startY))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: visible.minX + 8, dy: endY)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        stop("form-control-unreachable-" + id, app)
        XCTFail("The complete label/control remained outside its visible viewport after bounded scrolling: " + id)
        return control
    }

    private func assertCompactNumber(_ id: String, in app: XCUIApplication) {
        let field = app.textFields[id]
        let label = app.staticTexts[id + ".label"]
        XCTAssertTrue(field.waitForExistence(timeout: 10) && label.exists)
        XCTAssertTrue(field.isHittable, id + " is visible without scrolling")
        XCTAssertGreaterThanOrEqual(field.frame.height, 43.5)
        XCTAssertGreaterThanOrEqual(field.frame.width, 43.5)
        XCTAssertLessThanOrEqual(field.frame.width, 180, "Numeric input stays bounded")
        XCTAssertGreaterThanOrEqual(field.frame.minX, label.frame.maxX)
        XCTAssertLessThanOrEqual(field.frame.minX - label.frame.maxX, 180, "Label stays near its input")
        XCTAssertEqual(field.frame.midY, label.frame.midY, accuracy: 2)
    }

    private func replaceFormValue(_ id: String, with value: String, in app: XCUIApplication) {
        let field = app.textFields[id]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        // A previous edit can leave a different row above the keyboard.
        // Scroll this whole field into its visible Form before tapping it.
        _ = revealFormControl(id, in: app)
        field.tap()
        let keyboardOpened = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        if !keyboardOpened { stop("form-keyboard-not-open-" + id.replacingOccurrences(of: ".", with: "-"), app) }
        XCTAssertTrue(keyboardOpened)
        // Resolve the field again after the keyboard moves the fitted sheet.
        // A fresh coordinate avoids XCTest's failing cell auto-scroll while
        // still exercising the actual native long-press selection menu.
        _ = revealFormControl(id, in: app)
        let point = field.frame
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.midX, dy: point.midY)).press(forDuration: 1.2)
        let selectAll = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Select All")).firstMatch
        if selectAll.waitForExistence(timeout: 4) {
            selectAll.tap()
        } else {
            // A one-character value may already be selected by long-press.
            let cut = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Cut")).firstMatch
            guard cut.exists && cut.isHittable else {
                stop("form-selection-unavailable", app)
                XCTFail("Native text selection must be available before replacing " + id)
                return
            }
        }
        field.typeText(value)
        let replaced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [replaced], timeout: 3), .completed,
                       "The intended replacement must be in the field before submission")
        XCTAssertEqual(field.value as? String, value)
    }

    private func assertAxisPaddingFocus(_ id: String, edge: CGFloat, in app: XCUIApplication) {
        let field = app.textFields[id]
        let target = element(id + ".target", app)
        let original = field.value as? String ?? ""
        let before = ["position", "rotation", "scale"].flatMap { kind in
            ["x", "y", "z"].map { axis in "volume.transform.\(kind).\(axis)" }
        }.filter { $0 != id }.map { ($0, app.textFields[$0].value as? String) }
        let point = CGPoint(x: target.frame.midX, y: target.frame.minY + target.frame.height * edge)
        if field.frame.height < target.frame.height - 2 {
            XCTAssertFalse(field.frame.contains(point), "The probe must hit padding outside the native text line")
        }
        target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: edge)).tap()
        app.typeText("7")
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", original), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 3), .completed,
                       "Tapping tile padding must focus the intended axis")
        for (other, value) in before {
            XCTAssertEqual(app.textFields[other].value as? String, value, "Padding tap must not edit another axis")
        }
        replaceFormValue(id, with: original, in: app)
    }

    func testPartRangeTextAndPresetSheets() throws {
        let app = try launch()
        tap("selection.more", app); tap("Add to object", app); tap("Text…", app)
        XCTAssertTrue(app.textFields["text.value"].waitForExistence(timeout: 10))
        stop("ux-text-normal", app)
        app.buttons["Cancel"].firstMatch.tap()
        tap("selection.more", app); tap("Add to object", app); tap("Add modifier", app); tap("Cube", app)
        let menus = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'volume.menu.'"))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in menus.count == 2 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        menus.element(boundBy: 1).tap(); tap("Move, rotate, scale…", app)
        XCTAssertTrue(app.buttons["volume.transform.apply"].waitForExistence(timeout: 10))
        stop("ux-part-transform", app)
        app.swipeUp(); stop("ux-part-transform-lower", app)
        app.buttons["Cancel"].firstMatch.tap()
        tap("selection.more", app); tap("Add to object", app); tap("Height range modifier", app)
        let ranges = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'range.menu.'"))
        XCTAssertTrue(ranges.firstMatch.waitForExistence(timeout: 20)); ranges.firstMatch.tap()
        tap("Change heights…", app)
        XCTAssertTrue(app.buttons["range.apply"].waitForExistence(timeout: 10))
        stop("ux-height-range-editor", app)
        app.buttons["Cancel"].firstMatch.tap()
        tap("inspector.tab.process", app, scroll: true)
        tap("profiles.process.open", app, scroll: true)
        tapMenu("Save preset as…", app)
        XCTAssertTrue(app.textFields["preset.save.name"].waitForExistence(timeout: 10))
        stop("ux-save-process-preset", app)
        app.buttons["Cancel"].firstMatch.tap()
    }

    func testComplexSettingsEditorAndUnpairedSync() throws {
        let app = try launch(grouping: true)
        app.openAllSettingsSearch()
        tap("settings.scope", app); tap("settings.scope.printer", app)
        tap("settings.page.printer.machine-gcode", app)
        tap("settings.complex.machine_start_gcode", app, scroll: true)
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 10))
        stop("ux-machine-gcode-editor", app)
        app.buttons["Cancel"].firstMatch.tap()
        tap("settings.close", app)
        tap("profiles.printer.sync", app)
        stop("ux-sync-unpaired", app)
    }

    func testDevicePreferencesAndInlineControls() throws {
        let app = try launch(device: "filament")
        tap("workspace.device", app)
        tap("controls.temp.bed", app, scroll: true)
        let bedField = app.textFields["controls.temp.field"]
        XCTAssertTrue(bedField.waitForExistence(timeout: 10))
        XCTAssertEqual(bedField.label, "Bed target")
        XCTAssertEqual(bedField.value as? String, "60")
        stop("ux-temperature-editor", app)
        if element("controls.temp.editor", app).exists { tap("controls.temp.close", app) }
        // Stage edits directly in the tile. Leaving the temperature tab
        // dismisses the field without Return or a heater command.
        tap("controls.tab.fans", app, scroll: true)
        let editorGone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: bedField)
        XCTAssertEqual(XCTWaiter.wait(for: [editorGone], timeout: 10), .completed)
        // The synthetic fixture has no air duct: Parts fan is an inline
        // slider, not the former fan tile and air popover. Observe it without
        // tapping, dragging, or accessibility-adjusting the slider.
        let workspace = app.scrollViews["device.workspace"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 10))
        let slider = app.sliders["controls.fan.1.slider"]
        let speed = app.staticTexts["controls.fan.1.speed"]
        let evidence = element("controls.fixture.evidence", app)
        XCTAssertTrue(evidence.waitForExistence(timeout: 10))
        func fixtureEvidence() throws -> [String: Any] {
            let value = try XCTUnwrap(evidence.value as? String)
            let data = try XCTUnwrap(value.data(using: .utf8))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        func finite(_ frame: CGRect) -> Bool {
            !frame.isNull && !frame.isEmpty && frame.minX.isFinite && frame.minY.isFinite &&
                frame.width.isFinite && frame.height.isFinite
        }
        let before = try fixtureEvidence()
        XCTAssertEqual(before["transport"] as? String, "synthetic")
        XCTAssertEqual(before["fan_command_count"] as? Int, 0)
        for _ in 0..<8 {
            let viewport = workspace.frame.intersection(app.frame).insetBy(dx: 2, dy: 8)
            XCTAssertTrue(finite(viewport) && viewport.width > 40 && viewport.height > 60)
            if slider.exists && speed.exists && viewport.contains(slider.frame.union(speed.frame)) { break }
            let target = slider.exists ? slider.frame : CGRect.null
            let down = target.isNull || target.midY >= viewport.midY
            let sliders = app.sliders.allElementsBoundByIndex.filter { $0.exists && !$0.frame.isEmpty }
            let gutter = try XCTUnwrap([viewport.maxX - 4, viewport.minX + 4].first { x in
                sliders.allSatisfy { x < $0.frame.minX || x > $0.frame.maxX }
            }, "A measured scroll gutter outside every slider is required")
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: gutter, dy: viewport.minY + viewport.height * (down ? 0.75 : 0.25)))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(
                    dx: gutter, dy: viewport.minY + viewport.height * (down ? 0.45 : 0.55))),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        let viewport = workspace.frame.intersection(app.frame).insetBy(dx: 2, dy: 8)
        XCTAssertTrue(slider.exists && slider.isEnabled && slider.isHittable)
        XCTAssertTrue(speed.exists)
        XCTAssertTrue(finite(viewport) && finite(slider.frame) && finite(speed.frame))
        XCTAssertGreaterThanOrEqual(slider.frame.width, 44)
        XCTAssertGreaterThanOrEqual(slider.frame.height, 44)
        XCTAssertTrue(viewport.contains(slider.frame.union(speed.frame)), "Complete fan slider and value remain visible")
        XCTAssertEqual(slider.value as? String, "0 percent")
        XCTAssertEqual(speed.label, "0%")
        let after = try fixtureEvidence()
        XCTAssertEqual(after["fan_command_count"] as? Int, 0, "Inspection sends no fan command")
        XCTAssertEqual(after["reported_parts_fan_step"] as? Int, 0)
        stop("ux-inline-fan-controls", app)
        // Relaunch as before without changing any fan or air setting.
        app.terminate(); app.launch(); tap("workspace.device", app)
        tap("device.details.open", app)
        stop("ux-printer-details", app)
        tap("device.details.close", app)
        tap("device.tab.update", app)
        XCTAssertTrue(element("firmware.page", app).waitForExistence(timeout: 10))
        stop("ux-firmware-bounded", app)
        tap("device.tab.status", app)
        tap("device.more", app)
        stop("ux-device-preferences-menu", app)
    }

    func testMacOnlyDisconnectStopsTheUnifiedConnection() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Use the isolated visual capture runner")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "motion-controls-offline"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch(); addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        tap("workspace.device", app)
        tap("device.connection.open", app) // Fake API health/status only.
        tap("controls.tab.motion", app, scroll: true)
        XCTAssertTrue(app.buttons["device.motion.home"].waitForExistence(timeout: 20))
        stop("ux-mac-only-connected", app)
        tap("controls.details.done", app)
        XCTAssertTrue(app.buttons["controls.details.done"].waitForNonExistence(timeout: 5))
        tap("device.more", app)
        tap("device.more.disconnect", app)
        let status = app.staticTexts["device.connection.status"]
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == 'Not connected'"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 10), .completed)
        XCTAssertEqual(app.buttons["device.connection.open"].label, "Connect printer")
        stop("ux-mac-only-disconnected", app)
        tap("device.more", app)
        XCTAssertTrue(app.buttons["device.more.connect"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["device.more.disconnect"].exists)
    }

    func testNativeFilesExportPickerAndCancelPreservesProject() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator visual review only.")
        #else
        let app = try launch()
        tap("document.actions", app)
        tap("Export", app)
        let export = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
            "document.export-stl", "Export all objects as one STL…")).firstMatch
        XCTAssertTrue(export.waitForExistence(timeout: 10)); XCTAssertTrue(export.isEnabled)
        export.tap()
        // The temporary preparing-copy view also has Cancel. Require the
        // native picker's navigation-bar button before accepting its pixels.
        let cancel = app.navigationBars.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 60), "Native Files export picker opened")
        XCTAssertTrue(cancel.isHittable)
        XCTAssertFalse(app.staticTexts["Preparing copy…"].exists)
        stop("ux-files-export-picker", app)
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 15))
        XCTAssertFalse(app.alerts.firstMatch.exists, "Cancelling export leaves no error")
        XCTAssertTrue(app.buttons["selection.more"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["tool.paint"].exists, "The original cube project remains open")
        stop("ux-files-export-cancelled", app)
        // No Files destination or Save/Move action is selected.
        #endif
    }

    func testFilamentDestinationPickerWithoutSelectingNozzle() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic simulator printer only.")
        #else
        let app = try launch(device: "filament-track-switch")
        tap("workspace.device", app)
        tap("device.filaments.slot.A2", app, scroll: true)
        tap("device.filaments.load", app, scroll: true)
        let left = app.buttons["filament.destination.1"], right = app.buttons["filament.destination.0"]
        XCTAssertTrue(left.waitForExistence(timeout: 10)); XCTAssertTrue(right.exists)
        XCTAssertTrue(left.isEnabled); XCTAssertFalse(right.isEnabled)
        XCTAssertFalse(element("filament.change.card", app).exists, "Opening the picker does not load filament")
        stop("ux-filament-destination-picker", app)
        // Cancel is the only action taken in this picker. Neither nozzle is
        // selected, even though this fixture uses a fake transport.
        let cancel = app.navigationBars.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10)); XCTAssertTrue(cancel.isHittable)
        cancel.tap()
        XCTAssertTrue(left.waitForNonExistence(timeout: 10))
        XCTAssertFalse(element("filament.change.card", app).exists)
        stop("ux-filament-destination-cancelled", app)
        #endif
    }

}

@MainActor extension StudioUXSurfaceTourUITests {
    private struct AdditionalDropdownInterval {
        let id: String
        let start: TimeInterval
        let end: TimeInterval
    }

    private func additionalDropdownLaunch(_ extra: [String: String], ready: String,
                                          timeout: TimeInterval = 120) throws -> XCUIApplication {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Only the isolated simulator transport and local fixtures are supported.")
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1",
                          "Use the isolated visual capture runner")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = [
            "STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected",
            "STUDIO_UI_TEST_APPEARANCE": "Light",
            "STUDIO_UI_TEST_DEVICE_FIXTURE": "dropdown-stream",
            "STUDIO_UI_TEST_DROPDOWN_REPORTS": "1",
            "STUDIO_UI_TEST_DROPDOWN_LONG_STREAM": "1"
        ]
        for (key, value) in extra { app.launchEnvironment[key] = value }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        let control = app.descendants(matching: .any)[ready].firstMatch
        let readyExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true"), object: control)
        XCTAssertEqual(XCTWaiter.wait(for: [readyExpectation], timeout: timeout), .completed, ready)
        return app
        #endif
    }

    private func additionalDropdownTap(_ id: String, _ app: XCUIApplication) {
        app.revealInspectorControl(id)
        let control = app.descendants(matching: .any)[id].firstMatch
        XCTAssertTrue(control.waitForExistence(timeout: 20), id)
        XCTAssertTrue(control.isEnabled && control.isHittable, id)
        control.tap()
    }

    private func additionalDropdownEvidence(_ app: XCUIApplication) throws -> [String: Any] {
        let probe = app.staticTexts["device.dropdownFixture.evidence"]
        XCTAssertTrue(probe.waitForExistence(timeout: 10))
        let value = try XCTUnwrap(probe.value as? String)
        let data = try XCTUnwrap(value.data(using: .utf8))
        let evidence = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(evidence["fixture"] as? String, "dropdown-stream")
        XCTAssertEqual(evidence["transport"] as? String, "synthetic")
        XCTAssertEqual(evidence["network_client_created"] as? Bool, false)
        XCTAssertEqual(evidence["rejected_commands"] as? Int, 0,
                       "Opening these menus must not attempt any printer command")
        return evidence
    }

    private func additionalDropdownStartReports(_ app: XCUIApplication) throws {
        additionalDropdownTap("workspace.device", app)
        let initial = try additionalDropdownEvidence(app)
        let count = try XCTUnwrap(initial["reports"] as? Int)
        let probe = app.staticTexts["device.dropdownFixture.evidence"]
        let advancing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let value = probe.value as? String, let data = value.data(using: .utf8),
                  let evidence = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let next = evidence["reports"] as? Int else { return false }
            return next >= count + 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [advancing], timeout: 8), .completed,
                       "A new launch must have an actively advancing report stream")
    }

    // These menus are short, so require actual options and hold through reports;
    // do not claim scrolling coverage from a no-op swipe on a nonoverflowing menu.
    private func additionalDropdownHold(_ id: String, requiredLabels: [String],
                                        minimumRows: Int, app: XCUIApplication) throws -> AdditionalDropdownInterval {
        let opener = element(id, app)
        XCTAssertTrue(opener.waitForExistence(timeout: 15) && opener.isEnabled && opener.isHittable, id)
        let original = opener.value as? String
        opener.tap()
        let evidence = PopupEvidence.containingLabels(requiredLabels)
        let interval = try holdSampledPopup(evidence, id: id, app: app,
                                           requiredLabels: requiredLabels, minimumRows: minimumRows)
        stop("additional-dropdown-" + id.replacingOccurrences(of: ".", with: "-"), app)
        try dismissPopup(evidence, app: app)
        XCTAssertTrue(opener.exists, "Owning surface remains after dismissing the semantic popup")
        XCTAssertEqual(opener.value as? String, original)
        return interval
    }

    private func additionalDropdownCheckOverlap(_ intervals: [AdditionalDropdownInterval],
                                                app: XCUIApplication) throws {
        let evidence = try additionalDropdownEvidence(app)
        let times = try XCTUnwrap(evidence["report_times"] as? [NSNumber]).map(\.doubleValue)
        for interval in intervals {
            XCTAssertGreaterThanOrEqual(times.filter { $0 >= interval.start && $0 <= interval.end }.count, 4,
                "Fresh synthetic reports must overlap the settled open menu: " + interval.id)
        }
        let receipt = XCTAttachment(string: String(describing: evidence))
        receipt.name = "additional-dropdown-report-receipt"; receipt.lifetime = .keepAlways; add(receipt)
    }

    func testGroupingDropdownsHoldDuringReportsWithoutEditing() throws {
        let app = try additionalDropdownLaunch([
            "STUDIO_UI_TEST_GROUPING_FIXTURE": "1",
            "STUDIO_UI_TEST_DROPDOWN_GROUPS": "1"
        ], ready: "grouping.summary")
        try additionalDropdownStartReports(app)
        additionalDropdownTap("workspace.prepare", app)
        additionalDropdownTap("grouping.summary", app)
        let custom = app.buttons["grouping.mode.customNozzles"]
        XCTAssertTrue(custom.waitForExistence(timeout: 15))
        let seeded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: custom)
        XCTAssertEqual(XCTWaiter.wait(for: [seeded], timeout: 30), .completed,
                       "The dedicated fixture must seed Custom nozzles; do not change project mode in the test")
        let group = try additionalDropdownHold("grouping.group.2",
            requiredLabels: ["Group", "Use a separate group"], minimumRows: 3, app: app)
        let hotend = try additionalDropdownHold("grouping.hotend.2",
            requiredLabels: ["Standard"], minimumRows: 2, app: app)
        XCTAssertTrue(custom.isSelected)
        additionalDropdownTap("grouping.done", app)
        additionalDropdownTap("workspace.device", app)
        try additionalDropdownCheckOverlap([group, hotend], app: app)
    }

    func testStorageSortHoldsDuringReportsWithoutChangingFiles() throws {
        // fixture-adapters.patch must route BOTH availability and browser to memory.
        let app = try additionalDropdownLaunch(["STUDIO_UI_TEST_DROPDOWN_STORAGE": "1"], ready: "workspace.device")
        try additionalDropdownStartReports(app)
        additionalDropdownTap("device.tab.storage", app)
        let fixtureFile = app.descendants(matching: .any)["storage.item.Benchy.gcode.3mf"].firstMatch
        XCTAssertTrue(fixtureFile.waitForExistence(timeout: 20), "Require the known in-memory USB fixture")
        let held = try additionalDropdownHold("storage.sort", requiredLabels: ["date", "size", "name"],
                                             minimumRows: 3, app: app)
        XCTAssertTrue(fixtureFile.exists, "Browsing sort must not change files")
        try additionalDropdownCheckOverlap([held], app: app)
    }

    func testRootSliceAndPrintOptionsHoldDuringReportsWithoutInvokingActions() throws {
        let app = try additionalDropdownLaunch([
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"
        ], ready: "print.plate")
        let slice = element("slice.plate", app), print = element("print.plate", app)
        for control in [slice, print] {
            XCTAssertTrue(control.exists && control.isEnabled && control.isHittable, control.identifier)
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, control.identifier)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, control.identifier)
        }
        XCTAssertEqual(slice.label, "Slice plate")
        XCTAssertEqual(print.label, "Print plate")
        XCTAssertFalse(element("slice.plate.options", app).exists, "One plate has a direct Slice action")
        XCTAssertFalse(element("print.plate.options", app).exists, "Print has no redundant options menu")
        XCTAssertFalse(element("export.menu", app).exists, "The cube has not been sliced")
        stop("additional-toolbar-single-plate-direct-actions", app)

        // Build the second plate through the actual UI before starting the
        // bounded report pulse. Its empty-state actions remain disabled.
        additionalDropdownTap("plate.add", app)
        let firstPlate = element("plate.chip.1", app), secondPlate = element("plate.chip.2", app)
        let added = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            secondPlate.exists && secondPlate.isSelected && self.element("slice.plate.options", app).exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [added], timeout: 20), .completed)
        XCTAssertFalse(slice.isEnabled, "The active empty plate cannot be sliced")
        XCTAssertFalse(print.isEnabled, "The active empty plate cannot enter Print review")
        XCTAssertFalse(element("slice.plate.options", app).isEnabled, "The empty-plate options state is preserved")
        XCTAssertFalse(element("print.plate.options", app).exists)
        additionalDropdownTap("plate.chip.1", app)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            firstPlate.isSelected && slice.isEnabled && print.isEnabled && self.element("slice.plate.options", app).isEnabled
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        let firstLabel = firstPlate.label, secondLabel = secondPlate.label
        XCTAssertTrue(firstLabel.contains("1 objects"), "The original cube remains on plate 1")
        XCTAssertTrue(secondLabel.contains("empty"), "Plate 2 remains empty")

        try additionalDropdownStartReports(app)
        additionalDropdownTap("workspace.prepare", app)
        let options = element("slice.plate.options", app)
        XCTAssertTrue(options.exists && options.isEnabled && options.isHittable)
        for control in [slice, options, print] {
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, control.identifier)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, control.identifier)
        }
        XCTAssertFalse(element("print.plate.options", app).exists)
        options.tap()
        let evidence = PopupEvidence.labels(["slice.active", "slice.all", "Slice plate 1", "Slice all plates"])
        func assertActualSliceChoices(_ sample: PopupSample) {
            XCTAssertEqual(sample.visible.map(\.id), ["slice.active", "slice.all"])
            XCTAssertEqual(sample.visible.map(\.label), ["Slice plate 1", "Slice all plates"])
            XCTAssertEqual(sample.visible.map(\.enabled), [true, false],
                           "Slice all stays disabled with only one nonempty plate")
        }
        assertActualSliceChoices(try waitForPopup(evidence, app: app))
        let held = try holdSampledPopup(evidence, id: "slice.plate.options", app: app,
                                       requiredLabels: ["Slice plate 1", "Slice all plates"], minimumRows: 2)
        assertActualSliceChoices(try XCTUnwrap(popupSample(evidence, app: app)))
        stop("additional-dropdown-slice-plate-options-two-plates", app)
        try dismissPopup(evidence, app: app)
        XCTAssertTrue(firstPlate.isSelected)
        XCTAssertEqual(firstPlate.label, firstLabel)
        XCTAssertEqual(secondPlate.label, secondLabel)
        XCTAssertFalse(element("slice.cancel", app).exists, "No Slice action was invoked")
        XCTAssertFalse(element("preview.layer", app).exists)
        XCTAssertFalse(element("export.menu", app).exists)
        XCTAssertFalse(app.buttons["print.sheet.send"].exists, "No Print review/sender was opened")
        XCTAssertFalse(element("print.plate.options", app).exists)
        additionalDropdownTap("workspace.device", app)
        try additionalDropdownCheckOverlap([held], app: app)
    }
}

@MainActor extension StudioUXSurfaceTourUITests {
    // Form/List owners can expose their own collection view. Identify the popup
    // by its real options instead of assuming the first collection is a menu.
    private func supplementalDropdownHold(_ id: String, requiredLabels: [String],
                                           minimumRows: Int, app: XCUIApplication) throws -> AdditionalDropdownInterval {
        try additionalDropdownHold(id, requiredLabels: requiredLabels, minimumRows: minimumRows, app: app)
    }

    func testPreviewDropdownsHoldDuringReportsAfterLocalCubeSlice() throws {
        let app = try additionalDropdownLaunch(["STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"], ready: "slice.plate")
        // Existing Preview tests use this same real cube/core path. Start the
        // bounded report pulse only after slicing, so setup cannot exhaust it.
        additionalDropdownTap("slice.plate", app)
        let layer = app.sliders["preview.layer"]
        let sliced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: layer)
        XCTAssertEqual(XCTWaiter.wait(for: [sliced], timeout: 240), .completed)
        XCTAssertTrue(app.otherElements["3D toolpath preview"].waitForExistence(timeout: 10))
        try additionalDropdownStartReports(app)
        additionalDropdownTap("workspace.preview", app)
        // Either folded or already open is legitimate, but an absent legend
        // is always a failure and never silently bypasses the dropdown test.
        let summary = app.buttons["preview.legend.summary"]
        if summary.exists { XCTAssertTrue(summary.isHittable); summary.tap() }
        XCTAssertTrue(app.buttons["preview.legend.fold"].waitForExistence(timeout: 10))
        let colour = try supplementalDropdownHold("preview.scheme", requiredLabels: ["Summary", "Speed", "Layer height"],
                                               minimumRows: 8, app: app)
        let view = try supplementalDropdownHold("camera.menu", requiredLabels: ["Isometric", "Top", "Front"],
                                             minimumRows: 5, app: app)
        let export = try supplementalDropdownHold("export.menu", requiredLabels: ["Sliced plate (.3mf)", "G-code (.gcode)", "Toolpaths (.obj)"],
                                               minimumRows: 3, app: app)
        XCTAssertTrue(layer.exists && layer.isEnabled, "Browsing leaves the real slice available")
        additionalDropdownTap("workspace.device", app)
        try additionalDropdownCheckOverlap([colour, view, export], app: app)
    }

    func testFilamentComparisonMenuActuallyScrollsDuringReportsWithoutChangingPreset() throws {
        let app = try additionalDropdownLaunch(["STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"], ready: "selection.more")
        try additionalDropdownStartReports(app)
        additionalDropdownTap("workspace.prepare", app)
        let originalFilament = element("profiles.filament.open", app).value as? String
        additionalDropdownTap("profiles.filament.open", app)
        tapMenu("Compare presets…", app, context: .identifierPrefix("profiles.filament.0.")) // Opens comparison only, no project edit.
        let left = element("preset.compare.left", app)
        XCTAssertTrue(left.waitForExistence(timeout: 15))
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'preset.compare.row.'")).count > 0
                || app.staticTexts["These presets have the same values."].exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 30), .completed,
                       "Wait for the initial comparison to finish before inspecting menu movement")
        let originalLeft = left.value as? String
        left.tap()
        let evidence = PopupEvidence.identifierPrefix("preset.compare.left.choice.")
        let interval = try scrollAndHoldPopup(evidence, id: "comparison-left-scrolled", app: app)
        let start = interval.start, end = interval.end
        stop("comparison-dropdown-real-scroll-and-report-hold", app)
        try dismissPopup(evidence, app: app)
        XCTAssertEqual(left.value as? String, originalLeft)
        let done = app.navigationBars["Compare presets"].buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5) && done.isHittable); done.tap()
        XCTAssertTrue(left.waitForNonExistence(timeout: 5))
        XCTAssertEqual(element("profiles.filament.open", app).value as? String, originalFilament)
        additionalDropdownTap("workspace.device", app)
        try additionalDropdownCheckOverlap([AdditionalDropdownInterval(id: "comparison-left-scrolled", start: start, end: end)], app: app)
    }

    func testFontMenuPreservesAllFontPreviewsDuringReportsAndCancelsWithoutAddingText() throws {
        try qualifyOwnedFontPicker(large: false)
    }

    func testFontPickerLargestDarkReachesEveryPreviewAndKeepsLocalSelectionOnCancel() throws {
        try qualifyOwnedFontPicker(large: true)
    }

    private func qualifyOwnedFontPicker(large: Bool) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Owned font-picker captures use isolated simulator fixtures only.")
        #else
        let app = try launch(device: "dropdown-stream", large: large, light: !large,
                             dropdownLongStream: true, withCube: true)
        let originalObjectID = assertSingleCubeScene(in: app)
        let undoBefore = element("document.undo", app).label
        let redoBefore = element("document.redo", app).isEnabled
        try additionalDropdownStartReports(app)
        additionalDropdownTap("workspace.prepare", app)
        additionalDropdownTap("selection.more", app)
        tapMenu("Add to object", app, context: .labels(["Copy", "Auto orient", "Lay on largest face", "Mirror", "Place on plate", "Tools", "Exact position & size…"]))
        tapMenu("Text…", app, context: .labels(["Add part", "Add negative part", "Add modifier", "Add support blocker", "Add support enforcer", "SVG…", "Text…", "Height range modifier"]))
        let text = app.textFields["text.value"]
        XCTAssertTrue(text.waitForExistence(timeout: 10))
        revealFormControl("text.value", in: app).tap()
        let draft = "Font sample draft"
        text.typeText(draft) // No Return/Done; opening the picker must release editing focus.
        let firstReadStarted = ProcessInfo.processInfo.systemUptime
        let firstValue = text.value as? String
        let firstReadFinished = ProcessInfo.processInfo.systemUptime
        if firstValue != draft {
            // Preserve the first read before any later XCTest property can fail.
            let firstReceipt = XCTAttachment(string:
                "firstReadStartedUptime=\(firstReadStarted) firstReadFinishedUptime=\(firstReadFinished)\n" +
                "firstValue=\(String(reflecting: firstValue)) expected=\(String(reflecting: draft))")
            firstReceipt.name = "font-first-value-mismatch-original-read"
            firstReceipt.lifetime = .keepAlways
            add(firstReceipt)
            // Failure-only diagnostics: retain the original first read as the
            // assertion result even if a later passive observation recovers.
            let deadline = firstReadFinished + 3
            func stamp() -> String {
                "unix=\(Date().timeIntervalSince1970) uptime=\(ProcessInfo.processInfo.systemUptime)"
            }
            var observations = [
                "firstReadStartedUptime=\(firstReadStarted) firstReadFinishedUptime=\(firstReadFinished)",
                "firstValue=\(String(reflecting: firstValue)) expected=\(String(reflecting: draft))",
                "passiveDeadlineUptime=\(deadline)"
            ]
            func record(_ label: String, _ read: () -> String) {
                guard ProcessInfo.processInfo.systemUptime < deadline else { return }
                let before = stamp()
                let value = read()
                observations.append("\(label): start \(before); end \(stamp()); value=\(value)")
            }
            // Sample a later value before geometry queries can use the budget.
            let firstRemaining = deadline - ProcessInfo.processInfo.systemUptime
            if firstRemaining > 0 {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: min(0.25, firstRemaining)))
                record("laterValue.1") { String(reflecting: text.value as? String) }
            }
            let keyboard = app.keyboards.firstMatch
            var fieldExists = false
            var keyboardExists = false
            record("field.exists") { fieldExists = text.exists; return String(fieldExists) }
            if fieldExists {
                record("field.frame") { String(describing: text.frame) }
                record("field.enabled") { String(text.isEnabled) }
                record("field.hittable") { String(text.isHittable) }
            }
            record("keyboard.exists") { keyboardExists = keyboard.exists; return String(keyboardExists) }
            if keyboardExists { record("keyboard.frame") { String(describing: keyboard.frame) } }
            for index in 2...4 {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { break }
                RunLoop.current.run(until: Date(timeIntervalSinceNow: min(0.25, remaining)))
                record("laterValue.\(index)") { String(reflecting: text.value as? String) }
            }
            observations.append("finished: \(stamp())")
            let receipt = XCTAttachment(string: observations.joined(separator: "\n"))
            receipt.name = "font-first-value-mismatch-passive-observations"
            receipt.lifetime = .keepAlways
            add(receipt)
        }
        XCTAssertEqual(firstValue, draft)
        let opener = element("text.font", app)
        XCTAssertEqual(opener.value as? String, "Helvetica Neue Bold")
        let mode = large ? "largest-dark" : "normal-light"
        let choices: [(id: String, title: String)] = [
            ("HelveticaNeue-Bold", "Helvetica Neue Bold"), ("AvenirNext-Heavy", "Avenir Next Heavy"),
            ("ArialRoundedMTBold", "Arial Rounded Bold"), ("Futura-Bold", "Futura Bold"),
            ("Georgia-Bold", "Georgia Bold"), ("CourierNewPS-BoldMT", "Courier New Bold"),
            ("MarkerFelt-Wide", "Marker Felt"), ("Menlo-Bold", "Menlo Bold")
        ]
        try openOwnedFontPicker(app)
        let first = app.buttons["text.font.option.HelveticaNeue-Bold"]
        XCTAssertTrue(first.isSelected, "The existing font is the current choice")
        var drags = 0
        var captured = Set<String>()
        var reached = Set<String>()
        for (index, choice) in choices.enumerated() {
            let id = "text.font.option." + choice.id
            let row = try revealOwnedFontOption(id, app: app, drags: &drags)
            XCTAssertEqual(row.label, choice.title, "Every complete family name remains exact")
            XCTAssertTrue(row.isEnabled && row.isHittable)
            XCTAssertGreaterThanOrEqual(row.frame.height, 43.5)
            reached.insert(id)
            // Top/middle/last are always retained; extra largest-text frames
            // ensure every font sample is exposed in at least one saved frame.
            if [0, 3, 7].contains(index) || !captured.contains(id) {
                let before = try ownedFontSample(app)
                let name = index == 0 ? "top" : index == 3 ? "middle" : index == 7 ? "last" : "row-\(index + 1)"
                stop("font-picker-" + mode + "-" + name, app)
                let after = try ownedFontSample(app)
                XCTAssertEqual(after.visible.map(\.id), before.visible.map(\.id), "Capture must retain its visible font rows")
                captured.formUnion(after.visible.map(\.id))
            }
        }
        let expected = Set(choices.map { "text.font.option." + $0.id })
        XCTAssertEqual(reached, expected, "All eight options must be fully inside the owned scroll viewport and hittable")
        XCTAssertTrue(expected.isSubset(of: captured), "Every font sample needs a retained full-screen capture")
        XCTAssertGreaterThan(drags, 0, "This picker must prove real scrolling rather than only existing offscreen options")
        let interval = try holdOwnedFontPicker(app, id: "owned-font-" + mode)
        additionalDropdownTap("text.font.cancel", app)
        XCTAssertTrue(app.scrollViews["text.font.options"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(opener.value as? String, "Helvetica Neue Bold", "Browsing and Cancel do not select a font")
        XCTAssertEqual(text.value as? String, draft, "Focus release and picker Cancel retain the exact local text")
        XCTAssertFalse(text.debugDescription.contains("Keyboard Focused"))
        _ = revealFormControl("text.font", in: app)
        stop("font-picker-" + mode + "-initial-value", app)

        try openOwnedFontPicker(app)
        let menlo = try revealOwnedFontOption("text.font.option.Menlo-Bold", app: app, drags: &drags)
        menlo.tap() // Changes only the Add text sheet's local font binding.
        XCTAssertTrue(app.scrollViews["text.font.options"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(opener.value as? String, "Menlo Bold")
        XCTAssertEqual(text.value as? String, draft)
        try openOwnedFontPicker(app)
        let current = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let sample = try? self.ownedFontSample(app),
                  let row = sample.visible.first(where: { $0.id == "text.font.option.Menlo-Bold" }) else { return false }
            return row.selected && app.buttons[row.id].isHittable
        }, object: nil)
        let currentResult = XCTWaiter.wait(for: [current], timeout: 8)
        if currentResult != .completed { stop("font-picker-" + mode + "-current-not-visible", app) }
        XCTAssertEqual(currentResult, .completed, "Reopening reveals the selected font without another test scroll")
        let sample = try ownedFontSample(app)
        XCTAssertEqual(sample.rows.filter(\.selected).map(\.id), ["text.font.option.Menlo-Bold"], "Only the actual current font is checked")
        stop("font-picker-" + mode + "-current-menlo", app)
        additionalDropdownTap("text.font.cancel", app)
        XCTAssertTrue(app.scrollViews["text.font.options"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(opener.value as? String, "Menlo Bold", "Picker Cancel retains the current local choice")
        XCTAssertEqual(text.value as? String, draft)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        _ = revealFormControl("text.font", in: app)
        stop("font-picker-" + mode + "-local-value", app)
        let cancel = app.navigationBars["Add text"].buttons["Cancel"]
        XCTAssertTrue(cancel.exists && cancel.isHittable)
        cancel.tap() // Never Add/Save/Place the text.
        XCTAssertTrue(text.waitForNonExistence(timeout: 5))
        _ = assertSingleCubeScene(in: app, expectedObjectID: originalObjectID)
        XCTAssertEqual(element("document.undo", app).label, undoBefore, "Cancelling the text draft adds no engine edit")
        XCTAssertEqual(element("document.redo", app).isEnabled, redoBefore)
        additionalDropdownTap("workspace.device", app)
        try additionalDropdownCheckOverlap([interval], app: app)
        #endif
    }

    private struct OwnedFontRow {
        let id: String
        let label: String
        let frame: CGRect
        let selected: Bool
    }

    private struct OwnedFontSample {
        let viewport: CGRect
        let rows: [OwnedFontRow]
        var visible: [OwnedFontRow] { rows.filter { !$0.frame.isEmpty && viewport.insetBy(dx: -1, dy: -1).contains($0.frame) } }
    }

    private enum OwnedFontSamplingError: Error { case ownerCount(Int), invalidViewport(CGRect), duplicateOptions }

    private func ownedFontSample(_ app: XCUIApplication) throws -> OwnedFontSample {
        let root = try app.snapshot()
        var owners: [XCUIElementSnapshot] = []
        func find(_ node: XCUIElementSnapshot) {
            if node.elementType == .scrollView && node.identifier == "text.font.options" { owners.append(node) }
            node.children.forEach(find)
        }
        find(root)
        guard owners.count == 1, let owner = owners.first else { throw OwnedFontSamplingError.ownerCount(owners.count) }
        let viewport = owner.frame.intersection(root.frame)
        guard viewport.width > 100 && viewport.height > 100 else { throw OwnedFontSamplingError.invalidViewport(viewport) }
        var rows: [OwnedFontRow] = []
        func collect(_ node: XCUIElementSnapshot) {
            if node.elementType == .button && node.identifier.hasPrefix("text.font.option.") {
                rows.append(OwnedFontRow(id: node.identifier, label: node.label, frame: node.frame, selected: node.isSelected))
            }
            node.children.forEach(collect)
        }
        owner.children.forEach(collect)
        guard Set(rows.map(\.id)).count == rows.count else { throw OwnedFontSamplingError.duplicateOptions }
        return OwnedFontSample(viewport: viewport, rows: rows)
    }

    private func openOwnedFontPicker(_ app: XCUIApplication) throws {
        let opener = revealFormControl("text.font", in: app)
        var previous: CGRect?, previousKeyboard: CGRect?
        var matchingSamples = 0
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard opener.exists && opener.isEnabled && opener.isHittable else { matchingSamples = 0; return false }
            let frame = opener.frame
            let keyboard: CGRect? = app.keyboards.firstMatch.exists ? app.keyboards.firstMatch.frame : nil
            guard app.frame.contains(frame), keyboard.map({ !$0.intersects(frame) }) ?? true else {
                matchingSamples = 0; return false
            }
            matchingSamples = previous == frame && previousKeyboard == keyboard ? matchingSamples + 1 : 1
            previous = frame; previousKeyboard = keyboard
            return matchingSamples >= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed, "Tap the real settled Font row, clear of any visible keyboard")
        let precondition = XCTAttachment(string: "Keyboard before opening: \(app.keyboards.firstMatch.exists); font row: \(opener.frame)")
        precondition.name = "font-picker-opening-geometry"; precondition.lifetime = .keepAlways; add(precondition)
        opener.tap()
        XCTAssertTrue(app.scrollViews["text.font.options"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["text.font.cancel"].exists && app.buttons["text.font.cancel"].isHittable)
        XCTAssertGreaterThanOrEqual(app.buttons["text.font.cancel"].frame.height, 43.5)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "The picker has usable height after releasing text editing")
        _ = try settledOwnedFontSample(app)
    }

    private func settledOwnedFontSample(_ app: XCUIApplication) throws -> OwnedFontSample {
        var previousRows: [String] = [], previousViewport: CGRect?, previousAnchor: CGRect?
        var settledSamples = 0
        var last: OwnedFontSample?
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let sample = try? self.ownedFontSample(app), let anchor = sample.visible.first else {
                settledSamples = 0; return false
            }
            let rows = sample.visible.map(\.id)
            settledSamples = rows == previousRows && sample.viewport == previousViewport && anchor.frame == previousAnchor
                ? settledSamples + 1 : 1
            previousRows = rows; previousViewport = sample.viewport; previousAnchor = anchor.frame
            last = sample
            return settledSamples >= 2
        }, object: nil)
        let result = XCTWaiter.wait(for: [settled], timeout: 8)
        if result != .completed { stop("font-picker-owner-did-not-settle", app) }
        XCTAssertEqual(result, .completed, "The owned viewport and actual font rows settle before interaction")
        return try XCTUnwrap(last)
    }

    private func revealOwnedFontOption(_ id: String, app: XCUIApplication, drags: inout Int) throws -> XCUIElement {
        let option = app.buttons[id]
        for _ in 0..<12 {
            let before = try ownedFontSample(app)
            if let row = before.rows.first(where: { $0.id == id }) {
                if before.visible.contains(where: { $0.id == id }) {
                    XCTAssertTrue(option.exists && option.isEnabled && option.isHittable)
                    return option
                }
                if row.frame.height > before.viewport.height + 1 || row.frame.minX < before.viewport.minX - 1 || row.frame.maxX > before.viewport.maxX + 1 {
                    stop("font-picker-option-does-not-fit-" + id, app)
                    XCTFail("The complete font row must fit the owned viewport; vertical scrolling cannot repair oversize/clipped text")
                    return option
                }
            }
            let target = before.rows.first(where: { $0.id == id })?.frame
            let delta = target.map { $0.midY - before.viewport.midY } ?? before.viewport.height
            let distance = min(before.viewport.height * 0.6, max(44, abs(delta)))
            let startY = before.viewport.midY + (delta < 0 ? -distance / 2 : distance / 2)
            let endY = startY + (delta < 0 ? distance : -distance)
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = before.viewport.midX - app.frame.minX
            origin.withOffset(CGVector(dx: x, dy: startY - app.frame.minY))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: x, dy: endY - app.frame.minY)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
            drags += 1
            let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let after = try? self.ownedFontSample(app),
                      abs(after.viewport.minX - before.viewport.minX) <= 2,
                      abs(after.viewport.minY - before.viewport.minY) <= 2,
                      abs(after.viewport.width - before.viewport.width) <= 2,
                      abs(after.viewport.height - before.viewport.height) <= 2 else { return false }
                if after.visible.map(\.id) != before.visible.map(\.id) { return true }
                return before.rows.contains { old in
                    let oldOffset = old.frame.minY - before.viewport.minY
                    return after.rows.contains { $0.id == old.id && abs(($0.frame.minY - after.viewport.minY) - oldOffset) > 2 }
                }
            }, object: nil)
            let result = XCTWaiter.wait(for: [moved], timeout: 5)
            if result != .completed { stop("font-picker-drag-did-not-move-" + id, app) }
            XCTAssertEqual(result, .completed, "A bounded drag must move actual rows within a stationary viewport")
            _ = try settledOwnedFontSample(app)
        }
        stop("font-picker-option-unreachable-" + id, app)
        XCTFail("Font option did not become fully visible/hittable after 12 bounded drags: " + id)
        return option
    }

    private func holdOwnedFontPicker(_ app: XCUIApplication, id: String) throws -> AdditionalDropdownInterval {
        let initial = try settledOwnedFontSample(app)
        let anchor = try XCTUnwrap(initial.visible.first)
        let start = Date().timeIntervalSinceReferenceDate
        var failure: String?
        let held = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            do {
                let sample = try self.ownedFontSample(app)
                guard abs(sample.viewport.minX - initial.viewport.minX) <= 2,
                      abs(sample.viewport.minY - initial.viewport.minY) <= 2,
                      abs(sample.viewport.width - initial.viewport.width) <= 2,
                      abs(sample.viewport.height - initial.viewport.height) <= 2,
                      sample.visible.map(\.id) == initial.visible.map(\.id),
                      sample.visible.map(\.label) == initial.visible.map(\.label),
                      let current = sample.visible.first(where: { $0.id == anchor.id }),
                      abs(current.frame.minX - anchor.frame.minX) <= 2, abs(current.frame.minY - anchor.frame.minY) <= 2
                else { failure = "Owned font rows or scroll position changed during reports"; return true }
            } catch { failure = "Owned font ScrollView could not be sampled"; return true }
            return Date().timeIntervalSinceReferenceDate - start >= 4
        }, object: nil)
        let result = XCTWaiter.wait(for: [held], timeout: 8)
        if result != .completed || failure != nil { stop("font-picker-report-hold-failed", app) }
        XCTAssertEqual(result, .completed)
        XCTAssertNil(failure)
        return AdditionalDropdownInterval(id: id, start: start, end: Date().timeIntervalSinceReferenceDate)
    }

}

// Coherent popup samples use public XCTest snapshot APIs.
@MainActor extension StudioUXSurfaceTourUITests {
    private struct PopupRow {
        let id: String
        let label: String
        let frame: CGRect
        let enabled: Bool
        var key: String { id.isEmpty ? label : id }
    }
    private enum PopupEvidence {
        case labels([String])
        case containingLabels([String])
        case identifierPrefix(String)
        case presetNames
        func matches(_ row: PopupRow) -> Bool {
            switch self {
            case .labels(let labels): return labels.contains { row.label == $0 || row.id == $0 }
            case .containingLabels(let labels): return labels.contains { row.label.contains($0) }
            case .identifierPrefix(let prefix): return row.id.hasPrefix(prefix)
            case .presetNames: return row.label.hasPrefix("Bambu ") || row.label.hasPrefix("Generic ")
            }
        }
    }
    private struct PopupSample {
        let windowFrame: CGRect
        let clipFrame: CGRect
        let scrollBarFrames: [CGRect]
        let frame: CGRect
        let viewport: CGRect
        let rows: [PopupRow]
        let hasScrollBar: Bool
        let depth: Int
        var visible: [PopupRow] { rows.filter { !$0.frame.isEmpty && viewport.insetBy(dx: -1, dy: -1).contains($0.frame) } }
    }
    private enum PopupSamplingError: Error { case ambiguous }

    // One coherent accessibility snapshot supplies ALL labels and frames for
    // this observation. No index-bound XCUIElement survives across reports.
    private func popupSample(_ evidence: PopupEvidence, app: XCUIApplication) throws -> PopupSample? {
        try popupSample(evidence, root: app.snapshot())
    }

    private func popupSample(_ evidence: PopupEvidence, root: XCUIElementSnapshot) throws -> PopupSample? {
        let window = root.frame.insetBy(dx: 4, dy: 28)
        var candidates: [PopupSample] = []
        func visit(_ node: XCUIElementSnapshot, depth: Int, wrappers: [CGRect], screen: CGRect) {
            // Accessibility ancestry is not a clipping hierarchy: a child menu
            // can extend beside its parent. Keep only the window as a global clip.
            let screen = node.elementType == .window && !node.frame.isEmpty ? screen.intersection(node.frame) : screen
            let wrappers = node.elementType == .other && !node.frame.isEmpty ? wrappers + [node.frame] : wrappers
            if node.elementType == .collectionView {
                var rows: [PopupRow] = [], bars: [CGRect] = []
                func owned(_ child: XCUIElementSnapshot) {
                    // A child popup is a different owner, even if XCTest nests it.
                    if child.elementType == .collectionView { return }
                    if child.elementType == .button {
                        rows.append(PopupRow(id: child.identifier, label: child.label, frame: child.frame, enabled: child.isEnabled))
                    }
                    if child.label.hasPrefix("Vertical scroll bar"), !child.frame.isEmpty { bars.append(child.frame) }
                    child.children.forEach(owned)
                }
                node.children.forEach(owned)
                let bar = bars.first
                // A menu's own Other wrapper shares the collection's origin and
                // width, but has its real height. The collection can report screen
                // height; scrollbar tracks are inset and are not clip boundaries.
                let ownBounds = wrappers.reversed().first { bounds in
                    abs(bounds.minX - node.frame.minX) <= 2 &&
                    abs(bounds.minY - node.frame.minY) <= 2 &&
                    abs(bounds.width - node.frame.width) <= 2 && bounds.height > 20
                }
                // No guessed fallback to an exaggerated collection rectangle.
                let clip = ownBounds?.intersection(screen) ?? .null
                let viewport = node.frame.intersection(clip).intersection(window)
                let sample = PopupSample(windowFrame: root.frame, clipFrame: clip, scrollBarFrames: bars,
                                         frame: node.frame, viewport: viewport, rows: rows, hasScrollBar: bar != nil, depth: depth)
                if viewport.width > 40, viewport.height > 20, sample.visible.contains(where: evidence.matches) {
                    candidates.append(sample)
                }
            }
            node.children.forEach { visit($0, depth: depth + 1, wrappers: wrappers, screen: screen) }
        }
        visit(root, depth: 0, wrappers: [], screen: root.frame)
        guard let deepest = candidates.map(\.depth).max() else { return nil }
        let atDepth = candidates.filter { $0.depth == deepest }
        let sorted = atDepth.sorted { $0.viewport.width * $0.viewport.height < $1.viewport.width * $1.viewport.height }
        guard let first = sorted.first else { return nil }
        if sorted.count > 1 {
            let next = sorted[1]
            let sameArea = abs(first.viewport.width * first.viewport.height - next.viewport.width * next.viewport.height) < 1
            if sameArea && (first.viewport != next.viewport || first.visible.map(\.key) != next.visible.map(\.key)) {
                throw PopupSamplingError.ambiguous
            }
        }
        return first
    }

    private func recordPopupFailure(_ name: String, app: XCUIApplication) {
        var lines: [String] = []
        do {
            let snapshot = try app.snapshot()
            func walk(_ node: XCUIElementSnapshot, depth: Int) {
                lines.append(String(repeating: "  ", count: depth) +
                    "type=\(node.elementType.rawValue) frame=\(node.frame) enabled=\(node.isEnabled) id=\(node.identifier) label=\(node.label)")
                node.children.forEach { walk($0, depth: depth + 1) }
            }
            walk(snapshot, depth: 0)
        } catch { lines.append("Snapshot failed: \(error)") }
        let tree = XCTAttachment(string: lines.joined(separator: "\n"))
        tree.name = name + "-full-frame-tree"; tree.lifetime = .keepAlways; add(tree)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name + "-failure-screen"; screenshot.lifetime = .keepAlways; add(screenshot)
    }

    private func waitForPopup(_ evidence: PopupEvidence, app: XCUIApplication, timeout: TimeInterval = 8) throws -> PopupSample {
        var result: PopupSample?
        let appeared = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            do { result = try self.popupSample(evidence, app: app); return result != nil }
            catch { return false }
        }, object: nil)
        let status = XCTWaiter.wait(for: [appeared], timeout: timeout)
        if status != .completed { recordPopupFailure("missing-semantic-popup", app: app) }
        XCTAssertEqual(status, .completed, "No unambiguous popup with the requested semantic children")
        return try XCTUnwrap(result)
    }

    private func popupPause(_ seconds: TimeInterval) {
        let start = Date().timeIntervalSinceReferenceDate
        let pause = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            Date().timeIntervalSinceReferenceDate - start >= seconds
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [pause], timeout: seconds + 2), .completed)
    }

    private func popupDrag(_ sample: PopupSample, app: XCUIApplication, up: Bool = true) {
        XCTAssertTrue(sample.hasScrollBar, "Do not scroll an unidentified/background/nonoverflowing collection")
        XCTAssertGreaterThan(sample.viewport.height, 100)
        let rect = sample.viewport
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let appOrigin = app.frame.origin
        let lower = rect.maxY - 35, upper = max(rect.minY + 35, rect.maxY - 300)
        origin.withOffset(CGVector(dx: rect.midX - appOrigin.x, dy: (up ? lower : upper) - appOrigin.y))
            .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: rect.midX - appOrigin.x,
                dy: (up ? upper : lower) - appOrigin.y)), withVelocity: .slow, thenHoldForDuration: 0.4)
    }

    private func dismissPopup(_ evidence: PopupEvidence, app: XCUIApplication, alsoAvoid: [PopupEvidence] = []) throws {
        // An outside tap can dismiss a submenu before its parent. Resolve each
        // step semantically; never wait on a collection element(boundBy:) that
        // can rebind to the Form collection after the popup disappears.
        for _ in 0..<3 {
            let snapshot = try app.snapshot()
            guard let sample = try popupSample(evidence, root: snapshot) else { return }
            let protectedFrames = [sample.frame] + (try alsoAvoid.compactMap { try popupSample($0, root: snapshot)?.frame })
            let bounds = snapshot.frame
            let points = [CGPoint(x: bounds.minX + 12, y: bounds.midY), CGPoint(x: bounds.maxX - 12, y: bounds.midY),
                          CGPoint(x: bounds.minX + 12, y: bounds.minY + 44), CGPoint(x: bounds.maxX - 12, y: bounds.minY + 44)]
            let point = try XCTUnwrap(points.first { point in !protectedFrames.contains { $0.contains(point) } })
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x - bounds.minX, dy: point.y - bounds.minY)).tap()
            popupPause(0.5)
        }
        XCTAssertNil(try popupSample(evidence, app: app), "Semantic popup still present after dismissal")
    }

    private func recordPopupGeometry(_ sample: PopupSample, name: String, app: XCUIApplication) {
        let details = "Window: \(sample.windowFrame)\nAncestor clip: \(sample.clipFrame)\nMenu: \(sample.frame)\n" +
            "Scrollbar frames: \(sample.scrollBarFrames)\nComputed viewport: \(sample.viewport)\nDepth: \(sample.depth)\n" +
            sample.rows.map { row in
                "\(row.id) | \(row.label) | enabled=\(row.enabled) | frame=\(row.frame) | fullyInside=\(sample.viewport.contains(row.frame))"
            }.joined(separator: "\n")
        let receipt = XCTAttachment(string: details)
        receipt.name = name.replacingOccurrences(of: ".", with: "-") + "-geometry"
        receipt.lifetime = .keepAlways; add(receipt)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = name.replacingOccurrences(of: ".", with: "-") + "-before-assert"
        capture.lifetime = .keepAlways; add(capture)
    }

    private func holdSampledPopup(_ evidence: PopupEvidence, id: String, app: XCUIApplication,
                                  requiredLabels: [String] = [], minimumRows: Int = 1) throws -> AdditionalDropdownInterval {
        _ = try waitForPopup(evidence, app: app)
        popupPause(0.8)
        let initial = try XCTUnwrap(popupSample(evidence, app: app))
        recordPopupGeometry(initial, name: id + "-initial", app: app)
        let rows = initial.visible
        XCTAssertGreaterThanOrEqual(rows.count, minimumRows)
        for label in requiredLabels { XCTAssertTrue(rows.contains { $0.label.contains(label) }, "Missing actual visible choice: " + label) }
        let anchor = try XCTUnwrap(rows.first)
        let start = Date().timeIntervalSinceReferenceDate
        var failure: String?
        let held = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            do {
                guard let sample = try self.popupSample(evidence, app: app) else { failure = "Popup vanished"; return true }
                let current = sample.visible
                guard current.map(\.key) == rows.map(\.key), current.map(\.label) == rows.map(\.label),
                      let now = current.first(where: { $0.key == anchor.key }),
                      abs(now.frame.minX - anchor.frame.minX) <= 2, abs(now.frame.minY - anchor.frame.minY) <= 2
                else { failure = "Settled labels/anchor changed"; return true }
            } catch { failure = "Snapshot could not identify the popup"; return true }
            return Date().timeIntervalSinceReferenceDate - start >= 4
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [held], timeout: 8), .completed)
        XCTAssertNil(failure, "\(id): \(failure ?? "")")
        return AdditionalDropdownInterval(id: id, start: start, end: Date().timeIntervalSinceReferenceDate)
    }

    private func scrollAndHoldPopup(_ evidence: PopupEvidence, id: String, app: XCUIApplication) throws -> AdditionalDropdownInterval {
        let before = try waitForPopup(evidence, app: app)
        recordPopupGeometry(before, name: id + "-before-drag", app: app)
        XCTAssertTrue(before.hasScrollBar, "Require actual overflow")
        XCTAssertGreaterThanOrEqual(before.visible.count, 2)
        popupDrag(before, app: app)
        popupPause(1)
        let after = try XCTUnwrap(popupSample(evidence, app: app))
        recordPopupGeometry(after, name: id + "-after-drag", app: app)
        XCTAssertGreaterThanOrEqual(after.visible.count, 2)
        XCTAssertNotEqual(after.visible.map(\.key), before.visible.map(\.key), "The actual popup must have scrolled")
        return try holdSampledPopup(evidence, id: id, app: app, minimumRows: 2)
    }
}

// Each case gets its own isolated, bounded report stream. Slow XCTest idle
// waits in one menu cannot consume the next menu's report-overlap budget.
@MainActor extension StudioUXSurfaceTourUITests {
    func testObjectToolsMenuHoldsDuringReportsWithoutInvokingTools() throws {
        executionTimeAllowance = 240
        try qualifyNestedMenu(.objectTools)
    }

    func testObjectMirrorMenuHoldsDuringReportsWithoutInvokingTools() throws {
        executionTimeAllowance = 240
        try qualifyNestedMenu(.objectMirror)
    }

    func testObjectMoveToPlateMenuScrollsAndHoldsDuringReportsWithoutMoving() throws {
        executionTimeAllowance = 180
        try qualifyNestedMenu(.objectMove)
    }

    func testObjectMoveToPlateMenuScrollsWithoutReportsWithoutMoving() throws {
        executionTimeAllowance = 180
        try qualifyNestedMenu(.objectMove, reports: false)
    }

    func testPlateContextMenusHoldDuringReportsWithoutInvokingActions() throws {
        for menu in [NestedMenuCase.plateActions, .plateMove] {
            try qualifyNestedMenu(menu)
        }
    }

    private enum MoveMenuDiagnosticFailure: Error { case stopped(String) }

    private func tapMoveToPlateWithScrollEvidence(_ root: PopupEvidence, app: XCUIApplication) throws -> AdditionalDropdownInterval {
        let began = Date().timeIntervalSinceReferenceDate
        let deadline = ProcessInfo.processInfo.systemUptime + 90
        var events: [[String: Any]] = []
        let traceURL = FileManager.default.temporaryDirectory.appendingPathComponent("object-move-scroll.json")
        func record(_ stage: String, _ sample: PopupSample) {
            let rect = sample.viewport
            let lower = rect.maxY - 35, upper = max(rect.minY + 35, rect.maxY - 300)
            events.append([
                "stage": stage, "time": Date().timeIntervalSinceReferenceDate,
                "viewport": String(describing: rect), "menu": String(describing: sample.frame),
                "clip": String(describing: sample.clipFrame), "depth": sample.depth,
                "scrollbars": sample.scrollBarFrames.map { String(describing: $0) },
                "proposed_drag": ["x": rect.midX, "lower_y": lower, "upper_y": upper],
                "rows": sample.rows.map { ["id": $0.id, "label": $0.label, "enabled": $0.enabled,
                    "frame": String(describing: $0.frame), "relative_y": $0.frame.minY - rect.minY] as [String: Any] },
                "visible_keys": sample.visible.map(\.key)
            ])
            if let data = try? JSONSerialization.data(withJSONObject: events, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: traceURL, options: .atomic)
            }
            print("OBJECT-MOVE-SCROLL \(stage) t=\(Date().timeIntervalSinceReferenceDate - began) visible=\(sample.visible.map(\.key))")
        }
        func capture(_ sample: PopupSample, _ name: String) {
            try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                       atomically: true, encoding: .utf8)
            recordPopupGeometry(sample, name: name, app: app)
        }
        func changed(_ before: PopupSample, _ after: PopupSample) -> Bool {
            if before.visible.map(\.key) != after.visible.map(\.key) { return true }
            return before.visible.contains { row in
                guard let next = after.visible.first(where: { $0.key == row.key }) else { return false }
                return abs((next.frame.minY - after.viewport.minY) - (row.frame.minY - before.viewport.minY)) > 2
            }
        }
        func fail(_ message: String) throws -> Never {
            XCTFail(message)
            throw MoveMenuDiagnosticFailure.stopped(message)
        }
        defer {
            let data = (try? JSONSerialization.data(withJSONObject: events, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            let attachment = XCTAttachment(string: String(data: data, encoding: .utf8) ?? "[]")
            attachment.name = "object-move-scroll-timeline"; attachment.lifetime = .keepAlways; add(attachment)
        }
        var sample = try waitForPopup(root, app: app)
        var noProgress = 0
        for attempt in 0...3 {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                try fail("Move-to-plate diagnostic exceeded its90-second navigation bound")
            }
            record("before-\(attempt)", sample)
            if sample.visible.contains(where: { $0.label == "Move to plate" && $0.enabled }) {
                capture(sample, "object-move-target-fully-visible")
                // First hold the scrolled root itself through several reports;
                // opening a submenu must not mask a delayed parent rollback.
                let rootHeld = try holdSampledPopup(root, id: "object-root-after-scroll", app: app,
                                                   requiredLabels: ["Move to plate"], minimumRows: 2)
                let target = app.buttons.matching(NSPredicate(format: "label == %@", "Move to plate"))
                    .allElementsBoundByIndex.filter { $0.exists && $0.isEnabled && $0.isHittable }
                guard target.count == 1 else { try fail("Move to plate must be one real visible submenu entry") }
                target[0].tap() // Open the submenu only; never select a destination.
                return rootHeld
            }
            guard attempt < 3 else { try fail("Move to plate remained outside its popup after3 diagnostic drags") }
            guard sample.hasScrollBar, sample.viewport.height > 100 else {
                capture(sample, "object-move-invalid-scroll-owner")
                try fail("Move-to-plate needs a measured overflowing root popup")
            }
            capture(sample, "object-move-before-drag-\(attempt + 1)")
            // Preserve the existing gesture for this experiment. Both endpoints
            // come from the current root popup, not a cached collection index.
            let known = sample.rows.first { $0.label == "Move to plate" }
            let up = known.map { $0.frame.minY >= sample.viewport.minY } ?? true
            let before = sample
            popupDrag(before, app: app, up: up)
            guard let immediate = try popupSample(root, app: app) else { try fail("Root popup vanished after drag") }
            record("after-drag-\(attempt + 1)", immediate)
            capture(immediate, "object-move-after-drag-\(attempt + 1)")
            guard let observed = try popupSample(root, app: app) else { try fail("Root popup vanished during capture") }
            record("after-capture-\(attempt + 1)", observed)
            if changed(before, immediate) && !changed(before, observed) {
                try fail("Observed scroll progress then rollback between post-drag and post-capture snapshots")
            }
            noProgress = changed(before, observed) ? 0 : noProgress + 1
            guard noProgress < 2 else { try fail("Two diagnostic drags produced no settled root-menu progress") }
            sample = observed
        }
        try fail("Move-to-plate navigation ended without a visible target")
    }

    private enum NestedMenuCase {
        case objectTools, objectMirror, objectMove, plateActions, plateMove
    }

    private func qualifyNestedMenu(_ menu: NestedMenuCase, reports: Bool = true) throws {
        let app = try additionalDropdownLaunch(["STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"], ready: "plate.add")
        defer { app.terminate() }
        let objectRowID = assertSingleCubeScene(in: app)
        XCTAssertTrue(objectRowID.hasPrefix("project.object."))
        let objectID = String(objectRowID.dropFirst("project.object.".count))
        XCTAssertFalse(objectID.isEmpty)
        additionalDropdownTap("plate.add", app) // Isolated local setup only.
        let firstPlate = element("plate.chip.1", app), secondPlate = element("plate.chip.2", app)
        XCTAssertTrue(secondPlate.waitForExistence(timeout: 20))
        XCTAssertTrue(firstPlate.exists && firstPlate.isEnabled && firstPlate.isHittable)
        firstPlate.tap() // Normal primary action returns to the cube's plate.
        let current = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: firstPlate)
        XCTAssertEqual(XCTWaiter.wait(for: [current], timeout: 15), .completed)
        _ = assertSingleCubeScene(in: app, expectedObjectID: objectRowID)
        let firstPlateLabel = firstPlate.label, secondPlateLabel = secondPlate.label
        XCTAssertTrue(firstPlateLabel.contains("1 objects"), "The cube must still belong to plate 1")
        XCTAssertTrue(secondPlateLabel.contains("empty"), "The added fixture plate must be empty")
        if reports {
            try additionalDropdownStartReports(app)
            additionalDropdownTap("workspace.prepare", app)
        }
        // The quiet comparator uses the same synthetic fixture but never opens
        // Device until this observation window has ended. No new fixture hook.
        let observationStart = Date().timeIntervalSinceReferenceDate
        let objectRoot = PopupEvidence.labels(["Rename…", "Clone", "Delete", "Tools", "Mirror", "Move to plate"])
        let plateRoot = PopupEvidence.labels(["Customize plate…", "Rename plate…", "Lock plate", "Move plate to"])
        XCTAssertNil(try popupSample(objectRoot, app: app))
        XCTAssertNil(try popupSample(plateRoot, app: app))

        let id: String, exactChoices: [String], parent: PopupEvidence
        var scrolledRootHold: AdditionalDropdownInterval?
        switch menu {
        case .objectTools, .objectMirror, .objectMove:
            let sidebar = app.scrollViews["sidebar"]
            XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
            let objectMenuID = "object.menu." + objectID
            _ = revealContainedControl(objectMenuID, in: app, container: sidebar)
            additionalDropdownTap(objectMenuID, app)
            parent = objectRoot
            switch menu {
            case .objectTools:
                id = "object-tools"; exactChoices = ["Center on plate", "Split", "Simplify"]
                tapMenu("Tools", app, context: objectRoot)
            case .objectMirror:
                id = "object-mirror"; exactChoices = ["Along X axis", "Along Y axis", "Along Z axis"]
                tapMenu("Mirror", app, context: objectRoot)
            case .objectMove:
                id = "object-move-to-plate"; exactChoices = ["Plate 1", "Plate 2"]
                scrolledRootHold = try tapMoveToPlateWithScrollEvidence(objectRoot, app: app)
            default:
                XCTFail("Unexpected object menu case"); return
            }
        case .plateActions:
            parent = plateRoot; id = "plate-actions"
            exactChoices = ["Customize plate…", "Rename plate…", "Lock plate"]
            XCTAssertTrue(firstPlate.isHittable)
            firstPlate.press(forDuration: 1.2)
        case .plateMove:
            parent = plateRoot; id = "plate-move-position"; exactChoices = ["Position 2"]
            XCTAssertTrue(firstPlate.isHittable)
            firstPlate.press(forDuration: 1.2)
            tapMenu("Move plate to", app, context: plateRoot)
        }
        let evidence = PopupEvidence.labels(exactChoices)
        let held = try holdSampledPopup(evidence, id: id, app: app,
                                       requiredLabels: exactChoices, minimumRows: exactChoices.count)
        stop("nested-object-plate-" + id, app)
        try dismissPopup(evidence, app: app, alsoAvoid: [parent])
        try dismissPopup(parent, app: app)
        XCTAssertTrue(firstPlate.isSelected)
        XCTAssertEqual(firstPlate.label, firstPlateLabel, "No tool, lock, rename, or object move may occur")
        XCTAssertEqual(secondPlate.label, secondPlateLabel)
        _ = assertSingleCubeScene(in: app, expectedObjectID: objectRowID)
        let observationEnd = Date().timeIntervalSinceReferenceDate
        additionalDropdownTap("workspace.device", app)
        if reports {
            try additionalDropdownCheckOverlap([scrolledRootHold, held].compactMap { $0 }, app: app)
        } else {
            let evidence = try additionalDropdownEvidence(app)
            let times = try XCTUnwrap(evidence["report_times"] as? [NSNumber]).map(\.doubleValue)
            XCTAssertFalse(times.contains { $0 >= observationStart && $0 <= observationEnd },
                           "Quiet comparator must have no reports during menu observation")
            let receipt = XCTAttachment(string: String(data: try JSONSerialization.data(withJSONObject: [
                "start": observationStart, "end": observationEnd, "evidence": evidence
            ], options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)!)
            receipt.name = "object-move-quiet-report-window"; receipt.lifetime = .keepAlways; add(receipt)
        }
    }
}

// Overnight layout and input verification, isolated simulator fixtures only.
@MainActor extension StudioUXSurfaceTourUITests {
    func testOvernightLargestHotendsAndSlotEditorCapture() throws {
        let app = try overnightLargestDeviceLaunch()
        let workspace = app.scrollViews["device.workspace"]

        try overnightDeviceTap("device.tab.hotends", app)
        XCTAssertTrue(overnightDeviceElement("hotends.page", app).waitForExistence(timeout: 15))
        try overnightDeviceCapture("overnight-largest-hotends-top", app)
        let readAll = overnightDeviceElement("hotends.rack.readAll", app)
        try overnightDeviceReveal(readAll, in: workspace, app: app)
        try overnightDeviceCapture("overnight-largest-hotends-rack", app)
        // Read All is observed only. It moves hardware in the real product.
        for row in ["R", "6"] {
            try overnightDeviceReveal(overnightDeviceElement("hotends.info.row." + row, app),
                                      in: workspace, app: app)
            try overnightDeviceCapture("overnight-largest-hotends-info-" + row, app)
        }

        try overnightDeviceTap("device.tab.status", app)
        let slot = overnightDeviceElement("device.filaments.slot.A3", app)
        try overnightDeviceReveal(slot, in: workspace, app: app)
        try overnightDeviceTap("device.filaments.slot.A3", app) // One tap opens the sheet.
        XCTAssertTrue(overnightDeviceElement("filament.slot.sheet", app).waitForExistence(timeout: 15))
        try overnightDeviceCapture("overnight-largest-slot-editor-top", app)
        let slotScroll = try overnightDeviceSheetScroller(app)
        try overnightDeviceReveal(overnightDeviceElement("filament.slot.flowProfile", app),
                                  in: slotScroll, app: app)
        try overnightDeviceCapture("overnight-largest-slot-flow-profile", app)
        // Load belongs to the pinned footer, outside the sheet's scroll view.
        let load = overnightDeviceElement("filament.slot.load", app)
        XCTAssertTrue(load.waitForExistence(timeout: 10))
        XCTAssertTrue(app.frame.contains(load.frame), "The pinned Load action is visible without scrolling")
        try overnightDeviceCapture("overnight-largest-slot-actions", app)
        // Inspecting Load does not invoke it. No draft field was edited.
        try overnightDeviceTap("filament.slot.close", app)
        XCTAssertTrue(overnightDeviceElement("filament.slot.sheet", app).waitForNonExistence(timeout: 10))
    }

    func testOvernightLargestAMSSettingsAndCalibrationCapture() throws {
        let app = try overnightLargestDeviceLaunch()
        let workspace = app.scrollViews["device.workspace"]
        let settings = overnightDeviceElement("device.filaments.amsSettings", app)
        try overnightDeviceReveal(settings, in: workspace, app: app)
        try overnightDeviceTap("device.filaments.amsSettings", app)
        XCTAssertTrue(overnightDeviceElement("ams.settings.close", app).waitForExistence(timeout: 15))
        try overnightDeviceCapture("overnight-largest-ams-settings-top", app)
        let amsScroll = try overnightDeviceSheetScroller(app)
        let group = overnightDeviceElement("ams.settings.group.0.1", app)
        try overnightDeviceReveal(group, in: amsScroll, app: app)
        XCTAssertTrue(group.exists, "The fixture reports a right-nozzle backup group")
        XCTAssertEqual(group.label, "Group 1")
        XCTAssertEqual(group.value as? String, "A1, A2, PLA Matte")
        // The group combines its children; the screenshot verifies chip wrapping.
        try overnightDeviceCapture("overnight-largest-ams-backup-group", app)
        try overnightDeviceTap("ams.settings.close", app)
        XCTAssertTrue(overnightDeviceElement("ams.settings.close", app).waitForNonExistence(timeout: 10))

        try overnightDeviceTap("device.more", app)
        try overnightDeviceTap("device.calibration.open", app)
        XCTAssertTrue(overnightDeviceElement("calibration.sheet", app).waitForExistence(timeout: 15))
        try overnightDeviceCapture("overnight-largest-calibration-top", app)
        let calibrationScroll = try overnightDeviceSheetScroller(app)
        let rightHistory = overnightDeviceElement("calibration.history.extruder.0", app)
        try overnightDeviceReveal(rightHistory, in: calibrationScroll, app: app)
        try overnightDeviceTap("calibration.history.extruder.0", app) // Local history filter only.
        let filters = overnightDeviceElement("calibration.history.filters", app)
        try overnightDeviceReveal(filters, in: calibrationScroll, app: app)
        let diameter = overnightDeviceElement("calibration.history.diameter", app)
        let refresh = overnightDeviceElement("calibration.history.refresh", app)
        XCTAssertEqual(diameter.label, "Nozzle diameter")
        XCTAssertEqual(diameter.value as? String, "0.4 mm")
        XCTAssertFalse(diameter.frame.isEmpty)
        XCTAssertFalse(refresh.frame.isEmpty)
        XCTAssertLessThanOrEqual(diameter.frame.maxY, refresh.frame.minY + 1,
                                 "Refresh belongs below the full nozzle filter at largest text")
        for element in [diameter, refresh] {
            XCTAssertGreaterThanOrEqual(element.frame.minX, filters.frame.minX - 1)
            XCTAssertLessThanOrEqual(element.frame.maxX, filters.frame.maxX + 1)
        }
        try overnightDeviceCapture("overnight-largest-calibration-filters", app)
        // Refresh is observed only. Use the stable fixture identity, not row order.
        let edit = overnightDeviceElement("calibration.history.edit.0-1-0", app)
        XCTAssertTrue(edit.waitForExistence(timeout: 20), "Automatic fixture history read must finish")
        let historyRow = overnightDeviceElement("calibration.history.row.0-1-0", app)
        try overnightDeviceReveal(historyRow, in: calibrationScroll, app: app)
        let title = historyRow.staticTexts["PLA Basic HF test"]
        let factor = overnightDeviceElement("calibration.history.k.0-1-0", app)
        let delete = overnightDeviceElement("calibration.history.delete.0-1-0", app)
        XCTAssertTrue(title.exists)
        XCTAssertEqual(factor.label, "K 0.018")
        for element in [title, factor, edit, delete] {
            XCTAssertFalse(element.frame.isEmpty)
            XCTAssertGreaterThanOrEqual(element.frame.minX, historyRow.frame.minX - 1)
            XCTAssertLessThanOrEqual(element.frame.maxX, historyRow.frame.maxX + 1)
        }
        XCTAssertLessThanOrEqual(title.frame.maxY, factor.frame.minY + 1)
        XCTAssertLessThanOrEqual(factor.frame.maxY, edit.frame.minY + 1,
                                 "History actions must not squeeze the K value into a narrow column")
        XCTAssertLessThanOrEqual(edit.frame.maxX, delete.frame.minX + 1)
        try overnightDeviceCapture("overnight-largest-calibration-history", app)
        try overnightDeviceTap(edit.identifier, app)
        XCTAssertTrue(overnightDeviceElement("calibration.edit.sheet", app).waitForExistence(timeout: 10))
        try overnightDeviceCapture("overnight-largest-calibration-edit-top", app)
        let editScroll = try overnightDeviceSheetScroller(app)
        try overnightDeviceReveal(overnightDeviceElement("calibration.edit.k", app),
                                  in: editScroll, app: app)
        try overnightDeviceCapture("overnight-largest-calibration-edit-factor", app)
        try overnightDeviceTap("calibration.edit.cancel", app)
        XCTAssertTrue(overnightDeviceElement("calibration.edit.sheet", app).waitForNonExistence(timeout: 10))
        try overnightDeviceTap("calibration.close", app)
        XCTAssertTrue(overnightDeviceElement("calibration.sheet", app).waitForNonExistence(timeout: 10))
    }

    func testOvernightLargestStorageDetailAndReviewCapture() throws {
        let app = try overnightLargestDeviceLaunch()
        try overnightDeviceTap("device.tab.storage", app)
        let workspace = app.scrollViews["device.workspace"]
        let file = overnightDeviceElement("storage.item.Benchy.gcode.3mf", app)
        XCTAssertTrue(file.waitForExistence(timeout: 20), "The in-memory USB list must load")
        try overnightDeviceReveal(file, in: workspace, app: app)
        XCTAssertTrue(file.label.contains("Benchy.gcode.3mf"))
        let storagePage = overnightDeviceElement("storage.page", app)
        XCTAssertGreaterThan(storagePage.frame.width, 0)
        XCTAssertGreaterThanOrEqual(file.frame.width, storagePage.frame.width - 4,
                                    "Largest text uses a full-width file row")
        try overnightDeviceCapture("overnight-largest-storage-grid", app)
        try overnightDeviceTap("storage.item.Benchy.gcode.3mf", app)
        let plate = overnightDeviceElement("storage.detail.plate.2", app)
        XCTAssertTrue(plate.waitForExistence(timeout: 30), "Automatic fixture download must expose both plates")
        try overnightDeviceCapture("overnight-largest-storage-detail-top", app)
        let detailScroll = try overnightDeviceSheetScroller(app)
        try overnightDeviceReveal(plate, in: detailScroll, app: app)
        try overnightDeviceTap("storage.detail.plate.2", app) // Local plate selection only.
        try overnightDeviceReveal(overnightDeviceElement("storage.detail.info", app),
                                  in: detailScroll, app: app)
        try overnightDeviceCapture("overnight-largest-storage-detail-facts", app)
        // The full facts container may exceed the viewport. Check each small row.
        for label in ["Modified", "Location"] {
            let id = "storage.detail.fact." + label
            let row = overnightDeviceElement(id, app)
            try overnightDeviceReveal(row, in: detailScroll, app: app)
            let name = overnightDeviceElement(id + ".label", app)
            let value = overnightDeviceElement(id + ".value", app)
            // Capture before assertions so a failed row remains visually reviewable.
            try overnightDeviceCapture("overnight-largest-storage-detail-" + label.lowercased(), app)
            let geometry = XCTAttachment(string: "label=\(name.frame)\nselectableValue=\(value.frame)\nrow=\(row.frame)")
            geometry.name = "storage-fact-" + label.lowercased() + "-geometry"
            geometry.lifetime = .keepAlways
            add(geometry)
            XCTAssertEqual(name.label, label)
            XCTAssertFalse(name.frame.isEmpty)
            XCTAssertFalse(value.frame.isEmpty)
            // Selectable Text exposes padded AX bounds: E1 showed overlapping
            // rectangles while the glyphs had clear spacing. Check stacked,
            // leading-aligned semantic bands here; the capture checks glyph spacing.
            XCTAssertGreaterThan(value.frame.midY, name.frame.maxY,
                                 "The value must occupy a text band below its label")
            XCTAssertLessThanOrEqual(value.frame.minX, name.frame.minX + 1,
                                     "The value stays in the label's leading column")
            XCTAssertGreaterThan(value.frame.maxX, name.frame.minX)
            let displayedValue = value.label.isEmpty ? (value.value as? String ?? "") : value.label
            XCTAssertFalse(displayedValue.isEmpty)
            XCTAssertNotEqual(displayedValue, "Not reported")
            if label == "Location" { XCTAssertEqual(displayedValue, "USB stick") }
        }
        let review = overnightDeviceElement("storage.detail.print", app)
        try overnightDeviceReveal(review, in: detailScroll, app: app)
        try overnightDeviceCapture("overnight-largest-storage-detail-actions", app)
        // This ID opens the review sheet. storage.print.confirm is never tapped.
        try overnightDeviceTap("storage.detail.print", app)
        XCTAssertTrue(overnightDeviceElement("storage.print.review", app).waitForExistence(timeout: 15))
        let confirm = overnightDeviceElement("storage.print.confirm", app)
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        XCTAssertFalse(confirm.isEnabled, "The fixture still needs a reviewed hotend assignment")
        try overnightDeviceCapture("overnight-largest-storage-review-top", app)
        let reviewScroll = try overnightDeviceSheetScroller(app)
        try overnightDeviceReveal(overnightDeviceElement("storage.print.hotends.query", app),
                                  in: reviewScroll, app: app)
        try overnightDeviceCapture("overnight-largest-storage-review-hotends", app)
        try overnightDeviceTap("storage.print.cancel", app)
        XCTAssertTrue(overnightDeviceElement("storage.print.review", app).waitForNonExistence(timeout: 10))
        XCTAssertFalse(overnightDeviceElement("storage.detail.job", app).exists,
                       "Review and cancel must not create a print job")
        try overnightDeviceTap("storage.detail.close", app)
        XCTAssertTrue(overnightDeviceElement("storage.detail.close", app).waitForNonExistence(timeout: 10))
    }

    // MARK: Isolated capture helpers

    private func overnightLargestDeviceLaunch() throws -> XCUIApplication {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator-only navigation capture; never run on a physical iPad.")
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1",
                          "Use the isolated visual capture runner")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = "filament"
        app.launchEnvironment["STUDIO_UI_TEST_APPEARANCE"] = "Light"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        addTeardownBlock { @MainActor in app.terminate() }
        XCTAssertTrue(app.buttons["workspace.device"].waitForExistence(timeout: 120))
        try overnightDeviceTap("workspace.device", app)
        XCTAssertTrue(overnightDeviceElement("device.fixture.notice", app).waitForExistence(timeout: 15))
        XCTAssertTrue(overnightDeviceElement("device.fixture.notice", app).label.contains("no printer connection"))
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        return app
        #endif
    }

    private func overnightDeviceElement(_ id: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func overnightDeviceTap(_ id: String, _ app: XCUIApplication) throws {
        let navigation: Set<String> = [
            "workspace.device", "device.tab.hotends", "device.tab.status", "device.tab.storage",
            "device.filaments.slot.A3", "filament.slot.close", "device.filaments.amsSettings", "ams.settings.close",
            "device.more", "device.calibration.open", "calibration.history.extruder.0",
            "calibration.edit.cancel", "calibration.close", "storage.item.Benchy.gcode.3mf",
            "storage.detail.plate.2", "storage.detail.print", "storage.print.cancel", "storage.detail.close"
        ]
        _ = try XCTUnwrap(navigation.contains(id) || id.hasPrefix("calibration.history.edit.") ? id : nil,
                          "Only reviewed navigation actions may be tapped: " + id)
        let target = overnightDeviceElement(id, app)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                                              object: target)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed, id)
        target.tap()
    }

    private func overnightDeviceSheetScroller(_ app: XCUIApplication) throws -> XCUIElement {
        let available = { () -> XCUIElement? in
            let candidates = app.collectionViews.allElementsBoundByIndex + app.scrollViews.allElementsBoundByIndex
            return candidates.first { $0.exists && $0.identifier != "device.workspace" && $0.isHittable }
        }
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in available() != nil }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, "Presented sheet must expose a scroll container")
        return try XCTUnwrap(available(), "Do not scroll the workspace behind a sheet")
    }

    private func overnightDeviceReveal(_ target: XCUIElement, in scroller: XCUIElement,
                                       app: XCUIApplication) throws {
        XCTAssertTrue(scroller.waitForExistence(timeout: 10))
        for _ in 0..<14 {
            let viewport = scroller.frame.intersection(app.frame).insetBy(dx: 0, dy: 8)
            if target.exists {
                let frame = target.frame
                let fitsVertically = frame.height <= viewport.height
                let readable = fitsVertically
                    ? frame.minY >= viewport.minY && frame.maxY <= viewport.maxY
                    : frame.minY >= viewport.minY && frame.minY < viewport.maxY - 44
                if readable && (target.isHittable || !target.isEnabled) { return }
                if frame.minY < viewport.minY { scroller.swipeDown(velocity: .slow) }
                else { scroller.swipeUp(velocity: .slow) }
            } else {
                scroller.swipeUp(velocity: .slow)
            }
        }
        try overnightDeviceCapture("overnight-largest-unreachable-" + target.identifier, app)
        XCTFail("Could not bring the expected content into view: " + target.identifier)
    }

    private func overnightDeviceCapture(_ name: String, _ app: XCUIApplication) throws {
        XCTAssertTrue(app.exists)
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        Thread.sleep(forTimeInterval: 1) // Match the existing tour's settled capture interval.
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-tree"
        tree.lifetime = .keepAlways
        add(tree)
        try (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                atomically: true, encoding: .utf8)
        Thread.sleep(forTimeInterval: 3) // Existing capture runner watches this marker.
    }
}

// Production-menu and native picker cancellation audit, simulator only.
@MainActor extension StudioUXSurfaceTourUITests {
    func testProjectLifecyclePopupsAndNativePickersCancelWithoutReplacingOrSaving() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator project-navigation capture only.")
        #else
        let deadline = ProcessInfo.processInfo.systemUptime + 360
        let app = try workspaceGapLaunch()
        var issues: [String] = []
        let objectID = assertSingleCubeScene(in: app)
        let title = app.buttons["document.actions"].label
        let root = PopupEvidence.labels(["New project", "Open project…", "Save project copy…"])

        // A fresh opened STL has no pending edit. Open reaches the production
        // importer without accepting any destructive unsaved-change action.
        tap("document.actions", app)
        _ = try waitForPopup(root, app: app)
        workspaceGapCapture("lifecycle-01-project-menu", app)
        try workspaceGapInspectPopup(root, app: app, required: ["New project", "Open project…"], issues: &issues)
        tapMenu("Open project…", app, context: root)
        try workspaceGapCancelFiles("lifecycle-02-open-picker", app: app, deadline: deadline, issues: &issues)
        _ = assertSingleCubeScene(in: app, expectedObjectID: objectID)

        // Source-backed one-tap setup: copies the existing Generic PLA slot.
        // This is a reversible local project edit, not a printer or Files action.
        _ = revealContainedControl("profiles.filament.add.open", in: app, container: app.scrollViews["sidebar"])
        tap("profiles.filament.add.open", app)
        try workspaceGapWait("The local second filament slot is committed", app: app, deadline: deadline) {
            app.inspectorButton("profiles.filament.open.2").exists && app.buttons["slice.plate"].isEnabled
        }
        let undo = app.buttons["document.undo"].label
        let redoEnabled = app.buttons["document.redo"].isEnabled
        tap("document.actions", app); tapMenu("New project", app, context: root)
        try workspaceGapWait("New project must ask about the actual unsaved edit", app: app, deadline: deadline) {
            app.buttons["Save a copy first"].exists && app.buttons["Discard changes"].exists
        }
        workspaceGapCapture("lifecycle-03-new-unsaved-confirmation", app)
        workspaceGapInspectControl(app.buttons["Save a copy first"], app: app, issues: &issues)
        workspaceGapInspectControl(app.buttons["Discard changes"], app: app, issues: &issues)
        // iPad confirmation popovers may omit their Cancel row. Tapping outside
        // the identified popup is the native cancellation path in that case.
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists && cancel.isHittable { cancel.tap() }
        else { try workspaceGapDismissNewConfirmation(app) }
        try workspaceGapWait("Cancelling New retains the current project", app: app, deadline: deadline) {
            !app.buttons["Save a copy first"].exists && app.buttons["selection.more"].exists
        }
        workspaceGapCapture("lifecycle-04-new-cancelled", app)
        _ = assertSingleCubeScene(in: app, expectedObjectID: objectID)
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").exists)

        tap("document.actions", app); tapMenu("Save project copy…", app, context: root)
        try workspaceGapCancelFiles("lifecycle-05-save-copy-picker", app: app, deadline: deadline, issues: &issues)
        _ = assertSingleCubeScene(in: app, expectedObjectID: objectID)

        // Also protect the deferred-New path: preparing a copy and cancelling
        // its native picker must never continue into a new empty project.
        tap("document.actions", app); tapMenu("New project", app, context: root)
        try workspaceGapWait("The unsaved guard still applies", app: app, deadline: deadline) { app.buttons["Save a copy first"].exists }
        XCTAssertTrue(app.buttons["Save a copy first"].isHittable)
        app.buttons["Save a copy first"].tap()
        try workspaceGapCancelFiles("lifecycle-06-save-first-picker", app: app, deadline: deadline, issues: &issues)
        workspaceGapCapture("lifecycle-07-original-project-retained", app)
        _ = assertSingleCubeScene(in: app, expectedObjectID: objectID)
        XCTAssertEqual(app.buttons["document.actions"].label, title)
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").exists, "The local unsaved setup remains intact")
        XCTAssertEqual(app.buttons["document.undo"].label, undo, "Cancellation does not add an engine edit")
        XCTAssertEqual(app.buttons["document.redo"].isEnabled, redoEnabled)
        XCTAssertFalse(app.staticTexts["Exported to Files"].exists, "No copy was saved")
        XCTAssertTrue(issues.isEmpty, issues.joined(separator: "\n"))
        #endif
    }

    func testPreviewMarkerMenusAndCustomGcodeDraftCancelWithoutAddingMarker() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator layer-marker navigation capture only.")
        #else
        let deadline = ProcessInfo.processInfo.systemUptime + 420
        let app = try workspaceGapLaunch()
        var issues: [String] = []
        let objectID = assertSingleCubeScene(in: app)
        // A second actual project slot exposes Change filament. The cube keeps
        // its original filament; no synthetic marker or preview is injected.
        _ = revealContainedControl("profiles.filament.add.open", in: app, container: app.scrollViews["sidebar"])
        tap("profiles.filament.add.open", app)
        try workspaceGapWait("The second local PLA slot is ready", app: app, deadline: deadline) {
            app.inspectorButton("profiles.filament.open.2").exists && app.buttons["slice.plate"].isEnabled
        }
        let undo = app.buttons["document.undo"].label
        let redoEnabled = app.buttons["document.redo"].isEnabled
        tap("slice.plate", app)
        try workspaceGapWait("The real cube has an interactive local slice", app: app, deadline: deadline, timeout: 180) {
            app.sliders["preview.layer"].exists && app.sliders["preview.layer"].isEnabled && app.buttons["preview.layer.marker"].exists
        }
        let layer = try XCTUnwrap(app.sliders["preview.layer"].value as? String)
        let marker = app.buttons["preview.layer.marker"]
        XCTAssertEqual(marker.label, "Add a layer marker")
        let markerMenu = PopupEvidence.labels(["Add pause", "Change filament", "Add custom G-code…"])
        tap("preview.layer.marker", app)
        _ = try waitForPopup(markerMenu, app: app)
        workspaceGapCapture("markers-01-layer-marker-menu", app)
        try workspaceGapInspectPopup(markerMenu, app: app, required: ["Add pause", "Change filament", "Add custom G-code…"], issues: &issues)
        tapMenu("Change filament", app, context: markerMenu)
        let filamentMenu = PopupEvidence.labels(["Filament 1", "Filament 2"])
        _ = try waitForPopup(filamentMenu, app: app)
        workspaceGapCapture("markers-02-change-filament-submenu", app)
        try workspaceGapInspectPopup(filamentMenu, app: app, required: ["Filament 1", "Filament 2"], issues: &issues)
        // Do not tap a filament choice: those entries commit markers immediately.
        try dismissPopup(filamentMenu, app: app, alsoAvoid: [markerMenu])
        try dismissPopup(markerMenu, app: app)
        XCTAssertEqual(marker.label, "Add a layer marker")

        tap("preview.layer.marker", app)
        tapMenu("Add custom G-code…", app, context: markerMenu)
        try workspaceGapWait("The real custom G-code editor opens", app: app, deadline: deadline) {
            app.navigationBars["Custom G-code"].exists && self.element("preview.layer.gcode", app).exists
        }
        let host = element("preview.layer.gcode", app)
        let editor = host.elementType == .textView ? host : host.textViews.firstMatch
        XCTAssertTrue(editor.exists, "Resolve the native text view inside TextEditor")
        let navigation = app.navigationBars["Custom G-code"]
        workspaceGapCapture("markers-03-custom-gcode-empty", app)
        workspaceGapInspectControl(navigation.buttons["Cancel"], app: app, issues: &issues)
        workspaceGapInspectControl(navigation.buttons["Add"], app: app, issues: &issues)
        XCTAssertFalse(navigation.buttons["Add"].isEnabled)
        editor.tap(); editor.typeText("; UI audit draft - cancel without adding a marker\n")
        try workspaceGapWait("A comment-only draft is visible", app: app, deadline: deadline) {
            (editor.value as? String ?? "").contains("UI audit draft") && navigation.buttons["Add"].isEnabled
        }
        workspaceGapCapture("markers-04-custom-gcode-keyboard-draft", app)
        workspaceGapInspectControl(navigation.buttons["Cancel"], app: app, issues: &issues)
        workspaceGapInspectControl(navigation.buttons["Add"], app: app, issues: &issues)
        XCTAssertTrue(navigation.buttons["Cancel"].isHittable)
        navigation.buttons["Cancel"].tap() // Never tap Add or Save.
        try workspaceGapWait("Cancel returns to the same Preview", app: app, deadline: deadline) {
            !app.navigationBars["Custom G-code"].exists && marker.exists
        }
        XCTAssertEqual(marker.label, "Add a layer marker")
        XCTAssertEqual(app.sliders["preview.layer"].value as? String, layer)

        // Reopening proves the cancelled text was not retained or committed.
        tap("preview.layer.marker", app)
        tapMenu("Add custom G-code…", app, context: markerMenu)
        try workspaceGapWait("The editor reopens empty", app: app, deadline: deadline) {
            app.navigationBars["Custom G-code"].exists && !app.navigationBars["Custom G-code"].buttons["Add"].isEnabled
        }
        workspaceGapCapture("markers-05-reopened-empty-editor", app)
        XCTAssertFalse((element("preview.layer.gcode", app).value as? String ?? "").contains("UI audit draft"))
        app.navigationBars["Custom G-code"].buttons["Cancel"].tap()
        try workspaceGapWait("The empty editor closes", app: app, deadline: deadline) { !app.navigationBars["Custom G-code"].exists }
        XCTAssertEqual(marker.label, "Add a layer marker")
        XCTAssertEqual(app.sliders["preview.layer"].value as? String, layer)
        workspaceGapCapture("markers-06-unchanged-preview", app)
        tap("workspace.prepare", app)
        _ = assertSingleCubeScene(in: app, expectedObjectID: objectID)
        XCTAssertEqual(app.buttons["document.undo"].label, undo, "No marker command entered engine history")
        XCTAssertEqual(app.buttons["document.redo"].isEnabled, redoEnabled)
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").exists)
        XCTAssertTrue(issues.isEmpty, issues.joined(separator: "\n"))
        #endif
    }

    // Capture-specific launcher resets all connection fixtures explicitly.
    private func workspaceGapLaunch() throws -> XCUIApplication {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1", "Use the isolated capture runner")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = [
            "STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube",
            "STUDIO_UI_TEST_DEVICE_FIXTURE": "",
            "STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "",
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0",
            "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected",
            "STUDIO_UI_TEST_APPEARANCE": "Light"
        ]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch(); addTeardownBlock { @MainActor in app.terminate() }
        let readyDeadline = ProcessInfo.processInfo.systemUptime + 120
        try workspaceGapWait("The local cube finishes opening before project actions", app: app,
                             deadline: readyDeadline, timeout: 120) {
            let document = app.buttons["document.actions"]
            let slice = app.buttons["slice.plate"]
            return app.buttons["selection.more"].exists && document.exists && document.isEnabled
                && (document.value as? String ?? "").hasPrefix("UI test cube")
                && slice.exists && slice.isEnabled
        }
        XCTAssertTrue(app.frame.width > app.frame.height)
        return app
    }

    private func workspaceGapWait(_ message: String, app: XCUIApplication, deadline: TimeInterval,
                                  timeout: TimeInterval = 20, _ condition: @escaping () -> Bool) throws {
        let remaining = min(timeout, deadline - ProcessInfo.processInfo.systemUptime)
        let result: XCTWaiter.Result = remaining > 0
            ? XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)], timeout: remaining)
            : .timedOut
        if result != .completed {
            workspaceGapCapture("workspace-gap-prerequisite-failure", app)
            XCTFail(message + (remaining <= 0 ? " (journey deadline reached)" : ""))
            throw NSError(domain: "StudioWorkspaceGapCapture", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func workspaceGapCapture(_ name: String, _ app: XCUIApplication) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name; image.lifetime = .keepAlways; add(image)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-tree"; tree.lifetime = .keepAlways; add(tree)
        try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
        sleep(3)
    }

    private func workspaceGapDismissNewConfirmation(_ app: XCUIApplication) throws {
        // E2's native confirmation is Popover > Sheet, not a collection menu.
        // Only its system dismissal region receives the single outside tap.
        let popup = app.popovers.containing(.button, identifier: "Discard changes").firstMatch
        let region = app.otherElements["PopoverDismissRegion"].firstMatch
        XCTAssertTrue(popup.waitForExistence(timeout: 5))
        XCTAssertTrue(popup.buttons["Save a copy first"].exists)
        XCTAssertTrue(popup.buttons["Discard changes"].exists)
        XCTAssertTrue(region.exists)
        let area = region.frame.intersection(app.frame).insetBy(dx: 24, dy: 60)
        XCTAssertFalse(area.isNull || area.isEmpty)
        let excluded = popup.frame.insetBy(dx: -12, dy: -12)
        let candidates = [CGPoint(x: area.minX, y: area.minY), CGPoint(x: area.maxX, y: area.minY),
                          CGPoint(x: area.minX, y: area.maxY), CGPoint(x: area.maxX, y: area.maxY)]
        let point = try XCTUnwrap(candidates.first { !excluded.contains($0) },
                                 "A verified point outside the New confirmation is required")
        let frame = region.frame
        XCTAssertTrue(frame.contains(point))
        region.coordinate(withNormalizedOffset: CGVector(dx: (point.x - frame.minX) / frame.width,
                                                         dy: (point.y - frame.minY) / frame.height)).tap()
    }

    private func workspaceGapCancelFiles(_ name: String, app: XCUIApplication, deadline: TimeInterval,
                                         issues: inout [String]) throws {
        let cancel = app.navigationBars.buttons["Cancel"].firstMatch
        try workspaceGapWait("The native Files picker replaces Preparing copy", app: app, deadline: deadline, timeout: 60) {
            cancel.exists && cancel.isHittable && !app.staticTexts["Preparing copy…"].exists
        }
        workspaceGapCapture(name, app) // Pixels precede the layout checks.
        workspaceGapInspectControl(cancel, app: app, issues: &issues)
        // Do not navigate providers, choose a destination, edit a filename or save.
        cancel.tap()
        try workspaceGapWait("Native picker cancellation restores the cube", app: app, deadline: deadline) {
            !cancel.exists && app.buttons["selection.more"].exists && app.buttons["document.actions"].isEnabled
        }
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    private func workspaceGapInspectControl(_ control: XCUIElement, app: XCUIApplication, issues: inout [String]) {
        if !control.exists || !control.isHittable || !app.frame.insetBy(dx: -1, dy: -1).contains(control.frame) {
            issues.append("Control is not fully visible/reachable: \(control.identifier) \(control.label) \(control.frame)")
        }
    }

    private func workspaceGapInspectPopup(_ evidence: PopupEvidence, app: XCUIApplication,
                                          required: [String], issues: inout [String]) throws {
        guard let popup = try popupSample(evidence, app: app) else {
            issues.append("No identifiable visible popup after capture: \(required)"); return
        }
        for label in required {
            guard let row = popup.visible.first(where: { $0.label == label || $0.id == label }) else {
                issues.append("Popup choice not fully exposed: \(label)"); continue
            }
            if !popup.viewport.insetBy(dx: -1, dy: -1).contains(row.frame) {
                issues.append("Popup choice clipped inside its visible viewport: \(label) \(row.frame)")
            }
        }
    }
}

// DRAFT ONLY. Append this extension to Studio/UITests/StudioUXSurfaceTourUITests.swift
// after the source freeze; its existing private helpers require same-file access.
// Do not add this verification file to the test target as a separate source.
// Uses the existing bounded revealFormControl, popup-aware tapMenu, launch and
// screenshot/tree stop helpers. stop's existing capture delay is not a readiness
// condition: assertions/predicates establish each state before a capture.
import XCTest
import UIKit

@MainActor extension StudioUXSurfaceTourUITests {
    func testStructuredPrintableAreaLargestDarkCaptureAndCancel() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator visual capture only")
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1",
                         "Use the isolated visual capture runner")
        executionTimeAllowance = 240
        // launch sets a fresh UUID session, controller=0, disconnected keyboard,
        // dark appearance, and the accessibility XXXL content-size category.
        // This edits a machine point setting; it needs neither grouping nor
        // model geometry. Keep the default H2C and avoid an offscreen grouping
        // row as the startup gate at accessibility text sizes.
        let app = try launch(large: true, light: false, emptyProject: true)
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true"),
            object: app.buttons["document.actions"])
        let readyResult = XCTWaiter.wait(for: [ready], timeout: 120)
        if readyResult != .completed { stop("settings-gap-printable-area-startup-failure", app) }
        XCTAssertEqual(readyResult, .completed, "The default H2C finishes loading before settings navigation")
        let printer = app.inspectorButton("profiles.printer.open")
        if !printer.exists {
            // Largest text uses the compact shell: expose its Print setup
            // inspector through the same visible Sidebar action as the user.
            let sidebar = app.buttons["sidebar.toggle"]
            let sidebarReady = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                object: sidebar)
            let sidebarResult = XCTWaiter.wait(for: [sidebarReady], timeout: 10)
            if sidebarResult != .completed { stop("settings-gap-printable-area-sidebar-entry-failure", app) }
            XCTAssertEqual(sidebarResult, .completed, "The Sidebar action is available for settings navigation")
            if sidebar.value as? String == "Hidden" { sidebar.tap() }
        }
        let printerReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND value CONTAINS %@", "H2C"),
            object: printer)
        let printerResult = XCTWaiter.wait(for: [printerReady], timeout: 10)
        let isH2C = printerResult == .completed && printer.exists && (printer.value as? String ?? "").contains("H2C")
        if !isH2C { stop("settings-gap-printable-area-printer-prerequisite-failure", app) }
        XCTAssertTrue(isH2C, "The printer menu confirms the default H2C profile")
        app.openAllSettingsSearch()
        let search = app.textFields["settings.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap(); search.typeText("printable_area\n")
        let open = app.buttons["settings.complex.printable_area"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        let originalSummary = open.label
        let originalStatus = element("settings.draft-status", app).label
        XCTAssertEqual(originalStatus, "No changes")
        XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
        tap("settings.complex.printable_area", app, scroll: true)

        let x = revealFormControl("settings.structured.0.0", in: app)
        let originalX = try XCTUnwrap(x.value as? String)
        XCTAssertEqual(x.label, "X, entry 1")
        XCTAssertGreaterThanOrEqual(x.frame.height, 43.5)
        let y = revealFormControl("settings.structured.0.1", in: app)
        let originalY = try XCTUnwrap(y.value as? String)
        XCTAssertEqual(y.label, "Y, entry 1")
        XCTAssertGreaterThanOrEqual(y.frame.height, 43.5)
        XCTAssertTrue(x.isHittable && y.isHittable,
                      "The first point's X and Y controls are visible together")
        XCTAssertGreaterThanOrEqual(y.frame.minY, x.frame.maxY,
                                    "Accessibility layout gives coordinates separate rows")
        XCTAssertFalse(element("settings.structured.error", app).exists)
        stop("settings-gap-printable-area-largest-dark-coordinates", app)

        // The lower capture proves the actual point-action layout; it does not
        // claim complete end-to-end coverage of every coordinate or description.
        let addPoint = revealFormControl("Add point", in: app)
        let removePoint = revealFormControl("Remove last point", in: app)
        XCTAssertTrue(addPoint.isHittable && removePoint.isHittable)
        XCTAssertGreaterThanOrEqual(addPoint.frame.height, 43.5)
        XCTAssertGreaterThanOrEqual(removePoint.frame.height, 43.5)
        XCTAssertGreaterThanOrEqual(removePoint.frame.minY, addPoint.frame.maxY,
                                    "Point actions stack without overlap at largest text")
        stop("settings-gap-printable-area-largest-dark-actions", app)

        // The first point is virtualized after inspecting the bottom actions.
        // Return toward earlier rows before the replacement helper's existence
        // gate; its generic missing-row search assumes the target is below.
        let pointForm = app.collectionViews.firstMatch
        let pointNavigation = app.navigationBars["Printable area"]
        XCTAssertTrue(pointNavigation.exists && pointForm.exists)
        XCTAssertEqual(pointForm.frame.minX, pointNavigation.frame.minX, accuracy: 2)
        XCTAssertEqual(pointForm.frame.width, pointNavigation.frame.width, accuracy: 2,
                       "Scroll the presented point Form, never the settings view behind it")
        let firstPointX = app.textFields["settings.structured.0.0"]
        for _ in 0..<6 where !firstPointX.exists {
            let viewport = visibleViewport(of: pointForm, in: app)
            XCTAssertGreaterThan(viewport.height, 60)
            let origin = app.coordinate(withNormalizedOffset: .zero)
            // Downward finger movement reveals earlier rows. The empty leading
            // inset avoids beginning a gesture on an editable coordinate.
            origin.withOffset(CGVector(dx: viewport.minX + 8, dy: viewport.minY + viewport.height * 0.2))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(
                    CGVector(dx: viewport.minX + 8, dy: viewport.minY + viewport.height * 0.8)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        // Reuse native select-all replacement. '-' is an invalid numeric draft,
        // deliberately retained for validation and then cancelled, never applied.
        replaceFormValue("settings.structured.0.0", with: "-", in: app)
        let error = element("settings.structured.error", app)
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        let done = app.navigationBars.buttons["Done"].firstMatch
        XCTAssertTrue(done.exists)
        XCTAssertFalse(done.isEnabled, "Invalid coordinates cannot be committed")
        _ = revealFormControl("settings.structured.error", in: app)
        stop("settings-gap-printable-area-largest-dark-invalid", app)
        try settingsGapCancelPresentedSheet(app)
        XCTAssertTrue(app.textFields["settings.structured.0.0"].waitForNonExistence(timeout: 10))
        XCTAssertEqual(open.label, originalSummary, "Cancel preserves the settings row value")
        XCTAssertEqual(element("settings.draft-status", app).label, originalStatus)
        XCTAssertFalse(app.buttons["settings.apply"].isEnabled)

        // Reopen the editor to distinguish a dismissed view from discarded data.
        tap("settings.complex.printable_area", app, scroll: true)
        XCTAssertEqual(revealFormControl("settings.structured.0.0", in: app).value as? String, originalX)
        XCTAssertEqual(revealFormControl("settings.structured.0.1", in: app).value as? String, originalY)
        XCTAssertFalse(element("settings.structured.error", app).exists)
        stop("settings-gap-printable-area-largest-dark-reopened", app)
        try settingsGapCancelPresentedSheet(app)
        XCTAssertFalse(app.buttons["settings.apply"].isEnabled)
        #endif
    }

    func testStartingPresetMaterialEmptyClearAndCancelCapture() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator visual capture only")
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1",
                         "Use the isolated visual capture runner")
        executionTimeAllowance = 180
        // The material labels come from current production metadata:
        // Generic PLA @base -> fdm_filament_pla -> fdm_filament_common (PLA);
        // Generic PETG @base -> fdm_filament_pet (PETG). No synthetic catalog.
        let app = try launch(light: false, emptyProject: true)
        let profilesReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true"),
            object: app.inspectorButton("profiles.filament.manage"))
        XCTAssertEqual(XCTWaiter.wait(for: [profilesReady], timeout: 120), .completed)
        let originalSlots = settingsGapProjectSlots(app)
        XCTAssertFalse(originalSlots.isEmpty)
        tap("profiles.filament.manage", app)
        tapMenu("Add a different filament…", app, context: .identifierPrefix("profiles.filament."))
        XCTAssertTrue(app.buttons["profiles.filament.create"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["profiles.apply"].isEnabled)
        let browserDraft = element("profiles.filament.current", app).label
        tap("profiles.filament.create", app)
        let name = app.textFields["filament.create.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        let draftName = "Capture PLA draft"
        name.tap(); name.typeText(draftName)
        // Observe the unsubmitted native value before navigation. Do not repair
        // it with Return, another edit, or a wait for the expected string.
        let nameBeforeBase = settingsGapFilamentNameCheckpoint("before-base", name: name,
                                                              expected: draftName, app: app)
        XCTAssertEqual(nameBeforeBase, draftName, "Typing preserves every character before opening Starting preset")
        tap("filament.create.base", app)

        let material = app.buttons["filament.create.material"]
        XCTAssertTrue(material.waitForExistence(timeout: 10))
        XCTAssertEqual(material.value as? String, "All materials")
        let search = app.textFields["filament.create.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        // Exercise the default navigation pop before choosing any base. This
        // must release the name editor and leave the form's draft intact.
        let pickerNavigation = app.navigationBars["Starting preset"]
        XCTAssertTrue(pickerNavigation.waitForExistence(timeout: 5))
        let backButtons = pickerNavigation.buttons.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(backButtons.count, 1, "The picker has only its default Back action")
        guard backButtons.count == 1 else { return }
        let back = backButtons[0]
        XCTAssertLessThan(back.frame.midX, pickerNavigation.frame.midX)
        back.tap()
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))
        XCTAssertEqual(name.value as? String, draftName, "Back preserves the complete unsaved name")
        let nameReleased = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            name.exists && !name.debugDescription.contains("Keyboard Focused")
        }, object: name)
        XCTAssertEqual(XCTWaiter.wait(for: [nameReleased], timeout: 5), .completed)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["filament.create.confirm"].isEnabled,
                       "Back without choosing a base must not enable Create")
        XCTAssertTrue(app.buttons["filament.create.base"].label.contains("Choose material…"))
        stop("settings-gap-starting-preset-back-name-dark", app)
        tap("filament.create.base", app)
        XCTAssertTrue(material.waitForExistence(timeout: 5))
        XCTAssertEqual(material.value as? String, "All materials")
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        stop("settings-gap-starting-preset-reopened-dark", app)
        search.tap(); search.typeText("Generic PETG\n")
        let unfilteredPETG = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'filament.create.base.' AND label == 'Generic PETG'")).firstMatch
        XCTAssertTrue(unfilteredPETG.waitForExistence(timeout: 5),
                      "This production catalog has a PETG result before the PLA filter excludes it")
        material.tap()
        XCTAssertTrue(app.buttons["PLA"].waitForExistence(timeout: 5))
        stop("settings-gap-starting-preset-material-menu-dark", app)
        tapMenu("PLA", app, context: .labels(["All materials", "PLA", "PETG"]))
        let selectedPLA = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "PLA"), object: material)
        XCTAssertEqual(XCTWaiter.wait(for: [selectedPLA], timeout: 5), .completed)
        let empty = app.staticTexts["No matching preset"]
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertTrue(empty.isHittable)
        XCTAssertTrue(app.staticTexts["Try another material or clear your search."].isHittable)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'filament.create.base.'")).count, 0)
        XCTAssertEqual(material.value as? String, "PLA")
        stop("settings-gap-starting-preset-material-empty-dark", app)

        tap("filament.create.search.clear", app)
        let genericPLA = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'filament.create.base.' AND label == 'Generic PLA'")).firstMatch
        XCTAssertTrue(genericPLA.waitForExistence(timeout: 5))
        XCTAssertTrue(genericPLA.isHittable)
        XCTAssertTrue(empty.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["filament.create.search.clear"].exists)
        XCTAssertEqual(material.value as? String, "PLA", "Clearing text preserves the selected material")
        stop("settings-gap-starting-preset-material-cleared-dark", app)
        genericPLA.tap()
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        let nameAfterBase = settingsGapFilamentNameCheckpoint("after-base", name: name,
                                                             expected: draftName, app: app)
        XCTAssertEqual(nameAfterBase, draftName, "Choosing a base preserves the name draft")
        let readyToCreate = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true"),
            object: app.buttons["filament.create.confirm"])
        XCTAssertEqual(XCTWaiter.wait(for: [readyToCreate], timeout: 5), .completed)
        // Do not Create: selecting a starting preset remains an unsaved form draft.
        try settingsGapCancelPresentedSheet(app)
        XCTAssertTrue(name.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons["profiles.cancel"].waitForExistence(timeout: 5))
        XCTAssertEqual(element("profiles.filament.current", app).label, browserDraft)
        XCTAssertFalse(app.buttons["profiles.apply"].isEnabled)
        tap("profiles.cancel", app)
        XCTAssertTrue(app.buttons["profiles.apply"].waitForNonExistence(timeout: 10))
        XCTAssertEqual(settingsGapProjectSlots(app), originalSlots,
                       "Cancelling both sheets preserves the project's slot identities and preset values")
        stop("settings-gap-starting-preset-cancelled-slots-dark", app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5),
                      "Prepare must not retain the dismissed creation sheet's software keyboard")
        #endif
    }

    private func settingsGapFilamentNameCheckpoint(_ stage: String, name: XCUIElement,
                                                   expected: String, app: XCUIApplication) -> String? {
        // Only this simulator-only, UUID-isolated test calls this helper. The
        // string is the test's synthetic draft, never a user-entered name.
        let observed = name.value as? String
        let uptime = ProcessInfo.processInfo.systemUptime
        let label = "settings-gap-filament-name-" + stage + "-dark"
        let receipt = XCTAttachment(string:
            "stage=\(stage)\nuptime=\(uptime)\nexpected=\(String(reflecting: expected))\n" +
            "observed=\(String(reflecting: observed))\nobservedUTF16=\(observed?.utf16.count ?? -1)")
        receipt.name = label + "-value"; receipt.lifetime = .keepAlways; add(receipt)
        let pixels = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        pixels.name = label; pixels.lifetime = .keepAlways; add(pixels)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = label + "-tree"; tree.lifetime = .keepAlways; add(tree)
        // No marker dwell or settling sleep: keep the original interaction
        // timing as close as capture allows. Export these from xcresult.
        return observed
    }

    private func settingsGapCancelPresentedSheet(_ app: XCUIApplication) throws {
        let visible = app.buttons.matching(NSPredicate(format: "label == 'Cancel'"))
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(visible.count, 1, "Resolve only the currently presented sheet's Cancel")
        try XCTUnwrap(visible.first).tap()
    }

    private func settingsGapProjectSlots(_ app: XCUIApplication) -> [String] {
        app.buttons.matching(NSPredicate(
            format: "identifier == 'profiles.filament.open' OR identifier BEGINSWITH 'profiles.filament.open.'"))
            .allElementsBoundByIndex.map { $0.identifier + "=" + ($0.value as? String ?? "") }.sorted()
    }
}

// Four isolated real-menu checks. Setup commits only to the local cube fixture;
// every observation invokes submenu navigation only, never a destination action.
@MainActor extension StudioUXSurfaceTourUITests {
    func testSidebarObjectLongPressMenuScrollsAndHoldsDuringReportsWithoutEditing() throws {
        executionTimeAllowance = 240
        let app = try additionalDropdownLaunch(["STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"], ready: "selection.more")
        defer { app.terminate() }
        let objectRow = assertSingleCubeScene(in: app)
        try remainingAddSecondPlateAndReturn(app)
        try additionalDropdownStartReports(app)
        additionalDropdownTap("workspace.prepare", app)
        let owner = remainingSidebarButton(objectRow, app: app)
        try remainingSelectionReady(app)
        let before = try remainingScene(app)
        XCTAssertTrue(owner.isSelected, "Long press starts on the selected original cube")
        owner.press(forDuration: 1.2) // Actual row long press; not the object.menu.<id> ellipsis.
        let root = remainingObjectRoot
        var held = [try remainingHold(root, id: "remaining-object-longpress-root", app: app,
                                      required: ["Move to plate"], minimumRows: 2)]
        tapMenu("Move to plate", app, context: root)
        let plates = PopupEvidence.labels(["Plate 1", "Plate 2"])
        held.append(try remainingHold(plates, id: "remaining-object-longpress-plates", app: app,
                                      required: ["Plate 1", "Plate 2"], minimumRows: 2))
        try dismissPopup(plates, app: app, alsoAvoid: [root])
        try dismissPopup(root, app: app)
        XCTAssertEqual(try remainingScene(app), before, "Browsing cannot move/rename/change the original selected scene or history")
        // The row interaction must leave the existing name button's gestures
        // available after dismissing its native context menu.
        let sameRow = remainingSidebarButton(objectRow, app: app)
        let originalName = sameRow.label
        sameRow.tap()
        XCTAssertEqual(try remainingScene(app), before, "A normal tap preserves the already selected object")
        sameRow.doubleTap()
        let rename = app.alerts["Rename object"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5), "The existing double-tap still opens Rename")
        XCTAssertEqual(rename.textFields.firstMatch.value as? String, originalName)
        rename.buttons["Cancel"].tap()
        XCTAssertTrue(rename.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try remainingScene(app), before, "Cancelling Rename preserves the original scene and history")
        additionalDropdownTap("workspace.device", app)
        try additionalDropdownCheckOverlap(held, app: app)
    }

    func testNativeObjectRowGesturesKeepUnselectedOwnerAndChildButtonsIndependent() throws {
        executionTimeAllowance = 240
        let app = try additionalDropdownLaunch(["STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"], ready: "selection.more")
        defer { app.terminate() }
        let originalID = assertSingleCubeScene(in: app)
        additionalDropdownTap("tool.add", app)
        tapMenu("Cube", app, context: .labels(["Import model…", "Cube", "Cylinder", "Sphere"]))
        try remainingWait("two actual local objects") { self.remainingButtons("project.object.", app: app).count == 2 }
        try additionalDropdownStartReports(app)
        additionalDropdownTap("workspace.prepare", app)
        let original = remainingSidebarButton(originalID, app: app)
        XCTAssertFalse(original.isSelected)
        let originalName = original.label
        let unselectedScene = try remainingScene(app)
        original.press(forDuration: 1.2)
        tapMenu("Rename…", app, context: remainingObjectRoot)
        let rename = app.alerts["Rename object"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        XCTAssertEqual(rename.textFields.firstMatch.value as? String, originalName,
                       "Long press names its original row, not the other selected object")
        remainingCapture("remaining-unselected-row-rename")
        rename.buttons["Cancel"].tap()
        XCTAssertTrue(rename.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try remainingScene(app), unselectedScene,
                       "Browsing and cancelling an unselected row must not change the selection or history")
        original.tap()
        try remainingWait("normal tap selects the original row") { original.isSelected }
        XCTAssertEqual(remainingButtons("project.object.", app: app).filter(\.isSelected).count, 1)
        let selectedScene = try remainingScene(app)
        let objectID = String(originalID.dropFirst("project.object.".count))
        remainingSidebarButton("object.filament." + objectID, app: app).tap()
        let filament = PopupEvidence.labels(["1 · Generic PLA"])
        let held = try remainingHold(filament, id: "remaining-row-child-filament", app: app,
                                     required: ["1 · Generic PLA"], minimumRows: 1)
        try dismissPopup(filament, app: app)
        XCTAssertEqual(try remainingScene(app), selectedScene)
        remainingSidebarButton("object.menu." + objectID, app: app).tap()
        _ = try waitForPopup(remainingObjectRoot, app: app)
        remainingCapture("remaining-row-child-ellipsis")
        try dismissPopup(remainingObjectRoot, app: app)
        XCTAssertEqual(try remainingScene(app), selectedScene,
                       "The row's filament and ellipsis buttons keep their independent tap actions")
        additionalDropdownTap("workspace.device", app)
        try additionalDropdownCheckOverlap([held], app: app)
    }

    func testGroupMoreMenuScrollsAndHoldsDuringReportsWithoutEditing() throws {
        executionTimeAllowance = 240
        let app = try additionalDropdownLaunch(["STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"], ready: "selection.more")
        defer { app.terminate() }
        _ = assertSingleCubeScene(in: app)
        additionalDropdownTap("tool.add", app)
        tapMenu("Cube", app, context: .labels(["Import model…", "Cube", "Cylinder", "Sphere"]))
        try remainingWait("two actual local objects") { self.remainingButtons("project.object.", app: app).count == 2 }
        try remainingAddSecondPlateAndReturn(app)
        additionalDropdownTap("tool.selectMultiple", app)
        additionalDropdownTap("multiselect.all", app)
        try remainingWait("two objects remain selected") {
            let title = app.staticTexts["group.title"]; return title.exists && title.label == "2 objects"
        }
        try additionalDropdownStartReports(app)
        additionalDropdownTap("workspace.prepare", app)
        XCTAssertTrue(app.buttons["group.more"].waitForExistence(timeout: 10))
        try remainingSelectionReady(app)
        let before = try remainingScene(app)
        XCTAssertEqual(before.rows.filter { $0.id.hasPrefix("project.object.") && $0.selected }.count, 2)
        additionalDropdownTap("group.more", app)
        let root = remainingGroupRoot
        var held = [try remainingHold(root, id: "remaining-group-more-root", app: app,
                                      required: ["Deselect all"], minimumRows: 2)]
        tapMenu("Align/Distribute", app, context: root)
        let labels = ["Distribute left-right", "Distribute front-back", "Align left", "Align left-right center",
                      "Align right", "Align front", "Align front-back center", "Align back"]
        let alignment = PopupEvidence.labels(labels)
        held.append(try remainingHold(alignment, id: "remaining-group-alignment", app: app,
                                      required: labels, minimumRows: labels.count))
        let sample = try XCTUnwrap(popupSample(alignment, app: app))
        for label in labels {
            let row = try XCTUnwrap(sample.visible.first { $0.label == label })
            XCTAssertEqual(row.enabled, !label.hasPrefix("Distribute"), "Two objects align; distribution requires three")
        }
        try dismissPopup(alignment, app: app, alsoAvoid: [root])
        try dismissPopup(root, app: app)
        XCTAssertEqual(try remainingScene(app), before, "Browsing cannot deselect, mirror, transform, clone or change the group")
        additionalDropdownTap("workspace.device", app)
        try additionalDropdownCheckOverlap(held, app: app)
    }

    func testPartMoreTypeFilamentAndBooleanMenusHoldDuringReportsWithoutEditing() throws {
        executionTimeAllowance = 360
        let app = try additionalDropdownLaunch(["STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"], ready: "selection.more")
        defer { app.terminate() }
        _ = assertSingleCubeScene(in: app)
        _ = remainingSidebarButton("profiles.filament.add.open", app: app)
        additionalDropdownTap("profiles.filament.add.open", app)
        try remainingWait("second actual local filament slot") { app.inspectorButton("profiles.filament.open.2").exists }
        additionalDropdownTap("selection.more", app)
        tapMenu("Add to object", app, context: remainingBarRoot)
        tapMenu("Add part", app, context: remainingAddVolumeRoot)
        tapMenu("Cube", app, context: .labels(["Cube", "Cylinder", "Hexagonal prism", "Sphere", "Cone", "From File…"]))
        try remainingWait("two actual solid-part rows and a focused new part") {
            let rows = self.remainingButtons("project.volume.", app: app)
            return rows.count == 2 && rows.filter(\.isSelected).count == 1
        }
        let parts = remainingButtons("project.volume.", app: app)
        XCTAssertTrue(parts.allSatisfy { $0.label.hasPrefix("Part, ") }, "Boolean needs two solid parts, not a modifier-only fixture")
        let picked = try XCTUnwrap(parts.filter(\.isSelected).only,
                                  "addVolume focuses its actual new volume; never choose an arbitrary row index")
        let targetRowID = picked.identifier
        let targetID = String(targetRowID.dropFirst("project.volume.".count))
        let other = try XCTUnwrap(parts.filter { $0.identifier != picked.identifier }.only)
        let otherName = String(other.label.dropFirst("Part, ".count))
        XCTAssertFalse(targetID.isEmpty); XCTAssertFalse(otherName.isEmpty)
        let menuID = "volume.menu." + targetID
        _ = remainingSidebarButton(menuID, app: app)
        try additionalDropdownStartReports(app)
        additionalDropdownTap("workspace.prepare", app)
        _ = remainingSidebarButton(menuID, app: app)
        try remainingSelectionReady(app)
        let before = try remainingScene(app)
        XCTAssertEqual(before.rows.filter { $0.id.hasPrefix("project.volume.") }.count, 2)
        XCTAssertTrue(before.rows.contains { $0.id == targetRowID && $0.selected })
        let root = remainingPartRoot
        var held: [AdditionalDropdownInterval] = []

        remainingSidebarButton(menuID, app: app).tap()
        held.append(try remainingHold(root, id: "remaining-part-more-root", app: app,
                                      required: ["Delete"], minimumRows: 2))
        tapMenu("Change type", app, context: root)
        let kinds = ["Negative part", "Modifier", "Support blocker", "Support enforcer"]
        let type = PopupEvidence.labels(kinds)
        held.append(try remainingHold(type, id: "remaining-part-type", app: app, required: kinds, minimumRows: kinds.count))
        let typeSample = try XCTUnwrap(popupSample(type, app: app))
        XCTAssertTrue(kinds.allSatisfy { kind in typeSample.visible.contains { $0.label == kind && $0.enabled } })
        try dismissPopup(type, app: app, alsoAvoid: [root]); try dismissPopup(root, app: app)
        XCTAssertEqual(try remainingScene(app), before)

        remainingSidebarButton(menuID, app: app).tap()
        held.append(try remainingHold(root, id: "remaining-part-root-for-filament", app: app,
                                      required: ["Filament"], minimumRows: 2))
        tapMenu("Filament", app, context: root)
        let filament = PopupEvidence.containingLabels(["1 · ", "2 · "])
        held.append(try remainingHold(filament, id: "remaining-part-filament", app: app,
                                      required: ["1 · ", "2 · "], minimumRows: 2))
        try dismissPopup(filament, app: app, alsoAvoid: [root]); try dismissPopup(root, app: app)
        XCTAssertEqual(try remainingScene(app), before)

        remainingSidebarButton(menuID, app: app).tap()
        held.append(try remainingHold(root, id: "remaining-part-root-for-boolean", app: app,
                                      required: ["Boolean"], minimumRows: 2))
        tapMenu("Boolean", app, context: root)
        let operations = PopupEvidence.labels(["Unite with", "Subtract", "Intersect with"])
        held.append(try remainingHold(operations, id: "remaining-part-boolean-operations", app: app,
                                      required: ["Unite with", "Subtract", "Intersect with"], minimumRows: 3))
        tapMenu("Unite with", app, context: operations) // Opens other-part submenu; does not run Boolean.
        let target = PopupEvidence.labels([otherName])
        held.append(try remainingHold(target, id: "remaining-part-boolean-target", app: app,
                                      required: [otherName], minimumRows: 1))
        try dismissPopup(target, app: app, alsoAvoid: [operations, root])
        try dismissPopup(operations, app: app, alsoAvoid: [root]); try dismissPopup(root, app: app)
        XCTAssertEqual(try remainingScene(app), before, "No Boolean target, type, filament, delete or transform action may be invoked")
        additionalDropdownTap("workspace.device", app)
        try additionalDropdownCheckOverlap(held, app: app)
    }

    func testHeightRangeMoreMenuHoldsDuringReportsWithoutEditing() throws {
        executionTimeAllowance = 240
        let app = try additionalDropdownLaunch(["STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"], ready: "selection.more")
        defer { app.terminate() }
        _ = assertSingleCubeScene(in: app)
        additionalDropdownTap("selection.more", app)
        tapMenu("Add to object", app, context: remainingBarRoot)
        tapMenu("Height range modifier", app, context: remainingAddVolumeRoot)
        try remainingWait("one actual focused local height range") {
            let rows = self.remainingButtons("project.range.", app: app)
            return rows.count == 1 && rows[0].isSelected
        }
        let range = try XCTUnwrap(remainingButtons("project.range.", app: app).only)
        XCTAssertTrue(range.isSelected, "addLayerRange focuses its new actual range")
        let menuID = "range.menu." + String(range.identifier.dropFirst("project.range.".count))
        _ = remainingSidebarButton(menuID, app: app)
        try additionalDropdownStartReports(app)
        additionalDropdownTap("workspace.prepare", app)
        _ = remainingSidebarButton(menuID, app: app)
        try remainingSelectionReady(app)
        let before = try remainingScene(app)
        XCTAssertEqual(before.rows.filter { $0.id.hasPrefix("project.range.") }.count, 1)
        remainingSidebarButton(menuID, app: app).tap()
        let labels = ["Settings…", "Change heights…", "Add range after", "Delete"]
        let root = PopupEvidence.labels(labels)
        let held = try remainingHold(root, id: "remaining-height-range-more", app: app, required: labels, minimumRows: 4)
        try dismissPopup(root, app: app)
        XCTAssertEqual(try remainingScene(app), before, "Range ID, displayed heights/settings/selection and Undo/Redo stay exact")
        additionalDropdownTap("workspace.device", app)
        try additionalDropdownCheckOverlap([held], app: app)
    }

    private var remainingBarRoot: PopupEvidence {
        .labels(["Copy", "Auto orient", "Lay on largest face", "Mirror", "Place on plate", "Tools", "Exact position & size…"])
    }
    private var remainingAddVolumeRoot: PopupEvidence {
        .labels(["Add part", "Add negative part", "Add modifier", "Add support blocker", "Add support enforcer",
                 "SVG…", "Text…", "Height range modifier"])
    }
    private var remainingObjectRoot: PopupEvidence {
        .labels(["Rename…", "Clone", "Delete", "Add to object", "Tools", "Move", "Rotate", "Scale", "Auto orient", "Mirror",
                 "Adaptive layer height", "Reset layer height", "Move to plate", "Filament", "Don't print", "Print"])
    }
    private var remainingGroupRoot: PopupEvidence {
        .labels(["Auto orient", "Assemble into one object", "Mesh boolean…", "Center on plate", "Scale to fit plate",
                 "Align/Distribute", "Mirror", "Move to plate", "Don't print", "Print", "Copy", "Cut", "Deselect all"])
    }
    private var remainingPartRoot: PopupEvidence {
        .labels(["Settings…", "Filament", "Change type", "Rename…", "Move, rotate, scale…", "Split to parts",
                 "Replace with STL…", "Subdivision mesh (loses paint)", "Boolean", "Delete"])
    }
    private func remainingButtons(_ prefix: String, app: XCUIApplication) -> [XCUIElement] {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).allElementsBoundByIndex
    }
    private func remainingWait(_ message: String, _ ready: @escaping () -> Bool) throws {
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in ready() }, object: nil)
        let result = XCTWaiter.wait(for: [expected], timeout: 30)
        XCTAssertEqual(result, .completed, message)
        guard result == .completed else { throw RemainingMenuFailure.failed(message) }
    }
    private func remainingSidebarButton(_ id: String, app: XCUIApplication) -> XCUIElement {
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        let control = revealContainedControl(id, in: app, container: sidebar)
        XCTAssertEqual(app.buttons.matching(identifier: id).count, 1, "Require unique current semantic owner: " + id)
        XCTAssertTrue(control.exists && control.isEnabled && control.isHittable)
        XCTAssertTrue(visibleViewport(of: sidebar, in: app).contains(control.frame), id)
        return control
    }
    private func remainingSelectionReady(_ app: XCUIApplication) throws {
        try remainingWait("Current selection bar has finished setup") {
            let group = app.buttons["group.more"]
            let control = group.exists ? group : app.buttons["selection.more"]
            return control.exists && control.isEnabled && control.isHittable
        }
    }
    private func remainingAddSecondPlateAndReturn(_ app: XCUIApplication) throws {
        additionalDropdownTap("plate.add", app)
        try remainingWait("second local plate") { self.element("plate.chip.2", app).exists }
        additionalDropdownTap("plate.chip.1", app)
        try remainingWait("original plate selected") { self.element("plate.chip.1", app).isSelected }
    }
    private struct RemainingMenuSceneRow: Equatable {
        let id: String; let type: UInt; let label: String; let value: String?; let enabled: Bool; let selected: Bool
    }
    private struct RemainingMenuScene: Equatable { let rows: [RemainingMenuSceneRow] }
    private func remainingScene(_ app: XCUIApplication) throws -> RemainingMenuScene {
        let exact: Set<String> = ["document.undo", "document.redo", "group.title", "multiselect.count", "object.own.title",
            "selection.x", "selection.y", "selection.rotation", "selection.scale", "group.x", "group.y", "group.rotation", "group.scale"]
        let prefixes = ["project.object.", "project.volume.", "project.range.", "object.filament.", "volume.filament.",
                        "object.own.", "profiles.filament.open", "plate.chip."]
        var rows: [RemainingMenuSceneRow] = []
        func visit(_ node: XCUIElementSnapshot) {
            let id = node.identifier
            if (node.elementType == .button || node.elementType == .textField || node.elementType == .staticText),
               exact.contains(id) || prefixes.contains(where: id.hasPrefix) {
                rows.append(.init(id: id, type: node.elementType.rawValue, label: node.label,
                    value: node.value.map { String(describing: $0) }, enabled: node.isEnabled, selected: node.isSelected))
            }
            node.children.forEach(visit)
        }
        visit(try app.snapshot())
        XCTAssertEqual(rows.filter { $0.id == "document.undo" }.count, 1)
        XCTAssertEqual(rows.filter { $0.id == "document.redo" }.count, 1)
        XCTAssertFalse(rows.filter { $0.id.hasPrefix("project.object.") }.isEmpty)
        let sorted = rows.sorted { ($0.id, $0.type, $0.label, $0.value ?? "") < ($1.id, $1.type, $1.label, $1.value ?? "") }
        let result = RemainingMenuScene(rows: sorted)
        let attachment = XCTAttachment(string: String(describing: result))
        attachment.name = "remaining-menu-scene-state"; attachment.lifetime = .keepAlways; add(attachment)
        return result
    }
    private enum RemainingMenuFailure: Error { case failed(String) }
    private func remainingCapture(_ name: String) {
        try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                   atomically: true, encoding: .utf8)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
        // The external full-frame capture polls this marker every 0.7 seconds.
        // Keep the already asserted state on screen through that capture;
        // subsequent geometry assertions still check the same settled menu.
        popupPause(3)
    }
    private func remainingProgress(_ before: PopupSample, _ after: PopupSample) -> Bool {
        if before.visible.map(\.key) != after.visible.map(\.key) { return true }
        return before.visible.contains { row in
            guard let current = after.visible.first(where: { $0.key == row.key }) else { return false }
            return abs((current.frame.minY - after.viewport.minY) - (row.frame.minY - before.viewport.minY)) > 2
        }
    }
    private func remainingSameViewport(_ before: PopupSample, _ after: PopupSample, _ id: String) {
        XCTAssertEqual(before.visible.map(\.key), after.visible.map(\.key), id + ": no settled-position rollback")
        XCTAssertEqual(before.visible.map(\.label), after.visible.map(\.label), id)
        if let anchor = before.visible.first, let current = after.visible.first(where: { $0.key == anchor.key }) {
            XCTAssertEqual(current.frame.minY - after.viewport.minY, anchor.frame.minY - before.viewport.minY, accuracy: 2, id)
        } else { XCTFail(id + ": current coherent anchor vanished") }
    }
    /// Every owner gets the existing four-second stable hold. If its measured
    /// popup proves vertical overflow with a scrollbar AND out-of-viewport rows,
    /// actual drag progress must settle before hold. A one-page scrollbar is short.
    /// Endpoints/velocity/holds come unchanged from popupDrag, never an index.
    private func remainingHold(_ evidence: PopupEvidence, id: String, app: XCUIApplication,
                               required: [String], minimumRows: Int) throws -> AdditionalDropdownInterval {
        let deadline = ProcessInfo.processInfo.systemUptime + 60
        var sample = try waitForPopup(evidence, app: app)
        // Match PopupSample.visible's one-point containment tolerance.
        // A UIKit one-page menu can still expose a scrollbar; only its own
        // nonempty rows beyond the measured vertical viewport prove overflow.
        let overflowRows = sample.rows.filter { row in
            !row.frame.isEmpty && (row.frame.minY < sample.viewport.minY - 1 ||
                                  row.frame.maxY > sample.viewport.maxY + 1)
        }
        let needsProgress = sample.hasScrollBar && !overflowRows.isEmpty
        let decision: [String: Any] = [
            "id": id, "viewport": String(describing: sample.viewport),
            "has_scrollbar": sample.hasScrollBar, "containment_tolerance_points": 1,
            "outside_vertical_rows": overflowRows.map { ["key": $0.key, "frame": String(describing: $0.frame)] },
            "requires_measured_progress": needsProgress,
            "decision": needsProgress ? "scrollbar plus own rows outside measured viewport" : "no proven vertical overflow; hold without drag"
        ]
        let data = try JSONSerialization.data(withJSONObject: decision, options: [.prettyPrinted, .sortedKeys])
        let evidenceReceipt = XCTAttachment(string: String(data: data, encoding: .utf8) ?? "")
        evidenceReceipt.name = id + "-overflow-decision"; evidenceReceipt.lifetime = .keepAlways; add(evidenceReceipt)
        var progressed = false, noProgress = 0
        var retryDirection: Bool?
        func fail(_ message: String) throws -> Never {
            recordPopupFailure(id + "-failed", app: app)
            XCTFail(message); throw RemainingMenuFailure.failed(message)
        }
        for attempt in 0...4 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { try fail(id + ": 60-second navigation bound") }
            let ready = required.allSatisfy { label in sample.visible.contains { $0.label.contains(label) || $0.id == label } }
            if ready && (!needsProgress || progressed) {
                recordPopupGeometry(sample, name: id + "-settled", app: app)
                let interval = try holdSampledPopup(evidence, id: id, app: app,
                                                   requiredLabels: required, minimumRows: minimumRows)
                let beforeCapture = try XCTUnwrap(popupSample(evidence, app: app))
                if progressed { remainingSameViewport(sample, beforeCapture, id) }
                remainingCapture(id)
                let afterCapture = try XCTUnwrap(popupSample(evidence, app: app))
                remainingSameViewport(beforeCapture, afterCapture, id)
                return interval
            }
            guard needsProgress, attempt < 4, sample.hasScrollBar, sample.viewport.height > 100 else {
                try fail(id + ": required fully-visible rows unavailable in measured popup")
            }
            let missing = required.first { label in !sample.visible.contains { $0.label.contains(label) || $0.id == label } }
            let known = missing.flatMap { label in sample.rows.first { $0.label.contains(label) || $0.id == label } }
            let downOverflow = sample.rows.contains { $0.frame.maxY > sample.viewport.maxY + 2 }
            let up = retryDirection ?? known.map { $0.frame.minY >= sample.viewport.minY } ?? downOverflow
            recordPopupGeometry(sample, name: id + "-before-drag-\(attempt + 1)", app: app)
            let before = sample
            popupDrag(sample, app: app, up: up)
            popupPause(0.3) // Existing tapMenu settling interval; no timing/gesture relaxation.
            guard let next = try popupSample(evidence, app: app) else { try fail(id + ": semantic owner vanished after drag") }
            recordPopupGeometry(next, name: id + "-after-drag-\(attempt + 1)", app: app)
            if remainingProgress(before, next) { progressed = true; noProgress = 0; retryDirection = nil }
            else { noProgress += 1; retryDirection = !up }
            guard noProgress < 2 else { try fail(id + ": two measured drags produced no settled progress") }
            sample = next
        }
        try fail(id + ": exhausted bounded navigation")
    }
}

private extension Array {
    /// Count-checked semantic queries, never a stale collection index.
    var only: Element? { count == 1 ? first : nil }
}
