import XCTest
import Metal
@testable import Studio

/// Redesign batch D (docs/specs/redesign.md §2.4, §4.6): the Preview's pure
/// rules — hide masks, the move slider's segment range with the stable order
/// inside a layer, the one-layer base instance, the layer value text and the
/// Go to layer clamp.
final class StudioPreviewPresentationTests: XCTestCase {

    // MARK: Hide masks

    func testHiddenRoleMaskSetsOneBitPerRoleInTwoWords() {
        XCTAssertEqual(StudioPreviewDraw.mask([]), SIMD2(0, 0))
        XCTAssertEqual(StudioPreviewDraw.mask([0]), SIMD2(1, 0))
        XCTAssertEqual(StudioPreviewDraw.mask([1, 2, 20]), SIMD2((1 << 1) | (1 << 2) | (1 << 20), 0))
        XCTAssertEqual(StudioPreviewDraw.mask([31, 32, 63]), SIMD2(1 << 31, 1 | (1 << 31)))
        XCTAssertEqual(StudioPreviewDraw.mask([-1, 64, 900]), SIMD2(0, 0), "Values outside 0–63 cannot be masked and are ignored")
    }

    func testRoleRowsToggleAndFilamentHidingAppliesOnlyInTheFilamentScheme() {
        var state = StudioPreviewViewState()
        state.toggleRole(2)
        XCTAssertEqual(state.hiddenRoles, [2])
        state.toggleRole(2)
        XCTAssertTrue(state.hiddenRoles.isEmpty)
        state.toggleTool(1)
        XCTAssertEqual(state.drawnHiddenTools(.filament), [1])
        XCTAssertEqual(state.drawnHiddenTools(.summary), [], "Rows that are not shown never keep lines hidden")
        XCTAssertEqual(state.drawnHiddenTools(.lineType), [])
    }

    // MARK: Draw range

    func testImportedCurrentSchemaKeepsItsFilamentAndLineTypeLegendRows() {
        func row(_ tool: Double, _ role: Double, _ type: Double, columns: Int) -> [Double] {
            var values = Array(repeating: 0.0, count: columns)
            values[7] = tool; values[8] = role; values[9] = type
            return values
        }
        for columns in [12, 17, 18, 19, 20] {
            let preview = SlicePreview(layerHeights: [0.2], segments: [row(2, 11, 10, columns: columns),
                row(0, 2, 10, columns: columns), row(2, 11, 10, columns: columns), row(1, 0, 8, columns: columns)], sampled: false)
            XCTAssertEqual(preview.extrusionTools, [0, 2], "Filament slots stay distinct and exclude unused travel slots")
            XCTAssertEqual(preview.extrusionRoles, [2, 11], "Imported files have no statistics to fill in missing legend rows")
        }
    }

    /// Segments as (layer, original index) in the engine's order.
    private let engineOrder: [(layer: Int, index: Int)] = [
        (1, 0), (0, 1), (1, 2), (0, 3), (2, 4), (1, 5), (2, 6), (1, 7)
    ]

    func testStableSortKeepsTheMoveOrderInsideEachLayer() {
        let sorted = StudioPreviewDraw.stableLayerOrder(engineOrder) { $0.layer }
        XCTAssertEqual(sorted.map { $0.layer }, [0, 0, 1, 1, 1, 1, 2, 2])
        XCTAssertEqual(sorted.map { $0.index }, [1, 3, 0, 2, 5, 7, 4, 6], "Inside a layer the original move order is kept")
        // A larger input: still the original order inside every layer.
        let many = (0..<5000).map { (layer: ($0 * 7919) % 13, index: $0) }
        let result = StudioPreviewDraw.stableLayerOrder(many) { $0.layer }
        for pair in zip(result, result.dropFirst()) where pair.0.layer == pair.1.layer {
            XCTAssertLessThan(pair.0.index, pair.1.index)
        }
    }

    func testTimelineRestoresInterleavedTravelAndKeepsArcPiecesTogether() {
        let grouped: [(layer: Int, move: Int, name: String)] = [(0, 8, "extrusion"), (0, 12, "arc A"), (0, 12, "arc B"),
                       (1, 30, "next layer"), (0, 3, "travel before"), (0, 10, "travel between")]
        let ordered = StudioPreviewDraw.stableTimelineOrder(grouped, layer: { $0.layer }, sourceOrder: { $0.move })
        XCTAssertEqual(ordered.map(\.name), ["travel before", "extrusion", "travel between", "arc A", "arc B", "next layer"])
        var oldRow = Array(repeating: 0.0, count: 19); oldRow[18] = 45
        XCTAssertEqual(StudioPreviewDraw.segmentOrder(oldRow), 45, "Old previews still have chronological G-code line IDs")
        XCTAssertNil(StudioPreviewDraw.sourceMove(oldRow), "G-code lines cannot substitute for processor marker identities")
        oldRow.append(99)
        XCTAssertEqual(StudioPreviewDraw.segmentOrder(oldRow), 99)
        oldRow[19] = .infinity; oldRow[18] = 0.5
        XCTAssertNil(StudioPreviewDraw.segmentOrder(oldRow))
    }

