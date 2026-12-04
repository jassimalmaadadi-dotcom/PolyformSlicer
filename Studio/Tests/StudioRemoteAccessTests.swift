import Foundation
import Network
import Security
import XCTest
@testable import Studio

@MainActor final class StudioRemoteAccessTests: XCTestCase {
    private func object() -> [String: Any] {
        ["schema_version": 1, "proxy_host": "studio.example.ts.net", "proxy_port": 443,
         "username": "synthetic-client-0001", "secret": String(repeating: "a", count: 64),
         "controller_address": "https://192.168.1.10:9443",
         "controller_certificate_sha256": StudioControllerConfiguration.sha256(StudioControllerTestFixture.certificate),
         "printer_host": "192.168.1.11", "printer_serial_sha256": StudioControllerConfiguration.sha256(Data("31BTEST000001".utf8))]
    }
    private func decode(_ value: [String: Any]) throws -> StudioRemoteAccess {
        try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: value))
    }
    func testValidRouteRetainsInnerIdentityAndDisablesDirectFailover() throws {
        let value = try decode(object())
        try value.validate(controller: StudioControllerConfiguration(address: value.controllerAddress,
            certificate: StudioControllerTestFixture.certificate, fingerprint: value.controllerCertificateSHA256))
        try value.validate(printerHost: "192.168.1.11", serial: "31BTEST000001")
        XCTAssertFalse(try value.proxyConfiguration().allowFailover)
        XCTAssertEqual(try StudioRemoteAccess.decode(JSONEncoder().encode(value)), value)
    }
    func testWrongPrinterOrControllerCannotUseRoute() throws {
        let value = try decode(object())
        XCTAssertThrowsError(try value.validate(printerHost: "192.168.1.12", serial: "31BTEST000001"))
        XCTAssertThrowsError(try value.validate(printerHost: "192.168.1.11", serial: "31BTEST000002"))
        XCTAssertThrowsError(try value.validate(controller: StudioControllerTestFixture.configuration()))
    }
    func testInvalidOrSecretBearingProxyAddressCannotBeImported() throws {
        for address in ["https://example.com", "user:secret@example.com", "example.com/path", "example.com?token=x", "localhost", "127.0.0.1", "-bad.example", "bad..example"] {
            var value = object(); value["proxy_host"] = address
            XCTAssertThrowsError(try decode(value), address)
        }
    }
    func testInvalidConfigCannotBeImported() throws {
        for (key, value): (String, Any) in [("schema_version", true), ("schema_version", 3), ("proxy_port", 80),
            ("secret", "short"), ("username", "bad:user"), ("printer_host", "8.8.8.8"),
            ("printer_host", "192.168.001.11"), ("controller_address", "http://192.168.1.10:9443"),
            ("controller_address", "https://192.168.1.10:9443/?token=x"), ("controller_certificate_sha256", "bad") ] {
            var record = object(); record[key] = value
            XCTAssertThrowsError(try decode(record), key)
        }
        var record = object(); record["unexpected"] = true
        XCTAssertThrowsError(try decode(record))
        record = object(); record.removeValue(forKey: "secret")
        XCTAssertThrowsError(try decode(record))
    }

    private func wireFixture() throws -> [String: Any] {
        guard let path = ProcessInfo.processInfo.environment["STUDIO_REMOTE_WIRE_FIXTURE"] else {
            throw XCTSkip("Requires the isolated synthetic remote gateway fixture; no real printer is used.")
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
    }
    private func wireProxy(_ fixture: [String: Any], wrongSecret: Bool = false, wrongOuterCertificate: Bool = false) throws -> ProxyConfiguration {
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: try XCTUnwrap(fixture["proxy_port"] as? UInt16)))
        let tls: NWProtocolTLS.Options?
        if let encoded = fixture["proxy_certificate_der"] as? String {
            let certificate = wrongOuterCertificate ? StudioControllerTestFixture.certificate : try XCTUnwrap(Data(base64Encoded: encoded))
            let expected = try StudioControllerConfiguration(address: "https://127.0.0.1:\(port.rawValue)", certificate: certificate,
                fingerprint: StudioControllerConfiguration.sha256(certificate))
            let options = NWProtocolTLS.Options()
            sec_protocol_options_add_tls_application_protocol(options.securityProtocolOptions, "http/1.1")
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _,peer,complete in
                complete(StudioControllerTrust.evaluate(sec_trust_copy_ref(peer).takeRetainedValue(),configuration:expected))
            }, DispatchQueue(label:"synthetic.outer-tls-verification"))
            tls = options
        } else { tls = nil }
        // Test-only exact loopback certificate. Production keeps system trust.
        var proxy = ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port),tlsOptions:tls)
        proxy.allowFailover = false
        // DIAGNOSTIC ONLY: compare explicit exact-origin matching to the original
        // default without changing any request, pin, credential or test deadline.
        if fixture["diagnostic_explicit_origin_match"] as? Bool == true {
            let origin = try XCTUnwrap(URL(string: try XCTUnwrap(fixture["origin"] as? String)))
            let host = try XCTUnwrap(origin.host)
            XCTAssertTrue(["127.0.0.1", "localhost", "localhost."].contains(host), "This diagnostic accepts only the three reviewed local origins")
            proxy.matchDomains = [host]
            proxy.excludedDomains = []
        }
        print("STUDIO_PROXY_DIAGNOSTIC matchCount=\(proxy.matchDomains.count) excludedCount=\(proxy.excludedDomains.count) failover=\(proxy.allowFailover)")
        proxy.applyCredential(username:"synthetic-client-0001",password:String(repeating:wrongSecret ? "b" : "a",count:64))
        return proxy
    }
    private func wireClient(wrongGatewaySecret: Bool = false, wrongInnerCertificate: Bool = false, wrongOuterCertificate: Bool = false) throws -> (StudioControllerClient, UUID) {
        let fixture = try wireFixture()
        let cert = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(fixture["certificate_der"] as? String)))
        let certificate = wrongInnerCertificate ? StudioControllerTestFixture.certificate : cert
        let origin = try StudioControllerConfiguration(address: try XCTUnwrap(fixture["origin"] as? String),
            certificate: certificate, fingerprint: StudioControllerConfiguration.sha256(certificate))
        let session = URLSessionConfiguration.ephemeral
        let proxy = try wireProxy(fixture,wrongSecret:wrongGatewaySecret,wrongOuterCertificate:wrongOuterCertificate)
        session.proxyConfigurations = [proxy]
        let client = try StudioControllerClient(configuration: origin, token: "synthetic-controller-token",
            sessionConfiguration: session, readTimeout: 5)
        return (client, try XCTUnwrap(UUID(uuidString: try XCTUnwrap(fixture["controller_id"] as? String))))
    }
    func testActualHTTPSControllerThroughGatewayRetainsAuthenticationAndIdentity() async throws {
        let (client, identity) = try wireClient(); defer { client.invalidate() }
        let health = try await client.health()
        XCTAssertEqual(health.controller_id, identity)
        let status = try await client.status()
        XCTAssertEqual(status.controller_id, identity)
        XCTAssertFalse(status.worker.connected)
    }
    func testActualGatewayWrongCredentialCannotFallBackToReachableLocalOrigin() async throws {
        let (client, _) = try wireClient(wrongGatewaySecret: true); defer { client.invalidate() }
        do { _ = try await client.health(); XCTFail("A failed proxy must not fall back to the reachable origin") }
        catch { XCTAssertNotNil(error) }
    }
    func testActualGatewayCannotReplaceInnerControllerCertificate() async throws {
        let (client, _) = try wireClient(wrongInnerCertificate: true); defer { client.invalidate() }
        do { _ = try await client.health(); XCTFail("Remote routing must preserve the inner certificate pin") }
        catch { XCTAssertNotNil(error) }
    }

    func testActualGatewayRejectsWrongOuterCertificateBeforeControllerAccess() async throws {
        let fixture = try wireFixture()
        XCTAssertNotNil(fixture["proxy_certificate_der"], "Requires the nested TLS fixture")
        let (client,_) = try wireClient(wrongOuterCertificate:true);defer { client.invalidate() }
        do { _ = try await client.health();XCTFail("Wrong outer certificate must fail before a controller request") }
        catch { XCTAssertNotNil(error) }
    }

    func testNetworkFrameworkUsesSameGatewayWithInnerTLS() async throws {
        let fixture = try wireFixture()
        let origin = try XCTUnwrap(URL(string: try XCTUnwrap(fixture["origin"] as? String)))
        let cert = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(fixture["certificate_der"] as? String)))
        let configuration = try StudioControllerConfiguration(address: origin.absoluteString, certificate: cert,
            fingerprint: StudioControllerConfiguration.sha256(cert))
        let queue = DispatchQueue(label: "synthetic.remote-wire")
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, peer, complete in
            complete(StudioControllerTrust.evaluate(sec_trust_copy_ref(peer).takeRetainedValue(), configuration: configuration))
        }, queue)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let privacy = NWParameters.PrivacyContext(description: "Synthetic Studio gateway test")
        let proxy = try wireProxy(fixture)
        privacy.proxyConfigurations = [proxy]; parameters.setPrivacyContext(privacy)
        let connection = NWConnection(host: .init(try XCTUnwrap(origin.host)),
            port: try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(try XCTUnwrap(origin.port)))), using: parameters)
        let completed = expectation(description: "Inner TLS completed through proxy")
        let failed = expectation(description: "No failure"); failed.isInverted = true
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: completed.fulfill()
            case .failed: failed.fulfill(); completed.fulfill()
            default: break
            }
        }
        connection.start(queue: queue)
        await fulfillment(of: [completed], timeout: 6)
        connection.cancel()
        await fulfillment(of: [failed], timeout: 0.1)
    }
}

