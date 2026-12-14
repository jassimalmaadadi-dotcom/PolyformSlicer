import XCTest
@testable import Studio

@MainActor final class StudioCompanionInvitationTests: XCTestCase {
    private let mac = [
        "effbd9b8ca6ff1e4012ccd67cb6e8e54dea4384eab6a72f6ca15e86938495204",
        "7c344e7b0044d49e5027b1e543f98aa894c5364b554f6a74069324e930169d95",
        "0c8fdd36d736f95eee790685b4a20766d7ee55762cf044bac67c37bbd3d210dd"
    ]
    private let windows = [
        "1995a4e5a2cac83788b75bc150adb2b019a82419dd178c3b0140f07e453d6953",
        "df4a4c45ea085e2f68e4b4c32153b0066839fa01ceadec53dfeb32b0127c1422",
        "17b038927d8010bc1b99410b522df3f2c1d033594e4856f1f20ddf05489335d8"
    ]

    private func build(_ digest: String, _ version: String = "v0.1 Beta") -> StudioCompanionBuild {
        .init(build_id: digest, version: version, client_min: 1, client_max: 2, remote_protocol: 3,
              data_read_min: 1, data_read_max: 1, data_write: 1)
    }

    func testOnlyExactReleasedVersionAndDigestPairsQualify() {
        let platform = StudioCompanionInvitation.legacyPlatform
        for digest in mac {
            XCTAssertEqual(platform(build(digest)), .mac)
            XCTAssertNil(platform(build(digest, "development")))
            XCTAssertNil(platform(build(digest.uppercased())))
        }
        for (index, digest) in windows.enumerated() {
            XCTAssertEqual(platform(build(digest, "v0.1 Beta (124.\(73 + index))")), .windows)
            for version in ["v0.1 Beta", "v0.1 Beta (124.76)", "v0.1 Beta (124.100)", "development"] {
                XCTAssertNil(platform(build(digest, version)))
            }
        }
        XCTAssertNil(platform(build("71214e7161a78fe7ee4b52058fc12be19b5760abe5ca7368b79f82c84dfbbc7f")))
        XCTAssertNil(platform(build("797bed029735404549f6b8dc7718325b46ea57c95fb83623d883ceb6b4466aa5", "v0.1 Beta (124.76)")))
        XCTAssertNil(platform(build(String(repeating: "a", count: 64), "v0.1 Beta (124.73)")))
    }

    func testDismissalIsPerInstallationAcrossPrintersRoutesAndBuilds() throws {
        let suite = "StudioReminderTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let other = try XCTUnwrap(UserDefaults(suiteName: suite + "-other"))
        defer {
            defaults.removePersistentDomain(forName: suite)
            other.removePersistentDomain(forName: suite + "-other")
        }
        let first = StudioCompanionReminder(defaults: defaults)
        XCTAssertTrue(first.pending)
        XCTAssertTrue(StudioCompanionReminder(defaults: defaults).pending, "An interruption is not a choice")
        first.acknowledge()
        XCTAssertFalse(first.pending)
        let relaunch = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertFalse(StudioCompanionReminder(defaults: relaunch).pending)
        XCTAssertEqual(defaults.persistentDomain(forName: suite)?.count, 1)
        XCTAssertTrue(defaults.bool(forKey: "studio.companion.notice.1.1.4.dismissed"))
        XCTAssertTrue(StudioCompanionReminder(defaults: other).pending)
    }

