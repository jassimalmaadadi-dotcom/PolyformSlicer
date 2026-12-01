import XCTest
import Foundation
@testable import Studio

final class StudioSettingsTests: XCTestCase {
    func testPointOffsetSummaryKeepsRepeatedEntriesAndRawEditorValue() {
        let item = definition("extruder_offset", type: "points", unit: "mm", scopes: ["printer"])
        let raw = "0x0,0x0,12.50x-2"
        XCTAssertEqual(item.valueSummary(raw, context: [:]),
                       "Point 1: X 0 · Y 0\nPoint 2: X 0 · Y 0\nPoint 3: X 12.50 · Y -2")
        XCTAssertEqual(StudioStructuredSetting.encode(StudioStructuredSetting.rows(raw, type: "points")!, type: "points"), raw)
    }

    func testMultilineStringEditorPreservesCommandsAndLiteralEscapes() {
        let source = "G28\n; quote \"Qatar\" and literal \\n\r\nM104 S0\t; عربي"
        let encoded = StudioSettingStringCodec.encode(source)
        XCTAssertFalse(encoded.contains("\n"), "The engine receives its serialized representation")
        XCTAssertEqual(StudioSettingStringCodec.decode(encoded), source)
        XCTAssertEqual(StudioSettingStringCodec.decode(#"G28\nM104 S0"#), "G28\nM104 S0")
        XCTAssertEqual(StudioSettingStringCodec.decode(#"G28\\nM104"#), #"G28\nM104"#,
                       "A literal backslash-n must not turn into a command boundary")
        XCTAssertNil(StudioSettingStringCodec.decode("dangling\\"))
        let scripts = ["G28;home", "", source, "semicolon;quote\";slash\\"]
        XCTAssertEqual(StudioSettingStringVectorCodec.decode(StudioSettingStringVectorCodec.encodeForEditor(scripts)), scripts,
                       "Editing one script must not create extra filament entries")
    }

    func testStandaloneOverhangTitlesRetainContextAndSummariesDoNotAlterRawValues() {
        let item = definition("overhang_1_4_speed", type: "floats", unit: "mm/s", scopes: ["process"], fullLabel: "10%")
        XCTAssertEqual(item.title, "Overhang speed · 10%")
        let raw = "25,40"
        let unknown = item.valueSummary(raw, context: [:])
        XCTAssertEqual(unknown, "Value 1: 25 mm/s · Value 2: 40 mm/s", "Do not invent nozzle identities")
        XCTAssertEqual(raw, "25,40")
        XCTAssertEqual(item.fullLabel, "10%", "Keep source metadata intact")
    }

    func testContextualTitlesDistinguishFanAndLayerLimitsWithoutRewritingMetadata() {
        let names = ["fan_min_speed": "Minimum fan speed", "fan_max_speed": "Maximum fan speed",
                     "additional_cooling_fan_speed": "Auxiliary fan speed",
                     "nozzle_temperature_range_low": "Recommended minimum nozzle temperature",
                     "nozzle_temperature_range_high": "Recommended maximum nozzle temperature",
                     "min_layer_height": "Minimum layer height", "max_layer_height": "Maximum layer height"]
        for (key, title) in names {
            let item = definition(key, type: "ints", scopes: ["filament"], perMaterial: true, fullLabel: "Original label")
            XCTAssertEqual(item.title, title)
            XCTAssertEqual(item.scalarElementDefinition?.title, title)
            XCTAssertEqual(item.fullLabel, "Original label")
        }
    }

    func testBedTemperatureTitlesIdentifyTheirPlateWithoutChangingSchemaLabels() {
        let names = ["cool_plate_temp": "Cool Plate", "eng_plate_temp": "Engineering Plate",
                     "hot_plate_temp": "High Temp Plate", "textured_plate_temp": "Textured PEI Plate",
                     "supertack_plate_temp": "Supertack Plate"]
        var titles = Set<String>()
        for (key, plate) in names {
            for suffix in ["", "_initial_layer"] {
                let label = suffix.isEmpty ? "Bed temperature" : "Initial layer bed temperature"
                let item = definition(key + suffix, type: "ints", scopes: ["filament"], perMaterial: true, fullLabel: label)
                XCTAssertEqual(item.fullLabel, label)
                XCTAssertTrue(item.title.contains(plate))
                XCTAssertEqual(item.scalarElementDefinition?.title, item.title)
                titles.insert(item.title)
            }
        }
        XCTAssertEqual(titles.count, 10)
    }

    func testSchemaV1DefaultsDoNotInventScopeAndV2ProjectionPreservesMetadata() throws {
        let item = definition("nozzle_temperature", type: "ints", minimum: 0, maximum: 300, unit: "°C",
                              scopes: ["filament"], perMaterial: true, fullLabel: "Nozzle temperature")
        let data = try JSONEncoder().encode(item)
        let restored = try JSONDecoder().decode(StudioSettingDefinition.self, from: data)
        XCTAssertEqual(restored, item)
        let scalar = try XCTUnwrap(restored.scalarElementDefinition)
        XCTAssertEqual(scalar.type, "int")
        XCTAssertEqual(scalar.minimum, item.minimum)
        XCTAssertEqual(scalar.maximum, item.maximum)
        XCTAssertEqual(scalar.unit, item.unit)
        XCTAssertEqual(scalar.title, "Nozzle temperature")
        XCTAssertTrue(scalar.perMaterial)
        XCTAssertEqual(scalar.presetScopes, ["filament"])
        XCTAssertNil(scalar.scalarElementDefinition, "A scalar projection must not project again.")
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "preset_scopes")
        legacy.removeValue(forKey: "per_material")
        legacy.removeValue(forKey: "full_label")
        let v1 = try JSONDecoder().decode(StudioSettingDefinition.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(v1.presetScopes, [])
        XCTAssertFalse(v1.perMaterial)
        XCTAssertEqual(v1.fullLabel, "")
        XCTAssertEqual(v1.title, "nozzle_temperature")
        XCTAssertNil(v1.scalarElementDefinition, "The option name must not invent a filament scope.")
        for type in ["strings", "points", "ints_groups", "points_groups"] {
            XCTAssertNil(definition("filament_value", type: type, scopes: ["filament"], perMaterial: true).scalarElementDefinition)
        }
        XCTAssertNil(definition("inner_wall_speed", type: "floats", scopes: ["process"]).scalarElementDefinition)
        XCTAssertNil(definition("min_layer_height", type: "floats", scopes: ["printer"]).scalarElementDefinition)
    }

    func testOnlyPlainFilamentTextFieldsProjectAndKeepSchemaPolicy() throws {
        for key in ["filament_type", "filament_vendor"] {
            let item = definition(key, type: "strings", readonly: true, scopes: ["filament"], perMaterial: true)
            let scalar = try XCTUnwrap(item.scalarElementDefinition)
            XCTAssertEqual(scalar.type, "string")
            XCTAssertEqual(scalar.key, key)
            XCTAssertTrue(scalar.readonly)
            XCTAssertTrue(scalar.perMaterial)
            XCTAssertNil(scalar.scalarElementDefinition)
            XCTAssertNotNil(StudioSettingPolicy.readOnlyReason(for: key, definition: scalar))
            XCTAssertNil(definition(key, type: "strings", scopes: ["filament"]).scalarElementDefinition)
            XCTAssertNil(definition(key, type: "strings", perMaterial: true).scalarElementDefinition)
        }
        for key in ["filament_start_gcode", "filament_end_gcode", "filament_settings_id", "compatible_printers"] {
            XCTAssertNil(definition(key, type: "strings", scopes: ["filament"], perMaterial: true).scalarElementDefinition)
        }
    }

    func testFilamentTextCodecMatchesPinnedConfigOptionStringsSyntax() {
        let codec = StudioSettingStringVectorCodec.self
        XCTAssertEqual(codec.decode("PLA;PETG"), ["PLA", "PETG"])
        XCTAssertEqual(codec.decode(#""Bambu Lab";Generic"#), ["Bambu Lab", "Generic"])
        XCTAssertEqual(codec.decode(#""Maker \"Qatar\" \\ Co.";"line\r\nbreak""#),
                       ["Maker \"Qatar\" \\ Co.", "line\r\nbreak"])
        XCTAssertNil(codec.decode("\"A; B\" invalid"), "Text after a closing quote must be a semicolon.")
        XCTAssertEqual(codec.decode(#""A\q";plain\n"#), ["Aq", #"plain\n"#], "Only quoted entries unescape.")
        XCTAssertNil(codec.decode("\"unterminated"))
        XCTAssertNil(codec.decode("\"trailing\\"))
        XCTAssertEqual(codec.decode(""), [])
        XCTAssertEqual(codec.decode(#""""#), [""])
        XCTAssertEqual(codec.decode(";"), ["", ""])
        XCTAssertEqual(codec.decode("PLA; "), ["PLA"], "Match upstream trailing whitespace behavior.")
        XCTAssertEqual(codec.encode([""]), #""""#)
        XCTAssertEqual(codec.encode(["", ""]), ";")
        XCTAssertEqual(codec.encode(["Bambu Lab", "Generic"]), #""Bambu Lab";Generic"#)
        XCTAssertEqual(codec.encode(["Maker \"Qatar\" \\ Co.", "line\r\nbreak"]),
                       #""Maker \"Qatar\" \\ Co.";"line\r\nbreak""#)
        for entries in [["PLA", "PETG"], ["", "Generic"], ["  Vendor  ", "شركة"],
                        ["Maker; Co.", "Name,Company"], ["tab\there", "line\r\nbreak"],
                        ["Maker \"Qatar\" \\ Co.", ""]] {
            XCTAssertEqual(codec.decode(codec.encode(entries)), entries)
        }
        XCTAssertEqual(codec.encode(["A;B"]), "A;B", "Keep the pinned encoder's known limitation visible.")
        XCTAssertNotEqual(codec.decode(codec.encode(["A;B"])), ["A;B"])
    }

    @MainActor
    func testFilamentTextDraftPreservesPlainTextSiblingSlotsAndResets() throws {
        let original = ["filament_type": "PLA;PETG", "filament_vendor": #""Bambu Lab";Generic"#]
        let draft = StudioSettingsDraft()
        draft.begin(values: original, definitions: materialDefinitions(), materialCount: 2)
        XCTAssertEqual(draft.materialValue(for: "filament_vendor", index: 0), "Bambu Lab")
        XCTAssertNil(draft.materialEditingIssue(for: "filament_vendor"))
        let vendor = "  POLYFORM \"Qatar\" \\ Filament, Co.  "
        draft.setMaterialValue(vendor, for: "filament_vendor", index: 0)
        draft.setMaterialValue("", for: "filament_vendor", index: 1)
        draft.setMaterialValue("Custom-PLA", for: "filament_type", index: 1)
        XCTAssertTrue(draft.errors.isEmpty, "Type is open text, not a closed enum.")
        XCTAssertEqual(draft.values, original)
        XCTAssertEqual(draft.materialValue(for: "filament_vendor", index: 0), vendor)
        XCTAssertEqual(StudioSettingStringVectorCodec.decode(try XCTUnwrap(draft.changedValues["filament_vendor"])), [vendor, ""])
        XCTAssertEqual(draft.changedValues["filament_type"], "PLA;Custom-PLA")
        draft.begin(values: original, definitions: materialDefinitions(), materialCount: 2)
        XCTAssertEqual(draft.materialValue(for: "filament_vendor", index: 0), vendor)
        draft.resetMaterial(for: "filament_vendor", index: 0)
        XCTAssertFalse(draft.isMaterialChanged(for: "filament_vendor", index: 0))
        XCTAssertTrue(draft.isMaterialChanged(for: "filament_vendor", index: 1))
        XCTAssertEqual(draft.changedValues["filament_vendor"], #""Bambu Lab";"#)
        draft.resetMaterial(for: "filament_vendor", index: 1)
        XCTAssertNil(draft.changedValues["filament_vendor"])
        draft.resetMaterial(for: "filament_type", index: 1)
        XCTAssertFalse(draft.hasChanges)

        draft.setValue(#""Changed vendor";Changed"#, for: "filament_vendor")
        draft.resetMaterial(for: "filament_vendor", index: 0)
        XCTAssertEqual(draft.changedValues["filament_vendor"], #""Bambu Lab";Changed"#)
        draft.resetMaterial(for: "filament_vendor", index: 1)
        XCTAssertEqual(draft.values, original)
        XCTAssertFalse(draft.hasChanges)

        draft.begin(values: ["filament_vendor": #""""#], definitions: materialDefinitions())
        XCTAssertNil(draft.materialEditingIssue(for: "filament_vendor"), "One empty string remains a valid material entry.")
        draft.setMaterialValue("POLYFORM", for: "filament_vendor", index: 0)
        XCTAssertEqual(draft.changedValues["filament_vendor"], "POLYFORM")
        draft.resetMaterial(for: "filament_vendor", index: 0)
        XCTAssertFalse(draft.hasChanges)
    }

    @MainActor
    func testFilamentTextDraftRejectsUnsafeSerializationWrongCountsAndStaleContexts() throws {
        let draft = StudioSettingsDraft()
        let original = ["filament_vendor": "Generic;Generic", "filament_settings_id": "PLA;PETG"]
        draft.begin(values: original, definitions: materialDefinitions(), materialCount: 2)
        draft.setMaterialValue("A;B", for: "filament_vendor", index: 0)
        XCTAssertNotNil(draft.errors["filament_vendor"])
        XCTAssertEqual(draft.firstInvalidMaterialIndex(for: "filament_vendor"), 0)
        XCTAssertNil(StudioSettingStringVectorCodec.decode(try XCTUnwrap(draft.changedValues["filament_vendor"])),
                     "Bypassed validation must send malformed serialization, never a valid sentinel value.")
        draft.setMaterialValue("A; B", for: "filament_vendor", index: 0)
        XCTAssertTrue(draft.errors.isEmpty)
        XCTAssertEqual(draft.changedValues["filament_vendor"], #""A; B";Generic"#)
        let reordered = ["filament_vendor": "Generic;Generic", "filament_settings_id": "PETG;PLA"]
        draft.begin(values: reordered, definitions: materialDefinitions(), materialCount: 2)
        XCTAssertNotNil(draft.contextIssue)
        XCTAssertNotNil(draft.errors["filament_vendor"])
        XCTAssertEqual(draft.materialValue(for: "filament_vendor", index: 0), "A; B")
        draft.discardChanges()
        XCTAssertEqual(draft.baseline, reordered)

        for serialized in ["Generic", "", "\"unterminated"] {
            draft.begin(values: ["filament_vendor": serialized], definitions: materialDefinitions(), materialCount: 2)
            XCTAssertNotNil(draft.materialEditingIssue(for: "filament_vendor"))
            draft.setMaterialValue("POLYFORM", for: "filament_vendor", index: 1)
            XCTAssertNotNil(draft.errors["filament_vendor"])
            XCTAssertNil(StudioSettingStringVectorCodec.decode(try XCTUnwrap(draft.changedValues["filament_vendor"])))
            draft.discardChanges()
        }
    }

    @MainActor
    func testMaterialDraftKeepsRawInputAndNormalizesOnlyEditedSlot() {
        let definitions = materialDefinitions()
        let original = ["filament_flow_ratio": "0.9800,1.0200", "nozzle_temperature": "210,230",
                        "filament_shrink": "100%,99.50%", "filament_wipe": "nil,0",
                        "filament_z_hop_types": "nil,Normal", "filament_scarf_height": "10%,0.20"]
        let draft = StudioSettingsDraft()
        draft.begin(values: original, definitions: definitions, materialCount: 2)
        XCTAssertNil(draft.materialEditingIssue(for: "filament_flow_ratio"))
        draft.setMaterialValue("0,95", for: "filament_flow_ratio", index: 0)
        draft.setMaterialValue("225", for: "nozzle_temperature", index: 1)
        draft.setMaterialValue("98,5", for: "filament_shrink", index: 0)
        draft.setMaterialValue("TRUE", for: "filament_wipe", index: 1)
        draft.setMaterialValue("Spiral", for: "filament_z_hop_types", index: 0)
        draft.setMaterialValue("25,5%", for: "filament_scarf_height", index: 0)
        XCTAssertTrue(draft.errors.isEmpty)
        XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 0), "0,95")
        XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 1), "1.0200")
        XCTAssertEqual(draft.changedValues["filament_flow_ratio"], "0.95,1.0200")
        XCTAssertEqual(draft.changedValues["nozzle_temperature"], "210,225")
        XCTAssertEqual(draft.changedValues["filament_shrink"], "98.5%,99.50%")
        XCTAssertEqual(draft.changedValues["filament_wipe"], "nil,1")
        XCTAssertEqual(draft.changedValues["filament_z_hop_types"], "Spiral,Normal")
        XCTAssertEqual(draft.changedValues["filament_scarf_height"], "25.5%,0.20")
        draft.setMaterialValue("0,15", for: "filament_scarf_height", index: 0)
        XCTAssertEqual(draft.changedValues["filament_scarf_height"], "0.15,0.20", "Each element must retain its own absolute/percent mode.")
        XCTAssertEqual(draft.values, original, "Scalar drafts must not rewrite vector storage while typing.")

        for invalid in ["", "nan", "inf", "0,8,7", "0.2,0.3", "-1"] {
            draft.setMaterialValue(invalid, for: "filament_flow_ratio", index: 0)
            XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 0), invalid)
            XCTAssertNotNil(draft.errors["filament_flow_ratio"], invalid)
            XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 1), "1.0200")
            XCTAssertEqual(draft.changedValues["filament_flow_ratio"], "__invalid_material_draft__")
        }
        draft.setMaterialValue("220.5", for: "nozzle_temperature", index: 1)
        XCTAssertNotNil(draft.errors["nozzle_temperature"])
        XCTAssertEqual(draft.firstInvalidMaterialIndex(for: "nozzle_temperature"), 1)
        draft.setMaterialValue("999", for: "nozzle_temperature", index: 0)
        XCTAssertEqual(draft.firstInvalidMaterialIndex(for: "nozzle_temperature"), 0)
        draft.resetMaterial(for: "nozzle_temperature", index: 0)
        XCTAssertEqual(draft.firstInvalidMaterialIndex(for: "nozzle_temperature"), 1)
        draft.resetMaterial(for: "nozzle_temperature", index: 1)
        XCTAssertNil(draft.firstInvalidMaterialIndex(for: "nozzle_temperature"))
        draft.setMaterialValue("nil", for: "filament_wipe", index: 1)
        XCTAssertEqual(draft.changedValues["filament_wipe"], "nil,nil")
        draft.setMaterialValue("nil", for: "filament_z_hop_types", index: 1)
        XCTAssertEqual(draft.changedValues["filament_z_hop_types"], "Spiral,nil")
        draft.setMaterialValue("Unknown", for: "filament_z_hop_types", index: 1)
        XCTAssertNotNil(draft.errors["filament_z_hop_types"])
    }

    @MainActor
    func testMaterialDraftReentryAndPerSlotResetPreserveOtherFilaments() {
        let original = ["filament_flow_ratio": "0.98,1.02", "nozzle_temperature": "210,230"]
        let draft = StudioSettingsDraft()
        draft.begin(values: original, definitions: materialDefinitions(), materialCount: 2)
        draft.setMaterialValue("0,95", for: "filament_flow_ratio", index: 0)
        draft.setMaterialValue("1.05", for: "filament_flow_ratio", index: 1)
        draft.setMaterialValue("225", for: "nozzle_temperature", index: 1)
        draft.begin(values: original, definitions: materialDefinitions(), materialCount: 2)
        XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 0), "0,95")
        XCTAssertTrue(draft.isMaterialChanged(for: "filament_flow_ratio", index: 0))
        XCTAssertTrue(draft.isMaterialChanged(for: "filament_flow_ratio", index: 1))
        draft.resetMaterial(for: "filament_flow_ratio", index: 0)
        XCTAssertFalse(draft.isMaterialChanged(for: "filament_flow_ratio", index: 0))
        XCTAssertTrue(draft.isMaterialChanged(for: "filament_flow_ratio", index: 1))
        XCTAssertEqual(draft.changedValues["filament_flow_ratio"], "0.98,1.05")
        draft.reset(key: "nozzle_temperature")
        XCTAssertEqual(draft.changedValues, ["filament_flow_ratio": "0.98,1.05"])
        draft.discardChanges()
        XCTAssertFalse(draft.hasChanges)
        XCTAssertTrue(draft.materialEdits.isEmpty)
        XCTAssertEqual(draft.values, original)

        draft.setMaterialValue("1.05", for: "filament_flow_ratio", index: 1)
        let applied = original.merging(draft.changedValues) { _, new in new }
        draft.accept(values: applied)
        XCTAssertFalse(draft.hasChanges)
        XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 1), "1.05")
        draft.setMaterialValue("1.07", for: "filament_flow_ratio", index: 1)
        draft.resetMaterial(for: "filament_flow_ratio", index: 1)
        XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 1), "1.05")
        XCTAssertFalse(draft.hasChanges)
    }

    @MainActor
    func testMaterialCountMismatchAndChangedTopologyCannotApplyStaleSlotEdits() {
        let draft = StudioSettingsDraft()
        draft.begin(values: ["filament_flow_ratio": "0.98"], definitions: materialDefinitions(), materialCount: 2)
        XCTAssertNotNil(draft.materialEditingIssue(for: "filament_flow_ratio"))
        draft.setMaterialValue("1.05", for: "filament_flow_ratio", index: 1)
        XCTAssertNotNil(draft.errors["filament_flow_ratio"])
        XCTAssertEqual(draft.changedValues["filament_flow_ratio"], "__invalid_material_draft__")
        draft.discardChanges()

        let original = ["filament_flow_ratio": "0.98,1.02", "filament_settings_id": "PLA;PETG", "filament_map": "1,2"]
        draft.begin(values: original, definitions: materialDefinitions(), materialCount: 2)
        draft.setMaterialValue("0,95", for: "filament_flow_ratio", index: 0)
        let reordered = ["filament_flow_ratio": "1.02,0.98", "filament_settings_id": "PETG;PLA", "filament_map": "2,1"]
        draft.begin(values: reordered, definitions: materialDefinitions(), materialCount: 2)
        XCTAssertNotNil(draft.contextIssue, "Same-count reordering must invalidate the old material indices.")
        XCTAssertNotNil(draft.errors["filament_flow_ratio"])
        XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 0), "0,95", "Stale edits remain available until discarded.")
        draft.discardChanges()
        XCTAssertNil(draft.contextIssue)
        XCTAssertEqual(draft.baseline, reordered)
        XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 0), "1.02")
        draft.setMaterialValue("1.03", for: "filament_flow_ratio", index: 0)
        draft.begin(values: ["filament_flow_ratio": "1.02"], definitions: materialDefinitions(), materialCount: 1)
        XCTAssertNotNil(draft.contextIssue)
        XCTAssertEqual(draft.materialCount, 2, "Pending edits must retain their original material context.")
        draft.discardChanges()
        XCTAssertEqual(draft.materialCount, 1)
        XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 0), "1.02")
    }

