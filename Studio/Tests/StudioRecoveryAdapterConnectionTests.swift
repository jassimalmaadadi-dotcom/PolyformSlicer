import Foundation
import XCTest
@testable import Studio

@MainActor final class StudioRecoveryAdapterConnectionTests: XCTestCase {
    final class Routes: StudioSetupRoutePersistence {
        var value: StudioRemoteAccess?
        func read() throws -> StudioRemoteAccess? { value }
        func save(_ value: StudioRemoteAccess) throws { self.value = value }
        func remove() throws { value = nil }
    }
    final class OfflinePrinter: StudioLANTransport {
        private(set) var commands = 0
        func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
            event(.connecting); event(.authenticating); event(.subscribed)
            event(.message(Data("{\"print\":{\"command\":\"push_status\",\"gcode_state\":\"IDLE\"}}".utf8)))
        }
        func disconnect() {}
        func requestFullStatus() {}
        func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { commands += 1; completion(false) }
    }
    @MainActor final class ReadOnlyMac: StudioControllerAPI {
        let controllerID = UUID(), sessionID = UUID()
        var healthCalls = 0, statusCalls = 0, forbiddenCalls = 0
        var hasActiveRequests: Bool { false }
        func health() async throws -> StudioControllerHealth { healthCalls += 1; return .init(api_version: 1, controller_id: controllerID, ok: true) }
        func status() async throws -> StudioControllerStatus {
            statusCalls += 1
            return .init(api_version: 1, controller_id: controllerID, session_id: sessionID,
                worker: .init(connected: true, heartbeat_age_seconds: 1),
                capabilities: Dictionary(uniqueKeysWithValues: StudioControllerCommand.allCases.map { ($0.rawValue, false) }), printer: nil)
        }
        func invalidate() {}
        func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact { forbiddenCalls += 1; throw StudioControllerError.unavailable }
        func submit(_ request: StudioControllerRequest) async throws -> StudioControllerJob { forbiddenCalls += 1; throw StudioControllerError.unavailable }
        func job(id: UUID) async throws -> StudioControllerJob { forbiddenCalls += 1; throw StudioControllerError.unavailable }
        func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob { forbiddenCalls += 1; throw StudioControllerError.unavailable }
        func printReviewContract() async throws -> StudioControllerPrintReviewContract { forbiddenCalls += 1; throw StudioControllerError.incompatibleAPI }
        func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview { forbiddenCalls += 1; throw StudioControllerError.incompatibleAPI }
        func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference, clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh { forbiddenCalls += 1; throw StudioControllerError.incompatibleAPI }
        func printReview(id: UUID) async throws -> StudioControllerPrintReview { forbiddenCalls += 1; throw StudioControllerError.incompatibleAPI }
    }
    @MainActor final class Harness {
        let printer = StudioPrinterMemoryCredentials(), endpoints = StudioPrinterMemoryEndpoint()
        let mac = StudioControllerMemoryCredentials(), ledger = StudioControllerMemoryPersistence()
        let routes = Routes(), records = StudioConnectionRecoveryMemory(), marker = StudioSetupMemoryRecovery()
        var printerFactories = 0, macFactories = 0
        var authorityAllows = true, denyMac = true
        let api = ReadOnlyMac()
        var pending: [@MainActor () async -> Void] = []
        var transports: [OfflinePrinter] = []
        let setup: StudioSetupBundle
        lazy var device: StudioDeviceStore = {
            let value = StudioDeviceStore(credentials: printer, endpoints: endpoints, makeTransport: { [unowned self] in
                printerFactories += 1; let transport = OfflinePrinter(); transports.append(transport); return transport
            }, setupRecovery: marker, modelHistory: .fixture(session: UUID()))
            value.automaticRouteChangeAllowed = { [unowned self] in authorityAllows }
            return value
        }()
        lazy var controller: StudioControllerStore = {
            let value = StudioControllerStore(credentials: mac, persistence: ledger, makeClient: { [unowned self] _, _ in
                return try await MainActor.run { () throws -> ReadOnlyMac in
                    macFactories += 1
                    if denyMac { throw StudioControllerPeerError.rejectedBeforeAuthentication }
                    return api
                }
            }, setupRecovery: marker)
            value.automaticRouteChangeAllowed = { [unowned self] in authorityAllows }
            return value
        }()
        lazy var adapter = StudioConnectionRecoveryStore(device: device, controller: controller, printer: printer, mac: mac,
            route: routes, record: records, scheduleMacReconnect: { [unowned self] work in pending.append(work) })
        init() throws {
            let cert = StudioControllerTestFixture.certificate, pin = StudioControllerConfiguration.sha256(cert)
            let configuration = try StudioControllerConfiguration(address: "https://192.168.1.10:9443", certificate: cert, fingerprint: pin)
            let endpoint = StudioPrinterEndpoint(name: "Fixture", host: "192.168.1.20", serial: "STUDIOTEST0001")
            let remoteJSON: [String: Any] = ["schema_version": 2, "proxy_host": "studio.example.com", "proxy_port": 443,
                "username": "synthetic-client-0001", "secret": String(repeating: "a", count: 64),
                "controller_address": configuration.baseURL.absoluteString, "controller_certificate_sha256": pin,
                "printer_host": endpoint.host, "printer_serial_sha256": StudioControllerConfiguration.sha256(Data(endpoint.serial.utf8))]
            let remote = try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: remoteJSON))
            setup = StudioSetupBundle(printer: endpoint, accessCode: "synthetic-access",
                controller: StudioControllerPairing(configuration: configuration, token: "synthetic-controller-token"), remote: remote)
            try printer.save(setup.accessCode, serial: endpoint.serial); try printer.saveEndpoint(endpoint, serial: endpoint.serial)
            try mac.save(setup.controller.token, account: configuration.credentialAccount); try mac.saveConfiguration(configuration, account: configuration.credentialAccount)
            try routes.save(remote); try records.save(StudioConnectionRecoveryRecord(setup: setup))
        }
    }
    #if targetEnvironment(simulator)
    func testForgettingPairingClearsDeletedKeychainMetadataIdempotently() throws {
        let certificate = StudioControllerTestFixture.certificate
        let configuration = try StudioControllerConfiguration(address: "https://192.168.1.10:9443",
            certificate: certificate, fingerprint: StudioControllerConfiguration.sha256(certificate))
        let account = configuration.credentialAccount
        let keychain = StudioControllerKeychain(testSession: UUID())
        defer { try? keychain.remove(account: account) }

        try keychain.save("synthetic-controller-token", account: account)
        try keychain.saveConfiguration(configuration, account: account)
        XCTAssertEqual(try keychain.savedConfiguration(account: account), configuration)

        let ledger = StudioControllerMemoryPersistence()
        ledger.state.configuration = configuration
        let controller = StudioControllerStore(credentials: keychain, persistence: ledger, makeClient: { _, _ in
            XCTFail("Reset pairing is local")
            throw StudioControllerError.unavailable
        })
        try controller.forgetPairing()

        XCTAssertNil(controller.configuration)
        XCTAssertNil(ledger.state.configuration)
        XCTAssertNil(try keychain.read(account: account))
        XCTAssertNil(try keychain.savedConfiguration(account: account))
        try keychain.saveConfiguration(nil, account: account)
        XCTAssertThrowsError(try keychain.saveConfiguration(configuration, account: account)) {
            XCTAssertEqual($0 as? StudioControllerError, .credentialsUnavailable)
        }
        XCTAssertNil(try keychain.read(account: account))
    }
    #endif

    func testRestoreStartsBothOnlyAfterTapAndDeniedMacDoesNotBlockPrinter() async throws {
        let h = try Harness()
        let candidate = try XCTUnwrap(h.adapter.discover())
        XCTAssertEqual(h.printerFactories, 0); XCTAssertEqual(h.macFactories, 0); XCTAssertTrue(h.pending.isEmpty)
        try await h.adapter.restore(candidate)
        XCTAssertEqual(h.printerFactories, 1); XCTAssertEqual(h.macFactories, 0); XCTAssertEqual(h.pending.count, 1)
        XCTAssertEqual(h.device.endpoint, h.setup.printer)
        await h.pending.removeFirst()()
        XCTAssertEqual(h.macFactories, 1); XCTAssertEqual(h.controller.phase, .unavailable)
        XCTAssertNotEqual(h.controller.phase, .connected)
        XCTAssertEqual(h.transports.reduce(0) { $0 + $1.commands }, 0)
        XCTAssertEqual(h.device.endpoint, h.setup.printer)
        for _ in 0..<100 where h.device.phase != .connected { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(h.device.phase, .connected)
    }
    func testPositiveMacUsesHealthAndStatusOnly() async throws {
        let h = try Harness(); h.denyMac = false
        let candidate = try XCTUnwrap(h.adapter.discover())
        XCTAssertEqual(h.macFactories, 0); XCTAssertEqual(h.printerFactories, 0)
        try await h.adapter.restore(candidate); await h.pending.removeFirst()()
        XCTAssertEqual(h.macFactories, 1); XCTAssertEqual(h.printerFactories, 1)
        XCTAssertEqual(h.api.healthCalls, 1); XCTAssertEqual(h.api.statusCalls, 1)
        XCTAssertEqual(h.api.forbiddenCalls, 0); XCTAssertEqual(h.controller.phase, .connected)
        XCTAssertEqual(h.transports.reduce(0) { $0 + $1.commands }, 0)
    }
    func testSharedAuthorityVetoBlocksDeferredMacReconnect() async throws {
        let h = try Harness(), candidate = try XCTUnwrap(h.adapter.discover())
        try await h.adapter.restore(candidate)
        h.authorityAllows = false
        await h.pending.removeFirst()()
        XCTAssertEqual(h.macFactories, 0); XCTAssertEqual(h.api.forbiddenCalls, 0)
    }
    func testNewerMacConnectionAttemptIsNotOverwritten() async throws {
        let h = try Harness(), candidate = try XCTUnwrap(h.adapter.discover())
        try await h.adapter.restore(candidate)
        let original = h.setup.controller.configuration
        let replacement = try StudioControllerConfiguration(address: "https://192.168.1.11:9443", certificate: original.certificateDER, fingerprint: original.certificateSHA256)
        await h.controller.connect(configuration: replacement, token: "replacement-controller-token", remember: true)
        XCTAssertEqual(h.macFactories, 1)
        await h.pending.removeFirst()()
        XCTAssertEqual(h.macFactories, 1, "The old scheduled restore cannot replace the newer attempt")
        XCTAssertNil(try h.mac.read(account: replacement.credentialAccount))
        XCTAssertEqual(h.transports.reduce(0) { $0 + $1.commands }, 0)
    }
    func testNewerSameMacAttemptThenDisconnectCancelsOldIntent() async throws {
        let h = try Harness(), candidate = try XCTUnwrap(h.adapter.discover())
        try await h.adapter.restore(candidate)
        await h.controller.connect(configuration: h.setup.controller.configuration, token: h.setup.controller.token, remember: true)
        XCTAssertEqual(h.macFactories, 1)
        h.controller.disconnect()
        XCTAssertEqual(h.controller.configuration, h.setup.controller.configuration)
        XCTAssertEqual(h.controller.phase, .disconnected)
        await h.pending.removeFirst()()
        XCTAssertEqual(h.macFactories, 1, "The earlier restore must not reconnect after a newer session was disconnected")
        XCTAssertEqual(h.transports.reduce(0) { $0 + $1.commands }, 0)
    }
    func testDisconnectBeforeDeferredReconnectCancelsTheOldIntent() async throws {
        let h = try Harness(), candidate = try XCTUnwrap(h.adapter.discover())
        try await h.adapter.restore(candidate)
        h.controller.disconnect()
        await h.pending.removeFirst()()
        XCTAssertEqual(h.macFactories, 0); XCTAssertEqual(h.controller.phase, .disconnected)
        XCTAssertEqual(h.transports.reduce(0) { $0 + $1.commands }, 0)
    }
    func testChangedRecoveryRecordCannotStartEitherConnection() async throws {
        let h = try Harness(), candidate = try XCTUnwrap(h.adapter.discover())
        try h.records.remove()
        do { try await h.adapter.restore(candidate); XCTFail("Changed saved identity must fail") } catch { }
        XCTAssertEqual(h.printerFactories, 0); XCTAssertEqual(h.macFactories, 0); XCTAssertTrue(h.pending.isEmpty)
        XCTAssertNil(h.device.endpoint); XCTAssertNil(h.controller.configuration)
    }
}
