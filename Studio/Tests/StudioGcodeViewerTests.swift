import XCTest
@testable import Studio

/// Desktop's preview-only G-code: a .gcode file shows in Preview, the project
/// and its own slice stay, and Close brings the slice back.
final class StudioGcodeViewerTests: XCTestCase {
    func testViewerPaletteAndNamesAreIndependentOfTheOpenProject() {
        let viewer = StudioGcodeViewer(name: "Other printer.gcode", layers: 2, estimatedSeconds: 10,
                                      filamentColors: ["#FF0000", "bad", "#00FF00"],
                                      filamentNames: ["Saved red PLA", "", "Saved green PETG"])
        XCTAssertEqual(viewer.materialColors.configuredValue(at: 0)?.rgba, SIMD4<Float>(1, 0, 0, 1))
        XCTAssertNil(viewer.materialColors.configuredValue(at: 1), "A missing colour cannot shift the next filament's slot")
        XCTAssertEqual(viewer.materialColors.configuredValue(at: 2)?.rgba, SIMD4<Float>(0, 1, 0, 1))
        XCTAssertEqual(viewer.materialName(at: 0), "Saved red PLA")
        XCTAssertEqual(viewer.materialName(at: 1), "Material 2")
        XCTAssertEqual(viewer.materialName(at: 3), "Material 4")
        let unknown = StudioGcodeViewer(name: "No metadata.gcode", layers: 1, estimatedSeconds: 0)
        XCTAssertEqual(unknown.materialColors.value(at: 0), StudioMaterialColors.unavailable)
        XCTAssertEqual(unknown.materialName(at: 0), "Material 1")
    }

    @MainActor
    func testAGcodeFileShowsInPreviewAndCloses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioGcodeView-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        await model.slice()
        XCTAssertNil(model.error)
        let sliced = try XCTUnwrap(model.preview)
        let gcode = try XCTUnwrap(model.gcodeURL)
        // A copy in Application Support, as a file from Files would be.
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioGcodeView-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Cube.gcode")
        // A separately saved file can have a different palette from the open
        // project. Exercise the real core -> model boundary, retaining slots.
        let contents = try String(contentsOf: gcode, encoding: .utf8)
        XCTAssertTrue(contents.contains("; filament_colour ="))
        XCTAssertTrue(contents.contains("; filament_settings_id ="))
        let external = contents.components(separatedBy: "\n").map { line in
            if line.hasPrefix("; filament_colour =") { return "; filament_colour = #F01020;#20E040" }
            if line.hasPrefix("; filament_settings_id =") { return "; filament_settings_id = \"External red\";\"\"" }
            return line
        }.joined(separator: "\n")
        try external.write(to: file, atomically: true, encoding: .utf8)

        let objects = model.objects.map(\.id)
        await model.openGcode(file)
        XCTAssertNil(model.error)
        let viewer = try XCTUnwrap(model.gcodeViewer)
        XCTAssertEqual(viewer.name, "Cube.gcode")
        XCTAssertEqual(viewer.filamentColors, ["#F01020", "#20E040"])
        XCTAssertEqual(viewer.filamentNames, ["External red", ""])
        XCTAssertEqual(viewer.materialName(at: 1), "Material 2")
        XCTAssertEqual(viewer.layers, sliced.layerHeights.count, "The same layers as the slice it came from")
        XCTAssertEqual(model.workspace, .preview)
        XCTAssertNotEqual(model.preview?.id, sliced.id, "The file's own preview is shown")
        XCTAssertFalse(model.canSlice, "Nothing to slice while a G-code file shows")
        XCTAssertFalse(model.canExportGcode)
        XCTAssertEqual(model.objects.map(\.id), objects, "The project is untouched")

        model.closeGcode()
        XCTAssertNil(model.gcodeViewer)
        XCTAssertEqual(model.preview?.id, sliced.id, "The project's slice comes back")
    }
}
