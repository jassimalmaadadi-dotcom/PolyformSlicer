import Foundation
import XCTest
@testable import Studio

final class StudioRemoteV3Tests: XCTestCase {
    private func object() -> [String: Any] {
        let certificate = StudioControllerTestFixture.certificate
        let pem = "-----BEGIN CERTIFICATE-----\n" + certificate.base64EncodedString() + "\n-----END CERTIFICATE-----\n"
        return ["schema_version": 3, "proxy_host": "relay.example.com", "proxy_port": 443,
                "username": "synthetic-gateway-001", "secret": String(repeating: "a", count: 64),
                "relay_username": "synthetic-relay-0001", "relay_secret": String(repeating: "b", count: 64),
                "gateway_certificate_pem": pem, "controller_address": "https://synthetic.local:9443",
                "controller_certificate_sha256": StudioControllerConfiguration.sha256(certificate),
                "printer_host": "192.168.1.2", "printer_serial_sha256": String(repeating: "c", count: 64)]
    }
    private func decode(_ value: [String: Any]) throws -> StudioRemoteAccess {
        try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: value))
    }
    func testV3RoundTripKeepsIndependentCredentialsAndExactEndpoint() throws {
        let route = try decode(object())
        XCTAssertEqual(route.webSocketURL.path, "/studio/v3/stream")
        XCTAssertNotEqual(route.secret, route.relaySecret)
        XCTAssertFalse(route.requiresPairingUpgrade)
        XCTAssertEqual(try StudioRemoteAccess.decode(JSONEncoder().encode(route)), route)
    }
    @MainActor func testPrintRouteComesFromBoundTransportWithoutSendingRequests() async throws {
        let route = try decode(object())
        let configuration = try route.gatewayTLSConfiguration()
        // Both clients target the same synthetic computer. Only the second
        // installs the loopback WSS proxy. No health, camera or print request.
        let local = try StudioControllerClient(configuration: configuration, token: "synthetic-local-token")
        defer { local.invalidate() }
        let relay = try await StudioControllerClient.paired(configuration: configuration, token: "synthetic-relay-token",
                                                            remoteAccess: route)
        defer { relay.invalidate() }
        XCTAssertEqual(local.printSubmissionRoute, .local)
        XCTAssertEqual(relay.printSubmissionRoute, .relay)
        XCTAssertEqual(StudioLANConnection().storedPrintRoute, .direct)
        XCTAssertEqual(StudioLANConnection(remoteAccess: route).storedPrintRoute, .relay)

        var old = object(); old["schema_version"] = 2
        for key in ["relay_username", "relay_secret", "gateway_certificate_pem"] { old.removeValue(forKey: key) }
        XCTAssertEqual(StudioLANConnection(remoteAccess: try decode(old)).storedPrintRoute, .unknown)
    }
    func testSharedRelayAndGatewaySecretRefused() throws {
        var value = object(); value["relay_secret"] = value["secret"]
        XCTAssertThrowsError(try decode(value))
    }
    func testWrongGatewayCertificateRefusedBeforeProxyCreated() throws {
        var value = object(); value["controller_certificate_sha256"] = String(repeating: "d", count: 64)
        XCTAssertThrowsError(try decode(value))
    }
    func testOldV2RecordKeepsWorkingOnItsOwnRouteAndAsksToPairAgain() throws {
        var value = object(); value["schema_version"] = 2
        for key in ["relay_username", "relay_secret", "gateway_certificate_pem"] { value.removeValue(forKey: key) }
        let route = try decode(value)
        XCTAssertTrue(route.requiresPairingUpgrade, "Remote access asks the owner to pair again")
        XCTAssertEqual(route.webSocketURL.path, "/studio/v1/stream", "The old pairing never speaks to the v3 route")
        XCTAssertNoThrow(try StudioWebSocketProxy(route: route), "The old pairing keeps working until it is replaced")
        XCTAssertTrue(StudioRemoteAccessError.pairingUpgradeRequired.localizedDescription.contains("Reset connection"))
    }
    func testActiveStreamSurvivesSixtyMinutesButIdleExpires() {
        for now in stride(from: 0.0, through: 3600.0, by: 15.0) {
            XCTAssertFalse(StudioRelayLifetime.expired(lastProgress: now, now: now, established: true))
        }
        XCTAssertTrue(StudioRelayLifetime.expired(lastProgress: 3600, now: 3691, established: true))
        XCTAssertTrue(StudioRelayLifetime.expired(lastProgress: 0, now: 16, established: false))
    }
    func testByteBoundAppliesIndependentlyToBothDirections() {
        var budget = StudioRelayByteBudget()
        XCTAssertTrue(budget.consumeSent(Int(StudioRelayByteBudget.maximum)))
        XCTAssertFalse(budget.consumeSent(1))
        XCTAssertTrue(budget.consumeReceived(Int(StudioRelayByteBudget.maximum)))
        XCTAssertFalse(budget.consumeReceived(1))
    }
    private func build(_ id: Character = "a", minimum: Int = 1, maximum: Int = 2, protocolVersion: Int = 3) -> StudioCompanionBuild {
        .init(build_id: String(repeating: String(id), count: 64), version: "1.1.0", client_min: minimum,
              client_max: maximum, remote_protocol: protocolVersion, data_read_min: 1, data_read_max: 1, data_write: 1)
    }
    func testNewAndQualifiedLegacyLocalPeers() throws {
        try StudioCompanionCompatibility.validate(health: build(), status: build(), remote: true)
        try StudioCompanionCompatibility.validate(health: nil, status: nil, remote: false)
        XCTAssertThrowsError(try StudioCompanionCompatibility.validate(health: nil, status: nil, remote: true))
    }
    func testOriginalPairingKeepsWorkingAwayFromHomeUntilPairedAgain() throws {
        // The Companion the original pairing was made for reports no build.
        try StudioCompanionCompatibility.validate(health: nil, status: nil, remote: true, protectedPairing: false)
        // A newer Companion still serves the original pairing during the transition.
        try StudioCompanionCompatibility.validate(health: build(), status: build(), remote: true, protectedPairing: false)
        // It must still be a build this app can talk to, and must not change mid-connection.
        let future = build(minimum: 3, maximum: 4)
        XCTAssertThrowsError(try StudioCompanionCompatibility.validate(health: future, status: future, remote: true, protectedPairing: false))
        XCTAssertThrowsError(try StudioCompanionCompatibility.validate(health: build(), status: build("b"), remote: true, protectedPairing: false))
        // A v3 pairing never accepts either shortcut.
        XCTAssertThrowsError(try StudioCompanionCompatibility.validate(health: nil, status: nil, remote: true, protectedPairing: true))
        let oldRemote = build(protocolVersion: 2)
        XCTAssertThrowsError(try StudioCompanionCompatibility.validate(health: oldRemote, status: oldRemote, remote: true, protectedPairing: true))
    }
    func testMixedBuildAndIncompatibleClientRefused() {
        XCTAssertThrowsError(try StudioCompanionCompatibility.validate(health: build(), status: build("b"), remote: false))
        let future = build(minimum: 3, maximum: 4)
        XCTAssertThrowsError(try StudioCompanionCompatibility.validate(health: future, status: future, remote: false))
        let oldRemote = build(protocolVersion: 2)
        XCTAssertThrowsError(try StudioCompanionCompatibility.validate(health: oldRemote, status: oldRemote, remote: true))
    }
}
