import XCTest
@testable import Studio

final class StudioTranslationRecoveryTests: XCTestCase {
    private let sha = String(repeating: "a", count: 64)
    private func object(_ id: String = "one", name: String = "Part", offset: [Double] = [10,20,0],
                        rotation: [Double] = [0,0,0], scale: [Double] = [1,1,1]) throws -> StudioObject {
        var value = StudioObject(id: id, name: name,
            instances: [.init(id: id + "-instance", offset: offset, rotation: rotation, scale: scale)], dimensions: [1,1,1])
        value.volumes = [try XCTUnwrap(StudioVolume(json: ["id": id + "-volume", "type": 0]))]
        return value
    }
    private func journal(_ delta: [Double] = [1,0,0]) throws -> Data {
        try XCTUnwrap(StudioTranslationRecovery.Journal(baseSHA256: sha,
            objects: [.init(name: "Part", volumeCount: 1, instances: [.init(deltaMM: delta)])]).encoded())
    }
    private func fixture() throws -> (root: URL, id: UUID, version: StudioProjectVersion, bytes: Data) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPoseStore-" + UUID().uuidString)
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), version = StudioProjectVersion(id: UUID(), projectID: id, title: "Part", created: Date(),
            objectCount: 1, checkpoint: false, triangles: [])
        let bytes = Data("immutable full archive fixture".utf8)
        try bytes.write(to: projects.appendingPathComponent(version.id.uuidString + ".3mf"))
        try StudioProjectHistory.write(version, root: root)
        try StudioProjectLibrary.publish(version, root: root)
        return (root,id,version,bytes)
    }

    func testLibraryRejectsEitherMissingHalfOfTranslationStateWithoutMutatingManifest() throws {
        let f = try fixture()
        try StudioProjectLibrary.publishTranslated(id: f.id, title: "Moved", baseArchiveID: f.version.id,
            stateID: UUID(), poses: journal(), objectCount: 1, triangles: [], root: f.root, fileBookmark: nil)
        let path = f.root.appendingPathComponent("Library/" + f.id.uuidString + "/project.json")
        let original = try Data(contentsOf: path)
        for key in ["poses", "snapshotID"] {
            var value = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
            value.removeValue(forKey: key)
            let damaged = try JSONSerialization.data(withJSONObject: value)
            try damaged.write(to: path, options: .atomic)
            XCTAssertThrowsError(try StudioProjectLibrary.read(f.id, root: f.root), key)
            XCTAssertTrue(try StudioProjectLibrary.list(root: f.root).isEmpty)
            XCTAssertEqual(try Data(contentsOf: path), damaged)
        }
    }

    func testCumulativeJournalUsesFullCheckpointAndExactWireSchema() throws {
        let checkpoint = try XCTUnwrap(StudioTranslationRecovery.Checkpoint.capture(objects: [object()], baseSHA256: sha, plateCount: 1))
        let first = try XCTUnwrap(checkpoint.journal(objects: [object(offset: [13,20,0])]))
        XCTAssertEqual(try XCTUnwrap(StudioTranslationRecovery.Journal.decode(first)).objects[0].instances[0].deltaMM, [3,0,0])
        let final = try XCTUnwrap(checkpoint.journal(objects: [object(offset: [15,18,0.25])]))
        let decoded = try XCTUnwrap(StudioTranslationRecovery.Journal.decode(final))
        XCTAssertEqual(decoded.baseSHA256, sha)
        XCTAssertEqual(decoded.objects[0].instances[0].deltaMM, [5,-2,0.25], "Not the delta from the previous journal")
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: final) as? [String: Any])
        XCTAssertEqual(Set(raw.keys), ["schema_version", "base_sha256", "objects"])
        XCTAssertFalse(String(decoding: final, as: UTF8.self).contains("one-instance"), "Ephemeral native IDs never cross the restore wire")
    }

    func testReplayBaseOffsetsAreValidatedAndAppliedInRestoredObjectOrder() throws {
        let objects = try [object("b", name: "Second", offset: [103,204,0]), object("a", name: "First", offset: [12,24,0])]
        let checkpoint = try XCTUnwrap(StudioTranslationRecovery.Checkpoint.capture(objects: objects, baseSHA256: sha, plateCount: 1,
            baseOffsets: [[[100,200,0]], [[10,20,0]]]))
        let value = try XCTUnwrap(StudioTranslationRecovery.Journal.decode(try XCTUnwrap(checkpoint.journal(objects: objects))))
        XCTAssertEqual(value.objects.map(\.name), ["Second", "First"])
        XCTAssertEqual(value.objects.map { $0.instances[0].deltaMM }, [[3,4,0], [2,4,0]])
        XCTAssertNil(StudioTranslationRecovery.Checkpoint.capture(objects: objects, baseSHA256: sha, plateCount: 1, baseOffsets: [[[0,0,0]]]))
        XCTAssertNil(StudioTranslationRecovery.Checkpoint.capture(objects: objects, baseSHA256: sha, plateCount: 1, baseOffsets: [[[0,0]], [[0,0,0]]]))
        XCTAssertNil(StudioTranslationRecovery.Checkpoint.capture(objects: objects, baseSHA256: sha, plateCount: 1, baseOffsets: [[[.nan,0,0]], [[0,0,0]]]))
    }

    func testUnsupportedIdentityTopologyAndLinearChangesDeclineToFullCheckpoint() throws {
        let original = try object(), checkpoint = try XCTUnwrap(StudioTranslationRecovery.Checkpoint.capture(objects: [original], baseSHA256: sha, plateCount: 1))
        XCTAssertNil(StudioTranslationRecovery.Checkpoint.capture(objects: [original], baseSHA256: sha, plateCount: 2))
        XCTAssertNil(StudioTranslationRecovery.Checkpoint.capture(objects: [original], baseSHA256: sha.uppercased(), plateCount: 1))
        XCTAssertNil(try StudioTranslationRecovery.Checkpoint.capture(objects: [original, object("two")], baseSHA256: sha, plateCount: 1))
        XCTAssertNil(try checkpoint.journal(objects: [object("changed")]))
        XCTAssertNil(try checkpoint.journal(objects: [object(name: "Renamed")]))
        XCTAssertNil(try checkpoint.journal(objects: [object(rotation: [0,0,1])]))
        XCTAssertNil(try checkpoint.journal(objects: [object(scale: [2,1,1])]))
        var changedVolume = original
        changedVolume.volumes[0].offset = [1,0,0]
        XCTAssertNil(checkpoint.journal(objects: [changedVolume]))
        var multiple = StudioObject(id: original.id, name: original.name, instances: [original.instances[0], original.instances[0]], dimensions: original.dimensions)
        multiple.volumes = original.volumes
        XCTAssertNil(StudioTranslationRecovery.Checkpoint.capture(objects: [multiple], baseSHA256: sha, plateCount: 1))
        XCTAssertNil(try checkpoint.journal(objects: [object(offset: [1_000_001,0,0])]))
        XCTAssertNil(try checkpoint.journal(objects: [object(offset: [.infinity,0,0])]))
        let two = try [object("a", name: "A"), object("b", name: "B")]
        let ordered = try XCTUnwrap(StudioTranslationRecovery.Checkpoint.capture(objects: two, baseSHA256: sha, plateCount: 1))
        XCTAssertNil(ordered.journal(objects: Array(two.reversed())))
    }

    func testStrictJournalRejectsUnknownSchemaFieldsCountsAndUnboundedData() throws {
        XCTAssertNil(StudioTranslationRecovery.Journal.decode(Data(repeating: 32, count: StudioTranslationRecovery.byteLimit + 1)))
        XCTAssertNil(StudioTranslationRecovery.Journal(baseSHA256: sha,
            objects: [.init(name: "Part", volumeCount: 0, instances: [.init(deltaMM: [0,0,0])])]).encoded())
        XCTAssertNil(StudioTranslationRecovery.Journal(baseSHA256: sha,
            objects: [.init(name: "Part", volumeCount: 1, instances: [.init(deltaMM: [.nan,0,0])])]).encoded())
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: journal()) as? [String: Any])
        raw["schema_version"] = 2
        XCTAssertNil(StudioTranslationRecovery.Journal.decode(try JSONSerialization.data(withJSONObject: raw)))
        raw["schema_version"] = true
        XCTAssertNil(StudioTranslationRecovery.Journal.decode(try JSONSerialization.data(withJSONObject: raw)))
        raw["schema_version"] = 1; raw["extra"] = 1
        XCTAssertNil(StudioTranslationRecovery.Journal.decode(try JSONSerialization.data(withJSONObject: raw)))
        XCTAssertNil(try StudioTranslationRecovery.Checkpoint.capture(objects: [object(name: String(repeating: "é", count: 1025))], baseSHA256: sha, plateCount: 1))
    }

    func testPosePublicationReusesBaseAndReconcilesMissingManifestAfterPruning() throws {
        let f = try fixture(), state = UUID(), poses = try journal(), date = Date(timeIntervalSince1970: 1_600_000_000)
        let base = try StudioProjectLibrary.archive(StudioProjectLibrary.read(f.id, root: f.root), root: f.root)
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("Projects/" + f.version.id.uuidString + ".3mf"))
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("Library/" + f.id.uuidString + "/project.json"))
        let published = try StudioProjectLibrary.publishTranslated(id: f.id, title: "Moved", baseArchiveID: f.version.id,
            stateID: state, poses: poses, modified: date, objectCount: 1, triangles: [[0,0,0, 1,0,0, 0,1,0]], root: f.root, fileBookmark: Data([1,2]))
        let reread = try StudioProjectLibrary.read(f.id, root: f.root)
        XCTAssertEqual(published.stateID, state); XCTAssertEqual(reread.stateID, state)
        XCTAssertEqual(reread.poses, poses); XCTAssertEqual(reread.modified, date)
        XCTAssertEqual(try Data(contentsOf: base), f.bytes, "The retained full archive survives recovery pruning unchanged")
        XCTAssertEqual(reread.fileBookmark, Data([1,2])); XCTAssertTrue(reread.changedSinceExport)
        XCTAssertEqual(try StudioProjectLibrary.list(root: f.root).count, 1)
    }

    func testStaleFilesSaveRequiresExactSnapshotAndArchiveAndPreservesPoses() throws {
        let f = try fixture(), first = UUID(), current = UUID(), poses = try journal([2,0,0])
        try StudioProjectLibrary.publishTranslated(id: f.id, title: "First", baseArchiveID: f.version.id,
            stateID: first, poses: journal(), objectCount: 1, triangles: [], root: f.root, fileBookmark: nil)
        try StudioProjectLibrary.publishTranslated(id: f.id, title: "Current", baseArchiveID: f.version.id,
            stateID: current, poses: poses, objectCount: 1, triangles: [], root: f.root, fileBookmark: nil)
        try StudioProjectLibrary.markSavedToFiles(id: f.id, archiveID: f.version.id, stateID: first, fileBookmark: Data([9]), root: f.root)
        try StudioProjectLibrary.markSavedToFiles(id: f.id, archiveID: f.version.id, fileBookmark: Data([9]), root: f.root)
        try StudioProjectLibrary.markSavedToFiles(id: f.id, archiveID: UUID(), stateID: current, fileBookmark: Data([9]), root: f.root)
        var saved = try StudioProjectLibrary.read(f.id, root: f.root)
        XCTAssertTrue(saved.changedSinceExport); XCTAssertNil(saved.fileBookmark); XCTAssertEqual(saved.poses, poses)
        try StudioProjectLibrary.markSavedToFiles(id: f.id, archiveID: f.version.id, stateID: current, fileBookmark: Data([7]), root: f.root)
        saved = try StudioProjectLibrary.read(f.id, root: f.root)
        XCTAssertFalse(saved.changedSinceExport); XCTAssertEqual(saved.fileBookmark, Data([7]))
        XCTAssertEqual(saved.stateID, current); XCTAssertEqual(saved.poses, poses)
    }

    func testRenamePreservesPoseStateAndEmptyAndFullPublicationClearIt() throws {
        let f = try fixture(), state = UUID(), poses = try journal()
        try StudioProjectLibrary.publishTranslated(id: f.id, title: "Before", baseArchiveID: f.version.id,
            stateID: state, poses: poses, objectCount: 1, triangles: [], root: f.root, fileBookmark: nil)
        try StudioProjectLibrary.rename(f.id, title: "After", root: f.root)
        var current = try StudioProjectLibrary.read(f.id, root: f.root)
        XCTAssertEqual(current.title, "After"); XCTAssertEqual(current.stateID, state); XCTAssertEqual(current.poses, poses)
        try StudioProjectLibrary.publishEmpty(id: f.id, title: "Empty", baseArchiveID: f.version.id, root: f.root, fileBookmark: nil)
        current = try StudioProjectLibrary.read(f.id, root: f.root)
        XCTAssertTrue(current.isEmpty); XCTAssertNil(current.poses); XCTAssertNil(current.snapshotID)
        try StudioProjectLibrary.publish(f.version, root: f.root)
        current = try StudioProjectLibrary.read(f.id, root: f.root)
        XCTAssertFalse(current.isEmpty); XCTAssertNil(current.poses); XCTAssertNil(current.snapshotID)
        XCTAssertEqual(current.stateID, f.version.id)
        try StudioProjectLibrary.markSavedToFiles(id: f.id, archiveID: f.version.id, fileBookmark: nil, root: f.root)
        XCTAssertFalse(try StudioProjectLibrary.read(f.id, root: f.root).changedSinceExport, "Legacy full-state API remains compatible")
    }

    func testInvalidPosePublicationDoesNotReplaceExistingManifest() throws {
        let f = try fixture(), manifest = f.root.appendingPathComponent("Library/" + f.id.uuidString + "/project.json")
        let before = try Data(contentsOf: manifest)
        XCTAssertThrowsError(try StudioProjectLibrary.publishTranslated(id: f.id, title: "Bad", baseArchiveID: f.version.id,
            stateID: UUID(), poses: Data("{}".utf8), objectCount: 1, triangles: [], root: f.root, fileBookmark: nil))
        XCTAssertThrowsError(try StudioProjectLibrary.publishTranslated(id: f.id, title: "Bad", baseArchiveID: f.version.id,
            stateID: f.version.id, poses: journal(), objectCount: 1, triangles: [], root: f.root, fileBookmark: nil))
        XCTAssertEqual(try Data(contentsOf: manifest), before)
    }

    func testSnapshotIdentityCannotBeReusedForDifferentPose() throws {
        let f = try fixture(), state = UUID(), poses = try journal()
        try StudioProjectLibrary.publishTranslated(id: f.id, title: "Moved", baseArchiveID: f.version.id,
            stateID: state, poses: poses, objectCount: 1, triangles: [], root: f.root, fileBookmark: nil)
        XCTAssertThrowsError(try StudioProjectLibrary.publishTranslated(id: f.id, title: "Other pose", baseArchiveID: f.version.id,
            stateID: state, poses: journal([2,0,0]), objectCount: 1, triangles: [], root: f.root, fileBookmark: nil))
        XCTAssertEqual(try StudioProjectLibrary.read(f.id, root: f.root).poses, poses)
    }
}