@MainActor final class StudioWebSocketProxyTests: XCTestCase {
    private func route() throws -> StudioRemoteAccess {
        let object: [String: Any] = ["schema_version": 2, "proxy_host": "studio.example.com", "proxy_port": 443,
            "username": "synthetic-client-0001", "secret": String(repeating: "a", count: 64),
            "controller_address": "https://192.168.1.10:9443", "controller_certificate_sha256": String(repeating: "b", count: 64),
            "printer_host": "192.168.1.11", "printer_serial_sha256": String(repeating: "c", count: 64)]
        return try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: object))
    }
    func testVersionTwoCannotAccidentallyUseRawCONNECTAgainstCloudflare() throws {
        let route = try route()
        XCTAssertTrue(route.usesWebSocket)
        XCTAssertThrowsError(try route.proxyConfiguration())
        XCTAssertEqual(route.webSocketURL.absoluteString, "wss://studio.example.com:443/studio/v1/stream")
        XCTAssertEqual(try StudioRemoteAccess.decode(JSONEncoder().encode(route)), route)
    }
    func testOnlyThePrinterMonitorTagsTheAdmittedMQTTConnection() throws {
        let route = try route()
        let presence = try XCTUnwrap(StudioMobilePresence.current)
        func normalized(_ target: String, _ monitor: StudioMobilePresence?, auth: String = "Basic local") -> String? {
            let fields = "Host: \(target)\r\nProxy-Authorization: \(auth)\r\nX-Polyform-Device-Class: spoofed\r\n"
            let header = Data("CONNECT \(target) HTTP/1.1\r\n\(fields)\r\n".utf8)
            return StudioWebSocketAdmission.request(header, authorization: "Basic local", route: route,
                                                    monitorPresence: monitor).map { String(decoding: $0, as: UTF8.self) }
        }
        let target = route.printerHost + ":8883"
        let admitted = try XCTUnwrap(normalized(target, presence))
        XCTAssertTrue(admitted.contains("X-Polyform-Device-Class: " + presence.device.rawValue + "\r\n"))
        XCTAssertTrue(admitted.contains("X-Polyform-Mobile-Session: " + presence.session.uuidString.lowercased() + "\r\n"))
        XCTAssertFalse(admitted.contains("spoofed"))
        XCTAssertNil(normalized(target, presence, auth: "wrong"))
        XCTAssertNil(normalized("127.0.0.2:8883", presence))
        for unmarked in [normalized(target, nil), normalized(try XCTUnwrap(route.controllerTarget), presence),
                         normalized(route.printerHost + ":322", presence)] {
            XCTAssertFalse(try XCTUnwrap(unmarked).contains("X-Polyform-"))
        }
        XCTAssertEqual(StudioWebSocketProxy.gatewayProtocols(monitorPresence: nil), ["studio-mac-gateway-3"])
        XCTAssertEqual(StudioWebSocketProxy.gatewayProtocols(monitorPresence: presence),
                       ["studio-mac-gateway-3-" + presence.device.rawValue, "studio-mac-gateway-3"])
    }

    #if targetEnvironment(simulator)
    /// Normal Network.framework HTTPS CONNECT and the app's pinned gateway TLS setup. The fixture
    /// supplies a synthetic printer certificate and two loopback MacGatewayV3 endpoints.
    func testRealPrinterMonitorNegotiatesModernAndLegacyPinnedGateways() async throws {
        guard let config = ProcessInfo.processInfo.environment["STUDIO_MONITOR_GATEWAY_FIXTURE_JSON"] else {
            throw XCTSkip("Requires the disposable loopback MQTT gateway fixture.")
        }
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any])
        let route = try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: try XCTUnwrap(fixture["route"])))
        if fixture["requires_loopback_interface"] as? Bool == true,
           ProcessInfo.processInfo.environment["STUDIO_MONITOR_GATEWAY_LOOPBACK_ONLY"] != "1" {
            throw StudioRemoteAccessError.invalidPairing
        }
        let printerPin = try XCTUnwrap(fixture["printer_certificate_sha256"] as? String)
        XCTAssertEqual(route.schemaVersion, 3)
        // The runner verifies that this private source address belongs to the fixture host and routes via lo0.
        guard route.printerHost == ProcessInfo.processInfo.environment["STUDIO_MONITOR_GATEWAY_ALLOWED_HOST"],
              route.proxyHost == "relay.example.test" else {
            throw StudioRemoteAccessError.invalidPairing
        }
        let presence = try XCTUnwrap(StudioMobilePresence.current)
        let queue = DispatchQueue(label: "org.polyform.test.printer-monitor-gateway")
        for name in ["modern_port", "legacy_port"] {
            let port = try XCTUnwrap((fixture[name] as? NSNumber).flatMap { NWEndpoint.Port(rawValue: $0.uint16Value) })
            if ProcessInfo.processInfo.environment["STUDIO_MONITOR_GATEWAY_PREFLIGHT"] == "1" {
                let tcp = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
                let ready = expectation(description: name + " loopback gateway TCP listener is reachable")
                tcp.stateUpdateHandler = { state in
                    switch state {
                    case .ready: ready.fulfill()
                    case .failed(let error): XCTFail("Loopback gateway TCP preflight: " + error.localizedDescription); ready.fulfill()
                    default: break
                    }
                }
                tcp.start(queue: queue)
                let result = await XCTWaiter.fulfillment(of: [ready], timeout: 5)
                tcp.cancel()
                XCTAssertEqual(result, .completed)
            }
            let monitor = try StudioWebSocketProxy(route: route, monitorPresence: presence)
            let privacy = NWParameters.PrivacyContext(description: "Isolated printer-monitor TLS fixture")
            var proxy = monitor.loopbackConfigurationForTests(port: port)
            if ProcessInfo.processInfo.environment["STUDIO_MONITOR_GATEWAY_MATCH_TARGET"] == "1" {
                proxy.matchDomains = [route.printerHost]
                proxy.excludedDomains = []
            }
            privacy.proxyConfigurations = [proxy]
            let innerTLS = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(innerTLS.securityProtocolOptions, { _, peer, complete in
                let trust = sec_trust_copy_ref(peer).takeRetainedValue()
                let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
                complete(leaf.map { StudioControllerConfiguration.sha256(SecCertificateCopyData($0) as Data) == printerPin } == true)
            }, queue)
            let params = NWParameters(tls: innerTLS, tcp: NWProtocolTCP.Options())
            if ProcessInfo.processInfo.environment["STUDIO_MONITOR_GATEWAY_LOOPBACK_ONLY"] == "1" {
                params.requiredInterfaceType = .loopback
            }
            params.setPrivacyContext(privacy)
            let connection = NWConnection(host: NWEndpoint.Host(route.printerHost), port: 8883, using: params)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready, .failed:
                    connection.requestEstablishmentReport(queue: queue) { report in
                        if let report { print("MONITOR_PROXY configured=\(report.proxyConfigured) used=\(report.usedProxy)") }
                    }
                default: break
                }
            }
            connection.start(queue: queue)
            defer { connection.cancel(); monitor.cancel() }
            func exchange(_ bytes: Data, expected: Data) async throws {
                let reply = expectation(description: name + " authenticated MQTT reply")
                connection.send(content: bytes, completion: .contentProcessed { error in
                    guard error == nil else { XCTFail("Fixture send failed: " + String(describing: error)); reply.fulfill(); return }
                    connection.receive(minimumIncompleteLength: expected.count, maximumLength: expected.count) { data, _, _, error in
                        XCTAssertNil(error)
                        XCTAssertEqual(data, expected)
                        reply.fulfill()
                    }
                })
                let outcome = await XCTWaiter.fulfillment(of: [reply], timeout: 12)
                XCTAssertEqual(outcome, .completed)
                if outcome != .completed { throw StudioRemoteAccessError.proxyUnavailable }
            }
            let connect = try StudioMQTTCodec.connect(clientID: "Studio-monitor-fixture", accessCode: "fixture-code")
            try await exchange(connect, expected: Data([0x20, 2, 0, 0]))
            for _ in 0..<2 {
                try await Task.sleep(for: .milliseconds(1300))
                try await exchange(Data([0xc0, 0]), expected: Data([0xd0, 0]))
            }
        }
    }
    #endif

    func testLocalAdmissionStripsLocalCredentialsAndRestrictsTargets() throws {
        let route = try route()
        func header(_ target: String, auth: String = "Basic local-only", extra: String = "") -> Data {
            Data("CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\nProxy-Authorization: \(auth)\r\n\(extra)\r\n".utf8)
        }
        let data = try XCTUnwrap(StudioWebSocketAdmission.request(header("192.168.1.10:9443"), authorization: "Basic local-only", route: route))
        let text = try XCTUnwrap(String(data: data, encoding: .ascii))
        XCTAssertFalse(text.contains("local-only"))
        XCTAssertTrue(text.contains(StudioWebSocketProxy.authorization(route.username, route.secret)))
        XCTAssertNotNil(StudioWebSocketAdmission.request(header("192.168.1.11:8883"), authorization: "Basic local-only", route: route))
        // The printer's camera (RTSPS) for the direct camera away from home.
        XCTAssertNotNil(StudioWebSocketAdmission.request(header("192.168.1.11:322"), authorization: "Basic local-only", route: route))
        for target in ["192.168.1.11:22", "192.168.1.10:80", "8.8.8.8:443", "localhost:9443", "192.168.1.10:322", "192.168.1.11:6000"] {
            XCTAssertNil(StudioWebSocketAdmission.request(header(target), authorization: "Basic local-only", route: route))
        }
        for extra in ["Content-Length: 0\r\n", "Transfer-Encoding: chunked\r\n", "Proxy-Authorization: duplicate\r\n", "X: a\u{00}b\r\n"] {
            XCTAssertNil(StudioWebSocketAdmission.request(header("192.168.1.10:9443", extra: extra), authorization: "Basic local-only", route: route))
        }
        XCTAssertNil(StudioWebSocketAdmission.request(header("192.168.1.10:9443", auth: "Basic wrong"), authorization: "Basic local-only", route: route))
    }
    func testVersionTwoPreservesExistingBonjourControllerPairing() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(route())) as? [String: Any])
        object["controller_address"] = "https://test-mac.local:9443"
        let pairing = try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: object))
        XCTAssertTrue(pairing.permittedTargets.contains("test-mac.local:9443"))
        for host in ["public.example", "test-mac.local.evil.test", "bad..local"] {
            object["controller_address"] = "https://\(host):9443"
            XCTAssertThrowsError(try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: object)))
        }
    }

    func testAsyncListenerStartsWithoutBlockingMainActorAndCancelCannotReopen() async throws {
        let bridge = try StudioWebSocketProxy(route: route())
        let configuration = try await bridge.configuration()
        XCTAssertFalse(configuration.allowFailover)
        bridge.cancel()
        do { _ = try await bridge.configuration(); XCTFail("Cancelled bridge reopened") } catch { }
    }
    func testCancelledStartupDoesNotLeaveListenerReady() async throws {
        let bridge = try StudioWebSocketProxy(route: route())
        bridge.cancel()
        do { _ = try await bridge.configuration(); XCTFail("Cancelled startup opened listener") } catch { }
    }
}

