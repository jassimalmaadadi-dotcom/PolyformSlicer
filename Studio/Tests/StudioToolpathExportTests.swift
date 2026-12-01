import XCTest
@testable import Studio

/// Desktop's Export toolpaths as OBJ: Preview's view becomes the engine's
/// export options, and the export hands Files a folder with the OBJ and .mtl.
final class StudioToolpathExportTests: XCTestCase {
    private func preview() -> SlicePreview {
        // Two layers; rows: x0 y0 z0 x1 y1 z1 layer tool role type width height speed fan temperature flow layer_time aux_fan gcode_line.
        let rows: [[Double]] = [
            [0, 0, 0.2, 10, 0, 0.2, 0, 0, 1, 10, 0.4, 0.2, 50, 0, 220, 2, 10, 0, 40],
            [10, 0, 0.2, 10, 10, 0.2, 0, 1, 2, 10, 0.4, 0.2, 200, 100, 220, 8, 10, 0, 41],
            [10, 10, 0.4, 0, 10, 0.4, 1, 0, 1, 10, 0.4, 0.2, 80, 50, 225, 3, 12, 0, 90],
            [0, 10, 0.4, 0, 0, 0.4, 1, 0, 1, 10, 0.4, 0.2, 80, 50, 225, 3, 12, 0, 91],
        ]
        return SlicePreview(layerHeights: [0.2, 0.4], segments: rows, sampled: false)
    }

    func testFilamentSchemeSendsTheSlotColoursAndTheShownLayers() {
        let palette: [SIMD4<Float>] = [SIMD4(1, 0, 0, 1), SIMD4(0, 0, 1, 1), SIMD4(0.6, 0.6, 0.6, 1)]
        let request = StudioToolpathExportRequest(colorMode: .material, materialPalette: palette, preview: preview(), layer: 1,
                                                  lowestLayer: nil, hiddenRoles: [2], hiddenTools: [1], moveFraction: nil, currentMoveRow: nil)
        XCTAssertEqual(request.firstLayer, 0)
        XCTAssertEqual(request.lastLayer, 1)
        XCTAssertEqual(request.lastLine, 0, "The whole top layer")
        XCTAssertEqual(request.hiddenRoles, [2])
        XCTAssertEqual(request.hiddenTools, [1])
        XCTAssertEqual(request.mode, "material")
        XCTAssertNil(request.value)
        XCTAssertEqual(request.palette.count, 3, "Each slot, then the unknown-slot colour")
        XCTAssertEqual(request.palette[1], [0, 0, 1])
        let options = request.options
        XCTAssertEqual(options["last_layer"] as? Int, 1)
        XCTAssertEqual((options["color"] as? [String: Any])?["mode"] as? String, "material")
        XCTAssertNil((options["color"] as? [String: Any])?["value"])
    }

    func testRangeSchemeSendsItsValueRangeAndDesktopColours() {
        let request = StudioToolpathExportRequest(colorMode: .speed, materialPalette: [], preview: preview(), layer: 1,
                                                  lowestLayer: 1, hiddenRoles: [], hiddenTools: [], moveFraction: nil, currentMoveRow: nil)
        XCTAssertEqual(request.mode, "range")
        XCTAssertEqual(request.value, "speed")
        XCTAssertEqual(request.range, [50, 200], "Preview's legend range for speed")
        XCTAssertEqual(request.palette.count, 10)
        XCTAssertEqual(request.palette.first, [1, 0, 1], "Desktop's lowest range colour first")
        XCTAssertEqual(request.firstLayer, 1, "The lower thumb's layer")
        XCTAssertEqual(StudioToolpathExportRequest.valueName(.layerTime), "layer_time")
        XCTAssertEqual(StudioToolpathExportRequest.valueName(.auxFan), "aux_fan")
        let feature = StudioToolpathExportRequest(colorMode: .feature, materialPalette: [], preview: preview(), layer: 0,
                                                  lowestLayer: nil, hiddenRoles: [], hiddenTools: [], moveFraction: nil, currentMoveRow: nil)
        XCTAssertEqual(feature.mode, "feature")
        XCTAssertEqual(feature.palette.count, StudioViewportPalette.featurePalette.count)
    }

