import XCTest
@testable import Studio

final class StudioSettingsFormMetricsTests: XCTestCase {
    func testSharedUnitLaneReservesTheMenuTargetAndKeepsAllPaintedWidthsEqual() {
        for (text, indicator) in [(CGFloat(30), CGFloat(11)), (CGFloat(78), CGFloat(26))] {
            let lane = StudioSettingsFormMetrics.reservedUnitWidth(textWidth: text, indicatorWidth: indicator)
            XCTAssertGreaterThanOrEqual(lane - 5, 44, "Two-choice unit menus retain a complete touch target")
            XCTAssertGreaterThanOrEqual(lane - 5, text + indicator + 8)
            let numeric = StudioSettingsFormMetrics.numericControlWidth(valueWidth: 58, passiveUnitWidth: lane)
            let menu = StudioSettingsFormMetrics.compactControlWidth(availableWidth: 380, preferredWidth: numeric)
            XCTAssertEqual(numeric, menu, "Numeric, unitless, nullable and dropdown fields share one painted width")
            XCTAssertEqual(StudioSettingsFormMetrics.compactControlWidth(availableWidth: 170, preferredWidth: numeric), 170)
        }
    }

    func testPaintedNumericWidthContainsBothFullStepperTargets() {
        let clearance = (StudioSize.stepperHitWidth - StudioSize.stepperDrawnWidth) / 2
        let value: CGFloat = 58
        let lane: CGFloat = 54
        let width = StudioSettingsFormMetrics.numericControlWidth(valueWidth: value, passiveUnitWidth: lane)
        let minusStart = clearance - clearance
        let minusEnd = minusStart + StudioSize.stepperHitWidth
        let editorStart = clearance + StudioSize.stepperDrawnWidth + clearance
        let plusStart = editorStart + value + lane - clearance
        XCTAssertEqual(minusStart, 0, "The minus hit target starts inside the paint, not five points outside it")
        XCTAssertEqual(minusEnd, editorStart, "The full minus target stops before the numeric editor")
        XCTAssertEqual(plusStart + StudioSize.stepperHitWidth, width, "The plus hit target ends at the painted trailing edge")
        XCTAssertEqual(StudioSettingsFormMetrics.compactControlWidth(availableWidth: 380, preferredWidth: width), width,
                       "The dropdown uses the same full painted/accessibility width")
    }

    func testNullableNumbersStayUnknownUntilTheUserEntersAValue() {
        for type in ["int", "float", "percent", "float_or_percent"] {
            XCTAssertEqual(StudioSettingsNumericText.displayed("nil", type: type, nullable: true), "N/A")
            XCTAssertEqual(StudioSettingsNumericText.stored("N/A", type: type, nullable: true, previous: "nil"), "nil",
                           "Focus and dismissal must not fill an unknown setting")
            XCTAssertEqual(StudioSettingsNumericText.stored("nil", type: type, nullable: true, previous: "120"), "nil")
            let entered = StudioSettingsNumericText.stored("120", type: type, nullable: true, previous: "nil")
            XCTAssertEqual(entered, type == "percent" ? "120%" : "120")
            XCTAssertEqual(StudioSettingsNumericText.displayed(entered, type: type, nullable: true), "120")
            XCTAssertEqual(StudioSettingsNumericText.stored("N/A", type: type, nullable: true, previous: entered), "nil")
        }
        XCTAssertEqual(StudioSettingsNumericText.stored("75", type: "float_or_percent", nullable: true, previous: "50%"), "75%")
        XCTAssertEqual(StudioSettingsNumericText.stored("-", type: "float", nullable: true, previous: "nil"), "-",
                       "Invalid input remains visible for existing validation instead of being replaced")
    }

    func testProcessInspectorKeepsReadableInputBesideIndependentRevertTarget() {
        let metrics = StudioSettingsFormMetrics(contentWidth: 400 - 32, minimumControlWidth: 187, accessibility: false)
        XCTAssertFalse(metrics.labelsAbove)
        XCTAssertGreaterThanOrEqual(metrics.labelWidth, 112)
        let cell = metrics.cellWidth(columns: 1)
        XCTAssertGreaterThanOrEqual(StudioSettingsFormMetrics.controlWidth(in: cell), 187)
        XCTAssertEqual(StudioSettingsFormMetrics.revertWidth, 44)
        XCTAssertEqual(metrics.labelWidth + StudioSettingsFormMetrics.labelSpacing + cell, metrics.contentWidth, accuracy: 0.001)
        XCTAssertEqual(StudioSettingsFormMetrics.controlWidth(in: cell) + StudioSettingsFormMetrics.revertSpacing
                       + StudioSettingsFormMetrics.revertWidth, cell, accuracy: 0.001)
    }

