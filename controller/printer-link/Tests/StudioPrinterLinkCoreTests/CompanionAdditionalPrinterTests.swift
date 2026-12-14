import AppKit
import Foundation
import XCTest
@testable import StudioPrinterLinkCore

@MainActor final class CompanionAdditionalPrinterTests: XCTestCase {
    typealias Member = CompanionServiceStatus.Fleet.Member
    let first = CompanionPrinter(name: "Main", host: "192.168.1.21", serial: "TESTMAIN123456")
    let second = CompanionPrinter(name: "Workshop", host: "192.168.1.22", serial: "TESTSECOND1234")
    let scope = String(repeating: "a", count: 64)

    private func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("slicer-ui-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func member(_ p: CompanionPrinter, enabled: Bool? = false) -> Member {
        .init(id: StudioPairingV3.sha256Hex(Data(p.serial.utf8)), name: p.name,
              host: p.host, state: .idle, printFilesEnabled: enabled)
    }

    private func environment(in directory: URL) -> FakeFlowEnvironment {
        let env = FakeFlowEnvironment()
        env.state = .installed(.init(printer: first, certificateSHA256: String(repeating: "b", count: 64),
                                     app: "/Applications/Synthetic Companion.app"))
        env.savedCodes[first.serial] = Data("PRIMARY1".utf8)
        env.status.fleet = .init(printers: [member(first, enabled: nil), member(second)], devices: [])
        env.status.pairedDevices = [.ipad, .iphone]
        env.additionalPrinter = .init(directory: directory, pairingScope: { [scope] in scope })
        return env
    }