    func testSavedConfigurationMigratesOnceWithoutLiveOrVerifiedPairing() throws {
        let suite = "StudioReminderTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = StudioControllerMemoryPersistence()
        saved.state = .init(configuration: try StudioControllerTestFixture.configuration(), attempt: nil, printReview: nil)
        let store = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: saved,
            modelHistory: .fixture(session: UUID()))
        XCTAssertFalse(store.hasPairedConnection)
        XCTAssertNil(store.status)
        let printer = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { StudioUnavailableAutomaticTransport() }, modelHistory: .fixture(session: UUID()))
        XCTAssertTrue(StudioCompanionReminder.allowsReminder(printer: printer, link: store))
        let first = StudioCompanionReminder(defaults: defaults)
        XCTAssertTrue(first.pending)
        let prompt = StudioUsageInvitation.Prompt.reminder(first)
        XCTAssertTrue(prompt.canRemain(in: .companion))
        XCTAssertTrue(prompt.canRemain(in: .prepare))
        XCTAssertFalse(prompt.canRemain(in: .sharing))
        XCTAssertFalse(prompt.canRemain(in: nil))
    }

    func testFinalNoticeIgnores77And78BetaDecisionsWithoutRewritingThem() throws {
        let legacy = "studio.companion.automaticUpdates.mac31.windows12476"
        let choices: [(String, Any)] = [("pending", false), ("pending", true), ("decision", "fresh"),
                                        ("decision", "acknowledged"), ("decision", "pending")]
        for (suffix, choice) in choices {
            let suite = "StudioReminderTests-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(choice, forKey: legacy + "." + suffix)
            defaults.set(true, forKey: "studio.companion.manualUpgrade.v1.priorHost")
            let before = try XCTUnwrap(defaults.persistentDomain(forName: suite))
            let notice = StudioCompanionReminder(defaults: defaults)
            XCTAssertTrue(notice.pending)
            XCTAssertTrue(StudioCompanionReminder(defaults: defaults).pending)
            notice.acknowledge()
            XCTAssertFalse(StudioCompanionReminder(defaults: defaults).pending)
            var after = try XCTUnwrap(defaults.persistentDomain(forName: suite))
            after.removeValue(forKey: "studio.companion.notice.1.1.4.dismissed")
            XCTAssertEqual(before as NSDictionary, after as NSDictionary)
        }
    }

    func testUnpairedDirectAndOfflineInstallationsAreEligible() {
        let printer = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { StudioUnavailableAutomaticTransport() }, modelHistory: .fixture(session: UUID()))
        let link = StudioControllerStore(credentials: StudioControllerMemoryCredentials(),
            persistence: StudioControllerMemoryPersistence(), modelHistory: .fixture(session: UUID()))
        XCTAssertNil(printer.endpoint)
        XCTAssertNil(link.configuration)
        XCTAssertTrue(StudioCompanionReminder.allowsReminder(printer: printer, link: link))
    }

    func testResolvedLocalCancellationAllowsReminderButAlertsAndUnknownWorkDoNot() {
        var report = StudioPrinterSnapshot()
        XCTAssertFalse(StudioCompanionReminder.inactiveWithoutAlerts(report))
        for state in ["RUNNING", "PAUSE", "PREPARE", "SLICING", "UNKNOWN"] {
            report.state = state
            XCTAssertFalse(StudioCompanionReminder.inactiveWithoutAlerts(report))
        }
        report.state = "FAILED"
        XCTAssertTrue(StudioCompanionReminder.inactiveWithoutAlerts(report))
        report.printError = 0x0300_8016
        XCTAssertFalse(StudioCompanionReminder.inactiveWithoutAlerts(report))
        report.printError = 0
        report.hms = [.init(attr: 0x0700_F400, code: 0x0002_0001)]
        XCTAssertFalse(StudioCompanionReminder.inactiveWithoutAlerts(report))
    }

    func testIncompatibleCompanionRequiresAttentionInsteadOfReminder() async throws {
        let incompatible = StudioCompanionBuild(build_id: mac[0], version: "v0.1 Beta", client_min: 3, client_max: 3,
                                               remote_protocol: 3, data_read_min: 1, data_read_max: 1, data_write: 1)
        XCTAssertNil(StudioCompanionInvitation.legacyPlatform(incompatible))
        let link = try await connected(InvitationHost(incompatible))
        let printer = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { StudioUnavailableAutomaticTransport() }, modelHistory: .fixture(session: UUID()))
        XCTAssertEqual(link.connectionRecovery, .needsAttention)
        XCTAssertFalse(StudioCompanionReminder.allowsReminder(printer: printer, link: link))
    }

    private func connected(_ host: InvitationHost, remember: Bool = true) async throws -> StudioControllerStore {
        let store = StudioControllerStore(credentials: StudioControllerMemoryCredentials(),
            persistence: StudioControllerMemoryPersistence(), modelHistory: .fixture(session: UUID()),
            makeClient: { _, _ in host }, now: { host.now ?? Date() }, uptime: { host.time })
        store.bindPrinterMonitoring(serial: "STUDIOTEST0001")
        await store.connect(configuration: try StudioControllerTestFixture.configuration(),
                            token: "synthetic-offline-token", remember: remember)
        return store
    }

    func testVerifiedPairingExpiresWithStatusAndRequiresMatchingPrinter() async throws {
        let host = InvitationHost(build(mac[2]))
        let store = try await connected(host)
        XCTAssertEqual(store.invitationBuild(pairedThrough: store), host.release)
        let transient = try await connected(host, remember: false)
        XCTAssertNil(transient.invitationBuild(pairedThrough: transient))
        XCTAssertNil(store.invitationBuild(pairedThrough: transient))
        store.bindPrinterMonitoring(serial: "OTHERTEST0001")
        XCTAssertNil(store.invitationBuild(pairedThrough: store))
        store.bindPrinterMonitoring(serial: "STUDIOTEST0001")
        host.time += 16
        XCTAssertNil(store.invitationBuild(pairedThrough: store))
        await store.refresh()
        XCTAssertEqual(store.invitationBuild(pairedThrough: store), host.release)
        store.disconnect()
        XCTAssertNil(store.invitationBuild(pairedThrough: store))
    }

    func testLostPauseStillBlocksOfflineReminderUntilFreshIdle() async throws {
        let suite = "StudioReminderTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = InvitationHost(build(mac[0]))
        let link = try await connected(host)
        let printer = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { StudioUnavailableAutomaticTransport() }, modelHistory: .fixture(session: UUID()))
        let fleet = StudioPrinterFleet(first: printer, roster: StudioPrinterRosterMemory()) { _, _ in printer }
        fleet.firstController = link
        let reminder = StudioCompanionReminder(defaults: defaults)
        reminder.watch(fleet)
        let member = fleet.pickedMember
        XCTAssertFalse(reminder.hasUnresolvedActivity(member, link: link))
        host.printerState = "PAUSE"
        await link.refresh()
        host.time += 16
        XCTAssertTrue(reminder.hasUnresolvedActivity(member, link: link), "Expiring the report cannot end a pause")
        host.printerState = "unknown"
        await link.refresh()
        XCTAssertFalse(link.blocksUsageInvitation)
        XCTAssertTrue(reminder.hasUnresolvedActivity(member, link: link))
        let legacyKey = "studio.companion.automaticUpdates.mac31.windows12476.pending.awaitingIdle"
        XCTAssertNotNil(defaults.dictionary(forKey: legacyKey)?[member.id.uuidString] as? Date)
        let relaunch = StudioCompanionReminder(defaults: defaults)
        XCTAssertTrue(relaunch.hasUnresolvedActivity(member, link: link))
        host.printerState = "idle"
        await link.refresh()
        XCTAssertFalse(reminder.hasUnresolvedActivity(member, link: link))
        XCTAssertFalse(StudioCompanionReminder(defaults: defaults)
            .hasUnresolvedActivity(member, link: link))
    }

    func testRecoveredPauseRejectsOlderFreshIdleIncludingTimestampFreeBetaHolds() async throws {
        let host = InvitationHost(build(mac[0]))
        let link = try await connected(host)
        let printer = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { StudioUnavailableAutomaticTransport() }, modelHistory: .fixture(session: UUID()))
        let fleet = StudioPrinterFleet(first: printer, roster: StudioPrinterRosterMemory()) { _, _ in printer }
        fleet.firstController = link
        let member = fleet.pickedMember
        let legacyKey = "studio.companion.automaticUpdates.mac31.windows12476.pending.awaitingIdle"
        for beta in [false, true] {
            let suite = "StudioReminderTests-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            if beta {
                defaults.set([member.id.uuidString], forKey: legacyKey)
            } else {
                let first = StudioCompanionReminder(defaults: defaults)
                first.watch(fleet)
                host.printerState = "paused"
                host.printerObservedAt = Date().addingTimeInterval(4)
                await link.refresh()
                XCTAssertTrue(first.hasUnresolvedActivity(member, link: link))
            }
            host.printerState = "idle"
            host.printerObservedAt = Date().addingTimeInterval(-7)
            await link.refresh()
            XCTAssertTrue(link.statusIsFresh)
            XCTAssertTrue(link.printerIdentityMatchesMonitoring == true)
            XCTAssertTrue(StudioCompanionReminder.allowsReminder(printer: printer, link: link))
            let recovered = StudioCompanionReminder(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            XCTAssertTrue(recovered.hasUnresolvedActivity(member, link: link))
            let cutoff = try XCTUnwrap(defaults.dictionary(forKey: legacyKey)?[member.id.uuidString] as? Date)
            host.printerObservedAt = cutoff
            await link.refresh()
            XCTAssertTrue(recovered.hasUnresolvedActivity(member, link: link), "Equal is not newer")
            host.printerObservedAt = cutoff.addingTimeInterval(2)
            await link.refresh()
            XCTAssertTrue(link.statusIsFresh)
            XCTAssertTrue(recovered.hasUnresolvedActivity(member, link: link), "An older idle can still lead our clock")
            host.now = cutoff.addingTimeInterval(6)
            host.printerObservedAt = host.now
            await link.refresh()
            XCTAssertTrue(link.statusIsFresh)
            XCTAssertFalse(recovered.hasUnresolvedActivity(member, link: link))
            host.now = nil
            XCTAssertFalse(StudioCompanionReminder(defaults: defaults).hasUnresolvedActivity(member, link: link))
        }
    }

    func testQuietFailedRequiresMatchedPrinterAndNoAlerts() async throws {
        let host = InvitationHost(build(mac[0]))
        host.printerState = "failed"
        let link = try await connected(host)
        let transport = InvitationTransport()
        let printer = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        defer { printer.disconnect() }
        XCTAssertFalse(StudioCompanionReminder.allowsReminder(printer: printer, link: link))
        XCTAssertTrue(printer.connect(name: "Offline", host: "192.168.1.20", serial: "STUDIOTEST0001",
                                      accessCode: "synthetic", remember: false))
        transport.emit(.subscribed)
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"FAILED","print_error":0,"hms":[]}}"#.utf8)))
        for _ in 0..<100 where printer.localPrinterStatusForDisplay == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(printer.localPrinterStatusForDisplay?.state, "FAILED")
        XCTAssertTrue(link.blocksUsageInvitation, "The installer still requires the strict idle report")
        XCTAssertTrue(StudioCompanionReminder.allowsReminder(printer: printer, link: link))
        link.bindPrinterMonitoring(serial: "OTHERTEST0001")
        XCTAssertFalse(StudioCompanionReminder.allowsReminder(printer: printer, link: link))
        link.bindPrinterMonitoring(serial: "STUDIOTEST0001")
        host.printerState = "stopping"
        await link.refresh()
        XCTAssertFalse(StudioCompanionReminder.allowsReminder(printer: printer, link: link))
        host.printerState = "failed"
        await link.refresh()
        XCTAssertTrue(StudioCompanionReminder.allowsReminder(printer: printer, link: link))
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":1,"hms":[{"attr":1,"code":2}]}}"#.utf8)))
        for _ in 0..<100 where printer.snapshot?.hms.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(printer.snapshot?.hms.count, 1)
        XCTAssertFalse(StudioCompanionReminder.allowsReminder(printer: printer, link: link))
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":1,"gcode_state":"UNKNOWN","hms":[]}}"#.utf8)))
        for _ in 0..<100 where printer.snapshot?.state != "UNKNOWN" { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(printer.snapshot?.state, "UNKNOWN")
        XCTAssertFalse(StudioCompanionReminder.allowsReminder(printer: printer, link: link))
    }

    func testTemperatureDeltaCannotClearNewerCompanionPause() async throws {
        let suite = "StudioReminderTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = InvitationHost(build(mac[0]))
        let link = try await connected(host)
        let transport = InvitationTransport()
        let printer = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        defer { printer.disconnect() }
        let fleet = StudioPrinterFleet(first: printer, roster: StudioPrinterRosterMemory()) { _, _ in printer }
        fleet.firstController = link
        let reminder = StudioCompanionReminder(defaults: defaults)
        reminder.watch(fleet)
        XCTAssertTrue(printer.connect(name: "Offline", host: "192.168.1.20", serial: "STUDIOTEST0001",
                                      accessCode: "synthetic", remember: false))
        transport.emit(.subscribed)
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","bed_temper":20}}"#.utf8)))
        for _ in 0..<100 where printer.displayStateReceivedAt == nil { try await Task.sleep(for: .milliseconds(10)) }
        let initial = try XCTUnwrap(printer.displayStateReceivedAt)
        host.printerState = "PAUSE"
        host.printerObservedAt = Date().addingTimeInterval(4)
        await link.refresh()
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":1,"bed_temper":31}}"#.utf8)))
        for _ in 0..<100 where printer.snapshot?.bedTemperature != 31 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(printer.snapshot?.bedTemperature, 31)
        XCTAssertGreaterThan(try XCTUnwrap(printer.displayLastReportDate), initial)
        XCTAssertEqual(printer.displayStateReceivedAt, initial)
        host.printerState = "unknown"
        await link.refresh()
        XCTAssertTrue(reminder.hasUnresolvedActivity(fleet.pickedMember, link: link))
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":1,"gcode_state":"IDLE"}}"#.utf8)))
        for _ in 0..<100 where printer.displayStateReceivedAt == initial { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(try XCTUnwrap(printer.displayStateReceivedAt), initial)
        XCTAssertFalse(reminder.hasUnresolvedActivity(fleet.pickedMember, link: link))
    }

    func testScopedPauseSurvivesTaskStrippingAndDisconnection() async throws {
        let suite = "StudioReminderTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = InvitationHost(build(mac[0])), secondary = InvitationHost(build(mac[0]))
        let endpoint = StudioPrinterEndpoint(name: "Additional", host: "192.168.1.28", serial: "SECONDUNIT1234")
        let extra = try XCTUnwrap(StudioMobileFleetInventory.Printer(endpoint))
        var root = try await host.status()
        root.printer_fleet = .init(schema_version: 1, printers: [
            .init(id: StudioRemotePrintPolicy.printerSerialSHA256("STUDIOTEST0001"), primary: true, print_files_enabled: nil),
            .init(id: extra.id, primary: false, print_files_enabled: true)])
        host.customStatus = root
        host.scopedClient = secondary
        let task: [String: StudioControllerValue] = [
            "schema_version": .integer(1), "printer_id": .string("secondary"), "serial_sha256": .string(extra.id),
            "adapter_session_id": .string(UUID().uuidString.lowercased()), "job_id": .string("17"),
            "task_id": .string("synthetic-task"), "filename": .string("synthetic.gcode"),
            "observation_id": .string(UUID().uuidString.lowercased()), "state": .string("PAUSE"),
            "observed_at": .string(ISO8601DateFormatter().string(from: Date().addingTimeInterval(4)))]
        let envelope: [String: StudioControllerValue] = ["schema_version": .integer(1), "task": .object(task),
            "capabilities": .object(["pause": .bool(false), "resume": .bool(true), "stop": .bool(true)])]
        let control = try StudioControllerCoding.decoder().decode(StudioControllerTaskControlSnapshot.self,
            from: StudioControllerCoding.encoder().encode(envelope))
        var report = StudioControllerStatus(api_version: 1, controller_id: root.controller_id, session_id: root.session_id,
            worker: root.worker, capabilities: [:], printer: .init(id: "secondary", name: "Additional", state: "unknown",
                observed_at: Date(), cloud_connected: nil,
                identity: .init(schema_version: 1, serial_sha256: extra.id, source: "lan_authenticated_mqtt")), task_control: control)
        report.printer_model_subscription = .init(session_id: UUID(), printer_serial_sha256: extra.id,
            subscribed_at: Date(), unqualified_observed: false)
        secondary.customStatus = report
        let owner = try await connected(host)
        let roster = StudioPrinterRosterMemory()
        try StudioPrinterRosterSlot(id: UUID(), roster: roster).save(endpoint)
        func device(_ endpoints: any StudioPrinterEndpointStore) -> StudioDeviceStore {
            StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                makeTransport: { StudioUnavailableAutomaticTransport() }, modelHistory: .fixture(session: UUID()))
        }
        let fleet = StudioPrinterFleet(first: device(StudioPrinterMemoryEndpoint()), roster: roster) { endpoints, _ in device(endpoints) }
        fleet.firstController = owner
        let member = try XCTUnwrap(fleet.members.first { !$0.first })
        let child = try XCTUnwrap(fleet.controller(for: member))
        let reminder = StudioCompanionReminder(defaults: defaults)
        reminder.watch(fleet)
        var inventory = StudioMobileFleetInventory()
        inventory.printers = [extra]
        owner.acceptRegisteredFleet(.init(inventory: inventory, presence: .init(device: .iphone, session: UUID()),
            installation: UUID(), controllerSession: root.session_id, revision: 1), connection: owner.recoveryConnectionGeneration)
        for _ in 0..<100 where !child.statusIsFresh { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(child.statusIsFresh)
        XCTAssertEqual(child.status?.printer?.state, "unknown")
        XCTAssertNil(child.status?.task_control)
        XCTAssertNil(child.currentControlTask)
        XCTAssertTrue(child.blocksUsageInvitation)
        let recovered = StudioCompanionReminder(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        var olderIdle = StudioControllerStatus(api_version: 1, controller_id: root.controller_id, session_id: root.session_id,
            worker: root.worker, capabilities: [:], printer: .init(id: "secondary", name: "Additional", state: "idle",
                observed_at: control.task.observedAt.addingTimeInterval(-2), cloud_connected: nil,
                identity: .init(schema_version: 1, serial_sha256: extra.id, source: "lan_authenticated_mqtt")))
        olderIdle.printer_model_subscription = report.printer_model_subscription
        secondary.customStatus = olderIdle
        await child.refresh()
        XCTAssertEqual(child.status?.printer?.state, "idle")
        XCTAssertTrue(child.statusIsFresh)
        XCTAssertTrue(child.printerIdentityMatchesMonitoring == true)
        XCTAssertTrue(recovered.hasUnresolvedActivity(member, link: child), "A task-only pause is newer than this idle")
        owner.disconnect()
        XCTAssertFalse(child.statusIsFresh)
        XCTAssertTrue(reminder.hasUnresolvedActivity(member, link: child))
        XCTAssertFalse(reminder.hasUnresolvedActivity(fleet.pickedMember, link: owner))
    }

    func testFleetActivityVetoIncludesUnselectedControllerReports() async throws {
        let host = InvitationHost(build(mac[0]))
        let link = try await connected(host)
        XCTAssertFalse(link.blocksUsageInvitation)
        for value in ["printing", "PAUSE", "preparing", "heating", "calibrating"] {
            host.printerState = value
            await link.refresh()
            XCTAssertTrue(link.blocksUsageInvitation, value)
        }
        host.printerState = "idle"
        await link.refresh()
        XCTAssertFalse(link.blocksUsageInvitation)
    }

    func testSharingCannotRemainOverCompanionOnlyDeviceScreen() {
        let sharing = StudioUsageInvitation.Prompt.sharing
        XCTAssertTrue(sharing.canRemain(in: .sharing))
        XCTAssertFalse(sharing.canRemain(in: .companion))
        XCTAssertFalse(sharing.canRemain(in: .prepare))
        XCTAssertFalse(sharing.canRemain(in: nil))
    }

    func testStatusCannotEstablishOrReinstateHandshakeEvidence() async throws {
        let host = InvitationHost(build(mac[1]))
        host.reported = build(mac[2])
        let mismatch = try await connected(host)
        XCTAssertNil(mismatch.invitationBuild(pairedThrough: mismatch))
        host.reported = host.release
        let store = try await connected(host)
        XCTAssertEqual(store.invitationBuild(pairedThrough: store), host.release)
        host.reported = nil
        await store.refresh()
        XCTAssertNil(store.invitationBuild(pairedThrough: store))
        host.reported = host.release
        await store.refresh()
        XCTAssertNil(store.invitationBuild(pairedThrough: store))
        let next = try await connected(host)
        let original = host.session
        host.session = UUID()
        await next.refresh()
        host.session = original
        await next.refresh()
        XCTAssertNil(next.invitationBuild(pairedThrough: next))
    }

    #if targetEnvironment(simulator)
    func testSelectedRouteAndCurrentPrinterActivityAreRequired() async throws {
        let host = InvitationHost(build(windows[2], "v0.1 Beta (124.75)"))
        let owner = try await connected(host)
        for name in ["phase3-idle", "phase3-remote-printing", "phase3-remote-idle"] {
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(),
                endpoints: StudioPrinterMemoryEndpoint(), makeTransport: { StudioDeviceFixtureTransport(name: name) },
                modelHistory: .fixture(session: UUID()))
            let fleet = StudioPrinterFleet(first: device, roster: StudioPrinterRosterMemory()) { _, _ in device }
            fleet.firstController = owner
            XCTAssertNil(StudioCompanionInvitation.current(in: fleet))
            XCTAssertTrue(device.connect(name: "Offline test", host: "169.254.12.34", serial: "STUDIOTEST0001",
                                         accessCode: UUID().uuidString, remember: true))
            for _ in 0..<100 where device.localPrinterStatusForDisplay == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNotNil(device.localPrinterStatusForDisplay)
            XCTAssertEqual(StudioCompanionReminder.allowsReminder(printer: device, link: owner),
                           name != "phase3-remote-printing")
            XCTAssertEqual(StudioCompanionInvitation.current(in: fleet)?.platform,
                           name == "phase3-remote-idle" ? .windows : nil)
            host.printerState = "printing"
            await owner.refresh()
            XCTAssertFalse(StudioCompanionReminder.allowsReminder(printer: device, link: owner))
            XCTAssertNil(StudioCompanionInvitation.current(in: fleet))
            host.printerState = "unknown"
            await owner.refresh()
            device.disconnect()
        }
    }
    #endif
}

