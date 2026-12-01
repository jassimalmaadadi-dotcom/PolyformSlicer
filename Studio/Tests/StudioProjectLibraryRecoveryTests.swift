import XCTest
@testable import Studio

@MainActor final class StudioProjectLibraryRecoveryTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioLibraryRecovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private final class AcceptedRefreshFailure {
        var command: String?
        var accepted = 0
        var failedSnapshots = 0
        private var failNextSnapshot = false

        func intercept(_ request: [String: Any], _ response: [String: Any]) -> [String: Any] {
            if let command, request["command"] as? String == command, response["success"] as? Bool == true {
                self.command = nil; accepted += 1; failNextSnapshot = true
                var interrupted = response
                interrupted.removeValue(forKey: "document")
                interrupted["document_refresh_required"] = true
                return interrupted
            }
            if failNextSnapshot, request["command"] as? String == "snapshot", request["refresh_retry"] as? Bool == true {
                failNextSnapshot = false; failedSnapshots += 1
                return ["success": false, "error": "Injected presentation snapshot failure"]
            }
            return response
        }
    }

    func testLibraryOpenWithUnavailableStagedSceneKeepsPreviousProject() async throws {
        let root = try makeRoot(), failure = AcceptedRefreshFailure()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: failure.intercept)
        await model.start(); await model.addShape(.cube, size: 10)
        XCTAssertNil(model.error)
        let originalID = model.historyProjectID
        let originalTile = try XCTUnwrap(model.libraryProjects.first { $0.id == originalID })
        await model.newProject(); await model.addShape(.cube, size: 20); await model.addShape(.cube, size: 5)
        XCTAssertNil(model.error)
        let requestedID = model.historyProjectID
        let requestedTile = try XCTUnwrap(model.libraryProjects.first { $0.id == requestedID })
        let returned = await model.openLibraryProject(originalTile)
        XCTAssertTrue(returned); XCTAssertEqual(model.objects.count, 1)
        let original = try StudioProjectLibrary.read(originalID, root: root)
        let manifest = root.appendingPathComponent("Library/" + originalID.uuidString + "/project.json")
        let originalManifest = try Data(contentsOf: manifest)
        let archive = try StudioProjectLibrary.archive(original, root: root)
        let originalArchive = try Data(contentsOf: archive), generation = model.lane.generation

        model.notice = "An import note from the previous project"
        model.noticeStays = true
        model.noticeAction = StudioNoticeAction(title: "Previous action") {}
        model.multiSelectMode = true
        failure.command = "open"
        let opened = await model.openLibraryProject(requestedTile)
        XCTAssertFalse(opened); XCTAssertNotNil(model.error)
        XCTAssertEqual(failure.accepted, 1); XCTAssertEqual(failure.failedSnapshots, 0)
        XCTAssertFalse(model.needsDocumentRefresh)
        XCTAssertEqual(model.historyProjectID, originalID)
        XCTAssertEqual(model.objects.count, 1)
        XCTAssertEqual(model.notice, "An import note from the previous project")
        XCTAssertNotNil(model.noticeAction); XCTAssertTrue(model.multiSelectMode)
        XCTAssertEqual(model.lane.generation, generation)

        let retried = await model.openLibraryProject(requestedTile)
        XCTAssertTrue(retried); XCTAssertNil(model.error)
        XCTAssertEqual(model.historyProjectID, requestedID)
        XCTAssertEqual(model.title, requestedTile.title)
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertNil(model.notice); XCTAssertNil(model.noticeAction); XCTAssertFalse(model.multiSelectMode)
        XCTAssertGreaterThan(model.lane.generation, generation)
        XCTAssertEqual(try Data(contentsOf: manifest), originalManifest)
        XCTAssertEqual(try Data(contentsOf: archive), originalArchive)
        XCTAssertEqual(try StudioProjectLibrary.read(originalID, root: root).archiveID, original.archiveID)
    }

    func testLostOpenCommitReplyReconcilesBeforeAnEditOrSave() async throws {
        try await exerciseLostOpenCommitReply(failReadback: false)
    }

    func testUnconfirmedOpenCommitBlocksEditingAndSavingUntilRelaunch() async throws {
        try await exerciseLostOpenCommitReply(failReadback: true)
    }

    private func exerciseLostOpenCommitReply(failReadback: Bool) async throws {
        let root = try makeRoot()
        var loseCommitReply = false, lostReplies = 0, readbacks = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, reply in
            if loseCommitReply, request["command"] as? String == "open_commit", reply["success"] as? Bool == true {
                loseCommitReply = false; lostReplies += 1
                return ["success": false, "error": "Injected lost reply after native open committed"]
            }
            if request["command"] as? String == "open_discard" {
                readbacks += 1
                if failReadback { return ["success": false, "error": "Injected readback failure"] }
            }
            return reply
        })
        await model.start(); await model.addShape(.cube, size: 10)
        let firstID = model.historyProjectID
        let first = try StudioProjectLibrary.read(firstID, root: root)
        await model.newProject(); await model.addShape(.cube, size: 20); await model.addShape(.cube, size: 5)
        let secondID = model.historyProjectID
        let second = try StudioProjectLibrary.read(secondID, root: root)
        let returned = await model.openLibraryProject(first)
        XCTAssertTrue(returned)
        XCTAssertEqual(model.objects.count, 1)
        let savedFirst = try StudioProjectLibrary.read(firstID, root: root)
        func archiveBytes(_ entry: StudioLibraryProject) throws -> Data {
            try Data(contentsOf: StudioProjectLibrary.archive(entry, root: root))
        }
        let firstBytes = try archiveBytes(savedFirst), secondBytes = try archiveBytes(second)

        loseCommitReply = true
        let opened = await model.openLibraryProject(second)
        XCTAssertEqual(lostReplies, 1)
        XCTAssertEqual(readbacks, 1)
        XCTAssertEqual(opened, !failReadback)
        XCTAssertEqual(model.needsDocumentRefresh, failReadback)
        XCTAssertEqual(model.historyProjectID, failReadback ? firstID : secondID)
        XCTAssertEqual(model.objects.count, failReadback ? 1 : 2)
        await model.addShape(.cube, size: 6)
        let saved = await model.saveBeforeLeavingWorkspace()
        XCTAssertEqual(saved, !failReadback)
        let autosaved = await model.flushAutosave()
        XCTAssertEqual(autosaved, !failReadback)

        let currentFirst = try StudioProjectLibrary.read(firstID, root: root)
        let currentSecond = try StudioProjectLibrary.read(secondID, root: root)
        XCTAssertEqual(currentFirst, savedFirst)
        XCTAssertEqual(try archiveBytes(currentFirst), firstBytes)
        XCTAssertEqual(currentSecond.objectCount, failReadback ? 2 : 3)
        if failReadback {
            XCTAssertEqual(model.objects.count, 1)
            XCTAssertEqual(currentSecond, second)
            XCTAssertEqual(try archiveBytes(currentSecond), secondBytes)
        }
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await restarted.start()
        XCTAssertNil(restarted.error)
        XCTAssertEqual(restarted.historyProjectID, failReadback ? firstID : secondID)
        XCTAssertEqual(restarted.objects.count, failReadback ? 1 : 3)
    }

    func testAcceptedNewProjectBindsNewIdentityWhenPresentationRefreshFails() async throws {
        let root = try makeRoot(), failure = AcceptedRefreshFailure()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: failure.intercept)
        await model.start(); await model.addShape(.cube, size: 10)
        XCTAssertNil(model.error)
        let originalID = model.historyProjectID
        let original = try StudioProjectLibrary.read(originalID, root: root)
        let manifest = root.appendingPathComponent("Library/" + originalID.uuidString + "/project.json")
        let originalManifest = try Data(contentsOf: manifest)
        let archive = try StudioProjectLibrary.archive(original, root: root)
        let originalArchive = try Data(contentsOf: archive), generation = model.lane.generation
        failure.command = "new_project"
        await model.newProject()
        XCTAssertNotNil(model.error); XCTAssertTrue(model.needsDocumentRefresh)
        XCTAssertEqual(failure.accepted, 1); XCTAssertEqual(failure.failedSnapshots, 1)
        let newID = model.historyProjectID
        XCTAssertNotEqual(newID, originalID)
        XCTAssertGreaterThan(model.lane.generation, generation)

        await model.addShape(.cube, size: 5)
        XCTAssertNil(model.error); XCTAssertFalse(model.needsDocumentRefresh)
        XCTAssertEqual(model.historyProjectID, newID); XCTAssertEqual(model.objects.count, 1)
        XCTAssertEqual(try StudioProjectLibrary.read(newID, root: root).objectCount, 1)
        XCTAssertEqual(try Data(contentsOf: manifest), originalManifest)
        XCTAssertEqual(try Data(contentsOf: archive), originalArchive)
    }

    func testDeleteAllSurvivesSwitchAndRelaunchWithIdentityAndConfiguration() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSample()
        XCTAssertNil(model.error)
        let id = model.historyProjectID, selection = model.selection
        let tile = try XCTUnwrap(model.libraryProjects.first { $0.id == id })
        let result1 = await model.renameLibraryProject(tile, to: "Empty project")
        XCTAssertTrue(result1)
        model.selectAllObjects(); await model.deleteSelection()
        XCTAssertNil(model.error); XCTAssertTrue(model.objects.isEmpty)
        _ = await model.updateSettings(["wall_loops": "4"])
        XCTAssertNil(model.error); XCTAssertEqual(model.effectiveSettings["wall_loops"], "4")
        XCTAssertTrue(model.changedSinceExport, "Deleting the last object changes the project")
        let result2 = await model.saveBeforeLeavingWorkspace()
        XCTAssertTrue(result2)
        let empty = try XCTUnwrap(model.libraryProjects.first { $0.id == id })
        XCTAssertTrue(empty.isEmpty)
        await model.newProject(); await model.openSample()
        let result3 = await model.openLibraryProject(empty)
        XCTAssertTrue(result3)
        XCTAssertEqual(model.historyProjectID, id); XCTAssertEqual(model.title, "Empty project")
        XCTAssertTrue(model.objects.isEmpty); XCTAssertEqual(model.selection, selection)
        XCTAssertEqual(model.effectiveSettings["wall_loops"], "4")
        XCTAssertTrue(model.changedSinceExport)
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertEqual(restarted.historyProjectID, id)
        XCTAssertEqual(restarted.title, "Empty project"); XCTAssertTrue(restarted.objects.isEmpty)
        XCTAssertEqual(restarted.selection, selection); XCTAssertTrue(restarted.changedSinceExport)
        XCTAssertEqual(restarted.effectiveSettings["wall_loops"], "4")
    }

    func testStartupReconcilesRecoveryNewerThanLibraryBeforeSwitching() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSample()
        let id = model.historyProjectID
        let manifest = root.appendingPathComponent("Library/" + id.uuidString + "/project.json")
        let oldManifest = try Data(contentsOf: manifest)
        await model.duplicateSelected()
        XCTAssertNil(model.error)
        let expectedCount = model.objects.count
        XCTAssertGreaterThan(expectedCount, 1)
        try oldManifest.write(to: manifest, options: .atomic) // interruption after pointer commit, before tile commit
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertEqual(restarted.objects.count, expectedCount)
        let reconciled = try XCTUnwrap(restarted.libraryProjects.first { $0.id == id })
        XCTAssertEqual(reconciled.objectCount, expectedCount)
        await restarted.newProject(); await restarted.openSample()
        let result4 = await restarted.openLibraryProject(reconciled)
        XCTAssertTrue(result4)
        XCTAssertEqual(restarted.historyProjectID, id); XCTAssertEqual(restarted.objects.count, expectedCount)
    }

    func testMalformedEmptySetupDoesNotReplaceLiveProjectOrUndo() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSample()
        let emptyID = model.historyProjectID
        model.selectAllObjects(); await model.deleteSelection()
        let empty = try XCTUnwrap(model.libraryProjects.first { $0.id == emptyID })
        await model.newProject(); await model.openSample()
        await model.duplicateSelected()
        let currentID = model.historyProjectID, currentObjects = model.objects, revision = model.documentRevision
        let undo = model.canUndo, redo = model.canRedo
        let file = root.appendingPathComponent("Library/" + emptyID.uuidString + "/project.json")
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let setupData = try XCTUnwrap((manifest["emptySetup"] as? String).flatMap { Data(base64Encoded: $0) })
        var setup = try XCTUnwrap(JSONSerialization.jsonObject(with: setupData) as? [String: Any])
        var config = try XCTUnwrap(setup["config"] as? [String: String])
        config["wall_loops"] = "invalid"
        setup["config"] = config
        manifest["emptySetup"] = try JSONSerialization.data(withJSONObject: setup).base64EncodedString()
        try JSONSerialization.data(withJSONObject: manifest).write(to: file, options: .atomic)
        let opened = await model.openLibraryProject(empty)
        XCTAssertFalse(opened); XCTAssertNotNil(model.error)
        XCTAssertEqual(model.historyProjectID, currentID); XCTAssertEqual(model.objects, currentObjects)
        XCTAssertEqual(model.documentRevision, revision); XCTAssertEqual(model.canUndo, undo); XCTAssertEqual(model.canRedo, redo)
    }

    func testFailedRecoveryBlocksAllReplacementPaths() async throws {
        final class Injection { var enabled = false }
        let injection = Injection(), root = try makeRoot()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if injection.enabled, request["command"] as? String == "save", request["recovery"] as? Bool == true {
                return ["success": false, "error": "Injected recovery failure"]
            }
            return response
        })
        await model.start(); await model.openSample()
        let id = model.historyProjectID, object = try XCTUnwrap(model.objects.first)
        let tile = try XCTUnwrap(model.libraryProjects.first { $0.id == id })
        injection.enabled = true
        await model.rename(object, to: "Live unsaved change")
        XCTAssertNotNil(model.error)
        let names = model.objects.map(\.name)
        XCTAssertTrue(names.contains("Live unsaved change"))
        let result5 = await model.saveBeforeLeavingWorkspace()
        XCTAssertFalse(result5)
        await model.importFiles([StudioModel.sampleFixture], append: false)
        XCTAssertEqual(model.historyProjectID, id); XCTAssertEqual(model.objects.map(\.name), names)
        await model.newProject()
        XCTAssertEqual(model.historyProjectID, id); XCTAssertEqual(model.objects.map(\.name), names)
        let result6 = await model.openLibraryProject(tile)
        XCTAssertFalse(result6)
        XCTAssertEqual(model.historyProjectID, id); XCTAssertEqual(model.objects.map(\.name), names)
    }

    func testFilesSaveFlagAndBookmarkSurviveSwitchAndReopen() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        model.unsavableFolders = ["Projects", "Library", "Imports", "Exports"].map { root.appendingPathComponent($0, isDirectory: true) }
        let folder = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Bridge.3mf")
        try FileManager.default.copyItem(at: StudioModel.sampleFixture, to: file)
        await model.open(url: file)
        let id = model.historyProjectID
        XCTAssertNotNil(model.projectFile?.bookmark)
        await model.rename(try XCTUnwrap(model.objects.first), to: "Edited")
        XCTAssertTrue(model.changedSinceExport)
        let result7 = await model.saveProject()
        XCTAssertTrue(result7)
        let bookmark = try XCTUnwrap(model.projectFile?.bookmark)
        let result8 = await model.saveBeforeLeavingWorkspace()
        XCTAssertTrue(result8) // waits for metadata task
        let saved = try XCTUnwrap(model.libraryProjects.first { $0.id == id })
        XCTAssertFalse(saved.changedSinceExport); XCTAssertNotNil(saved.fileBookmark)
        await model.newProject(); await model.openSample()
        let result9 = await model.openLibraryProject(saved)
        XCTAssertTrue(result9)
        XCTAssertFalse(model.changedSinceExport); XCTAssertEqual(model.projectFile?.bookmark, bookmark)
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root); await restarted.start()
        XCTAssertFalse(restarted.changedSinceExport); XCTAssertEqual(restarted.projectFile?.bookmark, bookmark)
    }

    func testStaleFilesSaveCannotMarkNewEmptyStateSaved() throws {
        let root = try makeRoot(), id = UUID(), archive = UUID()
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let version = StudioProjectVersion(id: archive, projectID: id, title: "Project", created: Date(), objectCount: 1, checkpoint: false, triangles: [])
        try Data("archive".utf8).write(to: projects.appendingPathComponent(archive.uuidString + ".3mf"))
        try StudioProjectHistory.write(version, root: root)
        try StudioProjectLibrary.publish(version, root: root, changedSinceExport: true)
        try StudioProjectLibrary.publishEmpty(id: id, title: "Project", baseArchiveID: archive, root: root, fileBookmark: nil)
        try StudioProjectLibrary.markSavedToFiles(id: id, archiveID: archive, fileBookmark: nil, root: root)
        let current = try StudioProjectLibrary.read(id, root: root)
        XCTAssertTrue(current.isEmpty); XCTAssertTrue(current.changedSinceExport)
    }

    func testStaleFilesSaveCannotOverwriteNewerArchive() throws {
        let root = try makeRoot(), id = UUID()
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        func version() throws -> StudioProjectVersion {
            let value = StudioProjectVersion(id: UUID(), projectID: id, title: "Project", created: Date(), objectCount: 1, checkpoint: false, triangles: [])
            try Data("archive".utf8).write(to: projects.appendingPathComponent(value.id.uuidString + ".3mf"))
            try StudioProjectHistory.write(value, root: root)
            return value
        }
        let old = try version(); try StudioProjectLibrary.publish(old, root: root, changedSinceExport: true)
        let newer = try version(); try StudioProjectLibrary.publish(newer, root: root, changedSinceExport: true)
        try StudioProjectLibrary.markSavedToFiles(id: id, archiveID: old.id, fileBookmark: nil, root: root)
        let current = try StudioProjectLibrary.read(id, root: root)
        XCTAssertEqual(current.archiveID, newer.id); XCTAssertTrue(current.changedSinceExport)
    }
}

