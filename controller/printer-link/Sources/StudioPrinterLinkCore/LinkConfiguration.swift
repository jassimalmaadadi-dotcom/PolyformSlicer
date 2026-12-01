import CryptoKit
import Darwin
import Foundation

enum LinkConfigurationError: Error { case invalid }

/// Launch configuration, read once from the inherited `--config-fd` pipe.
/// Exact keys, no secrets: the access code lives only in this helper's own
/// Keychain item and is never part of argv, env or this JSON.
struct LinkConfiguration: Equatable {
    static let keys: Set<String> = ["printer_host", "serial", "keychain_service", "artifacts_root"]
    /// The Keychain service enrolled for this helper (spec section 4). A
    /// staging suffix is allowed so a test enrollment can never collide with
    /// production; the read-only reader's and the iPad's services are refused.
    static let keychainServiceBase = "org.polyform.Studio.controller-print"
    static let maximumBytes = 4096

    let printerHost: String
    let serial: String
    let keychainService: String
    /// Resolved real path of the controller's artifact directory.
    let artifactsRoot: String

    /// Keychain account: lowercase SHA-256 of the serial, as the reader's item.
    var keychainAccount: String {
        SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The generation-2 account: the legacy account plus a fixed suffix (§3.3, set once here).
    static let generationTwoSuffix = "#2"
    static func generationTwo(_ account: String) -> String { account + generationTwoSuffix }
    /// Read order shared by the helper and the window: legacy, then generation 2.
    static func accountGenerations(_ account: String) -> [String] { [account, generationTwo(account)] }

    static func decode(_ bytes: Data, resolveDirectory: (String) -> String? = trustedDirectory) throws -> LinkConfiguration {
        guard !bytes.isEmpty, bytes.count <= maximumBytes,
              let raw = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(raw.keys) == keys,
              let host = raw["printer_host"] as? String, privateIPv4(host),
              let serial = raw["serial"] as? String, StudioPrinterTrust.validSerial(serial),
              let service = raw["keychain_service"] as? String, validKeychainService(service),
              let root = raw["artifacts_root"] as? String, let resolved = resolveDirectory(root) else {
            throw LinkConfigurationError.invalid
        }
        return LinkConfiguration(printerHost: host, serial: serial, keychainService: service, artifactsRoot: resolved)
    }

    /// RFC 1918 IPv4 literals only, in canonical dotted-decimal form. No DNS
    /// names, IPv6, loopback, link-local, public, padded or port-suffixed input.
    static func privateIPv4(_ host: String) -> Bool {
        guard (7...15).contains(host.utf8.count), host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else {
            return false
        }
        var address = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return false }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &text, socklen_t(text.count)) != nil,
              String(cString: text) == host else { return false }
        let b = withUnsafeBytes(of: address.s_addr) { Array($0) }
        return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
    }

    static func validKeychainService(_ service: String) -> Bool {
        if service == keychainServiceBase { return true }
        let prefix = keychainServiceBase + "."
        guard service.hasPrefix(prefix) else { return false }
        let suffix = service.dropFirst(prefix.count)
        return (1...32).contains(suffix.utf8.count) &&
            suffix.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    /// Absolute, existing, real directory owned by this user and not writable
    /// by group or others. Returns its resolved path.
    static func trustedDirectory(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count <= 1024, !path.utf8.contains(0) else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0 else { return nil }
        return realPath(path)
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    enum ArtifactProblem: String { case artifact_missing, artifact_invalid }

    /// The staged artifact must be a direct child of the artifact root: a
    /// regular, non-symlink file owned by this user, mode 0400, with the
    /// declared size. Its bytes are re-hashed separately before the upload.
    func artifactProblem(path: String, byteCount: Int) -> ArtifactProblem? {
        guard path.hasPrefix("/"), path.utf8.count <= 4096, !path.utf8.contains(0) else { return .artifact_invalid }
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix("."),
              let parent = Self.realPath(url.deletingLastPathComponent().path), parent == artifactsRoot else {
            return .artifact_invalid
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { return .artifact_missing }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o400,
              info.st_size == off_t(byteCount) else { return .artifact_invalid }
        return nil
    }
}

/// Only an inherited anonymous pipe owned by this user carries configuration.
final class ConfigurationPipe {
    let fd: Int32
    init(fd: Int32) throws {
        var info = stat()
        let flags = fcntl(fd, F_GETFL)
        guard fd > STDERR_FILENO, fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFIFO, info.st_nlink == 0,
              flags >= 0, flags & O_ACCMODE == O_RDONLY,
              fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw LinkConfigurationError.invalid }
        self.fd = fd
    }
    deinit { Darwin.close(fd) }

    /// Reads to EOF within `timeout` seconds; never more than `maximum` bytes.
    func readToEnd(maximum: Int, timeout: Double = 3) throws -> Data {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: min(4096, maximum + 1))
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { return result }
            if count > 0 {
                guard count <= maximum - result.count else { throw LinkConfigurationError.invalid }
                result.append(contentsOf: buffer.prefix(count))
                continue
            }
            guard errno == EAGAIN || errno == EINTR else { throw LinkConfigurationError.invalid }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw LinkConfigurationError.invalid }
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&item, 1, Int32(min(remaining * 1000 + 1, 3000))) >= 0 else { throw LinkConfigurationError.invalid }
        }
    }
}
