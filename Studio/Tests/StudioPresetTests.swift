import XCTest
@testable import Studio

/// User presets (docs/specs/presets.md): name rules, default names, and
/// Save Preset As through the real engine.
final class StudioPresetTests: XCTestCase {
    @MainActor
    func testCreateThirdPartyFilamentKeepsH2CCompatibilityAndAMSMaterialIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioThirdParty-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        XCTAssertNil(model.error)
        let original = model.selection
        let revision = model.documentRevision
        let base = try XCTUnwrap(model.catalog.filaments.first {
            $0.compatible && $0.origin == .system && $0.filamentVendor == "Generic" && $0.filamentType == "PLA"
        })
        let name = "My eSUN PLA+"
        let created = await model.createFilamentPreset(name: name, base: base.name, printer: original.printer, process: original.process)
        XCTAssertEqual(created, name, model.error ?? "")
        XCTAssertEqual(model.selection, original, "Creating a library preset does not apply the browser draft")
        XCTAssertEqual(model.documentRevision, revision)
        let preset = try XCTUnwrap(model.catalog.filaments.first { $0.name == name })
        XCTAssertEqual(preset.origin, .user)
        XCTAssertTrue(preset.compatible)
        XCTAssertEqual(preset.inherits, base.name)
        XCTAssertEqual(preset.filamentID, base.filamentID, "The printer still identifies this as the base material")
        XCTAssertEqual(preset.filamentType, "PLA")
        XCTAssertEqual(preset.filamentExtruderVariants, base.filamentExtruderVariants)
        XCTAssertEqual(preset.device["nozzle_temperature_range_low"], base.device["nozzle_temperature_range_low"])
        let choices = await model.deviceFilamentChoices()
        XCTAssertTrue(choices.contains { $0.filamentID == base.filamentID && $0.projectPresetNames.contains(name) })

        let duplicate = await model.createFilamentPreset(name: name, base: base.name, printer: original.printer, process: original.process)
        XCTAssertNil(duplicate, "New filament never overwrites an existing preset")
        model.error = nil
        let unsupported = try XCTUnwrap(model.catalog.filaments.first { !$0.compatible && $0.origin == .system })
        let refused = await model.createFilamentPreset(name: "Wrong printer", base: unsupported.name, printer: original.printer, process: original.process)
        XCTAssertNil(refused)
        XCTAssertFalse(model.catalog.filaments.contains { $0.name == "Wrong printer" })
        model.error = nil

