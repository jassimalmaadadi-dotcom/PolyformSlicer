import CryptoKit
import Darwin
import Foundation

/// A complete backup is a directory containing the original Library and Projects
/// trees, named convenience copies, and an index of checksums. The convenience
/// 3MF is a base archive: project.json and the history tree retain pose journals.
enum StudioProjectBackup {
    struct Entry: Codable, Equatable, Sendable {
        let path: String
        let sha256: String
    }
    struct Index: Codable {
        let format: Int
        let files: [Entry]
        let projects: Int
    }
    enum Failure: LocalizedError {
        case unsafeFile, changed, unreadableProject, invalidDestination
        var errorDescription: String? {
            switch self {
            case .unsafeFile: return "A project file could not be safely copied. Your projects have been kept."
            case .changed: return "A project changed during backup. Please try again."
            case .unreadableProject: return "Some project details could not be read. No complete backup was recorded."
            case .invalidDestination: return "Choose a folder outside Polyform Slicer's project library."
            }
        }
    }
    private static func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }; hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func files(_ root: URL) throws -> [String] {
        let manager = FileManager.default
        var paths: [String] = []
        for name in ["Library", "Projects"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard manager.fileExists(atPath: folder.path) else { continue }
            let rootValues = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { throw Failure.unsafeFile }
            var enumerationFailed = false
            guard let enumerator = manager.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey], options: [], errorHandler: { _, _ in enumerationFailed = true; return false }) else { throw Failure.unsafeFile }
            for case let url as URL in enumerator {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                guard values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else { throw Failure.unsafeFile }
                if values.isRegularFile == true {
                    let canonical = url.standardizedFileURL.resolvingSymlinksInPath().path
                    guard canonical.hasPrefix(root.path + "/") else { throw Failure.unsafeFile }
                    paths.append(String(canonical.dropFirst(root.path.count + 1)))
                }
            }
            if enumerationFailed { throw Failure.unsafeFile }
        }
        // lstat detects dangling symlinks as well as links to regular files.
        // Only absence is optional; inaccessible or nonregular pointers fail.
        let pointer = root.appendingPathComponent("last-project.json")
        var metadata = stat()
        if lstat(pointer.path, &metadata) == 0 {
            guard (metadata.st_mode & S_IFMT) == S_IFREG else { throw Failure.unsafeFile }
            paths.append("last-project.json")
        } else if errno != ENOENT {
            throw Failure.unsafeFile
        }
        return paths.sorted()
    }
    static func matchesCurrent(root: URL, indexData: Data) throws -> Bool {
        let index = try JSONDecoder().decode(Index.self, from: indexData)
        guard index.format == 1 else { return false }
        let expected = index.files.filter { !$0.path.hasPrefix("Named Archives/") }
        let source = root.standardizedFileURL.resolvingSymlinksInPath()
        guard try files(source) == expected.map(\.path).sorted() else { return false }
        for entry in expected {
            try Task.checkCancellation()
            guard try hash(source.appendingPathComponent(entry.path)) == entry.sha256 else { return false }
        }
        return try files(source) == expected.map(\.path).sorted()
    }
    static func historySize(root: URL) throws -> Int64 {
        let projectFiles = try files(root.standardizedFileURL.resolvingSymlinksInPath()).filter { $0.hasPrefix("Projects/") }
        var total: Int64 = 0
        for path in projectFiles {
            let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path)
            total += (attributes[.size] as? NSNumber)?.int64Value ?? 0
        }
        return total
    }
    /// File Providers may need to coordinate access to the selected directory.
    /// This runs in the detached backup task, away from the main actor.
    static func createCoordinated(root: URL, destination: URL) throws -> URL {
        try Task.checkCancellation()
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var result: Result<URL, Error>?
        coordinator.coordinate(writingItemAt: destination, options: .forMerging, error: &coordinationError) { coordinated in
            result = Result { try create(root: root, destination: coordinated) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw Failure.invalidDestination }
        return try result.get()
    }
    static func create(root: URL, destination: URL) throws -> URL {
        try Task.checkCancellation()
        let source = root.standardizedFileURL.resolvingSymlinksInPath()
        let target = destination.standardizedFileURL.resolvingSymlinksInPath()
        guard target.path != source.path, !target.path.hasPrefix(source.path + "/") else { throw Failure.invalidDestination }
        let manager = FileManager.default
        let projects = try StudioProjectLibrary.list(root: source)
        guard StudioProjectLibrary.unreadableCount(root: source, readable: projects) == 0 else { throw Failure.unreadableProject }
        let before = try files(source)
        let folder = target.appendingPathComponent("Studio Backup " + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        var entries: [Entry] = []
        for path in before {
            try Task.checkCancellation()
            let original = source.appendingPathComponent(path), copy = folder.appendingPathComponent(path)
            try manager.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            let first = try hash(original)
            try manager.copyItem(at: original, to: copy)
            guard first == (try hash(copy)), first == (try hash(original)) else { throw Failure.changed }
            entries.append(Entry(path: path, sha256: first))
        }
        guard before == (try files(source)) else { throw Failure.changed }
        for entry in entries {
            guard entry.sha256 == (try hash(source.appendingPathComponent(entry.path))) else { throw Failure.changed }
        }
        let copiedProjects = try StudioProjectLibrary.list(root: folder)
        guard projects == copiedProjects,
              StudioProjectLibrary.unreadableCount(root: folder, readable: copiedProjects) == 0 else { throw Failure.changed }
        // UUID suffix prevents collisions and avoids relying on untrusted names as paths.
        for project in projects {
            let safe = project.title.map { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "_" ? $0 : "_" }
            // Leave room for the UUID and extension on filesystems with a
            // 255-byte filename limit, even when a character uses many bytes.
            var name = ""
            for character in safe {
                let next = String(character)
                guard name.utf8.count + next.utf8.count <= 200 else { break }
                name += next
            }
            name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let filename = (name.isEmpty ? "Project" : name) + "-" + project.id.uuidString + ".3mf"
            let path = "Named Archives/" + filename
            let output = folder.appendingPathComponent(path)
            try manager.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            let input = folder.appendingPathComponent("Library/" + project.id.uuidString + "/" + project.archiveID.uuidString + ".3mf")
            try manager.copyItem(at: input, to: output)
            let digest = try hash(output)
            guard digest == (try hash(input)) else { throw Failure.changed }
            entries.append(Entry(path: path, sha256: digest))
        }
        guard before == (try files(source)) else { throw Failure.changed }
        for entry in entries where !entry.path.hasPrefix("Named Archives/") {
            guard entry.sha256 == (try hash(source.appendingPathComponent(entry.path))) else { throw Failure.changed }
        }
        try Task.checkCancellation()
        let index = Index(format: 1, files: entries, projects: projects.count)
        try JSONEncoder().encode(index).write(to: folder.appendingPathComponent("backup-index.json"), options: .withoutOverwriting)
        return folder
    }
}
