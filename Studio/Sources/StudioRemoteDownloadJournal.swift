import Foundation
import CryptoKit
import Darwin

/// Private receipt journal. The request UUID is durable before the one POST;
/// an existing journal can only be reconciled by GET. No credentials are stored.
final class StudioRemoteDownloadJournal: @unchecked Sendable {
    struct Record: Codable, Equatable {
        let version: Int
        let operation: UUID
        let controller: UUID
        let printer: String
        let session: UUID
        let path: String
        let size: Int64
        let modified: Int64?
        let created: Double
        var file: StudioRemoteStorageOperation.File?
        var printerScope: String? = nil
        func matches(controller: UUID, printer: String, path: String) -> Bool {
            version == 1 && self.controller == controller && self.printer == printer && self.path == path &&
            StudioControllerReviewValidation.digest(printer) && (1...1_073_741_824).contains(size) &&
            created.isFinite && created > 0 && (file == nil || (file!.valid && file!.path == path && file!.size == size))
        }
    }
    static var productionRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioRemoteDownloads", isDirectory: true).resolvingSymlinksInPath()
    }
    let root: URL
    init(root: URL) { self.root = root }
    static func privateDirectory(_ url: URL, parents: Bool = false) throws {
        guard url.isFileURL, url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else {
            throw StudioControllerError.changedArtifact
        }
        var info = stat()
        if lstat(url.path, &info) < 0 {
            guard errno == ENOENT else { throw StudioControllerError.changedArtifact }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: parents, attributes: [.posixPermissions: 0o700])
        }
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else { throw StudioControllerError.changedArtifact }
    }
    func folder(controller: UUID, printer: String, path: String, create: Bool = true) throws -> URL {
        guard StudioControllerReviewValidation.digest(printer) else { throw StudioControllerError.invalidIntent }
        if create { try Self.privateDirectory(root, parents: true) }
        let key = controller.uuidString.lowercased() + "\n" + printer + "\n" + path
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = root.appendingPathComponent(name, isDirectory: true)
        if !create { return folder }
        if !FileManager.default.fileExists(atPath: folder.path) {
            guard try FileManager.default.contentsOfDirectory(atPath: root.path).count < 16 else {
                throw StudioRemoteStorageError.pendingDownloads
            }
        }
        try Self.privateDirectory(folder)
        return folder
    }
    func load(_ folder: URL) throws -> Record? {
        let url = folder.appendingPathComponent("receipt.json")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw StudioControllerError.changedArtifact }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o600, (1...8192).contains(info.st_size) else { throw StudioControllerError.changedArtifact }
        if info.st_nlink == 2 {
            let aliases = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter {
                guard $0.hasPrefix(".receipt-"), UUID(uuidString: String($0.dropFirst(9))) != nil else { return false }
                var alias = stat()
                return lstat(folder.appendingPathComponent($0).path, &alias) == 0 && alias.st_dev == info.st_dev && alias.st_ino == info.st_ino
            }
            guard aliases.count == 1, unlink(folder.appendingPathComponent(aliases[0]).path) == 0, fstat(fd, &info) == 0 else {
                throw StudioControllerError.changedArtifact
            }
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o7777 == 0o600, (1...8192).contains(info.st_size) else {
            throw StudioControllerError.changedArtifact
        }
        let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 8193) ?? Data()
        guard bytes.count == info.st_size else { throw StudioControllerError.changedArtifact }
        return try JSONDecoder().decode(Record.self, from: bytes)
    }
    func save(_ record: Record, folder: URL, initial: Bool = false) throws {
        guard record.matches(controller: record.controller, printer: record.printer, path: record.path) else {
            throw StudioControllerError.invalidIntent
        }
        if initial {
            var reserved: Int64 = record.size
            for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
                guard name.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { throw StudioControllerError.changedArtifact }
                let candidate = root.appendingPathComponent(name, isDirectory: true)
                if candidate == folder { continue }
                try Self.privateDirectory(candidate)
                if let saved = try load(candidate) {
                    guard saved.matches(controller: saved.controller, printer: saved.printer, path: saved.path) else { throw StudioControllerError.changedArtifact }
                    reserved += saved.size
                }
            }
            guard reserved <= 2 * 1_073_741_824 else { throw StudioRemoteStorageError.pendingDownloads }
            let free = try FileManager.default.attributesOfFileSystem(forPath: folder.path)[.systemFreeSize] as? NSNumber
            guard let free, free.int64Value > record.size * 2 + 64 * 1_048_576 else { throw StudioRemoteStorageError.storageSpace }
        }
        let bytes = try JSONEncoder().encode(record)
        guard bytes.count <= 8192 else { throw StudioControllerError.invalidIntent }
        let temporary = folder.appendingPathComponent(".receipt-" + UUID().uuidString)
        let target = folder.appendingPathComponent("receipt.json")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StudioControllerError.changedArtifact }
        defer { close(fd); unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: bytes); try handle.synchronize()
        if initial {
            guard link(temporary.path, target.path) == 0 else { throw StudioControllerError.changedArtifact }
        } else {
            guard try load(folder) != nil, rename(temporary.path, target.path) == 0 else { throw StudioControllerError.changedArtifact }
        }
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw StudioControllerError.changedArtifact }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw StudioControllerError.changedArtifact }
    }
    func lease(_ folder: URL) throws -> Int32 {
        let fd = open(folder.appendingPathComponent("operation.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o600, info.st_nlink == 1, info.st_size == 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { close(fd) }; throw StudioRemoteStorageError.busy
        }
        return fd
    }
    /// Called only after the verified file was published to the page's owned
    /// destination. Unknown files or symlinks are never recursively removed.
    func finish(_ folder: URL) throws {
        let allowed: Set<String> = ["receipt.json", "operation.lock", "lock", "verified.copy", "bytes.part", "resume.json"]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            let temporary = (name.hasPrefix(".receipt-") && UUID(uuidString: String(name.dropFirst(9))) != nil) ||
                (name.hasPrefix(".resume-") && UUID(uuidString: String(name.dropFirst(8))) != nil)
            guard allowed.contains(name) || temporary else { throw StudioControllerError.changedArtifact }
            let url = folder.appendingPathComponent(name); var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_mode & 0o7777 == 0o600, (!temporary || info.st_size <= 8192),
                  info.st_nlink == 1 || (["bytes.part", "verified.copy"].contains(name) && info.st_nlink == 2) else { throw StudioControllerError.changedArtifact }
            if info.st_nlink == 2 {
                var peer = stat(); let other = name == "bytes.part" ? "verified.copy" : "bytes.part"
                guard lstat(folder.appendingPathComponent(other).path, &peer) == 0, peer.st_dev == info.st_dev,
                      peer.st_ino == info.st_ino else { throw StudioControllerError.changedArtifact }
            }
        }
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        try FileManager.default.removeItem(at: folder)
    }
}
