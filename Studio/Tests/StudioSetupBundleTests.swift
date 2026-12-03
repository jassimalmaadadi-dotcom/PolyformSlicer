import Foundation
import XCTest
@testable import Studio

@MainActor final class StudioSetupBundleTests: XCTestCase {
    private func fixture() throws -> [String: Any] {
        let cert = StudioControllerTestFixture.certificate
        let pin = StudioControllerConfiguration.sha256(cert)
        return ["schema_version": 1, "kind": "studio_setup",
                "printer": ["name": "Workshop H2C", "host": "192.168.1.11", "serial": "31BTEST000001", "access_code": "12345678"],
                "controller": ["schema_version": 1, "address": "https://192.168.1.10:9443",
                               "certificate_pem": "-----BEGIN CERTIFICATE-----\n" + cert.base64EncodedString() + "\n-----END CERTIFICATE-----",
                               "certificate_sha256": pin, "token": "synthetic-controller-token"],
                "remote": ["schema_version": 2, "proxy_host": "studio.example.com", "proxy_port": 443,
                           "username": "synthetic-client-0001", "secret": String(repeating: "a", count: 64),
                           "controller_address": "https://192.168.1.10:9443", "controller_certificate_sha256": pin,
                           "printer_host": "192.168.1.11",
                           "printer_serial_sha256": StudioControllerConfiguration.sha256(Data("31BTEST000001".utf8))]]
    }
    private func decode(_ value: [String: Any]) throws -> StudioSetupBundle {
        try StudioSetupBundle.decode(JSONSerialization.data(withJSONObject: value))
    }
    func testPhoneCompositionActuallySavesReceivedSetupWithoutNetworkOrKeychain() throws {
        let setup = try decode(fixture())
        let marker = StudioSetupMemoryRecovery()
        let codes = SetupTestPrinterCredentials(), endpoints = SetupTestEndpoints()
        let tokens = SetupTestControllerCredentials(), ledger = SetupTestLedger(), routes = SetupTestRoutes()
        let records = StudioConnectionRecoveryMemory()
        var transports = 0, controllerConnections = 0
        let device = StudioDeviceStore(credentials: codes, endpoints: endpoints, makeTransport: {
            transports += 1; return SetupTestTransport()
        }, setupRecovery: marker, modelHistory: .fixture(session: UUID()))
        let controller = StudioControllerStore(credentials: tokens, persistence: ledger, makeClient: { _, _ in
            controllerConnections += 1; throw StudioControllerError.unavailable
        }, setupRecovery: marker)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPhoneSetup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let owner = StudioPhoneConnectionAuthority(lanPrinter: StudioLANPrinter(storageRoot: root),
            storage: StudioStorageStore(downloadsRoot: root.appendingPathComponent("downloads")))
        XCTAssertThrowsError(try StudioSetupTransaction.save(setup, device: device, controller: controller,
                                                            routeStore: routes, recordStore: records)) {
            XCTAssertEqual($0 as? StudioSetupError, .busy)
        }
        XCTAssertNil(endpoints.value); XCTAssertNil(ledger.state.configuration); XCTAssertNil(routes.value)
        owner.bind([(device, controller)])
        try StudioSetupTransaction.save(setup, device: device, controller: controller,
                                        routeStore: routes, recordStore: records)
        XCTAssertTrue(device.endpoint == setup.printer)
        XCTAssertTrue(controller.configuration == setup.controller.configuration)
        XCTAssertTrue(endpoints.value == setup.printer)
        XCTAssertTrue(ledger.state.configuration == setup.controller.configuration)
        XCTAssertTrue(codes.values[setup.printer.serial] == setup.accessCode)
        XCTAssertTrue(tokens.values[setup.controller.configuration.credentialAccount] == setup.controller.token)
        XCTAssertTrue(routes.value == setup.remote)
        XCTAssertNotNil(try records.read()); XCTAssertNil(try marker.read())
        XCTAssertEqual(transports, 0); XCTAssertEqual(controllerConnections, 0)
        owner.stop()
        XCTAssertFalse(device.automaticRouteChangeAllowed()); XCTAssertFalse(controller.automaticRouteChangeAllowed())
    }

    func testOneFileBindsAllThreeConnectionsWithoutStartingThem() throws {
        let setup = try decode(fixture())
        XCTAssertEqual(setup.printer.displayName, "Workshop H2C")
        XCTAssertEqual(setup.printer.serialSuffix, "0001")
        try setup.validateDestination(printer: setup.printer, controller: setup.controller.configuration)
        XCTAssertThrowsError(try setup.validateDestination(printer: .init(name: "Other", host: "192.168.1.11", serial: "31BOTHER00001"), controller: nil))
        XCTAssertThrowsError(try setup.validateDestination(printer: nil, controller: StudioControllerTestFixture.configuration()))
    }
    func testRecoveryConnectionGateRejectsMissingCodeAndWrongRouteBeforeRequest() throws {
        let setup = try decode(fixture())
        var requests = 0
        let start: (StudioPrinterEndpoint, String) -> Bool = { _, _ in requests += 1; return true }
        for code in [nil, ""] as [String?] {
            XCTAssertThrowsError(try StudioConnectionRecoveryStore.requestPrinterConnection(endpoint: setup.printer, route: setup.remote, accessCode: code, start: start))
        }
        let wrong = StudioPrinterEndpoint(name: "Fixture", host: "192.168.1.12", serial: setup.printer.serial)
        XCTAssertThrowsError(try StudioConnectionRecoveryStore.requestPrinterConnection(endpoint: wrong, route: setup.remote, accessCode: setup.accessCode, start: start))
        XCTAssertEqual(requests, 0)
        try StudioConnectionRecoveryStore.requestPrinterConnection(endpoint: setup.printer, route: setup.remote, accessCode: setup.accessCode, start: start)
        XCTAssertEqual(requests, 1)
        XCTAssertThrowsError(try StudioConnectionRecoveryStore.requestPrinterConnection(endpoint: setup.printer, route: nil, accessCode: nil, start: start))
        XCTAssertEqual(requests, 1)
        try StudioConnectionRecoveryStore.requestPrinterConnection(endpoint: setup.printer, route: nil, accessCode: setup.accessCode, start: start)
        XCTAssertEqual(requests, 2)
    }

