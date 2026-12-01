import XCTest
import SwiftUI
import Combine
import Foundation
import simd
@testable import Studio

/// The plate and object tools (Bambu's object list and plate toolbar) against
/// the real engine and the bundled sample project. No printer, no user files.
final class StudioPlateToolsTests: XCTestCase {
    func testPrimeTowerEstimateUsesPlateOriginAndCornerRotation() throws {
        let value: [String: Any] = ["plate": 1, "visible": true, "estimated": true,
            "plate_origin_mm": [360, -360], "position_mm": [20, 40, 0], "size_mm": [30, 20, 15],
            "rotation_degrees": 90, "filaments": [1, 2]]
        let tower = try XCTUnwrap(StudioPreparePrimeTower(value))
        let corner = tower.world(SIMD3(30, 20, 15))
        XCTAssertEqual(corner.x, 360, accuracy: 0.001)
        XCTAssertEqual(corner.y, -290, accuracy: 0.001)
        XCTAssertEqual(corner.z, 15)
        let center = tower.world(SIMD3(15, 10, 15))
        XCTAssertEqual(try XCTUnwrap(tower.rayDistance(origin: center + SIMD3(0, 0, 20), direction: SIMD3(0, 0, -1))), 20, accuracy: 0.001)
        XCTAssertNil(tower.rayDistance(origin: center + SIMD3(100, 0, 20), direction: SIMD3(0, 0, -1)))
        XCTAssertNil(tower.rayDistance(origin: center, direction: .zero))
        for stripe in 0..<2 {
            let vertices = tower.stripeVertices(stripe)
            XCTAssertEqual(vertices.count, 36 * 6)
            XCTAssertTrue(vertices.allSatisfy(\.isFinite))
        }
        let first = tower.stripeVertices(0), second = tower.stripeVertices(1)
        let firstX = stride(from: 0, to: first.count, by: 6).map { first[$0] }
        let secondX = stride(from: 0, to: second.count, by: 6).map { second[$0] }
        XCTAssertEqual(firstX.min()!, secondX.max()!, accuracy: 0.001, "Stripes meet without a gap after rotation")
        let invalid: [[String: Any]] = [["visible": false], ["estimated": false], ["size_mm": [30, 0, 15]],
            ["rotation_degrees": Double.nan], ["filaments": [0]], ["filaments": [true]], ["plate": 1.5]]
        for change in invalid {
            XCTAssertNil(StudioPreparePrimeTower(value.merging(change) { _, new in new }))
        }
    }

    func testNativeTowerClearanceIsPreservedWithRotatedPlateCoordinates() throws {
        let value: [String: Any] = ["plate": 1, "visible": true, "estimated": true,
            "plate_origin_mm": [360, -360], "position_mm": [20, 40, 0], "size_mm": [30, 20, 15],
            "rotation_degrees": 90, "filaments": [1, 2], "checked_clearance_mm": 16,
            "checked_clearance_polygons_mm": [[[36, 24], [36, 86], [-16, 86], [-16, 24]]]]
        let tower = try XCTUnwrap(StudioPreparePrimeTower(value))
        XCTAssertEqual(tower.checkedClearance, 16)
        XCTAssertEqual(tower.checkedClearancePolygons, [[SIMD2(36, 24), SIMD2(36, 86), SIMD2(-16, 86), SIMD2(-16, 24)]])
        XCTAssertEqual(tower.checkedClearanceWorldPolygons(delta: SIMD2(2, -3))[0][0], SIMD3(398, -339, 0))
        let malformed = value.merging(["checked_clearance_polygons_mm": [[[1, 2], [3, 4], [true, 5]]]]) { _, new in new }
        let unsafe = try XCTUnwrap(StudioPreparePrimeTower(malformed))
        XCTAssertNil(unsafe.checkedClearance)
        XCTAssertTrue(unsafe.checkedClearancePolygons.isEmpty)
    }

    @MainActor
    func testObjectToolsEditTheProjectAndUndo() async throws {
        let root = try makeStorageRoot("plate-tools")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start")
        await model.openSampleFixture()
        try requireSuccess(model, "Open sample")
        let original = try XCTUnwrap(model.objects.first)
        let startCount = model.objects.count

        // Add a shape: a new 20 mm cube, selected, on filament 1.
        await model.addShape(.cube)
        try requireSuccess(model, "Add cube")
        XCTAssertEqual(model.objects.count, startCount + 1)
        var cube = try XCTUnwrap(model.objects.first { $0.name == "Cube" })
        XCTAssertEqual(model.selectedObjectID, cube.id)
        XCTAssertEqual(cube.filament, 1)
        XCTAssertEqual(cube.dimensions.map { ($0 * 10).rounded() / 10 }, [20, 20, 20])

        // Whole-object filament, as the desktop object list assigns it.
        if model.selection.filaments.count >= 2 {
            await model.setFilament(2, for: cube)
            try requireSuccess(model, "Set filament")
            cube = try XCTUnwrap(model.objects.first { $0.id == cube.id })
            XCTAssertEqual(cube.filament, 2)
        }

        // Printable toggle and rename.
        await model.setPrintable(false, for: cube)
        try requireSuccess(model, "Exclude")
        cube = try XCTUnwrap(model.objects.first { $0.id == cube.id })
        XCTAssertFalse(cube.printable)
        await model.setPrintable(true, for: cube)
        try requireSuccess(model, "Include")
        await model.rename(cube, to: "Test cube")
        try requireSuccess(model, "Rename")
        cube = try XCTUnwrap(model.objects.first { $0.id == cube.id })
        XCTAssertEqual(cube.name, "Test cube")

        // Mirror and auto-orient keep the cube's size and leave it on the bed.
        await model.mirror(cube, axis: 0)
        try requireSuccess(model, "Mirror")
        await model.orient(cube)
        try requireSuccess(model, "Orient")
        cube = try XCTUnwrap(model.objects.first { $0.id == cube.id })
        XCTAssertEqual(cube.dimensions.map { ($0 * 10).rounded() / 10 }.sorted(), [20, 20, 20])

        // Arrange separates the cube from the sample object on the plate.
        await model.arrangeAll()
        try requireSuccess(model, "Arrange")
        let arrangedCube = try XCTUnwrap(model.objects.first { $0.id == cube.id }?.instances.first?.offset)
        let arrangedOriginal = try XCTUnwrap(model.objects.first { $0.id == original.id }?.instances.first?.offset)
        XCTAssertGreaterThan(hypot(arrangedCube[0] - arrangedOriginal[0], arrangedCube[1] - arrangedOriginal[1]), 10)

        // Adaptive layer height, then reset.
        await model.adaptiveLayers(original)
        try requireSuccess(model, "Adaptive layers")
        XCTAssertTrue(model.objects.first { $0.id == original.id }?.adaptiveLayers == true)
        await model.adaptiveLayers(original, reset: true)
        try requireSuccess(model, "Reset layers")
        XCTAssertTrue(model.objects.first { $0.id == original.id }?.adaptiveLayers == false)

        // Delete, then undo restores it.
        await model.delete(cube)
        try requireSuccess(model, "Delete")
        XCTAssertEqual(model.objects.count, startCount)
        XCTAssertNil(model.objects.first { $0.id == cube.id })
        await model.undo()
        try requireSuccess(model, "Undo delete")
        XCTAssertEqual(model.objects.count, startCount + 1)
    }

