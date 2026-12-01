import Foundation

/// Durable project tiles are independent of the ten-copy recovery history.
/// A manifest is published only after its complete 3MF exists. No external
/// Files document or history checkpoint is removed by this store.
struct StudioLibraryProject: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    let archiveID: UUID
    var title: String
    let modified: Date
    let objectCount: Int
    let triangles: [[Float]]
    let fileBookmark: Data?
    let changedSinceExport: Bool
    var empty: Bool? = nil
    var emptySetup: Data? = nil
    var poses: Data? = nil
    var snapshotID: UUID? = nil
    /// Legacy/full checkpoints use their archive identity; pose/empty states
    /// have a distinct identity even while retaining that same full archive.
    var stateID: UUID { snapshotID ?? archiveID }
    var isEmpty: Bool { empty == true }
}

/// Removing a Home tile keeps its complete project and history recoverable.
struct StudioDeletedLibraryProject: Identifiable, Sendable, Equatable {
    var id: UUID { project.id }
    let project: StudioLibraryProject
    let token: UUID
    let deletedAt: Date
}

enum StudioProjectLibrary {
    private static let writeLock = NSLock()
    static let metadataLimit = 768 * 1024
    private struct DeletionRecord: Codable, Equatable {
        let projectID: UUID
        let stateID: UUID
        let token: UUID
        let deletedAt: Date
    }
    private static func deletionURL(_ id: UUID, root: URL) -> URL {
        root.appendingPathComponent("Library/" + id.uuidString + "/deleted-project.json")
    }
    private static func deletionRecord(_ id: UUID, root: URL) throws -> DeletionRecord? {
        let path = deletionURL(id, root: root)
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: path.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        // Check the parent and marker without following a replacement symlink.
        _ = try folder(id, root: root)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 4096 else {
            throw StudioProblem.message("This project's deletion record could not be read. Its files have been kept.")
        }
        let data = try Data(contentsOf: path)
        guard data.count <= 4096 else { throw StudioProblem.message("This project's deletion record is too large.") }
        let record = try JSONDecoder().decode(DeletionRecord.self, from: data)
        guard record.projectID == id, record.deletedAt.timeIntervalSince1970.isFinite else {
            throw StudioProblem.message("This project's deletion record is invalid. Its files have been kept.")
        }
        return record
    }
    static func isDeleted(_ id: UUID, root: URL) throws -> Bool {
        try deletionRecord(id, root: root) != nil
    }
    static func requireNotDeleted(_ id: UUID, root: URL) throws {
        guard try !isDeleted(id, root: root) else {
            throw StudioProblem.message("This project was deleted. Restore it from Recently deleted on Projects before editing it.")
        }
    }
    /// The marker is the deletion commit. Archive, manifest, history and the
    /// original Files document stay byte-identical; migration cannot undo it.
    static func delete(_ expected: StudioLibraryProject, root: URL) throws -> StudioDeletedLibraryProject {
        writeLock.lock(); defer { writeLock.unlock() }
        try Task.checkCancellation()
        guard try read(expected.id, root: root) == expected else {
            throw StudioProblem.message("This project changed. Review it on Projects before deleting it.")
        }
        let record = DeletionRecord(projectID: expected.id, stateID: expected.stateID, token: UUID(), deletedAt: Date())
        try JSONEncoder().encode(record).write(to: deletionURL(expected.id, root: root), options: .atomic)
        return StudioDeletedLibraryProject(project: expected, token: record.token, deletedAt: record.deletedAt)
    }
    /// A stale Undo or restore button cannot remove a newer deletion marker.
    static func restore(_ expected: StudioDeletedLibraryProject, root: URL) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        try Task.checkCancellation()
        guard let record = try deletionRecord(expected.id, root: root), record.token == expected.token,
              record.stateID == expected.project.stateID,
              try read(expected.id, root: root, includeDeleted: true) == expected.project else {
            throw StudioProblem.message("This deleted project changed. Open Recently deleted again before restoring it.")
        }
        try FileManager.default.removeItem(at: deletionURL(expected.id, root: root))
    }
    static func deletedProjects(root: URL) throws -> [StudioDeletedLibraryProject] {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("Library").path) else { return [] }
        let directory = try directory(root: root)
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).compactMap { entry in
            guard let id = UUID(uuidString: entry.lastPathComponent),
                  let record = try? deletionRecord(id, root: root),
                  let project = try? read(id, root: root, includeDeleted: true), record.stateID == project.stateID else { return nil }
            return StudioDeletedLibraryProject(project: project, token: record.token, deletedAt: record.deletedAt)
        }.sorted { $0.deletedAt == $1.deletedAt ? $0.id.uuidString < $1.id.uuidString : $0.deletedAt > $1.deletedAt }
    }
    private static func directory(root: URL, create: Bool = false) throws -> URL {
        let path = root.appendingPathComponent("Library", isDirectory: true)
        if create && !FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        guard (try FileManager.default.attributesOfItem(atPath: path.path))[.type] as? FileAttributeType == .typeDirectory else {
            throw StudioProblem.message("The projects folder is unavailable. Your recovery copies have been kept.")
        }
        return path
    }
    private static func folder(_ id: UUID, root: URL, create: Bool = false) throws -> URL {
        let path = try directory(root: root, create: create).appendingPathComponent(id.uuidString, isDirectory: true)
        if create && !FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        }
        guard (try FileManager.default.attributesOfItem(atPath: path.path))[.type] as? FileAttributeType == .typeDirectory else {
            throw StudioProblem.message("This project's folder is unavailable. Its saved versions have been kept.")
        }
        return path
    }
    static func read(_ id: UUID, root: URL, includeDeleted: Bool = false) throws -> StudioLibraryProject {
        if !includeDeleted { try requireNotDeleted(id, root: root) }
        let file = try folder(id, root: root).appendingPathComponent("project.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= metadataLimit else {
            throw StudioProblem.message("This project's details could not be read. Its files have been kept.")
        }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard data.count <= metadataLimit else { throw StudioProblem.message("Project details are too large.") }
        let project = try JSONDecoder().decode(StudioLibraryProject.self, from: data)
        guard project.id == id, !project.title.isEmpty, project.title.count <= 2048,
              project.objectCount >= 0, project.triangles.count <= 2048,
              project.triangles.allSatisfy({ $0.count == 9 && $0.allSatisfy(\.isFinite) }),
              project.fileBookmark.map({ $0.count <= 128 * 1024 }) ?? true else {
            throw StudioProblem.message("This project's details are invalid. Its files have been kept.")
        }
        guard (project.poses != nil) == (project.snapshotID != nil) else {
            throw StudioProblem.message("This project's position recovery is incomplete. Its files have been kept.")
        }
        if let poses = project.poses {
            guard !project.isEmpty, project.snapshotID != nil, project.stateID != project.archiveID,
                  let journal = StudioTranslationRecovery.Journal.decode(poses), journal.objects.count == project.objectCount else {
                throw StudioProblem.message("This project's moved-parts recovery is incomplete. Its files have been kept.")
            }
        }
        _ = try archive(project, root: root)
        return project
    }
    static func archive(_ project: StudioLibraryProject, root: URL) throws -> URL {
        let file = try folder(project.id, root: root).appendingPathComponent(project.archiveID.uuidString + ".3mf")
        guard (try FileManager.default.attributesOfItem(atPath: file.path))[.type] as? FileAttributeType == .typeRegular else {
            throw StudioProblem.message("This project is unavailable. Check its saved versions.")
        }
        return file
    }
    static func emptyBaseArchive(projectID: UUID, archiveID: UUID, root: URL) throws -> URL {
        if let folder = try? folder(projectID, root: root) {
            let file = folder.appendingPathComponent(archiveID.uuidString + ".3mf")
            if (try? FileManager.default.attributesOfItem(atPath: file.path))?[.type] as? FileAttributeType == .typeRegular { return file }
        }
        return try StudioProjectHistory.archive(archiveID, root: root)
    }

    /// Retain an unchanged full Library archive in Projects without re-encoding.
    /// The caller must separately prove the native open did not transform the
    /// document, and atomically publish its recovery pointer only after this
    /// succeeds. Empty and translated projects need their own recovery records.
    /// Existing ambiguous identities are never replaced or assumed equivalent.
    static func retainFullRecoveryArchive(_ expected: StudioLibraryProject, root: URL) throws -> URL {
        writeLock.lock(); defer { writeLock.unlock() }
        guard !expected.isEmpty, expected.poses == nil, expected.snapshotID == nil,
              try read(expected.id, root: root) == expected else {
            throw StudioProblem.message("This project changed while opening. Its saved files have been kept.")
        }
        let manager = FileManager.default
        let source = try archive(expected, root: root)
        let projects = try StudioProjectHistory.directory(root)
        let target = projects.appendingPathComponent(expected.archiveID.uuidString + ".3mf")
        let pose = projects.appendingPathComponent(expected.archiveID.uuidString + ".pose.3mf")
        let metadata = projects.appendingPathComponent(expected.archiveID.uuidString + ".json")
        func attributes(_ url: URL) -> [FileAttributeKey: Any]? {
            try? manager.attributesOfItem(atPath: url.path)
        }
        guard attributes(pose) == nil else {
            throw StudioProblem.message("This saved version already exists. Its files have been kept.")
        }
        let existing = attributes(target)
        if existing == nil {
            // A sidecar without its archive could belong to another version.
            guard attributes(metadata) == nil else {
                throw StudioProblem.message("This saved version already exists. Its files have been kept.")
            }
            try manager.linkItem(at: source, to: target)
        }
        let sourceInfo = try manager.attributesOfItem(atPath: source.path)
        let targetInfo = try manager.attributesOfItem(atPath: target.path)
        guard sourceInfo[.type] as? FileAttributeType == .typeRegular,
              targetInfo[.type] as? FileAttributeType == .typeRegular,
              let size = sourceInfo[.size] as? NSNumber, size.int64Value > 0,
              size == targetInfo[.size] as? NSNumber,
              let device = sourceInfo[.systemNumber] as? NSNumber,
              let inode = sourceInfo[.systemFileNumber] as? NSNumber,
              device == targetInfo[.systemNumber] as? NSNumber,
              inode == targetInfo[.systemFileNumber] as? NSNumber else {
            throw StudioProblem.message("The saved version could not be verified. Its files have been kept.")
        }
        if let previous = try StudioProjectHistory.metadata(expected.archiveID, root: root) {
            guard previous.projectID == expected.id, previous.poses == nil else {
                throw StudioProblem.message("This saved version already exists. Its files have been kept.")
            }
        } else {
            let version = StudioProjectVersion(id: expected.archiveID, projectID: expected.id, title: expected.title,
                created: expected.modified, objectCount: expected.objectCount, checkpoint: false, triangles: expected.triangles)
            try StudioProjectHistory.write(version, root: root)
        }
        return target
    }
    static func list(root: URL) throws -> [StudioLibraryProject] {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("Library").path) else { return [] }
        let directory = try directory(root: root)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var result: [StudioLibraryProject] = []
        for folder in files {
            try Task.checkCancellation()
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            // A damaged project does not prevent healthy projects opening. The
            // UI separately reports incomplete entries; their files stay intact.
            if let project = try? read(id, root: root) { result.append(project) }
        }
        return result.sorted { $0.modified == $1.modified ? $0.id.uuidString < $1.id.uuidString : $0.modified > $1.modified }
    }
    static func unreadableCount(root: URL, readable: [StudioLibraryProject]) -> Int {
        guard let directory = try? directory(root: root),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return 0 }
        let ids = Set(readable.map(\.id)).union((try? deletedProjects(root: root))?.map(\.id) ?? [])
        return files.compactMap { UUID(uuidString: $0.lastPathComponent) }.filter { !ids.contains($0) }.count
    }
    static func rename(_ id: UUID, title: String, root: URL) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        let previous = try read(id, root: root)
        var project = StudioLibraryProject(id: id, archiveID: previous.archiveID, title: title,
            modified: Date(), objectCount: previous.objectCount, triangles: previous.triangles,
            fileBookmark: previous.fileBookmark, changedSinceExport: previous.changedSinceExport)
        project.empty = previous.empty
        project.emptySetup = previous.emptySetup
        project.poses = previous.poses; project.snapshotID = previous.snapshotID
        let data = try JSONEncoder().encode(project)
        guard !title.isEmpty, title.count <= 2048, data.count <= metadataLimit else {
            throw StudioProblem.message("Choose a shorter project name.")
        }
        try data.write(to: folder(id, root: root).appendingPathComponent("project.json"), options: .atomic)
    }
    /// Empty projects keep their last nonempty archive for settings and recovery.
    /// Opening the tile loads those settings and clears its geometry explicitly;
    /// it must never resurrect the old model as the current document.
    static func publishEmpty(id: UUID, title: String, baseArchiveID: UUID, root: URL, fileBookmark: Data?, setup: Data? = nil) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        try requireNotDeleted(id, root: root)
        let targetFolder = try folder(id, root: root, create: true)
        let target = targetFolder.appendingPathComponent(baseArchiveID.uuidString + ".3mf")
        if !FileManager.default.fileExists(atPath: target.path) {
            let source = try StudioProjectHistory.archive(baseArchiveID, root: root)
            do { try FileManager.default.linkItem(at: source, to: target) }
            catch { try FileManager.default.copyItem(at: source, to: target) }
        }
        var project = StudioLibraryProject(id: id, archiveID: baseArchiveID, title: title, modified: Date(),
            objectCount: 0, triangles: [], fileBookmark: fileBookmark, changedSinceExport: true)
        project.empty = true
        project.emptySetup = setup
        _ = try archive(project, root: root)
        try writeManifest(project, in: targetFolder, root: root)
    }
    /// Publish only small state over the exact retained full archive. The
    /// checkpoint SHA is verified by native restore, not rehashed per drag.
    /// If its Library link is missing, relink the same owned Projects archive;
    /// inability to hard-link declines to the caller's full-save fallback.
    @discardableResult
    static func publishTranslated(id: UUID, title: String, baseArchiveID: UUID, stateID: UUID = UUID(), poses: Data, modified: Date = Date(),
                                  objectCount: Int, triangles: [[Float]], root: URL, fileBookmark: Data?,
                                  changedSinceExport: Bool = true) throws -> StudioLibraryProject {
        writeLock.lock(); defer { writeLock.unlock() }
        guard stateID != baseArchiveID, !title.isEmpty, title.count <= 2048,
              let journal = StudioTranslationRecovery.Journal.decode(poses), journal.objects.count == objectCount,
              triangles.count <= 2048, triangles.allSatisfy({ $0.count == 9 && $0.allSatisfy(\.isFinite) }),
              fileBookmark.map({ $0.count <= 128 * 1024 }) ?? true else {
            throw StudioProblem.message("The moved parts couldn't be saved for recovery. Keep the full project copy.")
        }
        if let previous = try? read(id, root: root), previous.stateID == stateID,
           previous.archiveID != baseArchiveID || previous.poses != poses {
            throw StudioProblem.message("The moved parts couldn't be saved for recovery. Keep the full project copy.")
        }
        try requireNotDeleted(id, root: root)
        let targetFolder = try folder(id, root: root, create: true)
        let target = targetFolder.appendingPathComponent(baseArchiveID.uuidString + ".3mf")
        if !FileManager.default.fileExists(atPath: target.path) {
            let source = try StudioProjectHistory.archive(baseArchiveID, root: root)
            try FileManager.default.linkItem(at: source, to: target)
        }
        var project = StudioLibraryProject(id: id, archiveID: baseArchiveID, title: title, modified: modified,
            objectCount: objectCount, triangles: triangles, fileBookmark: fileBookmark, changedSinceExport: changedSinceExport)
        project.poses = poses; project.snapshotID = stateID
        _ = try archive(project, root: root)
        try writeManifest(project, in: targetFolder, root: root)
        return project
    }
    /// A completed Files save may finish alongside the next edit. Serialize the
    /// check and replace with every publication; never overwrite a newer tile.
    static func markSavedToFiles(id: UUID, archiveID: UUID, stateID: UUID? = nil, fileBookmark: Data?, root: URL) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        let previous = try read(id, root: root)
        guard previous.archiveID == archiveID, !previous.isEmpty else { return }
        if let stateID { guard previous.stateID == stateID else { return } }
        else { guard previous.poses == nil, previous.snapshotID == nil else { return } }
        var project = StudioLibraryProject(id: id, archiveID: archiveID, title: previous.title,
            modified: previous.modified, objectCount: previous.objectCount, triangles: previous.triangles,
            fileBookmark: fileBookmark, changedSinceExport: false)
        project.empty = previous.empty
        project.emptySetup = previous.emptySetup
        project.poses = previous.poses; project.snapshotID = previous.snapshotID
        try writeManifest(project, in: folder(id, root: root), root: root)
    }
    private static func writeManifest(_ project: StudioLibraryProject, in folder: URL, root: URL) throws {
        try requireNotDeleted(project.id, root: root)
        let data = try JSONEncoder().encode(project), manifest = folder.appendingPathComponent("project.json")
        guard data.count <= metadataLimit else { throw StudioProblem.message("Project details are too large.") }
        if FileManager.default.fileExists(atPath: manifest.path) {
            guard (try FileManager.default.attributesOfItem(atPath: manifest.path))[.type] as? FileAttributeType == .typeRegular else {
                throw StudioProblem.message("Project details could not be safely updated.")
            }
            if (try? read(project.id, root: root)) == nil {
                try FileManager.default.copyItem(at: manifest, to: folder.appendingPathComponent(".kept-details-" + UUID().uuidString + ".json"))
            }
        }
        try data.write(to: manifest, options: .atomic)
    }
    static func publish(_ version: StudioProjectVersion, root: URL, fileBookmark: Data? = nil,
                        changedSinceExport: Bool = true) throws {
        if let poses = version.poses {
            guard let projectID = version.projectID,
                  let retained = try StudioProjectHistory.metadata(version.id, root: root),
                  retained.projectID == projectID, retained.poses == poses else {
                throw StudioProblem.message("The saved position changes are incomplete. Its files have been kept.")
            }
            // Its history alias retains the exact ZIP independently of the
            // original base filename. Give Library a distinct base/state pair.
            try publishTranslated(id: projectID, title: version.title, baseArchiveID: version.id,
                stateID: UUID(), poses: poses, modified: version.created, objectCount: version.objectCount,
                triangles: version.triangles, root: root, fileBookmark: fileBookmark, changedSinceExport: changedSinceExport)
            return
        }
        writeLock.lock(); defer { writeLock.unlock() }
        guard let projectID = version.projectID else { return }
        let source = try StudioProjectHistory.archive(version.id, root: root)
        try requireNotDeleted(projectID, root: root)
        let targetFolder = try folder(projectID, root: root, create: true)
        let target = targetFolder.appendingPathComponent(version.id.uuidString + ".3mf")
        let previous = try? read(projectID, root: root)
        let project = StudioLibraryProject(id: projectID, archiveID: version.id,
            title: version.title.isEmpty ? "Untitled project" : String(version.title.prefix(2048)),
            modified: version.created, objectCount: version.objectCount, triangles: version.triangles,
            fileBookmark: fileBookmark, changedSinceExport: changedSinceExport)
        let data = try JSONEncoder().encode(project)
        guard data.count <= metadataLimit else { throw StudioProblem.message("Project details are too large.") }
        let manager = FileManager.default
        if !manager.fileExists(atPath: target.path) {
            // Both are in the same app container. A hard link retains a complete
            // archive through recovery pruning without compressing/copying it again.
            do { try manager.linkItem(at: source, to: target) }
            catch { try manager.copyItem(at: source, to: target) }
        }
        guard (try manager.attributesOfItem(atPath: target.path))[.type] as? FileAttributeType == .typeRegular,
              (try manager.attributesOfItem(atPath: target.path))[.size] as? NSNumber ==
                (try manager.attributesOfItem(atPath: source.path))[.size] as? NSNumber else {
            throw StudioProblem.message("The project copy was incomplete. Your recovery copy has been kept.")
        }
        try writeManifest(project, in: targetFolder, root: root)
        // Only retire this tile's previous current link. Recovery/history are
        // separate in Projects; failure leaves an extra safe archive, not lost work.
        if let previous, previous.archiveID != version.id {
            try? manager.removeItem(at: targetFolder.appendingPathComponent(previous.archiveID.uuidString + ".3mf"))
        }
    }
    static func migrateHistory(root: URL) throws {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("Projects").path) else { return }
        var seen = Set<UUID>()
        var offset = 0
        while true {
            let history = try StudioProjectHistory.list(root: root, offset: offset, limit: 100)
            for version in history {
                guard let id = version.projectID, seen.insert(id).inserted else { continue }
                // Both a valid deletion and an unreadable marker block automatic
                // resurrection. Malformed metadata remains visible as an issue.
                do { if try isDeleted(id, root: root) { continue } } catch { continue }
                // Never replace an unreadable existing manifest during migration.
                // It may describe newer work; retain it and surface the problem.
                let manifest = root.appendingPathComponent("Library/" + id.uuidString + "/project.json")
                guard !FileManager.default.fileExists(atPath: manifest.path) else { continue }
                try publish(version, root: root)
            }
            if history.count < 100 { break }
            offset += history.count
        }
    }
}