    func testExplicitSecondaryEnrollmentIsPrivateIdempotentAndPreservesPairing() async throws {
        let directory = try directory(), env = environment(in: directory)
        let flow = CompanionSetupFlow(environment: env)
        await flow.evaluate()
        let original = env.state
        let code = Data("WORK1234".utf8)
        try await flow.enablePrinting(member: member(second), serial: second.serial, code: Data("FIRST123".utf8))
        let originalGrant = try XCTUnwrap(try flow.printingGrants().first)
        try await flow.enablePrinting(member: member(second), serial: second.serial, code: code)
        let updatedGrant = try XCTUnwrap(try flow.printingGrants().first)
        XCTAssertNotEqual(originalGrant.revision, updatedGrant.revision)
        do {
            try await flow.disablePrinting(originalGrant)
            XCTFail("An old confirmation cannot revoke the new credential")
        } catch { XCTAssertEqual(error as? CompanionAdditionalPrinter.Failure, .selection) }
        XCTAssertEqual(env.events.filter { $0.hasPrefix("check ") }.count, 2)
        XCTAssertEqual(env.savedCodes[second.serial], code)
        XCTAssertEqual(env.savedCodes[first.serial], Data("PRIMARY1".utf8))
        XCTAssertEqual(env.state, original)
        XCTAssertEqual(env.status.pairedDevices, [.ipad, .iphone])
        XCTAssertTrue(env.fakeInstaller.calls.isEmpty)
        XCTAssertTrue(env.servers.isEmpty)
        XCTAssertFalse(env.events.contains("kickstart"))
        let url = directory.appendingPathComponent("print-printers.json")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [url.lastPathComponent])
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let data = try Data(contentsOf: url)
        XCTAssertNil(data.range(of: code))
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(record.keys), ["schema_version", "scope", "printers"])
        XCTAssertEqual(record["schema_version"] as? Int, 1)
        XCTAssertEqual(record["scope"] as? String, scope)
        XCTAssertEqual(record["printers"] as? [[String: String]],
                       [["name": second.name, "host": second.host, "serial": second.serial,
                         "credential_revision": updatedGrant.revision]])
    }

    func testRevokeRetiresOnlyTheChosenAccessEvenAfterMobileRemoval() async throws {
        let directory = try directory(), env = environment(in: directory)
        let third = CompanionPrinter(name: "Annex", host: "192.168.1.23", serial: "TESTTHIRD12345")
        env.status.fleet?.printers.append(member(third))
        let flow = CompanionSetupFlow(environment: env)
        await flow.evaluate()
        let original = env.state
        try await flow.enablePrinting(member: member(second), serial: second.serial, code: Data("WORK1234".utf8))
        let grant = try XCTUnwrap(try flow.printingGrants().first)
        try await flow.enablePrinting(member: member(third), serial: third.serial, code: Data("ANNEX123".utf8))
        let retained = try XCTUnwrap(try flow.printingGrants().last)
        env.status.fleet = nil
        await flow.refreshStatus()
        XCTAssertEqual(try flow.printingGrants(), [grant, retained])
        try await flow.disablePrinting(grant)
        XCTAssertEqual(try flow.printingGrants(), [retained])
        XCTAssertEqual(env.events.filter { $0.hasPrefix("delete ") }, ["delete " + second.serial])
        XCTAssertNil(env.savedCodes[second.serial])
        XCTAssertEqual(env.savedCodes[first.serial], Data("PRIMARY1".utf8))
        XCTAssertEqual(env.savedCodes[third.serial], Data("ANNEX123".utf8))
        XCTAssertEqual(env.state, original)
        XCTAssertTrue(env.fakeInstaller.calls.isEmpty)
        XCTAssertEqual(env.status.pairedDevices, [.ipad, .iphone])
        XCTAssertTrue(env.servers.isEmpty)
    }

    func testRefusalChangedFleetAndStorageFailureCannotSwitchTheMainPrinter() async throws {
        let directory = try directory(), env = environment(in: directory)
        let flow = CompanionSetupFlow(environment: env)
        await flow.evaluate()
        let original = env.state
        func attempt(serial: String, expecting failure: CompanionAdditionalPrinter.Failure) async {
            do {
                try await flow.enablePrinting(member: member(second), serial: serial, code: Data("TESTONLY".utf8))
                XCTFail("Unexpected enrollment")
            } catch { XCTAssertEqual(error as? CompanionAdditionalPrinter.Failure, failure) }
        }
        await attempt(serial: first.serial, expecting: .serial)
        XCTAssertFalse(env.events.contains { $0.hasPrefix("check ") })
        env.check = .refused
        await attempt(serial: second.serial, expecting: .refused)
        env.check = .unreachable
        await attempt(serial: second.serial, expecting: .unavailable)
        env.check = .accepted
        env.status.fleet?.lastKnown = true
        await attempt(serial: second.serial, expecting: .selection)
        env.status.fleet?.lastKnown = false
        env.saveResult = .unavailable
        await attempt(serial: second.serial, expecting: .storage)
        XCTAssertEqual(env.savedCodes, [first.serial: Data("PRIMARY1".utf8)])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        XCTAssertTrue(env.fakeInstaller.calls.isEmpty)
        XCTAssertEqual(env.state, original)
    }

    func testRegistryPreservesOthersAndRejectsAddressCollisionsCorruptionAndScopeChanges() throws {
        let directory = try directory()
        let registry = CompanionAdditionalPrinter(directory: directory, pairingScope: { [scope] in scope })
        let third = CompanionPrinter(name: "Annex", host: "192.168.1.23", serial: "TESTTHIRD12345")
        for item in [second, third] {
            try registry.save(item, primary: first, scope: scope) { true }
        }
        let url = directory.appendingPathComponent("print-printers.json")
        let initial = try Data(contentsOf: url)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: initial) as? [String: Any])
        XCTAssertEqual((record["printers"] as? [[String: String]])?.count, 2)
        var called = false
        for target in [first, .init(name: "Conflict", host: third.host, serial: second.serial)] {
            XCTAssertThrowsError(try registry.save(target, primary: first, scope: scope) { called = true; return true })
        }
        XCTAssertThrowsError(try registry.save(second, primary: first, scope: String(repeating: "b", count: 64)) {
            called = true; return true
        })
        XCTAssertEqual(try Data(contentsOf: url), initial)
        try Data("{".utf8).write(to: url)
        XCTAssertThrowsError(try registry.save(second, primary: first, scope: scope) { called = true; return true })
        XCTAssertEqual(try Data(contentsOf: url), Data("{".utf8))
        XCTAssertFalse(called)
    }

    func testUpdateRecoveryExplainsHowToConfirmAnAdditionalPrinter() {
        let issue = CompanionCustomerUpdate.Problem(code: "update_printer_confirmation_required")
        XCTAssertEqual(issue, .printerConfirmation)
        XCTAssertTrue(issue.message.contains("additional printer"))
        XCTAssertTrue(issue.message.contains("fresh report"))
    }

    func testDashboardShowsOnlyExplicitSecondarySupportAndClearsCodeOnSelectionChange() throws {
        _ = NSApplication.shared
        let id = member(second).id
        func status(_ enabled: Any, primary: Any) -> CompanionServiceStatus {
            let row: [String: Any] = ["id": id, "name": second.name, "host": second.host,
                                      "state": "idle", "primary": primary, "print_files_enabled": enabled]
            let fleet: [String: Any] = ["schema_version": 1, "expires_after_seconds": 30, "printers": [row], "devices": []]
            return CompanionLiveEnvironment.serviceStatus(controller: ["ok": true, "printer_fleet": fleet], connector: nil, now: Date())
        }
        XCTAssertNil(status(false, primary: true).fleet?.printers.first?.printFilesEnabled)
        XCTAssertNil(status(1, primary: false).fleet?.printers.first?.printFilesEnabled)
        XCTAssertNil(status(true, primary: 0).fleet?.printers.first?.printFilesEnabled)
        let report = status(false, primary: false)
        let live = try XCTUnwrap(report.fleet)
        XCTAssertEqual(live.printers.first?.printFilesEnabled, false)
        XCTAssertFalse(CompanionAdditionalPrinter.matches(member(second), fleet: live.withoutLiveStatus))
        let model = CompanionReadyScreen(status: report, printerName: first.name, serialSuffix: "1234", keepAwake: false)
        var tapped = false
        let view = CompanionScreenView.make(.ready(model), actions: .init(addPrinter: { tapped = true }))
        defer { CompanionScreenView.release(view) }
        try XCTUnwrap(view.descendant("companion.addPrinter") as? NSButton).performClick(nil)
        XCTAssertTrue(tapped)
        XCTAssertNil(view.descendant("companion.disablePrinting"))
        var revoked = false
        let details = CompanionScreenView.make(.ready(model), actions: .init(disablePrinting: { revoked = true }, detailsExpanded: true))
        defer { CompanionScreenView.release(details) }
        try XCTUnwrap(details.descendant("companion.disablePrinting") as? NSButton).performClick(nil)
        XCTAssertTrue(revoked)
        let third = CompanionPrinter(name: "Annex", host: "192.168.1.23", serial: "TESTTHIRD12345")
        let form = CompanionAdditionalPrinterForm(members: [member(second), member(third)])
        XCTAssertEqual(form.selected?.id, id)
        form.serial.stringValue = second.serial
        form.code.stringValue = "TESTONLY"
        form.list.selectItem(at: 1)
        XCTAssertTrue(form.list.sendAction(form.list.action, to: form.list.target))
        XCTAssertEqual(form.selected?.id, member(third).id)
        XCTAssertTrue(form.serial.stringValue.isEmpty)
        XCTAssertTrue(form.code.stringValue.isEmpty)
    }
}