    func testRejectsIncompleteMixedIdentityAndUnexpectedFields() throws {
        for key in ["printer", "controller", "remote"] {
            var object = try fixture(); object.removeValue(forKey: key)
            XCTAssertThrowsError(try decode(object))
        }
        for version in [true, 1.5, 2] as [Any] {
            var object = try fixture(); object["schema_version"] = version
            XCTAssertThrowsError(try decode(object))
        }
        for key in ["printer_host", "controller_certificate_sha256", "printer_serial_sha256"] {
            var object = try fixture(), remote = object["remote"] as! [String: Any]
            remote[key] = key == "printer_host" ? "192.168.1.12" : String(repeating: "b", count: 64)
            object["remote"] = remote; XCTAssertThrowsError(try decode(object))
        }
        var object = try fixture(); object["command"] = "print"
        XCTAssertThrowsError(try decode(object))
        XCTAssertThrowsError(try StudioSetupBundle.decode(Data(repeating: 32, count: StudioSetupBundle.maximumBytes + 1)))
    }
    func testSetupWritesCanBeRestoredBeforePublishingAnything() throws {
        var values = ["old printer", "old mac", "old remote"], published = 0
        let changes = (0..<3).map { index in
            StudioPreparedSetupChange(write: {
                values[index] = "new"
                if index == 2 { throw StudioSetupError.saveFailed }
            }, restore: { values[index] = ["old printer", "old mac", "old remote"][index] }, publish: { published += 1 })
        }
        XCTAssertThrowsError(try StudioSetupTransaction.commit(changes))
        XCTAssertEqual(values, ["old printer", "old mac", "old remote"])
        XCTAssertEqual(published, 0)
    }
    func testSavingSetupPersistsForRelaunchWithoutConnectingOrLosingHistory() throws {
        let setup = try decode(fixture())
        let codes = StudioPrinterMemoryCredentials(), endpoints = StudioPrinterMemoryEndpoint()
        let tokens = StudioControllerMemoryCredentials(), ledger = StudioControllerMemoryPersistence()
        let oldID = UUID(); ledger.state.pairedControllerID = oldID
        let device = StudioDeviceStore(credentials: codes, endpoints: endpoints, modelHistory: .fixture(session: UUID()))
        let controller = StudioControllerStore(credentials: tokens, persistence: ledger)
        let changes = [try device.prepareSetup(setup.printer, code: setup.accessCode),
                       try controller.prepareSetup(setup.controller.configuration, token: setup.controller.token)]
        XCTAssertNil(device.endpoint); XCTAssertNil(controller.configuration)
        try StudioSetupTransaction.commit(changes)
        XCTAssertEqual(try endpoints.read(), setup.printer)
        XCTAssertEqual(try endpoints.automaticReconnectPreference(serial: setup.printer.serial), true)
        XCTAssertEqual(try codes.read(serial: setup.printer.serial), setup.accessCode)
        XCTAssertEqual(try tokens.read(account: setup.controller.configuration.credentialAccount), setup.controller.token)
        XCTAssertEqual(ledger.state.pairedControllerID, oldID)
        XCTAssertEqual(device.phase, .disconnected); XCTAssertEqual(controller.phase, .disconnected)
        XCTAssertNil(controller.connectionObservationID)
        let relaunched = StudioDeviceStore(credentials: codes, endpoints: endpoints, modelHistory: .fixture(session: UUID()))
        XCTAssertEqual(relaunched.endpoint, setup.printer); XCTAssertTrue(relaunched.savedAccessCodeAvailable)
    }
}

extension StudioSetupBundleTests {
    private func replacementHarness(marker: (any StudioSetupRecoveryPersistence)? = nil) throws
        -> (SetupRecoveryHarness, StudioSetupBundle) {
        let f = try SetupRecoveryHarness(setup: decode(fixture()), marker: marker)
        f.tokens.recoveryConfigurations[f.setup.controller.configuration.credentialAccount] = f.setup.controller.configuration
        f.routes.value = f.setup.remote
        f.records.value = try StudioConnectionRecoveryRecord(setup: f.setup)
        f.ledger.state.resolvedPrintHistory = []
        f.ledger.state.resolvedMotionHistory = []
        let printerID = try XCTUnwrap(f.ledger.state.pairedPrinterID)
        let request = StudioControllerRequest(id: UUID(), kind: .home, controller_id: f.originalControllerID,
            session_id: UUID(), printer_id: printerID, parameters: ["axes": .array([.string("x")])], artifact_id: nil)
        let job = StudioControllerJob(id: request.id, kind: request.kind, printer_id: printerID, state: .uncertain,
            artifact_id: nil, parameters: request.parameters, created_at: Date(timeIntervalSince1970: 1),
            expires_at: Date(timeIntervalSince1970: 2), result: nil, error: nil)
        let historicalAttempt = StudioControllerAttempt(configuration: f.setup.controller.configuration, request: request, job: job)
        f.ledger.state.ownerCheckedMotionHistory = [.init(attempt: historicalAttempt, checked_at: Date(timeIntervalSince1970: 3))]
        var object = try fixture()
        var controller = try XCTUnwrap(object["controller"] as? [String: Any])
        var address = try XCTUnwrap(URLComponents(string: try XCTUnwrap(controller["address"] as? String)))
        address.port = (address.port ?? 443) + 1
        let replacementAddress = try XCTUnwrap(address.string)
        controller["address"] = replacementAddress
        controller["token"] = UUID().uuidString
        object["controller"] = controller
        var remote = try XCTUnwrap(object["remote"] as? [String: Any])
        remote["controller_address"] = replacementAddress
        object["remote"] = remote
        return (f, try decode(object))
    }

