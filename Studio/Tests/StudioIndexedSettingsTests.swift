import XCTest
import Foundation
import Combine
@testable import Studio

final class StudioIndexedSettingsTests: XCTestCase {
    func testIndexedProjectionRequiresUnambiguousNonMaterialScalarArray() throws {
        let source = definition("motion", type: "floats", minimum: 0, maximum: 250, nullable: true)
        let cell = try XCTUnwrap(source.indexedElementDefinition(at: 1))
        XCTAssertEqual(cell.type, "float")
        XCTAssertEqual(cell.elementEditingIndex, 1)
        XCTAssertEqual(cell.minimum, source.minimum)
        XCTAssertEqual(cell.maximum, source.maximum)
        XCTAssertEqual(cell.unit, source.unit)
        XCTAssertEqual(cell.presetScopes, source.presetScopes)
        XCTAssertEqual(cell.nullable, source.nullable)
        XCTAssertEqual(cell.fullLabel, source.fullLabel)
        XCTAssertNil(cell.indexedElementDefinition(at: 0))
        XCTAssertNil(source.elementEditingIndex)
        XCTAssertNil(source.indexedElementDefinition(at: -1))
        for type in ["strings", "points", "ints_groups", "points_groups", "float"] {
            XCTAssertNil(definition("unsupported", type: type).indexedElementDefinition(at: 0), type)
        }
        XCTAssertNil(definition("material", type: "floats", perMaterial: true).indexedElementDefinition(at: 0))
        XCTAssertNil(definition("ambiguous", type: "enums", choices: [.init(value: "x,y", label: "Ambiguous")]).indexedElementDefinition(at: 0))
        XCTAssertEqual(try JSONDecoder().decode(StudioSettingDefinition.self, from: JSONEncoder().encode(cell)), cell)
    }

    @MainActor
    func testIndexedRawDecimalCommaNormalizesEditedCellsAndPreservesSiblings() {
        let draft = StudioSettingsDraft()
        draft.begin(values: ["motion": " 12.5000 ,9.2500", "toggle": "nil,0", "mode": "nil,Normal", "ratio": "10%,0.2500"], definitions: [
            definition("motion", type: "floats", minimum: 0, maximum: 250),
            definition("toggle", type: "bools", nullable: true),
            definition("mode", type: "enums", nullable: true, choices: [.init(value: "Normal", label: "Normal"), .init(value: "Spiral", label: "Spiral")]),
            definition("ratio", type: "floats_or_percents", minimum: 0, maximum: 200)
        ])
        draft.setIndexedValue("8,75", for: "motion", index: 1)
        draft.setIndexedValue("TRUE", for: "toggle", index: 1)
        draft.setIndexedValue("Spiral", for: "mode", index: 1)
        draft.setIndexedValue("25,5%", for: "ratio", index: 0)
        XCTAssertEqual(draft.indexedValue(for: "motion", index: 1), "8,75")
        XCTAssertEqual(draft.indexedValue(for: "motion", index: 0), " 12.5000 ")
        XCTAssertEqual(draft.changedValues["motion"], " 12.5000 ,8.75")
        XCTAssertEqual(draft.changedValues["toggle"], "nil,1")
        XCTAssertEqual(draft.changedValues["mode"], "nil,Spiral")
        XCTAssertEqual(draft.changedValues["ratio"], "25.5%,0.2500")
        XCTAssertTrue(draft.errors.isEmpty)
        XCTAssertTrue(draft.materialEdits.isEmpty)
        XCTAssertFalse(draft.isIndexedChanged(for: "motion", index: 0))
        XCTAssertTrue(draft.isIndexedChanged(for: "motion", index: 1))
    }