extension StudioProjectLibraryRecoveryTests {
    func testDeleteInactiveProjectAndRestorePreserveCurrentDocumentAndUndo() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10)
        let original = try XCTUnwrap(model.libraryProjects.first)
        let archive = try StudioProjectLibrary.archive(original, root: root), bytes = try Data(contentsOf: archive)
        await model.newProject(); await model.addShape(.cube, size: 20)
        let currentID = model.historyProjectID, objects = model.objects, canUndo = model.canUndo, revision = model.documentRevision
        let deleted = await model.deleteLibraryProject(original)
        XCTAssertTrue(deleted); XCTAssertNil(model.error)
        XCTAssertEqual(model.historyProjectID, currentID); XCTAssertEqual(model.objects, objects)
        XCTAssertEqual(model.canUndo, canUndo); XCTAssertEqual(model.documentRevision, revision)
        XCTAssertFalse(model.libraryProjects.contains { $0.id == original.id })
        XCTAssertEqual(try Data(contentsOf: archive), bytes)
        let removed = try XCTUnwrap(model.deletedLibraryProjects.first)
        let restored = await model.restoreDeletedLibraryProject(removed)
        XCTAssertTrue(restored); XCTAssertTrue(model.libraryProjects.contains { $0.id == original.id })
        XCTAssertEqual(model.historyProjectID, currentID); XCTAssertEqual(model.objects, objects)
        XCTAssertEqual(model.canUndo, canUndo); XCTAssertEqual(model.documentRevision, revision)
    }

    func testDeleteCurrentProjectSurvivesOldRecoveryPointerAndHistoryMigration() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10)
        let project = try XCTUnwrap(model.libraryProjects.first)
        let pointer = root.appendingPathComponent("last-project.json"), oldPointer = try Data(contentsOf: pointer)
        let history = try StudioProjectHistory.archive(project.archiveID, root: root), bytes = try Data(contentsOf: history)
        let deleted = await model.deleteLibraryProject(project)
        XCTAssertTrue(deleted); XCTAssertNil(model.error)
        XCTAssertNotEqual(model.historyProjectID, project.id); XCTAssertFalse(model.hasObjects)
        XCTAssertFalse(model.canUndo); XCTAssertTrue(model.libraryProjects.isEmpty)
        XCTAssertEqual(try Data(contentsOf: history), bytes)
        // Simulate interruption after the marker committed, before pointer cleanup.
        try oldPointer.write(to: pointer, options: .atomic)
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertFalse(restarted.hasObjects)
        XCTAssertNotEqual(restarted.historyProjectID, project.id)
        XCTAssertTrue(restarted.libraryProjects.isEmpty); XCTAssertEqual(restarted.deletedLibraryProjects.map(\.id), [project.id])
        await restarted.addShape(.cube, size: 5)
        XCTAssertNil(restarted.error)
        XCTAssertFalse(restarted.libraryProjects.contains { $0.id == project.id })
        XCTAssertEqual(try Data(contentsOf: history), bytes)
    }

    func testDeletedHistoryRestoreCreatesNewIdentityAndKeepsOriginalDeleted() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10)
        let project = try XCTUnwrap(model.libraryProjects.first)
        let version = try XCTUnwrap(try StudioProjectHistory.metadata(project.archiveID, root: root))
        let deleted = await model.deleteLibraryProject(project); XCTAssertTrue(deleted)
        let restored = await model.restoreProjectVersion(version)
        XCTAssertTrue(restored); XCTAssertNil(model.error); XCTAssertTrue(model.hasObjects)
        XCTAssertNotEqual(model.historyProjectID, project.id)
        XCTAssertTrue(try StudioProjectLibrary.isDeleted(project.id, root: root))
        XCTAssertEqual(model.deletedLibraryProjects.map(\.id), [project.id])
        XCTAssertFalse(model.libraryProjects.contains { $0.id == project.id })
    }

    func testDeleteRejectsStaleSnapshotCancellationAndBusyLaneWithoutMutation() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10)
        let stale = try XCTUnwrap(model.libraryProjects.first)
        let renamed = await model.renameLibraryProject(stale, to: "Newest title"); XCTAssertTrue(renamed)
        let rejected = await model.deleteLibraryProject(stale); XCTAssertFalse(rejected)
        let current = try XCTUnwrap(model.libraryProjects.first)
        XCTAssertFalse(try StudioProjectLibrary.isDeleted(current.id, root: root))
        let canceled = Task { @MainActor in
            while !Task.isCancelled { await Task.yield() }
            return await model.deleteLibraryProject(current)
        }
        canceled.cancel(); let canceledResult = await canceled.value; XCTAssertFalse(canceledResult)
        try await model.lane.run(.read, label: "Hold lane for deletion test") {
            let busyResult = await model.deleteLibraryProject(current)
            XCTAssertFalse(busyResult)
        }
        XCTAssertEqual(try StudioProjectLibrary.read(current.id, root: root), current)
        XCTAssertTrue(model.deletedLibraryProjects.isEmpty)

        // An out-of-band storage change must refresh Home after rejecting its
        // old confirmation, without replacing the current document or Undo.
        await model.newProject(); await model.addShape(.cube, size: 20)
        let liveID = model.historyProjectID, liveObjects = model.objects
        let liveRevision = model.documentRevision, liveUndo = model.canUndo
        let archive = try StudioProjectLibrary.archive(current, root: root), archiveBytes = try Data(contentsOf: archive)
        try StudioProjectLibrary.rename(current.id, title: "Changed outside Home", root: root)
        XCTAssertEqual(model.libraryProjects.first { $0.id == current.id }?.title, current.title)
        let rejectedAfterStorageChange = await model.deleteLibraryProject(current)
        XCTAssertFalse(rejectedAfterStorageChange)
        let refreshed = try XCTUnwrap(model.libraryProjects.first { $0.id == current.id })
        XCTAssertEqual(refreshed.title, "Changed outside Home")
        XCTAssertFalse(try StudioProjectLibrary.isDeleted(current.id, root: root))

        let removed = await model.deleteLibraryProject(refreshed); XCTAssertTrue(removed)
        let oldDeletion = try XCTUnwrap(model.deletedLibraryProjects.first { $0.id == current.id })
        try StudioProjectLibrary.restore(oldDeletion, root: root)
        let newerDeletion = try StudioProjectLibrary.delete(refreshed, root: root)
        XCTAssertEqual(model.deletedLibraryProjects.first { $0.id == current.id }?.token, oldDeletion.token)
        let staleRestore = await model.restoreDeletedLibraryProject(oldDeletion)
        XCTAssertFalse(staleRestore)
        XCTAssertEqual(model.deletedLibraryProjects.first { $0.id == current.id }, newerDeletion)
        XCTAssertFalse(model.libraryProjects.contains { $0.id == current.id })
        let restoredLatest = await model.restoreDeletedLibraryProject(newerDeletion)
        XCTAssertTrue(restoredLatest)
        XCTAssertEqual(model.libraryProjects.first { $0.id == current.id }, refreshed)
        XCTAssertEqual(model.historyProjectID, liveID); XCTAssertEqual(model.objects, liveObjects)
        XCTAssertEqual(model.documentRevision, liveRevision); XCTAssertEqual(model.canUndo, liveUndo)
        XCTAssertEqual(try Data(contentsOf: archive), archiveBytes)
    }

    func testAcceptedDeleteResetKeepsDeletionWhenPresentationRefreshFails() async throws {
        let root = try makeRoot(), failure = AcceptedRefreshFailure()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: failure.intercept)
        await model.start(); await model.addShape(.cube, size: 10)
        let project = try XCTUnwrap(model.libraryProjects.first)
        failure.command = "new_project"
        let result = await model.deleteLibraryProject(project)
        XCTAssertFalse(result); XCTAssertNotNil(model.error)
        XCTAssertEqual(failure.accepted, 1); XCTAssertTrue(model.needsDocumentRefresh)
        XCTAssertNotEqual(model.historyProjectID, project.id)
        XCTAssertTrue(try StudioProjectLibrary.isDeleted(project.id, root: root))
        XCTAssertFalse(model.libraryProjects.contains { $0.id == project.id })
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertFalse(restarted.hasObjects)
        XCTAssertTrue(restarted.libraryProjects.isEmpty)
        XCTAssertEqual(restarted.deletedLibraryProjects.map(\.id), [project.id])
    }
}

