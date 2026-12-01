import Foundation
import XCTest
@testable import Studio

/// Real StudioModel/native-core integration. Prepared, not executed by the host harness.
/// Every fixture has private retained storage and no device/transport selection.
@MainActor final class StudioCombinedWorkflowTests: XCTestCase {
    private func sample(_ label: String) async throws -> (StudioModel, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CombinedWorkflow-" + label + "-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let attachment = XCTAttachment(string: "Retained isolated fixture: " + root.path)
        attachment.lifetime = .keepAlways; add(attachment)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); XCTAssertNil(model.error)
        await model.openSampleFixture(); XCTAssertNil(model.error)
        return (model, root)
    }
    /// A single-nozzle printer with as many filaments as the open project uses.
    /// The app only removes project filaments one at a time, so a setup with
    /// fewer filaments than the sample would be refused before any topology change.
    private func singleNozzle(keepingFilamentsOf model: StudioModel) -> ProfileSelection {
        var setup = StudioPackageUITestFixture.singleNozzleSetup
        let count = max(1, model.selection.filaments.count)
        setup.filaments = Array(repeating: "Generic PLA", count: count)
        setup.filamentMap = Array(repeating: 1, count: count); setup.filamentVolumeMap = Array(repeating: 0, count: count)
        return setup
    }
    private func h2c(_ model: StudioModel) async throws {
        var setup = ProfileSelection()
        setup.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        setup.filamentMap = [1, 2]; setup.filamentVolumeMap = [0, 0]
        let applied = await model.selectProfiles(setup)
        XCTAssertTrue(applied, model.error ?? "H2C fixture refused"); XCTAssertNil(model.error)
    }
    func testOpposingPlateRoutesFollowSwitchReorderUndoAndReopen() async throws {
        let (model, root) = try await sample("plate-routing")
        try await h2c(model)
        var first = model.selection; first.filamentMapMode = .custom; first.filamentMap = [1, 2]
        let firstApplied = await model.selectProfiles(first)
        XCTAssertTrue(firstApplied); XCTAssertNil(model.error)
        let firstOverrides = model.routingState.plateOverrides
        await model.addPlate(); XCTAssertNil(model.error)
        await model.addShape(.cube); XCTAssertNil(model.error)
        var second = model.selection; second.filamentMapMode = .custom; second.filamentMap = [2, 1]
        let secondApplied = await model.selectProfiles(second)
        XCTAssertTrue(secondApplied); XCTAssertNil(model.error)
        let secondOverrides = model.routingState.plateOverrides
        XCTAssertNotEqual(firstOverrides, secondOverrides)
        let revision = model.profileRevision
        for index in [0, 1, 0, 1] {
            await model.selectPlate(index); XCTAssertNil(model.error)
            XCTAssertEqual(model.profileRevision, revision, "Plate selection must not invent a model edit")
            XCTAssertEqual(model.selection.filamentMap, index == 0 ? [1, 2] : [2, 1])
            XCTAssertEqual(model.routingState.plateOverrides, index == 0 ? firstOverrides : secondOverrides)
        }
        await model.movePlate(1, to: 0); XCTAssertNil(model.error)
        XCTAssertEqual(model.plateLayout.active, 0)
        XCTAssertEqual(model.selection.filamentMap, [2, 1], "Routes follow the moved plate")
        await model.undo(); XCTAssertNil(model.error)
        await model.selectPlate(0); XCTAssertNil(model.error)
        XCTAssertEqual(model.selection.filamentMap, [1, 2])
        let saved = await model.saveProjectVersion(); XCTAssertTrue(saved)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await reopened.start(); XCTAssertNil(reopened.error)
        await reopened.selectPlate(1); XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.selection.filamentMap, [2, 1])
        XCTAssertEqual(reopened.routingState.plateOverrides, secondOverrides)
    }
    func testAttachedObjectPartRangeEditorsFollowGlobalChangeAndUndoRedo() async throws {
        let (model, _) = try await sample("scope-inheritance")
        try await h2c(model)
        var object = try XCTUnwrap(model.objects.first)
        await model.addLayerRange(object); XCTAssertNil(model.error)
        object = try XCTUnwrap(model.objects.first { $0.id == object.id })
        let part = try XCTUnwrap(object.volumes.first { $0.kind == .part })
        let range = try XCTUnwrap(object.layerRanges.first)
        let sessions = [model.scopedSettingsSession(for: .init(object: object, volume: nil)),
                        model.scopedSettingsSession(for: .init(object: object, volume: part)),
                        model.scopedSettingsSession(for: .init(object: object, volume: nil, range: range))]
        let before = try XCTUnwrap(model.effectiveSettings["wall_loops"])
        let replacement = before == "7" ? "8" : "7"
        let updated = await model.updateSettings(["wall_loops": replacement])
        XCTAssertTrue(updated.didCommit); XCTAssertNil(model.error)
        for session in sessions {
            XCTAssertEqual(session.draft.value(for: "wall_loops"), replacement)
            XCTAssertFalse(session.draft.hasChanges)
        }
        await model.undo(); XCTAssertNil(model.error)
        for session in sessions { XCTAssertEqual(session.draft.value(for: "wall_loops"), before) }
        await model.redo(); XCTAssertNil(model.error)
        for session in sessions { XCTAssertEqual(session.draft.value(for: "wall_loops"), replacement) }
        // Read retained sessions directly; reopening the editor would mask a missed refresh.
        XCTAssertNil(model.objects.first?.ownSettings["wall_loops"])
    }
    func testAttachedCleanEditorsFollowPrinterProfileTopologyChange() async throws {
        let (model, _) = try await sample("profile-topology")
        let single = await model.selectProfiles(singleNozzle(keepingFilamentsOf: model))
        XCTAssertTrue(single); XCTAssertNil(model.error)
        XCTAssertEqual(model.effectiveSettings["outer_wall_speed"]?.split(separator: ",").count, 1)
        let object = try XCTUnwrap(model.objects.first)
        let part = try XCTUnwrap(object.volumes.first { $0.kind == .part })
        let sessions = [model.scopedSettingsSession(for: .init(object: object, volume: nil)),
                        model.scopedSettingsSession(for: .init(object: object, volume: part))]
        let before = sessions.map { $0.draft.value(for: "outer_wall_speed") }
        try await h2c(model)
        let expected = try XCTUnwrap(model.effectiveSettings["outer_wall_speed"])
        XCTAssertEqual(expected.split(separator: ",").count, 2)
        for session in sessions { XCTAssertEqual(session.draft.value(for: "outer_wall_speed"), expected) }
        XCTAssertNotEqual(before, sessions.map { $0.draft.value(for: "outer_wall_speed") })
        await model.undo(); XCTAssertNil(model.error)
        for (index, session) in sessions.enumerated() { XCTAssertEqual(session.draft.value(for: "outer_wall_speed"), before[index]) }
        await model.redo(); XCTAssertNil(model.error)
        for session in sessions { XCTAssertEqual(session.draft.value(for: "outer_wall_speed"), expected) }
    }
    func testPendingScopedDraftSurvivesMaterialCountChangeAndUndoClearsFalseConflict() async throws {
        let (model, _) = try await sample("pending-topology")
        try await h2c(model)
        let object = try XCTUnwrap(model.objects.first)
        let session = model.scopedSettingsSession(for: .init(object: object, volume: nil))
        session.draft.setIndexedValue("bad", for: "outer_wall_speed", index: 0)
        let baseline = session.draft.baseline
        var replacement = model.selection
        replacement.filaments.append(replacement.filaments[0])
        replacement.filamentMap.append(1); replacement.filamentVolumeMap.append(0)
        let changed = await model.selectProfiles(replacement)
        XCTAssertTrue(changed); XCTAssertNil(model.error)
        XCTAssertEqual(session.draft.indexedEdits["outer_wall_speed"]?[0], "bad")
        XCTAssertNotNil(session.draft.contextIssue)
        XCTAssertFalse(model.canSlice)
        let saved = await model.saveProjectVersion(); XCTAssertFalse(saved)
        await model.undo(); XCTAssertNil(model.error)
        XCTAssertEqual(session.draft.baseline, baseline)
        XCTAssertNil(session.draft.contextIssue, "Returning to the original inherited context clears only the stale-context problem")
        XCTAssertEqual(session.draft.indexedEdits["outer_wall_speed"]?[0], "bad", "Invalid user text must survive Undo")
        XCTAssertFalse(model.canSlice, "The invalid value still blocks slicing")
    }
    func testSTLImportDuplicateScopedSupportMoveSliceUndoAndReopenPreserveEachScope() async throws {
        let (model, root) = try await sample("import-to-package")
        let single = await model.selectProfiles(singleNozzle(keepingFilamentsOf: model))
        XCTAssertTrue(single); XCTAssertNil(model.error)
        let input = root.appendingPathComponent("Combined cube.stl")
        try StudioPackageUITestFixture.writeCube(to: input)
        await model.open(url: input); XCTAssertNil(model.error)
        let imported = try XCTUnwrap(model.objects.first)
        model.selectObject(imported.id)
        await model.duplicateSelected(); XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 2)
        let clone = try XCTUnwrap(model.objects.first { $0.id != imported.id })
        let own = await model.setObjectSettings(clone, set: ["wall_loops": "7"])
        XCTAssertTrue(own); XCTAssertNil(model.error)
        let global = await model.updateSettings(["enable_support": "1", "layer_height": "0.28"])
        XCTAssertTrue(global.didCommit); XCTAssertNil(model.error)
        XCTAssertNil(model.objects.first { $0.id == imported.id }?.ownSettings["wall_loops"])
        await model.addPlate(); XCTAssertNil(model.error)
        await model.move(clone, toPlate: 1); XCTAssertNil(model.error)
        XCTAssertTrue(model.plateLayout.plates[1].contains(objectID: clone.id))
        await model.slice(); XCTAssertNil(model.error)
        XCTAssertEqual(model.slicedPlate, 1); XCTAssertNotNil(model.preview)
        let built = await model.prepareControllerPackage(plate: 1)
        let package = try XCTUnwrap(built)
        XCTAssertNil(model.printPreparationProblem(package, plate: 1))
        let moved = try XCTUnwrap(model.objects.first { $0.id == clone.id })
        await model.move(moved, toPlate: 0); XCTAssertNil(model.error)
        XCTAssertNotNil(model.printPreparationProblem(package, plate: 1), "Move invalidates the frozen sliced plate")
        await model.undo(); XCTAssertNil(model.error)
        XCTAssertTrue(model.plateLayout.plates[1].contains(objectID: clone.id))
        XCTAssertEqual(model.objects.first { $0.id == clone.id }?.ownSettings["wall_loops"], "7")
        XCTAssertNotNil(model.printPreparationProblem(package, plate: 1), "Undo needs fresh package verification")
        let saved = await model.saveProjectVersion(); XCTAssertTrue(saved)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await reopened.start(); XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.objects.count, 2)
        XCTAssertEqual(reopened.plateLayout.count, 2)
        XCTAssertEqual(reopened.effectiveSettings["enable_support"], "1")
        XCTAssertEqual(reopened.effectiveSettings["layer_height"], "0.28")
        XCTAssertEqual(reopened.objects.filter { $0.ownSettings["wall_loops"] == "7" }.count, 1)
        XCTAssertEqual(reopened.plateLayout.plates[1].members.count, 1)
    }

}