private final class InvitationTransport: StudioLANTransport {
    private var event: (@Sendable (StudioLANEvent) -> Void)?
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        self.event = event
    }
    func disconnect() { event = nil }
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { completion(false) }
    func emit(_ value: StudioLANEvent) { event?(value) }
}

@MainActor private final class InvitationHost: StudioControllerAPI {
    let controllerID = UUID()
    let release: StudioCompanionBuild
    var reported: StudioCompanionBuild?
    var session = UUID()
    var time: TimeInterval = 100
    var now: Date?
    var printerState = "unknown"
    var printerObservedAt: Date?
    var customStatus: StudioControllerStatus?
    var scopedClient: InvitationHost?
    func printerClient(for scope: StudioPrinterScope) -> (any StudioControllerAPI)? { scopedClient }
    init(_ build: StudioCompanionBuild) { release = build; reported = build }
    var hasActiveRequests: Bool { false }
    func health() async throws -> StudioControllerHealth {
        .init(api_version: 1, controller_id: controllerID, ok: true, companion_build: release)
    }
    func status() async throws -> StudioControllerStatus {
        if let customStatus { return customStatus }
        let hash = StudioControllerConfiguration.sha256(Data("STUDIOTEST0001".utf8))
        var report = StudioControllerStatus(api_version: 1, controller_id: controllerID, session_id: session,
            worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: [:],
            printer: .init(id: "synthetic", name: "Synthetic printer", state: printerState, observed_at: printerObservedAt ?? Date(),
                cloud_connected: nil, identity: .init(schema_version: 1, serial_sha256: hash, source: "lan_authenticated_mqtt")))
        report.companion_build = reported
        return report
    }
    func invalidate() {}
    func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact { throw StudioControllerError.unavailable }
    func submit(_ request: StudioControllerRequest) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
    func job(id: UUID) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
    func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
    func printReviewContract() async throws -> StudioControllerPrintReviewContract { throw StudioControllerError.unavailable }
    func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview { throw StudioControllerError.unavailable }
    func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference, clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh { throw StudioControllerError.unavailable }
    func printReview(id: UUID) async throws -> StudioControllerPrintReview { throw StudioControllerError.unavailable }
}