    @MainActor
    func testBlankWorkspaceBatchHasOneUndoAndCannotUndoInitialSetup() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SettingsBlank-" + UUID().uuidString)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        XCTAssertTrue(model.initialized)
        XCTAssertFalse(model.hasObjects)
        XCTAssertFalse(model.canUndo)
        let original = model.effectiveSettings
        await model.undo()
        XCTAssertEqual(model.effectiveSettings, original)
        XCTAssertFalse(model.canUndo)
        let result = await model.updateSettings(["layer_height": "0.18", "wall_loops": "3", "sparse_infill_density": "20%"])
        XCTAssertTrue(result.didCommit)
        XCTAssertTrue(model.canUndo)
        await model.undo()
        XCTAssertEqual(model.effectiveSettings, original)
        XCTAssertFalse(model.canUndo)
        XCTAssertTrue(model.canRedo)
        await model.redo()
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.18")
        XCTAssertEqual(model.effectiveSettings["wall_loops"], "3")
        XCTAssertEqual(model.effectiveSettings["sparse_infill_density"], "20%")
        XCTAssertTrue(model.canUndo)
        XCTAssertFalse(model.canRedo)
    }

    @MainActor
    func testDraftKeepsInvalidTextAndNormalizesOnlyItsCommitValues() {
        let draft = StudioSettingsDraft()
        draft.begin(values: ["layer_height": "0.2", "wall_loops": "2", "sparse_infill_density": "15%"],
                    definitions: numericDefinitions())
        draft.setValue("0,24", for: "layer_height")
        draft.setValue("2.5", for: "wall_loops")
        draft.setValue("35", for: "sparse_infill_density")
        XCTAssertEqual(draft.value(for: "layer_height"), "0,24")
        XCTAssertEqual(draft.value(for: "wall_loops"), "2.5")
        XCTAssertEqual(Set(draft.errors.keys), ["wall_loops"])
        XCTAssertEqual(draft.changedValues["layer_height"], "0.24")
        XCTAssertEqual(draft.changedValues["sparse_infill_density"], "35%")
        XCTAssertEqual(draft.changedValues["wall_loops"], "2.5", "Invalid fields must not disappear from the requested transaction.")
        XCTAssertEqual(draft.baseline["wall_loops"], "2")

        for invalid in ["nan", "inf", "-inf", "", "1.2.3", "0.2%"] {
            draft.setValue(invalid, for: "layer_height")
            XCTAssertNotNil(draft.errors["layer_height"], invalid)
            XCTAssertEqual(draft.value(for: "layer_height"), invalid)
        }
        draft.setValue("-1", for: "wall_loops")
        XCTAssertNotNil(draft.errors["wall_loops"])
        draft.setValue("1001", for: "wall_loops")
        XCTAssertNotNil(draft.errors["wall_loops"])
        draft.setValue("0", for: "wall_loops")
        XCTAssertNil(draft.errors["wall_loops"], "Zero walls is allowed by the pinned schema.")
        draft.setValue("101%", for: "sparse_infill_density")
        XCTAssertNotNil(draft.errors["sparse_infill_density"])
    }

    @MainActor
    func testFieldResetAndReentryPreserveOneDraft() {
        let original = ["layer_height": "0.2", "wall_loops": "2", "sparse_infill_density": "15%"]
        let draft = StudioSettingsDraft()
        draft.begin(values: original, definitions: numericDefinitions())
        draft.setValue("0.24", for: "layer_height")
        draft.setValue("4", for: "wall_loops")
        draft.begin(values: original, definitions: numericDefinitions())
        XCTAssertEqual(draft.value(for: "layer_height"), "0.24", "Changing presentation must retain pending edits.")
        draft.reset(key: "layer_height")
        XCTAssertEqual(draft.value(for: "layer_height"), "0.2", "Reset returns to the effective value at draft creation.")
        XCTAssertEqual(draft.changedValues, ["wall_loops": "4"])
        draft.discardChanges()
        XCTAssertEqual(draft.values, original)
        XCTAssertFalse(draft.hasChanges)
        XCTAssertTrue(draft.errors.isEmpty)

        draft.begin(values: ["wall_loops": "3"], definitions: numericDefinitions())
        XCTAssertEqual(draft.baseline, ["wall_loops": "3"], "Reopening a clean draft reads the current project.")
    }

    @MainActor
    func testUnchangedImportedValuesAreNotRevalidatedAndEnumsUseSchema() {
        let support = definition("support_type", type: "enum", choices: [
            StudioSettingChoice(value: "normal(auto)", label: "Normal (auto)"),
            StudioSettingChoice(value: "tree(auto)", label: "Tree (auto)")
        ])
        let draft = StudioSettingsDraft()
        draft.begin(values: ["layer_height": "legacy", "support_type": "legacy-mode", "enable_support": "0", "speed": "40"],
                    definitions: numericDefinitions() + [support, definition("enable_support", type: "bool"),
                        definition("speed", type: "float", minimum: 0, maximum: 100,
                                   choices: [StudioSettingChoice(value: "40", label: "Suggested")])])
        XCTAssertTrue(draft.errors.isEmpty)
        draft.setValue("unsupported", for: "support_type")
        XCTAssertNotNil(draft.errors["support_type"])
        draft.setValue("tree(auto)", for: "support_type")
        draft.setValue("TRUE", for: "enable_support")
        draft.setValue("50", for: "speed")
        XCTAssertTrue(draft.errors.isEmpty, "Enum choices attached to a numeric definition are suggestions, not restrictions.")
        XCTAssertEqual(draft.changedValues["enable_support"], "1")
        XCTAssertEqual(draft.changedValues["speed"], "50")
    }

    @MainActor
    func testReadOnlyPolicyAndSchemaReadOnlyCannotJoinApply() {
        let draft = StudioSettingsDraft()
        let keys = ["filament_map", "post_process", "printhost_apikey", "schema_locked"]
        draft.begin(values: Dictionary(uniqueKeysWithValues: keys.map { ($0, "original") }),
                    definitions: [definition("schema_locked", type: "string", readonly: true)])
        for key in keys {
            XCTAssertNotNil(draft.readOnlyReason(for: key), key)
            draft.setValue("changed", for: key)
            XCTAssertNotNil(draft.errors[key], key)
            draft.reset(key: key)
        }
        XCTAssertFalse(draft.hasChanges)
    }

    @MainActor
    func testNullableScalarAndVectorSerialization() {
        let draft = StudioSettingsDraft()
        draft.begin(values: ["nullable_speed": "12", "flow": "100%", "vector": "1,2"], definitions: [
            definition("nullable_speed", type: "float", nullable: true),
            definition("flow", type: "float_or_percent", minimum: 0, maximum: 200),
            definition("vector", type: "floats")
        ])
        draft.setValue("nil", for: "nullable_speed")
        draft.setValue("25,5%", for: "flow")
        draft.setValue("2,3", for: "vector")
        XCTAssertTrue(draft.errors.isEmpty)
        XCTAssertEqual(draft.changedValues, ["nullable_speed": "nil", "flow": "25.5%", "vector": "2,3"])
        draft.setValue("24.5", for: "flow")
        XCTAssertEqual(draft.changedValues["flow"], "24.5")
    }

    @MainActor
    func testBatchApplyIsOneUndoAndPersistsOnReopen() async throws {
        let root = try storageRoot("settings-batch")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model)
        XCTAssertGreaterThan(model.settingDefinitions.count, 500)
        let layerDefinition = try XCTUnwrap(model.settingDefinitions.first { $0.key == "layer_height" })
        XCTAssertEqual(layerDefinition.type, "float")
        XCTAssertEqual(layerDefinition.unit, "mm")
        await model.openSampleFixture()
        try requireSuccess(model)
        let original = model.effectiveSettings
        let draft = StudioSettingsDraft()
        draft.begin(values: original, definitions: model.settingDefinitions)
        let nextLayer = original["layer_height"] == "0.16" ? "0.2" : "0.16"
        let nextWalls = original["wall_loops"] == "4" ? "3" : "4"
        draft.setValue(nextLayer, for: "layer_height")
        draft.setValue(nextWalls, for: "wall_loops")
        draft.setValue("17%", for: "sparse_infill_density")
        XCTAssertTrue(draft.errors.isEmpty)
        // A settings commit invalidates any displayed slice immediately; the
        // full slicer workflow is exercised separately by StudioModelTests.
        model.preview = SlicePreview(layerHeights: [0.2], segments: [], sampled: false)
        model.summary = SliceSummary(estimatedSeconds: 1, layers: 1, toolCount: 1)
        model.workspace = .preview
        let result = await model.updateSettings(draft.changedValues)
        XCTAssertEqual(result, .committed(recoverySaved: true, warning: nil))
        try requireSuccess(model)
        draft.accept(values: model.effectiveSettings)
        XCTAssertFalse(draft.hasChanges)
        XCTAssertEqual(model.effectiveSettings["layer_height"], nextLayer)
        XCTAssertEqual(model.effectiveSettings["wall_loops"], nextWalls)
        XCTAssertEqual(model.effectiveSettings["sparse_infill_density"], "17%")
        XCTAssertNil(model.preview)
        XCTAssertNil(model.summary)
        // Preview stays open and shows the unsliced Slice plate card.
        XCTAssertEqual(model.workspace, .preview)
        let appliedValues = model.effectiveSettings

        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await reopened.start()
        try requireSuccess(reopened)
        for key in ["layer_height", "wall_loops", "sparse_infill_density"] {
            XCTAssertEqual(reopened.effectiveSettings[key], appliedValues[key], key)
        }
        await model.undo()
        try requireSuccess(model)
        XCTAssertEqual(model.effectiveSettings, original, "One undo must revert the entire settings batch.")
        await model.redo()
        try requireSuccess(model)
        XCTAssertEqual(model.effectiveSettings, appliedValues)
    }

    @MainActor
    func testTwoMaterialDraftAppliesAtomicallyAndPersistsDistinctSlotsOnReopen() async throws {
        let root = try storageRoot("settings-two-materials")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.openSampleFixture()
        try requireSuccess(model)
        let selection = ProfileSelection(printer: "Bambu Lab H2C 0.4 nozzle", process: "0.20mm Standard @BBL H2C",
                                         filaments: ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"],
                                         filamentMap: [1, 2], filamentVolumeMap: [0, 0])
        let selected = await model.selectProfiles(selection)
        XCTAssertTrue(selected)
        try requireSuccess(model)
        let original = model.effectiveSettings
        let draft = StudioSettingsDraft()
        draft.begin(values: original, definitions: model.settingDefinitions, materialCount: model.selection.filaments.count)
        XCTAssertNil(draft.materialEditingIssue(for: "nozzle_temperature"))
        for key in ["filament_type", "filament_vendor"] {
            XCTAssertEqual(draft.definition(for: key)?.scalarElementDefinition?.type, "string")
            XCTAssertNil(draft.readOnlyReason(for: key))
            XCTAssertNil(draft.materialEditingIssue(for: key))
        }
        draft.setValue("0.16", for: "layer_height")
        draft.setMaterialValue("0,8,7", for: "filament_flow_ratio", index: 0)
        XCTAssertFalse(draft.errors.isEmpty)
        let rejected = await model.updateSettings(draft.changedValues)
        XCTAssertFalse(rejected.didCommit, "Bypassing UI validation must still reject the complete mixed batch.")
        XCTAssertEqual(model.effectiveSettings, original)
        XCTAssertEqual(draft.materialValue(for: "filament_flow_ratio", index: 0), "0,8,7")

        draft.setMaterialValue("0,96", for: "filament_flow_ratio", index: 0)
        draft.setMaterialValue("A;B", for: "filament_vendor", index: 0)
        XCTAssertNotNil(draft.errors["filament_vendor"])
        let rejectedText = await model.updateSettings(draft.changedValues)
        XCTAssertFalse(rejectedText.didCommit, "A malformed string draft must reject the complete mixed batch.")
        XCTAssertEqual(model.effectiveSettings, original)
        let vendor = "POLYFORM \"Qatar\" \\ Filament, Co."
        draft.setMaterialValue(vendor, for: "filament_vendor", index: 0)
        draft.setMaterialValue("PETG-CF", for: "filament_type", index: 1)
        draft.setMaterialValue("1.01", for: "filament_flow_ratio", index: 1)
        draft.setMaterialValue("211", for: "nozzle_temperature", index: 0)
        draft.setMaterialValue("227", for: "nozzle_temperature", index: 1)
        XCTAssertTrue(draft.errors.isEmpty)
        let applied = await model.updateSettings(draft.changedValues)
        XCTAssertEqual(applied, .committed(recoverySaved: true, warning: nil))
        try requireSuccess(model)
        XCTAssertEqual(model.effectiveSettings["filament_flow_ratio"], "0.96,1.01")
        XCTAssertEqual(model.effectiveSettings["nozzle_temperature"], "211,227")
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.16")
        let originalVendors = try XCTUnwrap(StudioSettingStringVectorCodec.decode(try XCTUnwrap(original["filament_vendor"])))
        let appliedVendors = try XCTUnwrap(StudioSettingStringVectorCodec.decode(try XCTUnwrap(model.effectiveSettings["filament_vendor"])))
        let originalSecondVendor = try XCTUnwrap(originalVendors.dropFirst().first)
        XCTAssertEqual(appliedVendors, [vendor, originalSecondVendor], "The core must preserve quotes and the unedited sibling.")
        XCTAssertEqual(StudioSettingStringVectorCodec.decode(try XCTUnwrap(model.effectiveSettings["filament_type"])), ["PLA", "PETG-CF"])
        let appliedValues = model.effectiveSettings
        draft.accept(values: appliedValues)
        XCTAssertFalse(draft.hasChanges)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await reopened.start()
        try requireSuccess(reopened)
        for key in ["filament_flow_ratio", "nozzle_temperature", "layer_height", "filament_map", "filament_settings_id", "filament_type", "filament_vendor"] {
            XCTAssertEqual(reopened.effectiveSettings[key], appliedValues[key], key)
        }
        await model.undo()
        try requireSuccess(model)
        XCTAssertEqual(model.effectiveSettings, original, "One undo must revert all material slots and the process edit together.")
        await model.redo()
        try requireSuccess(model)
        XCTAssertEqual(model.effectiveSettings, appliedValues)
    }

    @MainActor
    func testEngineRejectedBatchKeepsProjectAndDraftBaseline() async throws {
        let root = try storageRoot("settings-rejected-batch")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.openSampleFixture()
        try requireSuccess(model)
        let baseline = model.effectiveSettings
        let pointer = try Data(contentsOf: root.appendingPathComponent("last-project.json"))
        let draft = StudioSettingsDraft()
        draft.begin(values: baseline, definitions: model.settingDefinitions, materialCount: model.selection.filaments.count)
        draft.setValue("0.24", for: "layer_height")
        // Unknown serialized keys are caught only by the authoritative engine.
        draft.setValue("value", for: "zz_test_unknown_option")
        let result = await model.updateSettings(draft)
        XCTAssertFalse(result.didCommit)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.effectiveSettings, baseline, "A valid entry before a rejected entry must not partly commit.")
        XCTAssertEqual(draft.baseline, baseline)
        XCTAssertEqual(draft.value(for: "layer_height"), "0.24")
        XCTAssertTrue(draft.hasChanges)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("last-project.json")), pointer)
    }

    @MainActor
    func testRecoveryFailureIsCommittedAndCannotLeaveAnApplyableDraft() async throws {
        let root = try storageRoot("settings-committed-recovery-failure")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.openSampleFixture()
        try requireSuccess(model)
        let original = model.effectiveSettings
        let pointer = root.appendingPathComponent("last-project.json")
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.createDirectory(at: pointer, withIntermediateDirectories: false)
        try Data("test-owned blocker".utf8).write(to: pointer.appendingPathComponent("blocker"))
        let draft = StudioSettingsDraft()
        draft.begin(values: original, definitions: model.settingDefinitions, materialCount: model.selection.filaments.count)
        draft.setValue("0.24", for: "layer_height")
        draft.setValue("5", for: "wall_loops")
        let result = await model.updateSettings(draft)
        guard case .committed(let recoverySaved, let warning) = result else {
            return XCTFail("The core batch committed before the recovery pointer write failed.")
        }
        XCTAssertFalse(recoverySaved)
        XCTAssertNotNil(warning)
        XCTAssertTrue(model.dirty)
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.24")
        XCTAssertEqual(model.effectiveSettings["wall_loops"], "5")
        XCTAssertFalse(draft.hasChanges, "A recovery error must never invite applying an already-committed batch again.")
        XCTAssertTrue(draft.changedValues.isEmpty)
        await model.undo()
        XCTAssertEqual(model.effectiveSettings, original, "The committed batch remains one undo even when recovery failed.")
    }

    @MainActor
    func testAcknowledgementKeepsNewScalarEditsAndTheirValidation() throws {
        let draft = StudioSettingsDraft()
        let original = ["layer_height": "0.2", "wall_loops": "2", "sparse_infill_density": "15%"]
        draft.begin(values: original, definitions: numericDefinitions())
        draft.setValue("0.24", for: "layer_height")
        draft.setValue("3", for: "wall_loops")
        let submission = try XCTUnwrap(draft.prepareSubmission())
        draft.setValue("0.2", for: "layer_height") // Revert while the submitted 0.24 is being saved.
        draft.setValue("invalid", for: "wall_loops")
        draft.setValue("25%", for: "sparse_infill_density")
        let accepted = original.merging(submission.changedValues, uniquingKeysWith: { _, new in new })
        draft.acknowledge(submission, values: accepted)
        draft.begin(values: accepted, definitions: numericDefinitions())
        XCTAssertEqual(draft.baseline, accepted)
        XCTAssertEqual(draft.value(for: "layer_height"), "0.2")
        XCTAssertEqual(draft.value(for: "wall_loops"), "invalid")
        XCTAssertEqual(draft.value(for: "sparse_infill_density"), "25%")
        XCTAssertNil(draft.contextIssue)
        XCTAssertNotNil(draft.errors["wall_loops"])
        XCTAssertNil(draft.prepareSubmission(), "Acknowledging an earlier valid batch cannot validate a newer invalid edit.")
    }

    private func numericDefinitions() -> [StudioSettingDefinition] {
        [definition("layer_height", type: "float", minimum: 0.001, maximum: 10, unit: "mm"),
         definition("wall_loops", type: "int", minimum: 0, maximum: 1000),
         definition("sparse_infill_density", type: "percent", minimum: 0, maximum: 100, unit: "%")]
    }

    private func materialDefinitions() -> [StudioSettingDefinition] {
        [definition("filament_type", type: "strings", choices: [StudioSettingChoice(value: "PLA", label: "PLA")], scopes: ["filament"], perMaterial: true),
         definition("filament_vendor", type: "strings", scopes: ["filament"], perMaterial: true),
         definition("filament_flow_ratio", type: "floats", minimum: 0, maximum: 2, scopes: ["filament"], perMaterial: true),
         definition("nozzle_temperature", type: "ints", minimum: 0, maximum: 300, scopes: ["filament"], perMaterial: true),
         definition("filament_shrink", type: "percents", minimum: 0, maximum: 200, scopes: ["filament"], perMaterial: true),
         definition("filament_scarf_height", type: "floats_or_percents", minimum: 0, maximum: 200, scopes: ["filament"], perMaterial: true),
         definition("filament_wipe", type: "bools", nullable: true, scopes: ["filament"], perMaterial: true),
         definition("filament_z_hop_types", type: "enums", choices: [StudioSettingChoice(value: "Normal", label: "Normal"),
                                                                      StudioSettingChoice(value: "Spiral", label: "Spiral")],
                    nullable: true, scopes: ["filament"], perMaterial: true)]
    }

    // MARK: Redesign batch B: sidebar edits apply by themselves

    @MainActor func testAutoCommitCollapsesABurstIntoOneCommit() async throws {
        let gate = StudioSettingsAutoCommit(delay: .milliseconds(60), busyPoll: .milliseconds(10))
        var commits = 0
        for _ in 0..<5 {
            gate.schedule(canCommit: { true }, isBusy: { false }, commit: { commits += 1 })
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(gate.isWaiting)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(commits, 1, "Rapid −/+ taps are one commit, so one undo step")
        XCTAssertEqual(gate.commitCount, 1)
        XCTAssertFalse(gate.isWaiting)
    }

    @MainActor func testAutoCommitNeverCommitsADraftWithErrors() async throws {
        let definitions = [definition("wall_loops", type: "int", minimum: 0, maximum: 1000, scopes: ["process"])]
        let draft = StudioSettingsDraft()
        draft.begin(values: ["wall_loops": "2"], definitions: definitions)
        draft.setValue("two", for: "wall_loops")
        XCTAssertFalse(draft.errors.isEmpty)
        let gate = StudioSettingsAutoCommit(delay: .milliseconds(20), busyPoll: .milliseconds(10))
        var commits = 0
        gate.schedule(canCommit: { draft.hasChanges && draft.errors.isEmpty }, isBusy: { false }, commit: { commits += 1 })
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(commits, 0, "A value that needs fixing is never applied")
        // Fixed: the next edit applies.
        draft.setValue("3", for: "wall_loops")
        gate.schedule(canCommit: { draft.hasChanges && draft.errors.isEmpty }, isBusy: { false }, commit: { commits += 1 })
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(commits, 1)
    }

    @MainActor func testAutoCommitWaitsWhileBusyAndSkipsWhileTheSheetOwnsTheDraft() async throws {
        let gate = StudioSettingsAutoCommit(delay: .milliseconds(20), busyPoll: .milliseconds(10))
        var busy = true, commits = 0
        gate.schedule(canCommit: { true }, isBusy: { busy }, commit: { commits += 1 })
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(commits, 0, "A commit waits until the slice finishes")
        busy = false
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(commits, 1)

        gate.enabled = false
        gate.schedule(canCommit: { true }, isBusy: { false }, commit: { commits += 1 })
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(commits, 1, "The full sheet keeps its own Apply")
        gate.enabled = true
        gate.schedule(canCommit: { true }, isBusy: { false }, commit: { commits += 1 })
        gate.cancel()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(commits, 1)
    }

    func testAdvancedOffDropsPagesWithNoVisibleRows() throws {
        let json = """
        [{"id": "process.quality", "scope": "process", "title": "Quality", "order": 0, "fallback": false,
          "groups": [{"id": "g1", "title": "Layer height", "rows": [
            {"id": "r1", "label": "Layer height", "mode": "simple", "subline": false, "fallback": false,
             "options": [{"key": "layer_height", "label": "", "unit": "mm"}]},
            {"id": "r2", "label": "Seam gap", "mode": "advanced", "subline": false, "fallback": false,
             "options": [{"key": "seam_gap", "label": "", "unit": "%"}]}]}]},
         {"id": "process.speed", "scope": "process", "title": "Speed", "order": 1, "fallback": false,
          "groups": [{"id": "g2", "title": "Speed", "rows": [
            {"id": "r3", "label": "Outer wall", "mode": "advanced", "subline": false, "fallback": false,
             "options": [{"key": "outer_wall_speed", "label": "", "unit": "mm/s"}]},
            {"id": "r4", "label": "Hidden", "mode": "expert", "subline": false, "fallback": false,
             "options": [{"key": "x", "label": "", "unit": ""}]}]}]}]
        """
        let pages = try JSONDecoder().decode([StudioDesktopSettingsLayout.Page].self, from: Data(json.utf8))
        XCTAssertEqual(StudioSettingsPageFilter.pages(pages, advanced: true).map(\.id), ["process.quality", "process.speed"])
        XCTAssertEqual(StudioSettingsPageFilter.pages(pages, advanced: false).map(\.id), ["process.quality"],
                       "Speed has only Advanced rows: it goes away instead of saying No Results")
        let row = pages[1].groups[0].rows[1]
        XCTAssertFalse(StudioSettingsPageFilter.rowVisible(row, advanced: true), "Expert rows never show")
        XCTAssertTrue(StudioSettingsPageFilter.rowVisible(pages[0].groups[0].rows[0], advanced: false))
        XCTAssertFalse(StudioSettingsPageFilter.rowVisible(pages[0].groups[0].rows[1], advanced: false))

        // The modified page mark comes from the preset difference.
        let difference = StudioPresetDifference([
            "process": ["preset": "P", "keys": [["key": "outer_wall_speed", "value": "250", "preset_value": "200"]]]
        ])
        XCTAssertFalse(StudioSettingsPresetMarks.isModified(pages[0], filament: nil, in: difference))
        XCTAssertTrue(StudioSettingsPresetMarks.isModified(pages[1], filament: nil, in: difference))
        XCTAssertFalse(StudioSettingsPresetMarks.isModified(pages[1], filament: nil, in: StudioPresetDifference()))
    }

    @MainActor func testModifiedMarkComesFromThePresetDifferenceNotTheDraft() {
        let difference = StudioPresetDifference([
            "process": ["preset": "P", "keys": [["key": "wall_loops", "value": "3", "preset_value": "2"]]],
            "printer": ["preset": "M", "keys": [["key": "retraction_length", "value": "1", "preset_value": "0.8"]]],
            "filaments": [["index": 0, "preset": "F", "keys": [["key": "nozzle_temperature", "value": "225", "preset_value": "220"]]]]
        ])
        XCTAssertTrue(StudioSettingsPresetMarks.isModified("wall_loops", filament: nil, in: difference))
        XCTAssertTrue(StudioSettingsPresetMarks.isModified("retraction_length", filament: nil, in: difference))
        XCTAssertTrue(StudioSettingsPresetMarks.isModified("nozzle_temperature", filament: 0, in: difference))
        XCTAssertFalse(StudioSettingsPresetMarks.isModified("nozzle_temperature", filament: 1, in: difference))
        XCTAssertFalse(StudioSettingsPresetMarks.isModified("nozzle_temperature", filament: nil, in: difference),
                       "A filament row asks about its own filament")

        // A pending draft edit is not a preset difference.
        let draft = StudioSettingsDraft()
        draft.begin(values: ["layer_height": "0.2"], definitions: [definition("layer_height", type: "float", scopes: ["process"])])
        draft.setValue("0.24", for: "layer_height")
        XCTAssertTrue(draft.isChanged("layer_height"))
        XCTAssertFalse(StudioSettingsPresetMarks.isModified("layer_height", filament: nil, in: difference))
    }

    @MainActor func testAdoptAppliedTakesResetKeysAndKeepsOtherPendingEdits() {
        let definitions = [definition("wall_loops", type: "int", scopes: ["process"]),
                           definition("layer_height", type: "float", scopes: ["process"])]
        let draft = StudioSettingsDraft()
        draft.begin(values: ["wall_loops": "3", "layer_height": "0.2"], definitions: definitions)
        draft.setValue("4", for: "wall_loops")
        draft.setValue("0.24", for: "layer_height")
        draft.adoptApplied(["wall_loops": "2", "layer_height": "0.2"], keys: ["wall_loops"])
        XCTAssertEqual(draft.value(for: "wall_loops"), "2")
        XCTAssertFalse(draft.isChanged("wall_loops"))
        XCTAssertEqual(draft.changedValues, ["layer_height": "0.24"])
    }

    func testStaticValidationMatchesTheDraft() {
        let item = definition("wall_loops", type: "int", minimum: 0, maximum: 10, scopes: ["process"])
        XCTAssertNil(StudioSettingsDraft.validationMessage(for: "3", definition: item))
        XCTAssertEqual(StudioSettingsDraft.validationMessage(for: "3.5", definition: item), "Enter a whole number.")
        XCTAssertEqual(StudioSettingsDraft.validationMessage(for: "11", definition: item), "Enter a value no greater than 10.")
        let percent = definition("sparse_infill_density", type: "percent", minimum: 0, maximum: 100, scopes: ["process"])
        XCTAssertNil(StudioSettingsDraft.validationMessage(for: "25%", definition: percent))
        XCTAssertEqual(StudioSettingsDraft.numericValue("0,25", type: "float"), 0.25)
    }

    @MainActor
    func testOneTapFilamentGetsTheNextUnusedColour() {
        // The first green is not the accent #00AE42, so a swatch never reads as the primary action.
        XCTAssertEqual(StudioSidebar.nextFilamentColor(after: []), "#5BC236")
        XCTAssertEqual(StudioSidebar.nextFilamentColor(after: ["#5bc236ff"]), "#F7D959")
        XCTAssertEqual(StudioSidebar.nextFilamentColor(after: ["#5BC236", "#F7D959"]), "#FF6A13")
        XCTAssertEqual(StudioSidebar.nextFilamentColor(after: ["#00AE42"]), "#F7D959", "A second green next to Bambu green is skipped")
        XCTAssertFalse(StudioSidebar.newFilamentColors.contains("#00AE42"))
        XCTAssertNil(StudioSidebar.nextFilamentColor(after: StudioSidebar.newFilamentColors))
    }

    private func definition(_ key: String, type: String, minimum: Double? = nil, maximum: Double? = nil,
                            unit: String = "", choices: [StudioSettingChoice] = [], readonly: Bool = false,
                            nullable: Bool = false, scopes: [String] = [], perMaterial: Bool = false,
                            fullLabel: String = "") -> StudioSettingDefinition {
        StudioSettingDefinition(key: key, type: type, label: key, category: "", description: "", unit: unit,
                                minimum: minimum, maximum: maximum, mode: "simple", enumChoices: choices,
                                readonly: readonly, nullable: nullable, multiline: false, aliases: [],
                                presetScopes: scopes, perMaterial: perMaterial, fullLabel: fullLabel)
    }

    private func storageRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioSettingsTests/\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let attachment = XCTAttachment(string: "Retained settings-test storage: \(root.path)")
        attachment.name = label
        attachment.lifetime = .keepAlways
        add(attachment)
        return root
    }

    @MainActor
    private func requireSuccess(_ model: StudioModel, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(model.busy, file: file, line: line)
        _ = try XCTUnwrap(model.error == nil ? true : nil, model.error ?? "unknown failure", file: file, line: line)
    }
}
