import XCTest
import CryptoKit
@testable import Studio

@MainActor final class StudioProjectBackupTests: XCTestCase {
    func testBackupRetainsLibraryHistoryAndTranslatedState() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("StudioBackupTest-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), destination = base.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let bytes = try Data(contentsOf: StudioModel.sampleFixture)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        var ids: [UUID] = []
        for index in 0..<3 {
            let project = UUID(), archive = UUID(); ids.append(project)
            try bytes.write(to: root.appendingPathComponent("Projects/" + archive.uuidString + ".3mf"))
            let version = StudioProjectVersion(id: archive, projectID: project, title: index == 2 ? String(repeating: "界", count: 110) : "Fixture \(index)", created: Date(), objectCount: 1, checkpoint: false, triangles: [])
            try StudioProjectHistory.write(version, root: root)
            try StudioProjectLibrary.publish(version, root: root)
            if index == 1 {
                let poses = try XCTUnwrap(StudioTranslationRecovery.Journal(baseSHA256: sha, objects: [.init(name: "Container fixture", volumeCount: 1, instances: [.init(deltaMM: [1, 0, 0])])]).encoded())
                try StudioProjectLibrary.publishTranslated(id: project, title: version.title, baseArchiveID: archive, poses: poses, objectCount: 1, triangles: [], root: root, fileBookmark: nil)
            }
        }
        let before = try StudioProjectLibrary.list(root: root)
        let backup = try StudioProjectBackup.create(root: root, destination: destination)
        let restored = base.appendingPathComponent("restored")
        try FileManager.default.createDirectory(at: restored, withIntermediateDirectories: true)
        for directory in ["Library", "Projects"] {
            try FileManager.default.copyItem(at: backup.appendingPathComponent(directory), to: restored.appendingPathComponent(directory))
        }
        XCTAssertEqual(try StudioProjectLibrary.list(root: restored), before)
        XCTAssertNotNil(try StudioProjectLibrary.read(ids[1], root: restored).poses)
        let originalHistory = try StudioProjectHistory.list(root: root)
        let restoredHistory = try StudioProjectHistory.list(root: restored)
        XCTAssertEqual(restoredHistory.map(\.id), originalHistory.map(\.id))
        for version in originalHistory {
            let copy = try XCTUnwrap(StudioProjectHistory.metadata(version.id, root: restored))
            XCTAssertEqual(copy.projectID, version.projectID)
            XCTAssertEqual(copy.poses, version.poses)
            XCTAssertEqual(copy.checkpoint, version.checkpoint)
        }
        XCTAssertEqual(try StudioProjectLibrary.list(root: root), before)
        let index = try JSONDecoder().decode(StudioProjectBackup.Index.self, from: Data(contentsOf: backup.appendingPathComponent("backup-index.json")))
        XCTAssertEqual(index.projects, 3)
        let named = index.files.filter { $0.path.hasPrefix("Named Archives/") }
        XCTAssertEqual(named.count, 3)
        XCTAssertTrue(named.allSatisfy { URL(fileURLWithPath: $0.path).lastPathComponent.utf8.count <= 255 })
        XCTAssertTrue(named.contains { $0.path.contains("界") })
        for entry in index.files {
            let data = try Data(contentsOf: backup.appendingPathComponent(entry.path))
            XCTAssertEqual(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), entry.sha256)
            if !entry.path.hasPrefix("Named Archives/") { XCTAssertEqual(data, try Data(contentsOf: root.appendingPathComponent(entry.path))) }
        }
    }

    func testRecoveryPointerIsIncludedAndControlsFreshness() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("StudioBackupPointer-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), destination = base.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let pointer = root.appendingPathComponent("last-project.json")
        let original = Data("{\"snapshotID\":\"latest\"}".utf8)
        try original.write(to: pointer)
        let backup = try StudioProjectBackup.create(root: root, destination: destination)
        let index = try Data(contentsOf: backup.appendingPathComponent("backup-index.json"))
        XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent("last-project.json")), original)
        XCTAssertTrue(try StudioProjectBackup.matchesCurrent(root: root, indexData: index))
        try Data("{\"snapshotID\":\"newer\"}".utf8).write(to: pointer)
        XCTAssertFalse(try StudioProjectBackup.matchesCurrent(root: root, indexData: index))
    }

    func testBackupRetainsLatestRecoveryWhenLibraryPublishFails() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("StudioBackupFailedPublish-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), destination = base.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let bytes = try Data(contentsOf: StudioModel.sampleFixture)
        let project = UUID(), archive = UUID(), state = UUID()
        try bytes.write(to: root.appendingPathComponent("Projects/" + archive.uuidString + ".3mf"))
        let version = StudioProjectVersion(id: archive, projectID: project, title: "Fixture", created: Date(), objectCount: 1, checkpoint: false, triangles: [])
        try StudioProjectHistory.write(version, root: root)
        try StudioProjectLibrary.publish(version, root: root)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let poses = try XCTUnwrap(StudioTranslationRecovery.Journal(baseSHA256: digest, objects: [.init(name: "Container fixture", volumeCount: 1, instances: [.init(deltaMM: [1, 0, 0])])]).encoded())
        try StudioProjectHistory.writeTranslated(id: state, projectID: project, title: "Fixture", created: Date(), objectCount: 1, triangles: [], baseArchiveID: archive, poses: poses, root: root)
        let pointer: [String: String] = ["path": "Projects/" + archive.uuidString + ".3mf", "baseArchive": archive.uuidString, "projectID": project.uuidString, "title": "Fixture", "changed": "1", "poses": poses.base64EncodedString(), "snapshotID": state.uuidString, "modified": String(Date().timeIntervalSince1970)]
        let pointerBytes = try JSONSerialization.data(withJSONObject: pointer)
        try pointerBytes.write(to: root.appendingPathComponent("last-project.json"))
        let libraryFolder = root.appendingPathComponent("Library/" + project.uuidString)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: libraryFolder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: libraryFolder.path) }
        XCTAssertThrowsError(try StudioProjectLibrary.publishTranslated(id: project, title: "Fixture", baseArchiveID: archive, stateID: state, poses: poses, objectCount: 1, triangles: [], root: root, fileBookmark: nil))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: libraryFolder.path)
        let backup = try StudioProjectBackup.create(root: root, destination: destination)
        XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent("last-project.json")), pointerBytes)
        let restoredPointer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: backup.appendingPathComponent("last-project.json"))) as? [String: String])
        XCTAssertEqual(restoredPointer["snapshotID"], state.uuidString)
        XCTAssertEqual(try StudioProjectHistory.metadata(state, root: backup)?.poses, poses)
        XCTAssertNil(try StudioProjectLibrary.read(project, root: backup).poses)
    }

    func testRecoveryPointerSymlinkIsRejectedEvenWhenDangling() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("StudioBackupPointerLink-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), destination = base.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("last-project.json").path, withDestinationPath: "missing.json")
        XCTAssertThrowsError(try StudioProjectBackup.create(root: root, destination: destination))
    }

    func testFailedSecondBackupCannotReusePreviousSuccess() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("StudioBackupResult-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), destination = base.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let model = StudioModel(storageRoot: root)
        let first = await model.backupAllProjects(to: destination)
        XCTAssertNotNil(first)
        let second = await model.backupAllProjects(to: root)
        XCTAssertNil(second, "A failed attempt must not reuse the previous backup's result")
    }

    func testCanceledBackupDoesNotReportSuccess() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("StudioBackupCanceled-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), destination = base.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try StudioProjectBackup.create(root: root, destination: destination)
        }
        do { _ = try await task.value; XCTFail("Canceled backup reported success") }
        catch is CancellationError { }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func testUnreadableLibraryIsNotReportedAsSuccessfulBackup() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("StudioBackupUnreadable-" + UUID().uuidString)
        let root = base.appendingPathComponent("source"), destination = base.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Library/" + UUID().uuidString), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        XCTAssertThrowsError(try StudioProjectBackup.create(root: root, destination: destination))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }
}

