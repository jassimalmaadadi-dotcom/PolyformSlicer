import XCTest
@testable import Studio

/// Decoding and desktop-format tests for the slice report's "statistics"
/// object (core/SliceStatistics.hpp → StudioSliceStatistics).
final class StudioSliceStatisticsTests: XCTestCase {
    /// The shape core/SliceStatistics.hpp writes: an H2C-style plate with two
    /// filaments, flushing and a prime tower, no silent estimate.
    private static let report = #"""
    {
      "schema_version": 1,
      "filaments": [
        {"index": 1, "colour": "#00AE42", "type": "PLA",
         "model_m": 4.123456, "model_g": 12.3456, "support_m": 0.0, "support_g": 0.0,
         "flushed_m": 0.512, "flushed_g": 1.526, "tower_m": 0.204, "tower_g": 0.6049,
         "total_m": 4.839456, "total_g": 14.4765, "cost": 0.36},
        {"index": 3, "colour": "#FFFFFF", "type": "PETG",
         "model_m": 1.005, "model_g": 3.0, "support_m": 0.0, "support_g": 0.0,
         "flushed_m": 0.25, "flushed_g": 0.75, "tower_m": 0.1, "tower_g": 0.3,
         "total_m": 1.355, "total_g": 4.05, "cost": 0.1}
      ],
      "columns": {"model": true, "support": false, "flushed": true, "tower": true},
      "totals": {"total_m": 6.194456, "total_g": 18.5265, "cost": 0.46,
                 "model_m": 5.128456, "model_g": 15.3456, "support_m": 0.0, "support_g": 0.0,
                 "flushed_m": 0.762, "flushed_g": 2.276, "tower_m": 0.304, "tower_g": 0.9049,
                 "table_total_m": 6.194456, "table_total_g": 18.5265,
                 "model_filament_m": 5.128456, "model_filament_g": 15.3456},
      "times": {"normal_s": 5025.5, "prepare_s": 361.0, "timelapse_s": 0.0, "model_s": 4664.5},
      "roles": [
        {"role": 1, "name": "Inner wall", "seconds": 1200.25, "percent": 23.883, "used_m": 1.5, "used_g": 4.5},
        {"role": 2, "name": "Outer wall", "seconds": 2.5, "percent": 0.0497, "used_m": 0.01, "used_g": 0.03},
        {"role": 20, "name": "Flush", "seconds": 0.0, "percent": 0.0, "used_m": 0.762, "used_g": 2.276}
      ],
      "travel": {"seconds": 300.0, "percent": 5.9696},
      "filament_changes": 4,
      "flush_filament_changes": 3,
      "layer_times_s": [0.0, 12.5, 30.25, 8.0],
      "layer_time_range_s": [8.0, 30.25]
    }
    """#

    private func decode(_ text: String) throws -> StudioSliceStatistics {
        try XCTUnwrap(StudioSliceStatistics(json: Data(text.utf8)))
    }

    // MARK: Decoding

    func testDecodesEngineReportIntoTypedStatistics() throws {
        let stats = try decode(Self.report)
        XCTAssertEqual(stats.filaments.map(\.index), [1, 3])
        XCTAssertEqual(stats.filaments.map(\.slot), [0, 2])
        let first = stats.filaments[0]
        XCTAssertEqual(first.colour, "#00AE42")
        XCTAssertEqual(first.type, "PLA")
        XCTAssertEqual(first.model, .init(meters: 4.123456, grams: 12.3456))
        XCTAssertEqual(first.flushed, .init(meters: 0.512, grams: 1.526))
        XCTAssertEqual(first.tower, .init(meters: 0.204, grams: 0.6049))
        XCTAssertEqual(first.support, .zero)
        XCTAssertEqual(first.total, .init(meters: 4.839456, grams: 14.4765))
        XCTAssertEqual(first.cost, 0.36)
        XCTAssertEqual(stats.columns, .init(model: true, support: false, flushed: true, tower: true))
        XCTAssertEqual(stats.totals.used, .init(meters: 6.194456, grams: 18.5265))
        XCTAssertEqual(stats.totals.cost, 0.46)
        XCTAssertEqual(stats.totals.modelFilament, .init(meters: 5.128456, grams: 15.3456))
        XCTAssertEqual(stats.times.normal, .init(total: 5025.5, prepare: 361, modelPrinting: 4664.5))
        XCTAssertNil(stats.times.silent)
        XCTAssertEqual(stats.roles.map(\.role), [1, 2, 20])
        XCTAssertEqual(stats.roles.map(\.name), ["Inner wall", "Outer wall", "Flush"])
        XCTAssertNil(stats.roles[0].silentSeconds)
        XCTAssertEqual(stats.travel.seconds, 300)
        XCTAssertEqual(stats.filamentChanges, 4)
        XCTAssertEqual(stats.flushFilamentChanges, 3)
        XCTAssertEqual(stats.layerTimes, [0, 12.5, 30.25, 8])
    }

    /// The Preview move slider's "Layer time": only a real, positive engine time.
    func testLayerTimeIsOnlyTheEnginesOwnPerLayerTime() throws {
        let stats = try decode(Self.report)
        XCTAssertNil(stats.layerTime(at: 0), "Layer 1 without its start G-code has no time to show")
        XCTAssertEqual(stats.layerTime(at: 1), 12.5)
        XCTAssertEqual(stats.layerTime(at: 3), 8)
        XCTAssertNil(stats.layerTime(at: 4))
        XCTAssertNil(stats.layerTime(at: -1))
    }

    func testOlderReportsAndUnknownShapesHaveNoStatistics() {
        XCTAssertNil(StudioSliceStatistics(json: nil))
        XCTAssertNil(StudioSliceStatistics(json: Data()))
        // The placeholder engine wrote an empty object.
        XCTAssertNil(StudioSliceStatistics(json: Data("{}".utf8)))
        XCTAssertNil(StudioSliceStatistics(json: Data(#"{"schema_version": 0}"#.utf8)))
        XCTAssertNil(StudioSliceStatistics(json: Data("[1, 2]".utf8)))
        XCTAssertNil(StudioSliceStatistics(json: Data("not json".utf8)))
        XCTAssertNil(StudioSliceStatistics(json: Data(#"{"schema_version": 1, "filaments": "PLA"}"#.utf8)))

        XCTAssertNil(SliceSummary(estimatedSeconds: 60, layers: 3, toolCount: 1).statistics)
        let summary = SliceSummary(estimatedSeconds: 5025, layers: 4, toolCount: 2, statisticsJSON: Data(Self.report.utf8))
        XCTAssertEqual(summary.statistics?.filaments.count, 2)
    }

    func testPartialAndNonFiniteValuesDecodeAsZero() throws {
        // nlohmann::json writes NaN / infinity as null.
        let stats = try decode(#"""
        {"schema_version": 1,
         "filaments": [{"index": 2, "model_g": null}, {"index": 0}, {"colour": "#000000"}],
         "times": {"normal_s": 90.0, "silent_s": null},
         "roles": [{"role": 4, "seconds": null}, {"name": "No role"}],
         "layer_times_s": [null, 5.0]}
        """#)
        XCTAssertEqual(stats.filaments.map(\.index), [2], "Rows without a valid 1-based index are dropped")
        XCTAssertEqual(stats.filaments[0].model, .zero)
        XCTAssertEqual(stats.filaments[0].colour, "")
        XCTAssertEqual(stats.columns, .init())
        XCTAssertEqual(stats.totals.used, .zero)
        XCTAssertEqual(stats.times.normal.total, 90)
        XCTAssertEqual(stats.times.normal.modelPrinting, 90, "Model printing time falls back to total − prepare − timelapse")
        XCTAssertNil(stats.times.silent)
        XCTAssertEqual(stats.roles.map(\.role), [4])
        XCTAssertEqual(stats.roles[0].seconds, 0)
        XCTAssertEqual(stats.travel, .init(seconds: 0, silentSeconds: nil))
        XCTAssertEqual(stats.layerTimes, [0, 5])
        XCTAssertEqual(stats.filamentChanges, 0)
    }

    func testFloatTimesSurviveTheModelsJSONRoundTripExactly() throws {
        // StudioModel re-serializes the report's object with JSONSerialization;
        // the engine's float seconds must come back bit-identical.
        let seconds = Float(1234.5677)
        let text = #"{"schema_version": 1, "times": {"normal_s": \#(Double(seconds))}, "roles": [{"role": 1, "seconds": \#(Double(seconds))}]}"#
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let data = try JSONSerialization.data(withJSONObject: object)
        let stats = try XCTUnwrap(StudioSliceStatistics(json: data))
        XCTAssertEqual(stats.times.normal.total, seconds)
        XCTAssertEqual(stats.roles.first?.seconds, seconds)
    }

    // MARK: Desktop formats

    func testShortTimeMatchesBambuShortTimeOfGetTimeDhms() {
        let cases: [(Float, String)] = [
            (0, "0s"), (0.4, "<1s"), (0.9999999, "1s"), (1, "1s"), (1.5, "1s"), (59.9, "59s"),
            (60, "1m0s"), (125.7, "2m5s"), (3599, "59m59s"),
            (3600, "1h0m"), (3629, "1h0m"), (3630, "1h1m"), (5025.5, "1h24m"),
            (7199.5, "2h0m"), (86399, "1d0h0m"), (86400, "1d0h0m"), (90061, "1d1h1m"), (95_430, "1d2h31m"),
        ]
        for (seconds, expected) in cases {
            XCTAssertEqual(StudioSliceStatistics.shortTime(seconds), expected, "\(seconds) s")
        }
        XCTAssertEqual(StudioSliceStatistics.shortTime(.nan), "0s")
        XCTAssertEqual(StudioSliceStatistics.shortTime(.infinity), "0s")
        // Desktop quirk: a negative time prints nothing.
        XCTAssertEqual(StudioSliceStatistics.shortTime(-5), "")
    }

    func testPercentMatchesTheLineTypeTable() {
        XCTAssertEqual(StudioSliceStatistics.percentText(0, of: 100), "0%")
        XCTAssertEqual(StudioSliceStatistics.percentText(5, of: 0), "0%")
        XCTAssertEqual(StudioSliceStatistics.percentText(0.05, of: 100), "<0.1%")
        // Float 0.1 / 100 is just above the double 0.001 threshold.
        XCTAssertEqual(StudioSliceStatistics.percentText(0.1, of: 100), "0.1%")
        XCTAssertEqual(StudioSliceStatistics.percentText(25, of: 100), "25.0%")
        XCTAssertEqual(StudioSliceStatistics.percentText(1, of: 3), "33.3%")
        XCTAssertEqual(StudioSliceStatistics.percentText(2, of: 3), "66.7%")
        XCTAssertEqual(StudioSliceStatistics.percentText(1200.25, of: 5025.5), "23.9%")
    }

    func testUsageAndCostUseTheLegendPrintfFormats() {
        let usage = StudioSliceStatistics.Usage(meters: 12.3456, grams: 1234.5)
        XCTAssertEqual(usage.lengthText, "12.35 m")
        XCTAssertEqual(usage.weightText, "1234.50 g")
        XCTAssertEqual(StudioSliceStatistics.summaryText(usage), "12.35 m / 1234.50 g")
        XCTAssertEqual(StudioSliceStatistics.costText(0), "0.00")
        XCTAssertEqual(StudioSliceStatistics.costText(0.456), "0.46")
        XCTAssertEqual(StudioSliceStatistics.Usage.zero.lengthText, "0.00 m")
    }

    // MARK: Presentation

    func testLineTypeRowsAndTravelUseTheModeTime() throws {
        let stats = try decode(Self.report)
        let (inner, outer, flush) = (stats.roles[0], stats.roles[1], stats.roles[2])
        XCTAssertEqual(stats.timeText(of: inner, mode: .normal), "20m0s")
        XCTAssertEqual(stats.percentText(of: inner, mode: .normal), "23.9%")
        XCTAssertEqual(stats.timeText(of: outer, mode: .normal), "2s")
        XCTAssertEqual(stats.percentText(of: outer, mode: .normal), "<0.1%")
        XCTAssertEqual(stats.timeText(of: flush, mode: .normal), "", "A role without time leaves the Time cell blank")
        XCTAssertEqual(stats.percentText(of: flush, mode: .normal), "0%")
        XCTAssertEqual(inner.used.weightText, "4.50 g")
        XCTAssertEqual(stats.travelTimeText(.normal), "5m0s")
        XCTAssertEqual(stats.travelPercentText(.normal), "6.0%")
        // Without a silent estimate the silent mode shows the normal numbers.
        XCTAssertEqual(stats.estimate(.silent), stats.times.normal)
        XCTAssertEqual(stats.timeText(of: inner, mode: .silent), "20m0s")
    }

    func testTimeEstimationRowsFollowTheDesktop() throws {
        let stats = try decode(Self.report)
        XCTAssertFalse(stats.offersSilentMode)
        XCTAssertEqual(stats.estimationTitle(lineType: true, mode: .normal), "Total Estimation")
        XCTAssertEqual(stats.estimationTitle(lineType: false, mode: .normal), "Time Estimation")
        XCTAssertEqual(stats.prepareTitle, "Prepare time")
        XCTAssertEqual(stats.prepareText(.normal), "6m1s")
        XCTAssertEqual(StudioSliceStatistics.shortTime(stats.times.normal.modelPrinting), "1h18m")
        XCTAssertEqual(StudioSliceStatistics.shortTime(stats.times.normal.total), "1h24m")
        XCTAssertEqual(stats.layerTimeRange, 8...30.25, "The engine's desktop Layer Time range")

        let timelapse = try decode(#"{"schema_version": 1, "times": {"normal_s": 4000, "prepare_s": 360, "timelapse_s": 90}}"#)
        XCTAssertEqual(timelapse.prepareTitle, "Prepare and timelapse time")
        XCTAssertEqual(timelapse.prepareText(.normal), "6m0s + 1m30s")
        XCTAssertEqual(timelapse.times.normal.modelPrinting, 3550)

        let noPrepare = try decode(#"{"schema_version": 1, "times": {"normal_s": 40}}"#)
        XCTAssertNil(noPrepare.prepareText(.normal), "The prepare row is hidden at zero")
        XCTAssertNil(noPrepare.layerTimeRange)
    }

    func testLayerTimeRowUsesOnlyTheEnginesDesktopRange() throws {
        // Raw layer times are not turned into a range here: layer 1 of an
        // engine without the start-G-code adjustment would include heating
        // and calibration, so without the engine range the row is hidden.
        let rawOnly = try decode(#"{"schema_version": 1, "times": {"normal_s": 900}, "layer_times_s": [510.0, 90.0, 60.0]}"#)
        XCTAssertEqual(rawOnly.layerTimes, [510, 90, 60])
        XCTAssertNil(rawOnly.layerTimeRange)
        let ranged = try decode(#"{"schema_version": 1, "layer_times_s": [90.0, 60.0], "layer_time_range_s": [60.0, 90.0]}"#)
        XCTAssertEqual(ranged.layerTimeRange, 60...90)
        XCTAssertEqual(StudioSliceStatistics.shortTime(ranged.layerTimeRange!.upperBound), "1m30s")
        for invalid in [#"[90.0, 60.0]"#, #"[0.0, 60.0]"#, #"[60.0]"#, #"[null, 60.0]"#, #"[]"#] {
            let stats = try decode(#"{"schema_version": 1, "layer_time_range_s": \#(invalid)}"#)
            XCTAssertNil(stats.layerTimeRange, invalid)
        }
    }

    func testSilentModeIsOfferedOnlyWhenItRoundsDifferently() throws {
        let silent = try decode(#"""
        {"schema_version": 1,
         "times": {"normal_s": 3600, "prepare_s": 300, "timelapse_s": 0, "model_s": 3300,
                   "silent_s": 4000, "silent_prepare_s": 320, "silent_model_s": 3680},
         "roles": [{"role": 1, "name": "Inner wall", "seconds": 1800, "silent_seconds": 2000}],
         "travel": {"seconds": 36, "silent_seconds": 40}}
        """#)
        XCTAssertTrue(silent.offersSilentMode)
        XCTAssertEqual(silent.estimate(.silent), .init(total: 4000, prepare: 320, modelPrinting: 3680))
        XCTAssertEqual(silent.estimationTitle(lineType: true, mode: .normal), "Total Estimation [Normal mode]")
        XCTAssertEqual(silent.estimationTitle(lineType: false, mode: .silent), "Time Estimation [Silent mode]")
        XCTAssertEqual(silent.timeText(of: silent.roles[0], mode: .silent), "33m20s")
        XCTAssertEqual(silent.percentText(of: silent.roles[0], mode: .silent), "50.0%")
        XCTAssertEqual(silent.percentText(of: silent.roles[0], mode: .normal), "50.0%")
        XCTAssertEqual(silent.travelPercentText(.silent), "1.0%")
        XCTAssertEqual(silent.prepareText(.silent), "5m20s")

        let same = try decode(#"{"schema_version": 1, "times": {"normal_s": 3600, "silent_s": 3605}}"#)
        XCTAssertNotNil(same.times.silent)
        XCTAssertFalse(same.offersSilentMode, "1h0m in both modes: no switch, no mode suffix")
        XCTAssertEqual(same.estimationTitle(lineType: false, mode: .normal), "Time Estimation")

        let zero = try decode(#"""
        {"schema_version": 1, "times": {"normal_s": 3600, "silent_s": 0},
         "roles": [{"role": 1, "seconds": 5, "silent_seconds": 7}]}
        """#)
        XCTAssertNil(zero.times.silent)
        XCTAssertNil(zero.roles[0].silentSeconds, "Silent role times are ignored without a silent estimate")
    }

    func testFilamentTableColumnsFollowTheDesktopMask() throws {
        let stats = try decode(Self.report)
        XCTAssertTrue(stats.columns.showsTotal)
        let first = stats.filaments[0]
        XCTAssertEqual(stats.headline(first), first.total)
        XCTAssertEqual(stats.breakdown(first).map(\.title), ["Model", "Flushed", "Tower"])
        XCTAssertEqual(stats.breakdown(first).map(\.usage.weightText), ["12.35 g", "1.53 g", "0.60 g"])
        XCTAssertEqual(stats.breakdown(first).map(\.usage.lengthText), ["4.12 m", "0.51 m", "0.20 m"])
        XCTAssertEqual(stats.totalHeadline, stats.totals.table)
        XCTAssertEqual(stats.breakdown(nil).map(\.usage), [stats.totals.model, stats.totals.flushed, stats.totals.tower])

        // Model only: the single-column layout, no Total column.
        let single = try decode(#"""
        {"schema_version": 1, "columns": {"model": true},
         "filaments": [{"index": 1, "model_m": 2.0, "model_g": 6.0, "total_m": 2.0, "total_g": 6.0}],
         "totals": {"model_m": 2.0, "model_g": 6.0, "table_total_m": 2.0, "table_total_g": 6.0}}
        """#)
        XCTAssertFalse(single.columns.showsTotal)
        XCTAssertEqual(single.headline(single.filaments[0]), .init(meters: 2, grams: 6))
        XCTAssertTrue(single.breakdown(single.filaments[0]).isEmpty)
        XCTAssertEqual(single.totalHeadline, .init(meters: 2, grams: 6))
    }
}
