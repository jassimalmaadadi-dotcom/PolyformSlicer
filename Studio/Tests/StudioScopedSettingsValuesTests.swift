import XCTest
@testable import Studio

@MainActor final class StudioScopedSettingsValuesTests: XCTestCase {
    private func definition(_ key: String, nullable: Bool) -> StudioSettingDefinition {
        StudioSettingDefinition(key: key, type: "floats", label: key, category: "Speed", description: "", unit: "mm/s",
                                minimum: 0, maximum: 1000, mode: "simple", enumChoices: [], readonly: false,
                                nullable: nullable, multiline: false, aliases: [], presetScopes: ["process"])
    }

    func testLayeredInheritanceAndSparseIndexedWrite() throws {
        let definitions = [definition("speed", nullable: true)]
        let result = try StudioScopedSettingsValues.resolve(global: ["speed": "10,20", "wall_loops": "2"],
            object: ["speed": "15,nil", "wall_loops": "3"], own: ["speed": "nil,25"], definitions: definitions)
        XCTAssertEqual(result.inherited["speed"], "15,20")
        XCTAssertEqual(result.effective["speed"], "15,25")
        XCTAssertEqual(result.effective["wall_loops"], "3")
        XCTAssertEqual(result.overrideKeys, ["speed"])
        let serialized = try StudioScopedSettingsValues.serialize(resolved: result.effective, inherited: result.inherited,
            own: ["speed": "nil,25"], changedValues: ["speed": "18,25"], indexedEdits: ["speed": [0: "18"]], definitions: definitions)
        XCTAssertEqual(serialized["speed"], "18,25")
        let newOverride = try StudioScopedSettingsValues.serialize(resolved: result.effective, inherited: result.inherited,
            own: [:], changedValues: ["speed": "18,25"], indexedEdits: ["speed": [0: "18"]], definitions: definitions)
        XCTAssertEqual(newOverride["speed"], "18,nil")
    }

    func testNonnullableStoresFullResolvedVectorAndRejectsMalformedOrStale() throws {
        let definitions = [definition("speed", nullable: false)]
        let resolved = try StudioScopedSettingsValues.resolve(global: ["speed": "10,20"], object: [:], own: [:], definitions: definitions)
        let written = try StudioScopedSettingsValues.serialize(resolved: resolved.effective, inherited: resolved.inherited,
            own: [:], changedValues: ["speed": "11,20"], indexedEdits: ["speed": [0: "11"]], definitions: definitions)
        XCTAssertEqual(written["speed"], "11,20")
        XCTAssertThrowsError(try StudioScopedSettingsValues.serialize(resolved: resolved.effective, inherited: resolved.inherited,
            own: [:], changedValues: ["speed": "11,21"], indexedEdits: ["speed": [0: "11"]], definitions: definitions))
        XCTAssertThrowsError(try StudioScopedSettingsValues.serialize(resolved: resolved.effective, inherited: resolved.inherited,
            own: [:], changedValues: ["speed": "11"], indexedEdits: ["speed": [0: "11"]], definitions: definitions))
        XCTAssertThrowsError(try StudioScopedSettingsValues.resolve(global: ["speed": "10,20"], object: [:],
            own: ["speed": "nil"], definitions: [definition("speed", nullable: true)]))
    }

    func testRealCoreNullableVectorRetainsUntouchedNozzle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScopedCore-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSampleFixture()
        var profile = ProfileSelection()
        profile.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        profile.filamentMap = [1, 2]; profile.filamentVolumeMap = [0, 0]
        let selected = await model.selectProfiles(profile)
        XCTAssertTrue(selected); XCTAssertNil(model.error)
        let definition = try XCTUnwrap(model.settingDefinitions.first { $0.key == "outer_wall_speed" })
        XCTAssertTrue(definition.nullable)
        XCTAssertTrue(model.objectSettingKeys.contains(definition.key))
        let global = try XCTUnwrap(model.effectiveSettings[definition.key])
        XCTAssertEqual(global.split(separator: ",").count, 2)
        let object = try XCTUnwrap(model.objects.first)
        let applied = await model.setObjectSettings(object, set: [definition.key: "100,nil"])
        XCTAssertTrue(applied, model.error ?? "Native scoped setting was rejected")
        let stored = try XCTUnwrap(model.objects.first?.ownSettings[definition.key])
        XCTAssertEqual(stored, "100,nil")
        let resolved = try StudioScopedSettingsValues.resolve(global: model.effectiveSettings, object: [:],
            own: [definition.key: stored], definitions: [definition])
        let expected = global.split(separator: ",").map(String.init)
        XCTAssertEqual(resolved.effective[definition.key], "100," + expected[1])
        await model.undo(); XCTAssertNil(model.error)
        XCTAssertNil(model.objects.first?.ownSettings[definition.key])
        await model.redo(); XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.first?.ownSettings[definition.key], "100,nil")
    }
}
