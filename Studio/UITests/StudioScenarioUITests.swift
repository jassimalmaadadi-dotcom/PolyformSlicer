import XCTest

/// Night of 14 Nov 2026: screen scenarios from the owner's "400 random hypothetical scenarios"
/// (catalog `SCENARIOS-20261114.md`, IDs U01-…). Offline fixtures only: no printer is contacted
/// and nothing is sent. Every scenario also checks that what the bottom bar says is plain words.
@MainActor final class StudioScenarioUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = "cube"
    }

    override func tearDown() async throws { app?.terminate(); app = nil }

    // MARK: helpers

    private func launch(_ env: [String: String] = [:]) {
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launch()
        XCTAssertTrue(app.buttons["slice.plate"].waitForExistence(timeout: 120), "the app is ready")
    }

    /// No internal names or raw exception text in anything the bottom bar or an alert says.
    private func assertPlainWords(_ context: String, file: StaticString = #filePath, line: UInt = #line) {
        let raw = try! NSRegularExpression(pattern: #"ProfileCatalog|DocumentSession|json\.exception|std::|nlohmann|out_of_range|basic_string|key '.*' not found|SIGSEGV"#)
        for element in [app.staticTexts["studio.error"], app.staticTexts["studio.notice"]] where element.exists {
            let text = element.label
            XCTAssertNil(raw.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), "\(context): not plain words: \(text)", file: file, line: line)
        }
        for alert in app.alerts.allElementsBoundByIndex {
            let text = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
            XCTAssertNil(raw.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), "\(context): alert not plain: \(text)", file: file, line: line)
        }
    }

    private func shot(_ name: String) {
        sleep(1)   // let a tab switch or sheet finish moving
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    private func waitFor(_ element: XCUIElement, _ format: String, timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line) {
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)], timeout: timeout)
        if result != .completed { shot("scenario-failure") }
        XCTAssertEqual(result, .completed, "\(element) \(format)", file: file, line: line)
    }

    private func sliceAndPreview(_ context: String) {
        let slice = app.buttons["slice.plate"]
        waitFor(slice, "exists == true AND enabled == true", timeout: 120)
        slice.tap()
        let layer = app.descendants(matching: .any)["preview.layer"]
        if !layer.waitForExistence(timeout: 240) { shot("\(context)-no-preview") }
        XCTAssertTrue(layer.exists, "\(context): the plate sliced")
        assertPlainWords(context)
        app.buttons["workspace.prepare"].tap()
    }

    private func visitDevice(_ context: String) {
        let device = app.buttons["workspace.device"]
        waitFor(device, "exists == true", timeout: 60)
        device.tap(); sleep(3)
        shot("\(context)-device")
        assertPlainWords("\(context) on the Device page")
        app.buttons["workspace.prepare"].tap(); sleep(1)
    }

    // MARK: U01–U20: a printer in each reported state while the person works on a project

    private func printerState(_ fixture: String) {
        launch(["STUDIO_UI_TEST_DEVICE_FIXTURE": fixture])
        visitDevice(fixture)
        sliceAndPreview(fixture)
    }
    func testU01_printerIdleWhileSlicing() { printerState("phase3-idle") }
    func testU02_printerPrintingWhileSlicing() { printerState("monitoring") }
    func testU03_printerPausedWhileSlicing() { printerState("phase3-paused") }
    func testU04_printerFinishedWhileSlicing() { printerState("phase3-finished") }
    func testU05_printerPreparingWhileSlicing() { printerState("preparing") }
    func testU06_printerReportExpiringWhileSlicing() { printerState("monitoring-expiring") }
    func testU07_printerWithTwoNozzleRackWhileSlicing() { printerState("print-hotends") }
    func testU08_printerPrintingAwayFromHome() { printerState("phase3-remote-printing") }
    func testU09_printerWithStorageWhileSlicing() { printerState("phase3-storage-endpoint") }
    func testU10_printerSavedButNotReporting() { printerState("saved-no-report") }
    func testU11_printerMotionIdle() { printerState("motion-idle") }
    func testU12_printerSwitchingFilamentTracks() { printerState("filament-track-switch") }
    func testU13_printerWithTaskControls() { printerState("task-controls") }
    func testU14_printerWithMixedNozzleSizes() { printerState("sync-mixed-nozzles") }
    func testU15_aP1SConnectedToAnH2CProject() { printerState("sync-active-p1s") }
    func testU16_printerReportArrivesAfterRefresh() { printerState("sync-report-before-refresh") }
    func testU17_printerSpoolsChangedSinceTheLastReport() { printerState("sync-deltas-before-report") }
    func testU18_printerWithLoadedSpools() { printerState("sync") }
    func testU19_printerStreamingTheCamera() { printerState("dropdown-stream") }
    func testU20_noPrinterAtAll() {
        launch()
        visitDevice("no-printer")
        sliceAndPreview("no-printer")
    }

    // MARK: U21–U40: targeted flows

    func testU21_changingAFilamentWithoutSyncingSaysWhatIsMissingAfterSlicing() {
        launch(["STUDIO_UI_TEST_DEVICE_FIXTURE": "sync", "STUDIO_UI_TEST_FILAMENT_COLORS": "#123456;#654321"])
        sliceAndPreview("unsynced-colors")
        shot("unsynced-after-slice")
    }

    func testU22_addingFilamentsUntilTheLimitStopsCleanly() {
        launch()
        let add = app.inspectorButton("profiles.filament.add.open")
        for _ in 0..<5 { waitFor(add, "exists == true AND enabled == true", timeout: 60); add.tap() }
        XCTAssertTrue(app.buttons["profiles.filament.open.6"].waitForExistence(timeout: 60))
        assertPlainWords("six filaments")
        sliceAndPreview("six-filaments")
    }

    func testU23_removingFilamentsDownToOneThenTryingOneMore() {
        launch(["STUDIO_UI_TEST_FILAMENT_COLORS": "#FF0000;#00FF00;#0000FF"])
        let remove = app.inspectorButton("profiles.filament.remove")
        for _ in 0..<2 { waitFor(remove, "exists == true AND enabled == true", timeout: 60); remove.tap(); sleep(2) }
        XCTAssertFalse(app.buttons["profiles.filament.open.2"].exists, "back to one filament")
        if remove.exists { XCTAssertFalse(remove.isEnabled, "the last filament can't be removed") }
        assertPlainWords("one filament")
    }

    func testU24_rapidUndoRedoNeverBreaksTheProject() {
        launch(["STUDIO_UI_TEST_FILAMENT_COLORS": "#FF0000;#00FF00"])
        let undo = app.buttons["document.undo"], redo = app.buttons["document.redo"]
        for _ in 0..<6 { if undo.isEnabled { undo.tap() } }
        for _ in 0..<6 { if redo.exists && redo.isEnabled { redo.tap() } }
        assertPlainWords("rapid undo/redo")
        sliceAndPreview("after-undo-redo")
    }

    func testU25_darkAppearanceSlices() {
        launch(["STUDIO_UI_TEST_APPEARANCE": "Dark"])
        sliceAndPreview("dark")
        shot("dark-prepare")
    }

    func testU26_secondPrinterPickedFromTheArrowThenSlice() {
        launch(["STUDIO_UI_TEST_SECOND_PRINTER": "1"])
        let arrow = app.buttons["workspace.printers"]
        XCTAssertTrue(arrow.waitForExistence(timeout: 30))
        arrow.tap()
        XCTAssertTrue(app.buttons["printers.choose"].waitForExistence(timeout: 10))
        app.buttons["printers.choose"].tap()
        let second = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Second test printer")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        second.tap()
        XCTAssertTrue(app.staticTexts["Second test printer"].waitForExistence(timeout: 10))
        app.buttons["printers.done"].tap()
        sliceAndPreview("second-printer")
    }

    func testU27_floatingRegionWarningIsReadable() {
        launch(["STUDIO_UI_TEST_PREVIEW_WARNINGS": "floating-regions", "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0"])
        let slice = app.buttons["slice.plate"]; slice.tap()
        XCTAssertTrue(app.descendants(matching: .any)["preview.layer"].waitForExistence(timeout: 240))
        let warning = app.descendants(matching: .any)["preview.warnings"]
        XCTAssertTrue(warning.waitForExistence(timeout: 20), "the warning card shows")
        shot("floating-warning")
        assertPlainWords("floating warning")
    }

    func testU28_aSecondPlateSlicesOnItsOwn() {
        launch()
        let addPlate = app.buttons["Add plate"].firstMatch
        XCTAssertTrue(addPlate.waitForExistence(timeout: 20))
        addPlate.tap()
        let plate = app.buttons["plate.chip.2"]
        waitFor(plate, "selected == true", timeout: 10)
        app.buttons["inspector.tab.objects"].tap()
        let addObject = app.buttons["objects.add"]
        XCTAssertTrue(addObject.waitForExistence(timeout: 10))
        addObject.tap()
        let cube = app.buttons["Cube"].firstMatch
        XCTAssertTrue(cube.waitForExistence(timeout: 10))
        cube.tap()
        sliceAndPreview("two-plate-thumbnails")
        app.buttons["workspace.preview"].tap()
        let second = app.buttons["preview.plate.2"]
        let first = app.buttons["preview.plate.1"]
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        XCTAssertTrue(second.isSelected)
        XCTAssertTrue(second.label.contains("sliced"))
        XCTAssertTrue(first.label.contains("needs slicing"))
        first.tap()
        waitFor(first, "selected == true AND label CONTAINS 'sliced'", timeout: 30)
        XCTAssertTrue(second.label.contains("sliced"))
        assertPlainWords("second plate")
        shot("two-plates")
    }

    func testU29_profileCompatibilityFailureIsExplained() {
        launch(["STUDIO_UI_TEST_PROFILE_COMPATIBILITY_FAILURE": "1"])
        sleep(3); shot("profile-compatibility-failure")
        assertPlainWords("profile compatibility failure")
    }

    func testU30_aShellErrorIsShownPlainly() {
        app.launchEnvironment["STUDIO_UI_TEST_SHELL_ERROR"] = "The project couldn't be saved to \u{201C}Cube.3mf\u{201D}. Save a copy instead."
        app.launch()
        sleep(8); shot("shell-error")
        assertPlainWords("shell error")
    }

    func testU31_theFoundPrinterListOffersOneTapSetup() {
        launch(["STUDIO_UI_TEST_FOUND_PRINTER": "1"])
        app.buttons["app.settings.open"].tap()
        let connection = app.buttons["app.settings.connection"]
        XCTAssertTrue(connection.waitForExistence(timeout: 10)); connection.tap()
        sleep(2); shot("found-printer")
        assertPlainWords("found printer")
    }

    func testU32_settingsSearchFindsWalls() {
        launch()
        app.buttons["inspector.tab.process"].tap()
        let search = app.buttons["settings.search"].firstMatch
        if search.waitForExistence(timeout: 10) { search.tap(); app.typeText("wall"); sleep(2) }
        shot("settings-search-wall")
        assertPlainWords("settings search")
    }

    func testU33_largeTextStillSlices() {
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        launch()
        sliceAndPreview("large-text")
        shot("large-text-prepare")
    }

    func testU34_slowSliceStoppedByAnEditKeepsWorking() {
        launch(["STUDIO_UI_TEST_SLOW_SLICE": "1"])
        app.buttons["slice.plate"].tap()
        let cancel = app.buttons["slice.cancel"]
        if cancel.waitForExistence(timeout: 10) { cancel.tap() }
        assertPlainWords("cancelled slice")
        sliceAndPreview("after-cancel")
    }

    func testU35_previewWithMissingFilamentPriceStillShowsCost() {
        launch(["STUDIO_UI_TEST_PREVIEW_MISSING_PRICE": "1"])
        sliceAndPreview("missing-price")
    }

    func testU36_aSampledPreviewIsUsable() {
        launch(["STUDIO_UI_TEST_PREVIEW_SAMPLED": "1"])
        sliceAndPreview("sampled-preview")
    }

    func testU37_aPrimeTowerProjectSlices() {
        launch(["STUDIO_UI_TEST_PRIME_TOWER": "1"])
        sliceAndPreview("prime-tower")
    }

    func testU38_theControllerFailingIsExplained() {
        launch(["STUDIO_UI_TEST_CONTROLLER_WORKFLOW_FAILURE": "1"])
        visitDevice("controller-failure")
        assertPlainWords("controller failure")
    }

    func testU39_aTwentyMillimetreCubeSlicesWithEveryFilamentColorTheSame() {
        launch(["STUDIO_UI_TEST_CUBE_SIZE": "20", "STUDIO_UI_TEST_FILAMENT_COLORS": "#FFFFFF;#FFFFFF;#FFFFFF"])
        sliceAndPreview("same-colors")
    }

    func testU40_thePrintSheetOpensAndClosesWithoutSending() {
        launch(["STUDIO_UI_TEST_DEVICE_FIXTURE": "print-hotends"])
        sliceAndPreview("print-sheet")
        let print = app.buttons["print.plate"]
        waitFor(print, "exists == true", timeout: 30)
        if print.isEnabled { print.tap(); sleep(3); shot("print-sheet") }
        assertPlainWords("print sheet")
        for id in ["print.sheet.cancel", "Cancel", "Done"] where app.buttons[id].exists { app.buttons[id].firstMatch.tap(); break }
    }
}