extension CompanionAdditionalPrinterTests {
    private func pendingItem(kind: String = "print", state: String = "uncertain") -> CompanionLocalRecovery.Item {
        .init(printer_id: member(second).id, printer_name: second.name, printer_host: second.host,
              operation_id: UUID().uuidString.lowercased(), kind: kind, state: state, challenge: UUID().uuidString.lowercased())
    }

    func testLocalReviewNeedsFreshScopedOfferAndExplicitMatchingReceipt() throws {
        let directory = try directory()
        let status = directory.appendingPathComponent("print-recovery.json")
        let session = UUID().uuidString.lowercased()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let item = pendingItem(), files = pendingItem(kind: "storage")
        func write(_ items: [CompanionLocalRecovery.Item], receipt: String? = nil, age: TimeInterval = 0) throws {
            let rows = try JSONSerialization.jsonObject(with: JSONEncoder().encode(items))
            let record: [String: Any] = ["schema_version": 1, "scope": scope, "session_id": session,
                "operations": rows, "updated_at": now.timeIntervalSince1970 - age, "pending_blocked_printers": [item.printer_id],
                "resolved_challenge": receipt.map { $0 as Any } ?? NSNull()]
            try JSONSerialization.data(withJSONObject: record).write(to: status)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: status.path)
        }
        func read() -> CompanionLocalRecovery? {
            CompanionLocalRecovery.read(directory: directory, scope: scope, session: session, now: now)
        }
        try write([item, files])
        let snapshot = try XCTUnwrap(read())
        XCTAssertNil(CompanionLocalRecovery.read(directory: directory, scope: String(repeating: "d", count: 64), session: session, now: now))
        XCTAssertNil(CompanionLocalRecovery.read(directory: directory, scope: scope, session: UUID().uuidString.lowercased(), now: now))
        XCTAssertThrowsError(try snapshot.submitChecked(pendingItem(), in: directory))
        try snapshot.submitChecked(files, in: directory)
        XCTAssertThrowsError(try snapshot.submitChecked(item, in: directory))
        let request = directory.appendingPathComponent("print-recovery-request.json")
        let data = try CompanionSetupFiles.read(request.path)
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(row.keys), ["schema_version", "scope", "session_id", "operation", "checked"])
        XCTAssertEqual(row["checked"] as? Bool, true)
        XCTAssertEqual((row["operation"] as? [String: String])?["challenge"], files.challenge)
        try write([item], receipt: nil)
        XCTAssertFalse(try XCTUnwrap(read()).confirms(files, after: snapshot))
        try write([item, files], receipt: files.challenge)
        XCTAssertFalse(try XCTUnwrap(read()).confirms(files, after: snapshot))
        try write([item], receipt: files.challenge)
        XCTAssertTrue(try XCTUnwrap(read()).confirms(files, after: snapshot))
        try write([item], age: 30)
        XCTAssertNil(read())
        try write([item, item])
        XCTAssertNil(read())
        for invalid in [pendingItem(state: "printing"), pendingItem(state: "uploading"),
                        pendingItem(kind: "storage", state: "running"), pendingItem(kind: "storage", state: "unconfirmed")] {
            try write([invalid])
            XCTAssertNil(read())
        }
    }

    func testOnlyAnExplicitlyCheckedPendingDesktopItemCanBeAcknowledged() async throws {
        _ = NSApplication.shared
        let env = environment(in: try directory()), flow = CompanionSetupFlow(environment: env)
        let item = pendingItem(), original = env.state, originalCodes = env.savedCodes
        await flow.evaluate()
        let empty = CompanionScreenView.make(flow.screen, actions: .init())
        defer { CompanionScreenView.release(empty) }
        XCTAssertNil(empty.descendant("companion.reviewActivity"))
        env.status.recoveries = [item]
        await flow.refreshStatus()
        let ready = CompanionScreenView.make(flow.screen, actions: .init())
        defer { CompanionScreenView.release(ready) }
        XCTAssertNotNil(ready.descendant("companion.reviewActivity"))
        XCTAssertTrue(env.checkedItems.isEmpty)
        let refused = await flow.acknowledgeDetached(pendingItem())
        XCTAssertFalse(refused)
        XCTAssertTrue(env.checkedItems.isEmpty)
        let accepted = await flow.acknowledgeDetached(item)
        XCTAssertTrue(accepted)
        XCTAssertEqual(env.checkedItems, [item])
        XCTAssertEqual(env.state, original)
        XCTAssertEqual(env.savedCodes, originalCodes)
        XCTAssertTrue(env.fakeInstaller.calls.isEmpty)
        XCTAssertTrue(env.servers.isEmpty)
    }
}