    func testMarkersFollowTheVisibleMoveAndWholeLayersIncludeTerminalMarkers() {
        let layers = [0, 1, 1, 1, 1, 2]
        let markers: [Int?] = [1, 11, 13, 15, 19, 25]
        let segmentLayers = [0, 1, 1, 1, 2]
        let moves: [Int?] = [2, 12, 14, 16, 26]
        func visible(_ fraction: Double?, lowest: Int? = nil) -> Range<Int> {
            StudioPreviewDraw.markerRange(layers: layers, sourceMoves: markers,
                segmentLayers: segmentLayers, segmentMoves: moves, top: 1, lowest: lowest, moveFraction: fraction)
        }
        XCTAssertEqual(visible(0), 0..<1)
        XCTAssertEqual(visible(1.0 / 3), 0..<2, "A future seam or change marker must stay hidden")
        XCTAssertEqual(visible(2.0 / 3), 0..<3)
        XCTAssertEqual(visible(0.99), 0..<4, "Terminal events occur after the last geometric move")
        XCTAssertEqual(visible(1), 0..<5)
        XCTAssertEqual(visible(nil), 0..<5)
        XCTAssertEqual(visible(1.0 / 3, lowest: 1), 1..<2)
        XCTAssertEqual(visible(0, lowest: 1), 1..<1)
        XCTAssertEqual(StudioPreviewDraw.markerRange(layers: layers, sourceMoves: Array(repeating: nil, count: layers.count),
            segmentLayers: segmentLayers, segmentMoves: moves, top: 1, lowest: nil, moveFraction: 0.5), 0..<1,
            "Legacy markers with unknown timing are shown in whole-layer view, not guessed during playback")
    }

    func testSeamAppearsWithItsCompletedLoopInsteadOfWaitingForTheNextTravel() {
        let seam = [10.0, 20, 0.2, 0, 3, 29, 500]
        XCTAssertEqual(StudioPreviewDraw.markerOrder(seam), 29, "Retain the exact processor identity")
        XCTAssertEqual(StudioPreviewDraw.markerPlaybackOrder(seam), 28, "Desktop associates the seam with its preceding loop")
        let timeline = [StudioPreviewDraw.markerPlaybackOrder(seam)]
        XCTAssertEqual(StudioPreviewDraw.markerRange(layers: [0], sourceMoves: timeline,
            segmentLayers: [0, 0], segmentMoves: [28, 32], top: 0, lowest: nil, moveFraction: 0.5), 0..<1)
        XCTAssertEqual(StudioPreviewDraw.markerPlaybackOrder([10, 20, 0.2, 0, 1, 29, 500]), 29,
                       "Retractions retain their own place in the sequence")
        let arcSeam = StudioPreviewDraw.markerPlaybackOrder([10, 20, 0.2, 0, 3, 11, 500])
        XCTAssertEqual(StudioPreviewDraw.markerRange(layers: [0], sourceMoves: [arcSeam],
            segmentLayers: [0, 0, 0], segmentMoves: [10, 10, 12], top: 0, lowest: nil, moveFraction: 1.0 / 3), 0..<0,
            "The closing arc is still incomplete")
        XCTAssertEqual(StudioPreviewDraw.markerRange(layers: [0], sourceMoves: [arcSeam],
            segmentLayers: [0, 0, 0], segmentMoves: [10, 10, 12], top: 0, lowest: nil, moveFraction: 2.0 / 3), 0..<1)
    }

