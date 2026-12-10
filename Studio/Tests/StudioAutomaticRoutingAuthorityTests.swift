import Foundation
import XCTest
@testable import Studio

@MainActor final class StudioAutomaticRoutingAuthorityTests: XCTestCase {
    func testEverySharedBusyConditionDeniesRouteChange() {
        let idle = StudioAutomaticConnectionRouting.IdleState(deviceCanYield: true, controllerCanYield: true)
        XCTAssertTrue(idle.allowsRouteChange)
        XCTAssertFalse(StudioAutomaticConnectionRouting.IdleState().allowsRouteChange, "Unknown/uninitialized proof remains denied")
        var missingDevice = idle; missingDevice.deviceCanYield = false
        var missingController = idle; missingController.controllerCanYield = false
        XCTAssertFalse(missingDevice.allowsRouteChange); XCTAssertFalse(missingController.allowsRouteChange)
        let blockers: [(String, WritableKeyPath<StudioAutomaticConnectionRouting.IdleState, Bool>)] = [
            ("sendInFlight", \.sendInFlight),
            ("lanSending", \.lanSending),
            ("lanWatching", \.lanWatching),
            ("lanBlocked", \.lanBlocked),
            ("fileSending", \.fileSending),
            ("fileChecking", \.fileChecking),
            ("fileBlocked", \.fileBlocked),
            ("storageBusy", \.storageBusy),
            ("storagePrintBlocked", \.storagePrintBlocked),
            ("controllerPrintBlocked", \.controllerPrintBlocked),
            ("controllerStorageRunning", \.controllerStorageRunning),
            ("controllerStorageBlocked", \.controllerStorageBlocked)
        ]
        for (name, keyPath) in blockers {
            var state = idle; state[keyPath: keyPath] = true
            XCTAssertFalse(state.allowsRouteChange, name + " must retain its safety veto")
            XCTAssertNotNil(state.resetWork, name + " should explain what blocks Reset")
        }
    }

