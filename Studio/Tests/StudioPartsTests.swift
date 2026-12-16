import XCTest
import simd
@testable import Studio

/// Parts and modifiers (docs/specs/modifiers-and-per-object-settings.md)
/// through the real engine: add, settings, move, type, delete, each one undo step.
final class StudioPartsTests: XCTestCase {
    func testVolumeKindsUseDesktopWordsAndWireNames() {
        XCTAssertEqual(StudioVolumeKind.allCases.map(\.addTitle),
                       ["Add part", "Add negative part", "Add modifier", "Add support blocker", "Add support enforcer"])
        XCTAssertEqual(StudioVolumeKind.allCases.map(\.wire), ["part", "negative", "modifier", "support_blocker", "support_enforcer"])
        XCTAssertEqual(StudioVolumeKind.allCases.filter(\.hasSettings), [.part, .modifier])
        XCTAssertEqual(StudioVolumeShape.allCases.map(\.rawValue), ["cube", "cylinder", "hex_prism", "sphere", "cone"])
        let volume = StudioVolume(json: ["id": "7", "name": "Cube modifier", "type": 2, "extruder": 0,
                                         "offset_mm": [1, 2, 3], "rotation_degrees": [0, 0, 45], "scale": [1, 1, 2],
                                         "local_bounds": ["min": [-5, -5, -5], "max": [5, 5, 15]],
                                         "config": ["extruder": 0, "sparse_infill_density": "50%"]])
        XCTAssertEqual(volume?.kind, .modifier)
        XCTAssertEqual(volume?.size, [10, 10, 20])
        XCTAssertEqual(volume?.ownSettings, ["sparse_infill_density": "50%"], "The filament is not a setting")
        XCTAssertNil(StudioVolume(json: ["id": "8", "type": 9]), "Unknown types are skipped")
    }

    /// A drag on the focused part (or the arrow keys) moves just that part,
    /// in world X/Y even when the object is turned.
    @MainActor
    func testMovingTheFocusedPartMovesOnlyThatPart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioParts-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        var object = try XCTUnwrap(model.objects.first)
        await model.addVolume(.modifier, shape: .cube, to: object)
        let part = try XCTUnwrap(model.focusedVolume)
        object = try XCTUnwrap(model.objects.first)
        let instance = try XCTUnwrap(object.instances.first)

        let moved = await model.moveFocusedPart(byWorld: SIMD2(5, -3))
        XCTAssertTrue(moved)
        XCTAssertNil(model.error)
        let after = try XCTUnwrap(model.focusedVolume)
        XCTAssertEqual(after.id, part.id, "The part stays focused")
        XCTAssertEqual(after.offset[0], part.offset[0] + 5, accuracy: 1e-6)
        XCTAssertEqual(after.offset[1], part.offset[1] - 3, accuracy: 1e-6)
        XCTAssertEqual(after.offset[2], part.offset[2], accuracy: 1e-6)
        XCTAssertEqual(model.objects.first?.instances.first?.offset ?? [], instance.offset, "The object stays put")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Move Part")

        // Canvas taps (desktop's Selection::add): the solid part goes back to
        // the whole object; a modifier is picked on its own.
        let solid = try XCTUnwrap(model.objects.first?.volumes.first { $0.kind == .part })
        model.pickOnCanvas(objectID: object.id, volumeID: solid.id)
        XCTAssertNil(model.focusedVolumeID)
        model.pickOnCanvas(objectID: object.id, volumeID: part.id)
        XCTAssertEqual(model.focusedVolumeID, part.id)
        model.pickOnCanvas(objectID: "elsewhere", volumeID: solid.id)
        XCTAssertEqual(model.focusedVolumeID, part.id, "A tap that selected another object is not a part pick here")

