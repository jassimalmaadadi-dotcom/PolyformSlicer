import XCTest
@testable import Studio

/// Recent projects (desktop's Home page list): newest first, once per file,
/// kept across launches, at most 12; a file that's gone leaves the list.
@MainActor final class StudioRecentProjectsTests: XCTestCase {
    /// Studio's own temporary copies are never bookmarked, so test files live in Application Support.
    private func folder() throws -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioRecentTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        return base
    }

    private var sample: URL { Bundle.main.bundleURL.appendingPathComponent("Fixtures/painted-two-material-bridge.3mf") }

    func testSafeReplacementPublishesCompleteCopyAndFailedSourcePreservesOriginal() throws {
        let base = try folder(), destination = base.appendingPathComponent("Original.3mf")
        let staged = base.appendingPathComponent("Staged.3mf")
        let original = Data("original complete project".utf8), replacement = Data(repeating: 0x5a, count: 8192)
        try original.write(to: destination); try replacement.write(to: staged)
        try StudioProjectFileLink.replace(destination, with: staged)
        XCTAssertEqual(try Data(contentsOf: destination), replacement)
        XCTAssertEqual(try Data(contentsOf: staged), replacement)
        XCTAssertThrowsError(try StudioProjectFileLink.replace(destination, with: base.appendingPathComponent("Missing.3mf")))
        XCTAssertEqual(try Data(contentsOf: destination), replacement, "A failed save must not truncate the existing project")
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: base.path).contains { $0.hasSuffix(".studio-save") })
    }

    func testRecentProjectsAreNewestFirstOncePerFileAndRemembered() throws {
        let base = try folder()
        let a = base.appendingPathComponent("Bridge.3mf"), b = base.appendingPathComponent("Other.3mf")
        try FileManager.default.copyItem(at: sample, to: a)
        try FileManager.default.copyItem(at: sample, to: b)
        let recent = StudioRecentProjects(root: base)
        recent.add(try XCTUnwrap(StudioRecentProjects.entry(for: a)))
        recent.add(try XCTUnwrap(StudioRecentProjects.entry(for: b)))
        recent.add(try XCTUnwrap(StudioRecentProjects.entry(for: a)))
        XCTAssertEqual(recent.items.map(\.name), ["Bridge", "Other"], "Newest first, once per file")
        XCTAssertEqual(StudioRecentProjects(root: base).items.map(\.name), ["Bridge", "Other"], "Kept across launches")
        XCTAssertEqual(recent.url(for: recent.items[0])?.standardizedFileURL.path, a.standardizedFileURL.path)

        try FileManager.default.removeItem(at: b)
        XCTAssertNil(recent.url(for: recent.items[1]), "A file that is gone opens nothing…")
        XCTAssertEqual(recent.items.map(\.name), ["Bridge"], "…and leaves the list")
        XCTAssertNil(StudioRecentProjects.entry(for: FileManager.default.temporaryDirectory.appendingPathComponent("Dropped.3mf")),
                     "Studio's temporary copies aren't kept")
        recent.clear()
        XCTAssertTrue(StudioRecentProjects(root: base).items.isEmpty)
    }

    func testTheListKeepsTwelve() throws {
        let base = try folder()
        let recent = StudioRecentProjects(root: base)
        for index in 0..<14 {
            let file = base.appendingPathComponent("Model \(index).stl")
            try Data("solid x\nendsolid x\n".utf8).write(to: file)
            recent.add(try XCTUnwrap(StudioRecentProjects.entry(for: file)))
        }
        XCTAssertEqual(recent.items.count, StudioRecentProjects.limit)
        XCTAssertEqual(recent.items.first?.name, "Model 13")
        XCTAssertNil(recent.items.first?.thumbnail, "Only a 3MF brings a picture")
    }

    func testOpeningAProjectAddsItAndAddingModelsDoesNot() async throws {
        let base = try folder()
        let file = base.appendingPathComponent("Bridge.3mf")
        try FileManager.default.copyItem(at: sample, to: file)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioRecent-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.open(url: file)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.recent.items.map(\.name), ["Bridge"])
        await model.open(url: file, append: true)
        XCTAssertEqual(model.recent.items.count, 1, "Adding models isn't opening a project")
    }
}

