import XCTest
import simd
@testable import Studio

/// Desktop's Subdivision mesh and Replace with STL through the engine.
final class StudioMeshToolsTests: XCTestCase {
    @MainActor
    func testSubdivideAndReplaceWithSTL() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioMeshTools-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        let triangles = cube.volumes.reduce(0) { $0 + $1.triangleCount }
        XCTAssertGreaterThan(triangles, 0)

        await model.subdivide(cube)
        XCTAssertNil(model.error)
        let finer = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(finer.volumes.reduce(0) { $0 + $1.triangleCount }, triangles * 4, "Every triangle becomes four")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Subdivide Cube")
        await model.undo()
        XCTAssertEqual(try XCTUnwrap(model.objects.first).volumes.reduce(0) { $0 + $1.triangleCount }, triangles)

        // A tetrahedron from Files replaces the cube's part, in its place.
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioMeshTools-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Pyramid.stl")
        let corners = ["0 0 0", "10 0 0", "0 10 0", "0 0 10"]
        let faces = [[0, 2, 1], [0, 1, 3], [1, 2, 3], [0, 3, 2]]
        var stl = "solid pyramid\n"
        for face in faces {
            stl += "facet normal 0 0 0\nouter loop\n" + face.map { "vertex " + corners[$0] + "\n" }.joined() + "endloop\nendfacet\n"
        }
        stl += "endsolid pyramid\n"
        try Data(stl.utf8).write(to: file)
        let part = try XCTUnwrap(model.objects.first?.volumes.first)
        await model.replaceVolume(part.id, of: cube.id, fromFile: file)
        XCTAssertNil(model.error)
        let replaced = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(replaced.volumes.count, 1)
        XCTAssertEqual(replaced.volumes.first?.triangleCount, 4)
        XCTAssertEqual(replaced.name, "Pyramid", "A one-part object takes the new part's name")
        XCTAssertEqual(model.focusedVolumeID, replaced.volumes.first?.id, "The new part is picked")
        await model.undo()
        XCTAssertEqual(try XCTUnwrap(model.objects.first).volumes.first?.triangleCount, triangles, "One undo brings the cube back")
    }

    /// Desktop's Mesh Boolean in object mode: two cubes side by side unite
    /// into one new object; a difference keeps B when asked; nothing left is refused.
    @MainActor
    func testObjectBooleans() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioObjectBoolean-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        await model.addShape(.cube, size: 20)
        let ids = model.objects.map(\.id)
        XCTAssertEqual(ids.count, 2)
        // The second cube half over the first.
        let first = try XCTUnwrap(model.objects[0].instances.first?.offset), second = try XCTUnwrap(model.objects[1].instances.first?.offset)
        model.selectObject(ids[1])
        let moved = await model.moveSelection(by: SIMD2(first[0] + 10 - second[0], first[1] - second[1]))
        XCTAssertTrue(moved)
        let united = await model.meshBooleanObjects(.union, a: ids, b: [], keepOriginals: false)
        XCTAssertTrue(united, model.error ?? "")
        XCTAssertEqual(try XCTUnwrap(model.objects.first?.dimensions[0]), 30, accuracy: 1e-3, "Half over: 30 mm long")
        XCTAssertEqual(model.objects.count, 1)
        XCTAssertEqual(model.selectedObject?.name, "Cube_Boolean")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Unite Objects")
        await model.undo()
        XCTAssertEqual(model.objects.map(\.id), ids, "One undo brings both back")
        let subtracted = await model.meshBooleanObjects(.difference, a: [ids[0]], b: [ids[1]], keepOriginals: true)
        XCTAssertTrue(subtracted, model.error ?? "")
        XCTAssertEqual(model.objects.count, 2, "A is replaced; B stays")
        XCTAssertTrue(model.objects.contains { $0.id == ids[1] })
        XCTAssertEqual(try XCTUnwrap(model.selectedObject?.dimensions[0]), 10, accuracy: 1e-3, "A less the overlap")
        await model.undo()
        let refused = await model.meshBooleanObjects(.intersection, a: [ids[0]], b: [], keepOriginals: false)
        XCTAssertFalse(refused, "One object can't be intersected")
        XCTAssertEqual(model.objects.count, 2)

        // Part mode: a second part beside the first; A minus B keeping B.
        let base = try XCTUnwrap(model.objects.first { $0.id != ids[1] })
        await model.addVolume(.part, shape: .cube, to: base)
        let two = try XCTUnwrap(model.objects.first { $0.id == base.id })
        XCTAssertEqual(two.volumes.filter { $0.kind == .part }.count, 2)
        let partsDone = await model.meshBooleanParts(.union, of: two, a: two.volumes.map(\.id), b: [], keepOriginals: false)
        XCTAssertTrue(partsDone, model.error ?? "")
        XCTAssertEqual(model.objects.first { $0.id == base.id }?.volumes.count, 1, "The two parts become one")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Unite Parts")

        XCTAssertNotNil(StudioObjectBoolean.union.problem(a: 1, b: 0))
        XCTAssertNil(StudioObjectBoolean.union.problem(a: 2, b: 0))
        XCTAssertNotNil(StudioObjectBoolean.difference.problem(a: 2, b: 0))
        XCTAssertNil(StudioObjectBoolean.difference.problem(a: 1, b: 1))
    }
}

/// VoiceOver announcements (accessibility spec 3.1).
@MainActor final class StudioAnnouncerTests: XCTestCase {
    func testTheSameTextWithinASecondIsSaidOnce() {
        let announcer = StudioAnnouncer()
        var said: [(String, Bool)] = []
        announcer.post = { said.append(($0, $1)) }
        let start = Date()
        announcer.announce("Slicing finished: 1 hour", now: start)
        announcer.announce("Slicing finished: 1 hour", now: start.addingTimeInterval(0.5))
        announcer.announce("  ", now: start.addingTimeInterval(0.6))
        announcer.announce("The printer is offline.", important: true, now: start.addingTimeInterval(0.7))
        announcer.announce("Slicing finished: 1 hour", now: start.addingTimeInterval(2))
        XCTAssertEqual(said.map(\.0), ["Slicing finished: 1 hour", "The printer is offline.", "Slicing finished: 1 hour"])
        XCTAssertEqual(said.map(\.1), [false, true, false])
    }
}