    @MainActor
    func testTheLastObjectCanBeDeletedAndUndone() async throws {
        let root = try makeStorageRoot("plate-tools-last")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start")
        await model.openSampleFixture()
        try requireSuccess(model, "Open sample")
        while model.objects.count > 1, let object = model.objects.last {
            await model.delete(object)
            try requireSuccess(model, "Delete extra object")
        }
        let last = try XCTUnwrap(model.objects.first)
        await model.delete(last)
        XCTAssertNil(model.error, "The last object can go (desktop's Delete all)")
        XCTAssertTrue(model.objects.isEmpty)
        await model.undo()
        XCTAssertEqual(model.objects.count, 1, "Undo brings it back")
    }

    /// Thin layers multiply the toolpath. The preview must still show every
    /// printed move (Bambu's desktop viewer draws them all): a 0.08 mm Benchy
    /// used to be thinned to every second or third move, leaving holes.
    @MainActor
    func testThinLayerPreviewKeepsEveryPrintedLayerWhole() async throws {
        let benchy = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("verification/benchy/results/host-01/3DBenchy-H2C-offline-test.3mf")
        guard FileManager.default.isReadableFile(atPath: benchy.path) else { throw XCTSkip("Benchy verification project not reachable") }
        let root = try makeStorageRoot("thin-layers")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start")
        await model.open(url: benchy)
        try requireSuccess(model, "Open Benchy")
        let update = await model.updateSettings(["layer_height": "0.08"])
        XCTAssertTrue(update.didCommit, "0.08 mm layers apply: \(update)")
        await model.slice()
        try requireSuccess(model, "Slice at 0.08 mm")
        let preview = try XCTUnwrap(model.preview)
        XCTAssertGreaterThan(preview.layerHeights.count, 450, "About 48 mm at 0.08 mm per layer")
        XCTAssertFalse(preview.sampled, "Every printed move is kept (joined only where it stays a straight line)")
        var extrusionLayers = Set<Int>()
        var extrusionLength = 0.0
        var consumed = 0
        func consume(_ rows: StudioPreviewRows) {
            consumed += rows.count
            for row in rows where row.count >= 12 && Int(row[9]) == 10 {
                extrusionLayers.insert(Int(row[6]))
                extrusionLength += hypot(hypot(row[3] - row[0], row[4] - row[1]), row[5] - row[2])
            }
        }
        switch preview.storage {
        case .resident(let resident): consume(resident.segments)
        case .chunks(let source):
            // Read every accepted raw page, including every part of a dense
            // layer. A complete disk preview must pass the same geometry
            // assertions as a resident preview, without a giant heap array.
            for chunk in source.index.parts {
                let (page, _) = try await source.layerPart(layer: chunk.layer, part: chunk.part, ranges: preview.ranges)
                XCTAssertEqual(page.sourceRowBase, consumed)
                let rows = try XCTUnwrap(page.segments)
                XCTAssertEqual(rows.count, chunk.segments.count)
                consume(rows)
            }
        }
        XCTAssertEqual(consumed, preview.sourceSegmentCount, "Every accepted source row was checked")
        XCTAssertEqual(extrusionLayers.count, preview.layerHeights.count, "Every layer has its printed paths")
        // A Benchy at 0.08 mm prints roughly 300 m of path; the thinned preview kept about a third.
        XCTAssertGreaterThan(extrusionLength, 200_000, "Printed path length in mm")
    }

    /// Bambu's plate list end to end: a second plate becomes current, new
    /// shapes land on it, its own settings stick, and slicing/packaging use
    /// that plate's number (the printer's Metadata/plate_<N>.gcode).
    @MainActor
    func testPlatesAddSettingsSliceAndPackagePlateTwo() async throws {
        let root = try makeStorageRoot("plates")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start")
        await model.openSampleFixture()
        try requireSuccess(model, "Open sample")
        XCTAssertEqual(model.plateLayout.count, 1)

        await model.addPlate()
        try requireSuccess(model, "Add plate")
        XCTAssertEqual(model.plateLayout.count, 2)
        XCTAssertEqual(model.plateLayout.active, 1, "The new plate becomes the current plate")
        XCTAssertTrue(model.plateLayout.plates[1].isEmpty)
        XCTAssertGreaterThan(model.plateLayout.plates[1].origin.x, model.plateLayout.plates[0].size.x, "Plates sit side by side with a gap")
        XCTAssertFalse(model.canSlice, "An empty current plate has nothing to slice")

        await model.addShape(.cube)
        try requireSuccess(model, "Add a cube to plate 2")
        let cube = try XCTUnwrap(model.objects.first { $0.name == "Cube" })
        XCTAssertTrue(model.plateLayout.plates[1].contains(objectID: cube.id), "New shapes land on the current plate")
        XCTAssertGreaterThan(try XCTUnwrap(cube.instances.first?.offset.first), model.plateLayout.plates[1].origin.x)

        var settings = StudioPlateSettings()
        settings.printSequence = "by object"
        let warnings = await model.applyPlateSettings(1, settings)
        try requireSuccess(model, "Plate settings")
        XCTAssertNotNil(warnings)
        XCTAssertEqual(model.plateLayout.plates[1].settings.printSequence, "by object")
        XCTAssertTrue(model.plateLayout.plates[1].hasOverrides)
        XCTAssertFalse(model.plateLayout.plates[0].hasOverrides)

        await model.renamePlate(1, to: "Second")
        try requireSuccess(model, "Rename plate")
        XCTAssertEqual(model.plateLayout.plates[1].displayName, "Second")

        // Desktop's Move Plate: "Second" goes first with its cube; one undo puts it back.
        await model.movePlate(1, to: 0)
        try requireSuccess(model, "Move plate")
        XCTAssertEqual(model.plateLayout.plates[0].displayName, "Second")
        XCTAssertTrue(model.plateLayout.plates[0].contains(objectID: cube.id), "The cube moves with its plate")
        XCTAssertEqual(model.plateLayout.active, 0)
        await model.undo()
        XCTAssertEqual(model.plateLayout.plates[1].displayName, "Second")
        await model.selectPlate(1)

        await model.slice()
        try requireSuccess(model, "Slice plate 2")
        XCTAssertEqual(model.slicedPlate, 1, "Slice uses the current plate")
        XCTAssertNotNil(model.preview)

        let package = await model.prepareControllerPackage(plate: 1)
        try requireSuccess(model, "Package plate 2")
        XCTAssertNotNil(package)
        XCTAssertEqual(model.printPackagePlateNumber, 2, "The print file is plate 2's")

        await model.selectPlate(0)
        try requireSuccess(model, "Select plate 1")
        XCTAssertEqual(model.plateLayout.active, 0)

        await model.undo()
        try requireSuccess(model, "Undo rename")
        XCTAssertEqual(model.plateLayout.plates[1].name, "")
    }

