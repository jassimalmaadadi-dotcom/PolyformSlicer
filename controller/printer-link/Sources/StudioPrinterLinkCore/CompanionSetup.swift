import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import Security

enum CompanionSetupError: Error, LocalizedError {
    case invalidContext, changedInstallation, credentialUnavailable, destinationExists, writeUnavailable
    var errorDescription: String? {
        switch self {
        case .invalidContext: return "Choose the private setup file prepared for this Polyform Slicer Companion installation."
        case .changedInstallation: return "This Mac’s setup changed. Prepare a new Mac setup file before exporting."
        case .credentialUnavailable: return "Studio could not read its saved access code. Unlock this Mac and check the saved code’s access settings, then try again."
        case .destinationExists: return "That file already exists. Choose a new name; nothing was replaced."
        case .writeUnavailable: return "The setup file could not be saved. Choose a private folder and try again."
        }
    }
}

struct CompanionSetupFile: Equatable, Sendable {
    let path: String
    let sha256: String
    init(path: String, sha256: String) throws {
        guard path.hasPrefix("/"), path.utf8.count <= 4096, !path.utf8.contains(0),
              URL(fileURLWithPath: path).standardizedFileURL.path == path,
              CompanionSetupContext.isSHA(sha256) else { throw CompanionSetupError.invalidContext }
        self.path = path; self.sha256 = sha256
    }
    init(_ value: Any?) throws {
        guard let row = value as? [String: Any], Set(row.keys) == ["path", "sha256"],
              let path = row["path"] as? String, let hash = row["sha256"] as? String else { throw CompanionSetupError.invalidContext }
        try self.init(path: path, sha256: hash)
    }
}

struct CompanionSetupContext: Equatable, Sendable {
    static let fileKeys = ["manifest", "config", "worker", "certificate", "remote", "helper"]
    let files: [String: CompanionSetupFile]
    let name: String
    let host: String
    let serial: String
    let controllerAddress: String
    let controllerID: String
    let certificateSHA256: String

    static func integer(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, n.doubleValue.rounded() == n.doubleValue,
              n.doubleValue >= Double(Int32.min), n.doubleValue <= Double(Int32.max) else { return nil }
        return n.intValue
    }
    static func trueValue(_ value: Any?) -> Bool {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
        return n.boolValue
    }
    static func isSHA(_ value: String) -> Bool { value.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CompanionSetupError.invalidContext }
        return value
    }
    static func canonical(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    static func decode(_ raw: Data) throws -> Self {
        guard !raw.isEmpty, raw.count <= 65536 else { throw CompanionSetupError.invalidContext }
        let value = try object(raw)
        let keys = Set(fileKeys).union(["schema_version", "kind", "printer", "controller_address", "controller_id", "certificate_sha256"])
        // The preparer emits this canonical encoding. Besides keeping the
        // descriptor deterministic, equality rejects duplicate JSON keys.
        guard Set(value.keys) == keys, try canonical(value) == raw,
              integer(value["schema_version"]) == 1, value["kind"] as? String == "studio_companion_setup_context",
              let printer = value["printer"] as? [String: Any], Set(printer.keys) == ["name", "host", "serial"],
              let name = printer["name"] as? String, (1...80).contains(name.count), name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let host = printer["host"] as? String, LinkConfiguration.privateIPv4(host),
              let serial = printer["serial"] as? String, serial.range(of: "^[A-Z0-9]{10,32}$", options: .regularExpression) != nil,
              let address = value["controller_address"] as? String, validAddress(address),
              let id = value["controller_id"] as? String, UUID(uuidString: id)?.uuidString.lowercased() == id,
              let pin = value["certificate_sha256"] as? String, isSHA(pin) else { throw CompanionSetupError.invalidContext }
        let files = try Dictionary(uniqueKeysWithValues: fileKeys.map { ($0, try CompanionSetupFile(value[$0])) })
        return .init(files: files, name: name, host: host, serial: serial, controllerAddress: address, controllerID: id, certificateSHA256: pin)
    }
    static func validAddress(_ value: String) -> Bool {
        guard let url = URLComponents(string: value), url.scheme == "https", let host = url.host,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty, let port = url.port, (1024...65535).contains(port) else { return false }
        return LinkConfiguration.privateIPv4(host) || validLoopback(host) ||
            host.range(of: "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.local$", options: .regularExpression) != nil
    }
    static func validLoopback(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { UInt8($0) }
        return parts.count == 4 && bytes.count == 4 && bytes[0] == 127 && zip(parts, bytes).allSatisfy { String($0.1) == $0.0 }
    }
}