extension StudioProjectBackupTests {
    func testBackupPreservesDeletedProjectsAndTheirRestorationState() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("StudioDeletedBackup-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("source"), destination = base.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let id = UUID(), archiveID = UUID(), bytes = try Data(contentsOf: StudioModel.sampleFixture)
        try bytes.write(to: root.appendingPathComponent("Projects/" + archiveID.uuidString + ".3mf"))
        let version = StudioProjectVersion(id: archiveID, projectID: id, title: "Deleted but recoverable", created: Date(), objectCount: 1, checkpoint: false, triangles: [])
        try StudioProjectHistory.write(version, root: root); try StudioProjectLibrary.publish(version, root: root)
        let project = try StudioProjectLibrary.read(id, root: root)
        let removed = try StudioProjectLibrary.delete(project, root: root)
        let backup = try StudioProjectBackup.create(root: root, destination: destination)
        XCTAssertTrue(try StudioProjectLibrary.list(root: backup).isEmpty)
        XCTAssertEqual(StudioProjectLibrary.unreadableCount(root: backup, readable: []), 0)
        XCTAssertEqual(try StudioProjectLibrary.deletedProjects(root: backup), [removed])
        let index = try Data(contentsOf: backup.appendingPathComponent("backup-index.json"))
        XCTAssertTrue(try StudioProjectBackup.matchesCurrent(root: root, indexData: index))
        try StudioProjectLibrary.migrateHistory(root: backup)
        XCTAssertTrue(try StudioProjectLibrary.list(root: backup).isEmpty)
        try StudioProjectLibrary.restore(removed, root: backup)
        let restored = try StudioProjectLibrary.read(id, root: backup)
        XCTAssertEqual(restored, project)
        XCTAssertEqual(try Data(contentsOf: StudioProjectLibrary.archive(restored, root: backup)), bytes)
        XCTAssertTrue(try StudioProjectLibrary.isDeleted(id, root: root), "Restoring the backup must not change its source")
    }
}