    func testTheMoveSliderStopsTheTopLayerAtItsGcodeLine() {
        let atMove = StudioToolpathExportRequest(colorMode: .material, materialPalette: [], preview: preview(), layer: 1,
                                                 lowestLayer: nil, hiddenRoles: [], hiddenTools: [], moveFraction: 0.5, currentMoveRow: 2)
        XCTAssertEqual(atMove.lastLine, 90, "The tool marker's move")
        XCTAssertEqual(atMove.lastLayer, 1)
        let noMove = StudioToolpathExportRequest(colorMode: .material, materialPalette: [], preview: preview(), layer: 1,
                                                 lowestLayer: nil, hiddenRoles: [], hiddenTools: [], moveFraction: 0, currentMoveRow: nil)
        XCTAssertEqual(noMove.lastLayer, 0, "No move of the top layer shows yet")
        XCTAssertEqual(noMove.lastLine, 0)
        let clamped = StudioToolpathExportRequest(colorMode: .material, materialPalette: [], preview: preview(), layer: 9,
                                                  lowestLayer: 5, hiddenRoles: [], hiddenTools: [], moveFraction: nil, currentMoveRow: nil)
        XCTAssertEqual(clamped.lastLayer, 1)
        XCTAssertEqual(clamped.firstLayer, 1)
    }

    /// STL exports and Save project copy retain their distinct output semantics.
    @MainActor
    func testAllObjectsExportAsOneSTLOrOneEachAndProjectCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioSTLs-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        await model.addShape(.cube, size: 10)
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertFalse(model.hasNegativeParts)

        await model.prepareAllSTLExport(separate: false, boolean: false)
        XCTAssertNil(model.error)
        let one = try XCTUnwrap(model.exportItem)
        XCTAssertTrue(one.name.hasSuffix(".stl"), one.name)
        let file = try XCTUnwrap(one.document.url)
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
        XCTAssertEqual(size, 84 + 50 * 24, "Both cubes' 24 triangles in one binary STL")

        await model.prepareAllSTLExport(separate: true, boolean: false)
        XCTAssertNil(model.error)
        let each = try XCTUnwrap(model.exportItem)
        XCTAssertEqual(each.type, .folder)
        let folder = try XCTUnwrap(each.document.url)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files.count, 2, files.description)
        XCTAssertTrue(files.allSatisfy { $0.hasSuffix(".stl") }, files.description)

        await model.prepareProjectExport()
        XCTAssertNil(model.error)
        let project = try XCTUnwrap(model.exportItem)
        XCTAssertEqual(project.type, .studioProject)
        XCTAssertTrue(project.name.hasSuffix(".3mf"))
        model.exportCompleted(.success(FileManager.default.temporaryDirectory.appendingPathComponent("x.3mf")))
        XCTAssertFalse(model.changedSinceExport, "Save project copy still records the exported project revision")
    }

    @MainActor
    func testExportWritesTheOBJAndMaterialsIntoOneFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioToolpaths-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        XCTAssertFalse(model.canExportToolpaths, "Nothing is sliced yet")
        await model.addShape(.cube, size: 20)
        await model.slice()
        XCTAssertNil(model.error)
        let preview = try XCTUnwrap(model.preview)
        XCTAssertTrue(model.canExportToolpaths)
        let request = StudioToolpathExportRequest(colorMode: .feature, materialPalette: [], preview: preview,
                                                  layer: preview.layerHeights.count - 1, lowestLayer: nil,
                                                  hiddenRoles: [], hiddenTools: [], moveFraction: nil, currentMoveRow: nil)
        await model.prepareToolpathExport(request)
        XCTAssertNil(model.error)
        let item = try XCTUnwrap(model.exportItem)
        XCTAssertEqual(item.type, .folder)
        XCTAssertTrue(item.name.hasSuffix(" toolpaths"), item.name)
        XCTAssertTrue(model.showExporter)
        let folder = try XCTUnwrap(item.document.url)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(files.map { ($0 as NSString).pathExtension }, ["mtl", "obj"], files.description)
        let obj = try String(contentsOf: folder.appendingPathComponent(files[1]), encoding: .utf8)
        XCTAssertTrue(obj.contains("mtllib ./" + files[0]))
        XCTAssertTrue(obj.contains("\nv "), "Vertices")
        XCTAssertTrue(obj.contains("\nusemtl material_2"), "Line types make several materials")

        // Only the first layer: a smaller file.
        let first = StudioToolpathExportRequest(colorMode: .feature, materialPalette: [], preview: preview, layer: 0, lowestLayer: nil,
                                                hiddenRoles: [], hiddenTools: [], moveFraction: nil, currentMoveRow: nil)
        await model.prepareToolpathExport(first)
        XCTAssertNil(model.error)
        let second = try XCTUnwrap(model.exportItem?.document.url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "The previous export folder is removed")
        let small = try FileManager.default.contentsOfDirectory(atPath: second.path).first { $0.hasSuffix(".obj") }
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: second.appendingPathComponent(try XCTUnwrap(small)).path)[.size] as? Int)
        XCTAssertLessThan(size, obj.utf8.count)
    }
}
