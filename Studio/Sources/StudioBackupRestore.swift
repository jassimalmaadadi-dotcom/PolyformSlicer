import CryptoKit
import Darwin
import Foundation

/// Restores a verified backup as independent copies. No existing project,
/// recovery pointer, Files bookmark or live Undo state is replaced.
/// A durable commit journal finishes interrupted publication before Home loads.
enum StudioBackupRestore {
    struct Plan: Codable, Equatable, Sendable, Identifiable {
        let id: UUID
        let projects: Int
        let deletedProjects: Int
        let versions: Int
        let titles: [String]
        let payload: [StudioProjectBackup.Entry]
    }
    struct Result: Sendable {
        let projects: Int
        let deletedProjects: Int
        let versions: Int
    }
    enum Failure: LocalizedError {
        case invalidBackup, changed, conflict, incompleteRecovery, invalidDestination
        var errorDescription: String? {
            switch self {
            case .invalidBackup: return "This is not a complete, supported Polyform Slicer backup. Choose the original Studio Backup folder."
            case .changed: return "The backup changed or a file failed its integrity check. Nothing already in Polyform Slicer was replaced."
            case .conflict: return "A restore destination is already in use. Its existing files have been kept."
            case .incompleteRecovery: return "An interrupted restore needs its retained files before it can finish. Your existing projects have been kept."
            case .invalidDestination: return "Choose a backup folder outside Polyform Slicer's working project folders."
            }
        }
    }
    private static var manager: FileManager { .default }
    private static let publicationLock = NSLock()
    private static let indexLimit = 32 * 1024 * 1024
    private static let metadataLimit = 2 * 1024 * 1024
    private static let stagingName = "RestoreStaging"
    private static let journalName = "RestoreTransactions"

