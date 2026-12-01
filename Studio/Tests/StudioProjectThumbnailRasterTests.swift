import XCTest
import ImageIO
@testable import Studio

final class StudioProjectThumbnailRasterTests: XCTestCase {
    private func mesh(_ triangles: [[Float]]) -> SceneMesh {
        var vertices: [Float] = []
        for row in triangles {
            for index in 0..<3 {
                let offset = index * 3
                vertices.append(contentsOf: [row[offset], row[offset + 1], row[offset + 2]])
                vertices.append(contentsOf: [0, 0, 1])
            }
        }
        return SceneMesh(id: "m", objectID: "o", instanceID: "i", vertices: vertices, colorIndex: 0)
    }
    func testActualFullFacesProduceBoundedPNGAndNonfiniteGeometryRefuses() throws {
        let face = mesh([[0,0,0, 20,0,0, 0,20,0]])
        let png = try XCTUnwrap(StudioProjectThumbnailRaster.png([face]))
        XCTAssertLessThanOrEqual(png.count, 512*1024)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 256); XCTAssertEqual(image.height, 192)
        let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
        let alpha = stride(from: 3, to: bytes.count, by: 4).map { bytes[$0] }
        XCTAssertGreaterThan(alpha.filter { $0 > 0 }.count, 1000, "A complete face must render as a filled surface")
        XCTAssertGreaterThan(alpha.filter { $0 == 0 }.count, 1000, "Do not invent a filled bounding box")
        XCTAssertNil(StudioProjectThumbnailRaster.png([mesh([[0,0,0, .nan,0,0, 0,1,0]])]))
        XCTAssertNil(StudioProjectThumbnailRaster.png([]))
    }
    func testPublicationRejectsStaleStateAndMalformedAssetFallsBack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = UUID()
        func version() throws -> StudioProjectVersion {
            let item = StudioProjectVersion(id: UUID(), projectID: project, title: "test", created: Date(), objectCount: 1, checkpoint: false, triangles: [])
            try Data("archive".utf8).write(to: root.appendingPathComponent("Projects/" + item.id.uuidString + ".3mf"))
            try StudioProjectHistory.write(item, root: root); return item
        }
        let old = try version(); try StudioProjectLibrary.publish(old, root: root)
        let png = try XCTUnwrap(StudioProjectThumbnailRaster.png([mesh([[0,0,0, 20,0,0, 0,20,0]])]))
        let next = try version(); try StudioProjectLibrary.publish(next, root: root)
        XCTAssertFalse(StudioProjectThumbnailAssets.publish(png, project: project, state: old.id, root: root))
        XCTAssertTrue(StudioProjectThumbnailAssets.publish(png, project: project, state: next.id, root: root))
        let validURL = try XCTUnwrap(StudioProjectThumbnailAssets.location(project: project, state: next.id))
        defer { try? FileManager.default.removeItem(at: validURL) }
        let loaded = await StudioProjectThumbnailAssets.shared.image(project: project, state: next.id)
        XCTAssertNotNil(loaded)
        let badState = UUID(), badURL = try XCTUnwrap(StudioProjectThumbnailAssets.location(project: project, state: badState))
        defer { try? FileManager.default.removeItem(at: badURL) }
        try Data("bad png".utf8).write(to: badURL)
        let bad = await StudioProjectThumbnailAssets.shared.image(project: project, state: badState)
        XCTAssertNil(bad)
    }
    func testAssetIdentitySeparatesProjectsAndSavedStates() throws {
        let project = UUID(), a = UUID(), b = UUID()
        let first = try XCTUnwrap(StudioProjectThumbnailAssets.location(project: project, state: a))
        XCTAssertNotEqual(first, StudioProjectThumbnailAssets.location(project: project, state: b))
        XCTAssertNotEqual(first, StudioProjectThumbnailAssets.location(project: UUID(), state: a))
        XCTAssertEqual(first.pathExtension, "png")
    }
}