    @MainActor
    func testInvalidIndexedTextRemainsRawAndCannotChangeVectorCardinality() {
        let draft = StudioSettingsDraft()
        draft.begin(values: ["motion": "12.5000,9.2500"], definitions: [definition("motion", type: "floats", minimum: 0, maximum: 250)])
        draft.setIndexedValue("10", for: "motion", index: 0)
        for raw in ["0,8,7", "nan", "inf", "", "251", "-1"] {
            draft.setIndexedValue(raw, for: "motion", index: 1)
            XCTAssertEqual(draft.indexedValue(for: "motion", index: 1), raw)
            XCTAssertEqual(draft.indexedValue(for: "motion", index: 0), "10")
            XCTAssertTrue(draft.errors["motion"]?.hasPrefix("Entry 2:") == true, raw)
            XCTAssertEqual(draft.firstInvalidIndexedIndex(for: "motion"), 1)
            XCTAssertEqual(draft.changedValues["motion"], "__invalid_indexed_draft__")
        }
        draft.setIndexedValue("8,75", for: "motion", index: 1)
        XCTAssertEqual(draft.changedValues["motion"], "10,8.75")
        XCTAssertNil(draft.firstInvalidIndexedIndex(for: "motion"))

        draft.accept(values: ["mode": "Normal,Spiral"])
        draft.begin(values: draft.values, definitions: [definition("mode", type: "enums")])
        for raw in ["", " ", "Normal,Spiral"] {
            draft.setIndexedValue(raw, for: "mode", index: 0)
            XCTAssertNotNil(draft.errors["mode"], "An enum with no advertised choices must still occupy one nonempty token.")
            XCTAssertEqual(draft.changedValues["mode"], "__invalid_indexed_draft__")
        }
    }

    @MainActor
    func testMalformedShapeAndOutOfRangeIndexBlockComposition() {
        let draft = StudioSettingsDraft()
        let definitions = [definition("motion", type: "floats")]
        for raw in ["1,,2", ",2", "1,", "1, ", ""] {
            draft.begin(values: ["motion": raw], definitions: definitions)
            XCTAssertNotNil(draft.indexedEditingIssue(for: "motion", index: 0), raw)
            draft.setIndexedValue("3", for: "motion", index: 0)
            XCTAssertNotNil(draft.errors["motion"], raw)
            XCTAssertEqual(draft.changedValues["motion"], "__invalid_indexed_draft__")
            draft.discardChanges()
        }
        draft.begin(values: ["motion": "1,2"], definitions: definitions)
        for index in [-1, 2] {
            draft.setIndexedValue("3", for: "motion", index: index)
            XCTAssertNotNil(draft.indexedEditingIssue(for: "motion", index: index))
            XCTAssertNotNil(draft.errors["motion"])
            XCTAssertEqual(draft.changedValues["motion"], "__invalid_indexed_draft__")
            draft.resetIndexed(for: "motion", index: index)
        }
        draft.setValue("1,2,3", for: "motion")
        draft.setIndexedValue("4", for: "motion", index: 1)
        XCTAssertNotNil(draft.indexedEditingIssue(for: "motion"))
        XCTAssertEqual(draft.changedValues["motion"], "__invalid_indexed_draft__")
    }

    @MainActor
    func testIndexedContextChangesBlockPendingEditsUntilDiscard() {
        let draft = StudioSettingsDraft()
        let definitions = [definition("motion", type: "floats")]
        let original = ["motion": "10,20", "nozzle_diameter": "0.4,0.4"]
        draft.begin(values: original, definitions: definitions)
        draft.setIndexedValue("12,5", for: "motion", index: 0)
        draft.begin(values: original, definitions: definitions)
        XCTAssertNil(draft.contextIssue)
        var changed = original
        changed["nozzle_diameter"] = "0.4,0.6"
        draft.begin(values: changed, definitions: definitions)
        XCTAssertNotNil(draft.contextIssue)
        XCTAssertEqual(draft.indexedValue(for: "motion", index: 0), "12,5")
        XCTAssertEqual(draft.changedValues["motion"], "__invalid_indexed_draft__")
        draft.discardChanges()
        XCTAssertFalse(draft.hasChanges)
        XCTAssertEqual(draft.values, changed)
        draft.setIndexedValue("12", for: "motion", index: 0)
        changed["motion"] = "30,40"
        draft.begin(values: changed, definitions: definitions)
        XCTAssertNotNil(draft.contextIssue, "An externally changed vector must not lose its newer sibling values.")
        draft.discardChanges()
        XCTAssertEqual(draft.indexedValue(for: "motion", index: 1), "40")
    }

