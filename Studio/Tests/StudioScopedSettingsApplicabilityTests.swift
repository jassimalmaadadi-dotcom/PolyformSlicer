import XCTest
@testable import Studio

final class StudioScopedSettingsPlacementTests: XCTestCase {
    func testOnlyModifierPlacesAllFourKeysUnderOthersInDesktopOrder() throws {
        let layout = try XCTUnwrap(StudioDesktopSettingsLayout.bundled)
        let keys = Set(layout.pages.flatMap(\.groups).flatMap(\.rows).flatMap(\.options).map(\.key))
        let ordinary = layout.pages(scope: .process, availableKeys: keys, nozzleCount: 1, printerModel: "")
        XCTAssertTrue(ordinary.flatMap(\.groups).flatMap(\.rows).flatMap(\.options)
            .allSatisfy { !StudioDesktopSettingsLayout.modifierKeys.contains($0.key) })
        let modifier = layout.pages(scope: .process, availableKeys: keys, nozzleCount: 1, printerModel: "", isModifier: true)
        let others = try XCTUnwrap(modifier.first { $0.title == "Others" && !$0.fallback })
        let cycle = try XCTUnwrap(others.groups.last)
        XCTAssertEqual(cycle.title, "Modifier cycle")
        XCTAssertEqual(cycle.rows.flatMap(\.options).map(\.key), StudioDesktopSettingsLayout.modifierKeys)
        XCTAssertTrue(cycle.rows.allSatisfy { !$0.fallback })
        for key in StudioDesktopSettingsLayout.modifierKeys {
            XCTAssertEqual(modifier.flatMap(\.groups).flatMap(\.rows).flatMap(\.options).filter { $0.key == key }.count, 1)
        }
    }

    func testPeriodicVisibilityAndSearchRetainScopeApplicability() {
        let keys = StudioDesktopSettingsLayout.modifierKeys
        func visible(_ enabled: String, modifier: Bool = true, searching: Bool = false) -> [String] {
            keys.filter { StudioDesktopSettingsLayout.modifierOptionVisible($0, isModifier: modifier, periodic: enabled, searching: searching) }
        }
        XCTAssertEqual(visible("0"), ["periodic_modifier", "modifier_ignore_infill"])
        XCTAssertEqual(visible("1"), keys)
        XCTAssertEqual(visible("0"), ["periodic_modifier", "modifier_ignore_infill"], "Turning it off hides the dependent controls again")
        XCTAssertEqual(visible("0", searching: true), keys, "Search/Show can reach a retained invalid draft while periodic mode is off")
        XCTAssertTrue(visible("1", modifier: false, searching: true).isEmpty, "Search cannot expose modifier options on another scope")
    }

    @MainActor func testPeriodicValueInvalidatesActualPanelGroupAndTabCacheKeys() {
        let definitions = StudioSettingsPanelCache.DefinitionsKey(address: 0, count: 4, first: nil, last: nil, baseline: 1, scope: "modifier")
        let pages = StudioSettingsPanelCache.PagesKey(definitions: definitions, printer: "", printerModel: "", flavor: "", searching: false)
        let off = StudioSettingsPanelCache.GroupsKey(pages: pages, search: "", category: "process.others", advanced: false, silent: "", chamber: "", periodic: "0")
        let on = StudioSettingsPanelCache.GroupsKey(pages: pages, search: "", category: "process.others", advanced: false, silent: "", chamber: "", periodic: "1")
        let cache = StudioSettingsPanelCache()
        var computations = 0
        _ = cache.groups(for: off) { computations += 1; return ([], []) }
        _ = cache.groups(for: on) { computations += 1; return ([], []) }
        _ = cache.groups(for: off) { computations += 1; return ([], []) }
        XCTAssertEqual(computations, 2, "The on/off states cannot reuse one cached row set")
        XCTAssertNotEqual(StudioSettingsPanelCache.TabsKey(pages: pages, advanced: false, silent: "", chamber: "", periodic: "0"),
                          StudioSettingsPanelCache.TabsKey(pages: pages, advanced: false, silent: "", chamber: "", periodic: "1"))
    }
}

@MainActor final class StudioScopedRangeResetTests: XCTestCase {
    func testMandatoryRangeHeightResetsToObjectParentAndSurvivesUndoRedoReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScopedRange-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube)
        let object = try XCTUnwrap(model.objects.first), global = model.effectiveSettings["layer_height"]
        let parentUpdated = await model.setObjectSettings(object, set: ["layer_height": "0.16"])
        XCTAssertTrue(parentUpdated)
        await model.addLayerRange(try XCTUnwrap(model.objects.first))
        let live = try XCTUnwrap(model.objects.first), range = try XCTUnwrap(live.layerRanges.first)
        let session = model.scopedSettingsSession(for: .init(object: live, volume: nil, range: range))
        XCTAssertEqual(range.ownSettings["layer_height"], "0.16")
        XCTAssertFalse(model.scopedSettingIsOverridden("layer_height", index: nil, session: session), "A mandatory stored parent value has no reset mark")
        session.draft.setValue("0.12", for: "layer_height")
        session.draft.setValue("7", for: "wall_loops")
        let rangeUpdated = await model.updateScopedSettings(session)
        XCTAssertTrue(rangeUpdated)
        XCTAssertTrue(model.scopedSettingIsOverridden("layer_height", index: nil, session: session))
        await model.resetScopedSettings(session, items: [(key: "layer_height", index: nil)])
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.first?.layerRanges.first?.ownSettings["layer_height"], "0.16")
        XCTAssertEqual(model.objects.first?.layerRanges.first?.ownSettings["wall_loops"], "7")
        XCTAssertEqual(model.effectiveSettings["layer_height"], global)
        XCTAssertFalse(model.scopedSettingIsOverridden("layer_height", index: nil, session: session))
        await model.undo()
        XCTAssertEqual(model.objects.first?.layerRanges.first?.ownSettings["layer_height"], "0.12")
        await model.redo()
        XCTAssertEqual(model.objects.first?.layerRanges.first?.ownSettings["layer_height"], "0.16")
        let saved = await model.saveProjectVersion()
        XCTAssertTrue(saved)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await reopened.start(); XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.objects.first?.layerRanges.first?.ownSettings["layer_height"], "0.16")
        XCTAssertEqual(reopened.objects.first?.layerRanges.first?.ownSettings["wall_loops"], "7")
    }
}