@MainActor final class StudioWebSocketWindowTests: XCTestCase {
    func testNegotiatedProtocolSetsTheWindow() {
        XCTAssertEqual(StudioWebSocketWindow.offeredProtocols, "studio-stream-v2, studio-stream-v1")
        XCTAssertEqual(StudioWebSocketWindow.limit(forProtocol: "studio-stream-v1"), 1)
        XCTAssertEqual(StudioWebSocketWindow.limit(forProtocol: "studio-stream-v2"), 8)
        XCTAssertEqual(StudioWebSocketWindow.limit(forProtocol: "studio-stream-auth-v3"), 8)
        // A whole window of full frames must fit in what the socket may hold unread: the camera
        // away from home failed with "Message too long" when this was one frame (12 Nov 2026).
        XCTAssertGreaterThanOrEqual(StudioWebSocketWindow.receiveBufferBytes, 8 * StudioWebSocketWindow.frameBytes)
        XCTAssertNotNil(StudioWebSocketFrame.decode(Data([0, 0, 0, 0, 1]) + Data(count: StudioWebSocketWindow.frameBytes - 5)))
        XCTAssertNil(StudioWebSocketFrame.decode(Data([0, 0, 0, 0, 1]) + Data(count: StudioWebSocketWindow.frameBytes - 4)))
        for name in [nil, "", "studio-stream-v3", "studio-stream-v2, studio-stream-v1"] as [String?] {
            XCTAssertNil(StudioWebSocketWindow.limit(forProtocol: name))
        }
    }
    func testVersionOneStaysStopAndWait() {
        var window = StudioWebSocketWindow(limit: 1)
        XCTAssertEqual(window.send(), 1); XCTAssertFalse(window.hasRoom); XCTAssertNil(window.send())
        XCTAssertFalse(window.acknowledge(2)); XCTAssertTrue(window.acknowledge(1))
        XCTAssertTrue(window.idle); XCTAssertEqual(window.send(), 2)
    }
    func testVersionTwoKeepsEightInFlightWithOrderedAcks() {
        var window = StudioWebSocketWindow(limit: 8)
        for expected in 1...8 { XCTAssertEqual(window.send(), UInt32(expected)) }
        XCTAssertEqual(window.inFlight, 8); XCTAssertNil(window.send(), "A ninth frame waits for an ACK")
        XCTAssertFalse(window.acknowledge(2), "ACKs are strictly in order")
        XCTAssertTrue(window.acknowledge(1)); XCTAssertEqual(window.send(), 9)
        for sequence in 2...9 { XCTAssertTrue(window.acknowledge(UInt32(sequence))) }
        XCTAssertTrue(window.idle); XCTAssertFalse(window.acknowledge(10), "No ACK for an unsent frame")
    }
}

