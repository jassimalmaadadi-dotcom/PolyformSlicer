import AppKit
import Foundation
import Security

/// Installation checks never read a Keychain item or create a printer session.
/// Enrollment is a separate, explicit owner action in the final signed helper.
enum LinkInstallation {
    static let identifier = "org.polyform.Studio.ControllerPrinterLink"

    static func signedIdentityIsValid() -> Bool {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        let expression = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] exists"
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode).union(.noNetworkAccess)
        return SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess
    }

    static func report(signature: () -> Bool = signedIdentityIsValid,
                       mqtt: () -> Bool = { (try? StudioPrinterTrust.bundledAnchors()) != nil },
                       ftps: () -> Bool = LinkRuntime.uploadTrustBundlePresent) -> [String: Any] {
        let signed = signature(), mqttOK = mqtt(), ftpsOK = ftps()
        return ["event": "installation_check", "signature_valid": signed,
                "mqtt_trust_available": mqttOK, "ftps_trust_available": ftpsOK,
                "ready_for_enrollment": signed && mqttOK && ftpsOK,
                "credentials_read": false, "network_created": false, "print_attempted": false, "authority_changed": false]
    }
}

enum EnrollmentResult: Equatable {
    case created, alreadyExists, invalidInput, unavailable, savedButUnreadable
}

enum CredentialEnrollment {
    /// Metadata only for the selected serial after Continue. No password data,
    /// prompting, modification or lookup of another application's service.
    static func hasOwnItem(serial: String, lookup: ([String: Any]) -> OSStatus = { query in
        var attributes: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &attributes)
    }) -> Bool {
        guard StudioPrinterTrust.validSerial(serial) else { return false }
        let identity = LinkConfiguration(printerHost: "", serial: serial, keychainService: LinkConfiguration.keychainServiceBase, artifactsRoot: "")
        return lookup([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: identity.keychainService,
            kSecAttrAccount as String: identity.keychainAccount, kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true, kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]) == errSecSuccess
    }

    /// A create-only transaction: no update/delete, no borrowed reader item.
    /// Injectable calls let tests cover all paths without any real Keychain.
    static func create(serial: String, accessCode: Data,
                       add: ([String: Any]) -> OSStatus,
                       read: (String, String) throws -> Data) -> EnrollmentResult {
        guard StudioPrinterTrust.validSerial(serial), (try? AccessCode.validated(accessCode)) != nil else {
            return .invalidInput
        }
        let identity = LinkConfiguration(printerHost: "", serial: serial,
            keychainService: LinkConfiguration.keychainServiceBase, artifactsRoot: "")
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: identity.keychainService, kSecAttrAccount as String: identity.keychainAccount,
            kSecAttrLabel as String: "Polyform Slicer Companion printer access", kSecValueData as String: accessCode]
        switch add(query) {
        case errSecSuccess:
            guard var saved = try? read(identity.keychainService, identity.keychainAccount) else { return .savedButUnreadable }
            defer { saved.resetBytes(in: 0..<saved.count) }
            return saved == accessCode ? .created : .savedButUnreadable
        case errSecDuplicateItem: return .alreadyExists
        default: return .unavailable
        }
    }

    static func createInOwnKeychain(serial: String, accessCode: Data) -> EnrollmentResult {
        create(serial: serial, accessCode: accessCode, add: { fields in
            // nil trusted list means only the current creating application,
            // per SecAccessCreate. Never use an empty/wildcard app allow-list.
            var access: SecAccess?
            guard SecAccessCreate("Polyform Slicer Companion printer access" as CFString, nil, &access) == errSecSuccess,
                  let access else { return errSecAuthFailed }
            var query = fields
            query[kSecAttrAccess as String] = access
            return SecItemAdd(query as CFDictionary, nil)
        }, read: { service, account in
            try KeychainCredentialProvider().readAccessCode(service: service, account: account)
        })
    }
}

/// v3 (§3.3): the iPad proved the code a moment ago and the Mac tried it with
/// the printer itself, so the Mac may replace its own item when the code differs.
enum SaveOutcome: Equatable { case created, unchanged, replaced, invalidInput, unavailable, savedButUnreadable }

/// The Keychain calls the window makes, injectable so tests never touch a real Keychain.
struct OwnKeychain {
    enum Read: Equatable { case data(Data), missing, denied, failed }
    var add: ([String: Any]) -> OSStatus
    var copy: ([String: Any]) -> (OSStatus, Data?)
    var update: ([String: Any], [String: Any]) -> OSStatus
    var delete: ([String: Any]) -> OSStatus

    static let live = OwnKeychain(add: { fields in
        // nil trusted list means only the current creating application, per SecAccessCreate.
        var access: SecAccess?
        guard SecAccessCreate("Polyform Slicer Companion printer access" as CFString, nil, &access) == errSecSuccess,
              let access else { return errSecAuthFailed }
        var query = fields
        query[kSecAttrAccess as String] = access
        return SecItemAdd(query as CFDictionary, nil)
    }, copy: { query in
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        return (status, value as? Data)
    }, update: { query, attributes in
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }, delete: { query in SecItemDelete(query as CFDictionary) })

    static func exact(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: LinkConfiguration.keychainServiceBase,
         kSecAttrAccount as String: account]
    }

    func read(_ account: String) -> Read {
        var query = Self.exact(account)
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        let (status, data) = copy(query)
        switch status {
        case errSecSuccess: return data.map(Read.data) ?? .failed
        case errSecItemNotFound: return .missing
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled: return .denied
        default: return .failed
        }
    }
}