    private static func hash(_ url: URL, cancellable: Bool = true) throws -> String {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.changed }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var information = stat()
        guard fstat(fd, &information) == 0, (information.st_mode & S_IFMT) == S_IFREG else { throw Failure.changed }
        var digest = SHA256()
        while true {
            if cancellable { try Task.checkCancellation() }
            let block = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if block.isEmpty { break }
            digest.update(data: block)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func safeParts(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.count <= 8, parts.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") && !$0.contains("\0") && $0.utf8.count <= 255
        }) else { throw Failure.invalidBackup }
        return parts
    }
    /// Open each component relative to its already-open directory. A provider
    /// replacing an ancestor with a symlink cannot redirect the subsequent read.
    private static func openSource(_ root: URL, relative: String) throws -> FileHandle {
        let parts = try safeParts(relative)
        var fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.invalidBackup }
        for part in parts.dropLast() {
            let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            close(fd); fd = next
            guard fd >= 0 else { throw Failure.invalidBackup }
        }
        let file = openat(fd, parts.last!, O_RDONLY | O_NOFOLLOW)
        close(fd)
        guard file >= 0 else { throw Failure.invalidBackup }
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(file); throw Failure.invalidBackup
        }
        return FileHandle(fileDescriptor: file, closeOnDealloc: true)
    }
    private static func read(_ root: URL, relative: String, limit: Int) throws -> Data {
        let handle = try openSource(root, relative: relative)
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw Failure.invalidBackup }
        return data
    }
    private static func directory(_ url: URL) throws {
        if let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw Failure.invalidDestination }
        } else {
            try manager.createDirectory(at: url, withIntermediateDirectories: false)
        }
    }
    private static func stage(_ id: UUID, root: URL) -> URL {
        root.appendingPathComponent(stagingName).appendingPathComponent(id.uuidString)
    }
    private static func journal(_ id: UUID, root: URL) -> URL {
        root.appendingPathComponent(journalName).appendingPathComponent(id.uuidString + ".json")
    }
    private static func copyVerified(_ entry: StudioProjectBackup.Entry, source: URL, destination: URL) throws {
        let input = try openSource(source, relative: entry.path)
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard manager.createFile(atPath: destination.path, contents: nil) else { throw Failure.changed }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var digest = SHA256()
        while true {
            try Task.checkCancellation()
            let block = try input.read(upToCount: 1024 * 1024) ?? Data()
            if block.isEmpty { break }
            digest.update(data: block); try output.write(contentsOf: block)
        }
        try output.synchronize()
        let observed = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard observed == entry.sha256, try hash(destination) == entry.sha256 else { throw Failure.changed }
    }
    private static func archiveID(_ name: String) -> UUID? {
        let suffix = name.hasSuffix(".pose.3mf") ? ".pose.3mf" : name.hasSuffix(".3mf") ? ".3mf" : name.hasSuffix(".json") ? ".json" : ""
        guard !suffix.isEmpty else { return nil }
        return UUID(uuidString: String(name.dropLast(suffix.count)))
    }
    private static func object(_ data: Data, limit: Int = metadataLimit) throws -> [String: Any] {
        guard data.count <= limit else { throw Failure.invalidBackup }
        var guardParser = JSONGuard(bytes: Array(data))
        try guardParser.value(depth: 0); guardParser.space()
        guard guardParser.offset == data.count,
              let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalidBackup }
        return value
    }
    private static func write(_ value: [String: Any], to path: URL) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).write(to: path, options: .atomic)
    }

    static func prepareCoordinated(source: URL, root: URL) throws -> Plan {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var error: NSError?, result: Swift.Result<Plan, Error>?
        coordinator.coordinate(readingItemAt: source, options: .withoutChanges, error: &error) { url in
            result = Swift.Result { try prepare(source: url, root: root) }
        }
        if let error { throw error }
        guard let result else { throw Failure.invalidBackup }
        return try result.get()
    }
    static func prepare(source: URL, root: URL) throws -> Plan {
        try Task.checkCancellation()
        let source = source.standardizedFileURL.resolvingSymlinksInPath()
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        guard source.path != root.path, !source.path.hasPrefix(root.path + "/"), !root.path.hasPrefix(source.path + "/") else { throw Failure.invalidDestination }
        let indexData = try read(source, relative: "backup-index.json", limit: indexLimit)
        _ = try object(indexData, limit: indexLimit)
        let index = try JSONDecoder().decode(StudioProjectBackup.Index.self, from: indexData)
        guard index.format == 1, index.projects >= 0, index.files.count <= 200_000 else { throw Failure.invalidBackup }
        var seen = Set<String>()
        for entry in index.files {
            let parts = try safeParts(entry.path)
            let normalized = entry.path.precomposedStringWithCanonicalMapping.lowercased()
            guard seen.insert(normalized).inserted,
                  entry.sha256.count == 64, entry.sha256.allSatisfy({ "0123456789abcdef".contains($0) }),
                  ["Library", "Projects", "Named Archives"].contains(parts[0]) || entry.path == "last-project.json" else { throw Failure.invalidBackup }
            if parts[0] == "Library" { guard parts.count == 3, UUID(uuidString: parts[1]) != nil else { throw Failure.invalidBackup } }
            if parts[0] == "Projects" { guard parts.count == 2, archiveID(parts[1]) != nil else { throw Failure.invalidBackup } }
        }
        try directory(root)
        try directory(root.appendingPathComponent(stagingName))
        let id = UUID(), folder = stage(id, root: root), payload = folder.appendingPathComponent("payload")
        try directory(folder); try directory(payload)
        var prepared = false
        defer { if !prepared { try? manager.removeItem(at: folder) } }
        // These are private staging copies. On preparation failure the original
        // external backup and all existing projects remain untouched.
        let copied = folder.appendingPathComponent("source")
        try directory(copied)
        for entry in index.files { try copyVerified(entry, source: source, destination: copied.appendingPathComponent(entry.path)) }
        guard try read(source, relative: "backup-index.json", limit: indexLimit) == indexData else { throw Failure.changed }
        let visible = try StudioProjectLibrary.list(root: copied)
        let deleted = try StudioProjectLibrary.deletedProjects(root: copied)
        guard visible.count == index.projects,
              StudioProjectLibrary.unreadableCount(root: copied, readable: visible) == 0 else { throw Failure.invalidBackup }
        let allProjects = visible + deleted.map(\.project)
        let libraryIDs = Set(index.files.compactMap { entry -> UUID? in
            let parts = entry.path.split(separator: "/")
            return parts.first == "Library" && parts.count == 3 ? UUID(uuidString: String(parts[1])) : nil
        })
        guard libraryIDs == Set(allProjects.map(\.id)) else { throw Failure.invalidBackup }
        var identifiers = Set(allProjects.flatMap { [$0.id, $0.archiveID, $0.stateID] })
        var versions = 0
        for entry in index.files where entry.path.hasPrefix("Projects/") {
            guard let versionID = archiveID(URL(fileURLWithPath: entry.path).lastPathComponent) else { throw Failure.invalidBackup }
            identifiers.insert(versionID)
            if entry.path.hasSuffix(".json") {
                _ = try object(Data(contentsOf: copied.appendingPathComponent(entry.path)))
                guard let metadata = try StudioProjectHistory.metadata(versionID, root: copied) else { throw Failure.invalidBackup }
                if let projectID = metadata.projectID { identifiers.insert(projectID) }
            } else {
                _ = try StudioProjectHistory.archive(versionID, root: copied)
                if entry.path.hasSuffix(".pose.3mf") {
                    guard let poses = try StudioProjectHistory.metadata(versionID, root: copied)?.poses,
                          let journal = StudioTranslationRecovery.Journal.decode(poses),
                          journal.baseSHA256 == entry.sha256 else { throw Failure.invalidBackup }
                }
                versions += 1
            }
        }
        for project in allProjects {
            _ = try object(Data(contentsOf: copied.appendingPathComponent("Library/" + project.id.uuidString + "/project.json")))
            if let poses = project.poses {
                guard let value = StudioTranslationRecovery.Journal.decode(poses),
                      value.baseSHA256 == (try hash(StudioProjectLibrary.archive(project, root: copied))) else { throw Failure.invalidBackup }
            }
        }
        var pointer: [String: Any]?
        if index.files.contains(where: { $0.path == "last-project.json" }) {
            pointer = try object(Data(contentsOf: copied.appendingPathComponent("last-project.json")))
            for key in ["projectID", "baseArchive", "snapshotID"] {
                if let raw = pointer?[key] as? String, let value = UUID(uuidString: raw) { identifiers.insert(value) }
            }
        }
        // A bijection preserves relationships while avoiding every existing
        // project/version identity. Restored copies never retain Files bookmarks.
        let remap = Dictionary(uniqueKeysWithValues: identifiers.map { ($0, UUID()) })
        func mapped(_ raw: Any?) throws -> String {
            guard let raw = raw as? String, let old = UUID(uuidString: raw), let value = remap[old] else { throw Failure.invalidBackup }
            return value.uuidString
        }
        var targetPaths = Set<String>()
        var usedTitles = Set(((try? StudioProjectLibrary.list(root: root)) ?? []).map { $0.title.lowercased() })
        var restoredTitles: [String: String] = [:]
        for entry in index.files where entry.path.hasPrefix("Library/") || entry.path.hasPrefix("Projects/") {
            var parts = try safeParts(entry.path)
            let isLibrary = parts[0] == "Library"
            if isLibrary { parts[1] = try mapped(parts[1]) }
            if let old = archiveID(parts.last!), let replacement = remap[old] {
                parts[parts.count - 1] = replacement.uuidString + String(parts.last!.dropFirst(36))
            }
            let relative = parts.joined(separator: "/")
            guard targetPaths.insert(relative.lowercased()).inserted else { throw Failure.invalidBackup }
            let original = copied.appendingPathComponent(entry.path), target = payload.appendingPathComponent(relative)
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if entry.path.hasSuffix("/project.json") {
                var data = try object(Data(contentsOf: original))
                for key in ["id", "archiveID", "snapshotID"] where data[key] != nil { data[key] = try mapped(data[key]) }
                data.removeValue(forKey: "fileBookmark"); data["changedSinceExport"] = true
                guard let originalTitle = data["title"] as? String else { throw Failure.invalidBackup }
                var restoredTitle = originalTitle, ordinal = 1
                while usedTitles.contains(restoredTitle.lowercased()) {
                    let suffix = ordinal == 1 ? " (Restored)" : " (Restored \(ordinal))"
                    restoredTitle = String(originalTitle.prefix(2048 - suffix.count)) + suffix
                    ordinal += 1
                }
                usedTitles.insert(restoredTitle.lowercased()); data["title"] = restoredTitle
                restoredTitles[parts[1]] = restoredTitle
                try write(data, to: target)
            } else if entry.path.hasSuffix("/deleted-project.json") {
                var data = try object(Data(contentsOf: original))
                data["projectID"] = try mapped(data["projectID"]); data["stateID"] = try mapped(data["stateID"])
                data["token"] = UUID().uuidString
                try write(data, to: target)
            } else if !isLibrary && entry.path.hasSuffix(".json") {
                var data = try object(Data(contentsOf: original))
                data["id"] = try mapped(data["id"])
                if data["projectID"] != nil && !(data["projectID"] is NSNull) { data["projectID"] = try mapped(data["projectID"]) }
                try write(data, to: target)
            } else { try manager.copyItem(at: original, to: target) }
        }
        if var pointer {
            for key in ["projectID", "baseArchive", "snapshotID"] where pointer[key] != nil { pointer[key] = try mapped(pointer[key]) }
            if let path = pointer["path"] as? String {
                let name = URL(fileURLWithPath: path).lastPathComponent
                guard let old = archiveID(name), let replacement = remap[old] else { throw Failure.invalidBackup }
                pointer["path"] = "Projects/" + replacement.uuidString + String(name.dropFirst(36))
            }
            pointer.removeValue(forKey: "file")
            if let id = pointer["projectID"] as? String, let title = restoredTitles[id] { pointer["title"] = title }
            try restoreLatestPointer(pointer, root: payload)
        }
        // Include history-only projects, while respecting retained deletions.
        try StudioProjectLibrary.migrateHistory(root: payload)
        let restored = try StudioProjectLibrary.list(root: payload)
        let removed = try StudioProjectLibrary.deletedProjects(root: payload)
        guard StudioProjectLibrary.unreadableCount(root: payload, readable: restored) == 0 else { throw Failure.invalidBackup }
        let inventory = try inventory(payload)
        let plan = Plan(id: id, projects: restored.count, deletedProjects: removed.count, versions: versions,
                        titles: restored.map(\.title).sorted(), payload: inventory)
        try JSONEncoder().encode(plan).write(to: folder.appendingPathComponent("prepared.json"), options: .withoutOverwriting)
        prepared = true
        return plan
    }

    private static func restoreLatestPointer(_ pointer: [String: Any], root: URL) throws {
        guard let raw = pointer["projectID"] as? String, let projectID = UUID(uuidString: raw),
              let title = pointer["title"] as? String, !title.isEmpty else { throw Failure.invalidBackup }
        if try StudioProjectLibrary.isDeleted(projectID, root: root) { return }
        let base = (pointer["baseArchive"] as? String) ?? (pointer["path"] as? String).map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
        guard let base, let archiveID = UUID(uuidString: base) else { throw Failure.invalidBackup }
        if pointer["empty"] as? String == "1" {
            let setup = (pointer["setup"] as? String).flatMap { Data(base64Encoded: $0) }
            guard pointer["setup"] == nil || setup != nil else { throw Failure.invalidBackup }
            if let setup { _ = try object(setup) }
            try StudioProjectLibrary.publishEmpty(id: projectID, title: title, baseArchiveID: archiveID, root: root, fileBookmark: nil, setup: setup)
        } else if let rawPoses = pointer["poses"] as? String {
            if let existing = try? StudioProjectLibrary.read(projectID, root: root),
               existing.archiveID == archiveID,
               existing.snapshotID?.uuidString == pointer["snapshotID"] as? String,
               existing.poses?.base64EncodedString() == rawPoses { return }
            guard let poses = Data(base64Encoded: rawPoses), let journal = StudioTranslationRecovery.Journal.decode(poses),
                  let rawState = pointer["snapshotID"] as? String, let state = UUID(uuidString: rawState),
                  let metadata = try StudioProjectHistory.metadata(state, root: root), metadata.projectID == projectID,
                  metadata.poses == poses, journal.baseSHA256 == (try hash(StudioProjectHistory.archive(state, root: root))) else { throw Failure.invalidBackup }
            if let existing = try? StudioProjectLibrary.read(projectID, root: root), existing.modified > metadata.created { return }
            try StudioProjectLibrary.publishTranslated(id: projectID, title: title, baseArchiveID: archiveID,
                stateID: state, poses: poses, modified: metadata.created, objectCount: metadata.objectCount,
                triangles: metadata.triangles, root: root, fileBookmark: nil)
        } else {
            guard var metadata = try StudioProjectHistory.metadata(archiveID, root: root), metadata.projectID == projectID else { throw Failure.invalidBackup }
            metadata.title = title
            let existing = try? StudioProjectLibrary.read(projectID, root: root)
            if existing == nil || metadata.created >= existing!.modified { try StudioProjectLibrary.publish(metadata, root: root) }
        }
    }
    private static func inventory(_ root: URL) throws -> [StudioProjectBackup.Entry] {
        var result: [StudioProjectBackup.Entry] = []
        guard let all = manager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]) else { throw Failure.invalidBackup }
        for case let file as URL in all {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true || values.isDirectory == true else { throw Failure.invalidBackup }
            if values.isRegularFile == true {
                let path = String(file.path.dropFirst(root.path.count + 1))
                _ = try safeParts(path)
                result.append(.init(path: path, sha256: try hash(file)))
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    /// Once publication starts it is completed, or its journal is retained for
    /// startup recovery. Cancellation is honored before that durable boundary.
    static func commit(_ expected: Plan, root: URL, afterPublish: ((Int) throws -> Void)? = nil, beforeReceiptPublish: ((URL) throws -> Void)? = nil) throws -> Result {
        publicationLock.lock(); defer { publicationLock.unlock() }
        try Task.checkCancellation()
        let folder = stage(expected.id, root: root)
        if manager.fileExists(atPath: folder.appendingPathComponent("completed.json").path) {
            let bytes = try read(folder, relative: "completed.json", limit: indexLimit)
            _ = try object(bytes, limit: indexLimit)
            guard try JSONDecoder().decode(Plan.self, from: bytes) == expected else { throw Failure.changed }
            return Result(projects: expected.projects, deletedProjects: expected.deletedProjects, versions: expected.versions)
        }
        let active = journal(expected.id, root: root)
        if manager.fileExists(atPath: active.path) {
            let bytes = try read(active.deletingLastPathComponent(), relative: active.lastPathComponent, limit: indexLimit)
            _ = try object(bytes, limit: indexLimit)
            guard try JSONDecoder().decode(Plan.self, from: bytes) == expected else { throw Failure.changed }
            try publish(expected, root: root, afterPublish: afterPublish, beforeReceiptPublish: beforeReceiptPublish)
            return Result(projects: expected.projects, deletedProjects: expected.deletedProjects, versions: expected.versions)
        }
        let data = try read(folder, relative: "prepared.json", limit: indexLimit)
        _ = try object(data, limit: indexLimit)
        let plan = try JSONDecoder().decode(Plan.self, from: data)
        guard plan == expected, try inventory(folder.appendingPathComponent("payload")) == plan.payload else { throw Failure.changed }
        try validatePlan(plan)
        try directory(root.appendingPathComponent("Library")); try directory(root.appendingPathComponent("Projects"))
        for entry in plan.payload {
            guard !manager.fileExists(atPath: root.appendingPathComponent(entry.path).path) else { throw Failure.conflict }
        }
        for project in projectFolders(plan) { guard !manager.fileExists(atPath: root.appendingPathComponent(project).path) else { throw Failure.conflict } }
        try Task.checkCancellation()
        let payload = folder.appendingPathComponent("payload")
        var directories = Set([payload.path, folder.path, root.appendingPathComponent(stagingName).path])
        for entry in plan.payload {
            let file = payload.appendingPathComponent(entry.path)
            let handle = try FileHandle(forWritingTo: file)
            try handle.synchronize(); try handle.close()
            var parent = file.deletingLastPathComponent()
            while parent.path.hasPrefix(payload.path) {
                directories.insert(parent.path)
                if parent == payload { break }; parent.deleteLastPathComponent()
            }
        }
        for path in directories.sorted(by: { $0.count > $1.count }) { try synchronizeDirectory(URL(fileURLWithPath: path)) }
        try directory(root.appendingPathComponent(journalName))
        let record = journal(plan.id, root: root)
        try publishReceipt(data, to: record, beforePublish: beforeReceiptPublish)
        try synchronizeDirectory(root)
        try publish(plan, root: root, afterPublish: afterPublish, beforeReceiptPublish: beforeReceiptPublish)
        return Result(projects: plan.projects, deletedProjects: plan.deletedProjects, versions: plan.versions)
    }
    private static func validatePlan(_ plan: Plan) throws {
        guard plan.projects >= 0, plan.deletedProjects >= 0, plan.versions >= 0, plan.payload.count <= 200_000 else { throw Failure.invalidBackup }
        var paths = Set<String>()
        for entry in plan.payload {
            let parts = try safeParts(entry.path)
            guard entry.sha256.count == 64, entry.sha256.allSatisfy({ "0123456789abcdef".contains($0) }), paths.insert(entry.path.lowercased()).inserted else { throw Failure.invalidBackup }
            guard (parts.count == 2 && parts[0] == "Projects" && archiveID(parts[1]) != nil)
                    || (parts.count == 3 && parts[0] == "Library" && UUID(uuidString: parts[1]) != nil) else { throw Failure.invalidBackup }
        }
    }
    private static func projectFolders(_ plan: Plan) -> [String] {
        Set(plan.payload.compactMap { entry -> String? in
            let parts = entry.path.split(separator: "/")
            return parts.first == "Library" ? parts.prefix(2).joined(separator: "/") : nil
        }).sorted()
    }
    private static func publish(_ plan: Plan, root: URL, afterPublish: ((Int) throws -> Void)?, beforeReceiptPublish: ((URL) throws -> Void)? = nil) throws {
        try validatePlan(plan)
        let payload = stage(plan.id, root: root).appendingPathComponent("payload")
        var count = 0
        for entry in plan.payload where entry.path.hasPrefix("Projects/") {
            let destination = root.appendingPathComponent(entry.path)
            if manager.fileExists(atPath: destination.path) {
                guard try hash(destination, cancellable: false) == entry.sha256 else { throw Failure.conflict }
            } else {
                let source = payload.appendingPathComponent(entry.path)
                guard try hash(source, cancellable: false) == entry.sha256 else { throw Failure.incompleteRecovery }
                try renameExclusively(source, destination)
            }
            count += 1; try afterPublish?(count)
        }
        for project in projectFolders(plan) {
            let destination = root.appendingPathComponent(project), source = payload.appendingPathComponent(project)
            let exists = manager.fileExists(atPath: destination.path)
            if exists { try directory(destination) }
            for entry in plan.payload where entry.path.hasPrefix(project + "/") {
                let url = (exists ? root : payload).appendingPathComponent(entry.path)
                guard try hash(url, cancellable: false) == entry.sha256 else { throw Failure.incompleteRecovery }
            }
            if !exists { try renameExclusively(source, destination) }
            count += 1; try afterPublish?(count)
        }
        // Retain the receipt as evidence; only the active journal is retired.
        let finished = stage(plan.id, root: root).appendingPathComponent("completed.json")
        let record = journal(plan.id, root: root)
        if !manager.fileExists(atPath: finished.path) {
            let bytes = try read(record.deletingLastPathComponent(), relative: record.lastPathComponent, limit: indexLimit)
            try publishReceipt(bytes, to: finished, beforePublish: beforeReceiptPublish)
        }
        try manager.removeItem(at: record)
        try synchronizeDirectory(record.deletingLastPathComponent())
        // Only redundant staging copies are removed after every published file
        // was verified. The completed receipt and external backup are retained.
        try? manager.removeItem(at: stage(plan.id, root: root).appendingPathComponent("source"))
    }
    static func discardPrepared(_ expected: Plan, root: URL) throws {
        publicationLock.lock(); defer { publicationLock.unlock() }
        let folder = stage(expected.id, root: root)
        guard !manager.fileExists(atPath: journal(expected.id, root: root).path),
              !manager.fileExists(atPath: folder.appendingPathComponent("completed.json").path) else { return }
        let bytes = try read(folder, relative: "prepared.json", limit: indexLimit)
        guard try JSONDecoder().decode(Plan.self, from: bytes) == expected else { throw Failure.changed }
        try manager.removeItem(at: folder)
    }
    /// A crash can leave only an unrecognized temporary file, never partial
    /// JSON at an authoritative journal or completion-receipt name.
    private static func publishReceipt(_ data: Data, to destination: URL, beforePublish: ((URL) throws -> Void)?) throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString + ".pending")
        try data.write(to: temporary, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: temporary)
        try handle.synchronize(); try handle.close()
        try beforePublish?(temporary)
        try renameExclusively(temporary, destination)
    }
    private static func renameExclusively(_ source: URL, _ destination: URL) throws {
        guard renameatx_np(AT_FDCWD, source.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.conflict }
        try synchronizeDirectory(source.deletingLastPathComponent())
        try synchronizeDirectory(destination.deletingLastPathComponent())
    }
    private static func synchronizeDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.incompleteRecovery }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw Failure.incompleteRecovery }
    }
    static func recoverInterrupted(root: URL) throws {
        publicationLock.lock(); defer { publicationLock.unlock() }
        let folder = root.appendingPathComponent(journalName)
        guard manager.fileExists(atPath: folder.path) else { return }
        try directory(folder)
        let journals = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).sorted { $0.lastPathComponent < $1.lastPathComponent }
        for file in journals {
            if file.pathExtension == "pending", file.lastPathComponent.hasPrefix("."),
               UUID(uuidString: String(file.deletingPathExtension().lastPathComponent.dropFirst())) != nil { continue }
            guard file.pathExtension == "json", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { throw Failure.incompleteRecovery }
            let data = try read(folder, relative: file.lastPathComponent, limit: indexLimit)
            _ = try object(data, limit: indexLimit)
            let plan = try JSONDecoder().decode(Plan.self, from: data)
            guard plan.id == id else { throw Failure.incompleteRecovery }
            let completed = stage(id, root: root).appendingPathComponent("completed.json")
            if manager.fileExists(atPath: completed.path) {
                let bytes = try read(stage(id, root: root), relative: "completed.json", limit: indexLimit)
                _ = try object(bytes, limit: indexLimit)
                guard try JSONDecoder().decode(Plan.self, from: bytes) == plan else { throw Failure.incompleteRecovery }
                try manager.removeItem(at: file)
                try synchronizeDirectory(folder)
                continue
            }
            try directory(root.appendingPathComponent("Library")); try directory(root.appendingPathComponent("Projects"))
            try publish(plan, root: root, afterPublish: nil)
        }
    }

    /// Small grammar guard before Foundation decoding: duplicate keys (including
    /// escaped spellings), excessive depth and non-JSON numbers are rejected.
    private struct JSONGuard {
        let bytes: [UInt8]
        var offset = 0
        mutating func space() { while offset < bytes.count && [9, 10, 13, 32].contains(bytes[offset]) { offset += 1 } }
        mutating func take(_ value: UInt8) throws {
            space(); guard offset < bytes.count, bytes[offset] == value else { throw Failure.invalidBackup }; offset += 1
        }
        mutating func string() throws -> String {
            space(); let first = offset; try take(34); var escaped = false
            while offset < bytes.count {
                let value = bytes[offset]; offset += 1
                if !escaped && value == 34 {
                    let data = Data([91] + Array(bytes[first..<offset]) + [93])
                    guard let text = (try JSONSerialization.jsonObject(with: data) as? [String])?.first else { throw Failure.invalidBackup }
                    return text
                }
                if !escaped && value == 92 { escaped = true } else { escaped = false }
            }
            throw Failure.invalidBackup
        }
        mutating func value(depth: Int) throws {
            guard depth <= 64 else { throw Failure.invalidBackup }
            space(); guard offset < bytes.count else { throw Failure.invalidBackup }
            if bytes[offset] == 123 {
                offset += 1; space(); var keys = Set<String>()
                if offset < bytes.count, bytes[offset] == 125 { offset += 1; return }
                while true {
                    let key = try string(); guard keys.insert(key).inserted else { throw Failure.invalidBackup }
                    try take(58); try value(depth: depth + 1); space()
                    guard offset < bytes.count else { throw Failure.invalidBackup }
                    if bytes[offset] == 125 { offset += 1; return }; try take(44)
                }
            } else if bytes[offset] == 91 {
                offset += 1; space()
                if offset < bytes.count, bytes[offset] == 93 { offset += 1; return }
                while true {
                    try value(depth: depth + 1); space(); guard offset < bytes.count else { throw Failure.invalidBackup }
                    if bytes[offset] == 93 { offset += 1; return }; try take(44)
                }
            } else if bytes[offset] == 34 { _ = try string() }
            else {
                let first = offset
                while offset < bytes.count && ![9, 10, 13, 32, 44, 93, 125].contains(bytes[offset]) { offset += 1 }
                guard first < offset else { throw Failure.invalidBackup }
                let data = Data([91] + Array(bytes[first..<offset]) + [93])
                guard let values = try JSONSerialization.jsonObject(with: data) as? [Any], values.count == 1 else { throw Failure.invalidBackup }
            }
        }
    }
}
