import XCTest

/// Redesign batch B: the Prepare sidebar against the approved mockup
/// (`docs/design/redesign-mockups/Main.dc.html`, the left 420 pt panel).
/// Screenshots are attached under the mockup's names; geometry is checked
/// within ±2 pt; every state runs an accessibility audit of the sidebar.
/// No printer is contacted.
@MainActor final class StudioRedesignSidebarUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launch()
        waitEnabled(app.inspectorButton("profiles.printer.open"), timeout: 120)
        waitEnabled(app.inspectorButton("profiles.process.open"))
    }

    override func tearDown() async throws {
        app?.terminate()
        app = nil
    }

    // MARK: - Geometry, screenshots and audit

    func testProcessSearchEditsInPlaceAndClearsAcrossPages() throws {
        let field = app.processSearchField()
        let sidebar = app.scrollViews["sidebar"]
        for _ in 0..<6 where !field.isHittable { sidebar.swipeUp() }
        XCTAssertTrue(field.isHittable)
        field.tap(); field.typeText("wall loops")
        let walls = app.textFields["settings.wall_loops"]
        XCTAssertTrue(walls.waitForExistence(timeout: 15))
        XCTAssertFalse(app.textFields["settings.search"].exists, "Inline search must not open the full settings sheet")
        XCTAssertFalse(app.textFields["settings.layer_height"].exists, "Rows from unrelated pages must be filtered")
        // A landscape software keyboard can cover the first result. Submit the
        // search and verify the field is tappable before editing the value.
        if app.keyboards.firstMatch.exists { field.typeText("\n") }
        wait(walls, "exists == true AND hittable == true")
        let original = try XCTUnwrap(walls.value as? String)
        enterSidebarValue(original == "3" ? "4" : "3", in: walls)
        wait(walls, "value != '\(original)'")
        waitEnabled(app.buttons["settings.presetReset.wall_loops"])
        waitEnabled(app.buttons["document.undo"])
        app.buttons["document.undo"].tap()
        wait(walls, "value == '\(original)'")
        let filament = app.buttons["process.search.filament"]
        XCTAssertTrue(filament.exists)
        XCTAssertTrue(app.buttons["process.search.printer"].exists)
        filament.tap()
        let sheetSearch = app.textFields["settings.search"]
        XCTAssertTrue(sheetSearch.waitForExistence(timeout: 10))
        XCTAssertEqual(sheetSearch.value as? String, "wall loops", "The query must survive the scope handoff")
        // No filament setting matches "wall loops", and a picker is only shown
        // for rows that are on screen: the sheet names its scope instead.
        XCTAssertTrue(app.staticTexts["Results from filament settings"].waitForExistence(timeout: 10),
                      "The sheet says which settings it searched")
        XCTAssertFalse(app.buttons["settings.material"].exists, "No filament row is shown, so no filament picker")
        app.buttons["settings.close"].tap()
        XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 10))
        XCTAssertEqual(field.value as? String, "wall loops", "Returning preserves the inline query")
        app.buttons["process.search.clear"].tap()
        XCTAssertEqual(field.value as? String, "Search process settings")
        XCTAssertFalse(app.buttons["process.search.clear"].exists)
        attach("inline-process-search-cleared")
    }

    private var compactPanelWidth: CGFloat {
        min(400, max(300, app.windows.firstMatch.frame.width * 0.28))
    }

    private func checkPreparePanelWidths(_ sidebar: XCUIElement) {
        attach("Main-sidebar-global")

        XCTAssertEqual(sidebar.frame.width, compactPanelWidth, accuracy: 4, "The compact panel uses 28% of the window, bounded to 300–400 pt")
        let resize = app.buttons["sidebar.resize"]
        XCTAssertTrue(resize.isHittable)
        let compact = sidebar.frame.width
        resize.tap()
        XCTAssertEqual(sidebar.frame.width, 462, accuracy: 4, "Widening gives the Process panel more room")
        XCTAssertTrue(app.buttons["tool.measure"].isHittable, "The wide panel keeps Measure reachable")
        attach("Prepare-sidebar-expanded")
        resize.tap()
        XCTAssertEqual(sidebar.frame.width, compact, accuracy: 2)
    }

    func testProjectPanelWidthsAndControls() {
        addCube()
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(app.showInspector(.process))
        checkPreparePanelWidths(sidebar)
        for id in ["profiles.process.open", "process.search.toggle", "process.options", "sidebar.resize"] {
            XCTAssertTrue(app.buttons[id].isHittable, id)
        }
        attach("Prepare-sidebar-restored")

        XCTAssertTrue(app.showInspector(.printer))
        for id in ["profiles.printer.open", "profiles.plate.open", "profiles.printer.sync", "profiles.nozzle.settings"] {
            let button = app.buttons[id]
            XCTAssertTrue(button.isHittable, id)
            XCTAssertTrue(sidebar.frame.insetBy(dx: -1, dy: -1).contains(button.frame), id)
        }
        attach("Prepare-sidebar-printer")

        let slice = app.buttons["slice.plate"]
        waitEnabled(slice)
        slice.tap()
        waitEnabled(app.sliders["preview.layer"], timeout: 300)
        let edit = app.buttons["preview.results.edit"]
        waitEnabled(edit)
        edit.tap()
        let back = app.buttons["preview.results.back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10) && back.isHittable)
        XCTAssertEqual(sidebar.frame.width, compactPanelWidth, accuracy: 4, "Preview uses the compact panel width")
        XCTAssertTrue(app.sliders["preview.layer"].isHittable)
        attach("Preview-sidebar-settings")
    }

    /// The tabbed inspector (owner's pick, 10 Nov 2026: tabs, light − / +
    /// always visible, "even more compact"): four tabs, a fixed Process header
    /// and 34 pt rows. Sizes are the design system's (`StudioSize`).
    func testSidebarMatchesMockupGeometry() throws {
        addCube()
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        XCTAssertTrue(app.showInspector(.process))
        checkPreparePanelWidths(sidebar)

        // Three tabs of equal width in one row above everything; Process opens first.
        // (Printer and filaments share one panel since 11 Nov 2026.)
        let tabs = ["printer", "process", "objects"].map { app.buttons["inspector.tab." + $0] }
        XCTAssertFalse(app.buttons["inspector.tab.filaments"].exists, "Filaments are on the printer's panel")
        for tab in tabs {
            XCTAssertTrue(tab.exists, tab.identifier)
            XCTAssertGreaterThanOrEqual(tab.frame.height, 44, tab.identifier + " keeps a 44 pt target")
            XCTAssertEqual(tab.frame.width, tabs[0].frame.width, accuracy: 1, "Tabs share the width")
            XCTAssertEqual(tab.frame.minY, tabs[0].frame.minY, accuracy: 1, "Tabs sit in one row")
            XCTAssertGreaterThanOrEqual(tab.frame.minX, sidebar.frame.minX - 0.5)
            XCTAssertLessThanOrEqual(tab.frame.maxX, sidebar.frame.maxX + 0.5)
            XCTAssertLessThanOrEqual(tab.frame.maxY, sidebar.frame.minY + 1, "Tabs stay above the scrolling rows")
        }
        XCTAssertTrue(tabs[1].isSelected, "Process is the first tab shown")
        XCTAssertEqual(tabs.filter(\.isSelected).count, 1)
        let status = app.descendants(matching: .any)["inspector.status"].firstMatch
        XCTAssertTrue(status.exists, "The status strip stays under the tabs")
        XCTAssertGreaterThanOrEqual(status.frame.minY, tabs[0].frame.maxY - 1)

        // Fixed Process header: preset, search and options in one row, then the page tabs.
        let header = app.descendants(matching: .any)["process.header"]
        XCTAssertTrue(header.exists)
        XCTAssertLessThanOrEqual(header.frame.maxY, sidebar.frame.minY + 1, "The Process header does not scroll with the rows")
        let preset = app.buttons["profiles.process.open"]
        let search = app.buttons["process.search.toggle"], options = app.buttons["process.options"]
        XCTAssertEqual(preset.frame.minX - sidebar.frame.minX, 20, accuracy: 2, "The preset starts on the 20 pt inset")
        XCTAssertGreaterThanOrEqual(preset.frame.height, 40)
        for button in [search, options] {
            XCTAssertTrue(button.exists, button.identifier)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44, button.identifier)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, button.identifier)
            XCTAssertEqual(button.frame.midY, preset.frame.midY, accuracy: 2, button.identifier + " shares the preset's row")
            XCTAssertLessThanOrEqual(button.frame.maxX, sidebar.frame.maxX + 0.5, button.identifier)
        }
        XCTAssertLessThan(preset.frame.maxX, search.frame.minX + 1)
        XCTAssertLessThan(search.frame.maxX, options.frame.minX + 1)
        XCTAssertFalse(app.textFields["process.search"].exists, "The search field stays hidden until the magnifier is tapped")
        XCTAssertFalse(app.buttons["settings.preset.reset"].exists, "Nothing differs from the preset yet, so no reset arrow")
        let quality = app.buttons["settings.page.process.quality"]
        XCTAssertTrue(quality.exists)
        XCTAssertGreaterThanOrEqual(quality.frame.height, 44)
        XCTAssertTrue(quality.isSelected)
        XCTAssertLessThanOrEqual(quality.frame.maxY, sidebar.frame.minY + 1, "Page tabs belong to the fixed header")

        // Compact rows: 34 pt pitch, measured from the row labels (the row
        // containers are not exposed as elements on the iOS 27 runtime).
        let labels = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.label."))
        XCTAssertTrue(labels.firstMatch.waitForExistence(timeout: 20), "Quality rows show inline")
        let visibleLabels = labels.allElementsBoundByIndex.prefix(14).map(\.frame)
            .filter { $0.height > 0 && sidebar.frame.contains(CGPoint(x: $0.midX, y: $0.midY)) }
        let tops = visibleLabels.map(\.midY).sorted()
        XCTAssertGreaterThanOrEqual(tops.count, 4, "Several Quality rows are visible")
        let pitches = zip(tops, tops.dropFirst()).map { $1 - $0 }
        print("SIDEBAR-ROW-PITCHES \(pitches)")
        XCTAssertGreaterThanOrEqual(pitches.filter { abs($0 - 34) <= 1 }.count, 2, "Rows inside one group sit 34 pt apart: \(pitches)")
        XCTAssertTrue(pitches.allSatisfy { $0 >= 33 }, "No two rows are closer than one compact row: \(pitches)")

        // A numeric row: − value unit + on the right, ending at the panel inset.
        let field = app.textFields["settings.layer_height"]
        let minus = app.buttons["settings.layer_height.decrease"], plus = app.buttons["settings.layer_height.increase"]
        XCTAssertTrue(field.exists, "The text field keeps settings.<key>")
        XCTAssertEqual(field.value as? String, "0.2", "The field's value stays its text")
        XCTAssertTrue(minus.exists && plus.exists, "The inspector's rows carry − and + at all times")
        for sign in [minus, plus] {
            XCTAssertGreaterThanOrEqual(sign.frame.width, 28, sign.identifier)
            XCTAssertGreaterThanOrEqual(sign.frame.height, 33, sign.identifier + " is as tall as its row")
            XCTAssertEqual(sign.frame.midY, field.frame.midY, accuracy: 2, sign.identifier + " shares the value's line")
        }
        XCTAssertLessThan(minus.frame.midX, field.frame.midX, "− sits before the value")
        XCTAssertGreaterThan(plus.frame.midX, field.frame.midX, "+ sits after the value")
        XCTAssertGreaterThanOrEqual(field.frame.width, 44)
        print("SIDEBAR-VALUE field=\(field.frame) minus=\(minus.frame) plus=\(plus.frame) sidebar=\(sidebar.frame)")
        XCTAssertEqual(plus.frame.maxX, sidebar.frame.maxX - 20, accuracy: 1, "Values finish at the panel inset")
        // No Apply bar in the sidebar.
        XCTAssertFalse(app.buttons["settings.apply"].exists)
        try auditSidebar("global")

        // Printer section, laid out as Bambu Studio 2.9.1 (owner's screenshot,
        // 12 Nov 2026): printer, plate and Sync info as three tiles of one
        // height in one row on the 20 pt inset, then the Nozzle box.
        XCTAssertTrue(app.showInspector(.printer))
        let printer = app.buttons["profiles.printer.open"], plate = app.buttons["profiles.plate.open"]
        let sync = app.buttons["profiles.printer.sync"]
        XCTAssertTrue(printer.waitForExistence(timeout: 10))
        XCTAssertFalse(header.exists, "The Process header belongs to the Process and Objects tabs")
        attach("Main-sidebar-printer")
        XCTAssertGreaterThanOrEqual(printer.frame.height, 56 - 2, "The printer tile holds the cover well")
        XCTAssertLessThanOrEqual(printer.frame.height, 100, "A tile, not a tall card")
        for tile in [plate, sync] {
            XCTAssertEqual(tile.frame.minY, printer.frame.minY, accuracy: 1, tile.identifier + " shares the printer's row")
            XCTAssertEqual(tile.frame.height, printer.frame.height, accuracy: 1, tile.identifier + " is as tall as the printer tile")
        }
        XCTAssertEqual(printer.frame.minX - sidebar.frame.minX, 20, accuracy: 2)
        XCTAssertGreaterThan(plate.frame.minX, printer.frame.maxX, "The plate tile follows the printer tile")
        XCTAssertGreaterThan(sync.frame.minX, plate.frame.maxX, "Sync info is the last tile")
        XCTAssertEqual(sidebar.frame.maxX - sync.frame.maxX, 20, accuracy: 2)
        XCTAssertGreaterThanOrEqual(sync.frame.width, 44, "Sync keeps a 44 pt target")
        // The Nozzle box: size pills, then one slot per hotend. The first slot
        // of each nozzle is that nozzle's menu (size and flow); the profile
        // sheet keeps `.flow`.
        let box = app.descendants(matching: .any)["profiles.nozzle.box"].firstMatch
        XCTAssertTrue(box.exists, "The Nozzle box is shown")
        XCTAssertGreaterThan(box.frame.minY, printer.frame.maxY, "The Nozzle box sits under the tiles")
        XCTAssertTrue(app.buttons["profiles.nozzle.settings"].exists, "Nozzle settings open from the box")
        let leftNozzle = app.buttons["profiles.nozzle.1"]
        XCTAssertTrue(leftNozzle.exists)
        XCTAssertGreaterThanOrEqual(leftNozzle.frame.width, 44)
        XCTAssertGreaterThanOrEqual(leftNozzle.frame.height, 44)
        XCTAssertTrue(box.frame.insetBy(dx: -1, dy: -1).contains(leftNozzle.frame), "Slots are inside the box")
        let rightNozzle = app.buttons["profiles.nozzle.2"]
        if rightNozzle.exists {
            XCTAssertGreaterThanOrEqual(rightNozzle.frame.width, 44)
            XCTAssertEqual(rightNozzle.frame.minY, leftNozzle.frame.minY, accuracy: 1)
            XCTAssertEqual(rightNozzle.frame.width, leftNozzle.frame.width, accuracy: 2)
            XCTAssertGreaterThan(rightNozzle.frame.minX, leftNozzle.frame.maxX, "Right hotends follow the left one")
        }
        // An H2C shows seven hotends (L and six on the rack): all of them fit inside the box's
        // 12 pt padding, so the row never needs to scroll sideways and none is cut.
        let lastRack = app.descendants(matching: .any)["profiles.nozzle.slot.R6"].firstMatch
        if lastRack.exists {
            XCTAssertTrue(box.frame.insetBy(dx: 11, dy: 0).contains(lastRack.frame), "The last rack hotend is whole: \(lastRack.frame) in \(box.frame)")
        }
        XCTAssertEqual(app.buttons.matching(identifier: "profiles.nozzle.1.flow").count, 0)
        XCTAssertFalse(app.buttons["profiles.nozzle.1.flowMenu"].exists, "Flow is inside the nozzle tile's menu")
        try auditSidebar("printer")

        // Filaments tab: rows 44 with no per-row buttons; ⋯ − + in the section header at 44 × 44.
        XCTAssertTrue(app.showInspector(.filaments))
        let filament = app.buttons["profiles.filament.open"]
        XCTAssertTrue(filament.waitForExistence(timeout: 10))
        attach("Main-sidebar-filaments")
        XCTAssertEqual(filament.frame.height, 44, accuracy: 2)
        print("SIDEBAR-FILAMENT-MENU label=\(filament.label) value=\(String(describing: filament.value))")
        for id in ["profiles.filament.add.open", "profiles.filament.remove", "profiles.filament.manage"] {
            let button = app.buttons[id]
            XCTAssertTrue(button.exists, id)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44, id)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, id)
            XCTAssertLessThan(button.frame.maxY, filament.frame.minY + 1, id + " sits in the header, above the rows")
        }
        XCTAssertFalse(app.buttons["settings.filament.open"].exists, "Filament settings… is in the row's menu, not a row button")
        try auditSidebar("filaments")
    }

    // MARK: - Flows

    func testTypedValueAppliesByItselfMarksModifiedAndUndoes() throws {
        choosePage("process.strength")
        let field = app.textFields["settings.wall_loops"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let original = try XCTUnwrap(field.value as? String)
        XCTAssertEqual(original, "2")
        let pageIDs = ["quality", "strength", "speed", "support", "others"].map { "settings.page.process." + $0 }
        let beforeFrames = pageIDs.map { app.buttons[$0].frame }
        let originalValueX = field.frame.minX
        let originalLabelFrame = app.buttons["settings.label.wall_loops"].frame
        enterSidebarValue("3", in: field)
        wait(field, "value == '3'")
        // After the short wait the edit is applied: the dot and a quiet reset arrow.
        let reset = app.buttons["settings.presetReset.wall_loops"]
        XCTAssertTrue(reset.waitForExistence(timeout: 10), "The applied edit is marked as changed from the preset")
        XCTAssertEqual(field.frame.minX, originalValueX, accuracy: 1, "Reset appearing must not move the number")
        let changedLabelFrame = app.buttons["settings.label.wall_loops"].frame
        XCTAssertEqual(changedLabelFrame.minX, originalLabelFrame.minX, accuracy: 1)
        // Reset draws in 36pt but exposes its 44pt hit target: the target
        // extends 4pt beyond the label lane into the 8pt label/value gap.
        // Keep that clearance instead of equating AX bounds to drawn bounds.
        let valueBox = app.otherElements["settings.value.wall_loops"]
        XCTAssertTrue(valueBox.exists)
        XCTAssertGreaterThanOrEqual(valueBox.frame.minX - reset.frame.maxX, 4,
                                    "Reset's hit target stays clear of the fixed value column")
        XCTAssertLessThanOrEqual(changedLabelFrame.maxX, reset.frame.minX,
                                 "Reset stays beside the label without covering it")
        XCTAssertEqual(changedLabelFrame.height, originalLabelFrame.height, accuracy: 1,
                       "This short setting name stays on one line when Reset appears")
        let label = app.buttons["settings.label.wall_loops"]
        XCTAssertTrue((label.value as? String ?? "").contains("changed from preset"))
        wait(app.buttons["settings.page.process.strength"], "value CONTAINS 'changed from preset'")
        let strip = app.scrollViews["settings.pages"]
        XCTAssertTrue(strip.exists)
        for (offset, id) in pageIDs.enumerated() {
            let tab = app.buttons[id]
            XCTAssertTrue(tab.exists, id)
            XCTAssertTrue(strip.frame.insetBy(dx: -1, dy: -1).contains(tab.frame), "Fully visible tab: " + id)
            XCTAssertGreaterThanOrEqual(tab.frame.width, 44, id)
            XCTAssertGreaterThanOrEqual(tab.frame.height, 44, id)
            XCTAssertEqual(tab.frame.minX, beforeFrames[offset].minX, accuracy: 1, "Modified dots do not shift pages")
        }
        XCTAssertTrue(app.inspectorButton("settings.preset.reset").isEnabled)
        // The preset shows the "Edited" chip (spoken as "changed from preset"), no "* " prefix.
        wait(app.inspectorButton("profiles.process.open"), "value CONTAINS 'changed from preset'")
        XCTAssertFalse((app.inspectorButton("profiles.process.open").value as? String ?? "").hasPrefix("* "))
        attach("Main-sidebar-modified")
        try auditSidebar("modified")

        // One undo step restores it.
        waitEnabled(app.buttons["document.undo"])
        app.buttons["document.undo"].tap()
        wait(field, "value == '2'")
        XCTAssertTrue(reset.waitForNonExistence(timeout: 10))
    }

    func testTypedDraftReplacementsCollapseIntoOneUndoStep() throws {
        choosePage("process.strength")
        let field = app.textFields["settings.wall_loops"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        wait(app.otherElements["numeric.keypad"], "exists == true")
        app.buttons["numeric.key.3"].tap()
        wait(field, "value == '3'")
        app.buttons["numeric.key.delete"].tap(); app.buttons["numeric.key.4"].tap()
        wait(field, "value == '4'")
        app.buttons["numeric.key.delete"].tap(); app.buttons["numeric.key.5"].tap()
        wait(field, "value == '5'")
        XCTAssertFalse(app.buttons["settings.presetReset.wall_loops"].exists,
                       "Focused replacement values remain a draft until editing ends")
        app.buttons["numeric.done"].tap()
        wait(app.otherElements["numeric.keypad"], "exists == false")
        XCTAssertTrue(app.buttons["settings.presetReset.wall_loops"].waitForExistence(timeout: 10))
        waitEnabled(app.buttons["document.undo"])
        app.buttons["document.undo"].tap()
        wait(field, "value == '2'")
    }

    func testPresetResetClearsAllMarks() throws {
        choosePage("process.strength")
        let field = app.textFields["settings.wall_loops"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        enterSidebarValue("3", in: field)
        XCTAssertTrue(app.buttons["settings.presetReset.wall_loops"].waitForExistence(timeout: 10))
        let resetAll = app.inspectorButton("settings.preset.reset")
        waitEnabled(resetAll)
        resetAll.tap()
        XCTAssertTrue(app.buttons["settings.presetReset.wall_loops"].waitForNonExistence(timeout: 15))
        wait(field, "value == '2'")
        // The quiet reset arrow goes with the last change, and so does the Edited chip.
        wait(resetAll, "exists == false")
        XCTAssertFalse(app.inspectorButton("profiles.process.open").value.map { "\($0)" }?.contains("changed from preset") == true)
    }

    func testRowResetGoesBackToThePresetValue() throws {
        choosePage("process.strength")
        let field = app.textFields["settings.wall_loops"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        enterSidebarValue("1", in: field)
        wait(field, "value == '1'")
        let reset = app.buttons["settings.presetReset.wall_loops"]
        XCTAssertTrue(reset.waitForExistence(timeout: 10))
        reset.tap()
        wait(field, "value == '2'")
        XCTAssertTrue(reset.waitForNonExistence(timeout: 10))
    }

    func testAdvancedOffHidesEmptyPages() throws {
        // Advanced settings is a check mark in the Process options menu.
        XCTAssertEqual(app.advancedSettingsOn(), true, "Advanced settings starts on")
        XCTAssertTrue(app.buttons["settings.page.process.speed"].exists)
        XCTAssertTrue(app.setAdvancedSettings(false))
        // Speed has only Advanced rows: its page goes away instead of saying No Results.
        XCTAssertTrue(app.buttons["settings.page.process.speed"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.advancedSettingsOn(), false, "The menu shows Advanced settings off")
        attach("Main-sidebar-advanced-off")
        for page in ["process.quality", "process.strength", "process.support", "process.others"] {
            let tab = app.buttons["settings.page." + page]
            guard tab.exists else { continue }
            choosePage(page)
            // Each remaining page shows at least one setting label (rows are typed queries,
            // not their containers, which XCUITest may flatten).
            let labels = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.label."))
            XCTAssertTrue(labels.firstMatch.waitForExistence(timeout: 5), "Page \(page) shows rows with Advanced off")
        }
        try auditSidebar("advanced-off")
        XCTAssertTrue(app.setAdvancedSettings(true))
        XCTAssertTrue(app.buttons["settings.page.process.speed"].waitForExistence(timeout: 5))
    }

    func testFilamentPlusAddsInOneTapAndMinusRemovesTheLastFilament() throws {
        let add = app.inspectorButton("profiles.filament.add.open")
        waitEnabled(add)
        add.tap()
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").waitForExistence(timeout: 30), "+ adds a filament without a sheet")
        XCTAssertFalse(app.buttons["profiles.apply"].exists, "No review sheet for a compatible copy")
        XCTAssertTrue(app.descendants(matching: .any)["profiles.filament.color.2"].exists, "The new row has its colour swatch")
        attach("Main-sidebar-two-filaments")
        // − removes it at once and offers Undo.
        let remove = app.buttons["profiles.filament.remove"]
        waitEnabled(remove)
        remove.tap()
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").waitForNonExistence(timeout: 30))
        // The app's one Undo banner (`undo.banner`), shown in the sidebar here.
        let undo = app.buttons["undo.banner.undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        waitEnabled(undo)
        undo.tap()
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").waitForExistence(timeout: 30), "Undo brings the filament back")

        // With an object on the plate, − still removes the last filament
        // (desktop: its objects move to filament 1) and Undo brings it back.
        addCube()
        XCTAssertTrue(app.showInspector(.filaments), "The filament list is on its own tab")
        let removeWithObjects = app.buttons["profiles.filament.remove"]
        waitEnabled(removeWithObjects)
        removeWithObjects.tap()
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").waitForNonExistence(timeout: 30), "− removes the last filament with objects too")
        let banner = app.descendants(matching: .any)["undo.banner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 5))
        XCTAssertTrue(banner.label.hasPrefix("Removed filament 2"), banner.label)
        let undoAgain = app.buttons["undo.banner.undo"]
        waitEnabled(undoAgain)
        undoAgain.tap()
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").waitForExistence(timeout: 30), "Undo brings it back")
        // One filament always stays.
        removeWithObjects.tap()
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").waitForNonExistence(timeout: 30))
        wait(app.buttons["profiles.filament.remove"], "enabled == false")
    }

    func testObjectsScopeListsObjectsWithFilamentAndShow() throws {
        let add = app.inspectorButton("profiles.filament.add.open")
        waitEnabled(add)
        add.tap()
        XCTAssertTrue(app.inspectorButton("profiles.filament.open.2").waitForExistence(timeout: 30))
        addCube()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "project.object.")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30))
        let id = String(row.identifier.dropFirst("project.object.".count))
        XCTAssertGreaterThanOrEqual(row.frame.height, 52 - 2)
        attach("Main-sidebar-objects")
        try auditSidebar("objects")

        // The filament chip menu changes the object's filament.
        let chip = app.descendants(matching: .any)["object.filament." + id]
        XCTAssertEqual(chip.value as? String, "Filament 1")
        chip.tap()
        let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "2 ·")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        second.tap()
        wait(chip, "value == 'Filament 2'", timeout: 30)

        // The eye toggles printable.
        let eye = app.buttons["object.printable." + id]
        XCTAssertTrue(eye.label.hasPrefix("Printable"))
        waitEnabled(eye)
        eye.tap()
        wait(eye, "label BEGINSWITH 'Not printed'", timeout: 30)
        waitEnabled(eye)
        eye.tap()
        wait(eye, "label BEGINSWITH 'Printable'", timeout: 30)

        // The … menu stays visible and reachable.
        let more = app.buttons["object.menu." + id]
        XCTAssertTrue(more.isHittable)
        XCTAssertGreaterThanOrEqual(more.frame.width, 44)

        // Selecting an object exposes the same Process pages immediately.
        // No Add Setting picker and no pre-existing override are required.
        row.tap()
        let settings = app.buttons["object.settings." + id]
        XCTAssertTrue(settings.exists)
        settings.tap()
        attach("Main-sidebar-scoped-settings-open")
        let scopedPages = app.scrollViews["settings.pages"]
        XCTAssertTrue(scopedPages.waitForExistence(timeout: 10))
        wait(scopedPages, "hittable == true", timeout: 10)
        choosePage("process.strength")
        let field = app.textFields["settings.wall_loops"]
        for _ in 0..<5 where !field.isHittable { app.scrollViews["sidebar"].swipeUp() }
        XCTAssertTrue(field.waitForExistence(timeout: 10)); XCTAssertTrue(field.isHittable)
        let original = field.value as? String ?? ""
        field.tap(); app.typeKey("a", modifierFlags: .command); field.typeText("7")
        if app.buttons["numeric.done"].exists { app.buttons["numeric.done"].tap() }
        wait(field, "value == '7'", timeout: 30)
        let reset = app.buttons["settings.presetReset.wall_loops"]
        XCTAssertTrue(reset.waitForExistence(timeout: 30))
        attach("Main-sidebar-object-process-settings")
        reset.tap()
        wait(field, "value == '\(original)'", timeout: 30)
        XCTAssertTrue(settings.exists, "Settings remains available after the last override is removed")
        XCTAssertTrue(reset.waitForNonExistence(timeout: 30))

        choosePage("process.quality")
        let height = app.textFields["settings.layer_height"]
        wait(height, "exists == true AND hittable == true")
        let viewport = app.scrollViews["sidebar"].frame
        let fullyVisibleUnits = app.staticTexts.matching(NSPredicate(format: "label == 'mm'"))
            .allElementsBoundByIndex.filter { viewport.contains($0.frame) && !$0.frame.isEmpty }
        XCTAssertFalse(fullyVisibleUnits.isEmpty, "Audit unit labels fully inside the scrolling viewport")
        attach("Main-sidebar-object-quality-units")
        try auditSidebar("object-quality-units")
    }

    func testSearchSettingsOpensTheSheetWithSearchFocused() throws {
        // Search all settings… is in the Process options menu (and on ⌘F).
        let options = app.buttons["process.options"]
        waitEnabled(options)
        XCTAssertEqual(options.label, "Process options")
        XCTAssertTrue(app.openAllSettingsSearch())
        let field = app.textFields["settings.search"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        wait(field, "hasKeyboardFocus == true", timeout: 10)
        XCTAssertTrue(app.buttons["settings.apply"].exists, "The full sheet keeps Apply")
        XCTAssertTrue(app.buttons["settings.discard"].exists, "The full sheet keeps Revert")
        attach("Main-settings-sheet-search")
        app.buttons["settings.close"].tap()
        XCTAssertTrue(app.buttons["settings.close"].waitForNonExistence(timeout: 10))
    }

    func testLargeTextStacksEachLabelAboveItsField() throws {
        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        // At accessibility sizes the sidebar is the Print setup sheet.
        let toggle = app.buttons["sidebar.toggle"]
        waitEnabled(toggle, timeout: 120)
        toggle.tap()
        let sidebar = app.scrollViews["sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 15))
        let tabs = app.buttons["settings.pages.menu"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 15))
        // The three tabs, the preset row and the page menu are fixed above the rows.
        XCTAssertTrue(tabs.isHittable, "The page menu needs no scrolling at the largest text size")
        for tab in ["printer", "process", "objects"] {
            let button = app.buttons["inspector.tab." + tab]
            XCTAssertTrue(button.exists && button.isHittable, tab + " tab is reachable at the largest text size")
        }
        func page(_ id: String, label: String) -> XCUIElement {
            let identified = app.buttons["settings.page." + id]
            return identified.exists ? identified : app.buttons[label].firstMatch
        }
        tabs.tap()
        let support = page("process.support", label: "Support")
        XCTAssertTrue(support.waitForExistence(timeout: 5))
        support.tap()
        XCTAssertEqual(tabs.value as? String, "Support")
        tabs.tap()
        let quality = page("process.quality", label: "Quality")
        XCTAssertTrue(quality.waitForExistence(timeout: 5)); quality.tap()
        XCTAssertEqual(tabs.value as? String, "Quality")
        // Advanced settings is a check mark in the Process options menu.
        XCTAssertTrue(app.setAdvancedSettings(false))
        tabs.tap()
        XCTAssertFalse(page("process.speed", label: "Speed").exists, "Advanced-only page is filtered from the menu")
        XCTAssertTrue(page("process.quality", label: "Quality").exists)
        page("process.quality", label: "Quality").tap()
        XCTAssertTrue(app.setAdvancedSettings(true))
        tabs.tap()
        XCTAssertTrue(page("process.speed", label: "Speed").waitForExistence(timeout: 5))
        page("process.quality", label: "Quality").tap()
        // The first numeric Quality row that is fully below the pinned header.
        func box(_ key: String) -> XCUIElement { app.textFields["settings." + key] }
        let keys = ["layer_height", "initial_layer_print_height", "line_width"]
        func visibleKey() -> String? {
            keys.first { key in
                let field = box(key)
                return field.exists && field.frame.minY >= tabs.frame.maxY - 1 && field.frame.maxY <= sidebar.frame.maxY + 1
            }
        }
        for _ in 0..<10 where visibleKey() == nil {
            let from = sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.9))
            from.press(forDuration: 0.05, thenDragTo: sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.65)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        let key = try XCTUnwrap(visibleKey(), "A numeric Quality row is reachable at AX3")
        let label = app.buttons["settings.label." + key]
        let field = box(key)
        attach("Main-sidebar-ax3")
        XCTAssertLessThanOrEqual(label.frame.maxY, field.frame.minY + 1, "The label sits above its field")
        XCTAssertTrue(sidebar.frame.insetBy(dx: -1, dy: -1).contains(field.frame), "The whole value box is visible")
        XCTAssertGreaterThanOrEqual(field.frame.width, 44, "The compact editor keeps its touch target at AX3")
        XCTAssertGreaterThanOrEqual(field.frame.height, 44)
        // The inspector's rows carry light − / + signs at every text size.
        for id in ["settings.\(key).decrease", "settings.\(key).increase"] {
            XCTAssertTrue(app.buttons[id].exists, id + " stays beside the value at AX3")
            XCTAssertTrue(sidebar.frame.insetBy(dx: -1, dy: -1).contains(app.buttons[id].frame), id + " stays inside the sheet")
        }
        var clipped: [String] = []
        let tabStrip = app.scrollViews["settings.pages"]
        let tabStripFrame = tabStrip.exists ? tabStrip.frame : nil
        try app.performAccessibilityAudit(for: [.textClipped]) { issue in
            guard let element = issue.element, sidebar.frame.contains(CGPoint(x: element.frame.midX, y: element.frame.midY)) else { return true }
            // Allowed exception: an element cut by a scroll view's edge (a row
            // half-scrolled out of the sheet, or a page tab at the end of the
            // horizontal tab strip) is scroll clipping, not truncated text.
            let viewport = element.identifier.hasPrefix("settings.page.") ? (tabStripFrame ?? sidebar.frame) : sidebar.frame
            guard viewport.insetBy(dx: -1, dy: -1).contains(element.frame) else { return true }
            // Allowed exception (same as the canvas batch's value boxes): the
            // numeric value box's text field. Its width scales with
            // @ScaledMetric, but the audit's UITextField heuristic flags it;
            // the AX3 screenshot shows the whole value and unit.
            // Two or three rows fit the sheet now, so this covers each of them.
            if element.elementType == .textField, element.identifier.hasPrefix("settings.") { return true }
            clipped.append("\(element.identifier) \(element.label) \(element.frame)")
            return true
        }
        XCTAssertTrue(clipped.isEmpty, clipped.joined(separator: ", "))
    }

    // MARK: - Helpers

    /// Touch entry replaces the selected value; ending focus preserves the
    /// sidebar's existing delayed commit and single-Undo contract.
    private func enterSidebarValue(_ value: String, in field: XCUIElement) {
        field.tap()
        wait(app.otherElements["numeric.keypad"], "exists == true")
        for character in value {
            let key = character == "." ? "decimal" : String(character)
            let button = app.buttons["numeric.key." + key]
            waitEnabled(button)
            button.tap()
        }
        wait(field, "value == '\(value)'")
        app.buttons["numeric.done"].tap()
        wait(app.otherElements["numeric.keypad"], "exists == false")
    }

    private func addCube() {
        let objects = app.buttons["inspector.tab.objects"]
        waitEnabled(objects)
        objects.tap()
        let add = app.buttons["objects.add"]
        waitEnabled(add)
        add.tap()
        let cube = app.buttons["Cube"]
        XCTAssertTrue(cube.waitForExistence(timeout: 5))
        cube.tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "project.object.")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60))
        // Stay on the Objects tab: its header names the object, not the preset.
        waitEnabled(app.buttons["objects.add"])
    }

    private func choosePage(_ page: String) {
        let tab = app.buttons["settings.page." + page]
        XCTAssertTrue(tab.waitForExistence(timeout: 10), page)
        if !tab.isHittable { app.scrollViews["settings.pages"].swipeLeft() }
        tab.tap()
        wait(tab, "selected == true", timeout: 5)
    }

    private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 60) {
        wait(element, "exists == true AND enabled == true", timeout: timeout)
    }

    private func wait(_ element: XCUIElement, _ format: String, timeout: TimeInterval = 15,
                      file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        XCTAssertEqual(result, .completed, "\(element.identifier) never matched \(format)", file: file, line: line)
    }

    private func attach(_ name: String) {
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            let marker = FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt")
            try? name.write(to: marker, atomically: true, encoding: .utf8)
            sleep(3)
        }
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Audits the screen and keeps only issues inside the sidebar, which this
    /// batch owns. Allowed exceptions, each with its reason:
    /// - contrast on the hidden `ColorPicker` well over a filament chip (it is
    ///   drawn at 2 % opacity on purpose; the chip itself carries the colour);
    /// - contrast on the printer card (its photo is sampled with its name) and on the
    ///   one-letter "L"/"R" detail, which uses the batch-0 `textMuted` token ("nearly passed");
    /// - dynamic type on the native segmented extruder pickers and the system
    ///   `Toggle` (UIKit controls that scale themselves).
    private func auditSidebar(_ state: String) throws {
        let sidebar = app.scrollViews["sidebar"].frame
        var kept: [String] = []
        try app.performAccessibilityAudit(for: [.contrast, .dynamicType, .elementDetection, .hitRegion,
                                                .sufficientElementDescription, .textClipped, .trait]) { issue in
            guard let element = issue.element else { return true }
            let frame = element.frame
            // Other batches own everything outside the sidebar.
            guard !frame.isEmpty, sidebar.intersects(frame), sidebar.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return true }
            // A glyph cut by the scroll viewport/rounded edge has no complete
            // rendered sample for a contrast calculation. Keep other audits,
            // and audit these same units fully visible in the scoped form below.
            if issue.auditType == .contrast,
               element.elementType == .staticText || element.elementType == .textField,
               !sidebar.insetBy(dx: -0.5, dy: -0.5).contains(frame) { return true }
            if element.identifier.hasPrefix("profiles.filament.color.") { return true }
            // The printer card shows the printer's photo; the audit samples the photo with the name.
            if issue.auditType == .contrast && element.identifier == "profiles.printer.open" { return true }
            if issue.auditType == .contrast && element.label == "Bambu Lab H2C" && frame.height >= 100 { return true }
            // The one-letter nozzle side ("L"/"R") in a menu field's detail is the batch-0
            // `textMuted` token (5.96 : 1 on `surface`); the audit reports it as "nearly passed".
            if issue.auditType == .contrast && issue.compactDescription.contains("nearly passed") && frame.width < 12 { return true }
            // A filament chip's number is black or white by WCAG luminance against the chip's own
            // colour (StudioMaterialColors.usesDarkForeground); the audit samples the tiny glyph.
            if issue.auditType == .contrast && Int(element.label) != nil && frame.width <= 16 { return true }
            if issue.auditType == .dynamicType && (element.elementType == .segmentedControl || element.elementType == .switch) {
                return true
            }
            // The unit of a switched-off row ("layers" under Skirt loops 0, "mm" under Brim type Auto) is
            // dimmed with the rest of its row on purpose. Text of an inactive control has no contrast
            // requirement (WCAG 1.4.3); only text the audit itself reports as not enabled is let through.
            if issue.auditType == .contrast && element.elementType == .staticText && !element.isEnabled { return true }
            kept.append("\(issue.auditType): \(element.identifier) \(element.label) \(element.frame) — \(issue.compactDescription) [\(issue.detailedDescription)]")
            return true
        }
        if !kept.isEmpty {
            let report = XCTAttachment(string: kept.joined(separator: "\n"))
            report.name = "sidebar-audit-" + state
            report.lifetime = .keepAlways
            add(report)
            XCTFail("Sidebar accessibility audit (\(state)): " + kept.joined(separator: "; "))
        }
    }
}
