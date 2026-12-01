import Darwin
import Foundation

/// Explicit, exclusive, private local output only. Remote names are JSON data;
/// they never participate in an output path. No directories are created.
public final class FTPPrivateListingDestination {
    private let directory: Int32
    private let leaf: String
    private var published = false

    public init(path: String) throws {
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              path.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }) else { throw FTPListingError.privateOutputRejected }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts.first == "", parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw FTPListingError.privateOutputRejected
        }
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw FTPListingError.privateOutputRejected }
        for part in parts.dropFirst().dropLast() {
            let next = String(part).withCString { openat(fd, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW) }
            close(fd)
            guard next >= 0 else { throw FTPListingError.privateOutputRejected }
            fd = next
        }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == geteuid(), (metadata.st_mode & 0o777) == 0o700, Self.hasNoExtendedACL(fd) else {
            close(fd); throw FTPListingError.privateOutputRejected
        }
        let name = String(parts.last!)
        var existing = stat()
        let found = name.withCString { fstatat(fd, $0, &existing, AT_SYMLINK_NOFOLLOW) }
        guard found == -1, errno == ENOENT else { close(fd); throw FTPListingError.privateOutputRejected }
        directory = fd
        leaf = name
    }
    deinit { close(directory) }

    public func publish(names: [String], mayContinue: () -> Bool) throws {
        guard !published, mayContinue(), names.count <= FTPRootNames.maximumEntries else { throw FTPListingError.privateOutputRejected }
        let bytes = try JSONSerialization.data(withJSONObject: ["format": "ftp-root-names-v1", "names": names], options: [.sortedKeys])
        guard bytes.count <= 1_048_576 else { throw FTPListingError.privateOutputRejected }
        var metadata = stat()
        guard fstat(directory, &metadata) == 0, metadata.st_uid == geteuid(), (metadata.st_mode & 0o777) == 0o700, Self.hasNoExtendedACL(directory) else {
            throw FTPListingError.privateOutputRejected
        }
        let stage = ".ftp-listing-\(UUID().uuidString).tmp"
        let fd = stage.withCString { openat(directory, $0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600) }
        guard fd >= 0 else { throw FTPListingError.privateOutputRejected }
        var stageOwned = true
        defer {
            close(fd)
            if stageOwned { _ = stage.withCString { unlinkat(directory, $0, 0) } }
        }
        guard fchmod(fd, 0o600) == 0, Self.hasNoExtendedACL(fd) else { throw FTPListingError.privateOutputRejected }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                guard mayContinue() else { throw FTPListingError.privateOutputRejected }
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), min(65_536, raw.count - offset))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw FTPListingError.privateOutputRejected }
                offset += count
            }
        }
        guard mayContinue(), fstat(directory, &metadata) == 0, metadata.st_uid == geteuid(), (metadata.st_mode & 0o777) == 0o700,
              Self.hasNoExtendedACL(directory), Self.hasNoExtendedACL(fd) else {
            throw FTPListingError.privateOutputRejected
        }
        let renamed = stage.withCString { source in
            leaf.withCString { destination in renameatx_np(directory, source, directory, destination, UInt32(RENAME_EXCL)) }
        }
        guard renamed == 0 else { throw FTPListingError.privateOutputRejected }
        stageOwned = false
        published = true
    }

    private static func hasNoExtendedACL(_ fd: Int32) -> Bool {
        errno = 0
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            // Darwin reports an absent extended ACL as ENOENT even for an
            // existing open vnode. Other retrieval errors remain failures.
            let absent = errno == ENOENT
            var metadata = stat()
            return absent && fstat(fd, &metadata) == 0
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard acl_valid(acl) == 0 else { return false }
        var entry: acl_entry_t?
        errno = 0
        // Darwin returns -1/EINVAL for index FIRST_ENTRY on a valid empty ACL.
        return acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == -1 && errno == EINVAL
    }
}
