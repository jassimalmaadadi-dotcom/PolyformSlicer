import XCTest
import UIKit

/// Isolated simulator workflow using the existing frozen-time AMS report.
/// No live transport, controller connection or printer operation is exercised.
@MainActor final class StudioSyncWorkflowTests: XCTestCase {
    override func setUp() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Printer workflow tests require an isolated simulator transport.")
        #endif
    }

    private func start(_ fixture: String, package: String? = nil, second: Bool = false,
                       controls: Bool = false, accessibilityLarge: Bool = false, limited: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = fixture
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        if let package { app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = package }
        if fixture == "sync-mixed-nozzles" {
            app.launchEnvironment["STUDIO_UI_TEST_IMPORT_DIAGNOSTICS"] = "1"
        }
        if second {
            app.launchEnvironment["STUDIO_UI_TEST_SECOND_PRINTER"] = "1"
            app.launchEnvironment["STUDIO_UI_TEST_SECOND_PRINTER_FIXTURE"] = "sync-a1-mini"
        }
        if controls { app.launchEnvironment["STUDIO_UI_TEST_REPORT_CONTROL"] = "1" }
        if limited { app.launchEnvironment["STUDIO_UI_TEST_STATUS_LIMITER"] = "p1" }
        if accessibilityLarge {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        return app
    }

    private func waitFor(_ format: String, on element: XCUIElement, timeout: TimeInterval = 45,
                         file: StaticString = #filePath, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)
        let result = XCTWaiter.wait(for: [ready], timeout: timeout)
        if result != .completed { capture("automatic-wait-failed", in: XCUIApplication()) }
        XCTAssertEqual(result, .completed, format + " for " + element.debugDescription, file: file, line: line)
    }

    private func waitForPrinter(_ name: String, in app: XCUIApplication, diagnoseImport: Bool = false) {
        let profile = app.inspectorButton("profiles.printer.open")
        let matches = NSPredicate(format: "exists == true AND value CONTAINS %@", name)
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: matches, object: profile)], timeout: 60)
        var detail = "Expected automatic profile " + name
        if result != .completed {
            capture("automatic-wait-failed", in: app)
            let entry = app.buttons["profiles.printer.sync"]
            if diagnoseImport, entry.exists, entry.isEnabled, entry.isHittable {
                // Inspect only after the original deadline. Opening Printers
                // can never satisfy, retry or replace the failed expectation.
                entry.tap()
                let status = app.descendants(matching: .any)["printers.automatic.status"].firstMatch
                if status.waitForExistence(timeout: 10) {
                    detail += " — " + status.label + " " + (status.value as? String ?? "")
                }
                capture("automatic-import-blocked", in: app)
            }
        }
        XCTAssertEqual(result, .completed, detail)
        XCTAssertFalse(app.staticTexts["Which nozzle size?"].exists)
        XCTAssertFalse(app.buttons["sync.apply"].exists)
    }

    private func openPrinters(_ app: XCUIApplication) {
        let button = waitEnabled(app.inspectorButton("profiles.printer.sync"))
        XCTAssertEqual(button.label, "Printers")
        button.tap()
        XCTAssertTrue(app.navigationBars["Printers"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["sync.apply"].exists)
        XCTAssertFalse(app.buttons["sync.refresh"].exists)
        XCTAssertFalse(app.switches["sync.hardware"].exists)
        XCTAssertFalse(app.switches["sync.ams"].exists)
        XCTAssertFalse(app.buttons["sync.cancel"].exists)
    }

    @discardableResult private func reveal(_ id: String, in app: XCUIApplication,
                                           file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let item = app.descendants(matching: .any)[id].firstMatch
        let list = app.collectionViews["printers.list"].firstMatch
        for _ in 0..<6 where !item.isHittable {
            if list.exists { list.swipeUp(velocity: .slow) }
            else { app.swipeUp(velocity: .slow) }
        }
        XCTAssertTrue(item.isHittable, id, file: file, line: line)
        return item
    }

    private func verifyControllerQuiet(_ app: XCUIApplication) {
        waitEnabled(app.buttons["printers.done"]).tap()
        waitEnabled(app.buttons["workspace.device"]).tap()
        XCTAssertTrue(app.staticTexts["device.fixture.notice"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["device.filaments.syncToProject"].exists)
        assertDeviceSyncSentNoCommands(in: app)
    }

    func testDownloadedA1ProjectAutomaticallyFollowsMixedH2CAndUndoRestoresOriginal() throws {
        #if targetEnvironment(simulator)
        let app = start("sync-mixed-nozzles", package: "owner-a1-sync")
        waitEnabled(app.buttons["slice.plate"], timeout: 120)
        waitForPrinter("H2C", in: app)
        for nozzle in 1...2 {
            let control = waitEnabled(app.inspectorButton("profiles.nozzle.\(nozzle)"))
            XCTAssertTrue((control.value as? String ?? "").contains("0.4"))
        }
        capture("imported-auto-h2c", in: app)
        waitEnabled(app.buttons["document.undo"]).tap()
        waitForPrinter("A1 mini", in: app)
        waitEnabled(app.buttons["document.redo"]).tap()
        waitForPrinter("H2C", in: app)
        #else
        throw XCTSkip("Private import fixture and synthetic printer are simulator-only.")
        #endif
    }

    func testOriginalP2SLampOpenedFromFilesOffersH2CAndUndoRestoresP2S() throws {
        #if targetEnvironment(simulator)
        guard let path = ProcessInfo.processInfo.environment["STUDIO_TEST_P2S_PROJECT"] else {
            throw XCTSkip("The import regression runner supplies the original MakerWorld lamp.")
        }
        let app = start("sync-mixed-nozzles")
        app.open(URL(fileURLWithPath: path))
        // Wait for a loaded object as well as the printer. A new empty plate
        // can already have the correct H2C before Files delivers the URL.
        waitEnabled(app.buttons["slice.plate"], timeout: 120)
        waitForPrinter("H2C", in: app, diagnoseImport: true)
        capture("lamp-auto-h2c-prepare", in: app)
        openPrinters(app)
        let status = reveal("printers.automatic.status", in: app)
        waitFor("label CONTAINS 'H2C'", on: status)
        capture("lamp-auto-h2c-printers", in: app)
        waitEnabled(app.buttons["printers.done"]).tap()
        waitEnabled(app.buttons["document.undo"]).tap()
        waitForPrinter("P2S", in: app)
        capture("lamp-auto-undo-to-p2s", in: app)
        openPrinters(app)
        waitEnabled(app.buttons["printers.done"]).tap()
        waitForPrinter("P2S", in: app)
        waitEnabled(app.buttons["document.redo"]).tap()
        waitForPrinter("H2C", in: app)
        #else
        throw XCTSkip("Isolated printer fixture is simulator-only.")
        #endif
    }

    func testDownloadedA1ProjectAutomaticallyFollowsActiveSingleNozzleP1S() throws {
        #if targetEnvironment(simulator)
        let app = start("sync-active-p1s", package: "owner-a1-sync")
        waitEnabled(app.buttons["slice.plate"], timeout: 120)
        waitForPrinter("P1S", in: app)
        XCTAssertFalse(app.buttons["profiles.nozzle.2"].exists)
        XCTAssertTrue((waitEnabled(app.inspectorButton("profiles.nozzle.1")).value as? String ?? "").contains("0.4"))
        capture("imported-auto-p1s", in: app)
        waitEnabled(app.buttons["document.undo"]).tap()
        waitForPrinter("A1 mini", in: app)
        #else
        throw XCTSkip("Private import fixture and synthetic printer are simulator-only.")
        #endif
    }

    func testAutomaticPrinterUsesAReportedSizeWhenTheCurrentNozzleIsAbsent() throws {
        let app = start("sync-ambiguous-nozzles")
        waitForPrinter("H2C", in: app)
        for nozzle in 1...2 {
            let control = app.inspectorButton("profiles.nozzle.\(nozzle)")
            waitFor("exists == true AND value CONTAINS '0.2'", on: control)
        }
        openPrinters(app)
        XCTAssertFalse(app.buttons["sync.nozzle.0.6"].exists)
        XCTAssertFalse(app.buttons["sync.nozzle.0.2"].exists)
        capture("automatic-ambiguous-size", in: app)
    }

    func testSyncNowRestoresConnectedH2CAfterVirtualPrinterChange() throws {
        try restoreH2C(fixture: "sync-mixed-nozzles", size: "0.4")
    }

    func testSyncNowUsesReportedNozzlesAfterVirtualPrinterChange() throws {
        try restoreH2C(fixture: "sync-ambiguous-nozzles", size: "0.2")
    }

    private func chooseVirtualA1(in app: XCUIApplication) {
        let printer = app.inspectorButton("profiles.printer.open")
        waitEnabled(printer).tap()
        waitEnabled(app.buttons["Bambu Lab A1"].firstMatch).tap()
        let draft = app.descendants(matching: .any)["profiles.printer.current"].firstMatch
        waitFor("exists == true AND value BEGINSWITH 'Bambu Lab A1 0.'", on: draft)
        let apply = waitEnabled(app.buttons["profiles.apply"])
        apply.tap()
        XCTAssertTrue(apply.waitForNonExistence(timeout: 30))
        waitFor("exists == true AND value == 'Bambu Lab A1'", on: printer)
    }

    private func restoreH2C(fixture: String, size: String) throws {
        let app = start(fixture)
        waitForPrinter("H2C", in: app)
        // A new plate already starts on H2C. Wait for the actual AMS
        // association before changing the project via the native menu.
        openPrinters(app)
        let row = app.descendants(matching: .any)["printers.project.filament.1"].firstMatch
        waitFor("exists == true AND label CONTAINS '#218959' AND label CONTAINS 'AMS-A · A1'", on: row)
        waitEnabled(app.buttons["printers.done"]).tap()
        chooseVirtualA1(in: app)
        let restore = waitEnabled(app.buttons["profiles.printer.syncNow"])
        XCTAssertEqual(restore.label, "Sync to H2C")
        XCTAssertGreaterThanOrEqual(restore.frame.height, 44)
        XCTAssertTrue(app.frame.contains(restore.frame))
        capture(fixture + "-virtual-a1", in: app)
        restore.tap()
        waitForPrinter("H2C", in: app)
        XCTAssertTrue(restore.waitForNonExistence(timeout: 15))
        for nozzle in 1...2 {
            let control = app.inspectorButton("profiles.nozzle.\(nozzle)")
            waitFor("exists == true AND value CONTAINS '\(size)'", on: control)
        }
        capture(fixture + "-restored-h2c", in: app)
        openPrinters(app)
        waitFor("exists == true AND label CONTAINS '#218959' AND label CONTAINS 'AMS-A · A1'", on: row)
        verifyControllerQuiet(app)
    }

    func testPrintersDestinationConvergesAndChangingPrinterRetiresPreviousReport() throws {
        let app = start("sync", second: true)
        waitForPrinter("H2C", in: app)
        waitEnabled(app.buttons["app.settings.open"]).tap()
        waitEnabled(app.buttons["app.settings.connection"]).tap()
        XCTAssertTrue(app.navigationBars["Printers"].waitForExistence(timeout: 15))
        waitEnabled(app.buttons["printers.connection"]).tap()
        XCTAssertTrue(app.navigationBars["Connection"].waitForExistence(timeout: 15))
        waitEnabled(app.buttons["connection.page.done"]).tap()
        waitEnabled(app.buttons["printers.done"]).tap()
        openPrinters(app)
        let status = reveal("printers.automatic.status", in: app)
        waitFor("label CONTAINS 'H2C'", on: status)
        capture("printers-01-selected", in: app)
        waitEnabled(app.buttons["printers.choose"]).tap()
        let second = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label CONTAINS %@",
            "printers.select.00000000-0000-0000-0000-0000000000b2", "Second test printer")).firstMatch
        waitEnabled(second)
        XCTAssertGreaterThanOrEqual(second.frame.height, 44)
        XCTAssertFalse(second.isSelected)
        let current = waitEnabled(app.buttons["printers.select.00000000-0000-0000-0000-000000000001"])
        XCTAssertTrue(current.isSelected, "Expanding the list cannot change the selected printer")
        capture("printers-01-choices", in: app)
        second.tap()
        XCTAssertTrue(app.staticTexts["Second test printer"].waitForExistence(timeout: 10))
        waitFor("label CONTAINS 'A1 mini' AND label CONTAINS '4 AMS slots'", on: status)
        XCTAssertFalse(status.label.contains("H2C"), "A different device cannot inherit the previous sync result")
        let first = reveal("printers.project.filament.1", in: app)
        XCTAssertTrue(first.label.contains("#EBEBEB"), first.label)
        capture("printers-02-switched", in: app)
        waitEnabled(app.buttons["printers.done"]).tap()
        waitForPrinter("A1 mini", in: app)
        waitEnabled(app.buttons["workspace.printers"]).tap()
        XCTAssertTrue(app.navigationBars["Printers"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Second test printer"].exists)
        waitEnabled(app.buttons["printers.done"]).tap()
    }

    func testPrintersAtAccessibilityLargeShowsActualColorsAndNoApproval() throws {
        let app = start("sync", accessibilityLarge: true)
        let panel = waitEnabled(app.buttons["sidebar.toggle"])
        if (panel.value as? String) == "Hidden" { panel.tap() }
        waitForPrinter("H2C", in: app)
        openPrinters(app)
        let form = app.collectionViews["printers.list"].firstMatch
        for id in ["printers.connection", "app.settings.printers.add"] {
            let target = reveal(id, in: app)
            XCTAssertGreaterThanOrEqual(target.frame.height, 44)
            XCTAssertTrue(app.frame.contains(target.frame))
            if form.exists { XCTAssertGreaterThanOrEqual(form.frame.width, target.frame.width) }
        }
        capture("printers-ax-large-connection", in: app)
        let project = reveal("printers.project.filament.1", in: app)
        XCTAssertTrue(project.label.contains("#218959"), project.label)
        XCTAssertTrue(project.label.contains("AMS-A · A1"), project.label)
        XCTAssertFalse(app.descendants(matching: .any)["printers.ams.0:0"].firstMatch.exists)
        capture("printers-ax-large-colors", in: app)
        XCTAssertTrue(waitEnabled(app.buttons["printers.done"]).isHittable)
    }

    func testIdenticalReportPreservesManualExtraMaterialAndProcessOverride() throws {
        let app = start("sync", controls: true)
        waitForPrinter("H2C", in: app)
        waitEnabled(app.inspectorButton("profiles.filament.add.open")).tap()
        let extra = waitEnabled(app.inspectorButton("profiles.filament.open.2"))
        let manual = try XCTUnwrap(extra.value as? String)
        setLayerHeight("0.24", in: app)
        openPrinters(app)
        waitSyncFixtureField("full_reports", equals: 1, in: app)
        waitEnabled(app.buttons["sync.fixture.push"]).tap()
        waitSyncFixtureField("full_reports", equals: 2, in: app)
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 0)
        XCTAssertEqual(syncFixtureFields(in: app)["network_client_created"] as? Bool, false)
        // A second, unmatched project row keeps the actual inventory separate.
        XCTAssertTrue(reveal("printers.ams.0:0", in: app).label.contains("#218959"))
        capture("automatic-repeat-keeps-manual", in: app)
        waitEnabled(app.buttons["printers.done"]).tap()
        XCTAssertEqual(waitEnabled(extra).value as? String, manual)
        assertLayerHeight("0.24", in: app)
    }

    func testAutomaticRefreshIgnoresTemperatureAndNozzleDeltasUntilCompleteReport() throws {
        let app = start("sync-deltas-before-report", controls: true)
        waitForPrinter("H2C", in: app)
        openPrinters(app)
        let project = app.descendants(matching: .any)["printers.project.filament.2"].firstMatch
        waitFor("exists == true AND label CONTAINS '#F6B542'", on: project)
        waitEnabled(app.buttons["sync.fixture.push"]).tap()
        waitSyncFixtureField("delta_reports", equals: 2, in: app)
        XCTAssertEqual(syncFixtureFields(in: app)["full_reports"] as? Int, 1)
        XCTAssertTrue(project.label.contains("#F6B542"))
        capture("automatic-deltas-unchanged", in: app)
        waitEnabled(app.buttons["sync.fixture.release"]).tap()
        waitSyncFixtureField("full_reports", equals: 2, in: app)
        waitFor("exists == true AND label CONTAINS '#20242A' AND label CONTAINS 'PETG'", on: project)
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 0)
        XCTAssertEqual(syncFixtureFields(in: app)["network_client_created"] as? Bool, false)
        capture("automatic-full-report", in: app)
        verifyControllerQuiet(app)
    }

    func testAutomaticUpdateContinuesWithPrintersClosed() throws {
        let app = start("sync-delayed-report", controls: true)
        waitForPrinter("H2C", in: app)
        let second = app.inspectorButton("profiles.filament.open.2")
        waitFor("exists == true AND value CONTAINS 'PLA'", on: second)
        openPrinters(app)
        waitEnabled(app.buttons["sync.fixture.push"]).tap()
        waitEnabled(app.buttons["printers.done"]).tap()
        waitFor("exists == true AND value CONTAINS 'PETG'", on: second)
        XCTAssertFalse(app.navigationBars["Printers"].exists)
        openPrinters(app)
        waitSyncFixtureField("full_reports", equals: 2, in: app)
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 0)
        let updated = reveal("printers.project.filament.2", in: app)
        XCTAssertTrue(updated.label.contains("#20242A"), updated.label)
        XCTAssertTrue(updated.label.contains("AMS-A · A2"), updated.label)
    }

    func testSavedPrinterWithoutCurrentEvidenceKeepsManualProjectAvailable() throws {
        let app = start("saved-no-report")
        let profile = waitEnabled(app.inspectorButton("profiles.printer.open"))
        let before = try XCTUnwrap(profile.value as? String)
        openPrinters(app)
        let status = reveal("printers.automatic.status", in: app)
        XCTAssertTrue(status.label.contains("Waiting for the printer"), status.label)
        XCTAssertFalse(status.label.contains("AMS slot"), status.label)
        XCTAssertTrue(app.buttons["printers.connection"].isHittable)
        reveal("printers.ams.unavailable", in: app)
        capture("automatic-saved-offline", in: app)
        waitEnabled(app.buttons["printers.done"]).tap()
        XCTAssertEqual(waitEnabled(profile).value as? String, before)
        XCTAssertFalse(app.buttons["document.undo"].isEnabled)
    }

    func testFreshReportUpdatesOpenProjectWithoutAStatusRequest() throws {
        let app = start("sync-report-before-refresh", controls: true)
        waitForPrinter("H2C", in: app)
        let second = app.inspectorButton("profiles.filament.open.2")
        waitFor("exists == true AND value CONTAINS 'PLA'", on: second)
        openPrinters(app)
        waitSyncFixtureField("full_reports", equals: 1, in: app)
        waitEnabled(app.buttons["sync.fixture.push"]).tap()
        waitSyncFixtureField("full_reports", equals: 2, in: app)
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 0)
        XCTAssertEqual(syncFixtureFields(in: app)["network_client_created"] as? Bool, false)
        let changed = reveal("printers.project.filament.2", in: app)
        waitFor("label CONTAINS '#20242A' AND label CONTAINS 'PETG'", on: changed)
        waitEnabled(app.buttons["printers.done"]).tap()
        waitFor("exists == true AND value CONTAINS 'PETG'", on: second)
    }

    func testNoNewReportNeverRequestsStatusOrBlocksClosingPrinters() throws {
        for limited in [false, true] {
            let app = start("sync-no-response", controls: true, limited: limited)
            waitForPrinter("H2C", in: app)
            openPrinters(app)
            waitEnabled(app.buttons["sync.fixture.push"]).tap()
            waitSyncFixtureField("full_reports", equals: 1, in: app)
            XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 0)
            XCTAssertFalse(app.buttons["sync.refresh"].exists)
            XCTAssertTrue(reveal("printers.project.filament.1", in: app).label.contains("#218959"))
            waitEnabled(app.buttons["printers.done"]).tap()
            waitForPrinter("H2C", in: app)
            app.terminate()
        }
    }

    func testA1MiniVersionOnlyShowsFourSpoolsAndAppliesInPrepare() throws {
        try verifyA1MiniSlots("sync-a1-mini")
    }

    func testA1MiniProjectIdentifiersWithoutProductSupportAMSLiteSync() throws {
        try verifyA1MiniSlots("sync-a1-mini-projects")
    }

    private func verifyA1MiniSlots(_ fixture: String) throws {
        let app = start(fixture)
        waitForPrinter("A1 mini", in: app)
        openPrinters(app)
        let colors = ["#EBEBEB", "#0086D6", "#D85A05", "#218959"]
        for (index, color) in colors.enumerated() {
            let row = reveal("printers.project.filament.\(index + 1)", in: app)
            XCTAssertTrue(row.label.contains(color), row.label)
            XCTAssertTrue(row.label.contains("AMS Lite · Slot \(index + 1)"), row.label)
            XCTAssertFalse(app.descendants(matching: .any)["printers.ams.0:\(index)"].firstMatch.exists)
        }
        capture("automatic-\(fixture)", in: app)
        verifyControllerQuiet(app)
    }

    func testCapturedA1ReviewsOnlyLoadedSlotsOnDirectAndCompanion() throws {
        for name in ["sync-a1-capture", "sync-a1-capture-companion"] {
            let app = start(name)
            waitForPrinter("A1", in: app)
            let selected = try XCTUnwrap(app.inspectorButton("profiles.printer.open").value as? String)
            XCTAssertFalse(selected.contains("A1 mini"))
            openPrinters(app)
            for (index, material) in ["PLA", "PETG"].enumerated() {
                let row = reveal("printers.project.filament.\(index + 1)", in: app)
                XCTAssertTrue(row.label.contains(material), row.label)
                XCTAssertTrue(row.label.contains(["#BCBCBC", "#D3B7A7"][index]), row.label)
                XCTAssertTrue(row.label.contains("AMS Lite · Slot \(index + 1)"), row.label)
            }
            for index in 2...3 {
                XCTAssertFalse(app.descendants(matching: .any)["printers.ams.0:\(index)"].firstMatch.exists)
            }
            verifyControllerQuiet(app)
            app.terminate()
        }
    }

    func testCapturedP1SAllowsReadOnlyAMSReviewWithoutRawModelCode() throws {
        let app = start("sync-p1s-capture")
        waitForPrinter("P1S", in: app)
        openPrinters(app)
        for (row, slot) in [0, 1, 3].enumerated() {
            let material = reveal("printers.project.filament.\(row + 1)", in: app)
            XCTAssertTrue(material.label.contains("AMS-A · A\(slot + 1)"), material.label)
        }
        XCTAssertFalse(app.descendants(matching: .any)["printers.ams.0:2"].firstMatch.exists)
        verifyControllerQuiet(app)
    }

    func testP2SClearedSpoolKeepsProjectColorsAndShowsActionableIssue() throws {
        let app = start("sync-p2s-cleared")
        waitForPrinter("P2S", in: app)
        openPrinters(app)
        let notice = reveal("printers.automatic.status", in: app)
        XCTAssertTrue(notice.label.contains("Set them on the printer"), notice.label)
        XCTAssertTrue(notice.label.contains("Project filaments are kept"), notice.label)
        XCTAssertFalse(app.descendants(matching: .any)["printers.ams.0:0"].firstMatch.exists)
        verifyControllerQuiet(app)
    }

    func testA1MiniConflictingIdentityKeepsAutomaticSyncBlocked() throws {
        let app = start("sync-a1-mini-conflict")
        let printer = waitEnabled(app.inspectorButton("profiles.printer.open"))
        let before = try XCTUnwrap(printer.value as? String)
        openPrinters(app)
        let issue = reveal("printers.automatic.status", in: app)
        XCTAssertTrue(issue.label.contains("conflicting model information"), issue.label)
        XCTAssertFalse(app.descendants(matching: .any)["printers.ams.0:0"].firstMatch.exists)
        capture("a1-mini-conflict-automatic", in: app)
        waitEnabled(app.buttons["printers.done"]).tap()
        XCTAssertEqual(waitEnabled(printer).value as? String, before)
    }

    private func assertDeviceSyncSentNoCommands(in app: XCUIApplication) {
        waitEnabled(app.buttons["device.details.open"]).tap()
        XCTAssertTrue(app.navigationBars["Printer details"].waitForExistence(timeout: 10))
        // The earlier Mac print panel has a row in Printer details for screen tests only.
        let settings = app.buttons["device.details.printConnectionSettings"]
        let form = app.collectionViews.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 10))
        func visibleBounds() -> CGRect {
            let bounds = form.frame.intersection(app.frame)
            let top = max(bounds.minY, app.navigationBars["Printer details"].frame.maxY)
            return CGRect(x: bounds.minX, y: top, width: bounds.width, height: max(0, bounds.maxY - top))
        }
        for _ in 0..<10 {
            if settings.exists && settings.isHittable && visibleBounds().contains(settings.frame) { break }
            form.swipeUp(velocity: .slow)
        }
        waitEnabled(settings)
        XCTAssertTrue(visibleBounds().contains(settings.frame))
        settings.tap()
        let evidence = app.staticTexts["controller.presentationFixture"]
        XCTAssertTrue(evidence.waitForExistence(timeout: 10))
        guard let value = evidence.value as? String, let data = value.data(using: .utf8),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            XCTFail("Expected explicit isolated controller evidence"); return
        }
        XCTAssertEqual(fields["fixture"] as? String, "saved-connection-one-button")
        XCTAssertEqual(fields["network_client_created"] as? Bool, false)
        for counter in ["client_creations", "metadata_uploads", "metadata_review_creates", "preparation_submits",
                        "authorization_checks", "physical_submits", "synthetic_task_controls", "unsupported_calls"] {
            XCTAssertEqual(fields[counter] as? Int, 0, "Device Sync must not invoke a controller operation: " + counter)
        }
        waitEnabled(app.navigationBars["Manual computer pairing"].buttons["Done"]).tap()
        XCTAssertFalse(app.buttons["device.filaments.syncToProject"].exists)
    }

    private func syncFixtureFields(in app: XCUIApplication) -> [String: Any] {
        let status = app.descendants(matching: .any)["sync.report-status"].firstMatch
        guard status.exists, let value = status.value as? String,
              let data = value.data(using: .utf8),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return fields
    }
    private func waitSyncFixtureField(_ field: String, equals value: Int, in app: XCUIApplication) {
        let condition = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.syncFixtureFields(in: app)[field] as? Int == value
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [condition], timeout: 10), .completed)
    }

    func testP2SAMS2ProPrintReviewRecoversOnRetry() throws {
        let app = start("sync-p2s-print-retry", package: "cube", controls: true)
        waitEnabled(app.buttons["slice.plate"], timeout: 120)
        waitForPrinter("P2S", in: app)
        openPrinters(app)
        waitEnabled(app.buttons["sync.fixture.push"]).tap()
        // Temperature deltas also arrive. Wait for the missing AMS evidence itself.
        XCTAssertTrue(app.buttons["printers.ams.refresh"].waitForExistence(timeout: 10))
        XCTAssertEqual(syncFixtureFields(in: app)["status_requests"] as? Int, 0)
        waitEnabled(app.buttons["printers.done"]).tap()
        waitEnabled(app.buttons["slice.plate"], timeout: 90).tap()
        waitEnabled(app.buttons["print.plate"], timeout: 120).tap()

        let send = app.buttons["print.sheet.send"]
        let notice = app.staticTexts["print.report-refresh-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 20))
        XCTAssertTrue(send.exists)
        XCTAssertFalse(send.isEnabled)
        let retry = waitEnabled(app.buttons["print.report-refresh-retry"], timeout: 20)
        XCTAssertFalse(send.isEnabled)
        capture("p2s-ams-retry", in: app)
        retry.tap()
        waitEnabled(send, timeout: 15)
        XCTAssertTrue(notice.waitForNonExistence(timeout: 5))
        XCTAssertFalse(retry.exists)
        XCTAssertTrue(app.staticTexts["Ready to print"].exists)
        capture("p2s-ams-recovered", in: app)
    }

    func testA1MiniPrintReviewWithCorroboratedProjectIdentifiers() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini-projects")
    }

    func testA1MiniPrintReviewEnablesDirectPrintAfterMatchingTheProfile() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini")
    }

    func testA1MiniPrintReviewRequiresConfirmationForAnExternalSpoolWithNoAMS() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini-external", externalSpool: true)
    }

    func testA1MiniPrintReviewStillRequiresMatchingPrinterProfile() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini",
            blockedBy: "This plate is set up for Bambu Lab A1. The connected printer is Bambu Lab A1 mini.",
            setup: .undoRestore, fileOnly: false)
    }

    func testA1MiniPrintReviewPreservesPaintedImportAndBlocksMismatchedJob() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini",
            blockedBy: "This plate is set up for Bambu Lab X1 Carbon. The connected printer is Bambu Lab A1 mini.",
            setup: .protectedImport, fileOnly: false)
    }

    func testA1MiniFileOnlyConfirmationSavesWithoutStarting() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini", blockedBy: "Choose a slot for each filament", fileOnly: true)
    }

    func testA1MiniPrintReviewCanSaveLocallyWithoutStarting() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini", blockedBy: "Choose a slot for each filament", saveLocally: true)
    }

    func testA1MiniConflictingIdentityBlocksBothPrintAndFileOnly() throws {
        try verifyA1MiniPrintReview(fixture: "sync-a1-mini-conflict", blockedBy: "conflicting model information", setup: .conflictingIdentity, fileOnly: false)
    }

    func testH3CPrintReviewMatchesTheAMS3HAndOffersRecoveryForAChangedFeed() throws {
        try verifyRackPrintReview(model: "H3C", ams: "AMS 3H", readyFixture: "sync-h3c-rack",
                                  blockedFixture: "sync-h3c-rack-mismatch", recovery: "compatible, calibrated hotend")
    }

    func testP3CPrintReviewOffersManualLoadAndRefreshBeforeSending() throws {
        try verifyRackPrintReview(model: "P3C", ams: "AMS 3P", readyFixture: "sync-p3c-rack",
                                  blockedFixture: "sync-p3c-rack-unloaded", recovery: "Load each filament")
    }

    private func verifyRackPrintReview(model: String, ams: String, readyFixture: String,
                                       blockedFixture: String, recovery: String) throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        XCUIDevice.shared.orientation = .landscapeLeft
        for compatible in [true, false] {
            app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
            app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = compatible ? readyFixture : blockedFixture
            app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
            app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
            app.launchEnvironment["STUDIO_UI_TEST_CUBE_SIZE"] = "20"
            app.launch()
            let document = waitEnabled(app.buttons["document.actions"], timeout: 90)
            let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", "UI test cube"), object: document)
            XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 90), .completed)
            XCTAssertTrue((waitEnabled(app.inspectorButton("profiles.printer.open")).value as? String ?? "").contains(model))
            waitEnabled(app.buttons["slice.plate"], timeout: 90).tap()
            waitEnabled(app.buttons["print.plate"], timeout: 120).tap()
            let send = app.buttons["print.sheet.send"]
            XCTAssertTrue(send.waitForExistence(timeout: 20))
            if compatible {
                waitEnabled(send, timeout: 30)
                XCTAssertTrue(app.staticTexts["Ready to print"].exists)
                XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", ams)).firstMatch.exists)
                capture(model.lowercased() + "-print-ready", in: app)
                send.tap()
                XCTAssertTrue(app.staticTexts["Printing"].waitForExistence(timeout: 20))
            } else {
                XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", recovery))
                    .firstMatch.waitForExistence(timeout: 30))
                XCTAssertFalse(send.isEnabled)
                XCTAssertTrue(app.buttons["Refresh printer"].exists)
                XCTAssertTrue(waitEnabled(app.buttons["print.sheet.saveSlicedFile"]).exists)
                capture(model.lowercased() + "-print-check-feed", in: app)
            }
            app.terminate()
        }
        #else
        throw XCTSkip("Synthetic tool changer report is simulator-only.")
        #endif
    }

    private enum A1MiniSetup { case matched, undoRestore, protectedImport, conflictingIdentity }

    private func verifyA1MiniPrintReview(fixture: String, blockedBy: String? = nil, setup: A1MiniSetup = .matched,
                                        fileOnly: Bool? = nil, saveLocally: Bool = false, externalSpool: Bool = false) throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = fixture
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = "saved-connection-one-button"
        if fileOnly != nil { app.launchEnvironment["STUDIO_UI_TEST_FILE_TRANSFER"] = "1" }
        let useCube = blockedBy == nil || setup == .undoRestore
        if useCube {
            // Use a single-PLA model that fits the A1 mini build plate.
            app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
            app.launchEnvironment["STUDIO_UI_TEST_CUBE_SIZE"] = "20"
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let document = waitEnabled(app.buttons["document.actions"], timeout: 90)
        if useCube {
            let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", "UI test cube"), object: document)
            XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 90), .completed)
        } else {
            document.tap()
            waitEnabled(app.buttons["Open sample project"]).tap()
        }
        switch setup {
        case .matched:
            waitForPrinter("A1 mini", in: app)
        case .undoRestore:
            // Only stock settings can be safely rematched without approval.
            waitForPrinter("A1 mini", in: app)
            chooseVirtualA1(in: app)
            let restore = waitEnabled(app.buttons["profiles.printer.syncNow"])
            XCTAssertEqual(restore.label, "Sync to A1 mini")
            restore.tap()
            waitForPrinter("A1 mini", in: app)
            XCTAssertTrue(restore.waitForNonExistence(timeout: 15))
            waitEnabled(app.buttons["document.undo"]).tap()
            let mismatch = app.inspectorButton("profiles.printer.open")
            waitFor("exists == true AND value == 'Bambu Lab A1'", on: mismatch)
            waitEnabled(app.buttons["document.redo"])
            XCTAssertEqual(waitEnabled(restore).label, "Sync to A1 mini")
        case .protectedImport:
            // The painted sample has no proof that its printer overrides
            // are stock. Neither automatic sync nor a tap may replace them.
            waitForPrinter("X1 Carbon", in: app)
            let warning = app.staticTexts["Your custom printer settings were kept. Changing printers or nozzles would replace them."]
            XCTAssertTrue(warning.waitForExistence(timeout: 30))
            let restore = waitEnabled(app.buttons["profiles.printer.syncNow"])
            XCTAssertEqual(restore.label, "Sync to A1 mini")
            restore.tap()
            waitFor("exists == true AND enabled == true AND label == 'Sync to A1 mini'", on: restore)
            XCTAssertTrue(warning.waitForExistence(timeout: 15))
            waitForPrinter("X1 Carbon", in: app)
            XCTAssertFalse(app.buttons["document.undo"].isEnabled)
            capture("a1-mini-protected-painted-import", in: app)
        case .conflictingIdentity:
            break
        }
        waitEnabled(app.buttons["slice.plate"], timeout: 90).tap()
        waitEnabled(app.buttons["print.plate"], timeout: 120).tap()
        let send = app.buttons["print.sheet.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 20))
        if let blockedBy {
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", blockedBy)).firstMatch
                .waitForExistence(timeout: 60))
            XCTAssertFalse(send.isEnabled)
            if setup == .undoRestore || setup == .protectedImport {
                XCTAssertFalse(app.staticTexts["Ready to print"].exists)
                XCTAssertFalse(app.staticTexts["Printing"].exists)
                capture(setup == .undoRestore ? "a1-mini-undo-mismatch" : "a1-mini-painted-mismatch", in: app)
            }
            if fixture == "sync-a1-mini-conflict" {
                XCTAssertTrue(app.descendants(matching: .any)["print.sheet.identity.conflict"].firstMatch.exists)
                XCTAssertFalse(app.staticTexts["Ready"].exists)
                XCTAssertFalse(app.staticTexts["Ready to print"].exists)
                XCTAssertFalse(app.staticTexts["print.sheet.slots.waiting"].exists)
                XCTAssertFalse(app.staticTexts["print.report-refresh-notice"].exists)
                XCTAssertFalse(app.staticTexts["Waiting for the printer's report to match filaments to AMS slots."].exists)
                XCTAssertTrue(app.buttons["print.sheet.saveSlicedFile"].isEnabled)
                capture("a1-mini-conflict-review", in: app)
                waitEnabled(app.buttons["print.sheet.identity.refresh"]).tap()
                XCTAssertFalse(send.isEnabled)
            }
        } else {
            if externalSpool {
                XCTAssertFalse(send.isEnabled)
                let choose = waitEnabled(app.buttons["print.sheet.externalSpool"])
                choose.tap()
                let confirmation = app.alerts["Print from the external spool?"]
                XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
                confirmation.buttons["Cancel"].tap()
                XCTAssertFalse(send.isEnabled)
                waitEnabled(choose).tap()
                waitEnabled(confirmation.buttons["Filament is loaded"]).tap()
                XCTAssertTrue(app.staticTexts["print.sheet.externalSpool.selected"].exists)
                capture("a1-mini-external-spool", in: app)
            }
            waitEnabled(send, timeout: 30)
            XCTAssertTrue(app.staticTexts["Ready to print"].exists)
            capture("a1-mini-print-ready", in: app)
        }
        let file = app.buttons["print.sheet.sendFileOnly"]
        XCTAssertTrue(file.exists)
        XCTAssertFalse(app.buttons["print.sheet.connect"].exists)
        if externalSpool {
            waitEnabled(send).tap()
            XCTAssertTrue(app.staticTexts["Printing"].waitForExistence(timeout: 20))
        }
        if saveLocally {
            let export = waitEnabled(app.buttons["print.sheet.saveSlicedFile"])
            XCTAssertTrue(export.label.hasPrefix("Save sliced file"))
            export.tap()
            let save = waitEnabled(app.buttons["export.local.save"], timeout: 60)
            XCTAssertTrue(app.textFields["export.filename"].exists)
            save.tap()
            XCTAssertTrue(save.waitForNonExistence(timeout: 30))
            XCTAssertTrue(app.buttons["workspace.preview"].isSelected)
        }
        if let fileOnly {
            if fileOnly {
                waitEnabled(file).tap()
                let review = app.alerts["Send file without printing?"]
                XCTAssertTrue(review.waitForExistence(timeout: 10))
                review.buttons["Cancel"].tap()
                XCTAssertFalse(app.staticTexts["File saved"].exists)
                waitEnabled(file).tap()
                waitEnabled(review.buttons["Send file only"]).tap()
                XCTAssertTrue(app.staticTexts["File saved"].waitForExistence(timeout: 20))
                XCTAssertTrue(app.staticTexts["Saved to printer storage. It has not been started."].exists)
                XCTAssertTrue(send.exists)
                XCTAssertFalse(app.staticTexts["Printing"].exists)
            } else {
                XCTAssertFalse(file.isEnabled)
                XCTAssertFalse(app.staticTexts["File saved"].exists)
            }
        }
        #else
        throw XCTSkip("Synthetic A1 mini fixture is simulator-only.")
        #endif
    }

    private func setLayerHeight(_ value: String, in app: XCUIApplication) {
        app.showInspector(.process)   // the settings rows live on the Process tab
        let field = app.textFields["settings.layer_height"]
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        field.tap()
        app.typeKey("a", modifierFlags: .command)
        field.typeText(value)
        waitForValue(value, in: field)
        if app.buttons["numeric.done"].exists { app.buttons["numeric.done"].tap() } else { field.typeText("\n") }
        XCTAssertTrue(app.buttons["settings.presetReset.layer_height"].waitForExistence(timeout: 30),
                      "The edit is applied and marked as changed from the preset")
    }

    private func assertLayerHeight(_ value: String, in app: XCUIApplication) {
        app.showInspector(.process)
        let field = app.textFields["settings.layer_height"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        waitForValue(value, in: field)
        XCTAssertEqual(field.value as? String, value, "Sync preserves the existing process override")
    }

    private func waitForValue(_ value: String, in field: XCUIElement) {
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed,
                       "Synthetic typing must settle without a retry or corrective edit")
    }

    @discardableResult private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 30) -> XCUIElement {
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: element)
        let result = XCTWaiter.wait(for: [ready], timeout: timeout)
        if result != .completed { capture("sync-blocked-" + (element.exists ? element.identifier : "missing-control"), in: XCUIApplication()) }
        XCTAssertEqual(result, .completed)
        return element
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name; screenshot.lifetime = .keepAlways; add(screenshot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-accessibility"; tree.lifetime = .keepAlways; add(tree)
    }
}
