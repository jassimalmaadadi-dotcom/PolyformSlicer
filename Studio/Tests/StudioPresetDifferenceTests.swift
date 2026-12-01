import XCTest
import Foundation
@testable import Studio

/// Redesign batch F: values that differ from the presets (`preset_diff`),
/// reset to preset, and objects' own settings (`model_settings`).
/// The model cases use the app's bundled profiles and the real core.
final class StudioPresetDifferenceTests: XCTestCase {
    // MARK: Decoding (no core)

    func testDecodesProcessPrinterAndFilamentDifferences() {
        let difference = StudioPresetDifference([
            "process": ["preset": "0.20mm Standard @BBL X1C",
                        "keys": [["key": "wall_loops", "value": "3", "preset_value": "2"]]],
            "printer": ["preset": "Bambu Lab X1 Carbon 0.4 nozzle", "keys": []],
            "filaments": [
                ["index": 1, "preset": "Generic PETG",
                 "keys": [["key": "nozzle_temperature", "value": "250", "preset_value": "255", "reset_value": "221,255"]]],
                ["index": 0, "preset": "Generic PLA",
                 "keys": [["key": "nozzle_temperature", "value": "221", "preset_value": "220", "reset_value": "220,250"]]]
            ],
            "reset_values": ["wall_loops": "2", "nozzle_temperature": "220,255"],
            "revision": 7
        ])
        XCTAssertFalse(difference.isEmpty)
        XCTAssertEqual(difference.count, 3)
        XCTAssertEqual(difference.revision, 7)
        XCTAssertEqual(difference.process.preset, "0.20mm Standard @BBL X1C")
        XCTAssertEqual(difference.process.keys, ["wall_loops"])
        XCTAssertEqual(difference.process.entry("wall_loops")?.presetValue, "2")
        XCTAssertEqual(difference.process.entry("wall_loops")?.resetValue, "2", "A process entry resets to its preset value")
        XCTAssertTrue(difference.printer.isEmpty)
        XCTAssertEqual(difference.filaments.map(\.preset), ["Generic PLA", "Generic PETG"], "Filaments are ordered by index")
        XCTAssertEqual(difference.modifiedKeys, ["wall_loops", "nozzle_temperature"])

        XCTAssertTrue(difference.isModified("wall_loops"))
        XCTAssertTrue(difference.isModified("wall_loops", filament: 1), "A process key is modified for every filament")
        XCTAssertTrue(difference.isModified("nozzle_temperature"))
        XCTAssertTrue(difference.isModified("nozzle_temperature", filament: 0))
        XCTAssertFalse(difference.isModified("nozzle_temperature", filament: 2))
        XCTAssertFalse(difference.isModified("sparse_infill_density"))
        XCTAssertEqual(difference.presetValue(for: "nozzle_temperature", filament: 1), "255")
        XCTAssertEqual(difference.presetValue(for: "nozzle_temperature"), "220", "Without a filament: the first modified one")

        XCTAssertEqual(difference.resetSettings(for: ["wall_loops", "nozzle_temperature", "sparse_infill_density"]),
                       ["wall_loops": "2", "nozzle_temperature": "220,255"])
        XCTAssertEqual(difference.resetSettings(for: ["nozzle_temperature"], filament: 0), ["nozzle_temperature": "220,250"],
                       "One filament's reset leaves the other filament's edit")
        XCTAssertEqual(difference.resetSettings(for: ["wall_loops"], filament: 0), ["wall_loops": "2"])
        XCTAssertEqual(difference.resetSettings(for: ["nozzle_temperature"], filament: 3), [:])
    }

    func testEmptyAndMalformedDifferencesShowNoMarks() {
        XCTAssertTrue(StudioPresetDifference().isEmpty)
        let fresh = StudioPresetDifference(["process": ["preset": "P", "keys": []], "printer": ["preset": "M", "keys": []],
                                            "filaments": [["index": 0, "preset": "F", "keys": []]], "reset_values": [:]])
        XCTAssertTrue(fresh.isEmpty)
        XCTAssertEqual(fresh.filaments.count, 1)
        let malformed = StudioPresetDifference(["process": ["keys": [["key": "wall_loops"], ["value": "3"]]]])
        XCTAssertTrue(malformed.isEmpty, "Rows without a key, value and preset value are ignored")
    }

