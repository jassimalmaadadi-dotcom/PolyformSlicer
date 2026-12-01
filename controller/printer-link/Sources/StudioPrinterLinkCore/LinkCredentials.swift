import Foundation
import Security

enum CredentialError: Error { case unavailable, invalid }

/// Where the printer access code comes from. Production reads this helper's
/// own Keychain item; tests inject a fake and never touch a real Keychain.
protocol CredentialProvider {
    func readAccessCode(service: String, account: String) throws -> Data
}

/// Reads only `service`/`account` (account = lowercase SHA-256 of the serial),
/// with interactive authentication suppressed: a locked, missing or
/// ACL-denied item fails closed instead of prompting.
struct KeychainCredentialProvider: CredentialProvider {
    /// SecItemCopyMatching, injectable so tests never touch a real Keychain.
    var copy: ([String: Any]) -> (OSStatus, Data?) = { query in
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        return (status, value as? Data)
    }

    static func query(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
         kSecReturnData as String: true,
         kSecMatchLimit as String: kSecMatchLimitOne]
    }

    /// The legacy account first (1.0.5 reads it; the window keeps it current
    /// whenever it can be read without a prompt), then the generation-2 account,
    /// written only when the legacy item belongs to another signing identity
    /// (§3.3 item 4, §5 M6). Same service, exact accounts, never a prompt.
    func readAccessCode(service: String, account: String) throws -> Data {
        for selected in LinkConfiguration.accountGenerations(account) {
            let (status, data) = copy(Self.query(service: service, account: selected))
            if status == errSecSuccess, let data { return data }
        }
        throw CredentialError.unavailable
    }
}

enum AccessCode {
    /// Same bounds as the reader and the iPad: 1-128 UTF-8 bytes, no controls.
    static func validated(_ data: Data) throws -> String {
        guard !data.isEmpty, data.count <= 128, let text = String(data: data, encoding: .utf8),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw CredentialError.invalid
        }
        return text
    }

    /// Reads, validates and wipes the raw bytes. nil means unavailable.
    static func read(_ provider: CredentialProvider, configuration: LinkConfiguration) -> String? {
        guard var data = try? provider.readAccessCode(service: configuration.keychainService,
                                                       account: configuration.keychainAccount) else { return nil }
        defer { data.resetBytes(in: 0..<data.count) }
        return try? validated(data)
    }
}