struct CompanionLoadedSetup: Sendable {
    let context: CompanionSetupContext
    let descriptor: CompanionSetupFile
}

enum CompanionSetupExporter {
    typealias Reader = (CompanionSetupFile, Int) throws -> Data
    static let maximumBytes = 196_608

    /// Called only by explicit Export. Every selected source and identity is
    /// validated before the exact helper-owned Keychain item is requested.
    static func data(_ loaded: CompanionLoadedSetup, read: Reader,
                     ownHelper: (CompanionSetupFile) -> Bool,
                     credential: (String, String) throws -> Data,
                     checkCancellation: () throws -> Void = {}) throws -> Data {
        let c = loaded.context
        try checkCancellation()
        guard try CompanionSetupContext.decode(read(loaded.descriptor, 65536)) == c else { throw CompanionSetupError.changedInstallation }
        try checkCancellation()
        guard let helper = c.files["helper"], ownHelper(helper) else { throw CompanionSetupError.changedInstallation }
        func source(_ key: String, maximum: Int) throws -> Data {
            try checkCancellation()
            guard let file = c.files[key] else { throw CompanionSetupError.invalidContext }
            return try read(file, maximum)
        }
        let manifest = try CompanionSetupContext.object(source("manifest", maximum: 1048576))
        let config = try CompanionSetupContext.object(source("config", maximum: 65536))
        let worker = try CompanionSetupContext.object(source("worker", maximum: 65536))
        let remote = try CompanionSetupContext.object(source("remote", maximum: 8192))
        guard let seals = manifest["files"] as? [String: [String: Any]],
              manifest["controller_id"] as? String == c.controllerID,
              manifest["certificate_pin"] as? String == c.certificateSHA256,
              let tlsHost = manifest["tls_host"] as? String, let port = CompanionSetupContext.integer(manifest["port"]),
              "https://\(tlsHost):\(port)" == c.controllerAddress else { throw CompanionSetupError.changedInstallation }
        for (key, field) in [("config", "config"), ("worker", "worker_config"), ("certificate", "cert")] {
            guard let file = c.files[key], manifest[field] as? String == file.path,
                  seals[file.path]?["sha256"] as? String == file.sha256,
                  CompanionSetupContext.trueValue(seals[file.path]?["private"]) else { throw CompanionSetupError.changedInstallation }
        }
        guard CompanionSetupContext.integer(config["api_version"]) == 1, config["controller_id"] as? String == c.controllerID,
              let token = config["bearer_token"] as? String, token.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil,
              worker["expectedPrinterSerial"] as? String == c.serial,
              let reports = worker["reports"] as? [String: Any], CompanionSetupContext.trueValue(reports["enabled"]), reports["host"] as? String == c.host,
              let link = worker["lan_print"] as? [String: Any], Set(link.keys) == ["enabled", "executable", "executable_sha256", "root"],
              CompanionSetupContext.trueValue(link["enabled"]), link["executable"] as? String == helper.path,
              link["executable_sha256"] as? String == helper.sha256, seals[helper.path]?["sha256"] as? String == helper.sha256 else {
            throw CompanionSetupError.changedInstallation
        }
        try validateRemote(remote, context: c)
        let certificateData = try source("certificate", maximum: 16384)
        guard let pem = String(data: certificateData, encoding: .ascii), let der = certificateDER(pem),
              CompanionSetupContext.digest(der) == c.certificateSHA256 else { throw CompanionSetupError.changedInstallation }
        let identity = LinkConfiguration(printerHost: c.host, serial: c.serial,
            keychainService: LinkConfiguration.keychainServiceBase, artifactsRoot: "")
        var bytes: Data
        try checkCancellation()
        do { bytes = try credential(identity.keychainService, identity.keychainAccount) }
        catch { throw CompanionSetupError.credentialUnavailable }
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        try checkCancellation()
        guard let code = try? AccessCode.validated(bytes) else { throw CompanionSetupError.credentialUnavailable }
        let output: [String: Any] = ["schema_version": 1, "kind": "studio_setup",
            "printer": ["name": c.name, "host": c.host, "serial": c.serial, "access_code": code],
            "controller": ["schema_version": 1, "address": c.controllerAddress, "certificate_pem": pem,
                           "certificate_sha256": c.certificateSHA256, "token": token],
            "remote": remote]
        var data = try CompanionSetupContext.canonical(output)
        guard data.count <= maximumBytes else { throw CompanionSetupError.invalidContext }
        do { try checkCancellation() }
        catch { data.resetBytes(in: 0..<data.count); throw error }
        return data
    }