    func testMoveFractionCutsOnlyTheTopLayersMoves() {
        let layers = [0, 0, 1, 1, 1, 1, 2, 2]
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 1, lowest: nil, moveFraction: nil), 0..<6)
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 1, lowest: nil, moveFraction: 0), 0..<2,
                       "No moves of the top layer; the layers below stay whole")
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 1, lowest: nil, moveFraction: 0.5), 0..<4)
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 1, lowest: nil, moveFraction: 0.75), 0..<5)
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 1, lowest: nil, moveFraction: 1), 0..<6)
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 2, lowest: nil, moveFraction: 2), 0..<8, "Clamped to the whole layer")
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 2, lowest: nil, moveFraction: -0.5), 0..<6)
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 2, lowest: nil, moveFraction: .nan), 0..<8, "A fraction that is not a number draws the whole layer")
        XCTAssertEqual(StudioPreviewDraw.range(layers: [], top: 4, lowest: 2, moveFraction: 0.5), 0..<0)
    }

    func testOneLayerStartsAtTheLayersFirstSegment() {
        let layers = [0, 0, 1, 1, 1, 1, 2, 2]
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 1, lowest: 1, moveFraction: nil), 2..<6)
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 2, lowest: 2, moveFraction: nil), 6..<8)
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 0, lowest: 0, moveFraction: nil), 0..<2)
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 1, lowest: 1, moveFraction: 0.5), 2..<4)
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 1, lowest: 1, moveFraction: 0), 2..<2)
        // A layer with no segments draws nothing rather than a neighbour.
        XCTAssertEqual(StudioPreviewDraw.range(layers: [0, 0, 2, 2], top: 1, lowest: 1, moveFraction: nil), 2..<2)
        var state = StudioPreviewViewState()
        XCTAssertNil(state.lowestLayer(at: 7))
        state.oneLayer = true
        XCTAssertEqual(state.lowestLayer(at: 7), 7)
    }

    func testCurrentMoveNeverPointsIntoAnEmptyHiddenLayer() {
        let layers = [0, 0, 1, 1]
        XCTAssertNil(StudioPreviewDraw.currentMoveIndex(layers: layers, top: 1, lowest: 1, moveFraction: 0))
        XCTAssertEqual(StudioPreviewDraw.currentMoveIndex(layers: layers, top: 1, lowest: nil, moveFraction: 0), 1,
                       "Cumulative view still displays the preceding layer")
        XCTAssertEqual(StudioPreviewDraw.currentMoveIndex(layers: layers, top: 1, lowest: 1, moveFraction: 0.5), 2)
        XCTAssertNil(StudioPreviewDraw.currentMoveIndex(layers: layers, top: 1, lowest: nil, moveFraction: nil))
    }

    // MARK: Text

    func testLayerValueText() {
        var heights = (1...240).map { Double($0) * 0.2 }
        heights[11] = 2.4
        XCTAssertEqual(StudioPreviewPresentation.layerValue(layer: 11, heights: heights), "Layer 12 of 240, 2.4 millimeters")
        XCTAssertEqual(StudioPreviewPresentation.layerValue(layer: 0, heights: [0.2, 0.4]), "Layer 1 of 2, 0.2 millimeters")
        XCTAssertEqual(StudioPreviewPresentation.layerValue(layer: 1, heights: [0.2, 12.48]), "Layer 2 of 2, 12.48 millimeters")
        XCTAssertEqual(StudioPreviewPresentation.layerValue(layer: 9, heights: [0.2, 2]), "Layer 2 of 2, 2.0 millimeters")
        XCTAssertEqual(StudioPreviewPresentation.heightText(2.4), "2.40 mm")
        XCTAssertEqual(StudioPreviewPresentation.movesValue(nil), "Whole layer")
        XCTAssertEqual(StudioPreviewPresentation.movesValue(0.25), "25 percent of the layer's moves")
    }

    func testGoToLayerClamps() {
        XCTAssertEqual(StudioPreviewPresentation.layerIndex(forTyped: 12, count: 240), 11)
        XCTAssertEqual(StudioPreviewPresentation.layerIndex(forTyped: 0, count: 240), 0)
        XCTAssertEqual(StudioPreviewPresentation.layerIndex(forTyped: -5, count: 240), 0)
        XCTAssertEqual(StudioPreviewPresentation.layerIndex(forTyped: 999, count: 240), 239)
        XCTAssertEqual(StudioPreviewPresentation.layerIndex(forTyped: 12.6, count: 240), 12)
        XCTAssertEqual(StudioPreviewPresentation.layerIndex(forTyped: .infinity, count: 240), 239)
        XCTAssertEqual(StudioPreviewPresentation.layerIndex(forTyped: .greatestFiniteMagnitude, count: 240), 239)
        XCTAssertEqual(StudioPreviewPresentation.layerIndex(forTyped: -.greatestFiniteMagnitude, count: 240), 0)
        XCTAssertEqual(StudioPreviewPresentation.layerIndex(forTyped: 3, count: 0), 0)
        XCTAssertEqual(StudioPreviewPresentation.stepped(235, by: 10, count: 240), 239)
        XCTAssertEqual(StudioPreviewPresentation.stepped(4, by: -10, count: 240), 0)
    }

    func testPlayStepsAndReduceMotionJumps() {
        XCTAssertEqual(StudioPreviewPresentation.nextPlayFraction(nil, reduceMotion: true), 0.1)
        XCTAssertEqual(StudioPreviewPresentation.nextPlayFraction(0.95, reduceMotion: true), 1)
        XCTAssertNil(StudioPreviewPresentation.nextPlayFraction(1, reduceMotion: true), "A complete layer stops playing")
        XCTAssertEqual(StudioPreviewPresentation.nextPlayFraction(0, reduceMotion: false) ?? 0, 1.0 / 180, accuracy: 1e-9)
        XCTAssertEqual(StudioPreviewPresentation.playInterval(reduceMotion: true), .seconds(1))
        XCTAssertEqual(StudioPreviewPresentation.playInterval(reduceMotion: false), .milliseconds(16))
    }

    func testWarningsReadAsWordsWithoutDuplicates() {
        XCTAssertEqual(StudioPreviewPresentation.displayWarnings(["plate_has_overhangs", "plate_has_overhangs", "Plain text."]),
                       ["Plate has overhangs.", "Plain text."])
        XCTAssertTrue(StudioPreviewPresentation.displayWarnings(["not_support_traditional_timelapse"])[0].hasPrefix("If you use timelapse"))
    }

    func testFloatingWarningRequiresAnExactUniquePlateMember() throws {
        let warning = "It seems object Bridge has floating regions. Please re-orient the object or enable support generation."
        let first = StudioPlate.Member(objectID: "bridge", instanceID: "first")
        let second = StudioPlate.Member(objectID: "duplicate", instanceID: "second")
        let target = try XCTUnwrap(StudioPreviewWarningTarget.decode(warning, conflict: nil, layerHeights: [0.2, 0.4]) {
            $0 == "Bridge" ? [first] : []
        })
        XCTAssertEqual(target.members, [first])
        XCTAssertTrue(target.heights.isEmpty)
        XCTAssertNil(StudioPreviewWarningTarget.decode(warning, conflict: nil, layerHeights: [0.2]) { _ in [first, second] })
        XCTAssertNil(StudioPreviewWarningTarget.decode(warning, conflict: nil, layerHeights: [0.2]) { _ in [] })
        XCTAssertNil(StudioPreviewWarningTarget.decode("Bridge may cause print defects.", conflict: nil, layerHeights: [0.2]) { _ in [first] })
    }

    func testStructuredConflictHeightCanLocateAnAmbiguousObjectWarning() throws {
        let message = "Conflicts of gcode paths have been found."
        let conflict: [String: Any] = ["message": message, "object_1": "Tower", "object_2": "WipeTower", "height": 0.6, "layer": 4]
        let first = StudioPlate.Member(objectID: "tower-a", instanceID: "first")
        let second = StudioPlate.Member(objectID: "tower-b", instanceID: "second")
        let layers = [0.2, 0.4, 0.6, 0.8]
        let target = try XCTUnwrap(StudioPreviewWarningTarget.decode(message, conflict: conflict, layerHeights: layers) { _ in [first, second] })
        XCTAssertTrue(target.members.isEmpty)
        XCTAssertEqual(target.layerRanges(in: layers), [2...2])
        XCTAssertNil(StudioPreviewWarningTarget.decode("Other warning", conflict: conflict, layerHeights: layers) { _ in [first] })
    }

    func testKnownEmptyLayerWarningMarksBothSidesOfTheGap() throws {
        let warning = """
        Object can't be printed for empty layer between 0.4 and 0.9.
        Object: Bridge
        Object can't be printed for empty layer between 1.1 and 1.6.
        Object: Tower
        Maybe parts of the object at these height are too thin, or the object has faulty mesh
        """
        let bridge = StudioPlate.Member(objectID: "bridge", instanceID: "first")
        let layers = [0.2, 0.4, 1.0, 1.8]
        let target = try XCTUnwrap(StudioPreviewWarningTarget.decode(warning, conflict: nil, layerHeights: layers) {
            $0 == "Bridge" ? [bridge] : []
        })
        XCTAssertEqual(target.members, [bridge])
        XCTAssertEqual(target.heights, [0.4...0.9, 1.1...1.6])
        XCTAssertEqual(target.layerRanges(in: layers), [1...2, 2...3])
        XCTAssertNil(StudioPreviewWarningTarget.decode(warning.replacingOccurrences(of: "0.4 and 0.9", with: "0.9 and 0.4"),
                                                       conflict: nil, layerHeights: layers) { _ in [bridge] })
    }

    // MARK: Desktop's range schemes

    func testStartupExtrusionDoesNotStretchModelDimensions() {
        let model: [Double] = [0, 0, 0.2, 10, 0, 0.2, 0, 0, 1, 10, 0.42, 0.2, 60, 0, 220, 5, 12]
        let startup: [Double] = [0, 0, 5.8, 10, 0, 5.8, 0, 0, 19, 10, 1.35, 5.8, 10, 20, 230, 8, 3]
        let ranges = StudioPreviewColorMode.ranges(of: [startup, model])
        XCTAssertEqual(ranges[.height], Float(0.2)...Float(0.2))
        XCTAssertEqual(ranges[.width], Float(0.42)...Float(0.42))
        XCTAssertEqual(ranges[.temperature], 220...230, "Other legends still show the startup move")
        XCTAssertEqual(StudioPreviewColorMode.ranges(of: [startup])[.height], Float(5.8)...Float(5.8),
                       "Standalone custom/calibration G-code must still have a dimension legend")
    }

    /// Speed, Fan speed, Temperature, Flow, Layer height, Line width and Layer
    /// time read their values from the engine's columns, extrusions only.
    func testRangeSchemesReadTheEngineColumns() {
        // x0 y0 z0 x1 y1 z1 layer tool role type width height speed fan temperature flow layer_time
        let rows: [[Double]] = [
            [0, 0, 0.2, 10, 0, 0.2, 0, 0, 1, 10, 0.42, 0.2, 60, 0, 220, 5.0, 12],
            [10, 0, 0.2, 20, 0, 0.2, 0, 0, 1, 10, 0.45, 0.2, 200, 100, 225, 15.5, 12],
            [20, 0, 0.4, 30, 0, 0.4, 1, 0, 1, 8, 0, 0, 500, 0, 0, 0, 0],
        ]
        let ranges = StudioPreviewColorMode.ranges(of: rows)
        XCTAssertEqual(ranges[.speed], 60...200, "Travel (type 8) is left out")
        XCTAssertEqual(ranges[.fan], 0...100)
        XCTAssertEqual(ranges[.temperature], 220...225)
        XCTAssertEqual(ranges[.flow], 5...15.5)
        XCTAssertEqual(ranges[.layerTime], 12...12)
        XCTAssertEqual(ranges[.width]?.lowerBound ?? 0, 0.42, accuracy: 1e-6)
        XCTAssertNil(ranges[.material])
        XCTAssertTrue(StudioPreviewColorMode.ranges(of: [[0, 0, 0, 1, 0, 0, 0, 0, 1, 10, 0.4, 0.2]]).keys.allSatisfy { $0.column! <= 11 },
                      "An older 12-column preview has only width and height")
        XCTAssertEqual(SlicePreview(layerHeights: [0.2], segments: rows, sampled: false).ranges[.speed], 60...200)
    }

    func testRangeLegendFollowsDesktop() {
        XCTAssertEqual(StudioPreviewScheme.allCases.map(\.title),
                       ["Summary", "Line type", "Layer height", "Line width", "Speed", "Fan speed", "AUX fan speed", "Temperature", "Flow",
                        "Filament", "Layer time", "Object"])
        XCTAssertEqual(StudioPreviewScheme.speed.rangeTitle, "Speed (mm/s)")
        XCTAssertNil(StudioPreviewScheme.lineType.rangeTitle)
        XCTAssertEqual(StudioPreviewScheme.flow.colorMode, .flow)
        let rows = StudioPreviewRangeColors.rows(60...240)
        XCTAssertEqual(rows.count, 10)
        XCTAssertEqual(rows.first?.value, 240, "Highest first, as desktop's legend")
        XCTAssertEqual(rows.last?.value, 60)
        XCTAssertEqual(rows[1].value, 220, accuracy: 1e-4)
        XCTAssertEqual(StudioPreviewRangeColors.rows(220...220).count, 1, "One value, one row")
        XCTAssertEqual(StudioPreviewScheme.layerHeight.format(0.2), "0.20")
        XCTAssertEqual(StudioPreviewScheme.speed.format(199.6), "200")
    }

    /// Desktop's G-code window reads the file's lines by number.
    @MainActor
    func testGcodeLinesReadTheFileByLineNumber() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lines-\(UUID().uuidString).gcode")
        try "G28\r\nG1 X10 Y5 ; first\nG1 X20\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let lines = StudioGcodeLines()
        await lines.load(file)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines.line(1), "G28")
        XCTAssertEqual(lines.line(2), "G1 X10 Y5 ; first")
        XCTAssertEqual(lines.line(3), "G1 X20")
        XCTAssertNil(lines.line(4))
        await lines.load(nil)
        XCTAssertEqual(lines.count, 0)
    }

    /// Desktop's lower thumb: layers below it are hidden; it never passes the
    /// shown layer; One layer still shows just the one.
    func testLowerThumbBoundsTheDrawnLayers() {
        var state = StudioPreviewViewState()
        XCTAssertNil(state.lowestLayer(at: 10))
        state.lowerLayer = 5
        XCTAssertEqual(state.lowestLayer(at: 10), 5)
        XCTAssertEqual(state.lowestLayer(at: 3), 3, "Never above the shown layer")
        state.oneLayer = true
        XCTAssertEqual(state.lowestLayer(at: 10), 10)
    }

    /// Desktop's tool marker and its position box: X, Y, Z of the move's
    /// end, then the scheme's value (none for Line type; speed even for travel).
    func testToolPositionFollowsDesktop() {
        let extrusion: [Double] = [0, 0, 0.2, 12.5, 30.25, 0.2, 0, 0, 1, 10, 0.42, 0.2, 150, 80, 220, 12.6, 9.5, 40]
        XCTAssertEqual(StudioPreviewScheme.lineType.toolPosition(extrusion).position, "X 12.500   Y 30.250   Z 0.200")
        XCTAssertNil(StudioPreviewScheme.lineType.toolPosition(extrusion).value)
        XCTAssertEqual(StudioPreviewScheme.speed.toolPosition(extrusion).value, "Speed 150")
        XCTAssertEqual(StudioPreviewScheme.flow.toolPosition(extrusion).value, "Flow 12.60")
        XCTAssertEqual(StudioPreviewScheme.auxFanSpeed.toolPosition(extrusion).value, "AUX fan speed 40")
        XCTAssertEqual(StudioPreviewScheme.layerTime.toolPosition(extrusion).value, "Layer time 9.5")
        var travel = extrusion; travel[9] = 8
        XCTAssertEqual(StudioPreviewScheme.speed.toolPosition(travel).value, "Speed 150", "Speed shows for travel too")
        XCTAssertNil(StudioPreviewScheme.temperature.toolPosition(travel).value)
        let older = Array(extrusion.prefix(17))
        XCTAssertNil(StudioPreviewScheme.auxFanSpeed.toolPosition(older).value, "Older rows carry no AUX fan")
        // The arrow: 16 sides, six triangles each, its tip at the origin.
        let arrow = StudioPreviewDraw.toolMarker()
        XCTAssertEqual(arrow.count, 16 * 6 * 9)
        XCTAssertEqual(stride(from: 2, to: arrow.count, by: 3).map { arrow[$0] }.min(), 0)
        XCTAssertEqual(stride(from: 2, to: arrow.count, by: 3).map { arrow[$0] }.max(), 6)
    }
}

