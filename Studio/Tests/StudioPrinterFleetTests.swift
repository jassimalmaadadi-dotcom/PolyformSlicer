import Security
import XCTest
@testable import Studio

/// Several printers (owner, 13 Nov 2026: "if i have an h2c and an h3c how do i
/// connect to both"): each has its own saved details and connection; one is picked.
@MainActor final class StudioPrinterFleetTests: XCTestCase {
    private func store(_ endpoints: any StudioPrinterEndpointStore) -> StudioDeviceStore {
        StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                          makeTransport: { StudioUnavailableAutomaticTransport() })
    }
    private func fleet(first: StudioPrinterMemoryEndpoint, roster: StudioPrinterRosterMemory) -> StudioPrinterFleet {
        StudioPrinterFleet(first: store(first), roster: roster) { endpoints, _ in self.store(endpoints) }
    }

    func testLegacyMonitoringAddressesCoexistWithStrictCompanionPrintIdentities() throws {
        let primary = String(repeating: "a", count: 64), second = String(repeating: "b", count: 64)
        let address = "192.168.1.33"
        let valid: [String: Any] = ["id": "legacy-" + address, "host": address, "primary": false]
        func decode(_ legacy: [[String: Any]]) throws -> StudioControllerStatus.PrinterFleet {
            let rows: [[String: Any]] = [
                ["id": primary, "primary": true],
                ["id": second, "primary": false, "print_files_enabled": true]
            ] + legacy
            let data = try JSONSerialization.data(withJSONObject: ["schema_version": 1, "printers": rows])
            return try JSONDecoder().decode(StudioControllerStatus.PrinterFleet.self, from: data)
        }
        for legacy in [valid, valid.merging(["print_files_enabled": false]) { _, new in new }] {
            let roster = try decode([legacy])
            XCTAssertTrue(roster.authorizes(second, primary: primary))
            XCTAssertFalse(roster.authorizes("legacy-" + address, primary: primary))
            XCTAssertFalse(roster.authorizes(primary, primary: primary))
        }
        for change: [String: Any] in [
            ["print_files_enabled": true], ["primary": true], ["id": "legacy-192.168.1.34"],
            ["id": "legacy-203.0.113.1", "host": "203.0.113.1"],
            ["id": "legacy-192.168.001.33", "host": "192.168.001.33"],
            ["id": "legacy-"], ["id": second], ["id": second.uppercased()]
        ] {
            XCTAssertFalse(try decode([valid.merging(change) { _, new in new }]).authorizes(second, primary: primary))
        }
        XCTAssertFalse(try decode([valid, valid]).authorizes(second, primary: primary))
    }

    func testFurtherPrintersAreSavedPickedRestoredAndRemoved() throws {
        let roster = StudioPrinterRosterMemory(), first = StudioPrinterMemoryEndpoint()
        try first.saveSetup(.init(name: "H2C", host: "192.0.2.10", serial: "SERIALFIRST01"), reconnect: false)
        var fleet = fleet(first: first, roster: roster)
        XCTAssertEqual(fleet.printers.count, 1); XCTAssertTrue(fleet.pickedMember.first)

        // Add: a new, empty entry is picked. Left without a printer, it is not kept.
        let added = try XCTUnwrap(fleet.add())
        XCTAssertEqual(fleet.pickedID, added.id)
        XCTAssertEqual(fleet.printers.count, 1, "An entry without a printer is not a printer")
        XCTAssertEqual(try XCTUnwrap(fleet.add()).id, added.id, "The empty entry is reused, not doubled")
        XCTAssertTrue(try roster.read().slots.isEmpty)
        fleet.settle()
        XCTAssertEqual(fleet.members.count, 1); XCTAssertTrue(fleet.pickedMember.first)

        // A saved further printer is there on the next launch, and so is the pick.
        let second = UUID()
        try StudioPrinterRosterSlot(id: second, roster: roster)
            .saveSetup(.init(name: "H3C", host: "192.0.2.11", serial: "SERIALSECOND1"), reconnect: false)
        fleet = self.fleet(first: first, roster: roster)
        XCTAssertEqual(fleet.printers.map { $0.store.endpoint?.name }, ["H2C", "H3C"])
        XCTAssertTrue(fleet.pickedMember.first)
        fleet.pick(second)
        XCTAssertEqual(fleet.picked.endpoint?.serial, "SERIALSECOND1")
        XCTAssertEqual(try roster.read().picked, second)
        fleet = self.fleet(first: first, roster: roster)
        XCTAssertEqual(fleet.pickedID, second)
        XCTAssertEqual(fleet.picked.endpoint?.name, "H3C")

        // The same printer is not listed twice.
        XCTAssertTrue(fleet.holds(serial: " serialfirst01 ", besides: second))
        XCTAssertFalse(fleet.holds(serial: "SERIALSECOND1", besides: second))
        XCTAssertFalse(fleet.holds(serial: "", besides: second))

        // A saved printer that is merely not connected stays.
        fleet.settle()
        XCTAssertEqual(fleet.members.count, 2)

        // Remove forgets it and shows the first printer again. The first one stays in the list.
        fleet.remove(second)
        XCTAssertEqual(fleet.members.count, 1); XCTAssertTrue(fleet.pickedMember.first)
        XCTAssertTrue(try roster.read().slots.isEmpty)
        fleet.remove(StudioPrinterFleet.firstID)
        XCTAssertEqual(fleet.members.count, 1)
        XCTAssertEqual(try first.read()?.serial, "SERIALFIRST01", "The first printer's own file is never touched by the list")
    }

    func testFleetIdentitySurvivesRelaunchAndSeparatesRestoredCopiesOfTheSameClient() throws {
        let localID = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first"), restored = root.appendingPathComponent("restored")
        let id = try StudioMobileFleetReport.installationID(for: localID, root: first)
        XCTAssertEqual(id, try StudioMobileFleetReport.installationID(for: localID, root: first))
        XCTAssertNotEqual(id, try StudioMobileFleetReport.installationID(for: localID, root: restored))
        let directory = first.appendingPathComponent("StudioFleetIdentity")
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let progression = try StudioMobileFleetReport.nextRevision(for: id)
        XCTAssertGreaterThan(try StudioMobileFleetReport.nextRevision(for: id), progression)
    }

    func testFleetInventoryUsesOnlySavedPrivatePrintersAndNeverRegistersPrimaryTwice() throws {
        let primary = StudioPrinterMemoryEndpoint(), roster = StudioPrinterRosterMemory()
        try primary.save(.init(name: "Main", host: "192.168.1.20", serial: "SERIAL000001"))
        let entries = [
            StudioPrinterEndpoint(name: "Duplicate", host: "192.168.1.22", serial: "serial000001"),
            .init(name: "Different printer at same address", host: "192.168.1.20", serial: "SERIAL000002"),
            .init(name: "Not a local printer", host: "203.0.113.12", serial: "SERIAL000003"),
            .init(name: " Side\nPrinter ", host: "192.168.1.23", serial: "SERIAL000004")
        ]
        for endpoint in entries { try StudioPrinterRosterSlot(id: UUID(), roster: roster).save(endpoint) }
        let fleet = self.fleet(first: primary, roster: roster)
        let inventory = try fleet.mobileInventory()
        XCTAssertEqual(inventory.printers.map(\.name), ["Main", "Side Printer"])
        XCTAssertEqual(inventory.selected, inventory.printers[0].id)
        fleet.pick(try XCTUnwrap(fleet.members.last).id)
        XCTAssertEqual(try fleet.mobileInventory().selected, inventory.printers[1].id)
        _ = fleet.add()
        XCTAssertNil(try fleet.mobileInventory().selected, "An unfinished connection has no selected printer")
        fleet.settle()
        XCTAssertEqual(try fleet.mobileInventory().selected, inventory.printers[0].id)
    }

    func testEachFurtherPrinterKeepsItsOwnRecord() throws {
        let roster = StudioPrinterRosterMemory()
        let a = StudioPrinterRosterSlot(id: UUID(), roster: roster), b = StudioPrinterRosterSlot(id: UUID(), roster: roster)
        XCTAssertNil(try a.read())
        try a.saveSetup(.init(name: "A", host: "192.0.2.1", serial: "SERIALAAAA"), reconnect: true)
        try b.save(.init(name: "B", host: "192.0.2.2", serial: "SERIALBBBB"))
        XCTAssertEqual(try a.automaticReconnectPreference(serial: "SERIALAAAA"), true)
        XCTAssertNil(try b.automaticReconnectPreference(serial: "SERIALBBBB"))
        XCTAssertNil(try a.automaticReconnectPreference(serial: "SERIALBBBB"), "Another printer's choice is not this one's")
        try b.setAutomaticReconnect(false, serial: "SERIALBBBB")
        XCTAssertThrowsError(try b.setAutomaticReconnect(true, serial: "SERIALAAAA"))
        // A new address for the same printer keeps its reconnect choice.
        try b.save(.init(name: "B", host: "192.0.2.22", serial: "SERIALBBBB"))
        XCTAssertEqual(try b.automaticReconnectPreference(serial: "SERIALBBBB"), false)
        XCTAssertEqual(try b.read()?.host, "192.0.2.22")
        try a.remove()
        XCTAssertNil(try a.read()); XCTAssertEqual(try roster.read().slots.map(\.name), ["B"])
    }

    /// Away from home the Mac pipes further printers too (Companion 1.0.5): the paired
    /// route carries the printer it was set up for and the further printers of this list.
    func testThePairedRouteCarriesFurtherPrintersOfTheListOnly() throws {
        let route = StudioRemoteAccess(schemaVersion: 2, proxyHost: "offline.example.invalid", proxyPort: 443,
            username: "synthetic-audit-client", secret: String(repeating: "a", count: 64),
            controllerAddress: "https://192.168.1.10:9443", controllerCertificateSHA256: String(repeating: "b", count: 64),
            printerHost: "192.168.1.20", printerSerialSHA256: StudioControllerConfiguration.sha256(Data("SERIALFIRST01".utf8)))
        XCTAssertTrue(route.isValid)
        let registry = StudioFurtherPrinterRegistry.shared
        registry.set([]); addTeardownBlock { registry.set([]) }
        XCTAssertNoThrow(try route.validate(printerHost: "192.168.1.20", serial: "SERIALFIRST01"))
        XCTAssertNoThrow(try route.carries(printerHost: "192.168.1.20", serial: "SERIALFIRST01"))
        XCTAssertThrowsError(try route.carries(printerHost: "192.168.1.21", serial: "SERIALSECOND1"))
        registry.set([(host: "192.168.1.21", serial: "SERIALSECOND1")])
        XCTAssertNoThrow(try route.carries(printerHost: "192.168.1.21", serial: "serialsecond1"))
        XCTAssertThrowsError(try route.carries(printerHost: "192.168.1.22", serial: "SERIALSECOND1"), "Another address is another printer")
        XCTAssertThrowsError(try route.carries(printerHost: "192.168.1.21", serial: "SERIALTHIRD01"))
        // Setup and recovery keep the strict check: the pairing itself names one printer.
        XCTAssertThrowsError(try route.validate(printerHost: "192.168.1.21", serial: "SERIALSECOND1"))
        registry.set([])
        XCTAssertThrowsError(try route.carries(printerHost: "192.168.1.21", serial: "SERIALSECOND1"))
    }

    func testOnlyPlainHomeNetworkAddressesAreSentToTheMac() {
        for good in ["192.168.1.21", "10.0.0.7", "172.16.5.9", "172.31.255.254"] {
            XCTAssertTrue(StudioFurtherPrinterRegistry.isHomeAddress(good), good)
        }
        for bad in ["127.0.0.1", "8.8.8.8", "192.168.1.021", "192.168.1", "192.168.1.21:8883", "printer.local",
                    "169.254.1.1", "172.32.0.1", "::1", "", " 192.168.1.21", "192.168.1.256", "192.168..1"] {
            XCTAssertFalse(StudioFurtherPrinterRegistry.isHomeAddress(bad), bad)
        }
    }

    // MARK: - Finding printers on the Wi-Fi

    private func fixtureCertificate(_ name: String) throws -> SecCertificate {
        let url = try XCTUnwrap(Bundle(for: StudioPrinterFleetTests.self).url(forResource: name, withExtension: "der", subdirectory: "TrustFixtures"))
        return try XCTUnwrap(SecCertificateCreateWithData(nil, try Data(contentsOf: url) as CFData))
    }
    private func fixtureTrust(_ name: String) throws -> SecTrust {
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates([try fixtureCertificate(name)] as CFArray, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
        return try XCTUnwrap(trust)
    }

    /// A printer is what the vendor signed, named by its serial number: the same policy as every connection.
    func testOnlyAVendorSignedCertificateNamesAPrinter() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-12T00:00:00Z"))
        let root = [try fixtureCertificate("root")]
        XCTAssertEqual(StudioPrinterFinder.identity(of: try fixtureTrust("legacy-ten-year"), anchors: root, verificationDate: date), "TESTH2C123456789")
        XCTAssertEqual(StudioPrinterFinder.identity(of: try fixtureTrust("san-server"), anchors: root, verificationDate: date), "TESTH2C123456789")
        // Signed by someone else, or not a printer's certificate: nothing is listed.
        XCTAssertNil(StudioPrinterFinder.identity(of: try fixtureTrust("legacy-ten-year"), anchors: [try fixtureCertificate("other")], verificationDate: date))
        for name in ["ca-leaf", "cn-wildcard", "cn-duplicate", "san-mismatch", "client-only"] {
            XCTAssertNil(StudioPrinterFinder.identity(of: try fixtureTrust(name), anchors: root, verificationDate: date), name)
        }
        let expired = try XCTUnwrap(ISO8601DateFormatter().date(from: "2046-10-12T00:00:00Z"))
        XCTAssertNil(StudioPrinterFinder.identity(of: try fixtureTrust("legacy-ten-year"), anchors: root, verificationDate: expired))
    }

    func testTheSearchCoversTheIPadsOwnHomeNetworkOnly() {
        let own: UInt32 = 192 << 24 | 168 << 16 | 1 << 8 | 50
        let hosts = StudioPrinterFinder.neighbours(of: own)
        XCTAssertEqual(hosts.count, 253)
        XCTAssertEqual(hosts.first, "192.168.1.1"); XCTAssertEqual(hosts.last, "192.168.1.254")
        XCTAssertFalse(hosts.contains("192.168.1.50"), "Not the iPad itself")
        XCTAssertTrue(StudioPrinterFinder.neighbours(of: 8 << 24 | 8 << 16 | 8 << 8 | 8).isEmpty, "Never an address outside a home network")
        XCTAssertTrue(StudioPrinterFinder.neighbours(of: 127 << 24 | 1).isEmpty)
    }

    func testFoundPrintersAreListedOnceInAddressOrder() async throws {
        let finder = StudioPrinterFinder(probe: { host in
            ["192.168.1.30": "SERIALBBBB0001", "192.168.1.4": "SERIALAAAA0001", "192.168.1.31": "SERIALBBBB0001"][host]
                .map(StudioPrinterFinder.Answer.printer) ?? .nothing
        }, addresses: { (2...40).map { "192.168.1.\($0)" } }, fixture: nil, pause: 0.01)
        finder.start()
        XCTAssertTrue(finder.searching)
        for _ in 0..<200 where finder.searching { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(finder.searching)
        XCTAssertEqual(finder.found.map(\.host).first, "192.168.1.4")
        XCTAssertEqual(Set(finder.found.map(\.serial)), ["SERIALAAAA0001", "SERIALBBBB0001"])
        XCTAssertEqual(finder.found.count, 2, "One printer answering at two addresses is one printer")
        XCTAssertEqual(finder.found.first?.serialEnding, "••••0001")

        let none = StudioPrinterFinder(probe: { _ in .nothing }, addresses: { [] }, fixture: nil)
        none.start()
        XCTAssertTrue(none.unavailable); XCTAssertFalse(none.searching)
    }

    func testTheListSaysWhatEachPrinterIsDoing() {
        typealias F = StudioPrinterFleet
        var printing = StudioPrinterSnapshot(); printing.state = "RUNNING"; printing.progress = 42.4
        var idle = StudioPrinterSnapshot(); idle.state = "IDLE"
        var paused = StudioPrinterSnapshot(); paused.state = "PAUSE"
        XCTAssertEqual(F.status(phase: .connected, snapshot: printing), "Printing 42%")
        XCTAssertEqual(F.status(phase: .connected, snapshot: idle), "Idle")
        XCTAssertEqual(F.status(phase: .connected, snapshot: paused), "Paused")
        XCTAssertEqual(F.status(phase: .connected, snapshot: nil), "Connected")
        XCTAssertEqual(F.status(phase: .connecting, snapshot: nil), "Connecting")
        XCTAssertEqual(F.status(phase: .reconnecting, snapshot: printing), "Connecting")
        XCTAssertEqual(F.status(phase: .disconnected, snapshot: printing), "Not connected")
        XCTAssertEqual(F.status(phase: .failed, snapshot: nil), "Not connected")
    }

    func testDiscoveryRespectsSmallerSubnetsAndKeepsTheLocalSearchBound() {
        let own: UInt32 = 0xC0A8_0182
        let hosts = StudioPrinterFinder.neighbours(of: own, subnet: 0xFFFF_FFF8)
        XCTAssertEqual(hosts, [129, 131, 132, 133, 134].map { "192.168.1.\($0)" })
        XCTAssertTrue(StudioPrinterFinder.neighbours(of: own, subnet: 0xFFFF_FFFF).isEmpty)
        XCTAssertTrue(StudioPrinterFinder.neighbours(of: own, subnet: 0xFFFF_0F00).isEmpty)
        XCTAssertEqual(StudioPrinterFinder.neighbours(of: own, subnet: 0xFFFF_0000),
                       StudioPrinterFinder.neighbours(of: own))
    }

    // MARK: Finding printers when iOS asks first (14 Nov 2026)

    /// iOS's Local Network question is on screen during the first look: every hello is kept off
    /// the network. Studio asks again, so tapping Allow is all it takes.
    @MainActor func testFinderAsksAgainWhileLocalNetworkIsBlocked() async throws {
        let calls = Counter()
        let finder = StudioPrinterFinder(probe: { host in
            let n = await calls.next()
            if n <= 3 { return .blocked }                       // the first look: three addresses, all kept off
            return host == "192.168.1.22" ? .printer("STUDIOTEST0003") : .nothing
        }, addresses: { ["192.168.1.21", "192.168.1.22", "192.168.1.23"] }, fixture: nil, pause: 0.01, permissionWait: 5)
        finder.start()
        try await waitUntil { !finder.searching }
        XCTAssertEqual(finder.found.map(\.serial), ["STUDIOTEST0003"])
        XCTAssertFalse(finder.blocked)
    }

    /// Still kept off after the wait: the search ends and says so (the page offers Settings).
    @MainActor func testFinderSaysWhenLocalNetworkStaysBlocked() async throws {
        let finder = StudioPrinterFinder(probe: { _ in .blocked }, addresses: { ["192.168.1.21", "192.168.1.22"] },
                                         fixture: nil, pause: 0.01, permissionWait: 0.05)
        finder.start()
        try await waitUntil { !finder.searching }
        XCTAssertTrue(finder.found.isEmpty)
        XCTAssertTrue(finder.blocked)
        // Looking again starts from a clean slate.
        finder.start()
        XCTAssertFalse(finder.blocked)
        XCTAssertTrue(finder.searching)
        finder.stop()
    }

    /// Nothing answers and nothing is blocked: two full looks, then "No new printer found".
    @MainActor func testFinderLooksTwiceWhenNothingAnswers() async throws {
        let calls = Counter()
        let finder = StudioPrinterFinder(probe: { _ in _ = await calls.next(); return .nothing },
                                         addresses: { ["192.168.1.21", "192.168.1.22"] }, fixture: nil, pause: 0.01)
        finder.start()
        try await waitUntil { !finder.searching }
        let total = await calls.value
        XCTAssertEqual(total, 4, "two looks at both addresses")
        XCTAssertFalse(finder.blocked)
    }

    /// A printer on the first look: no second look.
    @MainActor func testFinderStopsAtTheFirstPrinter() async throws {
        let calls = Counter()
        let finder = StudioPrinterFinder(probe: { host in
            _ = await calls.next(); return host == "192.168.1.21" ? .printer("STUDIOTEST0003") : .nothing
        }, addresses: { ["192.168.1.21", "192.168.1.22"] }, fixture: nil, pause: 0.01)
        finder.start()
        try await waitUntil { !finder.searching }
        let total = await calls.value
        XCTAssertEqual(total, 2)
        XCTAssertEqual(finder.found.count, 1)
    }

    private actor Counter {
        private(set) var value = 0
        func next() -> Int { value += 1; return value }
    }

    @MainActor private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < end else { XCTFail("timed out"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