    func testWideFilamentSheetFitsTemperaturePairInSharedValueColumn() {
        let metrics = StudioSettingsFormMetrics(contentWidth: 720 - 32, minimumControlWidth: 187, accessibility: false)
        let columns = metrics.columns(itemCount: 2, minimumControlWidth: 154, accessibility: false)
        XCTAssertFalse(metrics.labelsAbove)
        XCTAssertEqual(columns, 2)
        let cell = metrics.cellWidth(columns: columns)
        XCTAssertGreaterThanOrEqual(StudioSettingsFormMetrics.controlWidth(in: cell), 154)
        let valueStart = metrics.labelWidth + StudioSettingsFormMetrics.labelSpacing
        let otherLayersStart = valueStart + cell + StudioSettingsFormMetrics.columnSpacing
        XCTAssertGreaterThan(otherLayersStart, valueStart + cell)
        XCTAssertEqual(otherLayersStart + cell, metrics.contentWidth, accuracy: 0.001)
    }

    func testNarrowTemperaturePairStacksWithinExistingValueColumn() {
        let metrics = StudioSettingsFormMetrics(contentWidth: 400 - 32, minimumControlWidth: 187, accessibility: false)
        let columns = metrics.columns(itemCount: 2, minimumControlWidth: 154, accessibility: false)
        XCTAssertFalse(metrics.labelsAbove, "A paired row must not move its label or first value to another column.")
        XCTAssertEqual(columns, 1)
        XCTAssertGreaterThanOrEqual(StudioSettingsFormMetrics.controlWidth(in: metrics.cellWidth(columns: columns)), 154)
    }

    func testCompactAndAccessibilityLayoutsPreserveFullWidthValues() {
        for (width, accessibility) in [(CGFloat(288), false), (CGFloat(688), true)] {
            let metrics = StudioSettingsFormMetrics(contentWidth: width, minimumControlWidth: 187, accessibility: accessibility)
            XCTAssertTrue(metrics.labelsAbove)
            XCTAssertEqual(metrics.valueWidth, width)
            let columns = metrics.columns(itemCount: 2, minimumControlWidth: 154, accessibility: accessibility)
            XCTAssertEqual(columns, 1)
            XCTAssertGreaterThanOrEqual(StudioSettingsFormMetrics.controlWidth(in: metrics.cellWidth(columns: columns)), 187)
        }
    }