        var selected = original
        selected.filaments[0] = name
        selected.filamentMapMode = .custom
        let applied = await model.selectProfiles(selected)
        XCTAssertTrue(applied, model.error ?? "")
        await model.addShape(.cube, size: 5)
        await model.slice()
        XCTAssertNil(model.error)
        XCTAssertNotNil(model.preview, "The named H2C material must work with the real slicing engine")
    }

    private let presets = [
        StudioPreset(name: "0.20mm Standard @BBL H2C", alias: "0.20mm Standard", compatible: true, origin: .system),
        StudioPreset(name: "My Standard @BBL H2C", alias: "", compatible: true, inherits: "0.20mm Standard @BBL H2C", origin: .user),
        StudioPreset(name: "From Project", alias: "", compatible: true, origin: .project)]

    func testNameRulesFollowDesktop() {
        func check(_ name: String) -> StudioPresetNameRules.Result { StudioPresetNameRules.check(name, existing: presets) }
        for bad in ["", "a/b", "x*", "quote\"", " lead", "trail ", ".hidden", "Default Setting", "line\nbreak",
                    String(repeating: "é", count: 101)] {
            XCTAssertFalse(check(bad).ok, "Refused: \(bad.debugDescription)")
        }
        XCTAssertEqual(check("0.20mm Standard @BBL H2C").message, "Built-in presets are read-only. Choose a new name for your copy.")
        XCTAssertEqual(check("From Project").message, "A preset in this project already has this name")
        XCTAssertFalse(check("my standard @bbl h2c").ok, "Names can't differ only in capitals")
        XCTAssertFalse(check("0.20mm Standard").ok, "A Bambu preset's short name is taken")
        let replace = check("My Standard @BBL H2C")
        XCTAssertTrue(replace.ok && replace.replace)
        XCTAssertEqual(replace.message, "\"My Standard @BBL H2C\" already exists. Saving replaces it.")
        XCTAssertEqual(check("Fine Detail @BBL H2C"), .init(ok: true, replace: false, message: ""))
    }

    func testDefaultNameInsertsCopyBeforeThePrinterPart() {
        XCTAssertEqual(StudioPresetNameRules.defaultName(for: presets[0], current: presets[0].name), "0.20mm Standard - Copy @BBL H2C")
        XCTAssertEqual(StudioPresetNameRules.defaultName(for: nil, current: "Generic PLA"), "Generic PLA - Copy")
        XCTAssertEqual(StudioPresetNameRules.defaultName(for: presets[1], current: presets[1].name), "My Standard @BBL H2C",
                       "The owner's own preset keeps its name, so Save replaces it")
    }


    @MainActor
    func testBambuAndGenericFactoryFilamentsRejectOverwriteAndImportButAllowCustomCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioFactoryPresets-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        XCTAssertNil(model.error)
        let factory = try ["Bambu PLA", "Generic PLA"].map { prefix in
            try XCTUnwrap(model.catalog.filaments.first {
                $0.origin == .system && $0.compatible && $0.name.hasPrefix(prefix)
            }, prefix + " factory fixture")
        }
        func files() throws -> [String: Data] {
            let enumerator = FileManager.default.enumerator(at: model.presetsFolder,
                includingPropertiesForKeys: [.isRegularFileKey])
            var result: [String: Data] = [:]
            while let file = enumerator?.nextObject() as? URL {
                if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    result[file.path] = try Data(contentsOf: file)
                }
            }
            return result
        }
        let originals = try files()
        let originalSelection = model.selection
        let originalRevision = model.documentRevision
        let originalSettings = model.effectiveSettings
        let draft = StudioSettingsDraft()
        model.settingsDraft = draft
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        draft.setValue("0.24", for: "layer_height")
        XCTAssertTrue(draft.hasChanges)
        for base in factory {
            for replace in [false, true] {
                let saved = await model.savePreset(.init(scope: .filament, filament: 0), name: base.name, replace: replace)
                XCTAssertFalse(saved, "Factory preset is immutable even when Replace is requested")
                XCTAssertEqual(model.selection, originalSelection)
                XCTAssertEqual(model.documentRevision, originalRevision)
                XCTAssertEqual(model.effectiveSettings, originalSettings, "Refusal must not apply an unrelated pending draft")
                XCTAssertTrue(draft.hasChanges)
                XCTAssertEqual(try files(), originals)
                model.error = nil
            }
            let file = root.appendingPathComponent(UUID().uuidString + ".json")
            let data: [String: Any] = [
                "version": "2.5.0.5", "name": base.name, "from": "User", "inherits": "",
                "filament_settings_id": [base.name], "filament_type": ["PLA"],
                "filament_id": base.filamentID, "nozzle_temperature": ["275"],
                "compatible_printers": [model.selection.printer]
            ]
            try JSONSerialization.data(withJSONObject: data).write(to: file)
            let imported = await model.importPresets(from: [file], replace: true)
            let result = try XCTUnwrap(imported)
            XCTAssertTrue(result.imported.isEmpty)
            XCTAssertEqual(result.skipped.count, 1)
            XCTAssertEqual(result.replaceable, 0, "A factory collision must never offer Replace")
            XCTAssertEqual(try files(), originals)
            let unchanged = try XCTUnwrap(model.catalog.filaments.first { $0.name == base.name })
            XCTAssertEqual(unchanged.origin, .system)
            XCTAssertEqual(unchanged.device, base.device)
            XCTAssertEqual(model.selection, originalSelection)
            XCTAssertEqual(model.documentRevision, originalRevision)
            model.error = nil
        }
        model.settingsDraft = nil
        for base in factory {
            var selection = model.selection
            selection.filaments[0] = base.name
            let selected = await model.selectProfiles(selection)
            XCTAssertTrue(selected, model.error ?? "")
            let name = StudioPresetNameRules.defaultName(for: base, current: base.name)
            XCTAssertTrue(name.contains("Bambu") || name.contains("Generic"))
            let saved = await model.savePreset(.init(scope: .filament, filament: 0), name: name, replace: false)
            XCTAssertTrue(saved, model.error ?? "")
            XCTAssertEqual(model.catalog.filaments.first { $0.name == name }?.origin, .user)
            let replaced = await model.savePreset(.init(scope: .filament, filament: 0), name: name, replace: true)
            XCTAssertTrue(replaced, "User-owned Bambu/Generic copies remain editable: " + (model.error ?? ""))
            XCTAssertEqual(model.catalog.filaments.first { $0.name == base.name }?.origin, .system)
        }
    }

    /// Save Preset As: the file lands in Files › Studio › Presets, the
    /// project switches to it with the same values, and the marks clear.
    @MainActor
    func testSavePresetAsWritesTheFileAndSwitchesTheProject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPresetTests-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        XCTAssertNil(model.error)
        let original = model.selection.process
        _ = await model.updateSettings(["wall_loops": "5"])
        XCTAssertNil(model.error)
        XCTAssertFalse(model.presetDifference.process.isEmpty, "The edit shows as a change from the preset")
        let name = StudioPresetNameRules.defaultName(for: model.catalog.processes.first { $0.name == original }, current: original)
        let saved = await model.savePreset(StudioPresetSaveRequest(scope: .process), name: name, replace: false)
        XCTAssertTrue(saved, model.error ?? "")
        XCTAssertEqual(model.selection.process, name)
        XCTAssertEqual(model.effectiveSettings["wall_loops"], "5")
        XCTAssertTrue(model.presetDifference.process.isEmpty, "The new preset holds the edit")
        let preset = try XCTUnwrap(model.catalog.processes.first { $0.name == name })
        XCTAssertEqual(preset.origin, .user)
        XCTAssertEqual(preset.inherits, original)
        let file = model.presetsFolder.appendingPathComponent("process/" + name + ".json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(json["wall_loops"] as? String, "5")
        XCTAssertEqual(json["inherits"] as? String, original)
        XCTAssertNil(json["layer_height"], "Only the differences are stored")
        XCTAssertTrue(model.canUndo, "Switching to the new preset is one undo step")
        let compared = await model.comparePresets(type: "process", left: name, right: original)
        let comparison = try XCTUnwrap(compared)
        let walls = try XCTUnwrap(comparison.rows.first { $0.key == "wall_loops" })
        XCTAssertEqual(walls.left, "5")
        XCTAssertNotEqual(walls.right, "5")
        XCTAssertFalse(comparison.rows.contains { $0.key == "inherits" || $0.key == "print_settings_id" })
        let same = await model.comparePresets(type: "process", left: original, right: original)
        XCTAssertEqual(same?.rows, [])
    }

    /// Import Presets…: a Bambu Studio file lands in the presets folder in
    /// desktop's layout, shows in the catalog, and a second import offers
    /// Replace instead of overwriting.
    @MainActor
    func testImportPresetsPlacesFilesAndOffersReplace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPresetImport-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = root.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let file = inbox.appendingPathComponent("Owner PETG @BBL H2C.json")
        try #"{"version":"2.5.0.5","name":"Owner PETG @BBL H2C","from":"User","inherits":"","filament_id":"Paa8e5ea","filament_settings_id":["Owner PETG @BBL H2C"],"filament_type":["PETG"],"compatible_printers":["Bambu Lab H2C 0.4 nozzle"]}"#
            .write(to: file, atomically: true, encoding: .utf8)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root.appendingPathComponent("Studio", isDirectory: true))
        await model.start()
        XCTAssertNil(model.error)
        let imported = await model.importPresets(from: [file])
        let first = try XCTUnwrap(imported)
        XCTAssertEqual(first.imported, ["Owner PETG @BBL H2C"])
        XCTAssertTrue(first.skipped.isEmpty)
        XCTAssertEqual(first.title, "Imported 1 preset")
        let preset = try XCTUnwrap(model.catalog.filaments.first { $0.name == "Owner PETG @BBL H2C" })
        XCTAssertEqual(preset.origin, .user)
        XCTAssertTrue(preset.isRoot)
        XCTAssertEqual(preset.filamentID, "Paa8e5ea")
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.presetsFolder.appendingPathComponent("filament/base/Owner PETG @BBL H2C.json").path))
        let second = await model.importPresets(from: [file])
        let again = try XCTUnwrap(second)
        XCTAssertTrue(again.imported.isEmpty)
        XCTAssertEqual(again.replaceable, 1)
        let third = await model.importPresets(from: [file], replace: true)
        let replaced = try XCTUnwrap(third)
        XCTAssertEqual(replaced.imported, ["Owner PETG @BBL H2C"])
    }

    /// Rename… and Delete… change only the owner's files; a preset the
    /// project uses is refused, so nothing in history names a missing preset.
    @MainActor
    func testRenameAndDeleteOwnPresetsButNotOneInUse() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPresetManage-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        XCTAssertNil(model.error)
        let original = model.selection.process
        _ = await model.updateSettings(["wall_loops": "5"])
        let mine = StudioPresetNameRules.defaultName(for: model.catalog.processes.first { $0.name == original }, current: original)
        let saved = await model.savePreset(StudioPresetSaveRequest(scope: .process), name: mine, replace: false)
        XCTAssertTrue(saved)
        let refused = await model.deletePreset(mine, type: "process")
        XCTAssertFalse(refused, "The project uses it")
        XCTAssertTrue(model.error?.contains("This project uses") == true, model.error ?? "no error")
        model.error = nil
        var back = model.selection; back.process = original
        let switched = await model.selectProfiles(back)
        XCTAssertTrue(switched)
        let renamed = await model.renamePreset(mine, to: "Strong Walls @BBL H2C", type: "process")
        XCTAssertTrue(renamed, model.error ?? "")
        XCTAssertFalse(model.catalog.processes.contains { $0.name == mine })
        XCTAssertTrue(model.catalog.processes.contains { $0.name == "Strong Walls @BBL H2C" && $0.origin == .user })
        let folder = model.presetsFolder.appendingPathComponent("process", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Strong Walls @BBL H2C.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(mine + ".json").path))
        let deleted = await model.deletePreset("Strong Walls @BBL H2C", type: "process")
        XCTAssertTrue(deleted, model.error ?? "")
        XCTAssertFalse(model.catalog.processes.contains { $0.name == "Strong Walls @BBL H2C" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Strong Walls @BBL H2C.json").path))
    }
}