    func testOwnSettingsExcludeTheFilament() {
        let own = StudioObject.ownSettingValues(from: ["extruder": "2", "wall_loops": "4", "sparse_infill_density": "35%",
                                                  "enable_support": NSNumber(value: 1)])
        XCTAssertEqual(own, ["wall_loops": "4", "sparse_infill_density": "35%", "enable_support": "1"])
        XCTAssertTrue(StudioObject.ownSettingValues(from: ["extruder": "1"]).isEmpty)
        var object = StudioObject(id: "1", name: "Cube", instances: [], dimensions: [10, 10, 10])
        XCTAssertFalse(object.hasOwnSettings)
        object.ownSettings = own
        XCTAssertTrue(object.hasOwnSettings)
        XCTAssertEqual(object.overrides, own)
    }

    // MARK: Model with the real core

    /// Applying a value makes `presetDifference` contain it; reset is one
    /// `settings` command with the preset values and one undo step.
    @MainActor
    func testAppliedValueIsModifiedAndResetToPresetIsOneUndoStep() async throws {
        var requests: [[String: Any]] = []
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("preset-difference"), responseInterceptor: { request, response in
            requests.append(request); return response
        })
        await model.start(); try requireSuccess(model, "Start")
        XCTAssertTrue(model.presetDifference.isEmpty, "The default setup matches its presets: \(model.presetDifference)")
        XCTAssertEqual(model.presetDifference.process.preset, model.selection.process)
        XCTAssertTrue(model.objectSettingKeys.contains("wall_loops"))
        XCTAssertFalse(model.objectSettingKeys.contains("extruder"))
        let selected = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(selected); try requireSuccess(model, "Select X1C")
        XCTAssertTrue(model.presetDifference.isEmpty, "A newly chosen setup matches its presets: \(model.presetDifference)")

        let original = try XCTUnwrap(model.effectiveSettings["wall_loops"])
        let edited = original == "5" ? "4" : "5"
        let applied = await model.updateSettings(["wall_loops": edited])
        if case .notApplied(let message) = applied { XCTFail(message) }
        XCTAssertEqual(model.presetDifference.process.keys, ["wall_loops"])
        XCTAssertEqual(model.presetDifference.process.entry("wall_loops")?.value, edited)
        XCTAssertEqual(model.presetDifference.presetValue(for: "wall_loops"), original)
        XCTAssertTrue(model.presetDifference.isModified("wall_loops"))
        XCTAssertEqual(model.presetDifference.revision, model.profileRevision)

        requests.removeAll()
        let reset = await model.resetToPreset(keys: model.presetDifference.process.keys)
        XCTAssertTrue(reset.didCommit); try requireSuccess(model, "Reset to preset")
        let settings = requests.filter { $0["command"] as? String == "settings" }
        XCTAssertEqual(settings.count, 1, "Reset is one settings command")
        XCTAssertEqual(settings.first?["values"] as? [String: String], ["wall_loops": original])
        XCTAssertEqual(model.effectiveSettings["wall_loops"], original)
        XCTAssertTrue(model.presetDifference.isEmpty)

        let nothing = await model.resetToPreset(keys: ["wall_loops"])
        XCTAssertFalse(nothing.didCommit, "Nothing to reset sends nothing")

