import XCTest
@testable import Studio

@MainActor final class StudioTranslationRecoveryIntegrationTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPoseRecovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func record(_ root: URL) throws -> [String: String] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("last-project.json"))) as? [String: String])
    }
    private func move(_ model: StudioModel, by x: Double = 1) async throws {
        let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
        var offset = instance.offset; offset[0] += x
        let moved = await model.transform(.init(objectID: object.id, instanceID: instance.id,
            offset: offset, rotation: instance.rotation, scale: instance.scale))
        XCTAssertTrue(moved); XCTAssertNil(model.error)
    }
    private func assertGeometry(_ model: StudioModel, matches vertices: [Float], file: StaticString = #filePath, line: UInt = #line) {
        let actual = model.meshes.flatMap(\.vertices)
        XCTAssertEqual(actual.count, vertices.count, file: file, line: line)
        for (a, b) in zip(actual, vertices) { XCTAssertEqual(a, b, accuracy: 0.001, file: file, line: line) }
    }

    func testRepeatedMovesReuseFullCheckpointAndLeavingDoesNotRebuildDurableJournal() async throws {
        let root = try makeRoot()
        var saves = 0, snapshotReads = 0
        var transformDocument: [String: Any]?
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { saves += 1 }
            if request["command"] as? String == "transform", let document = response["document"] as? [String: Any] {
                transformDocument = document
            }
            if request["command"] as? String == "flush_matrix", var document = transformDocument {
                // The real accepted transform's same-revision snapshot still
                // reports native dirty relative to its full base archive.
                document["dirty"] = true; document["mesh_included"] = false
                document.removeValue(forKey: "meshes")
                var read = response; read["document"] = document; snapshotReads += 1
                return read
            }
            return response
        })
        await model.start(); await model.addShape(.cube, size: 10)
        let baseline = try record(root), count = saves
        for _ in 0..<5 { try await move(model, by: 0.125) }
        XCTAssertEqual(saves, count, "A pure translation must not rebuild the 3MF")
        let saved = try record(root)
        XCTAssertEqual(saved["path"], baseline["path"]); XCTAssertNotNil(saved["poses"])
        let journal = try XCTUnwrap(saved["poses"].flatMap { Data(base64Encoded: $0) }.flatMap(StudioTranslationRecovery.Journal.decode))
        XCTAssertEqual(journal.objects[0].instances[0].deltaMM[0], 0.625, accuracy: 1e-9)
        XCTAssertFalse(model.dirty)
        let tile = try StudioProjectLibrary.read(model.historyProjectID, root: root)
        XCTAssertEqual(tile.snapshotID?.uuidString, saved["snapshotID"])
        _ = await model.flushMatrix()
        XCTAssertNil(model.error); XCTAssertEqual(snapshotReads, 1)
        XCTAssertFalse(model.dirty, "An already durable journal must survive a same-revision dirty native read")
        XCTAssertEqual(try record(root)["snapshotID"], saved["snapshotID"])
        // Returning Home must retain the independently committed journal.
        _ = try await model.projectVersions()
        let safe = await model.saveBeforeLeavingWorkspace()
        XCTAssertTrue(safe); XCTAssertEqual(saves, count)
    }

    func testRelaunchRestoresExactGeometryAndContinuesCumulativeMoves() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10)
        try await move(model, by: 12.345)
        let originalID = model.historyProjectID, vertices = model.meshes.flatMap(\.vertices)
        let firstRecord = try record(root)
        var commands: [String] = []
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if let name = request["command"] as? String { commands.append(name) }; return response
        })
        await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertEqual(restarted.historyProjectID, originalID)
        XCTAssertTrue(commands.contains("restore_translated_project")); assertGeometry(restarted, matches: vertices)
        commands.removeAll()
        try await move(restarted, by: -2.5)
        XCTAssertFalse(commands.contains("save")); XCTAssertEqual(try record(root)["path"], firstRecord["path"])
        let twice = StudioModel(autosavePolicy: .immediate, storageRoot: root); await twice.start()
        XCTAssertNil(twice.error); assertGeometry(twice, matches: restarted.meshes.flatMap(\.vertices))
    }

    func testPointerFirstCrashRepairsOlderTileAndOpeningTileKeepsMoves() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10)
        let id = model.historyProjectID
        let manifest = root.appendingPathComponent("Library/" + id.uuidString + "/project.json")
        let previous = try Data(contentsOf: manifest)
        try await move(model, by: 9)
        let vertices = model.meshes.flatMap(\.vertices), latest = try record(root)
        try previous.write(to: manifest, options: .atomic)
        var commands: [String] = []
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if let name = request["command"] as? String { commands.append(name) }; return response
        })
        await restarted.start()
        XCTAssertNil(restarted.error); assertGeometry(restarted, matches: vertices)
        let repaired = try StudioProjectLibrary.read(id, root: root)
        XCTAssertEqual(repaired.snapshotID?.uuidString, latest["snapshotID"])
        await restarted.newProject(); await restarted.addShape(.cube, size: 5)
        commands.removeAll()
        let opened = await restarted.openLibraryProject(repaired)
        XCTAssertTrue(opened); XCTAssertNil(restarted.error); assertGeometry(restarted, matches: vertices)
        XCTAssertFalse(commands.contains("save"), "Opening a pose tile must not recompress its full archive")
        let openedRecord = try record(root), openedTile = try StudioProjectLibrary.read(id, root: root)
        XCTAssertEqual(openedRecord["path"], latest["path"])
        XCTAssertEqual(openedRecord["snapshotID"], latest["snapshotID"])
        XCTAssertEqual(try XCTUnwrap(openedRecord["modified"].flatMap(Double.init)), repaired.modified.timeIntervalSince1970, accuracy: 0.000001)
        XCTAssertEqual(openedTile.archiveID, repaired.archiveID); XCTAssertEqual(openedTile.stateID, repaired.stateID)
        XCTAssertEqual(openedTile.modified, repaired.modified)
        commands.removeAll()
        try await move(restarted, by: 2)
        XCTAssertFalse(commands.contains("save"), "Native replay offsets must seed the next cumulative journal")
        let moved = try record(root)
        XCTAssertEqual(moved["path"], latest["path"])
        let movedJournal = try XCTUnwrap(moved["poses"].flatMap { Data(base64Encoded: $0) }.flatMap(StudioTranslationRecovery.Journal.decode))
        XCTAssertEqual(movedJournal.objects[0].instances[0].deltaMM[0], 11, accuracy: 1e-9)
    }

    func testAcceptedPoseLibraryRestoreWithSettingsFailureRemainsPendingUntilCorrectProjectRecovery() async throws {
        final class Failure { var armed = false; var restored = false; var failedConfigs = 0; var saves = 0 }
        let failure = Failure(), root = try makeRoot()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            let command = request["command"] as? String
            if command == "save", request["recovery"] as? Bool == true { failure.saves += 1 }
            if command == "restore_translated_project", failure.armed, response["success"] as? Bool == true { failure.restored = true }
            if command == "config", failure.armed, failure.restored {
                failure.armed = false; failure.failedConfigs += 1
                return ["success": false, "error": "Injected settings reload failure"]
            }
            return response
        })
        await model.start(); await model.addShape(.cube, size: 10); try await move(model, by: 9)
        let requested = try StudioProjectLibrary.read(model.historyProjectID, root: root), vertices = model.meshes.flatMap(\.vertices)
        await model.newProject(); await model.addShape(.cube, size: 5)
        let otherID = model.historyProjectID, oldPointer = try record(root)
        let otherManifest = root.appendingPathComponent("Library/" + otherID.uuidString + "/project.json")
        let otherBytes = try Data(contentsOf: otherManifest), saves = failure.saves
        failure.armed = true
        let opened = await model.openLibraryProject(requested)
        XCTAssertFalse(opened); XCTAssertEqual(failure.failedConfigs, 1); XCTAssertNotNil(model.error)
        XCTAssertEqual(model.historyProjectID, requested.id); XCTAssertTrue(model.dirty)
        XCTAssertFalse(model.needsDocumentRefresh); assertGeometry(model, matches: vertices)
        XCTAssertEqual(try record(root), oldPointer, "The failed reload must not commit a partial new pointer")
        let saved = await model.saveBeforeLeavingWorkspace()
        XCTAssertTrue(saved); XCTAssertNil(model.error); XCTAssertFalse(model.dirty)
        XCTAssertEqual(failure.saves, saves + 1, "Pending pose-open state cannot be mistaken for clean work")
        XCTAssertEqual(try record(root)["projectID"], requested.id.uuidString)
        XCTAssertEqual(try Data(contentsOf: otherManifest), otherBytes)
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root); await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertEqual(restarted.historyProjectID, requested.id)
        assertGeometry(restarted, matches: vertices)
    }

    func testAcceptedPoseLibraryRestoreWithFailedPresentationBindsIdentityBeforeRecovery() async throws {
        final class Failure { var armed = false; var retry = false; var accepted = 0; var snapshots = 0 }
        let failure = Failure(), root = try makeRoot()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if failure.armed, request["command"] as? String == "restore_translated_project", response["success"] as? Bool == true {
                failure.armed = false; failure.retry = true; failure.accepted += 1
                var interrupted = response; interrupted.removeValue(forKey: "document")
                interrupted["document_refresh_required"] = true
                return interrupted
            }
            if failure.retry, request["command"] as? String == "snapshot", request["refresh_retry"] as? Bool == true {
                failure.retry = false; failure.snapshots += 1
                return ["success": false, "error": "Injected pose presentation failure"]
            }
            return response
        })
        await model.start(); await model.addShape(.cube, size: 10); try await move(model, by: 9)
        let requested = try StudioProjectLibrary.read(model.historyProjectID, root: root), vertices = model.meshes.flatMap(\.vertices)
        await model.newProject(); await model.addShape(.cube, size: 5)
        let otherID = model.historyProjectID, pointer = try record(root), generation = model.lane.generation
        let otherManifest = root.appendingPathComponent("Library/" + otherID.uuidString + "/project.json")
        let otherBytes = try Data(contentsOf: otherManifest)
        failure.armed = true
        let opened = await model.openLibraryProject(requested)
        XCTAssertFalse(opened); XCTAssertEqual(failure.accepted, 1); XCTAssertEqual(failure.snapshots, 1)
        XCTAssertNotNil(model.error); XCTAssertEqual(model.historyProjectID, requested.id)
        XCTAssertGreaterThan(model.lane.generation, generation)
        XCTAssertTrue(model.needsDocumentRefresh); XCTAssertTrue(model.dirty)
        XCTAssertEqual(try record(root), pointer)
        let saved = await model.saveBeforeLeavingWorkspace()
        XCTAssertTrue(saved); XCTAssertNil(model.error); XCTAssertFalse(model.needsDocumentRefresh); XCTAssertFalse(model.dirty)
        XCTAssertEqual(try record(root)["projectID"], requested.id.uuidString)
        XCTAssertEqual(try Data(contentsOf: otherManifest), otherBytes)
        assertGeometry(model, matches: vertices)
    }

    func testAcceptedNonTranslationWithFailedRecoveryCannotReuseOlderCheckpoint() async throws {
        final class Failure { var fail = false; var saves = 0 }
        let failure = Failure(), root = try makeRoot()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true {
                failure.saves += 1
                if failure.fail { return ["success": false, "error": "Injected full-save failure"] }
            }
            return response
        })
        await model.start(); await model.addShape(.cube, size: 10); try await move(model)
        failure.fail = true
        let result = await model.updateSettings(["wall_loops": "7"])
        guard case .committed(let recovered, _) = result else { return XCTFail("Setting was not accepted") }
        XCTAssertFalse(recovered); XCTAssertTrue(model.dirty)
        failure.fail = false; let count = failure.saves
        try await move(model)
        XCTAssertEqual(failure.saves, count + 1, "The settings change requires a complete new checkpoint")
        XCTAssertNil(try record(root)["poses"])
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root); await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertEqual(restarted.effectiveSettings["wall_loops"], "7")
        assertGeometry(restarted, matches: model.meshes.flatMap(\.vertices))
    }

    func testDamagedRetainedBaseFallsBackToCompleteLiveProject() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10); try await move(model)
        let tile = try StudioProjectLibrary.read(model.historyProjectID, root: root)
        let old = try record(root), base = try StudioProjectLibrary.archive(tile, root: root)
        try Data("Damaged checkpoint".utf8).write(to: base)
        try await move(model, by: 3)
        XCTAssertNil(try record(root)["poses"]); XCTAssertNotEqual(try record(root)["path"], old["path"])
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root); await restarted.start()
        XCTAssertNil(restarted.error); assertGeometry(restarted, matches: model.meshes.flatMap(\.vertices))
    }

    func testDuplicateNamesConservativelyUseFullRecovery() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10); await model.addShape(.cube, size: 5)
        let objects = model.objects
        XCTAssertEqual(objects.count, 2)
        await model.rename(objects[1], to: objects[0].name)
        let before = try record(root)
        try await move(model)
        XCTAssertNil(try record(root)["poses"]); XCTAssertNotEqual(try record(root)["path"], before["path"])
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root); await restarted.start()
        XCTAssertNil(restarted.error); assertGeometry(restarted, matches: model.meshes.flatMap(\.vertices))
    }

    func testMoveVersionsKeepTheirOwnPositionsAndPinnedCopySurvivesPruning() async throws {
        let root = try makeRoot()
        var saves = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { saves += 1 }
            return response
        })
        await model.start(); await model.addShape(.cube, size: 10)
        let count = saves
        try await move(model, by: 2)
        let firstVertices = model.meshes.flatMap(\.vertices)
        let firstID = try XCTUnwrap(try record(root)["snapshotID"].flatMap(UUID.init(uuidString:)))
        let first = try XCTUnwrap(StudioProjectHistory.metadata(firstID, root: root))
        XCTAssertNotNil(first.poses)
        try StudioProjectHistory.preserve(firstID, root: root)
        // The owner requires every version to remain until deliberate cleanup.
        // Keep this legacy selector, but prove all generated history files and
        // their bytes survive instead of requiring automatic deletion.
        let historyFolder = root.appendingPathComponent("Projects", isDirectory: true)
        func historyFiles() throws -> [URL: Data] {
            var files: [URL: Data] = [:]
            for url in try FileManager.default.contentsOfDirectory(at: historyFolder, includingPropertiesForKeys: nil) {
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue else { continue }
                files[url] = try Data(contentsOf: url)
            }
            return files
        }
        var retained = try historyFiles()
        var retainedIDs = Set(try await model.projectVersions(projectID: model.historyProjectID).map(\.id))
        for _ in 0..<14 {
            try await move(model, by: 0.25)
            for (url, bytes) in retained {
                XCTAssertEqual(try Data(contentsOf: url), bytes, "Every previous recovery file remains byte-identical")
            }
            retained.merge(try historyFiles()) { old, _ in old }
            retainedIDs.formUnion(try await model.projectVersions(projectID: model.historyProjectID).map(\.id))
        }
        XCTAssertEqual(saves, count)
        let lastID = try XCTUnwrap(try record(root)["snapshotID"].flatMap(UUID.init(uuidString:)))
        let versions = try await model.projectVersions(projectID: model.historyProjectID)
        XCTAssertTrue(versions.contains { $0.id == firstID && $0.checkpoint })
        XCTAssertTrue(versions.contains { $0.id == lastID && $0.poses != nil })
        XCTAssertEqual(versions.count, 16, "All automatic pose copies remain until explicit cleanup")
        XCTAssertEqual(Set(versions.map(\.id)), retainedIDs, "No generated version may be silently removed")
        XCTAssertFalse(retained.isEmpty)
        for (url, bytes) in retained { XCTAssertEqual(try Data(contentsOf: url), bytes) }
        let restored = await model.restoreProjectVersion(first)
        XCTAssertTrue(restored); XCTAssertNil(model.error)
        assertGeometry(model, matches: firstVertices)
        XCTAssertTrue(model.changedSinceExport)
        XCTAssertTrue(try XCTUnwrap(StudioProjectHistory.metadata(firstID, root: root)).checkpoint)
    }

    func testPointerFailureStillLeavesRecoverablePoseVersion() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10)
        let pointer = root.appendingPathComponent("last-project.json")
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.createDirectory(at: pointer, withIntermediateDirectories: false)
        try Data([1]).write(to: pointer.appendingPathComponent("blocker"))
        let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
        var offset = instance.offset; offset[0] += 5
        _ = await model.transform(.init(objectID: object.id, instanceID: instance.id,
            offset: offset, rotation: instance.rotation, scale: instance.scale))
        XCTAssertTrue(model.dirty)
        XCTAssertTrue(model.error?.contains("automatic recovery could not be updated") == true)
        let vertices = model.meshes.flatMap(\.vertices)
        let versions = try await model.projectVersions(projectID: model.historyProjectID)
        let moved = try XCTUnwrap(versions.first { $0.poses != nil })
        XCTAssertTrue(StudioProjectHistory.isPoseArchive(try StudioProjectHistory.archive(moved.id, root: root)))
        try FileManager.default.removeItem(at: pointer)
        let restored = await model.restoreProjectVersion(moved)
        XCTAssertTrue(restored); XCTAssertNil(model.error); assertGeometry(model, matches: vertices)
    }

    func testCorruptPoseHistoryCannotUseStaleRowOrReplaceLiveProject() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10); try await move(model, by: 4)
        let id = try XCTUnwrap(try record(root)["snapshotID"].flatMap(UUID.init(uuidString:)))
        let staleRow = try XCTUnwrap(StudioProjectHistory.metadata(id, root: root))
        await model.newProject(); await model.addShape(.cube, size: 7)
        let liveID = model.historyProjectID, revision = model.documentRevision, undo = model.canUndo
        let vertices = model.meshes.flatMap(\.vertices)
        let file = root.appendingPathComponent("Projects/" + id.uuidString + ".json")
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        raw.removeValue(forKey: "poses")
        let damaged = try JSONSerialization.data(withJSONObject: raw)
        try damaged.write(to: file, options: .atomic)
        let restored = await model.restoreProjectVersion(staleRow)
        XCTAssertFalse(restored); XCTAssertNotNil(model.error)
        XCTAssertEqual(model.historyProjectID, liveID); XCTAssertEqual(model.documentRevision, revision)
        XCTAssertEqual(model.canUndo, undo); assertGeometry(model, matches: vertices)
        XCTAssertEqual(try Data(contentsOf: file), damaged, "Failed restore preserves evidence")
    }

    func testRawManagedCopiesAreRefusedWithoutChangingDocument() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10); try await move(model)
        let id = try XCTUnwrap(try record(root)["snapshotID"].flatMap(UUID.init(uuidString:)))
        let alias = try StudioProjectHistory.archive(id, root: root)
        let tile = try StudioProjectLibrary.read(model.historyProjectID, root: root)
        let libraryBase = try StudioProjectLibrary.archive(tile, root: root)
        let identity = model.historyProjectID, revision = model.documentRevision
        let vertices = model.meshes.flatMap(\.vertices)
        let copied = root.appendingPathComponent(id.uuidString + ".pose.3mf")
        try FileManager.default.copyItem(at: alias, to: copied)
        for url in [alias, copied, libraryBase] {
            await model.open(url: url)
            XCTAssertNotNil(model.error)
            XCTAssertEqual(model.historyProjectID, identity); XCTAssertEqual(model.documentRevision, revision)
            assertGeometry(model, matches: vertices)
        }
        await model.addModels([alias])
        XCTAssertNotNil(model.error); XCTAssertEqual(model.documentRevision, revision)

        // A renamed managed link has no pose suffix but still contains the
        // unshifted base, and a symlink must not bypass the directory guard.
        let renamed = root.appendingPathComponent("Projects/Renamed.3mf")
        try FileManager.default.linkItem(at: alias, to: renamed)
        let symlink = root.appendingPathComponent("Linked.3mf")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: renamed)
        let libraryLink = root.appendingPathComponent("Linked library.3mf")
        try FileManager.default.createSymbolicLink(at: libraryLink, withDestinationURL: libraryBase)
        for url in [renamed, symlink, libraryLink] {
            await model.open(url: url)
            XCTAssertNotNil(model.error)
            XCTAssertEqual(model.historyProjectID, identity); XCTAssertEqual(model.documentRevision, revision)
            assertGeometry(model, matches: vertices)
        }
        await model.addModels([symlink])
        XCTAssertNotNil(model.error); XCTAssertEqual(model.documentRevision, revision)

        // A real external 3MF, including a sibling with a similar prefix,
        // remains importable rather than being mistaken for managed storage.
        let externalFolder = root.appendingPathComponent("Projects-old", isDirectory: true)
        try FileManager.default.createDirectory(at: externalFolder, withIntermediateDirectories: true)
        let external = externalFolder.appendingPathComponent("Export.3mf")
        try FileManager.default.copyItem(at: StudioModel.sampleFixture, to: external)
        await model.open(url: external)
        XCTAssertNil(model.error); XCTAssertNotEqual(model.historyProjectID, identity)
        XCTAssertFalse(model.objects.isEmpty)
    }

    func testDeletedPoseSidecarCannotFallBackToBareBaseUsingStaleHistoryRow() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10); try await move(model, by: 8)
        let state = try XCTUnwrap(try record(root)["snapshotID"].flatMap(UUID.init(uuidString:)))
        let stale = try XCTUnwrap(StudioProjectHistory.metadata(state, root: root))
        let alias = try StudioProjectHistory.archive(state, root: root)
        await model.newProject(); await model.addShape(.cube, size: 3)
        let live = model.historyProjectID, revision = model.documentRevision
        let vertices = model.meshes.flatMap(\.vertices), undo = model.canUndo
        try FileManager.default.removeItem(at: root.appendingPathComponent("Projects/" + state.uuidString + ".json"))
        let restored = await model.restoreProjectVersion(stale)
        XCTAssertFalse(restored); XCTAssertNotNil(model.error)
        XCTAssertEqual(model.historyProjectID, live); XCTAssertEqual(model.documentRevision, revision)
        XCTAssertEqual(model.canUndo, undo); assertGeometry(model, matches: vertices)
        XCTAssertTrue(FileManager.default.fileExists(atPath: alias.path))
    }

    func testHomeMigrationFromLatestPoseHistoryKeepsPositionsWithoutRecompression() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10); try await move(model, by: 6.25)
        let id = model.historyProjectID, vertices = model.meshes.flatMap(\.vertices)
        try FileManager.default.removeItem(at: root.appendingPathComponent("Library"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("last-project.json"))
        var saves = 0
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "save" { saves += 1 }; return response
        })
        await restarted.start(); XCTAssertNil(restarted.error)
        let migrated = try XCTUnwrap(restarted.libraryProjects.first { $0.id == id })
        XCTAssertNotNil(migrated.poses)
        let opened = await restarted.openLibraryProject(migrated)
        XCTAssertTrue(opened); XCTAssertNil(restarted.error)
        assertGeometry(restarted, matches: vertices); XCTAssertEqual(saves, 0)
    }
}
