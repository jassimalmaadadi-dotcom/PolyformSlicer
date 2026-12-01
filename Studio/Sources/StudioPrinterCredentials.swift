import Foundation
import Security

struct StudioPrinterEndpoint: Codable, Equatable, Sendable {
    var name: String
    var host: String
    var serial: String
    var displayName: String { name.isEmpty ? "Bambu printer" : name }
    var serialSuffix: String { String(serial.suffix(4)) }
}

@MainActor protocol StudioPrinterCredentialStore {
    func savedSerials() throws -> [String]
    func read(serial: String) throws -> String?
    func save(_ accessCode: String, serial: String) throws
    func remove(serial: String) throws
    func savedEndpoint(serial: String) throws -> StudioPrinterEndpoint?
    func saveEndpoint(_ endpoint: StudioPrinterEndpoint?, serial: String) throws
}
extension StudioPrinterCredentialStore {
    func savedSerials() throws -> [String] { [] }
    func savedEndpoint(serial: String) throws -> StudioPrinterEndpoint? { nil }
    func saveEndpoint(_ endpoint: StudioPrinterEndpoint?, serial: String) throws { }
}

/// Printer credentials never enter documents, profile exports or diagnostics.
@MainActor final class StudioPrinterKeychain: StudioPrinterCredentialStore {
    private let service: String
    private let accountPrefix: String
    init() { service = "org.polyform.Studio.printer-lan"; accountPrefix = "" }
    #if targetEnvironment(simulator)
    init(testSession: UUID) {
        service = "org.polyform.Studio.uitest." + testSession.uuidString + ".printer"
        accountPrefix = testSession.uuidString + ":"
    }
    #endif

    private func query(_ serial: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: accountPrefix + serial]
    }

    /// Account attributes only; access-code values are never returned here.
    func savedSerials() throws -> [String] {
        let attributes: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "copy", ordinal: 0) }
        #endif
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw CredentialError.unavailable }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String, account.hasPrefix(accountPrefix) else { return nil }
            return String(account.dropFirst(accountPrefix.count))
        }
    }

    func savedEndpoint(serial: String) throws -> StudioPrinterEndpoint? {
        var q = query(serial); q[kSecReturnAttributes as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "copy", ordinal: 0) }
        #endif
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let attributes = result as? [String: Any] else { throw CredentialError.unavailable }
        guard let data = attributes[kSecAttrGeneric as String] as? Data, !data.isEmpty else { return nil }
        guard data.count <= 4096, let endpoint = try? JSONDecoder().decode(StudioPrinterEndpoint.self, from: data), endpoint.serial == serial,
              endpoint.name.count <= 80 else { throw CredentialError.unavailable }
        return endpoint
    }
    func saveEndpoint(_ endpoint: StudioPrinterEndpoint?, serial: String) throws {
        guard endpoint == nil || endpoint?.serial == serial else { throw CredentialError.unavailable }
        let data = try endpoint.map { try JSONEncoder().encode($0) } ?? Data()
        guard data.count <= 4096 else { throw CredentialError.unavailable }
        let status = SecItemUpdate(query(serial) as CFDictionary, [kSecAttrGeneric as String: data] as CFDictionary)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "update", ordinal: 0) }
        #endif
        guard status == errSecSuccess else { throw CredentialError.unavailable }
    }

    func read(serial: String) throws -> String? {
        var query = query(serial)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "copy", ordinal: 0) }
        #endif
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data,
              let text = String(data: data, encoding: .utf8) else { throw CredentialError.unavailable }
        return text
    }

    func save(_ accessCode: String, serial: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: Data(accessCode.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query(serial) as CFDictionary, attributes as CFDictionary)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "update", ordinal: 0) }
        #endif
        if status == errSecItemNotFound {
            var item = query(serial)
            attributes.forEach { item[$0.key] = $0.value }
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            #if targetEnvironment(simulator)
            if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(addStatus, operation: "add", ordinal: 0) }
            #endif
            guard addStatus == errSecSuccess else { throw CredentialError.unavailable }
        } else if status != errSecSuccess { throw CredentialError.unavailable }
    }

    func remove(serial: String) throws {
        let status = SecItemDelete(query(serial) as CFDictionary)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "delete", ordinal: 0) }
        #endif
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialError.unavailable }
    }

    enum CredentialError: LocalizedError {
        case unavailable
        var errorDescription: String? { "The saved access code is unavailable. Unlock the " + StudioDeviceWord.name + " or enter the code again." }
    }
}