    // MARK: Canvas chrome (redesign batch C): items and their disabled reasons

    @MainActor
    private func toolItems(_ context: StudioCanvasTools.Context, record: ((String) -> Void)? = nil) -> [StudioCanvasToolItem] {
        StudioCanvasTools.prepare(context, actions: StudioCanvasTools.Actions(
            addMenu: AnyView(EmptyView()),
            addPlate: { record?("addPlate") }, orient: { record?("orient") }, arrange: { record?("arrange") },
            transform: { record?("transform." + $0.rawValue) }))
    }

    private func reason(_ items: [StudioCanvasToolItem], _ id: String) -> String?? {
        items.first { $0.id == id }.map(\.reason)
    }

    @MainActor
    func testCanvasToolbarShowsOnlyWorkingToolsInMockupOrder() {
        let items = toolItems(.init(hasObjects: true, selectedName: "Cube", busy: false, canAddPlate: true))
        XCTAssertEqual(items.map(\.id), ["tool.add", "plate.add", "tool.orient", "tool.arrange",
                                         "tool.move", "tool.rotate", "tool.scale", "tool.layOnFace"])
        XCTAssertEqual(items.map(\.title), ["Add", "Add plate", "Orient", "Arrange", "Move", "Rotate", "Scale", "Lay on face"])
        XCTAssertTrue(items.allSatisfy { $0.reason == nil }, "Everything works with a selection")
        XCTAssertFalse(items.contains { ["tool.cut", "tool.paint", "tool.text"].contains($0.id) }, "No tool without a command")
        XCTAssertEqual(items.filter(\.startsGroup).map(\.id), ["tool.orient", "tool.move"],
                       "Hairlines split [Add, Add plate] | [Orient, Arrange] | [Move … Lay on face]")
        XCTAssertEqual(items.map(\.shortcut), [nil, nil, nil, nil, "M", "R", "S", "F"],
                       "Only the canvas tools have keys (desktop M, R, S, F), each with an Object menu item")
        if case .menu = items[0].kind {} else { XCTFail("Add opens a menu") }
    }

    @MainActor
    func testCanvasToolbarDisabledReasons() {
        let unselected = toolItems(.init(hasObjects: true, selectedName: nil, busy: false, canAddPlate: true))
        for id in ["tool.move", "tool.rotate", "tool.scale", "tool.layOnFace"] {
            XCTAssertEqual(reason(unselected, id), "Select an object first", id)
        }
        XCTAssertEqual(reason(unselected, "tool.orient"), .some(nil), "Orient works on every object")
        XCTAssertEqual(reason(unselected, "tool.arrange"), .some(nil))

        let empty = toolItems(.init(hasObjects: false, selectedName: nil, busy: false, canAddPlate: true))
        XCTAssertEqual(reason(empty, "tool.orient"), "Add an object first")
        XCTAssertEqual(reason(empty, "tool.arrange"), "Add an object first")
        XCTAssertEqual(reason(empty, "tool.add"), .some(nil))

        let full = toolItems(.init(hasObjects: true, selectedName: "Cube", busy: false, canAddPlate: false))
        XCTAssertEqual(reason(full, "plate.add"), "A project can have at most 36 plates")

        let busy = toolItems(.init(hasObjects: true, selectedName: "Cube", busy: true, canAddPlate: true))
        XCTAssertTrue(busy.allSatisfy { $0.reason == "Wait for the current task to finish" })

        let blocked = toolItems(.init(hasObjects: true, selectedName: "Cube", busy: true, canAddPlate: true,
                                      blockedReason: "Close the settings first"))
        XCTAssertTrue(blocked.allSatisfy { $0.reason == "Close the settings first" }, "The canvas-wide reason wins")
    }

    @MainActor
    func testCanvasToolbarActionsReachTheirCommands() {
        var calls: [String] = []
        let items = toolItems(.init(hasObjects: true, selectedName: "Cube", busy: false, canAddPlate: true)) { calls.append($0) }
        for item in items { if case .action(let run) = item.kind { run() } }
        XCTAssertEqual(calls, ["addPlate", "orient", "arrange", "transform.Move", "transform.Rotate", "transform.Scale",
                               "transform.Lay on face"])
    }

    @MainActor
    func testPlateEdgeButtonsAndReasons() {
        let plate = StudioPlate(index: 1, members: [.init(objectID: "a", instanceID: "1")], objectCount: 1)
        let items = StudioPlateEdgeBar.items(plate: plate, busy: false)
        XCTAssertEqual(items.map(\.id), ["plate.edge.arrange", "plate.edge.lock", "plate.edge.settings"])
        XCTAssertTrue(items.allSatisfy { $0.reason == nil })
        XCTAssertEqual(items.map(\.caption), ["Arrange plate", "Lock", "Plate settings"], "The rail names each action's plate scope")
        XCTAssertFalse(items[1].active)

        let empty = StudioPlateEdgeBar.items(plate: StudioPlate(index: 0), busy: false)
        XCTAssertEqual(empty[0].reason, "This plate is empty")
        XCTAssertNil(empty[1].reason, "Empty plates can still be locked")
        XCTAssertNil(empty[2].reason, "Empty plates can still be configured")

        let locked = StudioPlateEdgeBar.items(plate: StudioPlate(index: 0, locked: true, members: [.init(objectID: "a", instanceID: "1")]),
                                              busy: false)
        XCTAssertEqual(locked[0].reason, "Unlock the plate first")
        XCTAssertTrue(locked[1].active, "Lock shows as on")
        XCTAssertEqual(locked[1].symbol, "lock.fill")
        XCTAssertEqual(locked[1].caption, "Unlock")
        XCTAssertEqual(locked[1].title, "Unlock plate")
        XCTAssertNil(locked[2].reason, "Lock only blocks arrangement")

        let busy = StudioPlateEdgeBar.items(plate: plate, busy: true)
        XCTAssertTrue(busy.allSatisfy { $0.reason == "Wait for the current task to finish" })
        let blocked = StudioPlateEdgeBar.items(plate: plate, busy: false, blockedReason: "Close settings first")
        XCTAssertTrue(blocked.allSatisfy { $0.reason == "Close settings first" })
    }