extension CredentialEnrollment {
    /// Save the handed-off code into this app's own item, or replace it in place.
    ///
    /// The legacy account (the one 1.0.5 reads) is written whenever it can be read
    /// without a prompt, so a rollback to 1.0.5 reads the current code. Only when it
    /// belongs to another signing identity is the generation-2 account written,
    /// and the legacy item is never touched. Never another service, account or app.
    static func saveOrReplaceOwn(serial: String, accessCode: Data, keychain: OwnKeychain = .live) -> SaveOutcome {
        guard StudioPrinterTrust.validSerial(serial), (try? AccessCode.validated(accessCode)) != nil else { return .invalidInput }
        let legacy = LinkConfiguration(printerHost: "", serial: serial, keychainService: LinkConfiguration.keychainServiceBase, artifactsRoot: "").keychainAccount
        let second = LinkConfiguration.generationTwo(legacy)
        switch keychain.read(legacy) {
        case .data(var existing):
            defer { existing.resetBytes(in: 0..<existing.count) }
            let outcome = existing == accessCode ? .unchanged : replace(legacy, accessCode, keychain)
            // A generation-2 copy from an earlier identity must not shadow the current code.
            if case .data(var other) = keychain.read(second) {
                defer { other.resetBytes(in: 0..<other.count) }
                if other != accessCode, replace(second, accessCode, keychain) != .replaced { return .savedButUnreadable }
            }
            return outcome
        case .missing: return create(legacy, accessCode, keychain)
        case .denied:
            switch keychain.read(second) {
            case .data(var existing):
                defer { existing.resetBytes(in: 0..<existing.count) }
                return existing == accessCode ? .unchanged : replace(second, accessCode, keychain)
            case .missing: return create(second, accessCode, keychain)
            case .denied, .failed: return .unavailable
            }
        case .failed: return .unavailable
        }
    }

    private static func create(_ account: String, _ code: Data, _ keychain: OwnKeychain) -> SaveOutcome {
        var fields = OwnKeychain.exact(account)
        fields[kSecAttrLabel as String] = "Polyform Slicer Companion printer access"; fields[kSecValueData as String] = code
        guard keychain.add(fields) == errSecSuccess else { return .unavailable }
        return verify(account, code, keychain) ? .created : .savedButUnreadable
    }

    private static func replace(_ account: String, _ code: Data, _ keychain: OwnKeychain) -> SaveOutcome {
        var query = OwnKeychain.exact(account)
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        guard keychain.update(query, [kSecValueData as String: code]) == errSecSuccess else { return .unavailable }
        return verify(account, code, keychain) ? .replaced : .savedButUnreadable
    }

    private static func verify(_ account: String, _ code: Data, _ keychain: OwnKeychain) -> Bool {
        guard case .data(var saved) = keychain.read(account) else { return false }
        defer { saved.resetBytes(in: 0..<saved.count) }
        return saved == code
    }

    /// Whether this app can read its own code for `serial` without a prompt (else M8, §5 M6).
    static func ownCodeReadable(serial: String, keychain: OwnKeychain = .live) -> Bool {
        guard StudioPrinterTrust.validSerial(serial) else { return false }
        let legacy = LinkConfiguration(printerHost: "", serial: serial, keychainService: LinkConfiguration.keychainServiceBase, artifactsRoot: "").keychainAccount
        for account in LinkConfiguration.accountGenerations(legacy) {
            if case .data(var data) = keychain.read(account) { data.resetBytes(in: 0..<data.count); return true }
        }
        return false
    }

    /// Whether the saved code equals `code` (no prompt; unreadable counts as different).
    static func ownCodeEquals(serial: String, code: Data, keychain: OwnKeychain = .live) -> Bool {
        guard StudioPrinterTrust.validSerial(serial) else { return false }
        let legacy = LinkConfiguration(printerHost: "", serial: serial, keychainService: LinkConfiguration.keychainServiceBase, artifactsRoot: "").keychainAccount
        for account in LinkConfiguration.accountGenerations(legacy) {
            if case .data(var data) = keychain.read(account) {
                defer { data.resetBytes(in: 0..<data.count) }
                return data == code
            }
        }
        return false
    }

    /// The old serial's own items, by exact query, after a committed and healthy switch only (§3.3).
    ///
    /// Only an item this app reads back without a prompt is deleted, and the delete itself may
    /// not prompt. An item that belongs to another signing identity (the legacy item after the
    /// Developer ID switch, §5 M6) is never touched (review protocol #5). False when an item stays.
    @discardableResult
    static func deleteOwn(serial: String, keychain: OwnKeychain = .live) -> Bool {
        guard StudioPrinterTrust.validSerial(serial) else { return false }
        let legacy = LinkConfiguration(printerHost: "", serial: serial, keychainService: LinkConfiguration.keychainServiceBase, artifactsRoot: "").keychainAccount
        var ok = true
        for account in LinkConfiguration.accountGenerations(legacy) {
            switch keychain.read(account) {
            case .data(var data):
                data.resetBytes(in: 0..<data.count)
                var query = OwnKeychain.exact(account)
                query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
                let status = keychain.delete(query)
                if status != errSecSuccess && status != errSecItemNotFound { ok = false }
            case .missing: continue
            case .denied, .failed: ok = false
            }
        }
        return ok
    }
}

@MainActor public enum LinkEnrollmentRuntime {
    /// Normal opening and the existing explicit enrollment entry point share
    /// this local setup window. The stdin helper protocol is unchanged.
    public static func run() -> Int32 {
        guard LinkInstallation.signedIdentityIsValid(),
              (try? StudioPrinterTrust.bundledAnchors()) != nil, LinkRuntime.uploadTrustBundlePresent() else { return 65 }
        return CompanionSetupWindow.run()
    }
}
