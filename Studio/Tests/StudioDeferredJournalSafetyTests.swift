import XCTest
import UIKit
@testable import Studio

@MainActor final class StudioDeferredJournalSafetyTests: XCTestCase {
    private final class Calls { var recoverySaves = 0; var settings = 0; var replacements = 0 }
    private func storage() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioDeferredJournal-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func model(root: URL, calls: Calls, policy: StudioAutosaveSchedule.Policy = .standard,
                       background: StudioBackgroundActivity = .application) -> StudioModel {
        StudioModel(autosavePolicy: policy, storageRoot: root, responseInterceptor: { request, response in
            let command = request["command"] as? String
            if command == "save", request["recovery"] as? Bool == true { calls.recoverySaves += 1 }
            if command == "settings" { calls.settings += 1 }
            if command == "new_project" { calls.replacements += 1 }
            return response
        }, backgroundActivity: background)
    }
    private func record(_ root: URL) throws -> [String: String] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("last-project.json"))) as? [String: String])
    }
    private func wait(timeout: TimeInterval = 8, _ condition: @escaping () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition())
    }

    func testSupportedDraftIsAcknowledgedBeforeIdleJournalPersistsAndIsNeverReplayed() async throws {
        let root = storage(), calls = Calls()
        let model = model(root: root, calls: calls, policy: .init(idle: 0.3, maximum: 2))
        await model.start(); await model.openSample()
        let before = calls.recoverySaves, settingsBefore = calls.settings
        let pointer = try Data(contentsOf: root.appendingPathComponent("last-project.json"))
        let draft = StudioSettingsDraft()
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        draft.setValue("0.16", for: "layer_height")
        let result = await model.updateSettings(draft)
        guard case .committed(let saved, let warning) = result else { return XCTFail("The native setting must commit once") }
        XCTAssertFalse(saved); XCTAssertNil(warning); XCTAssertFalse(draft.hasChanges)
        XCTAssertEqual(draft.baseline["layer_height"], "0.16")
        XCTAssertTrue(model.dirty); XCTAssertEqual(calls.recoverySaves, before)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("last-project.json")), pointer)
        try await wait { !model.dirty }
        XCTAssertEqual(calls.settings, settingsBefore + 1); XCTAssertEqual(calls.recoverySaves, before)
        XCTAssertNotNil(try record(root)["poses"])
        let reopened = StudioModel(storageRoot: root)
        await reopened.start()
        XCTAssertNil(reopened.error); XCTAssertEqual(reopened.effectiveSettings["layer_height"], "0.16")
    }

    func testFailedJournalBlocksReplacementAllowsVerifiedExportAndTimerRetriesWithoutReplayingEdit() async throws {
        let root = storage(), calls = Calls()
        let model = model(root: root, calls: calls, policy: .init(idle: 0.2, maximum: 2))
        await model.start(); await model.openSample()
        let before = calls.recoverySaves, project = model.historyProjectID
        let settingsBefore = calls.settings, replacementsBefore = calls.replacements
        let pointer = root.appendingPathComponent("last-project.json"), retained = root.appendingPathComponent("retained-pointer.json")
        let bytes = try Data(contentsOf: pointer)
        try FileManager.default.moveItem(at: pointer, to: retained)
        try FileManager.default.createDirectory(at: pointer, withIntermediateDirectories: false)
        try Data([1]).write(to: pointer.appendingPathComponent("blocker"))
        _ = await model.updateSettings(["layer_height": "0.16"])
        try await wait { model.error != nil }
        XCTAssertTrue(model.dirty); XCTAssertEqual(calls.settings, settingsBefore + 1)
        XCTAssertEqual(try Data(contentsOf: retained), bytes)
        await model.newProject()
        XCTAssertEqual(model.historyProjectID, project); XCTAssertTrue(model.hasObjects)
        XCTAssertTrue(model.dirty); XCTAssertEqual(calls.replacements, replacementsBefore)
        await model.prepareProjectExport()
        XCTAssertNil(model.error); XCTAssertTrue(model.dirty)
        let export = try XCTUnwrap(model.exportItem)
        XCTAssertEqual(export.type, .studioProject)
        // Opening the verified 3MF proves it contains the committed setting;
        // merely preparing an export is not a successful Files destination save.
        let exportCheck = StudioModel(autosavePolicy: .immediate, storageRoot: storage())
        let exportedURL = try XCTUnwrap(export.document.url)
        await exportCheck.start(); await exportCheck.open(url: exportedURL)
        XCTAssertNil(exportCheck.error); XCTAssertEqual(exportCheck.effectiveSettings["layer_height"], "0.16")
        XCTAssertTrue(model.changedSinceExport)

        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.moveItem(at: retained, to: pointer)
        // The existing failed timer owns a ten-second retry. Do not manually
        // flush or issue another edit: either would mask a missing retry.
        try await wait(timeout: 15) { !model.dirty }
        XCTAssertEqual(calls.settings, settingsBefore + 1); XCTAssertEqual(calls.replacements, replacementsBefore)
        XCTAssertEqual(calls.recoverySaves, before,
                       "The action lane flushes the journal before replacement or export; neither retries the edit or requires a full snapshot.")
        let reopened = StudioModel(storageRoot: root)
        await reopened.start()
        XCTAssertNil(reopened.error); XCTAssertEqual(reopened.historyProjectID, project)
        XCTAssertEqual(reopened.effectiveSettings["layer_height"], "0.16")
    }

    func testBackgroundFlushAndProjectReplacementKeepLatestJournalAndRetireOldTimer() async throws {
        final class Activity: @unchecked Sendable { var begins = 0; var ends = 0 }
        let root = storage(), calls = Calls(), activity = Activity()
        let background = StudioBackgroundActivity(begin: { _, _ in
            activity.begins += 1; return UIBackgroundTaskIdentifier(rawValue: 84)
        }, end: { _ in activity.ends += 1 })
        let model = model(root: root, calls: calls, policy: .init(idle: 0.5, maximum: 2), background: background)
        await model.start(); await model.openSample()
        let before = calls.recoverySaves, project = model.historyProjectID
        _ = await model.updateSettings(["layer_height": "0.16"])
        model.enteredBackground()
        try await wait { activity.ends == 1 }
        XCTAssertEqual(activity.begins, 1); XCTAssertFalse(model.dirty)
        XCTAssertEqual(calls.recoverySaves, before); XCTAssertNotNil(try record(root)["poses"])
        _ = await model.updateSettings(["layer_height": "0.18"])
        await model.newProject()
        XCTAssertNil(model.error); XCTAssertNotEqual(model.historyProjectID, project); XCTAssertFalse(model.hasObjects)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("last-project.json").path))
        let replacements = calls.replacements
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertEqual(calls.replacements, replacements)
        XCTAssertEqual(calls.recoverySaves, before,
                       "The action lane flushes the latest journal before replacing the project; the retired timer adds nothing.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("last-project.json").path),
                       "The replaced project's timer cannot republish its recovery pointer")
        let retained = try XCTUnwrap(model.libraryProjects.first { $0.id == project })
        let opened = await model.openLibraryProject(retained)
        XCTAssertTrue(opened)
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.18")
    }

    func testPendingSupportedEditUndoRedoUpgradesRecoveryAndRestoresLatestPoseAndSetting() async throws {
        let root = storage(), calls = Calls(), model = model(root: root, calls: calls)
        await model.start(); await model.openSample()
        let original = model.effectiveSettings["layer_height"], before = calls.recoverySaves
        _ = await model.updateSettings(["layer_height": "0.16"])
        await model.undo()
        XCTAssertNil(model.error); XCTAssertEqual(model.effectiveSettings["layer_height"], original)
        await model.redo()
        XCTAssertNil(model.error); XCTAssertEqual(model.effectiveSettings["layer_height"], "0.16")
        let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
        var offset = instance.offset; offset[0] += 4
        let moved = await model.transform(.init(objectID: object.id, instanceID: instance.id,
            offset: offset, rotation: instance.rotation, scale: instance.scale))
        XCTAssertTrue(moved)
        XCTAssertTrue(model.dirty); XCTAssertEqual(calls.recoverySaves, before)
        let flushed = await model.flushAutosave()
        XCTAssertTrue(flushed)
        XCTAssertEqual(calls.recoverySaves, before + 1, "Undo/Redo cannot rely on the older native checkpoint")
        XCTAssertNil(try record(root)["poses"])
        let reopened = StudioModel(storageRoot: root)
        await reopened.start()
        XCTAssertNil(reopened.error); XCTAssertEqual(reopened.effectiveSettings["layer_height"], "0.16")
        XCTAssertEqual(try XCTUnwrap(reopened.objects.first?.instances.first).offset[0], offset[0], accuracy: 0.001)
    }
}