    /// The saved gap reaches the real arrange engine, and arranging one plate
    /// leaves the objects on another plate where the user placed them.
    @MainActor
    func testArrangePlateUsesChosenGapAndPreservesOtherPlate() async throws {
        let root = try makeStorageRoot("arrange-gap")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults.standard
        let previousGap = defaults.object(forKey: StudioArrangeOptions.key)
        let previousRotate = defaults.object(forKey: StudioArrangeOptions.rotateKey)
        defer {
            defaults.set(previousGap, forKey: StudioArrangeOptions.key)
            defaults.set(previousRotate, forKey: StudioArrangeOptions.rotateKey)
        }
        defaults.set(20.0, forKey: StudioArrangeOptions.key)
        defaults.set(false, forKey: StudioArrangeOptions.rotateKey)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start")
        await model.addShape(.cube, size: 20)
        await model.addShape(.cube, size: 20)
        try requireSuccess(model, "Add two cubes")
        let targetIDs = Set(model.objects.map(\.id))
        XCTAssertEqual(targetIDs.count, 2)
        await model.addPlate()
        await model.addShape(.cube, size: 10)
        try requireSuccess(model, "Add other plate's cube")
        let other = try XCTUnwrap(model.objects.first { !targetIDs.contains($0.id) })
        let otherOffset = try XCTUnwrap(other.instances.first?.offset)

        func measuredGap() throws -> Double {
            let arranged = model.objects.filter { targetIDs.contains($0.id) }
            XCTAssertEqual(arranged.count, 2)
            let first = try XCTUnwrap(arranged.first?.instances.first)
            let second = try XCTUnwrap(arranged.last?.instances.first)
            let aMin = try XCTUnwrap(first.boundsMin), aMax = try XCTUnwrap(first.boundsMax)
            let bMin = try XCTUnwrap(second.boundsMin), bMax = try XCTUnwrap(second.boundsMax)
            let gapX = max(0, max(aMin[0] - bMax[0], bMin[0] - aMax[0]))
            let gapY = max(0, max(aMin[1] - bMax[1], bMin[1] - aMax[1]))
            return hypot(gapX, gapY)
        }
        await model.arrangePlate(0, spacing: StudioArrangeOptions.standard)
        try requireSuccess(model, "Arrange with standard gap")
        let standardGap = try measuredGap()
        XCTAssertFalse(StudioArrangeOptions.usesAutomaticPlatePacking)
        await model.arrangePlate(0)
        try requireSuccess(model, "Arrange with chosen gap")
        let chosenGap = try measuredGap()
        XCTAssertGreaterThanOrEqual(chosenGap, 19.9, "The cubes keep the chosen 20 mm gap")
        XCTAssertGreaterThan(chosenGap, standardGap + 10, "The saved choice changes the engine result from its 6 mm default")
        XCTAssertTrue(targetIDs.allSatisfy { model.plateLayout.plates[0].contains(objectID: $0) })
        XCTAssertEqual(model.objects.first { $0.id == other.id }?.instances.first?.offset, otherOffset)
        XCTAssertTrue(model.plateLayout.plates[1].contains(objectID: other.id))
    }

    @MainActor
    func testDeleteBannerText() {
        XCTAssertEqual(StudioCanvasDeletion.bannerText(plate: StudioPlate(index: 1), destination: "Plate 1"), "Deleted Plate 2")
        XCTAssertEqual(StudioCanvasDeletion.bannerText(plate: StudioPlate(index: 2, name: "Clips", objectCount: 1), destination: "Plate 1"),
                       "Deleted Clips. Its object moved to Plate 1.")
        XCTAssertEqual(StudioCanvasDeletion.bannerText(plate: StudioPlate(index: 1, objectCount: 3), destination: "Plate 1"),
                       "Plate 2 deleted. 3 objects moved to Plate 1.")
    }

    /// Deletes Undo can restore happen at once and say what Undo brings back
    /// (spec §5.1); the last object can go too (desktop's Delete all), the last plate can't.
    @MainActor
    func testCanvasDeletesReportUndoBannerAndUndoRestores() async throws {
        let root = try makeStorageRoot("canvas-deletes")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start")
        await model.openSampleFixture()
        try requireSuccess(model, "Open sample")
        let only = try XCTUnwrap(model.objects.first)
        let last = await StudioCanvasDeletion.deleteObject(model, only)
        XCTAssertNotNil(last, "The last object can be deleted")
        XCTAssertTrue(model.objects.isEmpty)
        await model.undo()
        XCTAssertEqual(model.objects.count, 1, "Undo brings it back")

        await model.addShape(.cube)
        try requireSuccess(model, "Add cube")
        let cube = try XCTUnwrap(model.objects.first { $0.name == "Cube" })
        let objectText = await StudioCanvasDeletion.deleteObject(model, cube)
        try requireSuccess(model, "Delete cube")
        XCTAssertEqual(objectText, "Deleted Cube")
        XCTAssertFalse(model.objects.contains { $0.id == cube.id })
        let notice = StudioUndoNotice(try XCTUnwrap(objectText), model: model)
        XCTAssertEqual(notice.revision, model.profileRevision, "The banner belongs to this revision")
        await model.undo()
        try requireSuccess(model, "Undo delete")
        XCTAssertTrue(model.objects.contains { $0.id == cube.id }, "Undo restores the object")
        XCTAssertNotEqual(notice.revision, model.profileRevision, "A later change hides the banner")

        await model.addPlate()
        try requireSuccess(model, "Add plate")
        XCTAssertEqual(model.plateLayout.count, 2)
        let plateText = await StudioCanvasDeletion.deletePlate(model, 1)
        try requireSuccess(model, "Delete plate")
        XCTAssertEqual(plateText, "Deleted Plate 2")
        XCTAssertEqual(model.plateLayout.count, 1)
        await model.undo()
        try requireSuccess(model, "Undo plate delete")
        XCTAssertEqual(model.plateLayout.count, 2, "Undo restores the plate")
        let lastPlate = await StudioCanvasDeletion.deletePlate(model, 1)
        XCTAssertNotNil(lastPlate)
        let refusedPlate = await StudioCanvasDeletion.deletePlate(model, 0)
        XCTAssertNil(refusedPlate, "The last plate is never deleted")
    }