@MainActor final class StudioProjectLibraryTests: XCTestCase {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioLibrary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func version(_ project: UUID, name: String, root: URL, bytes: String = "complete archive", date: Date = Date()) throws -> StudioProjectVersion {
        let value = StudioProjectVersion(id: UUID(), projectID: project, title: name, created: date, objectCount: 1,
                                         checkpoint: false, triangles: [[0,0,0,1,0,0,0,1,0]])
        try Data(bytes.utf8).write(to: root.appendingPathComponent("Projects/" + value.id.uuidString + ".3mf"))
        try StudioProjectHistory.write(value, root: root)
        return value
    }
    func testOwnedProjectsSurviveRecoveryPruningAndUpdateOneTilePerProject() throws {
        let root = try root(), id = UUID()
        let first = try version(id, name: "First", root: root)
        try StudioProjectLibrary.publish(first, root: root)
        let old = try XCTUnwrap(StudioProjectLibrary.list(root: root).first)
        try FileManager.default.removeItem(at: StudioProjectHistory.archive(first.id, root: root))
        XCTAssertEqual(try Data(contentsOf: StudioProjectLibrary.archive(old, root: root)), Data("complete archive".utf8))
        let next = try version(id, name: "Renamed", root: root, bytes: "new complete archive")
        try StudioProjectLibrary.publish(next, root: root)
        let items = try StudioProjectLibrary.list(root: root)
        XCTAssertEqual(items.count, 1); XCTAssertEqual(items.first?.title, "Renamed")
        XCTAssertEqual(try Data(contentsOf: StudioProjectLibrary.archive(try XCTUnwrap(items.first), root: root)), Data("new complete archive".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try StudioProjectHistory.archive(next.id, root: root).path))
    }
    func testFailedPublishKeepsPreviousManifestAndDoesNotFollowLibraryLink() throws {
        let root = try root(), id = UUID()
        let first = try version(id, name: "Safe", root: root)
        try StudioProjectLibrary.publish(first, root: root)
        let missing = StudioProjectVersion(id: UUID(), projectID: id, title: "Missing", created: Date(), objectCount: 1, checkpoint: false, triangles: [])
        XCTAssertThrowsError(try StudioProjectLibrary.publish(missing, root: root))
        XCTAssertEqual(try StudioProjectLibrary.read(id, root: root).archiveID, first.id)
        let linkedRoot = try self.root(), outside = try self.root()
        try FileManager.default.createSymbolicLink(at: linkedRoot.appendingPathComponent("Library"), withDestinationURL: outside)
        let linked = try version(UUID(), name: "Linked", root: linkedRoot)
        XCTAssertThrowsError(try StudioProjectLibrary.publish(linked, root: linkedRoot))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent(linked.projectID!.uuidString).path))
    }
    func testMigrationUsesNewestCopyAndPreservesUnreadableManifest() throws {
        let root = try root(), id = UUID()
        _ = try version(id, name: "Old", root: root, date: Date(timeIntervalSince1970: 1))
        let newest = try version(id, name: "New", root: root, date: Date(timeIntervalSince1970: 2))
        // History ordering is by archive mtime, so publish the chosen newest explicitly.
        try StudioProjectLibrary.publish(newest, root: root)
        let manifest = root.appendingPathComponent("Library/" + id.uuidString + "/project.json")
        let damaged = Data("keep this unreadable record".utf8)
        try damaged.write(to: manifest)
        try StudioProjectLibrary.migrateHistory(root: root)
        XCTAssertEqual(try Data(contentsOf: manifest), damaged)
        let readable = try StudioProjectLibrary.list(root: root)
        XCTAssertTrue(readable.isEmpty)
        XCTAssertEqual(StudioProjectLibrary.unreadableCount(root: root, readable: readable), 1)
    }
    func testSwitchingProjectsRetainsIdentityAndLatestEditsAcrossRestart() async throws {
        let root = try root(), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSample()
        XCTAssertNil(model.error)
        let firstID = model.historyProjectID
        let first = try XCTUnwrap(model.libraryProjects.first { $0.id == firstID })
        await model.newProject(); await model.openSample()
        let secondID = model.historyProjectID
        XCTAssertNotEqual(firstID, secondID)
        XCTAssertEqual(Set(model.libraryProjects.map(\.id)), [firstID, secondID])
        let reopened = await model.openLibraryProject(first)
        XCTAssertTrue(reopened)
        XCTAssertEqual(model.historyProjectID, firstID)
        let count = model.objects.count
        await model.duplicateSelected()
        XCTAssertEqual(model.objects.count, count + 1)
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertEqual(restarted.historyProjectID, firstID)
        XCTAssertEqual(restarted.objects.count, count + 1)
        XCTAssertEqual(restarted.libraryProjects.first { $0.id == firstID }?.objectCount, count + 1)
        XCTAssertTrue(restarted.unsavableFolders.contains(root.appendingPathComponent("Library", isDirectory: true)))
    }
    func testCorruptProjectDoesNotHideHealthyProjectOrEscapeUUIDArchive() throws {
        let root = try root(), a = UUID(), b = UUID()
        try StudioProjectLibrary.publish(version(a, name: "A", root: root), root: root)
        try StudioProjectLibrary.publish(version(b, name: "B", root: root), root: root)
        let corrupt = root.appendingPathComponent("Library/" + b.uuidString + "/project.json")
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: corrupt)) as? [String: Any])
        fields["archiveID"] = "../../external"
        try JSONSerialization.data(withJSONObject: fields).write(to: corrupt)
        XCTAssertThrowsError(try StudioProjectLibrary.read(b, root: root))
        XCTAssertEqual(try StudioProjectLibrary.list(root: root).map(\.id), [a])
        XCTAssertTrue(FileManager.default.fileExists(atPath: corrupt.path))
    }
}