    private func encodedLedger(_ state: StudioControllerSavedState) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try encoder.encode(state)
    }

    func testMacReplacementPreparationAndMarkerFailuresKeepOldPairing() throws {
        for failBeforeMarker in [true, false] {
            let marker = SetupTestRecovery()
            let (f, replacement) = try replacementHarness(marker: marker)
            let oldConfiguration = f.controller.configuration
            let oldLedger = try encodedLedger(f.ledger.state)
            let oldTokens = f.tokens.values, oldRecovery = f.tokens.recoveryConfigurations
            let oldRecord = f.records.value
            var writes = 0
            let count = { writes += 1 }
            f.tokens.onWrite = count; f.ledger.onWrite = count; f.codes.onWrite = count
            f.endpoints.onWrite = count; f.routes.onWrite = count; f.records.onWrite = count
            if failBeforeMarker { f.tokens.failReadAccount = replacement.controller.configuration.credentialAccount }
            else { marker.failBegin = true }
            XCTAssertThrowsError(try StudioSetupTransaction.save(replacement, device: f.device, controller: f.controller,
                routeStore: f.routes, recordStore: f.records, allowNewMac: true)) {
                XCTAssertEqual($0 as? StudioSetupError, failBeforeMarker ? .saveFailed : .recoveryRequired)
            }
            XCTAssertEqual(writes, 0)
            XCTAssertEqual(f.controller.configuration, oldConfiguration)
            XCTAssertTrue(f.controller.hasPairedConnection)
            XCTAssertEqual(try encodedLedger(f.ledger.state), oldLedger)
            XCTAssertEqual(f.tokens.values, oldTokens); XCTAssertEqual(f.tokens.recoveryConfigurations, oldRecovery)
            XCTAssertEqual(f.routes.value, f.setup.remote); XCTAssertEqual(f.records.value, oldRecord)
            XCTAssertNil(try marker.read())
            XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
        }
    }

    func testMacReplacementRouteFailureRestoresBothCredentialAccountsAndOldBinding() throws {
        let (f, replacement) = try replacementHarness()
        let newAccount = replacement.controller.configuration.credentialAccount
        f.tokens.values[newAccount] = UUID().uuidString
        f.tokens.recoveryConfigurations[newAccount] = replacement.controller.configuration
        let oldConfiguration = f.controller.configuration
        let oldLedger = try encodedLedger(f.ledger.state)
        let oldTokens = f.tokens.values, oldRecovery = f.tokens.recoveryConfigurations
        let oldRecord = f.records.value
        f.routes.rejectValue = replacement.remote
        XCTAssertThrowsError(try StudioSetupTransaction.save(replacement, device: f.device, controller: f.controller,
            routeStore: f.routes, recordStore: f.records, allowNewMac: true)) {
            XCTAssertEqual($0 as? StudioSetupError, .saveFailed)
        }
        XCTAssertEqual(f.controller.configuration, oldConfiguration)
        XCTAssertTrue(f.controller.hasPairedConnection)
        XCTAssertEqual(try encodedLedger(f.ledger.state), oldLedger)
        XCTAssertEqual(f.tokens.values, oldTokens); XCTAssertEqual(f.tokens.recoveryConfigurations, oldRecovery)
        XCTAssertEqual(f.routes.value, f.setup.remote); XCTAssertEqual(f.records.value, oldRecord)
        XCTAssertNil(try f.marker.read())
        XCTAssertFalse(f.device.setupRecoveryRequired || f.controller.setupRecoveryRequired)
        XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
    }

    func testMacReplacementRetirementFailureRestoresDeletedOldCredential() throws {
        let (f, replacement) = try replacementHarness()
        let oldConfiguration = f.controller.configuration
        let oldLedger = try encodedLedger(f.ledger.state)
        let oldTokens = f.tokens.values, oldRecovery = f.tokens.recoveryConfigurations
        f.tokens.failRemoveOnceAccount = f.setup.controller.configuration.credentialAccount
        XCTAssertThrowsError(try StudioSetupTransaction.save(replacement, device: f.device, controller: f.controller,
            routeStore: f.routes, recordStore: f.records, allowNewMac: true)) {
            XCTAssertEqual($0 as? StudioSetupError, .saveFailed)
        }
        XCTAssertEqual(f.controller.configuration, oldConfiguration)
        XCTAssertTrue(f.controller.hasPairedConnection)
        XCTAssertEqual(try encodedLedger(f.ledger.state), oldLedger)
        XCTAssertEqual(f.tokens.values, oldTokens); XCTAssertEqual(f.tokens.recoveryConfigurations, oldRecovery)
        XCTAssertEqual(f.routes.value, f.setup.remote)
        XCTAssertEqual(f.records.value, try StudioConnectionRecoveryRecord(setup: f.setup))
        XCTAssertNil(try f.marker.read())
        XCTAssertFalse(f.device.setupRecoveryRequired || f.controller.setupRecoveryRequired)
        XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
    }

    func testMacReplacementRollbackFailureKeepsFenceAndAttemptsOtherRestores() async throws {
        let (f, replacement) = try replacementHarness()
        let oldAccount = f.setup.controller.configuration.credentialAccount
        let newAccount = replacement.controller.configuration.credentialAccount
        let previousNewToken = UUID().uuidString
        f.tokens.values[newAccount] = previousNewToken
        f.tokens.recoveryConfigurations[newAccount] = replacement.controller.configuration
        let oldLedger = try encodedLedger(f.ledger.state)
        f.tokens.rejectValue = try XCTUnwrap(f.tokens.values[oldAccount])
        f.routes.rejectValue = replacement.remote
        XCTAssertThrowsError(try StudioSetupTransaction.save(replacement, device: f.device, controller: f.controller,
            routeStore: f.routes, recordStore: f.records, allowNewMac: true)) {
            XCTAssertEqual($0 as? StudioSetupError, .recoveryRequired)
        }
        XCTAssertEqual(f.tokens.values[newAccount], previousNewToken)
        XCTAssertEqual(f.tokens.recoveryConfigurations[newAccount], replacement.controller.configuration)
        XCTAssertEqual(try encodedLedger(f.ledger.state), oldLedger)
        XCTAssertEqual(f.routes.value, f.setup.remote)
        XCTAssertEqual(f.endpoints.preference, false)
        XCTAssertNotNil(try f.marker.read())
        XCTAssertTrue(f.device.setupRecoveryRequired && f.controller.setupRecoveryRequired)
        let coldDevice = f.makeDevice(), coldController = f.makeController()
        coldDevice.enteredForeground(); await coldController.maintainConnection()
        XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
    }

    func testMacReplacementClearFailureRefencesBeforeRestoringOldPairing() throws {
        for deleteBeforeFailure in [false, true] {
            let marker = SetupTestRecovery()
            marker.failClear = !deleteBeforeFailure; marker.failClearAfterRemoval = deleteBeforeFailure
            let (f, replacement) = try replacementHarness(marker: marker)
            let oldConfiguration = f.controller.configuration
            let oldLedger = try encodedLedger(f.ledger.state)
            let oldTokens = f.tokens.values, oldRecovery = f.tokens.recoveryConfigurations
            let oldRecord = f.records.value
            var rollbackWrites = 0
            let checkFence = {
                if marker.clearCalls > 0 {
                    XCTAssertEqual(marker.beginCalls, 2)
                    XCTAssertNotNil(marker.marker)
                    rollbackWrites += 1
                }
            }
            f.tokens.onWrite = checkFence; f.ledger.onWrite = checkFence; f.codes.onWrite = checkFence
            f.endpoints.onWrite = checkFence; f.routes.onWrite = checkFence; f.records.onWrite = checkFence
            XCTAssertThrowsError(try StudioSetupTransaction.save(replacement, device: f.device, controller: f.controller,
                routeStore: f.routes, recordStore: f.records, allowNewMac: true)) {
                XCTAssertEqual($0 as? StudioSetupError, .recoveryRequired)
            }
            XCTAssertGreaterThan(rollbackWrites, 0)
            XCTAssertEqual(marker.beginCalls, 2); XCTAssertEqual(marker.clearCalls, 1)
            XCTAssertEqual(f.controller.configuration, oldConfiguration)
            XCTAssertTrue(f.controller.hasPairedConnection)
            XCTAssertEqual(try encodedLedger(f.ledger.state), oldLedger)
            XCTAssertEqual(f.tokens.values, oldTokens); XCTAssertEqual(f.tokens.recoveryConfigurations, oldRecovery)
            XCTAssertEqual(f.routes.value, f.setup.remote); XCTAssertEqual(f.records.value, oldRecord)
            XCTAssertEqual(f.endpoints.preference, false)
            XCTAssertNotNil(marker.marker)
            XCTAssertTrue(f.device.setupRecoveryRequired && f.controller.setupRecoveryRequired)
            XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
        }
    }

    func testMacReplacementFailedRefenceNeverStartsUnfencedRollback() throws {
        let marker = SetupTestRecovery()
        marker.failClearAfterRemoval = true; marker.failBeginAfterClear = true
        let (f, replacement) = try replacementHarness(marker: marker)
        let oldConfiguration = f.controller.configuration
        let oldHistory = f.ledger.state.ownerCheckedMotionHistory
        var rollbackWrites = 0
        let countAfterClear = { if marker.clearCalls > 0 { rollbackWrites += 1 } }
        f.tokens.onWrite = countAfterClear; f.ledger.onWrite = countAfterClear; f.codes.onWrite = countAfterClear
        f.endpoints.onWrite = countAfterClear; f.routes.onWrite = countAfterClear; f.records.onWrite = countAfterClear
        XCTAssertThrowsError(try StudioSetupTransaction.save(replacement, device: f.device, controller: f.controller,
            routeStore: f.routes, recordStore: f.records, allowNewMac: true)) {
            XCTAssertEqual($0 as? StudioSetupError, .recoveryRequired)
        }
        XCTAssertEqual(marker.beginCalls, 2); XCTAssertEqual(rollbackWrites, 0)
        XCTAssertNil(marker.marker, "A failed re-fence must not be reported as a durable fence")
        XCTAssertEqual(f.controller.configuration, oldConfiguration, "Incomplete finalization is never published")
        XCTAssertEqual(f.ledger.state.configuration, replacement.controller.configuration)
        XCTAssertNil(f.ledger.state.pairedControllerID); XCTAssertNil(f.ledger.state.pairedPrinterID)
        XCTAssertEqual(f.ledger.state.ownerCheckedMotionHistory, oldHistory)
        XCTAssertEqual(f.tokens.values[replacement.controller.configuration.credentialAccount], replacement.controller.token)
        XCTAssertNil(f.tokens.values[f.setup.controller.configuration.credentialAccount])
        XCTAssertEqual(f.routes.value, replacement.remote)
        XCTAssertEqual(f.records.value, try StudioConnectionRecoveryRecord(setup: replacement))
        XCTAssertEqual(f.endpoints.preference, true)
        XCTAssertTrue(f.device.setupRecoveryRequired && f.controller.setupRecoveryRequired)
        XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
    }

    func testConfirmedMacReplacementCommitsBeforePublishingAndKeepsHistory() throws {
        let (f, replacement) = try replacementHarness()
        let oldConfiguration = f.controller.configuration
        let oldAccount = f.setup.controller.configuration.credentialAccount
        let newAccount = replacement.controller.configuration.credentialAccount
        var expected = f.ledger.state
        XCTAssertEqual(expected.ownerCheckedMotionHistory?.count, 1)
        expected.configuration = replacement.controller.configuration; expected.reconnectAutomatically = true
        expected.pairedControllerID = nil; expected.pairedPrinterID = nil
        XCTAssertThrowsError(try StudioSetupTransaction.save(replacement, device: f.device, controller: f.controller,
            routeStore: f.routes, recordStore: f.records)) {
            XCTAssertEqual($0 as? StudioSetupError, .differentMac)
        }
        f.controller.automaticRouteChangeAllowed = { false }
        XCTAssertThrowsError(try StudioSetupTransaction.save(replacement, device: f.device, controller: f.controller,
            routeStore: f.routes, recordStore: f.records, allowNewMac: true)) {
            XCTAssertEqual($0 as? StudioSetupError, .busy)
        }
        f.controller.automaticRouteChangeAllowed = { true }
        var retired = 0
        let beforeWrite = {
            XCTAssertNotNil(try? f.marker.read())
            XCTAssertEqual(f.controller.configuration, oldConfiguration)
            XCTAssertTrue(f.controller.hasPairedConnection)
        }
        f.tokens.onWrite = beforeWrite; f.ledger.onWrite = beforeWrite; f.codes.onWrite = beforeWrite
        f.endpoints.onWrite = beforeWrite; f.routes.onWrite = beforeWrite; f.records.onWrite = beforeWrite
        f.tokens.onRemove = { account in
            XCTAssertEqual(account, oldAccount)
            XCTAssertEqual(f.tokens.values[newAccount], replacement.controller.token)
            XCTAssertEqual(f.ledger.state.configuration, replacement.controller.configuration)
            retired += 1
        }
        try StudioSetupTransaction.save(replacement, device: f.device, controller: f.controller,
            routeStore: f.routes, recordStore: f.records, allowNewMac: true)
        XCTAssertEqual(retired, 1)
        XCTAssertNil(f.tokens.values[oldAccount]); XCTAssertNil(f.tokens.recoveryConfigurations[oldAccount])
        XCTAssertEqual(f.tokens.values[newAccount], replacement.controller.token)
        XCTAssertEqual(f.tokens.recoveryConfigurations[newAccount], replacement.controller.configuration)
        XCTAssertEqual(try encodedLedger(f.ledger.state), try encodedLedger(expected))
        XCTAssertEqual(f.controller.ownerCheckedMotionHistory, try XCTUnwrap(expected.ownerCheckedMotionHistory))
        XCTAssertEqual(f.controller.configuration, replacement.controller.configuration)
        XCTAssertFalse(f.controller.hasPairedConnection)
        XCTAssertEqual(f.routes.value, replacement.remote)
        XCTAssertEqual(f.records.value, try StudioConnectionRecoveryRecord(setup: replacement))
        XCTAssertNil(try f.marker.read())
        XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
    }

    func testDurableMarkerPrecedesEveryWriteAndSuccessfulCommitKeepsHistory() throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        let previous = f.ledger.state
        var writes = 0
        let marker = f.marker
        let check = { XCTAssertNotNil(try? marker.read()); writes += 1 }
        f.codes.onWrite = check; f.endpoints.onWrite = check; f.tokens.onWrite = check; f.ledger.onWrite = check; f.routes.onWrite = check
        try StudioSetupTransaction.save(f.setup, device: f.device, controller: f.controller, routeStore: f.routes, recordStore: f.records)
        XCTAssertEqual(writes, 5)
        let record = try XCTUnwrap(f.records.read())
        try record.validate(route: f.setup.remote)
        XCTAssertEqual(record.controller.certificateDER, f.setup.controller.configuration.certificateDER)
        XCTAssertEqual(try f.codes.savedEndpoint(serial: f.setup.printer.serial), f.setup.printer)
        XCTAssertEqual(try f.tokens.savedConfiguration(account: f.setup.controller.configuration.credentialAccount), f.setup.controller.configuration)
        XCTAssertNil(try marker.read())
        XCTAssertEqual(f.ledger.state.pairedControllerID, previous.pairedControllerID)
        XCTAssertEqual(f.ledger.state.pairedPrinterID, previous.pairedPrinterID)
        XCTAssertEqual(f.ledger.state.jobDatesPreserveMilliseconds, previous.jobDatesPreserveMilliseconds)
        XCTAssertEqual(f.ledger.state.motionJobDatesPreserveMilliseconds, previous.motionJobDatesPreserveMilliseconds)
        XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
    }

    func testRollbackContinuesPastBothCredentialFailuresAndBlocksColdLaunch() async throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        f.routes.failSave = true
        f.codes.rejectValue = "old-printer-code"; f.tokens.rejectValue = "old-controller-token"
        XCTAssertThrowsError(try StudioSetupTransaction.save(f.setup, device: f.device, controller: f.controller, routeStore: f.routes, recordStore: f.records)) {
            XCTAssertEqual($0 as? StudioSetupError, .recoveryRequired)
        }
        XCTAssertEqual(f.endpoints.preference, false, "Endpoint preference restore still runs after Keychain restore fails")
        XCTAssertEqual(f.ledger.state.reconnectAutomatically, false, "Controller settings restore is independent of token restore")
        XCTAssertEqual(f.endpoints.value, f.setup.printer)
        XCTAssertNotNil(try f.marker.read()); XCTAssertNil(f.routes.value)
        XCTAssertTrue(f.device.setupRecoveryRequired && f.controller.setupRecoveryRequired)
        let coldDevice = f.makeDevice(), coldController = f.makeController()
        coldDevice.enteredForeground(); await coldController.maintainConnection()
        XCTAssertFalse(coldDevice.connect(name: "Synthetic", host: f.setup.printer.host, serial: f.setup.printer.serial, accessCode: f.setup.accessCode, remember: true))
        await coldController.connect(configuration: f.setup.controller.configuration, token: f.setup.controller.token, remember: true)
        XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
        XCTAssertEqual(f.ledger.state.pairedControllerID, f.originalControllerID)
        f.routes.failSave = false
        try StudioSetupTransaction.save(f.setup, device: coldDevice, controller: coldController, routeStore: f.routes, recordStore: f.records)
        XCTAssertNil(try f.marker.read())
        XCTAssertFalse(coldDevice.setupRecoveryRequired || coldController.setupRecoveryRequired)
        XCTAssertEqual(f.codes.values[f.setup.printer.serial], f.setup.accessCode)
        XCTAssertEqual(f.tokens.values[f.setup.controller.configuration.credentialAccount], f.setup.controller.token)
        XCTAssertEqual(f.ledger.state.pairedControllerID, f.originalControllerID)
    }

    func testCompleteRollbackRestoresDisconnectedPreferencesWithoutLeavingMarker() throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        f.routes.failSave = true
        XCTAssertThrowsError(try StudioSetupTransaction.save(f.setup, device: f.device, controller: f.controller, routeStore: f.routes, recordStore: f.records)) {
            XCTAssertEqual($0 as? StudioSetupError, .saveFailed)
        }
        XCTAssertNil(try f.marker.read())
        XCTAssertEqual(f.codes.values[f.setup.printer.serial], "old-printer-code")
        XCTAssertEqual(f.tokens.values[f.setup.controller.configuration.credentialAccount], "old-controller-token")
        XCTAssertEqual(f.endpoints.preference, false); XCTAssertEqual(f.ledger.state.reconnectAutomatically, false)
        XCTAssertFalse(f.device.setupRecoveryRequired || f.controller.setupRecoveryRequired)
        XCTAssertEqual(f.ledger.state.pairedControllerID, f.originalControllerID)
    }

    func testPendingSetupOnlyRecoversSameTargetAfterExplicitImportedConnect() async throws {
        let setup = try decode(fixture()), marker = StudioSetupMemoryRecovery()
        try marker.begin(StudioSetupRecoveryTarget(setup))
        let f = try SetupRecoveryHarness(setup: setup, marker: marker)
        f.device.enteredForeground(); await f.controller.maintainConnection()
        XCTAssertEqual(f.endpoints.preference, false); XCTAssertEqual(f.ledger.state.reconnectAutomatically, false)
        XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
        var changed = try fixture(), remote = changed["remote"] as! [String: Any]
        remote["proxy_host"] = "different.example.com"; changed["remote"] = remote
        XCTAssertThrowsError(try StudioSetupTransaction.save(decode(changed), device: f.device, controller: f.controller, routeStore: f.routes, recordStore: f.records)) {
            XCTAssertEqual($0 as? StudioSetupError, .differentRecoveryTarget)
        }
        XCTAssertEqual(f.endpoints.preference, false); XCTAssertEqual(f.ledger.state.reconnectAutomatically, false)
        XCTAssertNotNil(try marker.read())
        // This is the same transaction called only by the reviewed file's
        // explicit Connect button. Saving itself still opens no transport.
        try StudioSetupTransaction.save(setup, device: f.device, controller: f.controller, routeStore: f.routes, recordStore: f.records)
        XCTAssertNil(try marker.read()); XCTAssertFalse(f.device.setupRecoveryRequired || f.controller.setupRecoveryRequired)
        XCTAssertEqual(f.endpoints.preference, true); XCTAssertEqual(f.ledger.state.reconnectAutomatically, true)
        XCTAssertEqual(f.ledger.state.pairedControllerID, f.originalControllerID)
        XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
    }

    func testRouteRemovalPreservesDisconnectAndLaterDisconnectWinsResumeLease() async throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        var removals = 0
        let stopped = try StudioConnectionSettingsActions.changeRoute(device: f.device, controller: f.controller) { removals += 1 }
        await StudioConnectionSettingsActions.resume(stopped, device: f.device, controller: f.controller)
        f.device.enteredForeground(); await f.controller.maintainConnection()
        XCTAssertEqual(removals, 1); XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
        XCTAssertEqual(f.endpoints.preference, false); XCTAssertEqual(f.ledger.state.reconnectAutomatically, false)
        XCTAssertTrue(f.device.connect(name: "Synthetic", host: f.setup.printer.host, serial: f.setup.printer.serial, accessCode: f.setup.accessCode, remember: true))
        let transport = try XCTUnwrap(f.transports.last)
        transport.emit(.subscribed); transport.emit(.message(Self.setupReport))
        await drainSetupCallbacks()
        let active = try StudioConnectionSettingsActions.changeRoute(device: f.device, controller: f.controller) { removals += 1 }
        XCTAssertNotNil(active.device); XCTAssertNil(active.controller)
        f.device.disconnect(); f.controller.disconnect()
        await StudioConnectionSettingsActions.resume(active, device: f.device, controller: f.controller)
        XCTAssertEqual(f.transports.count, 1, "A newer Disconnect invalidates the saved resume generation")
        XCTAssertEqual(f.controllerConnections, 0)
        XCTAssertEqual(f.endpoints.preference, false); XCTAssertEqual(f.ledger.state.reconnectAutomatically, false)
    }

    func testConnectionCheckRestoresSavedTransportsWhileSetupEditsAreBlocked() async throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        StudioPrinterConnectionAction.disconnect(device: f.device, controller: f.controller)
        f.controller.automaticRouteChangeAllowed = { false }
        XCTAssertFalse(StudioSetupTransaction.isIdle(device: f.device, controller: f.controller))
        let outcome = try await StudioConnectionSettingsActions.check(device: f.device, controller: f.controller)
        XCTAssertEqual(outcome, .started)
        XCTAssertEqual(f.controllerConnections, 1)
        XCTAssertEqual(f.transports.count, 1)
        XCTAssertEqual(f.device.endpoint?.serial, f.setup.printer.serial)
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        f.device.disconnect()
        f.controller.disconnect()
    }

    func testConnectionCheckKeepsStalePendingCommandOnItsOriginalSession() async throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        XCTAssertTrue(f.device.reconnectSavedConnection())
        let transport = try XCTUnwrap(f.transports.last)
        transport.emit(.subscribed); transport.emit(.message(Self.setupReport)); await drainSetupCallbacks()
        let query = Task {
            let response = try await f.device.sendPrinterCommand(["command": "get_auto_nozzle_mapping"], timeout: 5)
            return response["result"] as? String
        }
        for _ in 0..<1000 where transport.commands.isEmpty { await Task.yield() }
        let sent = try XCTUnwrap(transport.commands.first)
        f.uptime += 31; f.device.checkFreshness()
        XCTAssertEqual(f.device.phase, .stale)
        let disconnected = transport.disconnects
        let outcome = try await StudioConnectionSettingsActions.check(device: f.device, controller: f.controller)
        XCTAssertEqual(outcome, .needsAttention)
        XCTAssertEqual(transport.disconnects, disconnected)
        XCTAssertEqual(f.transports.count, 1)
        let envelope = try XCTUnwrap(try JSONSerialization.jsonObject(with: sent) as? [String: Any])
        let request = try XCTUnwrap(envelope["print"] as? [String: Any])
        transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": ["command": "get_auto_nozzle_mapping",
            "sequence_id": request["sequence_id"]!, "result": "success", "mapping": [16]]])))
        let response = try await query.value
        XCTAssertEqual(response, "success"); XCTAssertEqual(transport.commands.count, 1)
        f.device.disconnect()
    }

    func testMarkerPublicationFailurePreventsWritesAndClearFailureRetainsRecovery() throws {
        for failBegin in [true, false] {
            let marker = SetupTestRecovery(); marker.failBegin = failBegin; marker.failClear = !failBegin
            let f = try SetupRecoveryHarness(setup: decode(fixture()), marker: marker)
            var writes = 0
            let count = { writes += 1 }
            f.codes.onWrite = count; f.endpoints.onWrite = count; f.tokens.onWrite = count; f.ledger.onWrite = count; f.routes.onWrite = count
            XCTAssertThrowsError(try StudioSetupTransaction.save(f.setup, device: f.device, controller: f.controller, routeStore: f.routes, recordStore: f.records)) {
                XCTAssertEqual($0 as? StudioSetupError, .recoveryRequired)
            }
            XCTAssertEqual(writes, failBegin ? 0 : 5)
            XCTAssertTrue(f.device.setupRecoveryRequired && f.controller.setupRecoveryRequired)
            XCTAssertEqual(f.ledger.state.pairedControllerID, f.originalControllerID)
            if !failBegin { XCTAssertNotNil(marker.marker) }
            marker.failBegin = false; marker.failClear = false
            try StudioSetupTransaction.save(f.setup, device: f.device, controller: f.controller, routeStore: f.routes, recordStore: f.records)
            XCTAssertNil(marker.marker)
            XCTAssertFalse(f.device.setupRecoveryRequired || f.controller.setupRecoveryRequired)
            XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
        }
    }

    func testFileMarkerIsPrivateCredentialFreeAndUnreadableStateDoesNotEraseIt() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SetupRecovery-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("private/incomplete.json"), setup = try decode(fixture())
        let marker = StudioSetupFileRecovery(url: file)
        XCTAssertNil(try marker.read()); XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "Old installs are not migrated by reading")
        try marker.begin(StudioSetupRecoveryTarget(setup))
        let raw = try Data(contentsOf: file), value = try XCTUnwrap(marker.read())
        XCTAssertEqual(try StudioSetupFileRecovery(url: file).read(), value)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        let text = String(decoding: raw, as: UTF8.self)
        for secret in [setup.accessCode, setup.controller.token, setup.remote.secret, setup.remote.username] { XCTAssertFalse(text.contains(secret)) }
        try Data("unreadable synthetic marker".utf8).write(to: file)
        let f = try SetupRecoveryHarness(setup: setup, marker: marker)
        XCTAssertTrue(f.device.setupRecoveryNeedsSupport && f.controller.setupRecoveryNeedsSupport)
        f.device.enteredForeground(); await f.controller.maintainConnection()
        XCTAssertThrowsError(try StudioSetupTransaction.save(setup, device: f.device, controller: f.controller, routeStore: f.routes, recordStore: f.records)) {
            XCTAssertEqual($0 as? StudioSetupError, .recoveryUnreadable)
        }
        XCTAssertEqual(try Data(contentsOf: file), Data("unreadable synthetic marker".utf8))
        XCTAssertEqual(f.endpoints.preference, false); XCTAssertEqual(f.ledger.state.pairedControllerID, f.originalControllerID)
        XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0)
    }

    func testElectiveReconnectAndEditorKeepStalePendingReply() async throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        XCTAssertTrue(f.device.connect(name: "Synthetic", host: f.setup.printer.host, serial: f.setup.printer.serial,
                                       accessCode: f.setup.accessCode, remember: true))
        let transport = try XCTUnwrap(f.transports.last)
        transport.emit(.subscribed); transport.emit(.message(Self.setupReport)); await drainSetupCallbacks()
        let query = Task {
            let response = try await f.device.sendPrinterCommand(["command": "get_auto_nozzle_mapping"], timeout: 5)
            return response["result"] as? String
        }
        for _ in 0..<1000 where transport.commands.isEmpty { await Task.yield() }
        let sent = try XCTUnwrap(transport.commands.first)
        f.uptime += 31; f.device.checkFreshness()
        XCTAssertTrue(f.device.savedReconnectWouldReplaceSession)
        let disconnects = transport.disconnects
        let result = await StudioPrinterConnectionAction.reconnect(device: f.device, controller: f.controller)
        XCTAssertEqual(result, .needsAttention)
        XCTAssertFalse(f.device.reconnectSavedConnection(), "Sync and direct Print callers share the store fence")
        XCTAssertFalse(StudioPrinterConnectionAction.connectEditedPrinter(device: f.device, controller: f.controller,
            name: "Edited", host: "192.168.1.99", serial: f.setup.printer.serial, accessCode: f.setup.accessCode, remember: true))
        XCTAssertEqual(f.device.message, StudioSetupError.busy.localizedDescription)
        XCTAssertEqual(f.device.endpoint?.host, f.setup.printer.host)
        XCTAssertEqual(transport.disconnects, disconnects); XCTAssertEqual(f.transports.count, 1)
        XCTAssertEqual(f.controllerConnections, 1, "A lost Mac transport can reconnect independently of the retained printer reply")
        let envelope = try XCTUnwrap(try JSONSerialization.jsonObject(with: sent) as? [String: Any])
        let request = try XCTUnwrap(envelope["print"] as? [String: Any])
        transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": ["command": "get_auto_nozzle_mapping",
            "sequence_id": request["sequence_id"]!, "result": "success", "mapping": [16]]])))
        let response = try await query.value
        XCTAssertEqual(response, "success"); XCTAssertEqual(transport.commands.count, 1)
        f.device.disconnect()
    }

    func testStaleIdleSessionWaitsForGlobalWorkThenReconnectsOnce() async throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        XCTAssertTrue(f.device.reconnectSavedConnection())
        let transport = try XCTUnwrap(f.transports.last)
        transport.emit(.subscribed); transport.emit(.message(Self.setupReport)); await drainSetupCallbacks()
        f.uptime += 31; f.device.checkFreshness()
        let disconnects = transport.disconnects
        f.device.automaticRouteChangeAllowed = { false }
        XCTAssertFalse(f.device.reconnectSavedConnection())
        XCTAssertEqual(f.device.phase, .stale); XCTAssertEqual(transport.disconnects, disconnects)
        f.device.automaticRouteChangeAllowed = { true }
        XCTAssertTrue(f.device.reconnectSavedConnection())
        XCTAssertEqual(f.transports.count, 2); XCTAssertEqual(transport.disconnects, disconnects + 1)
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        f.device.disconnect()
    }

    func testEditedPrinterConnectionChecksBothGlobalFencesBeforeInitialOrActiveSession() async throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        func connect(_ host: String) -> Bool {
            StudioPrinterConnectionAction.connectEditedPrinter(device: f.device, controller: f.controller,
                name: "Synthetic", host: host, serial: f.setup.printer.serial, accessCode: f.setup.accessCode, remember: true)
        }
        f.controller.automaticRouteChangeAllowed = { false }
        XCTAssertFalse(connect(f.setup.printer.host)); XCTAssertTrue(f.transports.isEmpty)
        f.controller.automaticRouteChangeAllowed = { true }; f.device.automaticRouteChangeAllowed = { false }
        XCTAssertFalse(connect(f.setup.printer.host)); XCTAssertTrue(f.transports.isEmpty)
        f.device.automaticRouteChangeAllowed = { true }
        XCTAssertTrue(connect(f.setup.printer.host)); XCTAssertEqual(f.transports.count, 1)
        let transport = try XCTUnwrap(f.transports.last)
        transport.emit(.subscribed); transport.emit(.message(Self.setupReport)); await drainSetupCallbacks()
        let disconnects = transport.disconnects
        f.controller.automaticRouteChangeAllowed = { false }
        XCTAssertFalse(connect("192.168.1.99"))
        XCTAssertEqual(f.device.endpoint?.host, f.setup.printer.host); XCTAssertEqual(transport.disconnects, disconnects)
        f.device.disconnect()
    }

    func testConnectionPageShowsOneStatusFromTheSameSourceAsDevice() {
        typealias A = StudioPrinterConnectionAction
        let connected = A.presentation(A.State(devicePhase: .connected, monitoringFresh: true))
        var shown = StudioConnectionPresentation.headline(blocked: false, connection: connected)
        XCTAssertEqual(shown.title, "Connected"); XCTAssertTrue(shown.good)
        // A setup that was not fully saved is never shown as connected, whatever the transport says.
        shown = StudioConnectionPresentation.headline(blocked: true, connection: connected)
        XCTAssertEqual(shown.title, "Not connected"); XCTAssertFalse(shown.good)
        shown = StudioConnectionPresentation.headline(blocked: false, connection: A.presentation(A.State(devicePhase: .reconnecting)))
        XCTAssertEqual(shown.title, "Connecting…"); XCTAssertFalse(shown.good)
        for phase in [StudioDeviceStore.Phase.disconnected, .failed, .suspended] {
            shown = StudioConnectionPresentation.headline(blocked: false, connection: A.presentation(A.State(devicePhase: phase)))
            XCTAssertEqual(shown.title, "Not connected", "\(phase)"); XCTAssertFalse(shown.good)
        }
        // The Mac answers but the iPad's own line to the printer has stopped: not a clean yes.
        let iffy = A.presentation(A.State(devicePhase: .failed, macTransportFresh: true, macStatusFresh: true))
        shown = StudioConnectionPresentation.headline(blocked: false, connection: iffy)
        XCTAssertEqual(shown.title, "Needs attention"); XCTAssertFalse(shown.good)
    }

    func testConnectionPageSaysWhatIsWrongOnlyWhenSomethingIs() {
        typealias A = StudioPrinterConnectionAction
        typealias P = StudioConnectionPresentation
        let connected = A.presentation(A.State(devicePhase: .connected, monitoringFresh: true))
        XCTAssertNil(P.reason(blocked: false, connection: connected, printerMessage: "old", macMessage: "old"))
        let connecting = A.presentation(A.State(devicePhase: .reconnecting))
        XCTAssertNil(P.reason(blocked: false, connection: connecting, printerMessage: "old", macMessage: nil))
        let iffy = A.presentation(A.State(devicePhase: .failed, macTransportFresh: true, macStatusFresh: true))
        XCTAssertEqual(P.reason(blocked: false, connection: iffy, printerMessage: "Printer said no", macMessage: "Mac"), "Printer said no")
        XCTAssertEqual(P.reason(blocked: false, connection: iffy, printerMessage: nil, macMessage: nil),
                       "Studio lost its line to the printer. Tap Connect to try again.")
        var other = A.State(devicePhase: .connected, monitoringFresh: true); other.mismatched = true
        XCTAssertEqual(P.reason(blocked: false, connection: A.presentation(other), printerMessage: "x", macMessage: nil),
                       "Your computer is set up for a different printer. Pair your computer again to switch it.")
        let off = A.presentation(A.State(devicePhase: .failed))
        XCTAssertEqual(P.reason(blocked: false, connection: off, printerMessage: "Wrong access code", macMessage: nil), "Wrong access code")
        XCTAssertNil(P.reason(blocked: false, connection: off, printerMessage: nil, macMessage: nil))
        XCTAssertNil(P.reason(blocked: true, connection: iffy, printerMessage: "x", macMessage: nil), "An unfinished setup says its own piece")
    }

    func testPairingStepsShowUntilASetupIsSaved() {
        XCTAssertTrue(StudioConnectionPresentation.showsPairingSteps(hasRoute: false, needsSupport: false))
        XCTAssertFalse(StudioConnectionPresentation.showsPairingSteps(hasRoute: true, needsSupport: false))
        // A recovery record that cannot be read needs support, not another pairing.
        XCTAssertFalse(StudioConnectionPresentation.showsPairingSteps(hasRoute: false, needsSupport: true))
        XCTAssertFalse(StudioConnectionPresentation.canPair(needsSupport: true))
    }

    func testResetDescribesPendingTransferWithoutClearingPairing() async throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        f.device.connectionResetWork = { .files }
        f.device.automaticRouteChangeAllowed = { false }
        do {
            try await StudioConnectionReset.performAfterClosingCamera(device: f.device, controller: f.controller,
                routes: f.routes, records: f.records)
            XCTFail("An unresolved transfer must prevent Reset")
        } catch StudioSetupError.busy {}
        XCTAssertEqual(StudioConnectionReset.busyMessage(device: f.device, controller: f.controller),
                       "Check the earlier transfer in printer storage before resetting.")
        XCTAssertNotNil(f.device.endpoint)
        XCTAssertNotNil(f.controller.configuration)
        XCTAssertTrue(f.transports.isEmpty)
        XCTAssertEqual(f.controllerConnections, 0)
    }

    func testResetAndNewPairingPreserveUnresolvedPrintHistory() async throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let journal = root.appendingPathComponent("StudioLANPrint/jobs.json")
        try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let earlier = StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .uncertain, taskName: "Earlier print")
        try JSONEncoder().encode([earlier]).write(to: journal)
        let printer = StudioLANPrinter(storageRoot: root)
        let storage = StudioStorageStore(downloadsRoot: root.appendingPathComponent("storage"))
        StudioAutomaticConnectionRouting.installIdlePredicate(device: f.device, controller: f.controller,
                                                               lanPrinter: printer, storage: storage)
        let saved = try Data(contentsOf: journal)
        XCTAssertFalse(StudioSetupTransaction.isIdle(device: f.device, controller: f.controller))
        try await StudioConnectionReset.performAfterClosingCamera(device: f.device, controller: f.controller,
                                                                 routes: f.routes, records: f.records)
        XCTAssertNil(f.device.endpoint)
        XCTAssertNil(f.controller.configuration)
        try StudioSetupTransaction.save(f.setup, device: f.device, controller: f.controller, routeStore: f.routes, recordStore: f.records)
        XCTAssertEqual(f.device.endpoint?.serial, f.setup.printer.serial)
        XCTAssertEqual(printer.blockingJob?.id, earlier.id)
        XCTAssertEqual(try Data(contentsOf: journal), saved)
        XCTAssertTrue(f.transports.isEmpty)
        XCTAssertEqual(f.controllerConnections, 0)
    }

    func testResetForgetsPrinterMacAndRouteAndKeepsHistory() throws {
        let f = try SetupRecoveryHarness(setup: decode(fixture()))
        try StudioSetupTransaction.save(f.setup, device: f.device, controller: f.controller, routeStore: f.routes, recordStore: f.records)
        XCTAssertNotNil(f.device.endpoint); XCTAssertNotNil(f.controller.configuration)
        XCTAssertNotNil(try f.routes.read()); XCTAssertNotNil(try f.records.read())
        XCTAssertTrue(StudioConnectionReset.isOffered(device: f.device, controller: f.controller))
        let history = (f.ledger.state.jobDatesPreserveMilliseconds, f.ledger.state.motionJobDatesPreserveMilliseconds)
        try StudioConnectionReset.perform(device: f.device, controller: f.controller, routes: f.routes, records: f.records)
        XCTAssertNil(f.device.endpoint); XCTAssertNil(f.controller.configuration)
        XCTAssertNil(try f.routes.read()); XCTAssertNil(try f.records.read()); XCTAssertNil(try f.marker.read())
        XCTAssertNil(f.codes.values[f.setup.printer.serial])
        XCTAssertNil(f.tokens.values[f.setup.controller.configuration.credentialAccount])
        XCTAssertNil(f.ledger.state.configuration); XCTAssertNil(f.ledger.state.pairedControllerID); XCTAssertNil(f.ledger.state.pairedPrinterID)
        XCTAssertEqual(f.ledger.state.jobDatesPreserveMilliseconds, history.0)
        XCTAssertEqual(f.ledger.state.motionJobDatesPreserveMilliseconds, history.1)
        XCTAssertFalse(StudioConnectionReset.isOffered(device: f.device, controller: f.controller))
        XCTAssertTrue(f.transports.isEmpty); XCTAssertEqual(f.controllerConnections, 0, "A reset sends nothing")
        // A reset is repeatable, and a different printer and Mac can be set up afterwards.
        try StudioConnectionReset.perform(device: f.device, controller: f.controller, routes: f.routes, records: f.records)
        var other = try fixture()
        var printer = try XCTUnwrap(other["printer"] as? [String: Any]); printer["serial"] = "31BOTHER00002"; other["printer"] = printer
        var remote = try XCTUnwrap(other["remote"] as? [String: Any])
        remote["printer_serial_sha256"] = StudioControllerConfiguration.sha256(Data("31BOTHER00002".utf8)); other["remote"] = remote
        try StudioSetupTransaction.save(decode(other), device: f.device, controller: f.controller, routeStore: f.routes, recordStore: f.records)
        XCTAssertEqual(f.device.endpoint?.serial, "31BOTHER00002")
    }

    func testResetLiftsAPausedSetupButNotAnUnreadableOne() throws {
        let marker = StudioSetupMemoryRecovery()
        let setup = try decode(fixture())
        try marker.begin(StudioSetupRecoveryTarget(setup))
        let f = try SetupRecoveryHarness(setup: setup, marker: marker)
        XCTAssertTrue(f.device.setupRecoveryRequired && f.controller.setupRecoveryRequired)
        try StudioConnectionReset.perform(device: f.device, controller: f.controller, routes: f.routes, records: f.records)
        XCTAssertFalse(f.device.setupRecoveryRequired); XCTAssertFalse(f.controller.setupRecoveryRequired)
        XCTAssertNil(try marker.read()); XCTAssertNil(f.device.endpoint); XCTAssertNil(f.controller.configuration)

        let g = try SetupRecoveryHarness(setup: setup)
        g.device.quarantineIncompleteSetup(unreadable: true); g.controller.quarantineIncompleteSetup(unreadable: true)
        XCTAssertThrowsError(try StudioConnectionReset.perform(device: g.device, controller: g.controller, routes: g.routes, records: g.records)) {
            XCTAssertEqual($0 as? StudioSetupError, .recoveryUnreadable)
        }
        XCTAssertNotNil(g.device.endpoint); XCTAssertNotNil(g.controller.configuration)
    }

    func testConnectionPageOpensOnTheTabThatWasUsed() {
        XCTAssertEqual(StudioConnectionPage.Tab.initial(hasPrinter: false, hasMac: false), .automatic)
        XCTAssertEqual(StudioConnectionPage.Tab.initial(hasPrinter: true, hasMac: true), .automatic)
        XCTAssertEqual(StudioConnectionPage.Tab.initial(hasPrinter: false, hasMac: true), .automatic)
        // A printer entered by hand, with no Mac paired, opens on its own fields.
        XCTAssertEqual(StudioConnectionPage.Tab.initial(hasPrinter: true, hasMac: false), .manual)
    }

    private static var setupReport: Data { Data("{\"print\":{\"command\":\"push_status\",\"msg\":0,\"printer_type\":\"O1C2\",\"gcode_state\":\"IDLE\"}}".utf8) }
    private func drainSetupCallbacks() async { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
}

