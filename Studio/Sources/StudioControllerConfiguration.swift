import CryptoKit
import Foundation
import Security
import X509

struct StudioControllerConfiguration: Codable, Equatable, Sendable {
    let baseURL: URL
    let certificateDER: Data
    let certificateSHA256: String

    init(address: String, certificate: Data, fingerprint: String) throws {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", parts.port.map({ (1...65535).contains($0) }) ?? true,
              let url = parts.url else { throw StudioControllerError.invalidConfiguration }
        let pin = fingerprint.lowercased()
        guard pin.count == 64, pin.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              certificate.count <= 65_536 else { throw StudioControllerError.invalidConfiguration }
        let der: Data
        if let text = String(data: certificate, encoding: .utf8), text.contains("-----BEGIN CERTIFICATE-----") {
            let start = "-----BEGIN CERTIFICATE-----", end = "-----END CERTIFICATE-----"
            let lines = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard lines.hasPrefix(start), lines.hasSuffix(end) else { throw StudioControllerError.invalidCertificate }
            let body = lines.dropFirst(start.count).dropLast(end.count).filter { !$0.isWhitespace }
            guard let decoded = Data(base64Encoded: String(body)) else { throw StudioControllerError.invalidCertificate }
            der = decoded
        } else { der = certificate }
        guard Self.sha256(der) == pin, SecCertificateCreateWithData(nil, der as CFData) != nil else {
            throw StudioControllerError.invalidCertificate
        }
        self.baseURL = url; certificateDER = der; certificateSHA256 = pin
    }
    var credentialAccount: String { baseURL.absoluteString + "#" + certificateSHA256 }
    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// Decoding saved settings must enforce exactly the same rules as new input.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(address: c.decode(URL.self, forKey: .baseURL).absoluteString,
                      certificate: c.decode(Data.self, forKey: .certificateDER),
                      fingerprint: c.decode(String.self, forKey: .certificateSHA256))
    }
}

/// A local pairing file contains a public leaf and this controller's bearer
/// token. Import only stages settings; it never connects or sends a command.
struct StudioControllerPairing: Sendable {
    let configuration: StudioControllerConfiguration
    let token: String