        // A quarter turn: world +X is the object's −Y.
        object = try XCTUnwrap(model.objects.first)
        let turned = try XCTUnwrap(object.instances.first)
        _ = await model.transform(StudioViewportTransform(objectID: object.id, instanceID: turned.id, offset: turned.offset,
                                                          rotation: [0, 0, 90], scale: turned.scale))
        XCTAssertNil(model.error)
        model.focusedVolumeID = part.id
        let start = try XCTUnwrap(model.focusedVolume)
        await model.moveFocusedPart(byWorld: SIMD2(5, 0))
        let end = try XCTUnwrap(model.focusedVolume)
        XCTAssertEqual(end.offset[0], start.offset[0], accuracy: 1e-4)
        XCTAssertEqual(end.offset[1], start.offset[1] - 5, accuracy: 1e-4)
    }

    @MainActor
    func testModifierLifecycleThroughTheEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioParts-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(cube.volumes.count, 1)
        XCTAssertFalse(model.partSettingKeys.isEmpty)
        XCTAssertTrue(model.modifierSettingKeys.contains("sparse_infill_density"))

        await model.addVolume(.modifier, shape: .cube, to: cube)
        XCTAssertNil(model.error)
        var object = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(object.volumes.count, 2)
        let modifier = try XCTUnwrap(model.focusedVolume, "The new modifier is focused")
        XCTAssertEqual(modifier.kind, .modifier)
        XCTAssertEqual(modifier.name, "Cube modifier")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Add modifier")

        let set = await model.setObjectSettings(object, volume: modifier, set: ["sparse_infill_density": "50%"])
        XCTAssertTrue(set)
        XCTAssertEqual(model.focusedVolume?.ownSettings["sparse_infill_density"], "50%")
        XCTAssertTrue(model.objects.first?.ownSettings.isEmpty ?? false, "The object itself is unchanged")

        object = try XCTUnwrap(model.objects.first)
        let focused = try XCTUnwrap(model.focusedVolume)
        let moved = await model.transformVolume(focused, of: object, offset: [2, 0, 0], rotation: [0, 0, 30], scale: [1, 1, 1.5])
        XCTAssertTrue(moved)
        XCTAssertEqual(model.focusedVolume?.offset ?? [], [2, 0, 0])
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Move Part")

        object = try XCTUnwrap(model.objects.first)
        let toBlock = try XCTUnwrap(model.focusedVolume)
        await model.setVolumeKind(.blocker, for: toBlock, of: object)
        XCTAssertEqual(model.focusedVolume?.kind, .blocker)

        object = try XCTUnwrap(model.objects.first)
        let solid = try XCTUnwrap(object.volumes.first { $0.kind == .part })
        await model.deleteVolumes([solid.id], of: object)
        XCTAssertNotNil(model.error, "The last solid part stays")
        XCTAssertEqual(model.objects.first?.volumes.count, 2)

        model.error = nil
        object = try XCTUnwrap(model.objects.first)
        let blockerID = try XCTUnwrap(model.focusedVolumeID)
        await model.deleteVolumes([blockerID], of: object)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.first?.volumes.count, 1)
        XCTAssertNil(model.focusedVolumeID, "A deleted part is no longer focused")

        model.selectObject("")
        XCTAssertNil(model.focusedVolumeID)
    }

    /// Add to object › From File…: an STL's geometry joins the object as one
    /// part named after the file, and the picker's request is cleared.
    @MainActor
    func testModifierFromFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPartFile-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        let stl = root.appendingPathComponent("Pin.stl")
        try """
        solid pin
        facet normal 0 0 -1
        outer loop
        vertex 0 0 0
        vertex 8 0 0
        vertex 0 8 0
        endloop
        endfacet
        facet normal 0 -1 0
        outer loop
        vertex 0 0 0
        vertex 0 0 8
        vertex 8 0 0
        endloop
        endfacet
        facet normal -1 0 0
        outer loop
        vertex 0 0 0
        vertex 0 8 0
        vertex 0 0 8
        endloop
        endfacet
        facet normal 1 1 1
        outer loop
        vertex 8 0 0
        vertex 0 0 8
        vertex 0 8 0
        endloop
        endfacet
        endsolid pin
        """.write(to: stl, atomically: true, encoding: .utf8)
        await model.addVolume(.modifier, fromFile: stl, objectID: cube.id)
        XCTAssertNil(model.error)
        let object = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(object.volumes.count, 2)
        let added = try XCTUnwrap(model.focusedVolume, "The new part is focused")
        XCTAssertEqual(added.kind, .modifier)
        XCTAssertEqual(added.name, "Pin.stl")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stl.path), "The chosen file is left alone")

        await model.addVolume(.part, fromFile: root.appendingPathComponent("Missing.stl"), objectID: cube.id)
        XCTAssertNotNil(model.error, "A file that can't be read says so")
        XCTAssertEqual(model.objects.first?.volumes.count, 2)
    }

    /// Desktop's Split and Assemble through the engine: the pieces are
    /// selected after a split, the assembly after Assemble, one undo each.
    @MainActor
    func testSplitAndAssemble() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioSplit-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        // A second solid part beside the cube: two pieces.
        await model.addVolume(.part, shape: .cube, to: cube)
        var object = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(object.volumes.count, 2)

        await model.split(object, toParts: false)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 2, "Each part became an object")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Split to Objects")
        XCTAssertEqual(Set(model.selectedObjectIDs), Set(model.objects.map(\.id)), "The pieces are selected")

        await model.assembleSelection()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 1)
        object = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(object.name, "Assembly")
        XCTAssertEqual(object.volumes.count, 2)
        XCTAssertEqual(model.selectedObjectID, object.id)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Merge Objects")

        await model.undo()
        XCTAssertEqual(model.objects.count, 2, "One undo separates them again")

        let single = try XCTUnwrap(model.objects.first)
        await model.split(single, toParts: false)
        XCTAssertNotNil(model.error, "A one-piece object says it can't be split")
        XCTAssertEqual(model.objects.count, 2)
    }

    /// The Simplify panel: every try starts from the first mesh, several tries leave one undo
    /// step with one name, and Cancel puts the first mesh back with nothing to redo.
    @MainActor
    func testSimplifyPanelTriesLeaveOneUndoStepAndCancelRestores() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioSimplifyPanel-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.sphere, size: 20)
        let ball = try XCTUnwrap(model.objects.first)
        let full = try XCTUnwrap(ball.volumes.first?.triangleCount)
        let names = model.undoHistory.undoNames.count

        let half = try await model.previewSimplify(objectID: ball.id, amount: .keep(0.5)).get()
        XCTAssertEqual(half.before, full)
        let quarter = try await model.previewSimplify(objectID: ball.id, amount: .keep(0.25)).get()
        XCTAssertEqual(quarter.before, full, "The second try starts from the first mesh, not from the first try")
        XCTAssertLessThan(quarter.after, half.after)
        XCTAssertEqual(model.objects.first?.volumes.first?.triangleCount, quarter.after, "The canvas shows the try")
        let coarse = try await model.previewSimplify(objectID: ball.id, amount: .detail(.extraLow)).get()
        XCTAssertEqual(coarse.before, full)
        XCTAssertEqual(model.undoHistory.undoNames.count, names + 1, "Three tries are one undo step")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Simplify Sphere")
        XCTAssertNil(model.error)

        await model.discardSimplify(objectID: ball.id)
        XCTAssertEqual(model.objects.first?.volumes.first?.triangleCount, full, "Cancel puts the first mesh back")
        XCTAssertEqual(model.undoHistory.undoNames.count, names)
        XCTAssertNil(model.undoHistory.redoName, "Cancel leaves nothing to redo")

        // A refusal is words for the panel, not a project error.
        let tiny = try await model.previewSimplify(objectID: ball.id, amount: .keep(0.05)).get()
        await model.keepSimplify(tiny)
        XCTAssertTrue(model.status.hasPrefix("Simplified to"), model.status)
        let again = await model.previewSimplify(objectID: ball.id, amount: .detail(.extraHigh))
        if case .failure(let refusal) = again { XCTAssertFalse(refusal.message.isEmpty); XCTAssertNil(model.error) }
    }

    /// The desktop's five detail levels and their errors (GLGizmoSimplify), and the panel's count line.
    @MainActor
    func testSimplifyDetailLevelsAndCountLine() {
        XCTAssertEqual(StudioSimplifyDetail.allCases.map(\.title), ["Extra high", "High", "Medium", "Low", "Extra low"])
        XCTAssertEqual(StudioSimplifyDetail.allCases.map(\.maxError), [0.001, 0.01, 0.1, 0.5, 1])
        XCTAssertEqual(StudioSimplifyCapsule.countText(now: 101_760, outcome: nil), "101,760 triangles")
        XCTAssertEqual(StudioSimplifyCapsule.countText(now: 25_440, outcome: .init(before: 101_760, after: 25_440, paintRemoved: false)),
                       "25,440 of 101,760 triangles")
    }

    /// Desktop's object-list order (the print-by-object order): one step among the objects of the same plate.
    @MainActor
    func testObjectListOrderMovesOneStepAndUndoes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioOrder-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 10)
        await model.addShape(.cylinder, size: 10)
        await model.addShape(.sphere, size: 10)
        let before = model.objects.map(\.name)
        XCTAssertEqual(before.count, 3)
        let last = try XCTUnwrap(model.objects.last)
        XCTAssertEqual(StudioObjectOrder.place(of: last.id, objects: model.objects, plates: model.plateLayout), 3)
        XCTAssertNil(StudioObjectOrder.neighbor(of: last.id, earlier: false, objects: model.objects, plates: model.plateLayout), "The last one cannot move down")
        await model.moveInList(last, earlier: true)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.map(\.name), [before[0], before[2], before[1]])
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Reorder " + before[2])
        let menu = StudioSidebarObjectMenuDescriptor(object: try XCTUnwrap(model.objects.first), plates: model.plateLayout, filaments: [], order: model.objects)
        let leaves = menu.entries.flatMap(\.items)
        XCTAssertEqual(leaves.first { $0.id == "object.order.earlier" }?.enabled, false, "The first object cannot move up")
        XCTAssertEqual(leaves.first { $0.id == "object.order.later" }?.enabled, true)
        XCTAssertEqual(menu.intents["object.order.later"], .reorder(earlier: false))
        await model.undo()
        XCTAssertEqual(model.objects.map(\.name), before)
    }

    /// A cube with its top missing is marked on import, Repair closes it with Bambu's own repair,
    /// and Undo brings the open cube back.
    @MainActor
    func testAnOpenModelIsMarkedOnImportAndRepairCloses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioRepair-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        // The eight corners of a 20 mm cube; ten of its twelve triangles (the top is left open).
        let corners: [[Int]] = [[0, 0, 0], [20, 0, 0], [20, 20, 0], [0, 20, 0], [0, 0, 20], [20, 0, 20], [20, 20, 20], [0, 20, 20]]
        let faces = [[0, 2, 1], [0, 3, 2], [0, 1, 5], [0, 5, 4], [1, 2, 6], [1, 6, 5], [2, 3, 7], [2, 7, 6], [3, 0, 4], [3, 4, 7]]
        var text = "solid open\n"
        for face in faces {
            text += "facet normal 0 0 0\nouter loop\n"
            for corner in face { text += "vertex " + corners[corner].map(String.init).joined(separator: " ") + "\n" }
            text += "endloop\nendfacet\n"
        }
        text += "endsolid open\n"
        let stl = root.appendingPathComponent("Open box.stl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try text.write(to: stl, atomically: true, encoding: .utf8)
        await model.open(url: stl, append: true)
        XCTAssertNil(model.error)
        let box = try XCTUnwrap(model.objects.last)
        XCTAssertTrue(box.hasMeshErrors)
        XCTAssertEqual(box.meshIssues?.openEdges, 4)
        XCTAssertEqual(model.modelAdvice.map(\.kind), [.repair], "The import says what the model needs")
        XCTAssertEqual(box.volumes.first?.triangleCount, 10)

        await model.repair(box)
        XCTAssertNil(model.error)
        let repaired = try XCTUnwrap(model.objects.last)
        XCTAssertFalse(repaired.hasMeshErrors)
        XCTAssertEqual(repaired.volumes.first?.triangleCount, 12, "The top is closed with two triangles")
        XCTAssertEqual(model.status, "Repaired: no errors left.")
        XCTAssertTrue(model.modelAdvice.isEmpty)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Repair " + repaired.name)
        await model.undo()
        XCTAssertEqual(model.objects.last?.meshIssues?.openEdges, 4)

        // A model without errors has nothing to repair, and says so.
        await model.addShape(.cube, size: 10)
        await model.repair(try XCTUnwrap(model.objects.last))
        XCTAssertEqual(model.error, "This model has no errors to repair.")
    }

    /// What the engine reports about a mesh, in the desktop's words, and what a fresh import is told.
    @MainActor
    func testMeshIssuesWordsAndImportAdvice() throws {
        XCTAssertNil(StudioMeshIssues(json: ["open_edges": 0, "repaired": 0]))
        let issues = try XCTUnwrap(StudioMeshIssues(json: ["open_edges": 4, "non_manifold_edges": 1, "non_manifold_vertices": 0,
                                                           "reversed_faces": true, "repaired": 2]))
        XCTAssertTrue(issues.hasErrors)
        XCTAssertEqual(issues.errorWords, "4 open edges, 1 non-manifold edge, reversed faces")
        let repairedOnly = try XCTUnwrap(StudioMeshIssues(json: ["repaired": 3]))
        XCTAssertFalse(repairedOnly.hasErrors, "What import already repaired is information, not an error")
        XCTAssertEqual((issues + repairedOnly).repaired, 5)

        func volume(_ extra: [String: Any]) throws -> StudioVolume {
            try XCTUnwrap(StudioVolume(json: ["id": "v", "type": 0, "name": "part"].merging(extra) { $1 }))
        }
        let broken = StudioObject(id: "a", name: "Vase", instances: [], dimensions: [1, 1, 1],
                                  volumes: [try volume(["mesh_issues": ["open_edges": 12], "triangle_count": 500])])
        let heavy = StudioObject(id: "b", name: "Scan", instances: [], dimensions: [1, 1, 1],
                                 volumes: [try volume(["triangle_count": 1_200_000])])
        let fine = StudioObject(id: "c", name: "Cube", instances: [], dimensions: [1, 1, 1], volumes: [try volume(["triangle_count": 12])])
        XCTAssertTrue(broken.hasMeshErrors); XCTAssertFalse(fine.hasMeshErrors); XCTAssertNil(fine.meshIssues)
        let advice = StudioModelAdvice.advice(for: [broken, heavy, fine])
        XCTAssertEqual(advice.map(\.kind), [.repair, .simplify])
        XCTAssertEqual(advice[0].text, "\u{201C}Vase\u{201D} has mesh errors (12 open edges). It may print with gaps.")
        XCTAssertEqual(advice[0].actionTitle, "Repair")
        XCTAssertEqual(advice[1].text, "\u{201C}Scan\u{201D} has 1,200,000 triangles. Simplifying it makes slicing faster.")
        XCTAssertEqual(advice[1].actionTitle, "Simplify…")
        let menu = StudioSidebarObjectMenuDescriptor(object: broken, plates: StudioPlateLayout(), filaments: [])
        let repair = try XCTUnwrap(menu.entries.flatMap(\.items).first { $0.id == "repair" })
        XCTAssertTrue(repair.enabled); XCTAssertEqual(repair.title, "Repair (12 open edges)")
    }

    /// Simplify keeps the chosen share of triangles, says so, and undoes.
    @MainActor
    func testSimplifyKeepsTheChosenShare() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioSimplify-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.sphere, size: 20)
        let ball = try XCTUnwrap(model.objects.first)
        let full = try XCTUnwrap(ball.volumes.first?.triangleCount)
        XCTAssertGreaterThan(full, 1000)
        await model.simplify(ball, keep: 0.25)
        XCTAssertNil(model.error)
        let simpler = try XCTUnwrap(model.objects.first?.volumes.first?.triangleCount)
        XCTAssertLessThanOrEqual(simpler, full / 4 + 2)
        XCTAssertTrue(model.status.hasPrefix("Simplified to"), model.status)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Simplify Sphere")
        await model.undo()
        XCTAssertEqual(model.objects.first?.volumes.first?.triangleCount, full)

        // Export as STL: a binary STL of every triangle, ready for Files.
        let sphere = try XCTUnwrap(model.objects.first)
        await model.prepareSTLExport(sphere)
        XCTAssertNil(model.error)
        XCTAssertTrue(model.showExporter)
        XCTAssertEqual(model.exportItem?.name, "Sphere.stl")
        let file = try XCTUnwrap(model.exportItem?.document.url)
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
        XCTAssertEqual(size, 84 + 50 * full)
    }

    /// Desktop's Height range modifier: 0–2 mm first, its own settings, new
    /// heights that keep them, and Delete; each one undo step.
    @MainActor
    func testHeightRangeModifier() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioRanges-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        var cube = try XCTUnwrap(model.objects.first)
        await model.addLayerRange(cube)
        XCTAssertNil(model.error)
        cube = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(cube.layerRanges.map(\.title), ["0–2 mm"])
        let range = try XCTUnwrap(model.focusedRange, "The new range is focused")
        XCTAssertNotNil(range.ownSettings["layer_height"], "It starts with the object's layer height")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Add Height Range")

        let set = await model.setObjectSettings(cube, range: range, set: ["sparse_infill_density": "70%"])
        XCTAssertTrue(set)
        XCTAssertEqual(model.focusedRange?.ownSettings["sparse_infill_density"], "70%")

        let moved = await model.moveLayerRange(try XCTUnwrap(model.focusedRange), of: cube, from: 4, to: 8)
        XCTAssertTrue(moved)
        XCTAssertEqual(model.objects.first?.layerRanges.map(\.title), ["4–8 mm"])
        XCTAssertEqual(model.focusedRange?.ownSettings["sparse_infill_density"], "70%", "Its settings move with it")

        await model.deleteLayerRange(try XCTUnwrap(model.focusedRange), of: cube)
        XCTAssertEqual(model.objects.first?.layerRanges.count, 0)
        XCTAssertNil(model.focusedRangeID)
        await model.undo()
        XCTAssertEqual(model.objects.first?.layerRanges.count, 1, "One undo brings it back")
    }

    /// Desktop's Mesh boolean: two parts become one, named after the first,
    /// in one undo step.
    @MainActor
    func testMeshBooleanUnitesTwoParts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioBoolean-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        await model.addVolume(.part, shape: .cube, to: cube)
        // The smaller cube covers only a portion of the default part's
        // left face. A mesh missing either shell must not count as a union.
        let pair = try XCTUnwrap(model.objects.first).volumes
        XCTAssertEqual(pair.count, 2)
        guard pair.count == 2 else { return }
        XCTAssertNotEqual(pair[0].size[0], pair[1].size[0])
        for reverse in [false, true] {
            for operation in ["union", "difference", "intersection"] {
                let object = try XCTUnwrap(model.objects.first)
                guard object.volumes.count == 2 else { return XCTFail("Undo must restore both parts") }
                let first = object.volumes[reverse ? 1 : 0], second = object.volumes[reverse ? 0 : 1]
                let before = model.undoHistory.undoTitle
                await model.meshBoolean(operation, first, second, of: object)
                if operation == "intersection" {
                    XCTAssertNotNil(model.error, "A shared plane has no solid intersection")
                    XCTAssertEqual(model.objects.first?.volumes, object.volumes)
                    XCTAssertEqual(model.undoHistory.undoTitle, before)
                    model.error = nil
                    continue
                }
                XCTAssertNil(model.error)
                let result = try XCTUnwrap(model.objects.first)
                XCTAssertEqual(result.volumes.count, 1)
                XCTAssertFalse(result.hasMeshErrors)
                let part = try XCTUnwrap(result.volumes.first)
                if operation == "union" {
                    XCTAssertGreaterThan(part.triangleCount, 12)
                    XCTAssertEqual(part.size[0], first.size[0] + second.size[0], accuracy: 0.001)
                    XCTAssertEqual(model.undoHistory.undoTitle, "Undo Unite Parts")
                } else {
                    XCTAssertEqual(part.size, first.size, "Subtracting face contact keeps the first solid")
                    XCTAssertEqual(part.triangleCount, first.triangleCount)
                }
                await model.undo()
                XCTAssertEqual(model.objects.first?.volumes.map(\.size), pair.map(\.size))
            }
        }
    }

    /// Desktop's Text: an iOS font rebuilt as a font file, embossed by the
    /// engine as a raised part on the top, in one undo step.
    @MainActor
    func testTextIsEmbossedFromAnIOSFont() async throws {
        let data = try XCTUnwrap(StudioTextFont.helvetica.fileData(), "Helvetica Neue Bold is on every iPad")
        XCTAssertGreaterThan(data.count, 10_000)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioText-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 30)
        let cube = try XCTUnwrap(model.objects.first)
        let added = await model.addText("Hi", font: .helvetica, size: 10, depth: 1.5, style: .raised, placement: "top", to: cube)
        XCTAssertTrue(added)
        XCTAssertNil(model.error)
        let text = try XCTUnwrap(model.focusedVolume, "The text is focused")
        XCTAssertEqual(text.name, "Text Hi")
        XCTAssertEqual(text.kind, .part)
        XCTAssertEqual(text.size[2], 1.5, accuracy: 0.05)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Add Text")
        XCTAssertEqual(StudioTextFont.checksum(Data([0, 0, 0, 1, 0, 0, 0, 2])), 3)
        XCTAssertEqual(text.text?.text, "Hi", "The part keeps desktop's text info")
        XCTAssertEqual(text.text?.font, StudioTextFont.helvetica.rawValue)

        // Edit text…: new letters, turned, in the same place; one undo step.
        let edited = await model.editText(text, of: try XCTUnwrap(model.objects.first), text: "Hello", font: .helvetica, size: 10,
                                          depth: 1.5, style: .raised, rotation: 90, charGap: 0)
        XCTAssertTrue(edited, model.error ?? "")
        let hello = try XCTUnwrap(model.focusedVolume)
        XCTAssertEqual(hello.name, "Text Hello")
        XCTAssertEqual(hello.text?.rotation ?? 0, 90, accuracy: 1e-6)
        XCTAssertGreaterThan(hello.size[1], hello.size[0], "Turned 90°: taller than wide")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Edit Text")
        await model.undo()
        XCTAssertEqual(model.objects.first?.volumes.first { $0.text != nil }?.text?.text, "Hi")

        // Where I tap: the next tap on the object places the pending text there.
        model.pendingText = StudioPendingText(text: "F", font: .helvetica, size: 8, depth: 1, style: .raised, rotation: 0, charGap: 0)
        let box = try XCTUnwrap(model.objects.first?.instances.first)
        let low = try XCTUnwrap(box.boundsMin), high = try XCTUnwrap(box.boundsMax)
        let spot = StudioSurfacePoint(position: [(low[0] + high[0]) / 2, low[1], (low[2] + high[2]) / 2], normal: [0, -1, 0])
        await model.placePendingText(objectID: cube.id, at: spot)
        XCTAssertNil(model.pendingText)
        let front = try XCTUnwrap(model.focusedVolume)
        XCTAssertEqual(front.text?.surface, true)
        XCTAssertEqual(front.size[1], 1, accuracy: 0.05, "It stands out of the front face, 1 mm deep")
    }

    /// Desktop's SVG: a picked file is copied, then embossed at the chosen width.
    @MainActor
    func testSVGIsEmbossedAtItsWidth() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioSVG-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 30)
        let cube = try XCTUnwrap(model.objects.first)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let svg = root.appendingPathComponent("Badge.svg")
        try "<svg xmlns='http://www.w3.org/2000/svg' width='20mm' height='10mm' viewBox='0 0 20 10'><rect width='20' height='10'/></svg>"
            .write(to: svg, atomically: true, encoding: .utf8)
        model.prepareSVG(svg, objectID: cube.id)
        let request = try XCTUnwrap(model.svgRequest)
        XCTAssertEqual(request.name, "Badge.svg")
        let added = await model.addSVG(request, to: cube, width: 15, depth: 1, style: .engraved, placement: "front")
        XCTAssertTrue(added)
        XCTAssertNil(model.error)
        let part = try XCTUnwrap(model.focusedVolume)
        XCTAssertEqual(part.kind, .negative)
        XCTAssertEqual(part.name, "Badge.svg")
        XCTAssertEqual(part.size[0], 15, accuracy: 0.05, "15 mm wide")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Add SVG")
        XCTAssertEqual(part.svg?.width ?? 0, 15, accuracy: 0.05, "The part keeps desktop's SVG shape")

        // Edit SVG…: wider, in place; one undo step.
        let edited = await model.editSVG(part, of: try XCTUnwrap(model.objects.first), width: 25, depth: 1, style: .engraved)
        XCTAssertTrue(edited, model.error ?? "")
        XCTAssertEqual(try XCTUnwrap(model.focusedVolume).size[0], 25, accuracy: 0.05)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Edit SVG")

        // Where I tap: the drawing waits, then goes on the tapped top, facing up.
        model.prepareSVG(svg, objectID: cube.id)
        let again = try XCTUnwrap(model.svgRequest)
        model.pendingSVG = StudioPendingSVG(request: again, width: 10, depth: 1, style: .raised, rotation: 0)
        XCTAssertEqual(model.pendingPlacementName, "Badge.svg")
        let box = try XCTUnwrap(model.objects.first?.instances.first)
        let low = try XCTUnwrap(box.boundsMin), high = try XCTUnwrap(box.boundsMax)
        let top = StudioSurfacePoint(position: [(low[0] + high[0]) / 2, (low[1] + high[1]) / 2, high[2]], normal: [0, 0, 1])
        await model.placePendingText(objectID: cube.id, at: top)
        XCTAssertNil(model.pendingSVG)
        XCTAssertEqual(try XCTUnwrap(model.focusedVolume).size[0], 10, accuracy: 0.05)
    }

    /// The brim ears capsule counts in plain English.
    @MainActor
    func testBrimEarCountSaysOneEar() {
        XCTAssertEqual(StudioBrimEarsFields.count(0), "0 ears")
        XCTAssertEqual(StudioBrimEarsFields.count(1), "1 ear")
        XCTAssertEqual(StudioBrimEarsFields.count(4), "4 ears")
    }

    /// Desktop's Brim ears: Auto-generate puts one on each corner; a tap on an
    /// ear removes it, elsewhere adds one; Remove all clears them.
    @MainActor
    func testBrimEars() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioBrim-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        model.selectObject(cube.id)
        XCTAssertTrue(model.enterCanvasMode(.brimEars))
        await model.autoBrimEars(diameter: 8, maxAngle: 125)
        XCTAssertNil(model.error)
        let ears = try XCTUnwrap(model.selectedObject?.brimEars)
        XCTAssertEqual(ears.count, 4, "One per corner")
        XCTAssertEqual(ears.first?.radius ?? 0, 4, accuracy: 1e-6)
        XCTAssertEqual(StudioBrimEarsSession.markers(object: model.selectedObject).circles.count, 4)
        await model.brimEarTap(try XCTUnwrap(ears.first).position, diameter: 8)
        XCTAssertEqual(model.selectedObject?.brimEars.count, 3, "A tap on an ear removes it")
        await model.brimEarTap(SIMD2(0, 0), diameter: 6)
        XCTAssertEqual(model.selectedObject?.brimEars.count, 4, "A tap elsewhere adds one")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Add Brim Ear")
        await model.clearBrimEars()
        XCTAssertEqual(model.selectedObject?.brimEars.count, 0)
    }

    /// Modifiers and other non-solid parts are outlined by their sharp edges
    /// only: a cube's 12, none across a flat face's diagonal.
    @MainActor
    func testNonSolidPartsAreOutlinedBySharpEdges() {
        func vertices(_ triangles: [[SIMD3<Float>]]) -> [Float] {
            triangles.flatMap { t in t.flatMap { [$0.x, $0.y, $0.z, 0, 0, 1] } }
        }
        // A square split along its diagonal: four open edges, no diagonal.
        let square = vertices([[SIMD3(0, 0, 0), SIMD3(10, 0, 0), SIMD3(10, 10, 0)], [SIMD3(0, 0, 0), SIMD3(10, 10, 0), SIMD3(0, 10, 0)]])
        XCTAssertEqual(StudioViewport.Coordinator.featureEdges(square).count, 8)
        // A unit cube: 12 triangles, 12 sharp edges.
        let c = (0..<8).map { SIMD3<Float>(Float($0 & 1), Float(($0 >> 1) & 1), Float(($0 >> 2) & 1)) }
        let faces = [[0, 1, 3, 2], [4, 6, 7, 5], [0, 4, 5, 1], [2, 3, 7, 6], [0, 2, 6, 4], [1, 5, 7, 3]]
        let cube = vertices(faces.flatMap { f in [[c[f[0]], c[f[1]], c[f[2]]], [c[f[0]], c[f[2]], c[f[3]]]] })
        XCTAssertEqual(StudioViewport.Coordinator.featureEdges(cube).count, 24)
        XCTAssertNotEqual(StudioViewport.Coordinator.volumeTint(2), StudioViewport.Coordinator.volumeTint(3))
    }
}