extension StudioRecentProjectsTests {
    func testThumbnailProjectionKeepsRealSampledGeometryAndDepthOrder() throws {
        // Two coplanar triangles from the same model but at different depth.
        let back: [Float] = [0,0,0, 4,0,0, 0,4,0]
        let front: [Float] = [3,3,3, 7,3,3, 3,7,3]
        let result = try XCTUnwrap(StudioProjectThumbnailProjection.make([front, back]))
        XCTAssertEqual(result.faces.count, 2)
        XCTAssertEqual(result.faces.map(\.ordinal), [1, 0])
        XCTAssertEqual(result.faces[0].points[0].x, 0, accuracy: 1e-12)
        XCTAssertEqual(result.faces[0].points[0].y, 0, accuracy: 1e-12)
        XCTAssertTrue(result.faces.allSatisfy { $0.shade >= 0.52 && $0.shade <= 0.98 })
        XCTAssertLessThan(result.minX, result.maxX); XCTAssertLessThan(result.minY, result.maxY)
        XCTAssertTrue(StudioProjectThumbnailProjection.needsPoint(.zero, CGPoint(x: 0.2, y: 0), CGPoint(x: 0, y: 0.2)))
        XCTAssertFalse(StudioProjectThumbnailProjection.needsPoint(.zero, CGPoint(x: 5, y: 0), CGPoint(x: 0, y: 5)))
    }

    func testThumbnailProjectionHandlesMalformedAndExtremeMetadataAndCacheChanges() async throws {
        let valid: [Float] = [0,0,0, 4,0,0, 0,4,0]
        let changed: [Float] = [1,0,0, 4,0,0, 0,4,0]
        XCTAssertNil(StudioProjectThumbnailProjection.make([[1,2], [Float.nan,0,0,0,0,0,0,0,0]]))
        let huge: [Float] = [Float.greatestFiniteMagnitude,0,0, -Float.greatestFiniteMagnitude,0,0, 0,1,1]
        let safe = try XCTUnwrap(StudioProjectThumbnailProjection.make([huge]))
        XCTAssertTrue(safe.minX.isFinite && safe.maxX.isFinite && safe.faces[0].shade.isFinite)
        let cache = StudioProjectThumbnailCache()
        let one = await cache.projection([valid]), two = await cache.projection([changed]), three = await cache.projection([valid])
        let first = try XCTUnwrap(one), second = try XCTUnwrap(two), again = try XCTUnwrap(three)
        XCTAssertNotEqual(first.faces[0].points[0].x, second.faces[0].points[0].x)
        XCTAssertEqual(first.faces[0].points[0].x, again.faces[0].points[0].x)
        XCTAssertEqual(first.faces.count, again.faces.count)
    }
}

