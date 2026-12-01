import Foundation
import Security

/// Non-secret endpoint and verified certificate needed to reconstruct a setup
/// after app deletion. Access codes and bearer tokens stay in their existing
/// Keychain items. This record alone never authorizes a connection.
struct StudioConnectionRecoveryRecord: Codable, Equatable {
    let printer: StudioPrinterEndpoint
    let controller: StudioControllerConfiguration

    init(setup: StudioSetupBundle) throws {
        try setup.remote.validate(printerHost: setup.printer.host, serial: setup.printer.serial)
        try setup.remote.validate(controller: setup.controller.configuration)
        printer = setup.printer; controller = setup.controller.configuration
    }
    func validate(route: StudioRemoteAccess) throws {
        try route.validate(printerHost: printer.host, serial: printer.serial)
        try route.validate(controller: controller)
    }
}

@MainActor protocol StudioConnectionRecoveryPersistence {
    func read() throws -> StudioConnectionRecoveryRecord?
    func save(_ value: StudioConnectionRecoveryRecord) throws
    func remove() throws
}

@MainActor final class StudioConnectionRecoveryMemory: StudioConnectionRecoveryPersistence {
    var value: StudioConnectionRecoveryRecord?
    func read() throws -> StudioConnectionRecoveryRecord? { value }
    func save(_ record: StudioConnectionRecoveryRecord) throws { value = record }
    func remove() throws { value = nil }
}

@MainActor struct StudioConnectionRecoveryKeychain: StudioConnectionRecoveryPersistence {
    private let query: [String: Any]
    init() { query = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "org.polyform.Studio.connection-recovery", kSecAttrAccount as String: "setup-v1"] }
    #if targetEnvironment(simulator)
    init(testSession: UUID) { query = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "org.polyform.Studio.uitest." + testSession.uuidString + ".record",
        kSecAttrAccount as String: testSession.uuidString + ":setup-v1"] }
    #endif
    func read() throws -> StudioConnectionRecoveryRecord? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        #if targetEnvironment(simulator)
        if (query[kSecAttrService as String] as? String)?.contains(".uitest.") == true { StudioDataUIKeychainDiagnostics.capture(status, operation: "copy", ordinal: 3) }
        #endif
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data, data.count <= 131_072 else { throw StudioControllerError.credentialsUnavailable }
        // StudioControllerConfiguration's decoder validates the DER and pin.
        return try JSONDecoder().decode(StudioConnectionRecoveryRecord.self, from: data)
    }
    func save(_ value: StudioConnectionRecoveryRecord) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 131_072 else { throw StudioControllerError.invalidConfiguration }
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        #if targetEnvironment(simulator)
        if (query[kSecAttrService as String] as? String)?.contains(".uitest.") == true { StudioDataUIKeychainDiagnostics.capture(status, operation: "update", ordinal: 3) }
        #endif
        if status == errSecItemNotFound {
            var q = query; attributes.forEach { q[$0.key] = $0.value }
            let addStatus = SecItemAdd(q as CFDictionary, nil)
            #if targetEnvironment(simulator)
            if (query[kSecAttrService as String] as? String)?.contains(".uitest.") == true { StudioDataUIKeychainDiagnostics.capture(addStatus, operation: "add", ordinal: 3) }
            #endif
            guard addStatus == errSecSuccess else { throw StudioControllerError.credentialsUnavailable }
        } else if status != errSecSuccess { throw StudioControllerError.credentialsUnavailable }
    }
    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        #if targetEnvironment(simulator)
        if (query[kSecAttrService as String] as? String)?.contains(".uitest.") == true { StudioDataUIKeychainDiagnostics.capture(status, operation: "delete", ordinal: 3) }
        #endif
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StudioControllerError.credentialsUnavailable }
    }
}