    private func makeStorageRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioPlateToolsTests/\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @MainActor private func requireSuccess(_ model: StudioModel, _ operation: String,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(model.busy, "\(operation) did not finish", file: file, line: line)
        _ = try XCTUnwrap(model.error == nil ? true : nil,
                          "\(operation): \(model.error ?? "unknown failure")", file: file, line: line)
    }
}

/// Canvas, object and keyboard backlog (UX_BACKLOG §4, 11, 12, 17): the pure
/// rules, then clone placement and undo names against the real engine.
final class StudioCanvasBacklogTests: XCTestCase {
    private typealias Rect = StudioClonePlacement.Rect

    private func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Rect {
        Rect(minimum: SIMD2(x, y), maximum: SIMD2(x + w, y + h))
    }

    func testSequentialCopiesKeepTheHeadClearanceAndStopWhenThePlateIsFull() throws {
        let original = StudioInstance(id: "first", offset: [], rotation: [], scale: [],
                                      boundsMin: [82, 82, 0], boundsMax: [92, 97, 5])
        let other = StudioInstance(id: "second", offset: [], rotation: [], scale: [],
                                   boundsMin: [165, 82, 0], boundsMax: [175, 97, 10])
        let objects = [original, other].map {
            StudioObject(id: $0.id, name: $0.id, instances: [$0], dimensions: [10,15,10], volumes: [])
        }
        let members = [original, other].map { StudioPlate.Member(objectID: $0.id, instanceID: $0.id) }
        let plate = StudioPlate(index: 0, size: SIMD2(180,180), members: members,
                                effectivePrintSequence: "by object", sequentialCloneSpacing: 73.001)
        let copies = StudioClonePlacement.sequentialTranslations(for: [original], objects: objects, plate: plate, copies: 50)
        XCTAssertFalse(copies.isEmpty)
        XCTAssertLessThan(copies.count,50)
        var placed = [rect(82,82,10,15), rect(165,82,10,15)]
        for shift in copies {
            let copy = placed[0].shifted(shift)
            XCTAssertTrue(placed.allSatisfy { copy.distanceSquared(to: $0) >= 73.001 * 73.001 })
            XCTAssertGreaterThanOrEqual(copy.minimum.x,0)
            XCTAssertGreaterThanOrEqual(copy.minimum.y,0)
            XCTAssertLessThanOrEqual(copy.maximum.x,180)
            XCTAssertLessThanOrEqual(copy.maximum.y,180)
            placed.append(copy)
        }
        let unknown = StudioPlate(index: 0, size: plate.size, members: members, effectivePrintSequence: "by object")
        XCTAssertTrue(StudioClonePlacement.sequentialTranslations(for: [original], objects: objects, plate: unknown, copies: 1).isEmpty)
    }

    func testClonesGoToTheNearestFreeSpotsOnThePlate() {
        let plate = rect(0, 0, 200, 200)
        let source = rect(80, 80, 40, 40)
        let shifts = StudioClonePlacement.translations(source: source, plate: plate, obstacles: [], copies: 5)
        XCTAssertEqual(shifts.count, 5)
        var placed = [source]
        for shift in shifts {
            let copy = source.shifted(shift)
            XCTAssertGreaterThanOrEqual(copy.minimum.x, plate.minimum.x - 1e-9)
            XCTAssertGreaterThanOrEqual(copy.minimum.y, plate.minimum.y - 1e-9)
            XCTAssertLessThanOrEqual(copy.maximum.x, plate.maximum.x + 1e-9)
            XCTAssertLessThanOrEqual(copy.maximum.y, plate.maximum.y + 1e-9)
            XCTAssertFalse(placed.contains { copy.overlaps($0, gap: StudioClonePlacement.spacing - 1e-6) }, "Copies keep Arrange's gap")
            placed.append(copy)
        }
        // The first copy sits right beside the source (one width plus the gap).
        XCTAssertLessThanOrEqual(simd_length(shifts[0]), 40 + StudioClonePlacement.spacing + 2)
    }

    /// Desktop's Fill bed with copies: only copies that fit, all on the plate.
    func testFillPlateStopsWhenThePlateIsFull() {
        let plate = rect(0, 0, 100, 100)
        let source = rect(0, 0, 40, 40)
        let shifts = StudioClonePlacement.translations(source: source, plate: plate, obstacles: [], copies: 50, fitOnly: true)
        // 40 mm squares with a 6 mm gap: two by two fit in 100 mm, so three copies.
        XCTAssertEqual(shifts.count, 3)
        for shift in shifts {
            let copy = source.shifted(shift)
            XCTAssertTrue(copy.minimum.x >= -1e-9 && copy.minimum.y >= -1e-9 && copy.maximum.x <= 100 + 1e-9 && copy.maximum.y <= 100 + 1e-9)
        }
        let full = StudioClonePlacement.translations(source: rect(0, 0, 90, 90), plate: plate, obstacles: [], copies: 50, fitOnly: true)
        XCTAssertTrue(full.isEmpty, "No room: no copies")
    }

    func testClonesAvoidOtherPartsAndFallBackWhenThePlateIsFull() {
        let plate = rect(0, 0, 100, 100)
        let source = rect(0, 0, 40, 40)
        let blocker = rect(46, 0, 40, 40)
        let shift = StudioClonePlacement.translations(source: source, plate: plate, obstacles: [blocker], copies: 1)[0]
        XCTAssertFalse(source.shifted(shift).overlaps(blocker, gap: 5.9), "The copy avoids the other part")
        // A plate with no room: copies line up to the right, as before.
        let full = StudioClonePlacement.translations(source: rect(0, 0, 90, 90), plate: plate, obstacles: [], copies: 2)
        XCTAssertEqual(full, [SIMD2(100, 0), SIMD2(200, 0)])
    }

    @MainActor
    func testOnAPlateRuleAndHandleArea() {
        let plates: [(origin: SIMD2<Float>, size: SIMD2<Float>)] = [(SIMD2(0, 0), SIMD2(100, 100)), (SIMD2(150, 0), SIMD2(100, 100))]
        XCTAssertTrue(StudioViewportPlacement.isOnAPlate(minimum: SIMD2(10, 10), maximum: SIMD2(100.5, 50), plates: plates), "Edge slack")
        XCTAssertTrue(StudioViewportPlacement.isOnAPlate(minimum: SIMD2(160, 10), maximum: SIMD2(200, 50), plates: plates))
        XCTAssertFalse(StudioViewportPlacement.isOnAPlate(minimum: SIMD2(90, 10), maximum: SIMD2(160, 50), plates: plates), "Between plates")
        let area = StudioViewportPlacement.handleArea(size: CGSize(width: 1000, height: 700), insets: StudioViewport.defaultChromeInsets)
        XCTAssertEqual(area.minY, StudioViewport.defaultChromeInsets.top + 22)
        XCTAssertEqual(area.maxY, 700 - StudioViewport.defaultChromeInsets.bottom - 22)
        XCTAssertEqual(area.maxX, 1000 - StudioViewport.defaultChromeInsets.right - 22)
        let tiny = StudioViewportPlacement.handleArea(size: CGSize(width: 10, height: 10), insets: StudioViewport.defaultChromeInsets)
        XCTAssertGreaterThanOrEqual(tiny.width, 0); XCTAssertGreaterThanOrEqual(tiny.height, 0)
    }

