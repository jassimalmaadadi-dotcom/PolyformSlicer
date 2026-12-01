import XCTest
import CryptoKit
@testable import Studio

final class StudioTranslationHistoryTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let project: UUID
        let base: UUID
        let bytes: Data
        let sha: String
        let date: Date
    }
    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPoseHistory-" + UUID().uuidString)
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let bytes = try Data(contentsOf: StudioModel.sampleFixture)
        XCTAssertEqual(Array(bytes.prefix(4)), [0x50,0x4b,0x03,0x04], "Retain a real complete fixture ZIP")
        let base = UUID(), project = UUID(), date = Date(timeIntervalSince1970: 1_500_000_000)
        let archive = projects.appendingPathComponent(base.uuidString + ".3mf")
        try bytes.write(to: archive)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: archive.path)
        let version = StudioProjectVersion(id: base, projectID: project, title: "Full", created: date.addingTimeInterval(1_000),
            objectCount: 1, checkpoint: false, triangles: [])
        try StudioProjectHistory.write(version, root: root)
        try StudioProjectLibrary.publish(version, root: root)
        return Fixture(root: root, project: project, base: base, bytes: bytes,
            sha: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), date: date)
    }
    private func poses(_ f: Fixture, delta: Double = 1) throws -> Data {
        try XCTUnwrap(StudioTranslationRecovery.Journal(baseSHA256: f.sha,
            objects: [.init(name: "Container fixture", volumeCount: 1, instances: [.init(deltaMM: [delta,0,0])])]).encoded())
    }
    private func snapshot(_ f: Fixture, id: UUID = UUID(), date: Date? = nil, delta: Double = 1) throws -> StudioProjectVersion {
        try StudioProjectHistory.writeTranslated(id: id, projectID: f.project, title: "Moved", created: date ?? f.date.addingTimeInterval(100),
            objectCount: 1, triangles: [], baseArchiveID: f.base, poses: poses(f, delta: delta), root: f.root)
    }

    func testPoseSnapshotAddsOneUnmodifiedZIPBeforePointerFailure() throws {
        let f = try fixture(), projects = f.root.appendingPathComponent("Projects")
        let base = try StudioProjectHistory.archive(f.base, root: f.root)
        let before = try FileManager.default.attributesOfItem(atPath: base.path)
        let oldFiles = try Set(FileManager.default.contentsOfDirectory(atPath: projects.path).filter { $0.hasSuffix(".3mf") })
        let pointer = f.root.appendingPathComponent("last-project.json", isDirectory: true)
        try FileManager.default.createDirectory(at: pointer, withIntermediateDirectories: false)
        try Data([1]).write(to: pointer.appendingPathComponent("blocker"))
        let version = try snapshot(f), alias = try StudioProjectHistory.archive(version.id, root: f.root)
        XCTAssertThrowsError(try Data("new pointer".utf8).write(to: pointer, options: .atomic))
        let after = try FileManager.default.attributesOfItem(atPath: alias.path)
        XCTAssertEqual(try Data(contentsOf: alias), f.bytes)
        XCTAssertEqual(before[.systemFileNumber] as? NSNumber, after[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(before[.modificationDate] as? Date, after[.modificationDate] as? Date)
        XCTAssertEqual(try StudioProjectHistory.metadata(version.id, root: f.root)?.poses, version.poses)
        let newFiles = try Set(FileManager.default.contentsOfDirectory(atPath: projects.path).filter { $0.hasSuffix(".3mf") })
        XCTAssertEqual(newFiles.subtracting(oldFiles), [version.id.uuidString + ".pose.3mf"])
    }

    func testPoseDateOrdersAliasesWithoutChangingLegacyFullArchiveOrdering() throws {
        let f = try fixture(), old = try snapshot(f, date: f.date.addingTimeInterval(-100)), new = try snapshot(f)
        let values = try StudioProjectHistory.list(root: f.root, projectID: f.project)
        XCTAssertEqual(values.map(\.id), [new.id, f.base, old.id], "Full entry keeps inode mtime order even when its metadata date differs")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: StudioProjectHistory.archive(new.id, root: f.root).path)[.modificationDate] as? Date, f.date)
    }

    func testPreserveAndIdempotentWriteKeepJournalAndRejectStateReuse() throws {
        let f = try fixture(), original = try snapshot(f)
        try StudioProjectHistory.preserve(original.id, root: f.root)
        let repeated = try snapshot(f, id: original.id, date: f.date.addingTimeInterval(999))
        XCTAssertTrue(repeated.checkpoint); XCTAssertEqual(repeated.created, original.created)
        XCTAssertEqual(repeated.poses, original.poses)
        XCTAssertThrowsError(try snapshot(f, id: original.id, delta: 2))
        XCTAssertEqual(try StudioProjectHistory.metadata(original.id, root: f.root)?.poses, original.poses)
    }

    func testMissingCorruptOrStrippedPoseMetadataNeverBecomesBareBaseRecovery() throws {
        let f = try fixture(), version = try snapshot(f)
        let file = f.root.appendingPathComponent("Projects/" + version.id.uuidString + ".json")
        var stripped = version; stripped.poses = nil
        for data in [Data("broken".utf8), try JSONEncoder().encode(stripped)] {
            try data.write(to: file, options: .atomic)
            XCTAssertThrowsError(try StudioProjectHistory.metadata(version.id, root: f.root))
            XCTAssertThrowsError(try StudioProjectHistory.preserve(version.id, root: f.root))
            XCTAssertFalse(try StudioProjectHistory.list(root: f.root).contains { $0.id == version.id })
            XCTAssertEqual(try Data(contentsOf: StudioProjectHistory.archive(version.id, root: f.root)), f.bytes)
        }
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try StudioProjectHistory.metadata(version.id, root: f.root))
        XCTAssertFalse(try StudioProjectHistory.list(root: f.root).contains { $0.id == version.id })
    }

    func testPoseAliasNamespaceRejectsLookalikesAndAmbiguousArchive() throws {
        let f = try fixture(), version = try snapshot(f)
        let alias = try StudioProjectHistory.archive(version.id, root: f.root)
        XCTAssertTrue(StudioProjectHistory.isPoseArchive(alias)); XCTAssertEqual(StudioProjectHistory.versionID(forArchive: alias), version.id)
        for name in ["foreign.pose.3mf", version.id.uuidString + ".pose.3mf.bak", version.id.uuidString + ".pose.pose.3mf"] {
            XCTAssertFalse(StudioProjectHistory.isPoseArchive(URL(fileURLWithPath: name)))
        }
        try FileManager.default.linkItem(at: alias, to: f.root.appendingPathComponent("Projects/" + version.id.uuidString + ".3mf"))
        XCTAssertThrowsError(try StudioProjectHistory.archive(version.id, root: f.root))
        XCTAssertThrowsError(try StudioProjectHistory.metadata(version.id, root: f.root))
    }

    func testLibraryMigrationRetainsPoseAliasWhenOriginalBaseFilenameWasPruned() throws {
        let f = try fixture(), version = try snapshot(f)
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("Projects/" + f.base.uuidString + ".3mf"))
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("Library"))
        try StudioProjectLibrary.migrateHistory(root: f.root)
        let tile = try StudioProjectLibrary.read(f.project, root: f.root)
        XCTAssertEqual(tile.archiveID, version.id); XCTAssertNotEqual(tile.stateID, tile.archiveID)
        XCTAssertEqual(tile.poses, version.poses); XCTAssertEqual(tile.modified, version.created)
        XCTAssertEqual(try Data(contentsOf: StudioProjectLibrary.archive(tile, root: f.root)), f.bytes)
    }

    func testWriteTranslatedUsesProtectedLibraryBaseAfterProjectsPruning() throws {
        let f = try fixture()
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("Projects/" + f.base.uuidString + ".3mf"))
        let version = try snapshot(f)
        XCTAssertEqual(try Data(contentsOf: StudioProjectHistory.archive(version.id, root: f.root)), f.bytes)
    }

    func testPrunerPreservesAllPoseDatesPreservedAndUnreadableVersions() throws {
        let f = try fixture()
        let versions = try (0..<14).map { try snapshot(f, date: f.date.addingTimeInterval(Double($0 + 1)), delta: Double($0)) }
        try StudioProjectHistory.preserve(versions[0].id, root: f.root)
        let bad = f.root.appendingPathComponent("Projects/" + versions[2].id.uuidString + ".json")
        try Data("unreadable preserved-or-automatic details".utf8).write(to: bad)
        // Requires root's Model pruner integration using versionID/date and
        // deleting <id>.json, not the alias's <id>.pose.json lookalike.
        StudioModel.pruneRecoveryProjects(root: f.root, keeping: "Projects/" + f.base.uuidString + ".3mf")
        XCTAssertNotNil(try StudioProjectHistory.metadata(versions[0].id, root: f.root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try StudioProjectHistory.archive(versions[2].id, root: f.root).path))
        for index in [1,3] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: try StudioProjectHistory.archive(versions[index].id, root: f.root).path))
            XCTAssertNotNil(try StudioProjectHistory.metadata(versions[index].id, root: f.root))
        }
        for version in versions.suffix(10) { XCTAssertNotNil(try StudioProjectHistory.metadata(version.id, root: f.root)) }
        XCTAssertEqual(try Data(contentsOf: StudioProjectHistory.archive(f.base, root: f.root)), f.bytes)
    }
}