    @MainActor
    func testIndexedResetAcceptAndWholeVectorEditClearOnlyIntendedRawState() {
        let draft = StudioSettingsDraft()
        draft.begin(values: ["motion": "10.00,20.00", "material": "0.98,1.02"], definitions: [
            definition("motion", type: "floats"), definition("material", type: "floats", perMaterial: true)
        ], materialCount: 2)
        draft.setIndexedValue("11", for: "motion", index: 0)
        draft.setIndexedValue("22", for: "motion", index: 1)
        draft.setMaterialValue("0,95", for: "material", index: 0)
        draft.resetIndexed(for: "motion", index: 0)
        XCTAssertEqual(draft.changedValues["motion"], "10.00,22")
        XCTAssertEqual(draft.changedValues["material"], "0.95,1.02")
        draft.setValue("12,24", for: "motion")
        XCTAssertNil(draft.indexedEdits["motion"])
        XCTAssertEqual(draft.changedValues["motion"], "12,24")
        draft.setIndexedValue("25", for: "motion", index: 1)
        draft.reset(key: "motion")
        XCTAssertNil(draft.indexedEdits["motion"])
        XCTAssertNil(draft.changedValues["motion"])
        XCTAssertNotNil(draft.materialEdits["material"])
        draft.accept(values: ["motion": "15,25", "material": "0.95,1.02"])
        XCTAssertFalse(draft.hasChanges)
        XCTAssertTrue(draft.indexedEdits.isEmpty)
        XCTAssertTrue(draft.materialEdits.isEmpty)
    }

    @MainActor
    func testProtectedIndexedDefinitionCannotProduceAnApplicableVector() {
        let draft = StudioSettingsDraft()
        draft.begin(values: ["nozzle_diameter": "0.4,0.4", "locked": "1,2"], definitions: [
            definition("nozzle_diameter", type: "floats"), definition("locked", type: "ints", readonly: true)
        ])
        for key in ["nozzle_diameter", "locked"] {
            draft.setIndexedValue("0.6", for: key, index: 1)
            XCTAssertNotNil(draft.readOnlyReason(for: key))
            XCTAssertNotNil(draft.errors[key])
            XCTAssertEqual(draft.changedValues[key], "__invalid_indexed_draft__")
        }
    }