extension StudioProjectLibraryRecoveryTests {
    func testDeleteDoesNotApplyOrDiscardPendingProcessEdits() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10)
        let project = try XCTUnwrap(model.libraryProjects.first), original = model.effectiveSettings
        let draft = StudioSettingsDraft(); model.settingsDraft = draft
        draft.begin(values: original, definitions: model.settingDefinitions, materialCount: model.selection.filaments.count)
        draft.setValue("0.24", for: "layer_height")
        XCTAssertTrue(draft.hasChanges)
        let result = await model.deleteLibraryProject(project)
        XCTAssertFalse(result); XCTAssertTrue(draft.hasChanges)
        XCTAssertEqual(model.effectiveSettings, original)
        XCTAssertFalse(try StudioProjectLibrary.isDeleted(project.id, root: root))
        XCTAssertEqual(model.historyProjectID, project.id)
    }

    func testDelayedAutosaveCannotRepublishDeletedProject() async throws {
        let root = try makeRoot(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 10)
        let project = try XCTUnwrap(model.libraryProjects.first), object = try XCTUnwrap(model.objects.first)
        let pointer = root.appendingPathComponent("last-project.json"), originalPointer = try Data(contentsOf: pointer)
        let archive = try StudioProjectLibrary.archive(project, root: root), bytes = try Data(contentsOf: archive)
        _ = try StudioProjectLibrary.delete(project, root: root)
        // Simulate a delayed edit arriving in the deletion/reset interruption window.
        await model.rename(object, to: "Late edit")
        XCTAssertNotNil(model.error)
        XCTAssertTrue(try StudioProjectLibrary.isDeleted(project.id, root: root))
        XCTAssertTrue(try StudioProjectLibrary.list(root: root).isEmpty)
        XCTAssertEqual(try Data(contentsOf: archive), bytes)
        XCTAssertEqual(try Data(contentsOf: pointer), originalPointer)
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await restarted.start()
        XCTAssertFalse(restarted.hasObjects); XCTAssertTrue(restarted.libraryProjects.isEmpty)
        XCTAssertEqual(restarted.deletedLibraryProjects.map(\.id), [project.id])
    }
}