    static func decode(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= 131_072,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["schema_version", "address", "certificate_pem", "certificate_sha256", "token"],
              let version = object["schema_version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: version.objCType)), version.intValue == 1,
              let address = object["address"] as? String,
              let pem = object["certificate_pem"] as? String,
              let fingerprint = object["certificate_sha256"] as? String,
              let token = object["token"] as? String,
              (16...4096).contains(token.utf8.count),
              token.utf8.allSatisfy({ (33...126).contains($0) }),
              pem.components(separatedBy: "-----BEGIN CERTIFICATE-----").count == 2,
              pem.components(separatedBy: "-----END CERTIFICATE-----").count == 2,
              !pem.contains("PRIVATE KEY") else { throw StudioControllerError.invalidConfiguration }
        let configuration = try StudioControllerConfiguration(address: address, certificate: Data(pem.utf8), fingerprint: fingerprint)
        return Self(configuration: configuration, token: token)
    }
}

enum StudioControllerTrust {
    static func evaluate(_ trust: SecTrust, configuration: StudioControllerConfiguration, date: Date = Date()) -> Bool {
        guard let host = configuration.baseURL.host,
              let anchor = SecCertificateCreateWithData(nil, configuration.certificateDER as CFData),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              StudioControllerConfiguration.sha256(SecCertificateCopyData(leaf) as Data) == configuration.certificateSHA256 else { return false }
        do {
            // SecTrust may exempt an explicit anchor's expiry. Check it ourselves,
            // while leaving hostname, signatures, EKU and chain policy to SSL trust.
            let parsed = try Certificate(anchor)
            guard parsed.notValidBefore <= date, date <= parsed.notValidAfter else { return false }
        } catch { return false }
        guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetVerifyDate(trust, date as CFDate) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }
}

@MainActor protocol StudioControllerCredentials {
    func savedAccounts() throws -> [String]
    func read(account: String) throws -> String?
    func save(_ token: String, account: String) throws
    func remove(account: String) throws
    func savedConfiguration(account: String) throws -> StudioControllerConfiguration?
    func saveConfiguration(_ configuration: StudioControllerConfiguration?, account: String) throws
}
extension StudioControllerCredentials {
    func savedAccounts() throws -> [String] { [] }
    func savedConfiguration(account: String) throws -> StudioControllerConfiguration? { nil }
    func saveConfiguration(_ configuration: StudioControllerConfiguration?, account: String) throws { }
}

/// Separate Keychain namespace from printer LAN access codes. Tokens never enter JSON or diagnostics.
@MainActor final class StudioControllerKeychain: StudioControllerCredentials {
    private let service: String
    private let accountPrefix: String
    init() { service = "org.polyform.Studio.controller"; accountPrefix = "" }
    #if targetEnvironment(simulator)
    init(testSession: UUID) {
        service = "org.polyform.Studio.uitest." + testSession.uuidString + ".computer"
        accountPrefix = testSession.uuidString + ":"
    }
    #endif
    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: accountPrefix + account]
    }
    /// Account attributes only; bearer tokens are never returned here.
    func savedAccounts() throws -> [String] {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "copy", ordinal: 1) }
        #endif
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw StudioControllerError.credentialsUnavailable }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String, account.hasPrefix(accountPrefix) else { return nil }
            return String(account.dropFirst(accountPrefix.count))
        }
    }
    func savedConfiguration(account: String) throws -> StudioControllerConfiguration? {
        var q = query(account); q[kSecReturnAttributes as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "copy", ordinal: 1) }
        #endif
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let attributes = result as? [String: Any] else { throw StudioControllerError.credentialsUnavailable }
        guard let data = attributes[kSecAttrGeneric as String] as? Data, !data.isEmpty else { return nil }
        guard data.count <= 131_072, let value = try? JSONDecoder().decode(StudioControllerConfiguration.self, from: data), value.credentialAccount == account else { throw StudioControllerError.credentialsUnavailable }
        return value
    }
    func saveConfiguration(_ configuration: StudioControllerConfiguration?, account: String) throws {
        guard configuration == nil || configuration?.credentialAccount == account else { throw StudioControllerError.credentialsUnavailable }
        let data = try configuration.map { try JSONEncoder().encode($0) } ?? Data()
        guard data.count <= 131_072 else { throw StudioControllerError.credentialsUnavailable }
        let status = SecItemUpdate(query(account) as CFDictionary, [kSecAttrGeneric as String: data] as CFDictionary)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "update", ordinal: 1) }
        #endif
        // Removing the token also removes its recovery metadata.
        guard status == errSecSuccess || (configuration == nil && status == errSecItemNotFound) else {
            throw StudioControllerError.credentialsUnavailable
        }
    }

    func read(account: String) throws -> String? {
        var q = query(account); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "copy", ordinal: 1) }
        #endif
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let d = value as? Data, let token = String(data: d, encoding: .utf8) else { throw StudioControllerError.credentialsUnavailable }
        return token
    }
    func save(_ token: String, account: String) throws {
        let a: [String: Any] = [kSecValueData as String: Data(token.utf8), kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query(account) as CFDictionary, a as CFDictionary)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "update", ordinal: 1) }
        #endif
        if status == errSecItemNotFound {
            var q = query(account); a.forEach { q[$0.key] = $0.value }
            let addStatus = SecItemAdd(q as CFDictionary, nil)
            #if targetEnvironment(simulator)
            if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(addStatus, operation: "add", ordinal: 1) }
            #endif
            guard addStatus == errSecSuccess else { throw StudioControllerError.credentialsUnavailable }
        } else if status != errSecSuccess { throw StudioControllerError.credentialsUnavailable }
    }
    func remove(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        #if targetEnvironment(simulator)
        if !accountPrefix.isEmpty { StudioDataUIKeychainDiagnostics.capture(status, operation: "delete", ordinal: 1) }
        #endif
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StudioControllerError.credentialsUnavailable }
    }
}

