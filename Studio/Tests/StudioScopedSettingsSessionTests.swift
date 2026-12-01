import XCTest
@testable import Studio

@MainActor final class StudioScopedSettingsSessionTests: XCTestCase {
    private func storage() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScopedSession-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func sample(_ root: URL) async -> StudioModel {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSampleFixture()
        return model
    }

    private func twoNozzles(_ model: StudioModel) async throws {
        var profile = ProfileSelection()
        profile.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        profile.filamentMap = [1, 2]; profile.filamentVolumeMap = [0, 0]
        let applied = await model.selectProfiles(profile)
        XCTAssertTrue(applied); XCTAssertNil(model.error)
        XCTAssertTrue(model.objectSettingKeys.contains("outer_wall_speed"))
        XCTAssertEqual(model.effectiveSettings["outer_wall_speed"]?.split(separator: ",").count, 2)
    }

    func testDesktopScopeKeysAndModifierSpecificSettings() async throws {
        let root = storage(), model = await sample(root)
        let original = try XCTUnwrap(model.objects.first)
        await model.addVolume(.modifier, shape: .cube, to: original)
        XCTAssertNil(model.error)
        var object = try XCTUnwrap(model.objects.first { $0.id == original.id })
        let modifier = try XCTUnwrap(object.volumes.first { $0.kind == .modifier })
        let part = try XCTUnwrap(object.volumes.first { $0.kind == .part })
        let objectSession = model.scopedSettingsSession(for: .init(object: object, volume: nil))
        let partSession = model.scopedSettingsSession(for: .init(object: object, volume: part))
        let modifierSession = model.scopedSettingsSession(for: .init(object: object, volume: modifier))
        for session in [objectSession, partSession, modifierSession] {
            XCTAssertTrue(session.allowedKeys.contains("wall_loops"))
            XCTAssertFalse(session.allowedKeys.contains("nozzle_temperature"))
            XCTAssertFalse(session.allowedKeys.contains("printable_area"))
        }
        XCTAssertTrue(objectSession.allowedKeys.contains("layer_height"))
        XCTAssertTrue(objectSession.allowedKeys.contains("enable_support"))
        XCTAssertFalse(partSession.allowedKeys.contains("layer_height"))
        for key in ["periodic_modifier", "periodic_modifier_skip_layers", "periodic_modifier_apply_layers", "modifier_ignore_infill"] {
            XCTAssertTrue(modifierSession.allowedKeys.contains(key))
            XCTAssertFalse(objectSession.allowedKeys.contains(key)); XCTAssertFalse(partSession.allowedKeys.contains(key))
        }
        let globalPeriodic = model.effectiveSettings["periodic_modifier"]
        modifierSession.draft.setValue("1", for: "periodic_modifier")
        modifierSession.draft.setValue("2", for: "periodic_modifier_skip_layers")
        let applied = await model.updateScopedSettings(modifierSession)
        XCTAssertTrue(applied, model.error ?? "Modifier settings failed")
        object = try XCTUnwrap(model.objects.first { $0.id == original.id })
        let updated = try XCTUnwrap(object.volumes.first { $0.id == modifier.id })
        XCTAssertEqual(updated.ownSettings["periodic_modifier"], "1")
        XCTAssertEqual(updated.ownSettings["periodic_modifier_skip_layers"], "2")
        XCTAssertNil(object.ownSettings["periodic_modifier"])
        XCTAssertEqual(model.effectiveSettings["periodic_modifier"], globalPeriodic)
        await model.addLayerRange(object)
        XCTAssertNil(model.error)
        object = try XCTUnwrap(model.objects.first { $0.id == original.id })
        let range = try XCTUnwrap(object.layerRanges.first)
        let rangeSession = model.scopedSettingsSession(for: .init(object: object, volume: nil, range: range))
        XCTAssertTrue(rangeSession.allowedKeys.contains("layer_height"))
        XCTAssertTrue(rangeSession.allowedKeys.contains("wall_loops"))
        XCTAssertFalse(rangeSession.allowedKeys.contains("enable_support"))
        XCTAssertFalse(rangeSession.allowedKeys.contains("periodic_modifier"))
    }

