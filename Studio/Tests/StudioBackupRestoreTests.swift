import Synchronization
import CryptoKit
import Foundation
import XCTest
@testable import Studio

/// Storage tests use opaque archive bytes: this validates preservation and
/// transactional recovery, not native geometry or slicer compatibility.
final class StudioBackupRestoreTests: XCTestCase {
    private let manager = FileManager.default
    private func folder(_ name: String) throws -> URL {
        let parent = ProcessInfo.processInfo.environment["STUDIO_BACKUP_TEST_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? manager.temporaryDirectory
        let root = parent.appendingPathComponent("Restore-" + name + "-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private func record(root: URL, title: String, deleted: Bool = false) throws -> StudioLibraryProject {
        try manager.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
        let id = UUID(), archive = UUID()
        let bytes = Data(("opaque archive " + archive.uuidString).utf8)
        try bytes.write(to: root.appendingPathComponent("Projects/" + archive.uuidString + ".3mf"))
        let version = StudioProjectVersion(id: archive, projectID: id, title: title,
            created: Date(timeIntervalSince1970: 1_800_000_000), objectCount: 1, checkpoint: true, triangles: [])
        try StudioProjectHistory.write(version, root: root)
        try StudioProjectLibrary.publish(version, root: root)
        let project = try StudioProjectLibrary.read(id, root: root)
        if deleted { _ = try StudioProjectLibrary.delete(project, root: root) }
        return project
    }
    private func backup(_ source: URL) throws -> URL {
        try StudioProjectBackup.create(root: source, destination: folder("backups"))
    }
    private func storedBytes(_ root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for top in ["Library", "Projects"] {
            let base = root.appendingPathComponent(top)
            if let files = manager.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey]) {
                for case let file as URL in files where (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
                    result[String(file.path.dropFirst(root.path.count + 1))] = try Data(contentsOf: file)
                }
            }
        }
        if manager.fileExists(atPath: root.appendingPathComponent("last-project.json").path) {
            result["last-project.json"] = try Data(contentsOf: root.appendingPathComponent("last-project.json"))
        }
        return result
    }
    private func requirePreserved(_ before: [String: Data], root: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        for (name, data) in before {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), data, name, file: file, line: line)
        }
    }

    func testRestoreCopiesPreserveExistingProjectsPointerHistoryAndDeletedState() throws {
        let source = try folder("source"), destination = try folder("destination")
        let original = try record(root: source, title: "My project")
        _ = try record(root: source, title: "Removed", deleted: true)
        _ = try record(root: destination, title: "My project")
        let pointer = Data("{\"currentWorkspace\":\"untouched\"}".utf8)
        try pointer.write(to: destination.appendingPathComponent("last-project.json"))
        let old = try storedBytes(destination), sourceBefore = try storedBytes(source)
        let archive = try backup(source)
        let plan = try StudioBackupRestore.prepare(source: archive, root: destination)
        XCTAssertEqual(plan.projects, 1); XCTAssertEqual(plan.deletedProjects, 1); XCTAssertEqual(plan.versions, 2)
        XCTAssertEqual(try storedBytes(destination), old, "Checking alone must not publish projects")
        let result = try StudioBackupRestore.commit(plan, root: destination)
        XCTAssertEqual(result.projects, 1)
        try requirePreserved(old, root: destination)
        XCTAssertEqual(try storedBytes(source), sourceBefore)
        let restored = try XCTUnwrap(StudioProjectLibrary.list(root: destination).first { $0.title == "My project (Restored)" })
        XCTAssertNotEqual(restored.id, original.id)
        XCTAssertNil(restored.fileBookmark)
        XCTAssertTrue(restored.changedSinceExport)
        XCTAssertEqual(try Data(contentsOf: StudioProjectLibrary.archive(restored, root: destination)),
                       try Data(contentsOf: StudioProjectLibrary.archive(original, root: source)))
        let history = try StudioProjectHistory.list(root: destination, projectID: restored.id)
        XCTAssertEqual(history.count, 1); XCTAssertTrue(history[0].checkpoint)
        XCTAssertEqual(try StudioProjectLibrary.deletedProjects(root: destination).count, 1)
        _ = try StudioBackupRestore.commit(plan, root: destination)
        XCTAssertEqual(try StudioProjectLibrary.list(root: destination).count, 2, "A repeated commit is idempotent")
    }

    func testLatestPosePointerSurvivesFailedOriginalLibraryPublication() throws {
        let source = try folder("pose-source"), destination = try folder("pose-destination")
        let project = try record(root: source, title: "Moved")
        let bytes = try Data(contentsOf: StudioProjectLibrary.archive(project, root: source)), state = UUID()
        let poses = try XCTUnwrap(StudioTranslationRecovery.Journal(baseSHA256: digest(bytes), objects: [
            .init(name: "Part", volumeCount: 1, instances: [.init(deltaMM: [7, 2, 0])])
        ]).encoded())
        try StudioProjectHistory.writeTranslated(id: state, projectID: project.id, title: project.title,
            created: project.modified.addingTimeInterval(10), objectCount: 1, triangles: [], baseArchiveID: project.archiveID, poses: poses, root: source)
        // Library remains old, exactly as after its publication fails.
        let pointer = ["projectID": project.id.uuidString, "baseArchive": project.archiveID.uuidString,
                       "snapshotID": state.uuidString, "title": project.title, "poses": poses.base64EncodedString(),
                       "path": "Projects/" + project.archiveID.uuidString + ".3mf"]
        try JSONSerialization.data(withJSONObject: pointer).write(to: source.appendingPathComponent("last-project.json"))
        let plan = try StudioBackupRestore.prepare(source: backup(source), root: destination)
        _ = try StudioBackupRestore.commit(plan, root: destination)
        let restored = try XCTUnwrap(StudioProjectLibrary.list(root: destination).first)
        XCTAssertEqual(restored.poses, poses)
        XCTAssertNotEqual(restored.snapshotID, state)
        XCTAssertEqual(try StudioProjectHistory.list(root: destination, projectID: restored.id).count, 2)
        XCTAssertFalse(manager.fileExists(atPath: destination.appendingPathComponent("last-project.json").path), "Restore does not replace the open workspace")
    }

    func testEmptyProjectSetupSurvivesRestore() throws {
        let source = try folder("empty-source"), destination = try folder("empty-destination")
        let project = try record(root: source, title: "Empty settings")
        let setup = try JSONSerialization.data(withJSONObject: ["schema_version": 1, "config": ["layer_height": "0.28"], "selection": [:]] as [String: Any])
        try StudioProjectLibrary.publishEmpty(id: project.id, title: project.title, baseArchiveID: project.archiveID,
            root: source, fileBookmark: nil, setup: setup)
        let pointer = ["empty": "1", "projectID": project.id.uuidString, "baseArchive": project.archiveID.uuidString,
                       "title": project.title, "path": "Projects/" + project.archiveID.uuidString + ".3mf", "setup": setup.base64EncodedString()]
        try JSONSerialization.data(withJSONObject: pointer).write(to: source.appendingPathComponent("last-project.json"))
        let plan = try StudioBackupRestore.prepare(source: backup(source), root: destination)
        _ = try StudioBackupRestore.commit(plan, root: destination)
        let restored = try XCTUnwrap(StudioProjectLibrary.list(root: destination).first)
        XCTAssertTrue(restored.isEmpty); XCTAssertEqual(restored.emptySetup, setup)
    }

    func testInterruptedPublicationFinishesWithoutReplacingExistingFiles() throws {
        enum Interrupted: Error { case simulated }
        let source = try folder("crash-source")
        _ = try record(root: source, title: "One"); _ = try record(root: source, title: "Two", deleted: true)
        let archive = try backup(source)
        // Four history files and two atomic Library directories.
        for boundary in 1...6 {
            let destination = try folder("crash-\(boundary)")
            _ = try record(root: destination, title: "Existing")
            let before = try storedBytes(destination)
            let plan = try StudioBackupRestore.prepare(source: archive, root: destination)
            XCTAssertThrowsError(try StudioBackupRestore.commit(plan, root: destination, afterPublish: { count in
                if count == boundary { throw Interrupted.simulated }
            }))
            try requirePreserved(before, root: destination)
            // Actual startup order: derived-cache sweep must preserve restore
            // journals/payload before Home attempts recovery.
            StudioModel.sweepStorage(root: destination)
            try StudioBackupRestore.recoverInterrupted(root: destination)
            XCTAssertEqual(try StudioProjectLibrary.list(root: destination).count, 2)
            XCTAssertEqual(try StudioProjectLibrary.deletedProjects(root: destination).count, 1)
            try StudioBackupRestore.recoverInterrupted(root: destination)
            try requirePreserved(before, root: destination)
        }
    }

    func testCompletedJournalRecoveryDoesNotUndoLaterUserEdits() throws {
        let source = try folder("complete-source"), destination = try folder("complete-destination")
        _ = try record(root: source, title: "Original")
        let plan = try StudioBackupRestore.prepare(source: backup(source), root: destination)
        _ = try StudioBackupRestore.commit(plan, root: destination)
        let restored = try XCTUnwrap(StudioProjectLibrary.list(root: destination).first)
        try StudioProjectLibrary.rename(restored.id, title: "Edited after restore", root: destination)
        // Simulate a journal directory entry surviving after the durable completion receipt.
        let completed = destination.appendingPathComponent("RestoreStaging/" + plan.id.uuidString + "/completed.json")
        let journal = destination.appendingPathComponent("RestoreTransactions/" + plan.id.uuidString + ".json")
        try manager.copyItem(at: completed, to: journal)
        try StudioBackupRestore.recoverInterrupted(root: destination)
        XCTAssertEqual(try StudioProjectLibrary.read(restored.id, root: destination).title, "Edited after restore")
    }

    func testCorruptFileDuplicateIndexAndTraversalFailBeforePublication() throws {
        for kind in ["digest", "duplicate", "caseDuplicate", "traversal", "duplicateJSONKey", "symlink", "symlinkDirectory"] {
            let source = try folder("bad-source-" + kind), destination = try folder("bad-destination-" + kind)
            _ = try record(root: source, title: "Fixture")
            _ = try record(root: destination, title: "Existing")
            let before = try storedBytes(destination), archive = try backup(source)
            let indexURL = archive.appendingPathComponent("backup-index.json")
            let data = try Data(contentsOf: indexURL)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var files = try XCTUnwrap(json["files"] as? [[String: String]])
            let entry = try XCTUnwrap(files.first { $0["path"]?.hasPrefix("Projects/") == true && $0["path"]?.hasSuffix(".3mf") == true })
            let target = archive.appendingPathComponent(try XCTUnwrap(entry["path"]))
            switch kind {
            case "digest": try Data("changed".utf8).write(to: target)
            case "duplicate": files.append(entry)
            case "caseDuplicate": var changed = entry; changed["path"] = changed["path"]?.lowercased(); files.append(changed)
            case "traversal": var changed = entry; changed["path"] = "Projects/../escape.3mf"; files.append(changed)
            case "duplicateJSONKey":
                let raw = try XCTUnwrap(String(data: data, encoding: .utf8))
                try Data(("{\"format\":1," + raw.dropFirst()).utf8).write(to: indexURL)
            case "symlink":
                try manager.removeItem(at: target)
                try manager.createSymbolicLink(at: target, withDestinationURL: source.appendingPathComponent(entry["path"]!))
            default:
                let projects = archive.appendingPathComponent("Projects")
                try manager.removeItem(at: projects)
                try manager.createSymbolicLink(at: projects, withDestinationURL: source.appendingPathComponent("Projects"))
            }
            if ["duplicate", "caseDuplicate", "traversal"].contains(kind) {
                json["files"] = files
                try JSONSerialization.data(withJSONObject: json).write(to: indexURL)
            }
            XCTAssertThrowsError(try StudioBackupRestore.prepare(source: archive, root: destination), kind)
            XCTAssertEqual(try storedBytes(destination), before, kind)
        }
    }

    func testPreparedPayloadTamperingAndDestinationCollisionAreRefused() throws {
        for kind in ["tamper", "collision"] {
            let source = try folder("prepared-source-" + kind), destination = try folder("prepared-destination-" + kind)
            _ = try record(root: source, title: "Fixture")
            let plan = try StudioBackupRestore.prepare(source: backup(source), root: destination)
            let entry = try XCTUnwrap(plan.payload.first { $0.path.hasPrefix("Projects/") })
            let path = kind == "tamper" ? destination.appendingPathComponent("RestoreStaging/" + plan.id.uuidString + "/payload/" + entry.path)
                : destination.appendingPathComponent(entry.path)
            try manager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            let evidence = Data("keep this exact value".utf8); try evidence.write(to: path)
            XCTAssertThrowsError(try StudioBackupRestore.commit(plan, root: destination))
            XCTAssertEqual(try Data(contentsOf: path), evidence)
            XCTAssertTrue(try StudioProjectLibrary.list(root: destination).isEmpty)
        }
    }

    func testCancelPreparedRestoreAndDuplicateCommitKeepSourceBackup() throws {
        let source = try folder("cancel-source"), destination = try folder("cancel-destination")
        _ = try record(root: source, title: "Fixture")
        let archive = try backup(source), before = try storedBytes(source)
        let plan = try StudioBackupRestore.prepare(source: archive, root: destination)
        try StudioBackupRestore.discardPrepared(plan, root: destination)
        XCTAssertTrue(try StudioProjectLibrary.list(root: destination).isEmpty)
        XCTAssertEqual(try storedBytes(source), before)
        XCTAssertTrue(manager.fileExists(atPath: archive.appendingPathComponent("backup-index.json").path))
        XCTAssertThrowsError(try StudioBackupRestore.commit(plan, root: destination))
    }
    func testConcurrentDuplicateCommitPublishesOnlyOneRestoredCopy() throws {
        let source = try folder("parallel-source")
        _ = try record(root: source, title: "Fixture")
        let archive = try backup(source)
        for _ in 0..<10 {
            let destination = try folder("parallel-destination")
            let plan = try StudioBackupRestore.prepare(source: archive, root: destination)
            let failures = Mutex([String]())
            DispatchQueue.concurrentPerform(iterations: 2) { _ in
                do { _ = try StudioBackupRestore.commit(plan, root: destination) }
                catch { failures.withLock { $0.append(error.localizedDescription) } }
            }
            let failureMessages = failures.withLock { $0 }
            XCTAssertTrue(failureMessages.isEmpty, failureMessages.joined(separator: "; "))
            XCTAssertEqual(try StudioProjectLibrary.list(root: destination).count, 1)
        }
    }

    func testEscapedDuplicateProjectKeyIsRejectedDespiteMatchingChecksum() throws {
        let source = try folder("duplicate-metadata-source"), destination = try folder("duplicate-metadata-destination")
        let project = try record(root: source, title: "Fixture")
        let archive = try backup(source), relative = "Library/" + project.id.uuidString + "/project.json"
        let file = archive.appendingPathComponent(relative)
        let original = try XCTUnwrap(String(data: Data(contentsOf: file), encoding: .utf8))
        let changed = Data(("{\"\\u0069d\":\"" + project.id.uuidString + "\"," + original.dropFirst()).utf8)
        try changed.write(to: file)
        let index = archive.appendingPathComponent("backup-index.json")
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
        var files = try XCTUnwrap(value["files"] as? [[String: String]])
        let position = try XCTUnwrap(files.firstIndex { $0["path"] == relative })
        files[position]["sha256"] = digest(changed); value["files"] = files
        try JSONSerialization.data(withJSONObject: value).write(to: index)
        XCTAssertThrowsError(try StudioBackupRestore.prepare(source: archive, root: destination))
        XCTAssertTrue(try storedBytes(destination).isEmpty)
    }


    func testRetryAfterPartialPublicationFinishesSamePlan() throws {
        enum Interrupted: Error { case simulated }
        for boundary in 1...3 {
            let source = try folder("retry-source"), destination = try folder("retry-destination")
            _ = try record(root: source, title: "Fixture")
            let plan = try StudioBackupRestore.prepare(source: backup(source), root: destination)
            XCTAssertThrowsError(try StudioBackupRestore.commit(plan, root: destination, afterPublish: { count in
                if count == boundary { throw Interrupted.simulated }
            }))
            _ = try StudioBackupRestore.commit(plan, root: destination)
            XCTAssertEqual(try StudioProjectLibrary.list(root: destination).count, 1)
        }
    }

    func testInterruptedReceiptWritesNeverPublishPartialAuthoritativeJSON() throws {
        enum Interrupted: Error { case simulated }
        for boundary in 1...2 {
            let source = try folder("receipt-source"), destination = try folder("receipt-destination")
            _ = try record(root: source, title: "Fixture")
            let plan = try StudioBackupRestore.prepare(source: backup(source), root: destination)
            var receipts = 0
            XCTAssertThrowsError(try StudioBackupRestore.commit(plan, root: destination, beforeReceiptPublish: { temporary in
                receipts += 1
                if receipts == boundary {
                    try Data("{\"incomplete\":".utf8).write(to: temporary)
                    throw Interrupted.simulated
                }
            }))
            StudioModel.sweepStorage(root: destination)
            try StudioBackupRestore.recoverInterrupted(root: destination)
            _ = try StudioBackupRestore.commit(plan, root: destination)
            XCTAssertEqual(try StudioProjectLibrary.list(root: destination).count, 1)
            let receipt = destination.appendingPathComponent("RestoreStaging/" + plan.id.uuidString + "/completed.json")
            XCTAssertEqual(try JSONDecoder().decode(StudioBackupRestore.Plan.self, from: Data(contentsOf: receipt)), plan)
        }
    }

    func testHistoricalPoseRequiresItsOwnMatchingArchive() throws {
        let source = try folder("history-pose-source"), destination = try folder("history-pose-destination")
        let project = try record(root: source, title: "Fixture")
        let poses = try XCTUnwrap(StudioTranslationRecovery.Journal(baseSHA256: String(repeating: "a", count: 64), objects: [
            .init(name: "Part", volumeCount: 1, instances: [.init(deltaMM: [1, 0, 0])])
        ]).encoded())
        try StudioProjectHistory.writeTranslated(id: UUID(), projectID: project.id, title: project.title,
            created: project.modified.addingTimeInterval(-10), objectCount: 1, triangles: [],
            baseArchiveID: project.archiveID, poses: poses, root: source)
        XCTAssertThrowsError(try StudioBackupRestore.prepare(source: backup(source), root: destination))
        XCTAssertTrue(try storedBytes(destination).isEmpty)
    }

}