    func testRowsWithDifferentControlTypesDoNotReallocateLabelWidth() {
        let metrics = StudioSettingsFormMetrics(contentWidth: 688, minimumControlWidth: 187, accessibility: false)
        let labelBoundary = metrics.labelWidth + StudioSettingsFormMetrics.labelSpacing
        for controlWidth in [CGFloat(51), 154, 160, 187] {
            let columns = metrics.columns(itemCount: 1, minimumControlWidth: controlWidth, accessibility: false)
            XCTAssertEqual(columns, 1)
            XCTAssertEqual(labelBoundary + metrics.cellWidth(columns: columns), metrics.contentWidth, accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(StudioSettingsFormMetrics.controlWidth(in: metrics.cellWidth(columns: columns)), controlWidth)
        }
    }

    func testSheetInsetsKeepSingleAndPairedControlsInsideThePanel() {
        // Actual 720-point sheet: 16-point panel insets and one 16-point row inset.
        let rowInset: CGFloat = 16
        let metrics = StudioSettingsFormMetrics(contentWidth: 720 - 32 - rowInset,
            minimumControlWidth: 176, accessibility: false)
        XCTAssertEqual(metrics.controlOrigin, 216)
        let columns = metrics.columns(itemCount: 2, minimumControlWidth: 176, accessibility: false)
        XCTAssertEqual(columns, 2, "AMS Load/Unload and paired temperatures fit beside their label")
        let cell = metrics.cellWidth(columns: columns)
        XCTAssertGreaterThanOrEqual(StudioSettingsFormMetrics.controlWidth(in: cell), 176)
        XCTAssertEqual(rowInset + metrics.controlOrigin + 2 * cell + StudioSettingsFormMetrics.columnSpacing,
                       720 - 32, accuracy: 0.001)
        XCTAssertEqual(metrics.controlOrigin + metrics.cellWidth(columns: 1), metrics.contentWidth, accuracy: 0.001)
    }

    func testWiderPairsUseFullRowBeforeFallingBackToOneColumn() {
        let metrics = StudioSettingsFormMetrics(contentWidth: 672, minimumControlWidth: 176, accessibility: false)
        let nullableBox: CGFloat = 206
        XCTAssertEqual(metrics.columns(itemCount: 2, minimumControlWidth: nullableBox, accessibility: false), 1)
        let fullRowColumns = metrics.columns(itemCount: 2, minimumControlWidth: nullableBox,
            accessibility: false, availableWidth: metrics.contentWidth)
        XCTAssertEqual(fullRowColumns, 2)
        let cell = metrics.cellWidth(columns: fullRowColumns, availableWidth: metrics.contentWidth)
        XCTAssertGreaterThanOrEqual(StudioSettingsFormMetrics.controlWidth(in: cell), nullableBox)
        XCTAssertEqual(2 * cell + StudioSettingsFormMetrics.columnSpacing, metrics.contentWidth, accuracy: 0.001)
        XCTAssertEqual(metrics.columns(itemCount: 2, minimumControlWidth: nullableBox,
            accessibility: true, availableWidth: metrics.contentWidth), 1)
    }

    func testRowIndentationAndRevertVisibilityCannotChangeTheSheetColumn() {
        let metrics = StudioSettingsFormMetrics(contentWidth: 672, minimumControlWidth: 176, accessibility: false)
        let labelOrigin: CGFloat = 16
        let ordinary = labelOrigin + metrics.controlOrigin
        let indented = labelOrigin + 12 + (metrics.labelWidth - 12) + StudioSettingsFormMetrics.labelSpacing
        XCTAssertEqual(ordinary, indented, accuracy: 0.001, "Subline indentation stays inside the label column")
        let cell = metrics.cellWidth(columns: 1)
        let resetOrigin = ordinary + StudioSettingsFormMetrics.controlWidth(in: cell) + StudioSettingsFormMetrics.revertSpacing
        XCTAssertEqual(resetOrigin + StudioSettingsFormMetrics.revertWidth, labelOrigin + metrics.contentWidth, accuracy: 0.001)
    }

    func testNumericMinimumIncludesTheValueComponentsActualMinimumAndHitFrames() {
        let minimum = StudioSettingsFormMetrics.numericControlWidth(valueWidth: 44)
        XCTAssertEqual(minimum, 181, "StudioValueField itself requires a 54-point value, plus full stepper hit extents")
        let metrics = StudioSettingsFormMetrics(contentWidth: 672, minimumControlWidth: minimum, accessibility: false)
        let columns = metrics.columns(itemCount: 2, minimumControlWidth: minimum, accessibility: false)
        XCTAssertEqual(columns, 2)
        let cell = metrics.cellWidth(columns: columns)
        let control = StudioSettingsFormMetrics.controlWidth(in: cell)
        XCTAssertGreaterThanOrEqual(control, minimum)
        // The right stepper ends at the complete minimum control extent. The
        // independent Revert target begins after that extent and its gap.
        XCTAssertGreaterThanOrEqual(control + StudioSettingsFormMetrics.revertSpacing - minimum, 4)
        XCTAssertEqual(StudioSettingsFormMetrics.numericControlWidth(valueWidth: 54, suffixWidth: 80), 222,
                       "The mode menu replaces the unit slot and clears the plus hit target")
    }

}

final class StudioEmbeddedSettingsMetricsTests: XCTestCase {
    func testDefaultSidebarFitsInlineControlsAndReservesResetOnStackedRows() {
        let layout = StudioEmbeddedSettingsMetrics(panelWidth: 420, accessibility: false)
        XCTAssertFalse(layout.labelsAbove)
        XCTAssertEqual(layout.contentWidth, 380)
        XCTAssertEqual(layout.maximumInlineControlWidth, 260)
        XCTAssertEqual(layout.stackedLabelWidth + StudioEmbeddedSettingsMetrics.resetSpacing
            + StudioEmbeddedSettingsMetrics.resetWidth, layout.contentWidth, accuracy: 0.001)
        for minimum in [CGFloat(51), 168, 170, 180] { XCTAssertFalse(layout.stacks(minimumControl: minimum)) }
    }

