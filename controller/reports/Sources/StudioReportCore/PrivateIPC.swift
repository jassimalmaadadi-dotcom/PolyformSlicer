import CryptoKit
import Darwin
import Foundation
import Security

enum ReportFailure: String, Error {
    case disabled, invalid_configuration, credential_unavailable, invalid_credential
    case trust_unavailable, tls_rejected, network_unavailable, authentication_rejected
    case subscription_rejected, protocol_rejected, connection_timeout
    case authentication_timeout, subscription_timeout, keepalive_timeout
    case output_unavailable, cancelled
}

struct ReaderConfiguration: Equatable {
    let enabled: Bool
    let host: String
    let serial: String
    let credentialSource: String
    let requestInitialStatus: Bool
    let statusRefreshSeconds: Int?
    init(enabled: Bool, host: String, serial: String, credentialSource: String,
         requestInitialStatus: Bool, statusRefreshSeconds: Int? = nil) {
        self.enabled = enabled; self.host = host; self.serial = serial
        self.credentialSource = credentialSource; self.requestInitialStatus = requestInitialStatus
        self.statusRefreshSeconds = statusRefreshSeconds
    }
    var serialHash: String { SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02x", $0) }.joined() }

    static func decode(_ bytes: Data) throws -> Self {
        let required: Set<String> = ["schema_version", "enabled", "host", "serial", "credential_source", "request_initial_status"]
        guard !bytes.isEmpty, bytes.count <= 4096,
              let raw = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(raw.keys) == required || Set(raw.keys) == required.union(["status_refresh_seconds"]),
              let version = raw["schema_version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: version.objCType)), version.intValue == 1,
              let enabled = raw["enabled"] as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID(),
              let initial = raw["request_initial_status"] as? NSNumber, CFGetTypeID(initial) == CFBooleanGetTypeID(),
              let host = raw["host"] as? String, privateAddress(host),
              let serial = raw["serial"] as? String, StudioPrinterTrust.validSerial(serial),
              let source = raw["credential_source"] as? String, ["keychain", "pipe"].contains(source) else {
            throw ReportFailure.invalid_configuration
        }
        var refresh: Int?
        if raw.keys.contains("status_refresh_seconds") {
            guard enabled.boolValue, initial.boolValue, let interval = raw["status_refresh_seconds"] as? NSNumber,
                  CFGetTypeID(interval) != CFBooleanGetTypeID(), !["f", "d"].contains(String(cString: interval.objCType)),
                  (3...300).contains(interval.intValue) else { throw ReportFailure.invalid_configuration }
            refresh = interval.intValue
        }
        return .init(enabled: enabled.boolValue, host: host, serial: serial,
                     credentialSource: source, requestInitialStatus: initial.boolValue, statusRefreshSeconds: refresh)
    }

    static func privateAddress(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 64, host == host.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.contains("%") else { return false }
        var address = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 {
            let b = withUnsafeBytes(of: address.s_addr) { Array($0) }
            return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) ||
                (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
        }
        var address6 = in6_addr()
        if host.withCString({ inet_pton(AF_INET6, $0, &address6) }) == 1 {
            let b = withUnsafeBytes(of: address6) { Array($0) }
            return b[0] & 0xfe == 0xfc || (b[0] == 0xfe && b[1] & 0xc0 == 0x80)
        }
        return false
    }
}

struct Receipt {
    let wall: Double
    let monotonic: Double
    static var now: Self { .init(wall: Date().timeIntervalSince1970, monotonic: ProcessInfo.processInfo.systemUptime) }
}

struct ReportEnvelope: Codable, Equatable {
    let schema_version: Int
    let kind: String
    let session_id: String
    let serial_sha256: String
    let sequence: UInt64
    let received_at: Double
    let received_monotonic: Double
    let code: String?

    init(kind: String, session: UUID, serialHash: String, sequence: UInt64, receipt: Receipt, error: ReportFailure? = nil) {
        self.schema_version = 1; self.kind = kind; self.session_id = session.uuidString.lowercased()
        self.serial_sha256 = serialHash; self.sequence = sequence
        self.received_at = receipt.wall; self.received_monotonic = receipt.monotonic
        self.code = error?.rawValue
    }
}

enum IPCFrame {
    static let maximumPayload = 256 * 1024
    static let maximumMetadata = 4096
    static let maximumBody = 4 + maximumMetadata + maximumPayload

    static func encode(_ metadata: ReportEnvelope, payload: Data) throws -> Data {
        guard payload.count <= maximumPayload, metadata.received_at.isFinite, metadata.received_monotonic.isFinite,
              metadata.received_at >= 0, metadata.received_monotonic >= 0,
              (metadata.kind == "report") == !payload.isEmpty else { throw ReportFailure.protocol_rejected }
        let json = try JSONEncoder().encode(metadata)
        guard json.count <= maximumMetadata else { throw ReportFailure.protocol_rejected }
        var result = word(UInt32(4 + json.count + payload.count))
        result.append(word(UInt32(json.count))); result.append(json); result.append(payload)
        return result
    }

    private static func word(_ n: UInt32) -> Data {
        Data([UInt8(n >> 24), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)])
    }
}

/// Only anonymous inherited pipes: no stdout, file paths, socket listeners or logs.
final class PrivatePipe {
    let fd: Int32
    private let output: Bool
    init(fd: Int32, output: Bool) throws {
        var info = stat()
        let flags = fcntl(fd, F_GETFL)
        guard fd > STDERR_FILENO, fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFIFO), info.st_nlink == 0,
              flags >= 0, flags & O_ACCMODE == (output ? O_WRONLY : O_RDONLY),
              fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw ReportFailure.invalid_configuration }
        self.fd = fd; self.output = output
    }
    deinit { Darwin.close(fd) }

    func readToEnd(maximum: Int, timeout: Double = 3) throws -> Data {
        guard !output else { throw ReportFailure.invalid_configuration }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var result = Data(), buffer = [UInt8](repeating: 0, count: min(4096, maximum + 1))
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { return result }
            if count > 0 {
                guard count <= maximum - result.count else { throw ReportFailure.invalid_configuration }
                result.append(contentsOf: buffer.prefix(count))
            } else if errno != EAGAIN && errno != EINTR { throw ReportFailure.invalid_configuration }
            try wait(events: Int16(POLLIN), deadline: deadline)
        }
    }

    func write(_ frame: Data, timeout: Double = 2) throws {
        guard output, frame.count <= IPCFrame.maximumBody + 4 else { throw ReportFailure.output_unavailable }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        try frame.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if count > 0 { sent += count }
                else if errno != EAGAIN && errno != EINTR { throw ReportFailure.output_unavailable }
                if sent < raw.count { try wait(events: Int16(POLLOUT), deadline: deadline) }
            }
        }
    }

    private func wait(events: Int16, deadline: Double) throws {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw ReportFailure.output_unavailable }
        var item = pollfd(fd: fd, events: events, revents: 0)
        let result = poll(&item, 1, Int32(min(remaining * 1000 + 1, 3000)))
        guard result > 0, item.revents & Int16(POLLERR | POLLNVAL) == 0 else {
            throw ReportFailure.output_unavailable
        }
    }
}

enum ReaderCredentials {
    static let service = "org.polyform.Studio.controller-reports"
    static func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
    }
    static func read(account: String) throws -> Data {
        var q = query(account: account)
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { throw ReportFailure.credential_unavailable }
        return data
    }
    static func validated(_ data: Data) throws -> String {
        guard !data.isEmpty, data.count <= 128, let text = String(data: data, encoding: .utf8),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ReportFailure.invalid_credential
        }
        return text
    }
}
