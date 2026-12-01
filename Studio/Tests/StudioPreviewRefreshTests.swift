import XCTest
@testable import Studio

final class StudioPreviewRefreshTests: XCTestCase {
    private func statistics(_ filaments: String, cost: Double = 1.25) throws -> StudioSliceStatistics {
        try XCTUnwrap(StudioSliceStatistics(json: Data("""
        {"schema_version":1,"filaments":\(filaments),"totals":{"cost":\(cost)}}
        """.utf8)))
    }

    func testMissingPriceIgnoresUnusedSlotsAndIncludesPurgeOnlyFilament() throws {
        let stats = try statistics("""
        [{"index":1,"total_g":10}, {"index":2,"total_g":0},
         {"index":3,"flushed_g":2}, {"index":4,"tower_m":0.4}]
        """)
        XCTAssertEqual(StudioSliceStatistics.usedSlots(statistics: stats, tools: [0, 0]), [0, 2, 3])
        XCTAssertEqual(StudioSliceStatistics.missingPriceSlots(statistics: stats, tools: [0], serializedPrices: "20,0,30,40"), [])
        XCTAssertEqual(StudioSliceStatistics.missingPriceSlots(statistics: stats, tools: [0], serializedPrices: "20,0,0,40"), [2])
    }

    func testMissingPricesPreserveSlotIndicesAndRejectInvalidPrices() {
        XCTAssertEqual(StudioSliceStatistics.missingPriceSlots(statistics: nil, tools: [0, 2, 4], serializedPrices: "25,,0,40"), [2, 4])
        XCTAssertEqual(StudioSliceStatistics.missingPriceSlots(statistics: nil, tools: [0, 1, 2, 3], serializedPrices: "nan,-1,inf,0"), [0, 1, 2, 3])
        XCTAssertEqual(StudioSliceStatistics.missingPriceSlots(statistics: nil, tools: [2], serializedPrices: nil), [2])
        XCTAssertEqual(StudioSliceStatistics.missingPriceSlots(statistics: nil, tools: [], serializedPrices: nil), [])
    }

    func testApproximateCostUsesExistingSharedUnitAndMissingPriceTakesPriority() {
        XCTAssertEqual(StudioSliceStatistics.approximateCostText(1.256, missingPriceSlots: []), "≈1.26")
        XCTAssertEqual(StudioSliceStatistics.approximateCostText(0, missingPriceSlots: []), "≈0.00")
        XCTAssertEqual(StudioSliceStatistics.approximateCostText(1.25, missingPriceSlots: [2]), "Add price")
        XCTAssertEqual(StudioSliceStatistics.approximateCostText(nil, missingPriceSlots: [0]), "Add price")
        XCTAssertEqual(StudioSliceStatistics.approximateCostText(nil, missingPriceSlots: []), "—")
        XCTAssertEqual(StudioSliceStatistics.approximateCostText(.infinity, missingPriceSlots: []), "—")
    }

    func testReadOnlyGcodeCannotOfferUnrelatedProjectPriceAndPreservesReportedCost() throws {
        XCTAssertEqual(StudioSliceStatistics.missingPriceSlots(statistics: nil, tools: [0], serializedPrices: "0",
                                                               canEditPrices: false), [])
        let noCost = try XCTUnwrap(StudioSliceStatistics(json: Data("{\"schema_version\":1}".utf8)))
        XCTAssertNil(noCost.reportedCost)
        XCTAssertEqual(try statistics("[]", cost: 0).reportedCost, 0)
        XCTAssertEqual(try statistics("[]", cost: 1.25).reportedCost, 1.25)
    }

    func testSchemeDefaultUsesDistinctUsedMaterials() {
        XCTAssertEqual(StudioPreviewScheme.defaultForUsedTools([]), .lineType)
        XCTAssertEqual(StudioPreviewScheme.defaultForUsedTools([2, 2]), .lineType)
        XCTAssertEqual(StudioPreviewScheme.defaultForUsedTools([0, 2]), .filament)
        XCTAssertTrue(StudioPreviewScheme.allCases.contains(.summary))
    }

    func testDetailChipRequiresSampledOverviewAndHidesDuringDetailRecovery() {
        let full = SlicePreview(layerHeights: [0.2], segments: [], sampled: false)
        let sampled = SlicePreview(layerHeights: [0.2], segments: [], sampled: true)
        XCTAssertFalse(StudioPreviewDetailPresentation.showsChip(overview: nil, detailEnabled: false))
        XCTAssertFalse(StudioPreviewDetailPresentation.showsChip(overview: full, detailEnabled: false))
        XCTAssertTrue(StudioPreviewDetailPresentation.showsChip(overview: sampled, detailEnabled: false))
        XCTAssertFalse(StudioPreviewDetailPresentation.showsChip(overview: sampled, detailEnabled: true))
    }

    func testPreferenceKeysAreIsolatedPerTestSessionAndDoNotReuseOldGcodeDefault() {
        let base = "preview.gcodeWindow.docked.v1"
        XCTAssertEqual(StudioPreviewPreferences.key(base, environment: [:]), base)
        XCTAssertEqual(StudioPreviewPreferences.key(base, environment: ["STUDIO_UI_TEST_SESSION": "A"]), base + ".A")
        XCTAssertNotEqual(StudioPreviewPreferences.key(base, environment: ["STUDIO_UI_TEST_SESSION": "A"]),
                          StudioPreviewPreferences.key(base, environment: ["STUDIO_UI_TEST_SESSION": "B"]))
        XCTAssertNotEqual(base, "preview.gcodeWindow")
    }
}