extension StudioPreviewPresentationTests {
    func testSeamsStartVisibleAndExplicitOffSurvivesOtherPreviewChoices() {
        var state = StudioPreviewViewState()
        XCTAssertEqual(state.shownMarkers, [StudioPreviewMarker.seam.rawValue])
        state.shownMarkers.remove(StudioPreviewMarker.seam.rawValue)
        state.toggleRole(2); state.toggleTool(1)
        state.oneLayer = true; state.lowerLayer = 2; state.moveFraction = 0.5
        XCTAssertFalse(state.shownMarkers.contains(StudioPreviewMarker.seam.rawValue))
        XCTAssertTrue(state.shownMarkers.isEmpty, "Other markers do not become enabled by the new default")
    }

    func testWarningDockFitsLandscapeCanvasesAndMeasuredEditorObstacles() {
        // Logical landscape extents, minus workspace/header chrome. Sidebar
        // reductions apply at regular text; accessibility uses the full canvas.
        let screens: [CGSize] = [CGSize(width: 1024, height: 648), CGSize(width: 1080, height: 690),
            CGSize(width: 1112, height: 714), CGSize(width: 1133, height: 624),
            CGSize(width: 1180, height: 700), CGSize(width: 1194, height: 714),
            CGSize(width: 1366, height: 904), CGSize(width: 1376, height: 912)]
        for screen in screens {
            for sidebar in [CGFloat(0), CGFloat(420)] {
                let size = CGSize(width: screen.width - sidebar, height: screen.height)
                for large in [false, true] where !large || sidebar == 0 {
                    let legend: CGFloat = large ? 460 : 360
                    let header: CGFloat = large ? 144 : 44
                    for open in [false, true] {
                        let minimum = header + (open ? 64 : 4)
                        let wanted: CGFloat = open ? 320 : header + 4
                        let scenarios: [[CGRect]] = [[],
                            [CGRect(x: size.width - 420, y: 30, width: 280, height: 220)],
                            [CGRect(x: size.width - 420, y: 30, width: 280, height: 220),
                             CGRect(x: max(16, size.width - 730), y: 75, width: 288, height: 300)]]
                        for avoid in scenarios {
                            let rect = StudioPreviewWarningLayout.frame(size: size, legendWidth: legend,
                                rightReserve: 124, bottomReserve: 80, desiredHeight: wanted,
                                minimumHeight: minimum, avoiding: avoid)
                            XCTAssertFalse(rect.isNull, "Supported landscape context must retain its warning: \(size), large=\(large), open=\(open)")
                            guard !rect.isNull else { continue }
                            XCTAssertTrue([rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite))
                            XCTAssertTrue(CGRect(origin: .zero, size: size).contains(rect))
                            XCTAssertLessThanOrEqual(rect.maxX, size.width - 124)
                            XCTAssertLessThanOrEqual(rect.maxY, size.height - 80)
                            XCTAssertGreaterThanOrEqual(rect.height, minimum)
                            for obstacle in avoid { XCTAssertFalse(rect.intersects(obstacle), "Editor and keypad remain clear") }
                            if avoid.isEmpty {
                                XCTAssertEqual(rect.maxX, size.width - 124)
                                XCTAssertEqual(rect.maxY, size.height - 80)
                            }
                        }
                    }
                }
            }
        }
    }

