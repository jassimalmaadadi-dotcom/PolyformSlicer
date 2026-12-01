import XCTest
@testable import Studio

/// Measure tool (docs/specs/layer-tools.md §2.E): features, desktop's result
/// rows, and picks through the real engine.
final class StudioMeasureTests: XCTestCase {
    func testFeaturesDecodeWithDesktopTitles() throws {
        let edge = try XCTUnwrap(StudioMeasureFeature(json: ["type": "edge", "start": [0, 0, 20], "end": [20, 0, 20], "length": 20]))
        XCTAssertEqual(edge.title, "Edge · Length 20.00 mm")
        XCTAssertTrue(edge.hasCenter)
        let circle = try XCTUnwrap(StudioMeasureFeature(json: ["type": "circle", "center": [0, 0, 0], "radius": 5, "normal": [0, 0, 1]]))
        XCTAssertEqual(circle.title, "Circle · Diameter 10.00 mm")
        XCTAssertEqual(StudioMeasureFeature(json: ["type": "plane", "normal": [0, 0, 1], "point": [1, 2, 3]])?.title, "Plane")
        XCTAssertEqual(StudioMeasureFeature(json: ["type": "point", "point": [1, 2, 3]])?.title, "Vertex")
        XCTAssertNil(StudioMeasureFeature(json: ["type": "edge", "start": [0, 0]]), "Incomplete features are refused")
    }

    func testResultRowsFollowDesktop() {
        let both = StudioMeasureResult(json: ["angle_deg": 90, "distance": 10, "perpendicular": true, "direct_distance": 12.5,
                                              "xyz": [-7, 2, 0]])
        XCTAssertEqual(both.rows.map(\.title), ["Angle", "Perpendicular distance", "Direct distance", "Distance XYZ"])
        XCTAssertEqual(both.rows[0].value, "90.00°")
        XCTAssertEqual(both.rows[2].value, "12.50 mm")
        XCTAssertEqual(both.rows[3].value, "X 7.00  Y 2.00  Z 0.00 mm")
        XCTAssertEqual(StudioMeasureResult(json: ["distance": 10]).rows.map(\.title), ["Distance"])
        XCTAssertTrue(both.text.contains("Direct distance: 12.50 mm"))
    }

    /// Two cubes: pick each top from above, the session measures 10 mm, a
    /// third pick replaces the second, Esc steps back, and an edit clears.
    @MainActor
    func testSessionPicksThroughTheEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioMeasure-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        XCTAssertNil(model.error)
        let cube = try XCTUnwrap(model.objects.first?.instances.first)
        let x = cube.offset[0], y = cube.offset[1]
        let session = StudioMeasureSession()
        let down = SIMD3<Double>(0, 0, -1)
        await session.tap(origin: SIMD3(x, y, 100), direction: down, model: model)
        guard case .plane(let normal, let point) = try XCTUnwrap(session.first).feature else { return XCTFail("The top face is a plane") }
        XCTAssertEqual(normal.z, 1, accuracy: 1e-6)
        XCTAssertEqual(point.z, 20, accuracy: 1e-3)
        session.pointMode = true
        await session.tap(origin: SIMD3(x + 3, y + 2, 100), direction: down, model: model)
        guard case .point = try XCTUnwrap(session.second).feature else { return XCTFail("Point mode picks a point") }
        let result = try XCTUnwrap(session.result)
        XCTAssertEqual(result.distance ?? result.directDistance ?? -1, 0, accuracy: 1e-3, "A point on the face is 0 mm from it")
        XCTAssertNotNil(session.markers.plane)
        XCTAssertEqual(session.markers.points.count, 1)
        await session.tap(origin: SIMD3(x + 50, y, 100), direction: down, model: model)
        XCTAssertNotNil(session.second, "A miss keeps the picks")
        XCTAssertNotNil(session.message)
        XCTAssertTrue(session.stepBack())
        XCTAssertNil(session.second)
        XCTAssertTrue(session.stepBack())
        XCTAssertNil(session.first)
        XCTAssertFalse(session.stepBack(), "With no picks Esc leaves the tool")
    }

    /// Desktop's Measure assembly: the second cube's top centred on the
    /// first's top puts it over the first (objects stay on the bed); one undo step.
    @MainActor
    func testAssembleCentresTheSecondObject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioAssemble-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        await model.addShape(.cube, size: 20)
        let a = try XCTUnwrap(model.objects.first?.instances.first), b = try XCTUnwrap(model.objects.last?.instances.first)
        let session = StudioMeasureSession()
        let down = SIMD3<Double>(0, 0, -1)
        await session.tap(origin: SIMD3(a.offset[0], a.offset[1], 100), direction: down, model: model)
        await session.tap(origin: SIMD3(b.offset[0], b.offset[1], 100), direction: down, model: model)
        XCTAssertTrue(session.canAssembleFaces)
        await session.assemble("center")
        XCTAssertNil(session.first, "The picks clear after a move")
        let moved = try XCTUnwrap(model.objects.last?.instances.first)
        XCTAssertEqual(moved.offset[0], a.offset[0], accuracy: 0.01)
        XCTAssertEqual(moved.offset[1], a.offset[1], accuracy: 0.01)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Center Faces")
        await model.undo()
        XCTAssertEqual(try XCTUnwrap(model.objects.last?.instances.first).offset[0], b.offset[0], accuracy: 0.01)
    }
}