struct StudioControllerAttempt: Codable, Equatable, Sendable {
    let configuration: StudioControllerConfiguration
    let request: StudioControllerRequest
    var job: StudioControllerJob?
    let printConfirmation: StudioControllerPrintConfirmationBinding?
    let guardedPrint: StudioControllerGuardedPrintBinding?
    /// Captured from the immutable motion review before its durable POST.
    /// Missing in legacy attempts; never reconstructed from a later selection.
    let motionSerialSHA256: String?
    init(configuration: StudioControllerConfiguration, request: StudioControllerRequest, job: StudioControllerJob?,
         printConfirmation: StudioControllerPrintConfirmationBinding? = nil,
         guardedPrint: StudioControllerGuardedPrintBinding? = nil, motionSerialSHA256: String? = nil) {
        self.configuration = configuration; self.request = request; self.job = job; self.printConfirmation = printConfirmation
        self.guardedPrint = guardedPrint; self.motionSerialSHA256 = motionSerialSHA256
    }
}
/// An uncertain Home or move that the owner checked on the printer and cleared
/// on this iPad. It lifts only this iPad's print gate; nothing is sent and the
/// Mac keeps its own record.
struct StudioControllerOwnerCheckedMotion: Codable, Equatable, Sendable {
    let attempt: StudioControllerAttempt
    let checked_at: Date
    var isValid: Bool { [.jog, .home].contains(attempt.request.kind) && attempt.job?.state == .uncertain }
}
struct StudioControllerSavedPrintReview: Codable, Equatable, Sendable {
    let configuration: StudioControllerConfiguration
    let intent: StudioControllerPrintReviewIntent
    let review: StudioControllerPrintReview?
}
struct StudioControllerSavedState: Codable, Sendable {
    var configuration: StudioControllerConfiguration?
    var attempt: StudioControllerAttempt?
    var printReview: StudioControllerSavedPrintReview?
    var lampAcknowledgmentPending: StudioControllerLampAcknowledgmentPending?
    var acknowledgedLampAttempt: StudioControllerAcknowledgedLampAttempt?
    // Optional fields keep legacy ledgers readable without replacing attempts.
    var reconnectAutomatically: Bool?
    var pairedControllerID: UUID?
    var pairedPrinterID: String?
    var taskControlAttempt: StudioControllerTaskControlAttempt?
    var printAcknowledgmentPending: StudioControllerPrintAcknowledgment?
    var resolvedPrintHistory: [StudioControllerAttempt]?
    var jobDatesPreserveMilliseconds: Bool?
    var resolvedMotionHistory: [StudioControllerAttempt]?
    var motionJobDatesPreserveMilliseconds: Bool?
    var ownerCheckedMotionHistory: [StudioControllerOwnerCheckedMotion]?
}
@MainActor protocol StudioControllerPersistence {
    func read() throws -> StudioControllerSavedState
    func save(_ state: StudioControllerSavedState) throws
}
@MainActor final class StudioControllerFilePersistence: StudioControllerPersistence {
    private let url: URL
    init(url: URL? = nil) {
        self.url = url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioController", isDirectory: true).appendingPathComponent("state.json")
    }
    func read() throws -> StudioControllerSavedState {
        guard FileManager.default.fileExists(atPath: url.path) else { return .init() }
        return try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self, from: Data(contentsOf: url))
    }
    func save(_ state: StudioControllerSavedState) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try StudioControllerCoding.encoder().encode(state).write(to: url, options: [.atomic, .completeFileProtection])
    }
}
@MainActor final class StudioControllerMemoryCredentials: StudioControllerCredentials {
    var values: [String: String] = [:]
    private var configurations: [String: StudioControllerConfiguration] = [:]
    func savedConfiguration(account: String) throws -> StudioControllerConfiguration? { configurations[account] }
    func saveConfiguration(_ configuration: StudioControllerConfiguration?, account: String) throws { configurations[account] = configuration }
    func read(account: String) throws -> String? { values[account] }
    func save(_ token: String, account: String) throws { values[account] = token }
    func remove(account: String) throws { values.removeValue(forKey: account); configurations.removeValue(forKey: account) }
}
@MainActor final class StudioControllerMemoryPersistence: StudioControllerPersistence {
    var state = StudioControllerSavedState()
    func read() throws -> StudioControllerSavedState { state }
    func save(_ state: StudioControllerSavedState) throws { self.state = state }
}