    func testScalarOverrideIsScopedAndResetUndoReopens() async throws {
        let root = storage(), model = await sample(root)
        await model.duplicateSelected()
        XCTAssertNil(model.error); XCTAssertGreaterThanOrEqual(model.objects.count, 2)
        let first = model.objects[0], other = model.objects[1]
        let global = model.effectiveSettings["wall_loops"]
        let session = model.scopedSettingsSession(for: .init(object: first, volume: nil))
        session.draft.setValue("7", for: "wall_loops")
        let updated = await model.updateScopedSettings(session)
        XCTAssertTrue(updated); XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.first { $0.id == first.id }?.ownSettings["wall_loops"], "7")
        XCTAssertEqual(model.objects.first { $0.id == other.id }?.ownSettings["wall_loops"], other.ownSettings["wall_loops"])
        XCTAssertEqual(model.effectiveSettings["wall_loops"], global)
        await model.resetScopedSettings(session, items: [(key: "wall_loops", index: nil)])
        XCTAssertNil(model.objects.first { $0.id == first.id }?.ownSettings["wall_loops"])
        await model.undo(); XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.first { $0.id == first.id }?.ownSettings["wall_loops"], "7")
        let saved = await model.saveProjectVersion(); XCTAssertTrue(saved)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await reopened.start(); XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.objects.first { $0.name == first.name }?.ownSettings["wall_loops"], "7")
    }

    /// Owner, 13 Nov 2026: "i want to be able to select multiple objects and adjust their settings".
    func testOneEditReachesEverySelectedObjectAsOneUndoStep() async throws {
        let root = storage(), model = await sample(root)
        await model.duplicateSelected(); XCTAssertNil(model.error)
        await model.duplicateSelected(); XCTAssertNil(model.error)
        XCTAssertGreaterThanOrEqual(model.objects.count, 3)
        let first = model.objects[0], second = model.objects[1], third = model.objects[2]
        func own(_ object: StudioObject, _ key: String) -> String? { model.objects.first { $0.id == object.id }?.ownSettings[key] }
        // The second object already has its own value: the shared edit replaces it.
        let single = model.scopedSettingsSession(for: .init(object: second, volume: nil))
        single.draft.setValue("5", for: "wall_loops")
        let alone = await model.updateScopedSettings(single)
        XCTAssertTrue(alone); XCTAssertEqual(own(second, "wall_loops"), "5"); XCTAssertNil(own(first, "wall_loops"))

        let target = StudioOwnSettingsTarget(object: first, volume: nil, others: [try XCTUnwrap(model.objects.first { $0.id == second.id })])
        XCTAssertNotEqual(target.id, StudioOwnSettingsTarget(object: first, volume: nil).id, "A shared edit keeps its own draft")
        let session = model.scopedSettingsSession(for: target)
        XCTAssertTrue(model.scopedSettingIsOverridden("wall_loops", index: nil, session: session), "Marked when any of them has its own value")
        session.draft.setValue("7", for: "wall_loops")
        let updated = await model.updateScopedSettings(session)
        XCTAssertTrue(updated); XCTAssertNil(model.error)
        XCTAssertEqual(own(first, "wall_loops"), "7"); XCTAssertEqual(own(second, "wall_loops"), "7")
        XCTAssertNil(own(third, "wall_loops"), "An object that is not selected keeps following Global")
        // One undo step for all of them.
        await model.undo(); XCTAssertNil(model.error)
        XCTAssertNil(own(first, "wall_loops")); XCTAssertEqual(own(second, "wall_loops"), "5")
        await model.redo(); XCTAssertNil(model.error)
        XCTAssertEqual(own(first, "wall_loops"), "7"); XCTAssertEqual(own(second, "wall_loops"), "7")
        // Reset puts every selected object back on Global, also as one step.
        await model.resetScopedSettings(session, items: [(key: "wall_loops", index: nil)])
        XCTAssertNil(model.error)
        XCTAssertNil(own(first, "wall_loops")); XCTAssertNil(own(second, "wall_loops"))
        await model.undo(); XCTAssertNil(model.error)
        XCTAssertEqual(own(first, "wall_loops"), "7"); XCTAssertEqual(own(second, "wall_loops"), "7")
        // A deleted object ends the shared edit instead of applying to the rest unseen.
        await model.delete(try XCTUnwrap(model.objects.first { $0.id == second.id })); XCTAssertNil(model.error)
        XCTAssertNil(model.liveScopedTarget(session))
    }

    func testInvalidNozzleDraftSurvivesSelectionAndBlocksSaveAndSlice() async throws {
        let root = storage(), model = await sample(root)
        try await twoNozzles(model)
        await model.duplicateSelected()
        let first = model.objects[0], second = model.objects[1]
        let session = model.scopedSettingsSession(for: .init(object: first, volume: nil))
        session.draft.setIndexedValue("bad", for: "outer_wall_speed", index: 0)
        model.selectObject(second.id)
        let again = model.scopedSettingsSession(for: .init(object: first, volume: nil))
        XCTAssertTrue(session === again)
        XCTAssertEqual(again.draft.indexedEdits["outer_wall_speed"]?[0], "bad")
        XCTAssertFalse(model.canSlice); XCTAssertNotNil(model.ownSettingsBlockMessage)
        let saved = await model.saveProjectVersion()
        XCTAssertFalse(saved)
        XCTAssertEqual(again.draft.indexedEdits["outer_wall_speed"]?[0], "bad")
    }

    func testNewerDraftSurvivesAcknowledgement() async throws {
        let root = storage()
        var session: StudioScopedSettingsSession?
        var inject = false
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if inject, request["command"] as? String == "model_settings" {
                inject = false; session?.draft.setValue("8", for: "wall_loops")
            }
            return response
        })
        await model.start(); await model.openSampleFixture()
        let object = try XCTUnwrap(model.objects.first)
        session = model.scopedSettingsSession(for: .init(object: object, volume: nil))
        let draft = try XCTUnwrap(session).draft
        draft.setValue("7", for: "wall_loops"); inject = true
        let applied = await model.updateScopedSettings(try XCTUnwrap(session))
        XCTAssertTrue(applied); XCTAssertEqual(model.objects.first?.ownSettings["wall_loops"], "7")
        XCTAssertTrue(draft.hasChanges); XCTAssertEqual(draft.value(for: "wall_loops"), "8")
        let flushed = await model.applyPendingOwnSettings()
        XCTAssertTrue(flushed); XCTAssertEqual(model.objects.first?.ownSettings["wall_loops"], "8")
    }

    func testNullableNozzleOverridePreservesInheritedOtherNozzleAcrossRestart() async throws {
        let root = storage(), model = await sample(root)
        try await twoNozzles(model)
        let object = try XCTUnwrap(model.objects.first)
        let session = model.scopedSettingsSession(for: .init(object: object, volume: nil))
        let baseline = try XCTUnwrap(session.draft.baseline["outer_wall_speed"])
        let other = try XCTUnwrap(baseline.split(separator: ",").last).description
        session.draft.setIndexedValue("100", for: "outer_wall_speed", index: 0)
        let applied = await model.updateScopedSettings(session)
        XCTAssertTrue(applied, model.error ?? "Scoped vector was rejected")
        XCTAssertEqual(model.objects.first?.ownSettings["outer_wall_speed"], "100,nil")
        XCTAssertEqual(try model.scopedSettingsValues(session).effective["outer_wall_speed"], "100," + other)
        let saved = await model.saveProjectVersion(); XCTAssertTrue(saved)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await reopened.start(); XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.objects.first?.ownSettings["outer_wall_speed"], "100,nil")
    }

    func testStaleSameKeyContextRefusesDraft() async throws {
        let root = storage(), model = await sample(root)
        let object = try XCTUnwrap(model.objects.first)
        let session = model.scopedSettingsSession(for: .init(object: object, volume: nil))
        session.draft.setValue("7", for: "wall_loops")
        let changed = await model.setObjectSettings(object, set: ["wall_loops": "4"])
        XCTAssertTrue(changed)
        let accepted = await model.updateScopedSettings(session)
        XCTAssertFalse(accepted)
        XCTAssertEqual(model.objects.first?.ownSettings["wall_loops"], "4")
        XCTAssertTrue(session.draft.hasChanges)
        XCTAssertNotNil(model.error)
    }
}