    @MainActor
    func testCleanMaterialCountRefreshAllowsRealCommitAndUndoWhilePendingChangeStillRefuses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioCountDraft/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.openSampleFixture()
        XCTAssertNil(model.error, model.error ?? "")
        let original = model.effectiveSettings
        let count = model.selection.filaments.count
        XCTAssertGreaterThan(count, 0)
        let initial = try XCTUnwrap(original["layer_height"])
        XCTAssertEqual(Double(initial), 0.2, "The sealed sample must start at 0.2 mm")
        let replacement = "0.24"
        let draft = StudioSettingsDraft()
        draft.begin(values: original, definitions: model.settingDefinitions, materialCount: count + 1)
        draft.begin(values: original, definitions: model.settingDefinitions, materialCount: count)
        draft.setValue(replacement, for: "layer_height")
        let result = await model.updateSettings(draft)
        XCTAssertTrue(result.didCommit, "A clean count refresh must admit the actual native settings commit")
        XCTAssertEqual(model.effectiveSettings["layer_height"], replacement)
        XCTAssertTrue(model.canUndo)
        await model.undo()
        XCTAssertEqual(model.effectiveSettings["layer_height"], initial)
        XCTAssertTrue(model.canRedo)
        await model.redo()
        XCTAssertEqual(model.effectiveSettings["layer_height"], replacement)
        XCTAssertTrue(model.canUndo)
        await model.undo()
        XCTAssertEqual(model.effectiveSettings["layer_height"], initial)
        let stale = StudioSettingsDraft()
        stale.begin(values: model.effectiveSettings, definitions: model.settingDefinitions, materialCount: count)
        stale.setValue(replacement, for: "layer_height")
        let submission = try XCTUnwrap(stale.prepareSubmission())
        stale.begin(values: model.effectiveSettings, definitions: model.settingDefinitions, materialCount: count + 1)
        XCTAssertNotNil(stale.contextIssue, "A material count change after editing must remain protected")
        XCTAssertNil(stale.prepareSubmission(), "A context-conflicted draft cannot prepare a new submission")
        XCTAssertFalse(stale.canApply(submission, values: model.effectiveSettings, materialCount: count + 1),
                       "A submission captured before a count change cannot be applied")
        let rejected = await model.updateSettings(stale)
        XCTAssertFalse(rejected.didCommit)
        XCTAssertEqual(model.effectiveSettings["layer_height"], initial, "A stale edit must not reach the native model")
    }

    @MainActor
    func testIndexedBatchRejectsInvalidOrProtectedCellAndCommitsWithOneUndo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioIndexedSettingsTests/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var configReads = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "config" { configReads += 1 }
            return response
        })
        await model.start()
        await model.openSampleFixture()
        XCTAssertNil(model.error, model.error ?? "")
        let selection = ProfileSelection(printer: "Bambu Lab H2C 0.4 nozzle", process: "0.20mm Standard @BBL H2C",
                                         filaments: ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"], filamentMap: [1, 2], filamentVolumeMap: [0, 0])
        let selected = await model.selectProfiles(selection)
        XCTAssertTrue(selected, model.error ?? "")
        let original = model.effectiveSettings
        let draft = StudioSettingsDraft()
        draft.begin(values: original, definitions: model.settingDefinitions, materialCount: 2)
        XCTAssertNil(draft.indexedEditingIssue(for: "min_layer_height", index: 1))
        draft.setValue("0.16", for: "layer_height")
        draft.setIndexedValue("0,2,3", for: "min_layer_height", index: 1)
        var result = await model.updateSettings(draft.changedValues)
        XCTAssertFalse(result.didCommit)
        XCTAssertEqual(model.effectiveSettings, original, "Invalid indexed text must reject the scalar and vector together.")
        draft.reset(key: "min_layer_height")
        draft.setIndexedValue("0.6", for: "nozzle_diameter", index: 0)
        result = await model.updateSettings(draft.changedValues)
        XCTAssertFalse(result.didCommit)
        XCTAssertEqual(model.effectiveSettings, original, "A protected indexed cell must reject the entire batch.")
        draft.reset(key: "nozzle_diameter")
        draft.setIndexedValue("0,06", for: "min_layer_height", index: 1)
        XCTAssertTrue(draft.errors.isEmpty)
        var publications = 0
        let observation = model.$effectiveSettings.dropFirst().sink { incoming in
            publications += 1
            draft.begin(values: incoming, definitions: model.settingDefinitions, materialCount: 2)
            XCTAssertNil(draft.contextIssue, "A saved indexed vector must never replace its rows with a transient warning.")
            XCTAssertFalse(draft.hasChanges, "The submitted draft is acknowledged before effective settings are published.")
        }
        let readsBeforeCommit = configReads
        result = await model.updateSettings(draft)
        observation.cancel()
        XCTAssertEqual(publications, 1, "Unchanged authoritative reload must not republish the accepted batch.")
        XCTAssertEqual(configReads, readsBeforeCommit + 1, "The authoritative native reload must still run.")
        XCTAssertEqual(result, .committed(recoverySaved: true, warning: nil))
        let before = try XCTUnwrap(original["min_layer_height"]).split(separator: ",", omittingEmptySubsequences: false)
        let after = try XCTUnwrap(model.effectiveSettings["min_layer_height"]).split(separator: ",", omittingEmptySubsequences: false)
        XCTAssertEqual(after.count, before.count)
        XCTAssertEqual(after[0], before[0])
        XCTAssertEqual(after[1], "0.06")
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.16")
        await model.undo()
        XCTAssertEqual(model.effectiveSettings, original)
    }

    @MainActor
    func testAcknowledgementPrecedesSidebarRefreshAndKeepsNewerCells() throws {
        let draft = StudioSettingsDraft()
        let definitions = [definition("motion", type: "floats"), definition("other", type: "floats"),
                           definition("material", type: "floats", perMaterial: true)]
        let original = ["motion": "50,40", "other": "1,2", "material": "0.98,1.02"]
        draft.begin(values: original, definitions: definitions, materialCount: 2)
        draft.setIndexedValue("60", for: "motion", index: 0)
        draft.setMaterialValue("0,95", for: "material", index: 0)
        let submission = try XCTUnwrap(draft.prepareSubmission())
        // These edits occur while the submitted native command is awaiting a response.
        draft.setIndexedValue("70", for: "motion", index: 0)
        draft.setIndexedValue("45", for: "motion", index: 1)
        draft.setIndexedValue("3", for: "other", index: 1)
        draft.setMaterialValue("0,96", for: "material", index: 0)
        draft.setMaterialValue("1,03", for: "material", index: 1)
        let accepted = original.merging(submission.changedValues, uniquingKeysWith: { _, new in new })
        draft.acknowledge(submission, values: accepted)
        draft.begin(values: accepted, definitions: definitions, materialCount: 2)
        XCTAssertNil(draft.contextIssue)
        XCTAssertEqual(draft.baseline, accepted)
        XCTAssertEqual(draft.changedValues, ["motion": "70,45", "other": "1,3", "material": "0.96,1.03"])
        XCTAssertEqual(draft.materialValue(for: "material", index: 0), "0,96")
        XCTAssertTrue(draft.errors.isEmpty)
    }

    @MainActor
    func testAcknowledgementPreservesRevertedCellsAndNewWholeVector() throws {
        let draft = StudioSettingsDraft()
        let definitions = [definition("motion", type: "floats"), definition("other", type: "floats"),
                           definition("material", type: "floats", perMaterial: true)]
        let original = ["motion": "50,40", "other": "1,2", "material": "0.98,1.02"]
        draft.begin(values: original, definitions: definitions, materialCount: 2)
        draft.setIndexedValue("60", for: "motion", index: 0)
        draft.setIndexedValue("3", for: "other", index: 1)
        draft.setMaterialValue("0.95", for: "material", index: 0)
        let submission = try XCTUnwrap(draft.prepareSubmission())
        draft.resetIndexed(for: "motion", index: 0)
        draft.resetMaterial(for: "material", index: 0)
        draft.setValue("4,5", for: "other")
        let accepted = original.merging(submission.changedValues, uniquingKeysWith: { _, new in new })
        draft.acknowledge(submission, values: accepted)
        draft.begin(values: accepted, definitions: definitions, materialCount: 2)
        XCTAssertNil(draft.contextIssue)
        XCTAssertEqual(draft.changedValues, original.merging(["other": "4,5"], uniquingKeysWith: { _, new in new }))
    }

    @MainActor
    func testAcknowledgementDoesNotHideExternalContextOrVectorChanges() throws {
        let definitions = [definition("motion", type: "floats"), definition("material", type: "floats", perMaterial: true)]
        let original = ["motion": "50,40", "material": "0.98,1.02", "print_settings_id": "Original", "filament_map": "1,2"]
        for replacement in [["motion": "60,45"], ["material": "0.95,1.03"],
                            ["print_settings_id": "Other"], ["filament_map": "2,1"]] {
            let draft = StudioSettingsDraft()
            draft.begin(values: original, definitions: definitions, materialCount: 2)
            draft.setIndexedValue("60", for: "motion", index: 0)
            draft.setMaterialValue("0.95", for: "material", index: 0)
            let submission = try XCTUnwrap(draft.prepareSubmission())
            let external = original.merging(submission.changedValues, uniquingKeysWith: { _, new in new })
                .merging(replacement, uniquingKeysWith: { _, new in new })
            XCTAssertTrue(draft.canApply(submission, values: original, materialCount: 2))
            XCTAssertFalse(draft.canApply(submission, values: external, materialCount: 2), "An older submission cannot overwrite a newer vector or context.")
            draft.acknowledge(submission, values: external)
            draft.begin(values: external, definitions: definitions, materialCount: 2)
            XCTAssertEqual(draft.baseline, original)
            XCTAssertNotNil(draft.contextIssue, "Must retain external conflict: \(replacement)")
            XCTAssertNil(draft.prepareSubmission())
        }
    }

    @MainActor
    func testInvalidSubmissionAndChangedMaterialCountCannotBeAcknowledged() throws {
        let draft = StudioSettingsDraft()
        let definitions = [definition("motion", type: "floats")]
        let original = ["motion": "50,40"]
        draft.begin(values: original, definitions: definitions)
        draft.setIndexedValue("bad", for: "motion", index: 0)
        XCTAssertNil(draft.prepareSubmission())
        draft.setIndexedValue("60", for: "motion", index: 0)
        let submission = try XCTUnwrap(draft.prepareSubmission())
        draft.begin(values: original, definitions: definitions, materialCount: 2)
        draft.acknowledge(submission, values: ["motion": "60,40"])
        XCTAssertEqual(draft.baseline, original)
        XCTAssertNotNil(draft.contextIssue)
    }

    @MainActor
    func testNativeCommitPublishesAcknowledgedH2CDraftWithoutTransientConflict() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioIndexedSettingsTests/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let draft = StudioSettingsDraft()
        var addNewerEdits = false
        var configReads = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "config" { configReads += 1 }
            if addNewerEdits, request["command"] as? String == "settings", response["success"] as? Bool == true {
                addNewerEdits = false
                draft.setIndexedValue("70", for: "initial_layer_speed", index: 0)
                draft.setIndexedValue("0.06", for: "min_layer_height", index: 1)
                draft.setMaterialValue("0.96", for: "filament_flow_ratio", index: 0)
                draft.setMaterialValue("1.03", for: "filament_flow_ratio", index: 1)
            }
            return response
        })
        await model.start()
        await model.openSampleFixture()
        let selection = ProfileSelection(printer: "Bambu Lab H2C 0.4 nozzle", process: "0.20mm Standard @BBL H2C",
                                         filaments: ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"], filamentMap: [1, 2], filamentVolumeMap: [0, 0])
        let selected = await model.selectProfiles(selection)
        XCTAssertTrue(selected, model.error ?? "")
        let original = model.effectiveSettings
        draft.begin(values: original, definitions: model.settingDefinitions, materialCount: 2)
        XCTAssertNil(draft.indexedEditingIssue(for: "initial_layer_speed", index: 0))
        draft.setIndexedValue("60", for: "initial_layer_speed", index: 0)
        draft.setMaterialValue("0.95", for: "filament_flow_ratio", index: 0)
        XCTAssertTrue(draft.errors.isEmpty)
        let submitted = draft.changedValues
        var acceptedPublications = 0
        // Combine emits in willSet: use its incoming value, exactly as Sidebar's
        // onChange does once the model value changes. Observe every publication,
        // including the success fallback before reloadSettings/saveRecovery.
        let observation = model.$effectiveSettings.dropFirst().sink { incoming in
            draft.begin(values: incoming, definitions: model.settingDefinitions, materialCount: 2)
            if incoming["initial_layer_speed"] == submitted["initial_layer_speed"] {
                acceptedPublications += 1
                XCTAssertNil(draft.contextIssue)
                XCTAssertNil(draft.indexedEditingIssue(for: "initial_layer_speed", index: 0))
                XCTAssertEqual(draft.indexedValue(for: "initial_layer_speed", index: 0), "70")
                XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 0), "0.96")
            }
        }
        addNewerEdits = true
        let readsBeforeCommit = configReads
        let result = await model.updateSettings(draft)
        observation.cancel()
        XCTAssertEqual(result, .committed(recoverySaved: true, warning: nil))
        XCTAssertEqual(acceptedPublications, 1, "The immediate acknowledgement publishes once; an identical reload stays quiet.")
        XCTAssertEqual(configReads, readsBeforeCommit + 1, "The authoritative native reload must still run.")
        XCTAssertNil(draft.contextIssue)
        XCTAssertTrue(draft.hasChanges)
        XCTAssertEqual(draft.baseline, model.effectiveSettings)
        XCTAssertEqual(draft.indexedValue(for: "min_layer_height", index: 1), "0.06")
        XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 1), "1.03")
        XCTAssertTrue(draft.errors.isEmpty)
        await model.undo()
        XCTAssertEqual(model.effectiveSettings, original, "Only the submitted batch was committed, in one undo step.")
    }

    private func definition(_ key: String, type: String, minimum: Double? = nil, maximum: Double? = nil,
                            readonly: Bool = false, nullable: Bool = false, choices: [StudioSettingChoice] = [],
                            perMaterial: Bool = false) -> StudioSettingDefinition {
        StudioSettingDefinition(key: key, type: type, label: key, category: "Limits", description: "Source description", unit: "mm",
                                minimum: minimum, maximum: maximum, mode: "advanced", enumChoices: choices,
                                readonly: readonly, nullable: nullable, multiline: false, aliases: ["legacy"],
                                presetScopes: perMaterial ? ["filament"] : ["printer"], perMaterial: perMaterial, fullLabel: "Full " + key)
    }
}