    func testWarningDockRejectsImpossibleFullyCoveredContext() {
        let size = CGSize(width: 600, height: 500)
        XCTAssertTrue(StudioPreviewWarningLayout.frame(size: size, legendWidth: 360, rightReserve: 124,
            bottomReserve: 80, desiredHeight: 240, minimumHeight: 108,
            avoiding: [CGRect(origin: .zero, size: size)]).isNull)
    }

    // MARK: Moving preview quality

    func testMovingPreviewRendersHalfSizeAndRestsAtFullSize() {
        XCTAssertTrue(StudioPreviewMotion.renderSize(width: 2752, height: 2064, moving: false) == (2752, 2064))
        // Moving frames render at three quarters (owner's choice; culling keeps them fast).
        XCTAssertTrue(StudioPreviewMotion.renderSize(width: 2752, height: 2064, moving: true) == (2064, 1548))
        XCTAssertTrue(StudioPreviewMotion.renderSize(width: 1, height: 1, moving: true) == (1, 1))
    }

    func testOnlySameShapeSmallerFramesAreScaledAndResizedFramesWait() {
        XCTAssertEqual(StudioPreviewMotion.presentation(frame: (2752, 2064), drawable: (2752, 2064)), .copy)
        XCTAssertEqual(StudioPreviewMotion.presentation(frame: (1376, 1032), drawable: (2752, 2064)), .scale)
        // A frame from before a sidebar or window resize never stretches or crops.
        XCTAssertEqual(StudioPreviewMotion.presentation(frame: (1100, 1032), drawable: (2752, 2064)), .wait)
        XCTAssertEqual(StudioPreviewMotion.presentation(frame: (2752, 2064), drawable: (2200, 2064)), .wait)
        XCTAssertEqual(StudioPreviewMotion.presentation(frame: (3000, 2250), drawable: (2752, 2064)), .wait)
        XCTAssertEqual(StudioPreviewMotion.presentation(frame: (0, 0), drawable: (2752, 2064)), .wait)
    }

