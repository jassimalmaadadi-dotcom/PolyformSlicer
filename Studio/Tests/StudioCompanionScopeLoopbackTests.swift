#if targetEnvironment(simulator)
import Foundation
import XCTest
@testable import Studio

/// End-to-end pinned HTTPS. Start tests/companion_scope_loopback.py before
/// running this target and pass its ephemeral JSON into the test environment.
@MainActor final class StudioCompanionScopeLoopbackTests: XCTestCase {
    func testSecondaryPrinterOwnerAndProtectedFiles() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let rawPort = env["STUDIO_SCOPE_PORT"] else {
            throw XCTSkip("Run tests/companion_scope_loopback.py --env /private/tmp/…/scope.json and inject its four variables.")
        }
        let port = try XCTUnwrap(UInt16(rawPort))
        XCTAssertNotEqual(port, 0)
        let der = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(env["STUDIO_SCOPE_CERT"])))
        let config = try StudioControllerConfiguration(address: "https://127.0.0.1:\(port)",
            certificate: der, fingerprint: try XCTUnwrap(env["STUDIO_SCOPE_PIN"]))
        let client = try StudioControllerClient(configuration: config, token: try XCTUnwrap(env["STUDIO_SCOPE_TOKEN"]))
        defer { client.invalidate() }
        let primary = try await client.status()
        let presence = try XCTUnwrap(StudioMobilePresence.current)
        let secondary = try XCTUnwrap(StudioMobileFleetInventory.Printer(
            .init(name: "Printer 2", host: "192.168.2.2", serial: "SYNTHETIC002")))
        XCTAssertNotEqual(primary.lan_print?.printer_serial_sha256, secondary.id)
        let roster = StudioMobileFleetInventory(printers: [secondary], selected: secondary.id, observations: [])
        let owner = UUID(), peer = UUID()
        func scoped(_ installation: UUID) throws -> any StudioControllerAPI {
            let scope = try XCTUnwrap(StudioPrinterScope(digest: secondary.id, controller: primary.controller_id,
                session: primary.session_id, installation: installation, presence: presence))
            return try XCTUnwrap(client.printerClient(for: scope))
        }
        func enroll(_ installation: UUID) async throws {
            try await client.reportFleet(.init(inventory: roster, presence: presence, installation: installation,
                                               controllerSession: primary.session_id, revision: 1))
        }

        try await enroll(owner)
        let scopedOwner = try scoped(owner)
        let report = try await scopedOwner.status()
        XCTAssertEqual(report.printer?.identity?.serial_sha256, secondary.id)
        XCTAssertEqual(report.printer_model_evidence?.printer_type, "N1")
        XCTAssertEqual(report.lan_print?.printer_serial_sha256, secondary.id)
        XCTAssertEqual(report.printer_storage?.usable, true)
        let identity = StudioFileTransferIdentity(printerSHA256: secondary.id, controllerID: primary.controller_id,
                                                  sessionID: primary.session_id, printerScope: secondary.id)
        let listing = try await scopedOwner.submitStorageOperation(.init(id: UUID(), identity: identity, kind: .list))
        let confirmed = try await scopedOwner.storageOperation(id: listing.operation_id)
        XCTAssertEqual(confirmed.state, .completed)
        let entry = try XCTUnwrap(confirmed.result?.entries?.first)
        XCTAssertEqual(entry.name, "scope.gcode.3mf")
        let download = try await scopedOwner.submitStorageOperation(
            .init(id: UUID(), identity: identity, kind: .download, entry: entry.entry_id))
        let file = try XCTUnwrap(download.result?.file)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".3mf")
        defer { try? FileManager.default.removeItem(at: destination) }
        try await scopedOwner.storageContent(id: download.operation_id, expected: file, to: destination) { _, _ in }
        XCTAssertEqual(try Data(contentsOf: destination), Data("synthetic scope bytes".utf8))

        // A genuine miss has the authenticated scope marker. A denial has none.
        do {
            _ = try await scopedOwner.storageOperation(id: UUID())
            XCTFail("Unexpected receipt for an unknown operation")
        } catch StudioControllerError.notFound {}
        let scopedPeer = try scoped(peer)
        do {
            _ = try await scopedPeer.status()
            XCTFail("Unregistered installation obtained printer status")
        } catch StudioControllerError.unavailable {}
        try await enroll(peer)
        let peerReport = try await scopedPeer.status()
        XCTAssertNil(peerReport.printer_storage?.active)
        do {
            _ = try await scopedPeer.storageOperation(id: download.operation_id)
            XCTFail("Peer installation obtained the owner's download receipt")
        } catch StudioControllerError.unavailable {}
        try await client.reportFleet(.init(inventory: .init(), presence: presence, installation: owner,
                                           controllerSession: primary.session_id, revision: 2))
        do {
            _ = try await scopedOwner.status()
            XCTFail("Removed roster still authorized the owner")
        } catch StudioControllerError.unavailable {}
        let surviving = try await scopedPeer.status()
        XCTAssertEqual(surviving.printer_storage?.printer_serial_sha256, secondary.id)
        let original = try await client.status()
        XCTAssertEqual(primary.lan_print?.printer_serial_sha256, original.lan_print?.printer_serial_sha256)
        XCTAssertNil(original.printer_storage?.active)
    }
}
#endif