    @MainActor
    func testOffPlateNoticeNamesThePart() {
        let plate = StudioPlate(index: 0, origin: .zero, size: SIMD2(100, 100))
        func object(_ id: String, _ low: [Double], _ high: [Double]) -> StudioObject {
            StudioObject(id: id, name: id, instances: [StudioInstance(id: "1", offset: [0, 0, 0], rotation: [0, 0, 0], scale: [1, 1, 1],
                                                                      boundsMin: low, boundsMax: high)], dimensions: [10, 10, 10])
        }
        let parts = StudioOffPlateNotice.offPlate([object("Cube", [10, 10, 0], [20, 20, 10]), object("Bolt", [95, 10, 0], [110, 20, 10])],
                                                  plates: [plate])
        XCTAssertEqual(parts.map(\.id), ["Bolt"])
        XCTAssertEqual(StudioOffPlateNotice.text(parts), "Bolt is over the plate edge. Move it onto the plate to slice.")
    }

    func testUndoHistoryNamesStepsAndFollowsTheCore() {
        let cube = StudioObject(id: "o1", name: "Cube", instances: [StudioInstance(id: "i1", offset: [10, 10, 0], rotation: [0, 0, 0], scale: [1, 1, 1])],
                                dimensions: [20, 20, 20])
        func name(_ request: [String: Any]) -> String { StudioUndoHistory.name(for: request, objects: [cube]) }
        XCTAssertEqual(name(["command": "transform", "object_id": "o1", "instance_id": "i1", "offset_mm": [30, 10, 0],
                             "rotation_degrees": [0, 0, 0], "scale": [1, 1, 1]]), "Move Cube")
        XCTAssertEqual(name(["command": "transform", "object_id": "o1", "instance_id": "i1", "offset_mm": [10, 10, 0],
                             "rotation_degrees": [0, 0, 360], "scale": [1, 1, 1]]), "Move Cube", "A full turn is no rotation")
        XCTAssertEqual(name(["command": "transform", "object_id": "o1", "instance_id": "i1", "offset_mm": [10, 10, 0],
                             "rotation_degrees": [0, 0, 45], "scale": [1, 1, 1]]), "Rotate Cube")
        XCTAssertEqual(name(["command": "transform", "object_id": "o1", "instance_id": "i1", "offset_mm": [10, 10, 0],
                             "rotation_degrees": [0, 0, 0], "scale": [2, 2, 2]]), "Scale Cube")
        XCTAssertEqual(name(["command": "delete", "object_id": "o1"]), "Delete Cube")
        XCTAssertEqual(name(["command": "move_to_plate", "object_id": "o1", "plate": 2]), "Move Cube to Plate 3")
        XCTAssertEqual(name(["command": "printable", "object_id": "o1", "printable": false]), "Exclude Cube")
        XCTAssertEqual(name(["command": "add_primitive", "kind": "cylinder"]), "Add Cylinder")
        XCTAssertEqual(name(["command": "settings"]), "Change Settings")

        var history = StudioUndoHistory()
        XCTAssertEqual(history.undoTitle, "Undo")
        history.record(["command": "delete", "object_id": "o1"], objects: [cube], plates: StudioPlateLayout())
        history.record(["command": "orient", "object_id": "o1"], objects: [cube], plates: StudioPlateLayout())
        XCTAssertEqual(history.undoTitle, "Undo Auto Orient Cube")
        history.didUndo()
        XCTAssertEqual(history.undoTitle, "Undo Delete Cube")
        XCTAssertEqual(history.redoTitle, "Redo Auto Orient Cube")
        history.record(["command": "undo"], objects: [cube], plates: StudioPlateLayout())
        XCTAssertEqual(history.redoName, "Auto Orient Cube", "Undo itself is not a step")
        history.didRedo()
        XCTAssertEqual(history.undoName, "Auto Orient Cube")
        history.committed("Arrange")
        XCTAssertNil(history.redoName, "A new edit clears Redo")
        history.reconcile(canUndo: false, canRedo: false)
        XCTAssertEqual(history, StudioUndoHistory(), "The core's empty stacks win")
        for index in 0..<(StudioUndoHistory.depth + 10) { history.committed("Step \(index)") }
        XCTAssertEqual(history.undoNames.count, StudioUndoHistory.depth, "Kept to the core's depth")
        XCTAssertEqual(history.undoNames.first, "Step 10")
        history.record(["command": "open"], objects: [], plates: StudioPlateLayout())
        XCTAssertNil(history.undoName, "A new project starts a new history")
    }

    @MainActor
    func testRejectedFieldSaysWhatIsAllowed() {
        XCTAssertEqual(StudioBarField.allowedRange(label: "Scale", unit: "%", minimum: 1, limit: 100_000), "Scale: 1 to 100,000%")
        XCTAssertEqual(StudioBarField.allowedRange(label: "X", unit: "mm", minimum: nil, limit: 9_999.99), "X: -9,999.99 to 9,999.99 mm")
        XCTAssertEqual(StudioBarField.allowedRange(label: "Rotation", unit: "°", minimum: nil, limit: nil), "Rotation: type a number")
    }

    @MainActor
    func testArrangeIsASplitToolWhenItHasOptions() {
        let context = StudioCanvasTools.Context(hasObjects: true, selectedName: nil, busy: false, canAddPlate: true)
        var arranged = false
        let items = StudioCanvasTools.prepare(context, actions: .init(addMenu: AnyView(EmptyView()), addPlate: {}, orient: {},
                                                                       arrange: { arranged = true }, transform: { _ in },
                                                                       arrangeMenu: AnyView(EmptyView())))
        guard case .split(let tap, _) = items.first(where: { $0.id == "tool.arrange" })?.kind else {
            return XCTFail("Arrange: tap arranges, long press shows its options")
        }
        tap()
        XCTAssertTrue(arranged)
    }