    func testReviewBeforePrintingHasNoActiveJobToWaitForDuringReset() {
        var report = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil,
            blocking_state: nil, active: nil, admission_blocker: .init(code: "printer_action_unresolved", motion_review: nil))
        XCTAssertTrue(report.blocks)
        XCTAssertTrue(report.onlyNeedsPreprintReview)
        report.admission_blocker = .init(code: "print_job_in_progress", motion_review: nil)
        XCTAssertFalse(report.onlyNeedsPreprintReview)
        XCTAssertFalse(StudioControllerLanPrintStatus.unreadableSection.onlyNeedsPreprintReview)
        var state = StudioAutomaticConnectionRouting.IdleState(deviceCanYield: true, controllerCanYield: true, pendingPrintReview: true)
        XCTAssertTrue(state.allowsPairing)
        XCTAssertFalse(state.allowsRouteChange)
        state.sendInFlight = true
        XCTAssertFalse(state.allowsPairing)
    }

    func testInstalledFixtureProofReachesLocalValidationWithoutTransportOrCommands() throws {
        let f = try Fixture()
        XCTAssertFalse(f.device.automaticRouteChangeAllowed()); XCTAssertFalse(f.controller.automaticRouteChangeAllowed())
        StudioAutomaticConnectionRouting.installIdlePredicate(device: f.device, controller: f.controller, lanPrinter: f.printer, storage: f.storage)
        XCTAssertTrue(StudioSetupTransaction.isIdle(device: f.device, controller: f.controller))
        XCTAssertFalse(StudioPrinterConnectionAction.connectEditedPrinter(device: f.device, controller: f.controller,
            name: "Synthetic", host: "203.0.113.12", serial: "UITESTPRINTER01", accessCode: "NOTREAL1", remember: false))
        XCTAssertEqual(f.device.message, "Enter the printer's private or link-local IP address from its network settings.")
        XCTAssertNil(f.device.endpoint); XCTAssertEqual(f.transportConstructions, 0)
        XCTAssertEqual(f.transport.commands, 0); XCTAssertEqual(f.controllerConstructions, 0)
    }

    func testConnectingDeviceStillBlocksSetupWithInstalledProof() throws {
        let f = try Fixture()
        StudioAutomaticConnectionRouting.installIdlePredicate(device: f.device, controller: f.controller, lanPrinter: f.printer, storage: f.storage)
        XCTAssertFalse(f.device.connect(name: "Synthetic", host: "192.0.2.12", serial: "UITESTPRINTER01", accessCode: "NOTREAL1", remember: false))
        // A valid private endpoint reaches only the fake transport; no real network exists.
        XCTAssertTrue(f.device.connect(name: "Synthetic", host: "192.168.50.12", serial: "UITESTPRINTER01", accessCode: "NOTREAL1", remember: false))
        XCTAssertTrue(f.device.isBusy)
        XCTAssertFalse(StudioSetupTransaction.isIdle(device: f.device, controller: f.controller))
        XCTAssertFalse(StudioPrinterConnectionAction.connectEditedPrinter(device: f.device, controller: f.controller,
            name: "Other", host: "192.168.50.13", serial: "UITESTPRINTER02", accessCode: "NOTREAL2", remember: false))
        XCTAssertEqual(f.transportConstructions, 1); XCTAssertEqual(f.transport.commands, 0)
        XCTAssertEqual(f.controllerConstructions, 0)
        f.device.disconnect()
    }

    func testPhoneCompositionProofCoversEveryMemberAndRevokesRemovedStores() throws {
        let first = try Fixture(), other = try Fixture()
        let owner = StudioPhoneConnectionAuthority(lanPrinter: first.printer, storage: first.storage)
        XCTAssertFalse(StudioSetupTransaction.isIdle(device: first.device, controller: first.controller))
        XCTAssertFalse(StudioSetupTransaction.isIdle(device: other.device, controller: other.controller))
        owner.bind([(first.device, first.controller), (other.device, other.controller)])
        XCTAssertTrue(StudioSetupTransaction.isIdle(device: first.device, controller: first.controller))
        XCTAssertTrue(StudioSetupTransaction.isIdle(device: other.device, controller: other.controller))
        XCTAssertTrue(first.device.fastPhoneRecoveryIsActive())
        XCTAssertTrue(other.device.fastPhoneRecoveryIsActive())
        owner.bind([(other.device, other.controller)])
        XCTAssertFalse(first.device.fastPhoneRecoveryIsActive())
        XCTAssertFalse(first.device.automaticRouteChangeAllowed())
        XCTAssertFalse(first.controller.automaticRouteChangeAllowed())
        XCTAssertTrue(StudioSetupTransaction.isIdle(device: other.device, controller: other.controller))
        owner.stop()
        XCTAssertFalse(other.device.fastPhoneRecoveryIsActive())
        XCTAssertFalse(StudioSetupTransaction.isIdle(device: other.device, controller: other.controller))
        XCTAssertEqual(first.transportConstructions + other.transportConstructions, 0)
        XCTAssertEqual(first.controllerConstructions + other.controllerConstructions, 0)
    }

    func testRetiredPhoneOwnerCannotRevokeNewOwnerWithSharedController() throws {
        let first = try Fixture(), other = try Fixture()
        let old = StudioPhoneConnectionAuthority(lanPrinter: first.printer, storage: first.storage)
        let current = StudioPhoneConnectionAuthority(lanPrinter: other.printer, storage: other.storage)
        old.bind([(first.device, first.controller)])
        current.bind([(other.device, first.controller)])
        old.stop()
        XCTAssertFalse(first.device.automaticRouteChangeAllowed())
        XCTAssertTrue(StudioSetupTransaction.isIdle(device: other.device, controller: first.controller))
        current.stop()
        XCTAssertFalse(other.device.automaticRouteChangeAllowed())
        XCTAssertFalse(first.controller.automaticRouteChangeAllowed())
    }

    func testPhoneCompositionRetainsActiveConnectionVeto() throws {
        let f = try Fixture()
        let owner = StudioPhoneConnectionAuthority(lanPrinter: f.printer, storage: f.storage)
        owner.bind([(f.device, f.controller)])
        defer { owner.stop() }
        XCTAssertFalse(f.device.connect(name: "Synthetic", host: "192.0.2.12", serial: "UITESTPRINTER01", accessCode: "NOTREAL1", remember: false))
        // A valid private endpoint reaches only the fake transport; no real network exists.
        XCTAssertTrue(f.device.connect(name: "Synthetic", host: "192.168.50.12", serial: "UITESTPRINTER01", accessCode: "NOTREAL1", remember: false))
        XCTAssertTrue(f.device.isBusy)
        XCTAssertFalse(StudioSetupTransaction.isIdle(device: f.device, controller: f.controller))
        XCTAssertFalse(StudioPrinterConnectionAction.connectEditedPrinter(device: f.device, controller: f.controller,
            name: "Other", host: "192.168.50.13", serial: "UITESTPRINTER02", accessCode: "NOTREAL2", remember: false))
        XCTAssertEqual(f.transportConstructions, 1); XCTAssertEqual(f.transport.commands, 0)
        XCTAssertEqual(f.controllerConstructions, 0)
        f.device.disconnect()
    }

    func testFixtureClientsRequireExplicitPinnedLoopbackProvisioning() {
        for host in ["127.0.0.1", "::1", "localhost"] {
            XCTAssertFalse(StudioFixtureConnectionPolicy.permitsController(host: host, explicitlyProvisioned: false))
            XCTAssertTrue(StudioFixtureConnectionPolicy.permitsController(host: host, explicitlyProvisioned: true))
        }
        let deniedHosts: [String?] = [nil, "192.168.50.1", "203.0.113.12", "localhost.example", "example.com"]
        for host in deniedHosts {
            XCTAssertFalse(StudioFixtureConnectionPolicy.permitsController(host: host, explicitlyProvisioned: true))
        }
    }

    func testDeniedFixtureRequestsNeverInvokeControllerClientFactory() throws {
        var clientFactoryInvocations = 0
        let before = clientFactoryInvocations
        for (host, provisioned) in [("192.168.50.1", true), ("localhost.example", true), ("127.0.0.1", false)] {
            XCTAssertThrowsError(try StudioFixtureConnectionPolicy.withProvisionedController(host: host, explicitlyProvisioned: provisioned) {
                clientFactoryInvocations += 1
                return 1
            })
        }
        XCTAssertEqual(before, 0); XCTAssertEqual(clientFactoryInvocations, 0)
        print("FIXTURE_CONTROLLER_FACTORY denied_before=\(before) denied_after=\(clientFactoryInvocations)")
        let value = try StudioFixtureConnectionPolicy.withProvisionedController(host: "127.0.0.1", explicitlyProvisioned: true) {
            clientFactoryInvocations += 1
            return 7 // Fake value, never a real client or network call.
        }
        XCTAssertEqual(value, 7); XCTAssertEqual(clientFactoryInvocations, 1)
    }

    @MainActor private final class Fixture {
        let root: URL
        let transport = DeniedTransport()
        var transportConstructions = 0, controllerConstructions = 0
        lazy var device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), makeTransport: { [unowned self] in
            transportConstructions += 1; return transport
        }, modelHistory: .fixture(session: UUID()))
        lazy var controller = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: StudioControllerMemoryPersistence(), makeClient: { [unowned self] _, _ in
            controllerConstructions += 1; throw StudioControllerError.unavailable
        })
        lazy var printer = StudioLANPrinter(storageRoot: root)
        lazy var storage = StudioStorageStore(downloadsRoot: root.appendingPathComponent("downloads"))
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioIdleAuthority-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
    }
}

private final class DeniedTransport: StudioLANTransport, @unchecked Sendable {
    var commands = 0
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { event(.connecting) }
    func disconnect() {}
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { commands += 1; completion(false) }
}