    static func certificateDER(_ pem: String) -> Data? {
        let text = pem.trimmingCharacters(in: .whitespacesAndNewlines), begin = "-----BEGIN CERTIFICATE-----", end = "-----END CERTIFICATE-----"
        guard text.hasPrefix(begin), text.hasSuffix(end), text.components(separatedBy: begin).count == 2,
              text.components(separatedBy: end).count == 2, !text.contains("PRIVATE KEY"),
              let der = Data(base64Encoded: text.dropFirst(begin.count).dropLast(end.count).filter { !$0.isWhitespace }),
              SecCertificateCreateWithData(nil, der as CFData) != nil else { return nil }
        return der
    }

    static func validateRemote(_ value: [String: Any], context c: CompanionSetupContext) throws {
        var keys: Set<String> = ["schema_version", "proxy_host", "proxy_port", "username", "secret", "controller_address",
            "controller_certificate_sha256", "printer_host", "printer_serial_sha256"]
        if CompanionSetupContext.integer(value["schema_version"]) == 3 { keys.formUnion(["relay_username", "relay_secret", "gateway_certificate_pem"]) }
        guard Set(value.keys) == keys, let version = CompanionSetupContext.integer(value["schema_version"]), [1, 2, 3].contains(version),
              let port = CompanionSetupContext.integer(value["proxy_port"]), [443, 8443, 10000].contains(port),
              let proxy = value["proxy_host"] as? String, proxy.utf8.count <= 253,
              let user = value["username"] as? String, user.range(of: "^[a-z0-9-]{16,64}$", options: .regularExpression) != nil,
              let secret = value["secret"] as? String, CompanionSetupContext.isSHA(secret),
              value["controller_address"] as? String == c.controllerAddress,
              value["controller_certificate_sha256"] as? String == c.certificateSHA256,
              value["printer_host"] as? String == c.host,
              value["printer_serial_sha256"] as? String == CompanionSetupContext.digest(Data(c.serial.utf8)) else { throw CompanionSetupError.changedInstallation }
        if version == 3 {
            guard let relayUser = value["relay_username"] as? String,
                  relayUser.range(of: "^[a-z0-9-]{16,64}$", options: .regularExpression) != nil, relayUser != user,
                  let relaySecret = value["relay_secret"] as? String, CompanionSetupContext.isSHA(relaySecret), relaySecret != secret,
                  let pem = value["gateway_certificate_pem"] as? String, let der = certificateDER(pem),
                  CompanionSetupContext.digest(der) == c.certificateSHA256 else { throw CompanionSetupError.changedInstallation }
        }
        let labels = proxy.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ $0.range(of: "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$", options: .regularExpression) != nil }),
              labels.last?.range(of: "[a-z]", options: .regularExpression) != nil else { throw CompanionSetupError.invalidContext }
        if version == 1, let host = URLComponents(string: c.controllerAddress)?.host,
           !LinkConfiguration.privateIPv4(host) && !CompanionSetupContext.validLoopback(host) { throw CompanionSetupError.invalidContext }
    }
}

