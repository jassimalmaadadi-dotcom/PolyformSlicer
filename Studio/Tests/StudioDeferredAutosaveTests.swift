import XCTest
import UIKit
@testable import Studio

@MainActor final class StudioDeferredAutosaveTests: XCTestCase {
    private func storage() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioDeferred-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testArrangeCoalescesFullSaveAndFlushRestartsLatestDocument() async throws {
        let root = storage()
        var saves = 0
        let model = StudioModel(storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { saves += 1 }
            return response
        })
        await model.start(); await model.openSample()
        XCTAssertNil(model.error)
        let before = saves
        let pointer = root.appendingPathComponent("last-project.json")
        let oldPointer = try Data(contentsOf: pointer)
        await model.addPlate(); XCTAssertEqual(model.plateLayout.count, 2)
        await model.arrangeAll(); XCTAssertNil(model.error); XCTAssertEqual(model.plateLayout.count, 1)
        XCTAssertTrue(model.dirty); XCTAssertEqual(saves, before)
        XCTAssertEqual(try Data(contentsOf: pointer), oldPointer)
        let vertices = model.meshes.flatMap(\.vertices), settings = model.effectiveSettings
        let success = await model.flushAutosave()
        XCTAssertTrue(success); XCTAssertFalse(model.dirty); XCTAssertEqual(saves, before + 1)
        let restarted = StudioModel(storageRoot: root)
        await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertEqual(restarted.plateLayout.count, 1)
        XCTAssertEqual(studioSettingsDifference(settings, restarted.effectiveSettings), [], "Settings changed across save and restart")
        let replayed = restarted.meshes.flatMap(\.vertices)
        XCTAssertEqual(vertices.count, replayed.count)
        for (a, b) in zip(vertices, replayed) { XCTAssertEqual(a, b, accuracy: 0.002) }
    }

    func testLayerAndMoveCoalesceJournalAndRestoreLatest() async throws {
        let root = storage()
        var saves = 0
        let model = StudioModel(storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { saves += 1 }
            return response
        })
        await model.start(); await model.openSample()
        let pointer = root.appendingPathComponent("last-project.json")
        let before = try Data(contentsOf: pointer), savesBefore = saves
        let first = await model.updateSettings(["layer_height": "0.16"])
        guard case .committed(let saved, let warning) = first else { return XCTFail("Layer change must commit") }
        XCTAssertFalse(saved); XCTAssertNil(warning)
        let object = try XCTUnwrap(model.selectedObject), instance = try XCTUnwrap(object.instances.first)
        let offset = [instance.offset[0] + 4, instance.offset[1], instance.offset[2]]
        let moved = await model.transform(.init(objectID: object.id, instanceID: instance.id, offset: offset,
                                                rotation: instance.rotation, scale: instance.scale))
        XCTAssertTrue(moved)
        XCTAssertTrue(model.dirty); XCTAssertEqual(saves, savesBefore)
        XCTAssertEqual(try Data(contentsOf: pointer), before)
        let flushed = await model.flushAutosave()
        XCTAssertTrue(flushed); XCTAssertFalse(model.dirty); XCTAssertEqual(saves, savesBefore)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: pointer)) as? [String: String])
        XCTAssertNotNil(record["poses"])
        let restarted = StudioModel(storageRoot: root)
        await restarted.start(); XCTAssertNil(restarted.error)
        XCTAssertEqual(restarted.effectiveSettings["layer_height"], "0.16")
        XCTAssertEqual(try XCTUnwrap(restarted.objects.first?.instances.first).offset[0], offset[0], accuracy: 0.001)
    }

    func testJournalThenUnsupportedSettingsUpgradesToFullSave() async throws {
        let root = storage()
        var saves = 0
        let model = StudioModel(storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { saves += 1 }
            return response
        })
        await model.start(); await model.openSample()
        let baseline = saves
        _ = await model.updateSettings(["layer_height": "0.16"])
        _ = await model.updateSettings(["wall_loops": "5"])
        XCTAssertNil(model.error); XCTAssertTrue(model.dirty); XCTAssertEqual(saves, baseline)
        let flushed = await model.flushAutosave()
        XCTAssertTrue(flushed); XCTAssertEqual(saves, baseline + 1)
        let restarted = StudioModel(storageRoot: root)
        await restarted.start(); XCTAssertNil(restarted.error)
        XCTAssertEqual(restarted.effectiveSettings["layer_height"], "0.16")
        XCTAssertEqual(restarted.effectiveSettings["wall_loops"], "5")
    }

    func testDeferredJournalWithDamagedBaseFallsBackToFullSave() async throws {
        let root = storage()
        var saves = 0
        let model = StudioModel(storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { saves += 1 }
            return response
        })
        await model.start(); await model.openSample()
        let pointer = root.appendingPathComponent("last-project.json")
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: pointer)) as? [String: String])
        let path = try XCTUnwrap(record["path"])
        let baseline = saves
        _ = await model.updateSettings(["layer_height": "0.16"])
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent(path))
        try handle.seekToEnd(); try handle.write(contentsOf: Data([0])); try handle.close()
        let flushed = await model.flushAutosave()
        XCTAssertTrue(flushed); XCTAssertEqual(saves, baseline + 1); XCTAssertFalse(model.dirty)
        let restarted = StudioModel(storageRoot: root)
        await restarted.start(); XCTAssertNil(restarted.error)
        XCTAssertEqual(restarted.effectiveSettings["layer_height"], "0.16")
    }

    func testSettingsAndUndoRemainPendingUntilSavingVersion() async throws {
        let root = storage()
        var saves = 0
        let model = StudioModel(storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { saves += 1 }
            return response
        })
        await model.start(); await model.openSample()
        let baseline = saves
        let result = await model.updateSettings(["wall_loops": "5"])
        guard case .committed(let saved, let warning) = result else { return XCTFail("Settings must commit") }
        XCTAssertFalse(saved); XCTAssertNil(warning); XCTAssertTrue(model.dirty); XCTAssertEqual(saves, baseline)
        await model.undo(); XCTAssertNil(model.error); XCTAssertTrue(model.dirty); XCTAssertEqual(saves, baseline)
        let savedVersion = await model.saveProjectVersion()
        XCTAssertTrue(savedVersion)
        XCTAssertNil(model.error); XCTAssertFalse(model.dirty); XCTAssertEqual(saves, baseline + 1)
    }

    func testFailedRecoveryStillAllowsVerifiedSaveCopy() async throws {
        let root = storage()
        final class Failure { var armed = false }
        let failure = Failure()
        let model = StudioModel(storageRoot: root, responseInterceptor: { request, response in
            if failure.armed, request["command"] as? String == "save", request["recovery"] as? Bool == true {
                return ["success": false, "error": "Injected recovery failure"]
            }
            return response
        })
        await model.start(); await model.openSample()
        let pointer = root.appendingPathComponent("last-project.json")
        let old = try Data(contentsOf: pointer)
        await model.addPlate(); failure.armed = true
        let first = await model.flushAutosave()
        XCTAssertFalse(first); XCTAssertTrue(model.dirty)
        await model.prepareProjectExport()
        XCTAssertNil(model.error); XCTAssertNotNil(model.exportItem)
        XCTAssertTrue(model.dirty); XCTAssertEqual(try Data(contentsOf: pointer), old)
        failure.armed = false
        let retried = await model.flushAutosave()
        XCTAssertTrue(retried); XCTAssertFalse(model.dirty)
    }

    func testSuccessfulRetryClearsOnlyItsOwnedFailure() async throws {
        for replaceError in [false, true] {
            let root = storage()
            final class Failure { var armed = false }
            let failure = Failure()
            let model = StudioModel(storageRoot: root, responseInterceptor: { request, response in
                if failure.armed, request["command"] as? String == "save", request["recovery"] as? Bool == true {
                    return ["success": false, "error": "Injected recovery failure"]
                }
                return response
            })
            await model.start(); await model.openSample(); await model.addPlate()
            failure.armed = true
            let failed = await model.flushAutosave()
            XCTAssertFalse(failed); XCTAssertTrue(model.dirty)
            let failureText = try XCTUnwrap(model.error)
            if replaceError {
                // Even an identical later error belongs to its new publisher.
                model.error = failureText
            }
            failure.armed = false
            let retried = await model.flushAutosave()
            XCTAssertTrue(retried); XCTAssertFalse(model.dirty)
            if replaceError { XCTAssertEqual(model.error, failureText) }
            else { XCTAssertNil(model.error) }
        }
    }

    func testIdleTimerCoalescesSettingsAndRestoresLatest() async throws {
        let root = storage()
        var saves = 0
        let model = StudioModel(autosavePolicy: .init(idle: 2, maximum: 10), storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { saves += 1 }
            return response
        })
        await model.start(); await model.openSample()
        let before = saves
        _ = await model.updateSettings(["wall_loops": "5"])
        _ = await model.updateSettings(["top_shell_layers": "6"])
        XCTAssertNil(model.error); XCTAssertTrue(model.dirty); XCTAssertEqual(saves, before)
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while model.dirty && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertFalse(model.dirty); XCTAssertEqual(saves, before + 1); XCTAssertNil(model.error)
        let restarted = StudioModel(storageRoot: root)
        await restarted.start()
        XCTAssertNil(restarted.error)
        XCTAssertEqual(restarted.effectiveSettings["wall_loops"], "5")
        XCTAssertEqual(restarted.effectiveSettings["top_shell_layers"], "6")
    }

    func testBackgroundPendingSaveUsesAndReleasesSeparateLease() async throws {
        final class Activity: @unchecked Sendable { var begins = 0; var ends = 0 }
        let activity = Activity(), root = storage()
        let background = StudioBackgroundActivity(begin: { _, _ in
            activity.begins += 1; return UIBackgroundTaskIdentifier(rawValue: 42)
        }, end: { _ in activity.ends += 1 })
        let model = StudioModel(storageRoot: root, backgroundActivity: background)
        await model.start(); await model.openSample(); await model.addPlate()
        XCTAssertTrue(model.dirty)
        model.enteredBackground()
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while activity.ends == 0 && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(activity.begins, 1); XCTAssertEqual(activity.ends, 1)
        XCTAssertFalse(model.dirty); XCTAssertNil(model.error)
    }

    func testFailedFlushBlocksReplacementAndRetainsPointerForRetry() async throws {
        let root = storage()
        final class Failure { var armed = false }
        let failure = Failure()
        let model = StudioModel(storageRoot: root, responseInterceptor: { request, response in
            if failure.armed, request["command"] as? String == "save", request["recovery"] as? Bool == true {
                return ["success": false, "error": "Injected recovery failure"]
            }
            return response
        })
        await model.start(); await model.openSample()
        let pointer = root.appendingPathComponent("last-project.json")
        let before = try Data(contentsOf: pointer), project = model.historyProjectID
        await model.addPlate(); failure.armed = true
        await model.newProject()
        XCTAssertEqual(model.historyProjectID, project); XCTAssertTrue(model.hasObjects); XCTAssertTrue(model.dirty)
        XCTAssertNotNil(model.error); XCTAssertEqual(try Data(contentsOf: pointer), before)
        failure.armed = false
        let success = await model.flushAutosave()
        XCTAssertTrue(success); XCTAssertFalse(model.dirty)
        XCTAssertNotEqual(try Data(contentsOf: pointer), before)
    }

    func testExplicitImmediatePolicySavesEditsSynchronously() async throws {
        let root = storage()
        var saves = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { saves += 1 }
            return response
        })
        await model.start(); await model.openSample()
        let before = saves
        await model.addPlate()
        XCTAssertNil(model.error); XCTAssertEqual(saves, before + 1); XCTAssertFalse(model.dirty)
    }

    func testReplacementCancelsPendingTimerAfterFlushingOldProject() async throws {
        let root = storage()
        var saves = 0
        let model = StudioModel(autosavePolicy: .init(idle: 0.3, maximum: 1), storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { saves += 1 }
            return response
        })
        await model.start(); await model.openSample(); await model.addPlate()
        let oldProject = model.historyProjectID, before = saves
        await model.newProject()
        XCTAssertNil(model.error); XCTAssertNotEqual(model.historyProjectID, oldProject); XCTAssertFalse(model.hasObjects)
        XCTAssertEqual(saves, before + 1)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(saves, before + 1); XCTAssertFalse(model.hasObjects)
    }

    func testJournalAndEmptyRecoveryRejectMismatchedPathsWithoutChangingPointer() async throws {
        for empty in [false, true] {
            let root = storage()
            let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
            await model.start(); await model.openSample()
            if empty {
                for object in model.objects { await model.delete(object) }
                XCTAssertFalse(model.hasObjects)
            } else {
                let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
                var offset = instance.offset; offset[0] += 1
                let moved = await model.transform(.init(objectID: object.id, instanceID: instance.id,
                    offset: offset, rotation: instance.rotation, scale: instance.scale))
                XCTAssertTrue(moved)
            }
            XCTAssertNil(model.error)
            let pointer = root.appendingPathComponent("last-project.json")
            var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: pointer)) as? [String: String])
            XCTAssertNotNil(record[empty ? "empty" : "poses"])
            record["path"] = "../Projects/" + UUID().uuidString + ".3mf"
            let bytes = try JSONSerialization.data(withJSONObject: record)
            try bytes.write(to: pointer, options: .atomic)
            let recovered = StudioModel(storageRoot: root)
            await recovered.start()
            XCTAssertFalse(recovered.hasObjects)
            XCTAssertTrue(recovered.error?.contains("The last project couldn't be restored") == true)
            XCTAssertEqual(try Data(contentsOf: pointer), bytes)
        }
    }

    private func recoveryFixture(empty: Bool) async throws -> (root: URL, base: URL, pointer: Data) {
        let root = storage(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSample()
        if empty {
            for object in model.objects { await model.delete(object) }
            XCTAssertFalse(model.hasObjects)
        } else {
            let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
            var offset = instance.offset; offset[0] += 1
            let moved = await model.transform(.init(objectID: object.id, instanceID: instance.id,
                offset: offset, rotation: instance.rotation, scale: instance.scale))
            XCTAssertTrue(moved)
        }
        XCTAssertNil(model.error)
        let bytes = try Data(contentsOf: root.appendingPathComponent("last-project.json"))
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: String])
        XCTAssertNotNil(record[empty ? "empty" : "poses"])
        let path = try XCTUnwrap(record["path"])
        return (root, root.appendingPathComponent(path), bytes)
    }

    func testJournalAndEmptyRejectLinkedOrNonregularCheckpointEntries() async throws {
        for empty in [false, true] {
            for scenario in ["parent-link", "broken-parent", "base-link", "broken-base", "base-directory"] {
                let fixture = try await recoveryFixture(empty: empty), manager = FileManager.default
                let projects = fixture.root.appendingPathComponent("Projects", isDirectory: true)
                if scenario.hasSuffix("parent") || scenario == "parent-link" {
                    let retained = fixture.root.appendingPathComponent("RetainedProjects", isDirectory: true)
                    try manager.moveItem(at: projects, to: retained)
                    let destination = scenario == "parent-link" ? retained : fixture.root.appendingPathComponent("missing-parent")
                    try manager.createSymbolicLink(at: projects, withDestinationURL: destination)
                } else {
                    let retained = fixture.root.appendingPathComponent("retained-base.3mf")
                    try manager.moveItem(at: fixture.base, to: retained)
                    if scenario == "base-directory" {
                        try manager.createDirectory(at: fixture.base, withIntermediateDirectories: false)
                    } else {
                        let destination = scenario == "base-link" ? retained : fixture.root.appendingPathComponent("missing-base")
                        try manager.createSymbolicLink(at: fixture.base, withDestinationURL: destination)
                    }
                }
                let recovered = StudioModel(storageRoot: fixture.root)
                await recovered.start()
                XCTAssertFalse(recovered.hasObjects, "\(scenario), empty=\(empty)")
                XCTAssertTrue(recovered.error?.contains("The last project couldn't be restored") == true, "\(scenario), empty=\(empty)")
                XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("last-project.json")), fixture.pointer)
            }
        }
    }

    func testJournalAndEmptyCanRestorePrunedBaseFromLibrary() async throws {
        for empty in [false, true] {
            let fixture = try await recoveryFixture(empty: empty)
            try FileManager.default.removeItem(at: fixture.base)
            let recovered = StudioModel(storageRoot: fixture.root)
            await recovered.start()
            XCTAssertNil(recovered.error, "empty=\(empty)")
            XCTAssertEqual(recovered.hasObjects, !empty)
        }
    }

    func testTimerRefreshesCommittedPoseBeforeSavingNewerRevision() async throws {
        let root = storage()
        final class Failure { var armed = false; var failSnapshot = false; var reconciled = false }
        let failure = Failure()
        let model = StudioModel(autosavePolicy: .init(idle: 1.5, maximum: 10), storageRoot: root, responseInterceptor: { request, response in
            if failure.armed, request["command"] as? String == "transform",
               var document = response["document"] as? [String: Any],
               var objects = document["objects"] as? [[String: Any]], !objects.isEmpty,
               var volumes = objects[0]["volumes"] as? [[String: Any]], !volumes.isEmpty {
                failure.armed = false; failure.failSnapshot = true
                volumes[0]["id"] = "injected-stale-volume"; objects[0]["volumes"] = volumes
                document["objects"] = objects; var changed = response; changed["document"] = document
                return changed
            }
            if failure.failSnapshot, request["command"] as? String == "snapshot" {
                failure.failSnapshot = false; return ["success": false, "error": "Injected refresh failure"]
            }
            if !failure.armed, request["command"] as? String == "snapshot" { failure.reconciled = true }
            return response
        })
        await model.start(); await model.openSample(); await model.addPlate()
        let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
        failure.reconciled = false; failure.armed = true
        var offset = instance.offset; offset[0] += 1
        _ = await model.transform(.init(objectID: object.id, instanceID: instance.id, offset: offset,
                                        rotation: instance.rotation, scale: instance.scale))
        XCTAssertNotNil(model.error); XCTAssertTrue(model.dirty)
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while model.dirty && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(model.dirty); XCTAssertTrue(failure.reconciled, "Timer must refresh before saving a newer revision")
        let expected = model.meshes.flatMap(\.vertices)
        let restarted = StudioModel(storageRoot: root); await restarted.start()
        XCTAssertNil(restarted.error)
        let restored = restarted.meshes.flatMap(\.vertices)
        XCTAssertEqual(expected.count, restored.count)
        for (a, b) in zip(expected, restored) { XCTAssertEqual(a, b, accuracy: 0.002) }
        let nextObject = try XCTUnwrap(restarted.objects.first), nextPose = try XCTUnwrap(nextObject.instances.first)
        var next = nextPose.offset; next[0] += 2
        let moved = await restarted.transform(.init(objectID: nextObject.id, instanceID: nextPose.id, offset: next,
            rotation: nextPose.rotation, scale: nextPose.scale))
        XCTAssertTrue(moved)
        let saved = await restarted.flushAutosave(); XCTAssertTrue(saved)
        let again = StudioModel(storageRoot: root); await again.start()
        XCTAssertNil(again.error); XCTAssertEqual(again.objects.first?.instances.first?.offset[0] ?? .nan, next[0], accuracy: 0.001)
    }

    func testBackgroundDuringInFlightEditFlushesAfterCommit() async throws {
        final class Activity: @unchecked Sendable { var begins = 0; var ends = 0 }
        let activity = Activity(), root = storage()
        let background = StudioBackgroundActivity(begin: { _, _ in
            activity.begins += 1; return UIBackgroundTaskIdentifier(rawValue: 43)
        }, end: { _ in activity.ends += 1 })
        let model = StudioModel(storageRoot: root, backgroundActivity: background)
        await model.start(); await model.openSample()
        var release: CheckedContinuation<Void, Never>?
        let edit = Task {
            try await model.lane.run(.edit, label: "Held edit") {
                await withCheckedContinuation { release = $0 }
                await model.addPlate()
            }
        }
        while release == nil { await Task.yield() }
        model.enteredBackground()
        XCTAssertEqual(activity.begins, 1)
        release?.resume(); try await edit.value
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while activity.ends == 0 && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(activity.ends, 1); XCTAssertFalse(model.dirty)
        let restarted = StudioModel(storageRoot: root); await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertEqual(restarted.plateLayout.count, 2)
    }

    func testFailedDeferredPoseJournalRetriesAndRestoresLatestPose() async throws {
        let root = storage()
        let model = StudioModel(autosavePolicy: .init(idle: 1.5, maximum: 10), storageRoot: root)
        await model.start(); await model.openSample()
        let pointer = root.appendingPathComponent("last-project.json"), previous = try Data(contentsOf: pointer)
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.createDirectory(at: pointer, withIntermediateDirectories: false)
        try Data("block".utf8).write(to: pointer.appendingPathComponent("blocker"))
        let object = try XCTUnwrap(model.objects.first), pose = try XCTUnwrap(object.instances.first)
        var offset = pose.offset; offset[0] += 1
        _ = await model.transform(.init(objectID: object.id, instanceID: pose.id, offset: offset,
                                       rotation: pose.rotation, scale: pose.scale))
        XCTAssertTrue(model.dirty)
        // The accepted pose now waits for the idle save. Observe its actual
        // failed write before repairing storage, so this still exercises retry.
        let failedDeadline = ProcessInfo.processInfo.systemUptime + 8
        while model.error == nil && ProcessInfo.processInfo.systemUptime < failedDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotNil(model.error); XCTAssertTrue(model.dirty)
        try FileManager.default.removeItem(at: pointer); try previous.write(to: pointer, options: .atomic)
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while model.dirty && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(model.dirty)
        let restarted = StudioModel(storageRoot: root); await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertEqual(restarted.objects.first?.instances.first?.offset[0] ?? .nan, offset[0], accuracy: 0.001)
    }
}