@MainActor private final class SetupRecoveryHarness {
    let setup: StudioSetupBundle
    let marker: any StudioSetupRecoveryPersistence
    let originalControllerID = UUID()
    let codes = SetupTestPrinterCredentials(), endpoints = SetupTestEndpoints()
    let tokens = SetupTestControllerCredentials(), ledger = SetupTestLedger(), routes = SetupTestRoutes()
    let records = SetupTestRecords()
    var transports: [SetupTestTransport] = [], controllerConnections = 0
    var uptime: TimeInterval = 100
    lazy var device = makeDevice()
    lazy var controller = makeController()
    init(setup: StudioSetupBundle, marker: (any StudioSetupRecoveryPersistence)? = nil) throws {
        self.setup = setup; self.marker = marker ?? StudioSetupMemoryRecovery()
        codes.values[setup.printer.serial] = "old-printer-code"
        endpoints.value = setup.printer; endpoints.preference = false
        tokens.values[setup.controller.configuration.credentialAccount] = "old-controller-token"
        ledger.state.configuration = setup.controller.configuration; ledger.state.reconnectAutomatically = false
        ledger.state.pairedControllerID = originalControllerID; ledger.state.pairedPrinterID = "synthetic-printer"
        ledger.state.jobDatesPreserveMilliseconds = true; ledger.state.motionJobDatesPreserveMilliseconds = true
    }
    func makeDevice() -> StudioDeviceStore {
        let value = StudioDeviceStore(credentials: codes, endpoints: endpoints, makeTransport: { [unowned self] in
            let t = SetupTestTransport(); transports.append(t); return t
        }, uptime: { [unowned self] in uptime }, setupRecovery: marker, modelHistory: .fixture(session: UUID()))
        value.automaticRouteChangeAllowed = { true }; return value
    }
    func makeController() -> StudioControllerStore {
        let value = StudioControllerStore(credentials: tokens, persistence: ledger, makeClient: { [unowned self] _, _ in
            controllerConnections += 1; throw StudioControllerError.unavailable
        }, setupRecovery: marker)
        value.automaticRouteChangeAllowed = { true }; return value
    }
}
@MainActor private final class SetupTestPrinterCredentials: StudioPrinterCredentialStore {
    var values: [String: String] = [:], rejectValue: String?
    var recoveryEndpoints: [String: StudioPrinterEndpoint] = [:]
    var onWrite: () -> Void = {}
    func savedEndpoint(serial: String) throws -> StudioPrinterEndpoint? { recoveryEndpoints[serial] }
    func saveEndpoint(_ endpoint: StudioPrinterEndpoint?, serial: String) throws { recoveryEndpoints[serial] = endpoint }
    func read(serial: String) throws -> String? { values[serial] }
    func save(_ code: String, serial: String) throws { onWrite(); if code == rejectValue { throw StudioSetupError.saveFailed }; values[serial] = code }
    func remove(serial: String) throws { onWrite(); values.removeValue(forKey: serial); recoveryEndpoints.removeValue(forKey: serial) }
}
@MainActor private final class SetupTestEndpoints: StudioPrinterEndpointStore {
    var value: StudioPrinterEndpoint?, preference: Bool?
    var onWrite: () -> Void = {}
    func read() throws -> StudioPrinterEndpoint? { value }
    func save(_ endpoint: StudioPrinterEndpoint) throws { onWrite(); value = endpoint }
    func saveSetup(_ endpoint: StudioPrinterEndpoint, reconnect: Bool?) throws { onWrite(); value = endpoint; preference = reconnect }
    func remove() throws { onWrite(); value = nil; preference = nil }
    func automaticReconnectPreference(serial: String) throws -> Bool? { preference }
    func setAutomaticReconnect(_ enabled: Bool, serial: String) throws { onWrite(); preference = enabled }
}
@MainActor private final class SetupTestControllerCredentials: StudioControllerCredentials {
    var values: [String: String] = [:], rejectValue: String?
    var recoveryConfigurations: [String: StudioControllerConfiguration] = [:]
    var onWrite: () -> Void = {}
    var onRemove: (String) -> Void = { _ in }
    var failReadAccount: String?, failRemoveOnceAccount: String?
    func savedConfiguration(account: String) throws -> StudioControllerConfiguration? { recoveryConfigurations[account] }
    func saveConfiguration(_ configuration: StudioControllerConfiguration?, account: String) throws { recoveryConfigurations[account] = configuration }
    func read(account: String) throws -> String? {
        if account == failReadAccount { throw StudioSetupError.saveFailed }
        return values[account]
    }
    func save(_ token: String, account: String) throws { onWrite(); if token == rejectValue { throw StudioSetupError.saveFailed }; values[account] = token }
    func remove(account: String) throws {
        onWrite(); onRemove(account)
        values.removeValue(forKey: account); recoveryConfigurations.removeValue(forKey: account)
        if account == failRemoveOnceAccount { failRemoveOnceAccount = nil; throw StudioSetupError.saveFailed }
    }
}
@MainActor private final class SetupTestLedger: StudioControllerPersistence {
    var state = StudioControllerSavedState()
    var onWrite: () -> Void = {}
    func read() throws -> StudioControllerSavedState { state }
    func save(_ value: StudioControllerSavedState) throws { onWrite(); state = value }
}
@MainActor private final class SetupTestRoutes: StudioSetupRoutePersistence {
    var value: StudioRemoteAccess?, failSave = false
    var rejectValue: StudioRemoteAccess?
    var onWrite: () -> Void = {}
    func read() throws -> StudioRemoteAccess? { value }
    func save(_ route: StudioRemoteAccess) throws {
        onWrite(); value = route
        if failSave || route == rejectValue { throw StudioSetupError.saveFailed }
    }
    func remove() throws { onWrite(); value = nil }
}
@MainActor private final class SetupTestRecords: StudioConnectionRecoveryPersistence {
    var value: StudioConnectionRecoveryRecord?
    var onWrite: () -> Void = {}
    func read() throws -> StudioConnectionRecoveryRecord? { value }
    func save(_ record: StudioConnectionRecoveryRecord) throws { onWrite(); value = record }
    func remove() throws { onWrite(); value = nil }
}
private final class SetupTestTransport: StudioLANTransport, @unchecked Sendable {
    var event: (@Sendable (StudioLANEvent) -> Void)?
    var commands: [Data] = [], disconnects = 0
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { self.event = event; event(.connecting) }
    func disconnect() { disconnects += 1 }
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { commands.append(json); completion(true) }
    func emit(_ value: StudioLANEvent) { event?(value) }
}

@MainActor private final class SetupTestRecovery: StudioSetupRecoveryPersistence {
    var marker: StudioSetupRecoveryMarker?
    var failBegin = false, failClear = false
    var failClearAfterRemoval = false, failBeginAfterClear = false
    var beginCalls = 0, clearCalls = 0
    func read() throws -> StudioSetupRecoveryMarker? { marker }
    func begin(_ target: StudioSetupRecoveryTarget) throws {
        beginCalls += 1
        if failBegin || (failBeginAfterClear && clearCalls > 0) { throw StudioSetupError.recoveryRequired }
        if let marker { guard marker.target == target else { throw StudioSetupError.differentRecoveryTarget } }
        else { marker = .init(target: target) }
    }
    func clear() throws {
        clearCalls += 1
        if failClear { throw StudioSetupError.recoveryRequired }
        marker = nil
        if failClearAfterRemoval { throw StudioSetupError.recoveryRequired }
    }
}