@MainActor protocol StudioPrinterEndpointStore {
    func read() throws -> StudioPrinterEndpoint?
    func save(_ endpoint: StudioPrinterEndpoint) throws
    func saveSetup(_ endpoint: StudioPrinterEndpoint, reconnect: Bool?) throws
    func remove() throws
    func automaticReconnectPreference(serial: String) throws -> Bool?
    func setAutomaticReconnect(_ enabled: Bool, serial: String) throws
}
extension StudioPrinterEndpointStore {
    func saveSetup(_ endpoint: StudioPrinterEndpoint, reconnect: Bool?) throws {
        try save(endpoint)
        if let reconnect { try setAutomaticReconnect(reconnect, serial: endpoint.serial) }
    }
    func automaticReconnectPreference(serial: String) throws -> Bool? { nil }
    func setAutomaticReconnect(_ enabled: Bool, serial: String) throws { }
}

/// Only the selected printer's nonsecret connection details are written here.
@MainActor final class StudioPrinterEndpointFile: StudioPrinterEndpointStore {
    private struct Saved: Codable {
        var name: String; var host: String; var serial: String; var reconnectAutomatically: Bool?
        var endpoint: StudioPrinterEndpoint { .init(name: name, host: host, serial: serial) }
    }
    private let url: URL
    init(url: URL? = nil) {
        self.url = url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioPrinter", isDirectory: true).appendingPathComponent("connection.json")
    }
    func read() throws -> StudioPrinterEndpoint? {
        try readSaved()?.endpoint
    }
    private func readSaved() throws -> Saved? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(Saved.self, from: Data(contentsOf: url))
    }
    func save(_ endpoint: StudioPrinterEndpoint) throws {
        let previous = try readSaved()
        try write(.init(name: endpoint.name, host: endpoint.host, serial: endpoint.serial,
                       reconnectAutomatically: previous?.serial == endpoint.serial ? previous?.reconnectAutomatically : nil))
    }
    func saveSetup(_ endpoint: StudioPrinterEndpoint, reconnect: Bool?) throws {
        try write(.init(name: endpoint.name, host: endpoint.host, serial: endpoint.serial, reconnectAutomatically: reconnect))
    }
    func automaticReconnectPreference(serial: String) throws -> Bool? {
        let saved = try readSaved()
        return saved?.serial == serial ? saved?.reconnectAutomatically : nil
    }
    func setAutomaticReconnect(_ enabled: Bool, serial: String) throws {
        guard var saved = try readSaved(), saved.serial == serial else { throw CocoaError(.fileNoSuchFile) }
        saved.reconnectAutomatically = enabled; try write(saved)
    }
    private func write(_ saved: Saved) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: url, options: [.atomic, .completeFileProtection])
    }
    func remove() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

@MainActor final class StudioPrinterMemoryCredentials: StudioPrinterCredentialStore {
    private var entries: [String: String] = [:]
    private var endpoints: [String: StudioPrinterEndpoint] = [:]
    func savedEndpoint(serial: String) throws -> StudioPrinterEndpoint? { endpoints[serial] }
    func saveEndpoint(_ endpoint: StudioPrinterEndpoint?, serial: String) throws { endpoints[serial] = endpoint }
    func read(serial: String) throws -> String? { entries[serial] }
    func save(_ accessCode: String, serial: String) throws { entries[serial] = accessCode }
    func remove(serial: String) throws { entries.removeValue(forKey: serial); endpoints.removeValue(forKey: serial) }
}

@MainActor final class StudioPrinterMemoryEndpoint: StudioPrinterEndpointStore {
    private var endpoint: StudioPrinterEndpoint?
    private var reconnectAutomatically: Bool?
    func read() throws -> StudioPrinterEndpoint? { endpoint }
    func save(_ endpoint: StudioPrinterEndpoint) throws {
        if self.endpoint?.serial != endpoint.serial { reconnectAutomatically = nil }; self.endpoint = endpoint
    }
    func saveSetup(_ endpoint: StudioPrinterEndpoint, reconnect: Bool?) throws {
        self.endpoint = endpoint; reconnectAutomatically = reconnect
    }
    func automaticReconnectPreference(serial: String) throws -> Bool? { endpoint?.serial == serial ? reconnectAutomatically : nil }
    func setAutomaticReconnect(_ enabled: Bool, serial: String) throws {
        guard endpoint?.serial == serial else { throw CocoaError(.fileNoSuchFile) }; reconnectAutomatically = enabled
    }
    func remove() throws { endpoint = nil; reconnectAutomatically = nil }
}
