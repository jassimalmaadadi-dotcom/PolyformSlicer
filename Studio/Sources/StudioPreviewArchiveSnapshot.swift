import Foundation
import CryptoKit
import Darwin

/// A private, independently copied archive; Documents/File Sharing can no
/// longer change accepted raw rows underneath a completed stream generation.
/// A lightweight inactive-plate descriptor retains this lease, not its bytes.
final class StudioPreviewArchiveSnapshot: @unchecked Sendable {
    enum Failure: Error { case changedSource, invalidLocation }
    let url: URL
    private let directory: URL
    private init(directory: URL) { self.directory = directory; url = directory.appendingPathComponent("source.zip") }
    deinit {
        let owned = directory
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: owned) }
    }

    /// Cold preparation/recovery only. Each pass uses 64 KiB, checks
    /// cancellation, and never links to or writes the accepted original.
    static func capture(_ original: URL, expectedSHA: String) throws -> StudioPreviewArchiveSnapshot {
        try Task.checkCancellation()
        let fm = FileManager.default, before = try identity(original)
        guard try hash(original) == expectedSHA else { throw Failure.changedSource }
        let caches = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let parent = caches.appendingPathComponent("Studio/PreviewSources", isDirectory: true)
        _ = leftoversRemoved
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let properties = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard properties.isDirectory == true, properties.isSymbolicLink != true else { throw Failure.invalidLocation }
        let directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var published = false
        defer { if !published { try? fm.removeItem(at: directory) } }
        let url = directory.appendingPathComponent("source.zip")
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw Failure.invalidLocation }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let input = try FileHandle(forReadingFrom: original)
        defer { try? input.close(); try? output.close() }
        var copied = SHA256()
        while true {
            let ended = try autoreleasepool { () throws -> Bool in
                try Task.checkCancellation()
                guard let data = try input.read(upToCount: 65_536), !data.isEmpty else { return true }
                copied.update(data: data); try output.write(contentsOf: data); return false
            }
            if ended { break }
        }
        try output.synchronize(); try Task.checkCancellation()
        let digest = copied.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expectedSHA, try hash(original) == expectedSHA, try identity(original) == before else { throw Failure.changedSource }
        try output.close()
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
        // No lease is visible before the independent file is completely written
        // and bound to the producer's expected hash. The UUID path is exclusive.
        try Task.checkCancellation(); published = true
        return StudioPreviewArchiveSnapshot(directory: directory)
    }

    /// A snapshot's folder is removed when its last owner lets go of it, which never
    /// happens when the app is quit or stopped: each such copy (as large as the
    /// plate's layer archive, over 100 MB for a big print) stayed in Caches for good.
    /// Before the first snapshot of a launch no snapshot is alive, so whatever is in
    /// the folder then is left over from earlier launches and is removed, once.
    private static let leftoversRemoved: Bool = {
        guard let caches = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false) else { return false }
        removeSnapshotFolders(in: caches.appendingPathComponent("Studio/PreviewSources", isDirectory: true))
        return true
    }()
    /// Removes every snapshot folder (they are named by a UUID) in `parent`. Anything else there is left alone.
    static func removeSnapshotFolders(in parent: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else { return }
        for entry in entries where UUID(uuidString: entry.lastPathComponent) != nil { try? fm.removeItem(at: entry) }
    }

    func verified(orCapture original: URL, expectedSHA: String) throws -> StudioPreviewArchiveSnapshot {
        do {
            guard try Self.hash(url) == expectedSHA else { throw Failure.changedSource }
            return self
        } catch is CancellationError { throw CancellationError() }
        catch { return try Self.capture(original, expectedSHA: expectedSHA) }
    }
    private struct Identity: Equatable {
        let inode: UInt64, size: UInt64, modified: Date
    }
    private static func identity(_ url: URL) throws -> Identity {
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              let inode = attributes[.systemFileNumber] as? NSNumber, let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else { throw Failure.changedSource }
        return Identity(inode: inode.uint64Value, size: size.uint64Value, modified: modified)
    }
    static func hash(_ url: URL) throws -> String {
        _ = try identity(url)
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256()
        while true {
            let ended = try autoreleasepool { () throws -> Bool in
                try Task.checkCancellation()
                guard let bytes = try file.read(upToCount: 65_536), !bytes.isEmpty else { return true }
                hash.update(data: bytes); return false
            }
            if ended { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
