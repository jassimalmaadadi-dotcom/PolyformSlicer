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

    func testIPadWithSecondarySelectedKeepsThePrimaryPairingGuardUsable() throws {
        let first = try Fixture()
        defer { try? FileManager.default.removeItem(at: first.root) }
        let id = UUID()
        let roster = StudioPrinterRosterMemory(.init(slots: [
            .init(id: id, name: "Second", host: "192.168.1.22", serial: "STUDIOTEST0002", reconnectAutomatically: false)
        ], picked: id))
        let fleet = StudioPrinterFleet(first: first.device, roster: roster) { endpoints, _ in
            StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                makeTransport: { DeniedTransport() }, modelHistory: .fixture(session: UUID()))
        }
        fleet.firstController = first.controller
        let picked = try XCTUnwrap(fleet.controller(for: fleet.pickedMember))
        XCTAssertFalse(picked === first.controller)
        XCTAssertFalse(first.controller.automaticRouteChangeAllowed())
        let views = StudioAutomaticConnectionRouting.installWorkspacePredicates(device: fleet.picked,
            controller: picked, fleet: fleet, lanPrinter: first.printer, storage: first.storage)
        XCTAssertEqual(views.count, 2)
        XCTAssertTrue(StudioSetupTransaction.isIdle(device: first.device, controller: first.controller))
        XCTAssertTrue(StudioSetupTransaction.isIdle(device: fleet.picked, controller: picked))
        XCTAssertEqual(first.controllerConstructions, 0)
        XCTAssertEqual(first.transportConstructions, 0)
    }

    func testSecondDirectPrinterRefusalRetryAndRestore() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let first = StudioPrinterMemoryEndpoint(), codes = StudioPrinterMemoryCredentials()
        let primary = StudioPrinterEndpoint(name: "P1S", host: "192.168.1.20", serial: "STUDIOTEST0001")
        try first.saveSetup(primary, reconnect: true)
        try codes.save("00000001", serial: primary.serial)
        let roster = StudioPrinterRosterMemory(), transport = AuthorityGraceTransport()
        func makeFleet() -> StudioPrinterFleet {
            let device = StudioDeviceStore(credentials: codes, endpoints: first, makeTransport: { DeniedTransport() },
                modelHistory: .fixture(session: UUID()))
            return StudioPrinterFleet(first: device, roster: roster) { endpoints, _ in
                StudioDeviceStore(credentials: codes, endpoints: endpoints, makeTransport: { transport },
                    modelHistory: .fixture(session: UUID()))
            }
        }
        let fleet = makeFleet()
        fleet.firstController = f.controller
        fleet.homeController = StudioControllerStore(credentials: StudioControllerMemoryCredentials(),
            persistence: StudioControllerMemoryPersistence(), makeClient: { _, _ in throw StudioControllerError.unavailable })
        // Reproduce the old unkeyed task. Only the original printer has an idle predicate.
        StudioAutomaticConnectionRouting.installIdlePredicate(device: fleet.picked, controller: f.controller,
            lanPrinter: f.printer, storage: f.storage)
        let added = try XCTUnwrap(fleet.add())
        let link = try XCTUnwrap(fleet.controller(for: added))
        let serial = "STUDIOTEST0003"
        func submit(_ target: String, host: String = "192.168.1.22") -> String? {
            StudioConnectionSetup.submitPrinter(device: added.store, controller: link, name: "P2S", host: host,
                serial: target, accessCode: "12345678", isListed: { fleet.holds(serial: $0, besides: added.id) })
        }
        XCTAssertEqual(submit(serial), "Finish the current printer operation before changing setup.")
        XCTAssertNil(added.store.endpoint)
        StudioAutomaticConnectionRouting.installWorkspacePredicates(device: added.store, controller: link,
            fleet: fleet, lanPrinter: f.printer, storage: f.storage)
        XCTAssertEqual(submit(" studiotest0001 "), "That printer is already in your list.")
        XCTAssertEqual(submit(serial, host: "203.0.113.1"),
            "Enter the printer's private or link-local IP address from its network settings.")
        XCTAssertEqual(transport.connections, 0)
        XCTAssertNil(submit(serial))
        XCTAssertTrue(added.store.isBusy)
        XCTAssertNotNil(submit(serial), "A second tap cannot start another session")
        XCTAssertEqual(transport.connections, 1)
        XCTAssertTrue(try roster.read().slots.isEmpty)
        XCTAssertNil(try codes.read(serial: serial))
        transport.fullReport(model: "N7")
        for _ in 0..<200 where !added.store.statusIsFresh { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(added.store.statusIsFresh)
        XCTAssertEqual(added.store.reportedSetupModel, "Bambu Lab P2S")
        XCTAssertFalse(StudioConnectionSetup.cancelPrinterDraft(device: added.store), "A late tap cannot undo acceptance")
        XCTAssertTrue(added.store.statusIsFresh)
        fleet.settle()
        let restored = makeFleet()
        XCTAssertEqual(restored.printers.map { $0.store.endpoint?.serial }, [primary.serial, serial])
        XCTAssertEqual(restored.printers.map { $0.store.savedAccessCodeAvailable }, [true, true])
        XCTAssertEqual(try first.read(), primary)
        XCTAssertEqual(try codes.read(serial: primary.serial), "00000001")
        XCTAssertEqual(try codes.read(serial: serial), "12345678")
        XCTAssertEqual(transport.commands, 0)
        XCTAssertEqual(f.controllerConstructions, 0)
    }

    func testCancelInterruptedSecondPrinterStopsBackoffAndKeepsFirst() async throws {
        let first = StudioPrinterMemoryEndpoint(), codes = StudioPrinterMemoryCredentials()
        let primary = StudioPrinterEndpoint(name: "P1S", host: "192.168.1.20", serial: "STUDIOTEST0001")
        try first.saveSetup(primary, reconnect: true)
        try codes.save("00000001", serial: primary.serial)
        let original = StudioDeviceStore(credentials: codes, endpoints: first, makeTransport: { DeniedTransport() },
            modelHistory: .fixture(session: UUID()))
        let roster = StudioPrinterRosterMemory(), transport = DeniedTransport()
        var now: TimeInterval = 100, attempts = 0
        let fleet = StudioPrinterFleet(first: original, roster: roster) { endpoints, _ in
            StudioDeviceStore(credentials: codes, endpoints: endpoints, makeTransport: {
                attempts += 1; return transport
            }, uptime: { now }, modelHistory: .fixture(session: UUID()))
        }
        let draft = try XCTUnwrap(fleet.add()).store
        XCTAssertTrue(draft.connect(name: "P2S", host: "192.168.1.22", serial: "STUDIOTEST0003",
                                    accessCode: "12345677", remember: true))
        transport.interrupt()
        for _ in 0..<200 where draft.phase != .reconnecting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(draft.phase, .reconnecting)
        XCTAssertTrue(draft.isBusy)
        XCTAssertTrue(StudioConnectionSetup.cancelPrinterDraft(device: draft))
        now += 60
        draft.checkFreshness()
        XCTAssertEqual(draft.phase, .disconnected)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(transport.commands, 0)
        fleet.settle()
        XCTAssertEqual(fleet.members.count, 1)
        XCTAssertTrue(fleet.picked === original)
        XCTAssertEqual(try first.read(), primary)
        XCTAssertEqual(try first.automaticReconnectPreference(serial: primary.serial), true)
        XCTAssertEqual(try codes.read(serial: primary.serial), "00000001")
        XCTAssertNil(try codes.read(serial: "STUDIOTEST0003"))
        XCTAssertTrue(try roster.read().slots.isEmpty)
    }

    func testLateCancelAfterBatchedSubscriptionAndInterruptionKeepsAutomaticReconnect() async throws {
        let slot = StudioPrinterRosterSlot(id: UUID(), roster: StudioPrinterRosterMemory())
        let codes = StudioPrinterMemoryCredentials(), transport = DeniedTransport()
        let serial = "STUDIOTEST0003"
        var now: TimeInterval = 100, attempts = 0
        let device = StudioDeviceStore(credentials: codes, endpoints: slot, makeTransport: {
            attempts += 1; return transport
        }, uptime: { now }, modelHistory: .fixture(session: UUID()))
        XCTAssertTrue(device.connect(name: "P2S", host: "192.168.1.22", serial: serial,
                                     accessCode: "12345678", remember: true))
        transport.subscribeThenInterrupt()
        for _ in 0..<200 where device.phase != .reconnecting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(device.phase, .reconnecting)
        XCTAssertEqual(try slot.read()?.serial, serial)
        XCTAssertTrue(device.savedAccessCodeAvailable)
        XCTAssertFalse(StudioConnectionSetup.cancelPrinterDraft(device: device))
        XCTAssertEqual(device.phase, .reconnecting)
        XCTAssertEqual(try slot.automaticReconnectPreference(serial: serial), true)
        XCTAssertEqual(try codes.read(serial: serial), "12345678")
        now += 60
        device.checkFreshness()
        XCTAssertEqual(attempts, 2, "The accepted subscription must still recover")
        XCTAssertEqual(transport.commands, 0)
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
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        callback = event; event(.connecting)
    }
    func interrupt() { callback?(.interrupted("The printer could not be reached.")) }
    func subscribeThenInterrupt() {
        StudioLANReadGroup.perform {
            callback?(.subscribed)
            interrupt()
        }
    }
    func disconnect() { callback = nil }
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { commands += 1; completion(false) }
}
