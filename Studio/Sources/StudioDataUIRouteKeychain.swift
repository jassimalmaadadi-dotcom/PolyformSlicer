#if targetEnvironment(simulator)
import Foundation
import Security

/// Only the current validated UI session's exact item can be touched.
@MainActor struct StudioDataUIRouteKeychain: StudioSetupRoutePersistence {
    private let query: [String: Any]
    init(session: UUID) {
        query = [kSecClass as String: kSecClassGenericPassword,
                 kSecAttrService as String: "org.polyform.Studio.uitest." + session.uuidString + ".route",
                 kSecAttrAccount as String: session.uuidString + ":paired-route-v1"]
    }
    func read() throws -> StudioRemoteAccess? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        #if targetEnvironment(simulator)
        if true { StudioDataUIKeychainDiagnostics.capture(status, operation: "copy", ordinal: 2) }
        #endif
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw StudioRemoteAccessError.unavailable }
        return try StudioRemoteAccess.decode(data)
    }
    func save(_ route: StudioRemoteAccess) throws {
        let data = try JSONEncoder().encode(route); _ = try StudioRemoteAccess.decode(data)
        let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        #if targetEnvironment(simulator)
        if true { StudioDataUIKeychainDiagnostics.capture(status, operation: "update", ordinal: 2) }
        #endif
        if status == errSecItemNotFound {
            var q = query; attributes.forEach { q[$0.key] = $0.value }
            let addStatus = SecItemAdd(q as CFDictionary, nil)
            #if targetEnvironment(simulator)
            if true { StudioDataUIKeychainDiagnostics.capture(addStatus, operation: "add", ordinal: 2) }
            #endif
            guard addStatus == errSecSuccess else { throw StudioRemoteAccessError.unavailable }
        } else if status != errSecSuccess { throw StudioRemoteAccessError.unavailable }
    }
    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        #if targetEnvironment(simulator)
        if true { StudioDataUIKeychainDiagnostics.capture(status, operation: "delete", ordinal: 2) }
        #endif
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StudioRemoteAccessError.unavailable }
    }
}
#endif