@MainActor final class StudioWebSocketFrameTests: XCTestCase {
    func testWireEncodingAndMalformedFrames() throws {
        let frame = StudioWebSocketFrame.data(Data([4, 5]), sequence: 1)
        XCTAssertEqual(Array(frame), [0, 0, 0, 0, 1, 4, 5])
        let decoded = try XCTUnwrap(StudioWebSocketFrame.decode(frame))
        XCTAssertEqual(decoded.sequence, 1); XCTAssertEqual(decoded.payload, Data([4, 5]))
        for bytes in [Data(), Data([0, 0, 0, 0, 0, 1]), Data([1, 0, 0, 0, 1, 1]),
                      Data([2, 0, 0, 0, 1]), Data(repeating: 0, count: 65537)] {
            XCTAssertNil(StudioWebSocketFrame.decode(bytes))
        }
    }
}

/// Explicitly provisioned public-endpoint checks, including upload-only acceptance.
/// No Store, job POST, package preparation, printer actuation or Keychain mutation.
@MainActor final class StudioPublicRemoteReadTests: XCTestCase {
    @MainActor private final class StatusObservation {
        var finished = false
        var received = false
        var failure: String?
    }
    private func fixture() throws -> (StudioRemoteAccess, StudioControllerConfiguration, String, UUID) {
        guard let path = ProcessInfo.processInfo.environment["STUDIO_PUBLIC_REMOTE_FIXTURE"] else {
            throw XCTSkip("Requires the owner's explicit read-only public relay fixture")
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        let route = try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: try XCTUnwrap(object["route"])))
        let certificate = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(object["certificate_der"] as? String)))
        let config = try StudioControllerConfiguration(address: route.controllerAddress, certificate: certificate, fingerprint: route.controllerCertificateSHA256)
        return (route, config, try XCTUnwrap(object["token"] as? String), try XCTUnwrap(UUID(uuidString: try XCTUnwrap(object["controller_id"] as? String))))
    }
    func testPublicRelayReadOnlyControllerAndReconnect() async throws {
        let (route, config, token, identity) = try fixture()
        for _ in 0..<3 {
            let client = try await StudioControllerClient.paired(configuration: config, token: token, remoteAccess: route)
            do {
                let health = try await client.health(); XCTAssertEqual(health.controller_id, identity)
                let status = try await client.status(); XCTAssertEqual(status.controller_id, identity)
                XCTAssertFalse(status.capabilities["print"] ?? false)
                client.invalidate()
            } catch { client.invalidate(); throw error }
        }
    }
    func testPublicRelayWrongGatewayCredentialCannotFallBackToLocalController() async throws {
        let (route, config, token, _) = try fixture()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(route)) as? [String: Any])
        object["secret"] = String(repeating: "0", count: 64)
        let wrong = try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: object))
        let client = try await StudioControllerClient.paired(configuration: config, token: token, remoteAccess: wrong)
        defer { client.invalidate() }
        do { _ = try await client.health(); XCTFail("Credential failure fell back to reachable local controller") } catch { }
    }
    func testPublicRelayCannotReplaceControllerCertificate() async throws {
        let (route, _, token, _) = try fixture()
        let cert = StudioControllerTestFixture.certificate
        let config = try StudioControllerConfiguration(address: route.controllerAddress, certificate: cert,
            fingerprint: StudioControllerConfiguration.sha256(cert))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(route)) as? [String: Any])
        object["controller_certificate_sha256"] = config.certificateSHA256
        let wrong = try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: object))
        let client = try await StudioControllerClient.paired(configuration: config, token: token, remoteAccess: wrong)
        defer { client.invalidate() }
        do { _ = try await client.health(); XCTFail("Inner certificate substitution was accepted") } catch { }
    }
    func testPublicRelayReceivesActualPrinterStatus() async throws {
        let (route, _, _, _) = try fixture()
        guard let path = ProcessInfo.processInfo.environment["STUDIO_PUBLIC_REMOTE_FIXTURE"] else { throw XCTSkip("No owner fixture") }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        guard let printer = object["printer"] as? [String: String],
              let host = printer["host"], let serial = printer["serial"], let access = printer["accessCode"] else {
            throw XCTSkip("No owner-authorized read-only printer fixture")
        }
        try route.validate(printerHost: host, serial: serial)
        let connection = StudioLANConnection(remoteAccess: route)
        let completed = expectation(description: "Verified printer status received through public relay")
        let observation = StatusObservation()
        connection.connect(host: host, serial: serial, accessCode: access) { event in
            Task { @MainActor in
                guard !observation.finished else { return }
                switch event {
                case .message(let bytes):
                    if let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                       let report = value["print"] as? [String: Any], !report.isEmpty {
                        observation.received = true
                        observation.finished = true
                        completed.fulfill()
                    }
                case .failed(let message), .interrupted(let message):
                    observation.failure = message
                    observation.finished = true
                    completed.fulfill()
                default: break
                }
            }
        }
        defer { observation.finished = true; connection.disconnect() }
        await fulfillment(of: [completed], timeout: 40)
        XCTAssertTrue(observation.received, observation.failure ?? "No authenticated live printer status arrived")
    }
    func testPublicRelayUploadsOneSlicedPackageWithoutSubmittingJob() async throws {
        let (route, config, token, _) = try fixture()
        guard let path = ProcessInfo.processInfo.environment["STUDIO_PUBLIC_REMOTE_FIXTURE"] else { throw XCTSkip("No owner fixture") }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        guard let file = object["upload_file"] as? String,
              let sha = object["upload_sha256"] as? String,
              let count = object["upload_bytes"] as? Int64 else { throw XCTSkip("No upload-only fixture") }
        let source = URL(fileURLWithPath: file)
        let bytes = try Data(contentsOf: source)
        XCTAssertEqual(Int64(bytes.count), count)
        XCTAssertEqual(StudioControllerConfiguration.sha256(bytes), sha)
        let client = try await StudioControllerClient.paired(configuration: config, token: token, remoteAccess: route)
        defer { client.invalidate() }
        let health = try await client.status(); XCTAssertFalse(health.capabilities["print"] ?? false)
        let id = UUID(), started = ProcessInfo.processInfo.systemUptime
        let result = try await client.upload(file: source, id: id, sha256: sha, byteCount: count)
        XCTAssertEqual(result.artifact_id, id); XCTAssertEqual(result.sha256, sha); XCTAssertEqual(result.byte_count, count)
        let receipt: [String: Any] = ["artifact_id": id.uuidString.lowercased(), "sha256": sha,
            "byte_count": count, "upload_seconds": ProcessInfo.processInfo.systemUptime - started,
            "job_posts": 0, "printer_commands": 0]
        try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
            .write(to: URL(fileURLWithPath: path + ".upload-receipt.json"), options: .atomic)
    }
}