    func testWideSidebarFitsLongControlsAndVeryNarrowSidebarStacks() {
        let wide = StudioEmbeddedSettingsMetrics(panelWidth: 500, accessibility: false)
        XCTAssertEqual(wide.maximumInlineControlWidth, 340)
        XCTAssertFalse(wide.stacks(minimumControl: 260))
        let narrow = StudioEmbeddedSettingsMetrics(panelWidth: 320, accessibility: false)
        XCTAssertEqual(narrow.maximumInlineControlWidth, 160)
        XCTAssertTrue(narrow.stacks(minimumControl: 170))
        XCTAssertFalse(narrow.stacks(minimumControl: StudioEmbeddedSettingsMetrics.switchMinimum))
    }

    func testNarrowSidebarUsesTheMeasuredCompactControlBeforeStacking() {
        let layout = StudioEmbeddedSettingsMetrics(panelWidth: 363, accessibility: false)
        let numeric = StudioSettingsFormMetrics.compactNumericControlWidth(valueWidth: 58, passiveUnitWidth: 60)
        XCTAssertFalse(layout.labelsAbove)
        XCTAssertEqual(numeric, 196)
        XCTAssertEqual(layout.maximumInlineControlWidth, 203)
        XCTAssertFalse(layout.stacks(minimumControl: numeric))
        XCTAssertTrue(layout.stacks(minimumControl: 204))
    }

    func testCompactProcessSidebarFitsLayerHeightButStacksWideUnitsAndAccessibility() {
        typealias Form = StudioSettingsFormMetrics
        typealias Layout = StudioEmbeddedSettingsMetrics
        let layout = Layout(panelWidth: 314.5, accessibility: false)
        let layerHeight = Form.compactNumericControlWidth(valueWidth: 44, passiveUnitWidth: 25)
        XCTAssertEqual(layerHeight, 44 + 2 * 35 + 25 + 8)
        XCTAssertFalse(layout.stacks(minimumControl: layerHeight))
        XCTAssertEqual(Form.numericEditorWidth(availableWidth: layerHeight, preferredWidth: 58,
            passiveUnitWidth: 25, compact: true), 44, "Typing a longer number must stay inside the frozen row")
        XCTAssertTrue(layout.stacks(minimumControl: Form.compactNumericControlWidth(valueWidth: 58, passiveUnitWidth: 25)))
        XCTAssertTrue(layout.stacks(minimumControl: Form.compactNumericControlWidth(valueWidth: 44, passiveUnitWidth: 60)))
        XCTAssertTrue(Layout(panelWidth: 242, accessibility: false).stacks(minimumControl: layerHeight))
        XCTAssertTrue(Layout(panelWidth: 314.5, accessibility: true).stacks(minimumControl: layerHeight))
    }

    func testNumericAndPercentMinimaIncludeAllVisibleControls() {
        let plain = StudioEmbeddedSettingsMetrics.numericMinimum(valueWidth: 58)
        let percent = StudioEmbeddedSettingsMetrics.numericMinimum(valueWidth: 58, suffixWidth: 44)
        XCTAssertEqual(plain, 185)
        XCTAssertEqual(percent, 190)
        let layout = StudioEmbeddedSettingsMetrics(panelWidth: 420, accessibility: false)
        XCTAssertFalse(layout.stacks(minimumControl: plain))
        XCTAssertFalse(layout.stacks(minimumControl: percent), "An integrated mm/% selector fits inline without overlapping plus/reset")
        XCTAssertTrue(layout.stacks(minimumControl: 285), "Only an actually wide control needs a full row")
        XCTAssertTrue(layout.stacks(minimumControl: 180, fullRow: true), "Vectors/multiline controls keep the full row")
    }