        await model.undo(); try requireSuccess(model, "Undo reset")
        XCTAssertEqual(model.effectiveSettings["wall_loops"], edited, "One undo step restores the edit")
        XCTAssertTrue(model.presetDifference.isModified("wall_loops"))
        await model.redo(); try requireSuccess(model, "Redo reset")
        XCTAssertTrue(model.presetDifference.isEmpty)
    }

    /// A filament edit is reported for that filament only and resets alone.
    @MainActor
    func testFilamentDifferenceIsPerFilament() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("preset-difference-filament"))
        await model.start(); try requireSuccess(model, "Start")
        // Two filaments on the two-nozzle H2C (per-nozzle variants resolved).
        var setup = ProfileSelection()
        setup.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        setup.filamentMap = [1, 2]; setup.filamentVolumeMap = [0, 0]
        let selected = await model.selectProfiles(setup)
        XCTAssertTrue(selected); try requireSuccess(model, "Two filaments")
        XCTAssertTrue(model.presetDifference.isEmpty, "\(model.presetDifference)")
        XCTAssertEqual(model.presetDifference.filaments.count, 2)
        let temperatures = try XCTUnwrap(model.effectiveSettings["nozzle_temperature"]).split(separator: ",").map(String.init)
        XCTAssertEqual(temperatures.count, 2, "One value per project filament")
        let first = try XCTUnwrap(Int(temperatures[0]))
        let applied = await model.updateSettings(["nozzle_temperature": ([String(first + 3)] + temperatures.dropFirst()).joined(separator: ",")])
        XCTAssertTrue(applied.didCommit)
        XCTAssertTrue(model.presetDifference.isModified("nozzle_temperature", filament: 0))
        XCTAssertFalse(model.presetDifference.isModified("nozzle_temperature", filament: 1))
        XCTAssertTrue(model.presetDifference.process.isEmpty)
        XCTAssertEqual(model.presetDifference.presetValue(for: "nozzle_temperature", filament: 0), temperatures[0])
        let reset = await model.resetToPreset(keys: ["nozzle_temperature"], filament: 0)
        XCTAssertTrue(reset.didCommit)
        XCTAssertEqual(model.effectiveSettings["nozzle_temperature"], temperatures.joined(separator: ","))
        XCTAssertTrue(model.presetDifference.isEmpty)
    }

    /// An object's own settings come from its config without the filament;
    /// set and remove are one undo step each and invalidate the slice.
    @MainActor
    func testObjectOwnSettingsSetRemoveAndUndo() async throws {
        let root = try makeStorageRoot("object-own-settings")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); try requireSuccess(model, "Start")
        let selected = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(selected)
        let cube = root.appendingPathComponent("cube.stl")
        try StudioPackageUITestFixture.writeCube(to: cube)
        await model.open(url: cube); try requireSuccess(model, "Open cube")
        var object = try XCTUnwrap(model.objects.first)
        XCTAssertTrue(object.ownSettings.isEmpty, "A new object follows Global: \(object.ownSettings)")
        await model.setFilament(1, for: object); try requireSuccess(model, "Set filament")
        object = try XCTUnwrap(model.objects.first)
        XCTAssertTrue(object.ownSettings.isEmpty, "The filament is not an own setting")

        let revision = model.profileRevision
        let set = await model.setObjectSettings(object, set: ["wall_loops": "4", "sparse_infill_density": "35%"])
        XCTAssertTrue(set); try requireSuccess(model, "Set own settings")
        object = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(object.ownSettings, ["wall_loops": "4", "sparse_infill_density": "35%"])
        XCTAssertNotEqual(model.profileRevision, revision, "Own settings are an edit (the slice is stale)")
        XCTAssertTrue(model.canUndo)
        XCTAssertTrue(model.presetDifference.isEmpty, "Own settings don't change Global")

        let removed = await model.setObjectSettings(object, remove: ["wall_loops"])
        XCTAssertTrue(removed); try requireSuccess(model, "Remove own setting")
        XCTAssertEqual(model.objects.first?.ownSettings, ["sparse_infill_density": "35%"])

        let refused = await model.setObjectSettings(object, set: ["nozzle_temperature": "220"])
        XCTAssertFalse(refused)
        XCTAssertTrue(model.error?.contains("can't be changed per object") == true, model.error ?? "no error")
        model.error = nil
        XCTAssertEqual(model.objects.first?.ownSettings, ["sparse_infill_density": "35%"], "A refused change changes nothing")

        await model.undo(); try requireSuccess(model, "Undo remove")
        XCTAssertEqual(model.objects.first?.ownSettings, ["wall_loops": "4", "sparse_infill_density": "35%"])
        await model.undo(); try requireSuccess(model, "Undo set")
        XCTAssertEqual(model.objects.first?.ownSettings, [:])
    }

    // MARK: Helpers

    private func makeStorageRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioPresetDifferenceTests/\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @MainActor
    private func requireSuccess(_ model: StudioModel, _ operation: String,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(model.busy, "\(operation) did not finish", file: file, line: line)
        _ = try XCTUnwrap(model.error == nil ? true : nil,
                          "\(operation): \(model.error ?? "unknown failure")", file: file, line: line)
    }
}