    @MainActor
    func testMenuCommandsCompareByWhatTheyOffer() {
        var a = StudioDocumentActions(), b = StudioDocumentActions()
        XCTAssertEqual(a, b)
        a.undo = {}; a.undoTitle = "Undo Delete Cube"
        XCTAssertNotEqual(a, b)
        b.undo = {}; b.undoTitle = "Undo Delete Cube"
        XCTAssertEqual(a, b)
        b.undoTitle = "Undo Move Cube"
        XCTAssertNotEqual(a, b, "A new name rebuilds the Edit menu")
        a.filament = { _ in }
        XCTAssertNotEqual(a, b)
    }

    @MainActor
    func testTypingPausesProjectShortcuts() {
        let monitor = StudioTextEditingMonitor(center: NotificationCenter())
        let field = NSObject(), other = NSObject()
        monitor.changed(ObjectIdentifier(field), begins: true)
        XCTAssertTrue(monitor.isEditing)
        monitor.changed(ObjectIdentifier(other), begins: false)
        XCTAssertTrue(monitor.isEditing, "Another field ending does not end this one")
        monitor.changed(ObjectIdentifier(field), begins: false)
        monitor.changed(ObjectIdentifier(field), begins: false)
        XCTAssertFalse(monitor.isEditing, "Never drifts below zero")
    }

    @MainActor
    func testEditingNotificationsGateShortcutsImmediatelyAndDeferMenuRefresh() async {
        let center = NotificationCenter(), monitor = StudioTextEditingMonitor(center: center)
        let field = UITextField()
        var observed: [Bool] = []
        let subscription = monitor.objectWillChange.sink { observed.append(monitor.isEditing) }
        defer { subscription.cancel() }
        center.post(name: UITextField.textDidBeginEditingNotification, object: field)
        XCTAssertTrue(monitor.isEditing, "Typing blocks project shortcuts in the same native event")
        XCTAssertTrue(observed.isEmpty, "A native callback cannot publish inside a SwiftUI update")
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(observed, [true])
        center.post(name: UITextField.textDidEndEditingNotification, object: field)
        XCTAssertFalse(monitor.isEditing)
        XCTAssertEqual(observed, [true])
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(observed, [true, false])
    }

    @MainActor
    func testEditingMenuRefreshCoalescesFieldSwitchesWithoutOpeningShortcutGap() async {
        let center = NotificationCenter(), monitor = StudioTextEditingMonitor(center: center)
        let first = UITextField(), second = UITextView(), unrelated = UITextField()
        var observed: [Bool] = []
        let subscription = monitor.objectWillChange.sink { observed.append(monitor.isEditing) }
        defer { subscription.cancel() }
        center.post(name: UITextField.textDidBeginEditingNotification, object: first)
        center.post(name: UITextView.textDidBeginEditingNotification, object: second)
        center.post(name: UITextField.textDidEndEditingNotification, object: first)
        center.post(name: UITextField.textDidEndEditingNotification, object: unrelated)
        XCTAssertTrue(monitor.isEditing, "The active text view still owns typing")
        XCTAssertTrue(observed.isEmpty)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(observed, [true])
        center.post(name: UITextView.textDidEndEditingNotification, object: second)
        center.post(name: UITextField.textDidBeginEditingNotification, object: first)
        XCTAssertTrue(monitor.isEditing)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(observed, [true], "A same-turn field switch needs no menu rebuild")
        center.post(name: UITextField.textDidEndEditingNotification, object: first)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(observed, [true, false])
    }

    @MainActor
    func testTransientEditingWithinOneViewUpdateDoesNotPublishMenuChange() async {
        let center = NotificationCenter(), monitor = StudioTextEditingMonitor(center: center)
        let field = UITextField()
        var publications = 0
        let subscription = monitor.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        center.post(name: UITextField.textDidBeginEditingNotification, object: field)
        center.post(name: UITextField.textDidEndEditingNotification, object: field)
        XCTAssertFalse(monitor.isEditing)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(publications, 0)
    }

    @MainActor
    func testCachedProjectShortcutRechecksTypingAtExecution() async throws {
        let center = NotificationCenter(), monitor = StudioTextEditingMonitor(center: center)
        let field = UITextField()
        var calls = 0, chosen: [Int] = []
        let action = try XCTUnwrap(monitor.projectAction { calls += 1 })
        let select = try XCTUnwrap(monitor.projectAction { (value: Int) in chosen.append(value) })
        action(); select(1)
        XCTAssertEqual(calls, 1); XCTAssertEqual(chosen, [1])
        center.post(name: UITextField.textDidBeginEditingNotification, object: field)
        // These are the already-created enabled menu handlers, invoked before
        // the deferred objectWillChange can rebuild or disable that menu.
        action(); select(2)
        XCTAssertEqual(calls, 1); XCTAssertEqual(chosen, [1])
        XCTAssertNil(monitor.projectAction { calls += 1 })
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        action(); select(3)
        XCTAssertEqual(calls, 1); XCTAssertEqual(chosen, [1])
        center.post(name: UITextField.textDidEndEditingNotification, object: field)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        action(); select(4)
        XCTAssertEqual(calls, 2); XCTAssertEqual(chosen, [1, 4])
    }

