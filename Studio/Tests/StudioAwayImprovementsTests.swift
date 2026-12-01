import XCTest
import UIKit
@testable import Studio

final class StudioAwayImprovementsTests: XCTestCase {
    @MainActor
    func testLightAndDarkTextContrast() {
        for light in [true, false] {
            for increased in [true, false] {
                for foreground in [StudioColor.Token.textPrimary, .textValue, .textSecondary, .textTertiary, .accentText, .dangerText, .warning] {
                    for background in [StudioColor.Token.window, .surface, .raised] {
                        let ratio = StudioContrast.ratio(StudioColor.resolved(foreground, increasedContrast: increased, light: light),
                                                        on: StudioColor.resolved(background, increasedContrast: increased, light: light))
                        XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(light) \(increased) \(foreground) on \(background)")
                    }
                }
                XCTAssertGreaterThanOrEqual(StudioContrast.ratio(StudioColor.resolved(.onAccent, increasedContrast: increased, light: light),
                    on: StudioColor.resolved(.accentFill, increasedContrast: increased, light: light)), 4.5)
            }
        }
    }
    @MainActor func testFullLayerReaderUsesCurrentSliceAndRejectsChangedRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 5); await model.slice()
        XCTAssertNil(model.error)
        let overview = try XCTUnwrap(model.preview)
        let path = try XCTUnwrap(overview.detailArchive), revision = try XCTUnwrap(overview.detailRevision)
        let layer = overview.layerHeights.count - 1
        let result = try StudioPreviewDetailReader.load(url: path, heights: overview.layerHeights, revision: revision, layer: layer, part: 0, ranges: overview.ranges)
        XCTAssertEqual(result.1, 1)
        XCTAssertFalse(result.0.sampled)
        XCTAssertFalse((try XCTUnwrap(result.0.segments)).isEmpty)
        XCTAssertTrue((try XCTUnwrap(result.0.segments)).allSatisfy { $0[6] == Double(layer) })
        XCTAssertEqual(result.0.ranges, overview.ranges)
        XCTAssertThrowsError(try StudioPreviewDetailReader.load(url: path, heights: overview.layerHeights, revision: revision + 1, layer: layer, part: 0))
        let detail = StudioPreviewDetail(); detail.enabled = true
        await detail.load(overview: overview, layer: layer)
        XCTAssertNil(detail.issue); XCTAssertFalse(detail.loading)
        XCTAssertNotEqual(detail.display(overview: overview, layer: layer)?.id, overview.id)
        XCTAssertEqual(detail.display(overview: overview, layer: 0)?.id, overview.id, "A different selected layer never shows stale detail")
        detail.enabled = false; await detail.load(overview: overview, layer: layer)
        XCTAssertEqual(detail.display(overview: overview, layer: layer)?.id, overview.id)
    }

    func testPointCodecMatchesDesktopAndKeepsCoordinates() {
        XCTAssertEqual(StudioStructuredSetting.rows("-4.25x0,256x256,0x256", type: "points"), [["-4.25","0"],["256","256"],["0","256"]])
        XCTAssertEqual(StudioStructuredSetting.rows("1,2,3", type: "point3"), [["1","2","3"]])
        XCTAssertEqual(StudioStructuredSetting.rows("1x2", type: "point"), [["1","2"]])
        XCTAssertNil(StudioStructuredSetting.rows("1x2x3", type: "points"))
        XCTAssertNil(StudioStructuredSetting.rows("G28", type: "string"))
        XCTAssertEqual(StudioStructuredSetting.encode([["-4.25","0"],["256","256"]], type: "points"), "-4.25x0,256x256")
    }
    func testCoordinateSummariesKeepMeaningAndDoNotInventUnits() {
        func definition(_ key: String, _ type: String) -> StudioSettingDefinition {
            StudioSettingDefinition(key: key, type: type, label: key, category: "", description: "", unit: "",
                minimum: nil, maximum: nil, mode: "advanced", enumChoices: [], readonly: false,
                nullable: false, multiline: false, aliases: [])
        }
        let area = definition("printable_area", "points")
        XCTAssertEqual(area.valueSummary("0x0,330x0,330x320,0x320", context: [:]), "4 points · 330 × 320 mm")
        XCTAssertEqual(area.valueSummary("", context: [:]), "Not set")
        XCTAssertEqual(definition("extruder_offset", "points").valueSummary("0x0,0x0", context: [:]), "Point 1: X 0 · Y 0\nPoint 2: X 0 · Y 0")
        XCTAssertEqual(definition("best_object_pos", "point").valueSummary("0.3,0.5", context: [:]), "X 0.3 · Y 0.5")
    }
    func testHistoryRejectsLinksAndOversizedMetadataAndPreservesArchive() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let projects = root.appendingPathComponent("Projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let id = UUID(), archive = projects.appendingPathComponent("\(id.uuidString).3mf")
        try Data("synthetic archive".utf8).write(to: archive)
        let record = StudioProjectVersion(id: id, projectID: UUID(), title: "Cube", created: Date(), objectCount: 1, checkpoint: false, triangles: [])
        try StudioProjectHistory.write(record, root: root)
        try StudioProjectHistory.preserve(id, root: root)
        XCTAssertTrue(try XCTUnwrap(StudioProjectHistory.metadata(id, root: root)).checkpoint)
        let metadata = projects.appendingPathComponent("\(id.uuidString).json")
        try Data(repeating: 32, count: StudioProjectHistory.metadataLimit + 1).write(to: metadata)
        XCTAssertThrowsError(try StudioProjectHistory.metadata(id, root: root))
        XCTAssertEqual(try StudioProjectHistory.list(root: root).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        let linkedID = UUID()
        try FileManager.default.createSymbolicLink(at: projects.appendingPathComponent("\(linkedID.uuidString).3mf"), withDestinationURL: archive)
        XCTAssertThrowsError(try StudioProjectHistory.archive(linkedID, root: root))
    }
    @MainActor func testHistoryRestorePreservesCurrentWorkAndReopensChosenVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); XCTAssertNil(model.error)
        await model.addShape(.cube, size: 5); XCTAssertNil(model.error)
        XCTAssertTrue(awaitValue: await model.saveProjectVersion())
        let initialVersions = try await model.projectVersions()
        let saved = try XCTUnwrap(initialVersions.first(where: { $0.checkpoint }))
        await model.addShape(.cube, size: 7); XCTAssertEqual(model.objects.count, 2)
        XCTAssertTrue(awaitValue: await model.restoreProjectVersion(saved))
        XCTAssertEqual(model.objects.count, 1)
        let versions = try await model.projectVersions()
        XCTAssertTrue(versions.contains { $0.checkpoint && $0.objectCount == 2 })
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await reopened.start(); XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.objects.count, 1)
    }
}

private func XCTAssertTrue(awaitValue value: Bool, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(value, file: file, line: line)
}