    /// The scale-up keeps orientation: each quadrant of a 2x2 frame fills the
    /// same quadrant of the screen.
    func testUpscaleShaderKeepsOrientation() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: StudioPreviewMotion.shaderSource, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "preview_upscale_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "preview_upscale_fragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let small = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 2, height: 2, mipmapped: false)
        let source = try XCTUnwrap(device.makeTexture(descriptor: small))
        // BGRA: top-left blue, top-right green, bottom-left red, bottom-right white.
        let texels: [UInt8] = [255, 0, 0, 255,  0, 255, 0, 255,  0, 0, 255, 255,  255, 255, 255, 255]
        source.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: texels, bytesPerRow: 8)
        let large = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
        large.usage = [.renderTarget, .shaderRead]; large.storageMode = .shared
        let target = try XCTUnwrap(device.makeTexture(descriptor: large))
        let pass = MTLRenderPassDescriptor(); pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        let command = try XCTUnwrap(queue.makeCommandBuffer()), encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(pipeline); encoder.setFragmentTexture(source, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); encoder.endEncoding()
        command.commit(); command.waitUntilCompleted()
        var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
        target.getBytes(&pixels, bytesPerRow: 64 * 4, from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
        func at(_ x: Int, _ y: Int) -> [UInt8] { Array(pixels[(y * 64 + x) * 4 ..< (y * 64 + x) * 4 + 4]) }
        XCTAssertEqual(at(2, 2), [255, 0, 0, 255]); XCTAssertEqual(at(61, 2), [0, 255, 0, 255])
        XCTAssertEqual(at(2, 61), [0, 0, 255, 255]); XCTAssertEqual(at(61, 61), [255, 255, 255, 255])
    }
}

