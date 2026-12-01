import Foundation
import CryptoKit
import Darwin

/// Private read-only anonymous file ownership. pread does not share a mutable
/// seek position, so copies of the value can safely share this descriptor lease.
private final class FilePayloadLease: @unchecked Sendable {
    let descriptor: Int32
    init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { close(descriptor) }
}

/// Immutable reviewed payload. Large file input is chunk-copied and hashed into
/// a private anonymous file, not retained in RAM. The caller validates 3MF meaning.
public struct ImmutablePrintPackage: Sendable {
    private enum Storage: Sendable { case memory([UInt8]), file(FilePayloadLease) }
    private let storage: Storage
    public let sha256: String
    public let byteCount: Int
    public static let maximumBytes = 1024 * 1024 * 1024
    public static let maximumInMemoryBytes = 16 * 1024 * 1024
    static let chunkBytes = 65_536

    /// Convenience only for small/generated payloads and synthetic fixtures.
    /// Integration with a slicer artifact should use the expected-digest file API.
    public init(data: Data, maximumBytes: Int = ImmutablePrintPackage.maximumInMemoryBytes) throws {
        guard (1...Self.maximumInMemoryBytes).contains(maximumBytes), !data.isEmpty, data.count <= maximumBytes else {
            throw TransferFailure(.invalidInput)
        }
        let detached = Array(data)
        storage = .memory(detached); byteCount = detached.count
        sha256 = SHA256.hash(data: Data(detached)).map { String(format: "%02x", $0) }.joined()
    }

    /// expectedSHA256 and expectedByteCount MUST come from the approved artifact
    /// manifest. A changed source is never silently promoted into a new snapshot.
    /// Preparation performs disk I/O; call it away from the UI actor.
    public init(file: URL, expectedSHA256: String, expectedByteCount: Int,
                maximumBytes: Int = ImmutablePrintPackage.maximumBytes) throws {
        guard file.isFileURL, !file.path.utf8.contains(0), file.path.utf8.count <= 4096,
              (1...Self.maximumBytes).contains(maximumBytes), (1...maximumBytes).contains(expectedByteCount),
              expectedSHA256.utf8.count == 64,
              expectedSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw TransferFailure(.invalidInput)
        }
        let source = file.path.withCString { open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) }
        guard source >= 0 else { throw TransferFailure(.invalidInput) }
        defer { close(source) }
        var before = stat()
        guard fstat(source, &before) == 0, before.st_mode & S_IFMT == S_IFREG else { throw TransferFailure(.invalidInput) }
        guard before.st_size == expectedByteCount else { throw TransferFailure(.packageChanged) }

        // mkdtemp atomically creates a new 0700 directory. All subsequent file
        // operations are relative to its verified directory descriptor.
        var template = Array(FileManager.default.temporaryDirectory.appendingPathComponent("native-printer-package-XXXXXX").path.utf8CString)
        guard mkdtemp(&template) != nil else { throw TransferFailure(.invalidInput) }
        let directoryPath = String(cString: template)
        let directory = directoryPath.withCString { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard directory >= 0 else { _ = directoryPath.withCString { rmdir($0) }; throw TransferFailure(.invalidInput) }
        var ownsDirectory = true
        defer {
            _ = unlinkat(directory, "payload", 0)
            close(directory)
            if ownsDirectory { _ = directoryPath.withCString { rmdir($0) } }
        }
        var directoryMetadata = stat()
        guard fstat(directory, &directoryMetadata) == 0, directoryMetadata.st_mode & S_IFMT == S_IFDIR,
              directoryMetadata.st_uid == geteuid(), directoryMetadata.st_mode & 0o777 == 0o700 else {
            throw TransferFailure(.invalidInput)
        }
        let destination = openat(directory, "payload", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard destination >= 0 else { throw TransferFailure(.invalidInput) }
        defer { close(destination) }
        var digest = SHA256(), offset = 0
        var buffer = [UInt8](repeating: 0, count: Self.chunkBytes)
        while offset < expectedByteCount {
            let request = min(buffer.count, expectedByteCount - offset)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(source, $0.baseAddress, request) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw TransferFailure(.packageChanged) }
            // CryptoKit consumes the view synchronously; no full-file Data copy.
            buffer.withUnsafeBytes { digest.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
            var written = 0
            while written < count {
                let n = buffer.withUnsafeBytes { Darwin.write(destination, $0.baseAddress!.advanced(by: written), count - written) }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw TransferFailure(.dataFailed) }
                written += n
            }
            offset += count
        }
        var suffix: UInt8 = 0, trailing: Int
        repeat { trailing = Darwin.read(source, &suffix, 1) } while trailing < 0 && errno == EINTR
        var after = stat(), staged = stat()
        guard trailing == 0, fstat(source, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw TransferFailure(.packageChanged) }
        let actualDigest = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard actualDigest == expectedSHA256 else { throw TransferFailure(.integrityMismatch) }
        guard fsync(destination) == 0, fchmod(destination, 0o400) == 0,
              fstat(destination, &staged) == 0, staged.st_mode & S_IFMT == S_IFREG,
              staged.st_size == expectedByteCount, staged.st_uid == geteuid() else { throw TransferFailure(.dataFailed) }
        let readOnly = openat(directory, "payload", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard readOnly >= 0 else { throw TransferFailure(.dataFailed) }
        var ownsReadOnly = true
        defer { if ownsReadOnly { close(readOnly) } }
        var sealed = stat()
        guard fstat(readOnly, &sealed) == 0, sealed.st_dev == staged.st_dev, sealed.st_ino == staged.st_ino,
              sealed.st_size == expectedByteCount, unlinkat(directory, "payload", 0) == 0,
              directoryPath.withCString({ rmdir($0) }) == 0 else { throw TransferFailure(.dataFailed) }
        ownsDirectory = false
        // The only surviving handle becomes read-only before this value escapes.
        // The writable descriptor is closed by defer, with no visible pathname.
        storage = .file(FilePayloadLease(descriptor: readOnly)); ownsReadOnly = false
        sha256 = actualDigest; byteCount = expectedByteCount
    }

    func chunk(at offset: Int, maximumCount: Int) throws -> [UInt8] {
        guard (0...byteCount).contains(offset), (1...Self.chunkBytes).contains(maximumCount) else { throw TransferFailure(.invalidInput) }
        let count = min(maximumCount, byteCount - offset)
        guard count > 0 else { return [] }
        switch storage {
        case .memory(let bytes): return Array(bytes[offset..<(offset + count)])
        case .file(let lease):
            var bytes = [UInt8](repeating: 0, count: count), readCount = 0
            while readCount < count {
                let n = bytes.withUnsafeMutableBytes { pread(lease.descriptor, $0.baseAddress!.advanced(by: readCount), count - readCount, off_t(offset + readCount)) }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw TransferFailure(.packageChanged) }
                readCount += n
            }
            return bytes
        }
    }
    // Internal diagnostics for proving storage bounds and final lease cleanup.
    var residentPayloadBytes: Int { if case .memory(let bytes) = storage { return bytes.count }; return 0 }
    var readOnlyDescriptorForTesting: Int32? { if case .file(let lease) = storage { return lease.descriptor }; return nil }
}