    @MainActor
    func testCloneSeveralLandsOnThePlateAsNamedUndoSteps() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioCanvasBacklogTests/clone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.openSampleFixture()
        XCTAssertNil(model.error)
        let original = try XCTUnwrap(model.objects.first)
        model.selectObject(original.id)
        let start = model.objects.count
        await model.duplicateSelected(copies: 3)
        XCTAssertNil(model.error, model.error ?? "")
        XCTAssertEqual(model.objects.count, start + 3)
        XCTAssertEqual(StudioOffPlateNotice.offPlate(model.objects, plates: model.plateLayout.plates).map(\.name), [],
                       "Every copy is on the plate")
        XCTAssertNotEqual(model.selectedObjectID, original.id, "The newest copy is selected")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Clone " + original.name + " ×3")
        await model.undo()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, start, "Clone ×3 is one undo step (core batch)")
        XCTAssertEqual(model.status, "Undid Clone " + original.name + " ×3")
        XCTAssertEqual(model.undoHistory.redoTitle, "Redo Clone " + original.name + " ×3")
    }
    /// Desktop's Paste: nearest the plate's centre, clear of what's there and
    /// of each other; no room goes beside the plate.
    func testPasteCentersFindFreeSpotsNearTheMiddle() {
        typealias Rect = StudioClonePlacement.Rect
        let plate = Rect(minimum: SIMD2(0, 0), maximum: SIMD2(100, 100))
        let first = StudioClonePlacement.pasteCenters(sizes: [SIMD2(20, 20)], plate: plate, obstacles: [])
        XCTAssertEqual(first.first?.x ?? 0, 50, accuracy: 1)
        XCTAssertEqual(first.first?.y ?? 0, 50, accuracy: 1)
        let blocked = Rect(minimum: SIMD2(40, 40), maximum: SIMD2(60, 60))
        let two = StudioClonePlacement.pasteCenters(sizes: [SIMD2(20, 20), SIMD2(20, 20)], plate: plate, obstacles: [blocked])
        XCTAssertEqual(two.count, 2)
        var placed = [blocked]
        for center in two {
            let rect = Rect(minimum: center - 10, maximum: center + 10)
            XCTAssertFalse(placed.contains { rect.overlaps($0, gap: StudioClonePlacement.spacing - 0.01) }, "\(center) is clear")
            XCTAssertTrue(rect.minimum.x >= 0 && rect.maximum.x <= 100 && rect.minimum.y >= 0 && rect.maximum.y <= 100, "\(center) is on the plate")
            placed.append(rect)
        }
        let huge = StudioClonePlacement.pasteCenters(sizes: [SIMD2(300, 50)], plate: plate, obstacles: [])
        XCTAssertGreaterThan(huge.first?.x ?? 0, 100, "Too big for the plate: beside it")
    }

    /// Copy, Cut and Paste through the engine: Paste adds the copy at a free
    /// spot, Cut removes the original in one undo step, the last object stays.
    @MainActor
    func testCopyCutAndPasteThroughTheEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPaste-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        XCTAssertFalse(model.canPaste)
        model.selectObject(cube.id)
        XCTAssertTrue(model.canCut, "Even the only object can be cut")
        await model.copySelection()
        XCTAssertNil(model.error)
        XCTAssertTrue(model.canPaste)
        XCTAssertEqual(model.clipboardFootprints.first?.first ?? 0, 20, accuracy: 0.01)
        await model.paste()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Paste")
        let copy = try XCTUnwrap(model.objects.last)
        XCTAssertNotEqual(copy.id, cube.id)
        let a = try XCTUnwrap(cube.instances.first), b = try XCTUnwrap(copy.instances.first)
        let apart = abs((a.boundsMin?[0] ?? 0) - (b.boundsMin?[0] ?? 0)) + abs((a.boundsMin?[1] ?? 0) - (b.boundsMin?[1] ?? 0))
        XCTAssertGreaterThan(apart, 20, "The copy doesn't sit on the original")
        model.selectObject(copy.id)
        XCTAssertTrue(model.canCut)
        await model.cutSelection()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.map(\.id), [cube.id], "Cut takes the copy away")
        XCTAssertTrue(model.canPaste, "…and keeps it on the clipboard")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Cut Cube")
    }
    /// Desktop's Copy / Paste Process Settings and Flush options through the engine.
    @MainActor
    func testProcessSettingsCopyAndFlushOptions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioSettingsCopy-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        await model.addShape(.cube, size: 10)
        let first = try XCTUnwrap(model.objects.first), second = try XCTUnwrap(model.objects.last)
        XCTAssertFalse(model.plateUsesSeveralFilaments(for: first), "One filament on the plate: no Flush options")
        let applied = await model.setObjectSettings(first, set: ["wall_loops": "5"])
        XCTAssertTrue(applied)
        let source = try XCTUnwrap(model.objects.first { $0.id == first.id })
        XCTAssertEqual(source.ownSettings["wall_loops"], "5")
        model.copySettings(of: source)
        XCTAssertEqual(model.settingsClipboard, source.ownSettings)
        let target = try XCTUnwrap(model.objects.first { $0.id == second.id })
        await model.pasteSettings(into: target)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.first { $0.id == second.id }?.ownSettings["wall_loops"], "5", "Paste gives the other object the same settings")

        // A flush option is the object's own value, else the project's.
        let pasted = try XCTUnwrap(model.objects.first { $0.id == second.id })
        let before = model.objectSettingIsOn("flush_into_infill", for: pasted)
        await model.setObjectSettings(pasted, set: ["flush_into_infill": before ? "0" : "1"])
        let flipped = try XCTUnwrap(model.objects.first { $0.id == second.id })
        XCTAssertEqual(model.objectSettingIsOn("flush_into_infill", for: flipped), !before)
        XCTAssertEqual(StudioFlushOption.allCases.map(\.key), ["flush_into_infill", "flush_into_objects", "flush_into_support"])
    }
    /// Desktop's Convert from inch / Restore to inch, offered by its rules.
    @MainActor
    func testUnitConversionFollowsDesktopsRules() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioUnits-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 10)
        let cube = try XCTUnwrap(model.objects.first)
        XCTAssertFalse(cube.cutLinked)
        XCTAssertEqual(StudioModel.UnitConversion.allCases.filter { $0.applies(to: cube) }, [.fromInch, .fromMeter])
        await model.convertUnits(cube, .fromInch)
        XCTAssertNil(model.error)
        let inches = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(inches.dimensions.first ?? 0, 254, accuracy: 0.01, "10 mm read as inches is 254 mm")
        XCTAssertEqual(inches.volumes.first?.units, "inch")
        XCTAssertEqual(StudioModel.UnitConversion.allCases.filter { $0.applies(to: inches) }, [.toInch])
        XCTAssertTrue(model.undoHistory.undoTitle.hasPrefix("Undo Convert from Inch"), model.undoHistory.undoTitle)
        await model.convertUnits(inches, .toInch)
        let back = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(back.dimensions.first ?? 0, 10, accuracy: 0.01)
        XCTAssertEqual(back.volumes.first?.units, "")
    }

    /// Desktop's File › New Project: an empty plate, the same printer and
    /// filaments, nothing to undo; Untitled and not counted as changed.
    @MainActor
    func testNewProjectStartsAnEmptyPlateWithTheSamePresets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioNew-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        await model.addPlate()
        let printer = model.selection.printer, filaments = model.selection.filaments
        await model.newProject()
        XCTAssertNil(model.error)
        XCTAssertTrue(model.objects.isEmpty)
        XCTAssertEqual(model.plateLayout.count, 1)
        XCTAssertEqual(model.title, "Untitled")
        XCTAssertFalse(model.changedSinceExport)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo", "Nothing to undo")
        let newProjectFrame = try XCTUnwrap(model.prepareFramingRequest)
        XCTAssertTrue(newProjectFrame.includesPlate)
        XCTAssertTrue(newProjectFrame.objectIDs.isEmpty)
        await model.addShape(.cube)
        XCTAssertEqual(model.prepareFramingRequest, newProjectFrame, "An edit must not request a new camera fit")
        let added = try XCTUnwrap(model.objects.first)
        await model.delete(added)
        XCTAssertEqual(model.prepareFramingRequest, newProjectFrame, "Deleting the last object must not request a camera fit")
        XCTAssertEqual(model.selection.printer, printer)
        XCTAssertEqual(model.selection.filaments, filaments)
    }
}