// MARK: - Project import notes

/// The core's document notes are import notes (`StudioImportNote`): read with
/// exactly the settings they name, shown once per project, never as Preview's
/// slice warnings.
extension StudioPreviewPresentationTests {
    func testImportNotesReadTheCoreNotesAndExactlyTheirSettings() throws {
        let version = "Made with a different Bambu Studio version. 3 settings this version can't use were left out or set to the default."
        let presets = "2 settings didn't fit this version's nozzle layout and came from the project's presets."
        let longValue = String(repeating: "0,", count: 40) + "0"
        let warnings: [[String: Any]] = [
            ["message": version,
             "settings": [["key": "support_type", "was": "tree(future)", "now": "normal(auto)"] as [String: Any],
                          ["key": "flush_volumes_matrix", "was": longValue, "now": "0"],
                          ["key": "future_only_option", "was": "", "now": ""],
                          ["key": "future_only_option", "was": "", "now": ""],
                          ["was": "no key"], 7] as [Any]],
            // Desktop saves plate pictures with every project: no G-code, nothing to redo.
            ["message": "The slice saved in this project will be redone when you slice.",
             "parts": ["Metadata/plate_1.png", "Metadata/plate_1.json", "Metadata/top_1.png"]],
            ["message": presets, "settings": ["nozzle_diameter", "plate 3: filament_map", ""] as [Any]],
            ["message": "   "],
            ["parts": ["Metadata/plate_1.gcode"]],
            ["message": presets]]
        let notes = StudioImportNote.notes(fromDocumentWarnings: warnings)
        XCTAssertEqual(notes.map(\.message), [version, presets], "Each note once; empty and pictures-only notes left out")

        let first = try XCTUnwrap(notes.first)
        XCTAssertEqual(first.settings, [
            StudioImportNote.Setting(key: "support_type", plate: nil, change: .setToDefault, was: "tree(future)"),
            StudioImportNote.Setting(key: "flush_volumes_matrix", plate: nil, change: .setToDefault, was: longValue),
            StudioImportNote.Setting(key: "future_only_option", plate: nil, change: .leftOut)])
        XCTAssertEqual(first.settings.map(\.changeText),
                       ["Set to the default (was \u{201C}tree(future)\u{201D})", "Set to the default", "Left out"],
                       "A short saved value is named; a long list is not")
        XCTAssertNotNil(first.explanation, "Left-out settings say why they are listed")

        let second = try XCTUnwrap(notes.last)
        XCTAssertEqual(second.settings, [StudioImportNote.Setting(key: "nozzle_diameter", plate: nil, change: .fromPresets),
                                         StudioImportNote.Setting(key: "filament_map", plate: 3, change: .fromPresets)])
        XCTAssertEqual(second.settings.map(\.changeText), ["From the project's presets", "From the project's presets"])
        XCTAssertNil(second.explanation)

        // Plain names where the app knows them, a readable key where it doesn't;
        // the project's settings by name, then a plate's own.
        let names = ["support_type": "Type", "nozzle_diameter": "Nozzle diameter", "filament_map": "Filament map"]
        let title: (String) -> String = { names[$0] ?? StudioSettingPolicy.title(for: $0) }
        XCTAssertEqual(first.rows(title: title).map(\.name), ["Flush volumes matrix", "Future only option", "Type"])
        XCTAssertEqual(first.rows(title: title).map(\.key), ["flush_volumes_matrix", "future_only_option", "support_type"])
        XCTAssertEqual(second.rows(title: title).map(\.name), ["Nozzle diameter", "Filament map · Plate 3"])
        XCTAssertEqual(second.rows(title: title).map(\.id), ["0:nozzle_diameter", "3:filament_map"])

        XCTAssertEqual(StudioImportNote.headline([first]), version, "One note reads as itself")
        XCTAssertEqual(StudioImportNote.headline(notes), "2 notes from opening this project")
    }

