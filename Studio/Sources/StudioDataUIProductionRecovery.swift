#if targetEnvironment(simulator)
import Foundation
import Security

/// The opt-in test composition uses real session-scoped Security providers.
/// Its transport is synthetic and never opens a socket or validates TLS pins.
@MainActor final class StudioDataUIProductionRecovery: StudioConnectionRecoveryFlowStore {
    enum FixtureFailure: Error { case invalidSession, existingItem, unavailable }
    let printer: StudioPrinterKeychain
    let mac: StudioControllerKeychain
    let route: StudioDataUIRouteKeychain
    let record: StudioConnectionRecoveryKeychain
    let setupRecovery = StudioSetupMemoryRecovery()
    let session: UUID
    private(set) var adapter: StudioConnectionRecoveryStore?
    private weak var boundDevice: StudioDeviceStore?
    private weak var boundController: StudioControllerStore?
    private var didBind = false
    private var seeded = false
    private var computerAccount: String?
    init?(environment: [String: String]) {
        guard environment["STUDIO_UI_TEST_DATA_RECOVERY"] == "1", let raw = environment["STUDIO_UI_TEST_SESSION"],
              let session = UUID(uuidString: raw) else { return nil }
        self.session = session
        printer = StudioPrinterKeychain(testSession: session); mac = StudioControllerKeychain(testSession: session)
        route = StudioDataUIRouteKeychain(session: session); record = StudioConnectionRecoveryKeychain(testSession: session)
    }
    func device() -> StudioDeviceStore { device(modelHistory: .fixture(session: session)) }
    func controller() -> StudioControllerStore { controller(modelHistory: .fixture(session: session)) }
    func device(modelHistory: StudioModelRestrictionHistory) -> StudioDeviceStore {
        StudioDeviceStore(credentials: printer, endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { StudioDataUIOfflineTransport() }, setupRecovery: setupRecovery,
            modelHistory: modelHistory)
    }
    func controller(modelHistory: StudioModelRestrictionHistory) -> StudioControllerStore {
        StudioControllerStore(credentials: mac, persistence: StudioControllerMemoryPersistence(), modelHistory: modelHistory,
            makeClient: { _, _ in throw FixtureFailure.unavailable }, setupRecovery: setupRecovery)
    }
    func bind(device: StudioDeviceStore, controller: StudioControllerStore) {
        if didBind {
            guard boundDevice === device, boundController === controller else { adapter = nil; return }
            return
        }
        didBind = true; boundDevice = device; boundController = controller
        adapter = StudioConnectionRecoveryStore(device: device, controller: controller,
            printer: printer, mac: mac, route: route, record: record)
    }
    func seed() throws {
        guard !seeded else { return }
        let serial = "STUDIOTEST0001", host = "192.168.1.20"
        let certificate = Data(base64Encoded: "MIIDBTCCAe2gAwIBAgIJAPYeWqrx3ZNVMA0GCSqGSIb3DQEBCwUAMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDAeFw0yNjEwMTMwODE5NDBaFw0yNjEwMjAwODE5NDBaMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAK8f44XgAqSm0cxNBBd4eSwh2mUY1w2xT34zYVLnuf4yk7gbpoHKHa4O8LcTtuUag9Nc7AKVEeIbea753SOss6dku/pEGSvKdc7rhBedRYtbz13a9EcI3GtZcB4Rg1h/0w4/+gT4c0bHxlOVNmsvxeG5O1G3tBiyUlHI1TqV87SMHDWkTekhJJ3YlZa7N+ynVp3wouzdAZWxY6+iFTREyj9RCbez9evYcE5qaY6MEwbG/uKh3BR2U1wmACQyQf1H9aAmiowEGvzAwxGf/+aziOrxZ0Uiv+QczrfN0fG/W+KFWhBJmabUcczt+GNqmaqUM4K6fko6uOFjgWEtPWuJax0CAwEAAaNOMEwwGgYDVR0RBBMwEYIPY29udHJvbGxlci50ZXN0MBMGA1UdJQQMMAoGCCsGAQUFBwMBMAsGA1UdDwQEAwIFoDAMBgNVHRMBAf8EAjAAMA0GCSqGSIb3DQEBCwUAA4IBAQB0QtSsAXX2qLGHair7NIBLkqKvU6/GZZmcs4y1nnlfIdc71blpZaoDGqVKjCXGJszU+oBnRSmX+LT9tNuw3VAKv7rlnaKkH7b9EWTit4gxeTS0S+UOCpWt8rUjjajUFMHNBTXJLBQjKt34YNrwhpjEQet54ibs48FzqWZmMNqpVz2ufEEHj/KIaPKcqyU814g0u7PSCo434R0Vdb1YnF3kXFeNVuSYIbXDoityqTfIrixfOFcNBv6ubMlKZD2JyPUskgL/TN2sOkcE6rccqDPNyawbdGmHwFw7spe/1cGn9tqaJgQxrx6Cl6YJaVnAPlLRvuEINQ0EGLrXQiUpc709")!
        let pin = StudioControllerConfiguration.sha256(certificate)
        let address = "https://192.168.1.10:9443"
        let configuration = try StudioControllerConfiguration(address: address, certificate: certificate, fingerprint: pin)
        computerAccount = configuration.credentialAccount
        let endpoint = StudioPrinterEndpoint(name: "Fixture printer", host: host, serial: serial)
        let dictionary: [String: Any] = ["schema_version": 2, "proxy_host": "studio.example.com", "proxy_port": 443,
            "username": "synthetic-client-0001", "secret": String(repeating: "a", count: 64), "controller_address": address,
            "controller_certificate_sha256": pin, "printer_host": host,
            "printer_serial_sha256": StudioControllerConfiguration.sha256(Data(serial.utf8))]
        let remote = try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: dictionary))
        let bundle = StudioSetupBundle(printer: endpoint, accessCode: "synthetic-ui-fixture",
            controller: StudioControllerPairing(configuration: configuration, token: "synthetic-controller-token"), remote: remote)
        guard try printer.savedSerials().isEmpty, try mac.savedAccounts().isEmpty,
              try route.read() == nil, try record.read() == nil else { throw FixtureFailure.existingItem }
        StudioDataUIFixture.shared.updateProductionRemaining(0)
        for ordinal in 0..<4 {
            var sentinelItem = sentinel(ordinal); sentinelItem[kSecValueData as String] = Data("synthetic-sentinel".utf8)
            sentinelItem[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let status = SecItemAdd(sentinelItem as CFDictionary, nil)
            StudioDataUIKeychainDiagnostics.capture(status, operation: "add", ordinal: ordinal + 4)
            guard status == errSecSuccess else { throw FixtureFailure.existingItem }
        }
        try printer.save(bundle.accessCode, serial: serial); StudioDataUIFixture.shared.updateProductionRemaining(1)
        try printer.saveEndpoint(endpoint, serial: serial)
        try mac.save(bundle.controller.token, account: configuration.credentialAccount); StudioDataUIFixture.shared.updateProductionRemaining(2)
        try mac.saveConfiguration(configuration, account: configuration.credentialAccount)
        try route.save(remote); StudioDataUIFixture.shared.updateProductionRemaining(3)
        try record.save(StudioConnectionRecoveryRecord(setup: bundle)); StudioDataUIFixture.shared.updateProductionRemaining(4)
        seeded = true
        try refreshCount()
    }
    private func sentinel(_ ordinal: Int) -> [String: Any] {
        let services = ["printer", "computer", "route", "record"]
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "org.polyform.Studio.uitest." + session.uuidString + "." + services[ordinal],
                // Deliberately outside the credential enumeration prefix.
                kSecAttrAccount as String: "sentinel:" + session.uuidString + ":" + services[ordinal]]
    }
    private func refreshCount() throws {
        guard let computerAccount else { throw FixtureFailure.unavailable }
        var count = 0
        if try printer.read(serial: "STUDIOTEST0001") != nil { count += 1 }
        if try mac.read(account: computerAccount) != nil { count += 1 }
        if try route.read() != nil { count += 1 }
        if try record.read() != nil { count += 1 }
        for ordinal in 0..<4 {
            var q = sentinel(ordinal); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &result)
            StudioDataUIKeychainDiagnostics.capture(status, operation: "copy", ordinal: ordinal + 4, allowNotFound: false)
            guard status == errSecSuccess, let value = result as? Data,
                  value == Data("synthetic-sentinel".utf8) else { throw FixtureFailure.unavailable }
        }
        StudioDataUIFixture.shared.setSentinelPreserved(true)
        StudioDataUIFixture.shared.updateProductionRemaining(count)
    }
    func discover() throws -> StudioConnectionRecoveryFlow.Candidate? {
        StudioDataUIFixture.shared.markProductionDiscovery()
        try seed(); try refreshCount(); guard let adapter else { throw FixtureFailure.unavailable }; return try adapter.discover()
    }
    func restore(_ candidate: StudioConnectionRecoveryFlow.Candidate) async throws {
        guard let adapter else { throw FixtureFailure.unavailable }; try await adapter.restore(candidate); try refreshCount()
    }
    func clearSavedConnections() throws {
        guard let adapter else { throw FixtureFailure.unavailable }; try adapter.clearSavedConnections(); try refreshCount()
    }
}

private final class StudioDataUIOfflineTransport: StudioLANTransport {
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        Task { @MainActor in StudioDataUIFixture.shared.countProductionFixtureRequest() }
        event(.connecting); event(.authenticating); event(.subscribed)
        event(.message(Data(StudioDeviceUIFixture.monitoring.utf8)))
    }
    func disconnect() {}
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) {
        Task { @MainActor in StudioDataUIFixture.shared.countProductionFixtureCommand() }
        completion(false)
    }
}
#endif