    func testPairedValuesFitOnlyWhenBothActualMinimaFit() {
        let layout = StudioEmbeddedSettingsMetrics(panelWidth: 420, accessibility: false)
        XCTAssertEqual(layout.pairedColumns(minimumControls: [170, 170]), 2)
        XCTAssertEqual(layout.pairedColumns(minimumControls: [170, 258]), 1)
        XCTAssertEqual(layout.pairedColumns(minimumControls: [170, 170, 170]), 1)
        let accessible = StudioEmbeddedSettingsMetrics(panelWidth: 500, accessibility: true)
        XCTAssertTrue(accessible.labelsAbove)
        XCTAssertTrue(accessible.stacks(minimumControl: 212))
        XCTAssertEqual(accessible.contentWidth, 460)
        XCTAssertEqual(accessible.pairedColumns(minimumControls: [170, 170]), 1)
    }

    func testStackedLabelsUseOnlyTheContainerWidthAtLargestText() {
        for panelWidth in [CGFloat(420), 580] {
            let layout = StudioEmbeddedSettingsMetrics(panelWidth: panelWidth, accessibility: true)
            XCTAssertTrue(layout.labelsAbove)
            XCTAssertEqual(layout.stackedLabelWidth + StudioEmbeddedSettingsMetrics.resetSpacing
                + StudioEmbeddedSettingsMetrics.resetWidth, layout.contentWidth, accuracy: 0.001)
            XCTAssertEqual(layout.contentWidth + 2 * StudioSpace.sidebarInset, panelWidth, accuracy: 0.001)
            XCTAssertEqual(layout.pairedColumns(minimumControls: [260, 260]), 1)
        }
        let ordinary = StudioEmbeddedSettingsMetrics(panelWidth: 420, accessibility: false)
        XCTAssertFalse(ordinary.stacks(minimumControl: 185), "The shared lane includes the unit selector's touch clearance")
        XCTAssertEqual(ordinary.stackedLabelWidth, 332, "Normal full-row controls retain their full-width label")
    }

    func testCompactNumericEditorUsesTheSamePaintedWidthAsTheMenuColumn() {
        // The observed regression: the column was 140pt, but subtracting
        // nonexistent steppers clamped this editor to 54pt and painted 136pt.
        // Since 10 Nov 2026 the inspector's compact field draws a light − and +
        // without boxes. Both hit areas belong to the same width budget.
        let signs = 2 * StudioSize.bareStepper
        let column = StudioSettingsFormMetrics.compactNumericControlWidth(valueWidth: 58, passiveUnitWidth: 60)
        XCTAssertEqual(column, 196)
        XCTAssertGreaterThanOrEqual(StudioSize.bareStepper, 35)
        let editor = StudioSettingsFormMetrics.numericEditorWidth(availableWidth: column,
            preferredWidth: 58, passiveUnitWidth: 60, compact: true)
        XCTAssertEqual(editor, 58)
        XCTAssertEqual(editor + 60 + 8 + signs, column,
                       "Editor, unit lane, both signs and the compact insets must fill the shared menu column")

        // Scaled text and a wider mm/s² or nullable-unit lane keep the same
        // invariant; a slightly narrower available column reduces the editor.
        for preferred in [CGFloat(58), 112, 232] {
            for unit in [CGFloat(60), 94] {
                let width = StudioSettingsFormMetrics.compactNumericControlWidth(valueWidth: preferred, passiveUnitWidth: unit)
                let exact = StudioSettingsFormMetrics.numericEditorWidth(availableWidth: width,
                    preferredWidth: preferred, passiveUnitWidth: unit, compact: true)
                XCTAssertEqual(exact, preferred)
                XCTAssertEqual(exact + unit + 8 + signs, width)
                let reduced = StudioSettingsFormMetrics.numericEditorWidth(availableWidth: width - 2,
                    preferredWidth: preferred, passiveUnitWidth: unit, compact: true)
                XCTAssertEqual(reduced + unit + 8 + signs, width - 2)
                XCTAssertGreaterThanOrEqual(reduced, StudioSize.valueMinWidth)
            }
        }
    }