    func testPreservedPrinterDetailsStayAvailableWithoutMaskingPrintSettings() throws {
        let message = "Some settings are preserved in the project archive but are not interpreted by this engine."
        func note(_ keys: [String]) throws -> StudioImportNote {
            let warning: [String: Any] = ["message": message, "settings": keys.map { ["key": $0] }]
            return try XCTUnwrap(StudioImportNote.notes(fromDocumentWarnings: [warning]).first)
        }
        let printer = try note(["nozzle_type", "extruder_ams_count"])
        XCTAssertTrue(printer.containsOnlyPrinterDetails)
        XCTAssertEqual(printer.settings.count, 2)
        let mixed = try note(["nozzle_type", "future_wall_setting"])
        XCTAssertFalse(mixed.containsOnlyPrinterDetails)
        XCTAssertEqual(mixed.settings.count, 2)
        XCTAssertEqual(mixed.message, "One saved setting isn't applied when slicing.")
    }

    func testSavedSliceNoteStaysOnlyWhenTheProjectHoldsGcode() {
        let message = "The slice saved in this project will be redone when you slice."
        let sliced = StudioImportNote.notes(fromDocumentWarnings: [["message": message,
                                                                    "parts": ["Metadata/plate_1.png", "Metadata/plate_1.GCODE"]]] as [[String: Any]])
        XCTAssertEqual(sliced, [StudioImportNote(message: message, settings: [])])
        XCTAssertEqual(StudioImportNote.notes(fromDocumentWarnings: [["message": message]] as [[String: Any]]).count, 1,
                       "Without a parts list the core's note is kept")
        XCTAssertTrue(StudioImportNote.notes(fromDocumentWarnings: nil).isEmpty)
        XCTAssertTrue(StudioImportNote.notes(fromDocumentWarnings: "not notes").isEmpty)
    }

    func testImportNoteMemoryRemembersEachProjectsNotesOnceAndStaysBounded() {
        let notes = StudioImportNote.notes(fromDocumentWarnings: [["message": "A"], ["message": "B"]] as [[String: Any]])
        let signature = StudioImportNoteMemory.signature(notes)
        XCTAssertEqual(signature.count, 16)
        XCTAssertEqual(signature, StudioImportNoteMemory.signature(notes), "Stable for the same notes")
        XCTAssertNotEqual(signature, StudioImportNoteMemory.signature(Array(notes.prefix(1))), "Different notes show again")
        XCTAssertEqual(StudioImportNoteMemory.signature([]), "")

        let fingerprint = StudioImportNoteMemory.fingerprint(project: UUID(), signature: signature)
        XCTAssertNotEqual(fingerprint, StudioImportNoteMemory.fingerprint(project: UUID(), signature: signature),
                          "Another project's notes are its own")
        var list = StudioImportNoteMemory.remembering(fingerprint, in: [])
        list = StudioImportNoteMemory.remembering(fingerprint, in: list)
        XCTAssertEqual(list, [fingerprint], "Remembered once")
        for index in 0..<(StudioImportNoteMemory.limit + 5) { list = StudioImportNoteMemory.remembering("p\(index)", in: list) }
        XCTAssertEqual(list.count, StudioImportNoteMemory.limit)
        XCTAssertFalse(list.contains(fingerprint), "The oldest go first")
        XCTAssertEqual(list.last, "p\(StudioImportNoteMemory.limit + 4)")
        let again = StudioImportNoteMemory.remembering("p10", in: list)
        XCTAssertEqual(again.count, list.count)
        XCTAssertEqual(again.last, "p10", "Remembering again moves it to the newest end")
    }
}