extension StudioProjectLibraryTests {
    func testDeleteKeepsArchivesHistoryAndExternalFilesAndSurvivesMigration() throws {
        let root = try root(), id = UUID()
        let version = try version(id, name: "Keep these bytes", root: root)
        let external = root.appendingPathComponent("Original in Files.3mf")
        try Data("external original".utf8).write(to: external)
        try StudioProjectLibrary.publish(version, root: root, fileBookmark: Data("bookmark sentinel".utf8))
        let project = try StudioProjectLibrary.read(id, root: root)
        let manifest = root.appendingPathComponent("Library/" + id.uuidString + "/project.json")
        let manifestBytes = try Data(contentsOf: manifest)
        let archive = try StudioProjectLibrary.archive(project, root: root), history = try StudioProjectHistory.archive(version.id, root: root)
        let archiveBytes = try Data(contentsOf: archive), historyBytes = try Data(contentsOf: history)
        let removed = try StudioProjectLibrary.delete(project, root: root)
        XCTAssertTrue(try StudioProjectLibrary.list(root: root).isEmpty)
        XCTAssertEqual(StudioProjectLibrary.unreadableCount(root: root, readable: []), 0)
        XCTAssertThrowsError(try StudioProjectLibrary.read(id, root: root))
        try StudioProjectLibrary.migrateHistory(root: root)
        XCTAssertTrue(try StudioProjectLibrary.list(root: root).isEmpty)
        XCTAssertEqual(try StudioProjectLibrary.deletedProjects(root: root), [removed])
        XCTAssertEqual(try Data(contentsOf: manifest), manifestBytes)
        XCTAssertEqual(try Data(contentsOf: archive), archiveBytes)
        XCTAssertEqual(try Data(contentsOf: history), historyBytes)
        XCTAssertEqual(try Data(contentsOf: external), Data("external original".utf8))
        try StudioProjectLibrary.restore(removed, root: root)
        XCTAssertEqual(try StudioProjectLibrary.list(root: root), [project])
        XCTAssertTrue(try StudioProjectLibrary.deletedProjects(root: root).isEmpty)
    }

    func testDeletedProjectRejectsPublicationAndStaleDeleteOrRestore() throws {
        let root = try root(), id = UUID(), version = try version(id, name: "Original", root: root)
        try StudioProjectLibrary.publish(version, root: root)
        let stale = try StudioProjectLibrary.read(id, root: root)
        try StudioProjectLibrary.rename(id, title: "Newer title", root: root)
        XCTAssertThrowsError(try StudioProjectLibrary.delete(stale, root: root))
        let current = try StudioProjectLibrary.read(id, root: root)
        let first = try StudioProjectLibrary.delete(current, root: root)
        XCTAssertThrowsError(try StudioProjectLibrary.publish(version, root: root))
        XCTAssertThrowsError(try StudioProjectLibrary.publishEmpty(id: id, title: "Empty", baseArchiveID: version.id, root: root, fileBookmark: nil))
        try StudioProjectLibrary.restore(first, root: root)
        let second = try StudioProjectLibrary.delete(current, root: root)
        XCTAssertNotEqual(first.token, second.token)
        XCTAssertThrowsError(try StudioProjectLibrary.restore(first, root: root))
        XCTAssertEqual(try StudioProjectLibrary.deletedProjects(root: root), [second])
    }

    func testMalformedOrLinkedDeletionMarkerCannotResurrectOrHideDamage() throws {
        let root = try root(), id = UUID(), version = try version(id, name: "Retained", root: root)
        try StudioProjectLibrary.publish(version, root: root)
        let marker = root.appendingPathComponent("Library/" + id.uuidString + "/deleted-project.json")
        try Data("not a deletion record".utf8).write(to: marker)
        XCTAssertThrowsError(try StudioProjectLibrary.read(id, root: root))
        try StudioProjectLibrary.migrateHistory(root: root)
        XCTAssertTrue(try StudioProjectLibrary.list(root: root).isEmpty)
        XCTAssertEqual(StudioProjectLibrary.unreadableCount(root: root, readable: []), 1)
        let outside = root.appendingPathComponent("outside-sentinel")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: outside)
        XCTAssertThrowsError(try StudioProjectLibrary.isDeleted(id, root: root))
        XCTAssertThrowsError(try StudioProjectLibrary.publish(version, root: root))
        XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))
    }

    func testCanceledDeletionDoesNotWriteMarker() async throws {
        let root = try root(), id = UUID(), version = try version(id, name: "Keep", root: root)
        try StudioProjectLibrary.publish(version, root: root)
        let project = try StudioProjectLibrary.read(id, root: root)
        let task = Task { @MainActor in
            while !Task.isCancelled { await Task.yield() }
            XCTAssertThrowsError(try StudioProjectLibrary.delete(project, root: root))
        }
        task.cancel(); try await task.value
        XCTAssertFalse(try StudioProjectLibrary.isDeleted(id, root: root))
        XCTAssertEqual(try StudioProjectLibrary.list(root: root), [project])
    }
}