    func testNoncompactNumericEditorStillReservesBothStepperTargets() {
        let width = StudioSettingsFormMetrics.numericControlWidth(valueWidth: 84, passiveUnitWidth: 60)
        XCTAssertEqual(StudioSettingsFormMetrics.numericEditorWidth(availableWidth: width,
            preferredWidth: 84, passiveUnitWidth: 60, compact: false), 84)
    }

    func testFloatOrPercentAbsoluteUnitsPreservePinnedCatalogDimensions() {
        // These are real PrintConfig.cpp sidetext values, not a replacement
        // menu model. Actual controls/percent serialization are checked below
        // in the hosted panel and UI journeys.
        for (raw, absolute) in [("mm or %", "mm"), ("mm/s or %", "mm/s"),
                                ("mm/s² or %", "mm/s²"), ("mm/%", "mm"),
                                ("  mm/s or %  ", "mm/s"), ("mm³/s", "mm³/s"),
                                ("layers", "layers"), ("", "Absolute"),
                                ("   ", "Absolute"), ("/%", "Absolute")] {
            XCTAssertEqual(StudioSettingsNumericText.absoluteUnit(raw), absolute, raw)
        }
    }


    // MARK: Sidebar number lanes (owner, 11 Nov 2026: − and + sat too far from the number)

    func testSidebarLanesFitThePageInsteadOfAnyNumberAndUnit() {
        typealias L = StudioSettingsNumericLanes
        // Nine points a character and five a unit letter stand in for the fonts.
        let value: (String) -> CGFloat = { CGFloat($0.count) * 9 }, unit: (String) -> CGFloat = { CGFloat($0.count) * 5 }
        let full = L.Lanes(value: 58, unit: 60)
        // The owner's Quality page: 0.2, 0.42, 155 and 10; mm and degrees.
        let quality = [L.Item(type: "float", unit: "mm", stored: "0.2"), .init(type: "float", unit: "mm", stored: "0.42"),
                       .init(type: "int", unit: "°", stored: "155"), .init(type: "int", unit: "", stored: "10"),
                       .init(type: "bool", unit: "", stored: "1"), .init(type: "enum", unit: "", stored: "aligned")]
        XCTAssertEqual(L.lanes(items: quality, full: full, valueWidth: value, unitWidth: unit), .init(value: 44, unit: 14),
                       "A touch target for the number and two unit letters with the 4 pt lead, not 58 and 60.")
        // The number is what you tap to type: its lane is never narrower than a touch target (44 pt).
        XCTAssertEqual(L.lanes(items: [.init(type: "int", unit: "", stored: "3")], full: full, valueWidth: value, unitWidth: unit),
                       .init(value: 44, unit: 0))
        // Long numbers get their room, but never more than the cell was sized for.
        let speed = [L.Item(type: "float", unit: "mm/s²", stored: "10000"), .init(type: "float", unit: "mm/s", stored: "300")]
        XCTAssertEqual(L.lanes(items: speed, full: full, valueWidth: value, unitWidth: unit), .init(value: 47, unit: 29))
        XCTAssertEqual(L.lanes(items: [.init(type: "float", unit: "mm", stored: "123456.789")], full: full,
                               valueWidth: value, unitWidth: unit).value, 58)
        // Every number of a list counts; a percent sign and "nil" are shown as 15 and N/A.
        XCTAssertEqual(L.numbers(in: "220,255"), ["220", "255"])
        XCTAssertEqual(L.numbers(in: "15%"), ["15"])
        XCTAssertEqual(L.numbers(in: "nil"), ["N/A"])
        XCTAssertEqual(L.lanes(items: [.init(type: "floats", unit: "°C", stored: "220,255.5")], full: full,
                               valueWidth: value, unitWidth: unit), .init(value: 47, unit: 14))
        // A page with a unit chooser (mm or %) keeps the whole unit lane: the chooser is a control.
        XCTAssertEqual(L.lanes(items: quality + [.init(type: "float_or_percent", unit: "", stored: "50%")], full: full,
                               valueWidth: value, unitWidth: unit), .init(value: 44, unit: 60))
        // No numbers on the page: nothing to fit.
        XCTAssertEqual(L.lanes(items: [.init(type: "bool", unit: "", stored: "1")], full: full, valueWidth: value, unitWidth: unit), full)
    }
}