enum CompanionSetupFiles {
    private static func openRead(_ path: String, maximum: Int, privateFile: Bool) throws -> Int32 {
        try Task.checkCancellation()
        let url = URL(fileURLWithPath: path)
        guard path.hasPrefix("/"), path.utf8.count <= 4096, !path.utf8.contains(0),
              url.standardizedFileURL.path == path, url.resolvingSymlinksInPath().path == path else { throw CompanionSetupError.invalidContext }
        if privateFile {
            var parent = stat()
            guard lstat(url.deletingLastPathComponent().path, &parent) == 0, parent.st_uid == geteuid(),
                  parent.st_mode & S_IFMT == S_IFDIR, parent.st_mode & 0o7777 == 0o700 else { throw CompanionSetupError.invalidContext }
        }
        try Task.checkCancellation()
        // A replaced FIFO/device must not block before fstat can reject it.
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw CompanionSetupError.invalidContext }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & (privateFile ? 0o077 : 0o022) == 0, info.st_size > 0, info.st_size <= off_t(maximum) else {
            close(fd); throw CompanionSetupError.invalidContext
        }
        return fd
    }
    static func read(_ path: String, maximum: Int = 65536) throws -> Data {
        let fd = try openRead(path, maximum: maximum, privateFile: true); defer { close(fd) }
        var data = Data(), buffer = [UInt8](repeating: 0, count: min(maximum + 1, 65536))
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { return data }
            guard count > 0, data.count + count <= maximum else { throw CompanionSetupError.invalidContext }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
    static func sealed(_ file: CompanionSetupFile, maximum: Int) throws -> Data {
        let raw = try read(file.path, maximum: maximum)
        guard CompanionSetupContext.digest(raw) == file.sha256 else { throw CompanionSetupError.changedInstallation }
        return raw
    }
    static func ownHelper(_ file: CompanionSetupFile) -> Bool {
        guard !Task.isCancelled, let executable = Bundle.main.executableURL?.resolvingSymlinksInPath(), executable.path == file.path,
              let fd = try? openRead(file.path, maximum: 256 * 1024 * 1024, privateFile: false) else { return false }
        defer { close(fd) }
        var hash = SHA256(), total = 0, buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            guard !Task.isCancelled else { return false }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { return hash.finalize().map { String(format: "%02x", $0) }.joined() == file.sha256 }
            guard count > 0, total + count <= 256 * 1024 * 1024 else { return false }
            total += count; hash.update(data: Data(buffer.prefix(count)))
        }
    }
    static func load(_ url: URL) throws -> CompanionLoadedSetup {
        let raw = try read(url.path), context = try CompanionSetupContext.decode(raw)
        guard let helper = context.files["helper"], ownHelper(helper) else { throw CompanionSetupError.changedInstallation }
        return .init(context: context, descriptor: try .init(path: url.path, sha256: CompanionSetupContext.digest(raw)))
    }
    /// Explicit export only: atomic claim, private mode, no overwrite/follow.
    /// A partial failed output is retained for inspection, never auto-replaced.
    static func writeNew(_ data: Data, to url: URL) throws {
        try Task.checkCancellation()
        guard url.isFileURL, !data.isEmpty, data.count <= CompanionSetupExporter.maximumBytes else { throw CompanionSetupError.writeUnavailable }
        let parent = url.deletingLastPathComponent()
        guard parent.resolvingSymlinksInPath().path == parent.path, url.standardizedFileURL.path == url.path,
              !url.lastPathComponent.isEmpty else { throw CompanionSetupError.writeUnavailable }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw errno == EEXIST ? CompanionSetupError.destinationExists : .writeUnavailable }
        defer { close(fd) }
        guard fchmod(fd, 0o600) == 0 else { throw CompanionSetupError.writeUnavailable }
        var offset = 0
        try data.withUnsafeBytes { bytes in
            while offset < bytes.count {
                try Task.checkCancellation()
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                guard count > 0 else { throw CompanionSetupError.writeUnavailable }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw CompanionSetupError.writeUnavailable }
    }
}
