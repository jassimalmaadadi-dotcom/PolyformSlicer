import CryptoKit
import Foundation
import Network
import os
import Security

enum StudioRemoteAccessError: LocalizedError {
    case invalidPairing, unavailable, credentialReadFailed, differentPrinter, pairingUpgradeRequired, proxyUnavailable
    var errorDescription: String? {
        switch self {
        case .pairingUpgradeRequired: return "Update Polyform Slicer Companion on your computer. In the app, open Connection, choose Reset connection and pair your computer again. This older pairing cannot protect the computer gateway credential from the relay."
        case .invalidPairing: return "This pairing file is invalid. Import the file made by Polyform Slicer Companion on your computer."
        case .unavailable, .credentialReadFailed:
            return "Saved remote access could not be opened. Unlock the " + StudioDeviceWord.name + ", then check Remote access in printer settings."
        case .proxyUnavailable: return "The remote connection couldn't start."
        case .differentPrinter: return "Remote access was paired with a different printer or Mac. Check Remote access in printer settings."
        }
    }
}

/// An HTTPS CONNECT route, independent of the existing printer/controller
/// identity and command ledger. Inner TLS and certificate checks stay intact.
/// The entire record, including the relay credential, lives only in Keychain.
struct StudioRemoteAccess: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let proxyHost: String
    let proxyPort: UInt16
    let username: String
    let secret: String
    let controllerAddress: String
    let controllerCertificateSHA256: String
    let printerHost: String
    let printerSerialSHA256: String
    var relayUsername: String? = nil
    var relaySecret: String? = nil
    var gatewayCertificatePEM: String? = nil

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion = "schema_version", proxyHost = "proxy_host", proxyPort = "proxy_port"
        case username, secret, controllerAddress = "controller_address"
        case controllerCertificateSHA256 = "controller_certificate_sha256"
        case printerHost = "printer_host", printerSerialSHA256 = "printer_serial_sha256"
        case relayUsername = "relay_username", relaySecret = "relay_secret", gatewayCertificatePEM = "gateway_certificate_pem"
    }

    static func decode(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= 8192,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == Set(CodingKeys.allCases.map(\.rawValue)).subtracting(
                (object["schema_version"] as? Int) == 3 ? [] : ["relay_username", "relay_secret", "gateway_certificate_pem"]),
              let value = try? JSONDecoder().decode(Self.self, from: data), value.isValid else {
            throw StudioRemoteAccessError.invalidPairing
        }
        return value
    }

    var isValid: Bool {
        let hex: (String) -> Bool = { value in
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        let labels = proxyHost.split(separator: ".", omittingEmptySubsequences: false)
        let validHost = proxyHost.utf8.count <= 253 && labels.count >= 2 && labels.allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-" &&
            $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        } && labels.last!.utf8.contains { (97...122).contains($0) }
        let userOK = (16...64).contains(username.utf8.count) && username.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45
        }
        guard [1, 2, 3].contains(schemaVersion), validHost, [443, 8443, 10000].contains(proxyPort), userOK,
              hex(secret), hex(controllerCertificateSHA256), hex(printerSerialSHA256),
              let address = URLComponents(string: controllerAddress), address.scheme == "https",
              let host = address.host,
              Self.privateIPv4(host) || (schemaVersion >= 2 && Self.pairedLocalName(host)), Self.privateIPv4(printerHost),
              address.user == nil, address.password == nil, address.query == nil, address.fragment == nil,
              address.path.isEmpty || address.path == "/",
              (1...65535).contains(address.port ?? 443) else { return false }
        if schemaVersion == 3 {
            guard let relayUsername, let relaySecret, let gatewayCertificatePEM,
                  (16...64).contains(relayUsername.utf8.count),
                  relayUsername.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  hex(relaySecret), relaySecret != secret, relayUsername != username,
                  !gatewayCertificatePEM.contains("PRIVATE KEY"),
                  (try? gatewayTLSConfiguration()) != nil else { return false }
        } else if relayUsername != nil || relaySecret != nil || gatewayCertificatePEM != nil { return false }
        return true
    }

    /// The paired controller certificate also identifies the Mac gateway TLS
    /// endpoint. Relay TLS is a separate public-server trust decision.
    func gatewayTLSConfiguration() throws -> StudioControllerConfiguration {
        guard schemaVersion == 3, let gatewayCertificatePEM else { throw StudioRemoteAccessError.invalidPairing }
        return try StudioControllerConfiguration(address: controllerAddress,
            certificate: Data(gatewayCertificatePEM.utf8), fingerprint: controllerCertificateSHA256)
    }

    private static func privateIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let numbers = parts.compactMap { UInt8($0) }
        guard numbers.count == 4, zip(parts, numbers).allSatisfy({ String($0.1) == $0.0 }) else { return false }
        return numbers[0] == 10 || numbers[0] == 127 ||
            (numbers[0] == 172 && (16...31).contains(numbers[1])) || (numbers[0] == 192 && numbers[1] == 168)
    }

    private static func pairedLocalName(_ host: String) -> Bool {
        host.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.local$"#, options: .regularExpression) != nil
    }

    func validate(controller: StudioControllerConfiguration) throws {
        guard isValid, controller.baseURL.absoluteString == controllerAddress,
              controller.certificateSHA256 == controllerCertificateSHA256 else {
            throw StudioRemoteAccessError.differentPrinter
        }
    }
    func validate(printerHost host: String, serial: String) throws {
        guard isValid, host == printerHost,
              StudioControllerConfiguration.sha256(Data(serial.utf8)) == printerSerialSHA256 else {
            throw StudioRemoteAccessError.differentPrinter
        }
    }
    /// The paired route may carry this printer: the one the Mac was set up for, or a
    /// further printer of this iPad's list (the Mac pipes those once the iPad has
    /// registered them). The printer's own certificate and access code are still
    /// checked end to end by the caller's TLS session; this only picks the route.
    func carries(printerHost host: String, serial: String) throws {
        if (try? validate(printerHost: host, serial: serial)) != nil { return }
        guard isValid, StudioFurtherPrinterRegistry.shared.contains(host: host, serial: serial) else {
            throw StudioRemoteAccessError.differentPrinter
        }
    }
    func proxyConfiguration() throws -> ProxyConfiguration {
        guard isValid, !usesWebSocket, let port = NWEndpoint.Port(rawValue: proxyPort) else { throw StudioRemoteAccessError.invalidPairing }
        let tls = NWProtocolTLS.Options()
        // Outer TLS uses system certificate/hostname verification; inner TLS
        // continues to verify the paired controller leaf or Bambu printer CA.
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: .init(proxyHost), port: port), tlsOptions: tls)
        proxy.allowFailover = false
        proxy.applyCredential(username: username, password: secret)
        return proxy
    }

    /// Version 1 remains HTTPS CONNECT. Version 2 is an authenticated WSS
    /// carrier at a fixed path; pairing cannot supply arbitrary URLs or headers.
    var usesWebSocket: Bool { schemaVersion >= 2 }
    var requiresPairingUpgrade: Bool { schemaVersion == 2 }
    var webSocketURL: URL {
        var url = URLComponents(); url.scheme = "wss"; url.host = proxyHost
        url.port = Int(proxyPort); url.path = schemaVersion == 3 ? "/studio/v3/stream" : "/studio/v1/stream"
        return url.url!
    }
    var permittedTargets: Set<String> {
        guard let controllerTarget else { return [] }
        // The printer's MQTT and, for the direct camera away from home, its RTSPS port.
        return [controllerTarget, "\(printerHost):8883", "\(printerHost):322"]
    }
    /// The paired controller as a CONNECT target (`host:port`).
    var controllerTarget: String? {
        guard let url = URLComponents(string: controllerAddress), let host = url.host else { return nil }
        return "\(host):\(url.port ?? 443)"
    }
}

enum StudioRemoteAccessKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "org.polyform.Studio.remote-access", kSecAttrAccount as String: "paired-route-v1"]
    }
    static func read() throws -> StudioRemoteAccess? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if status == errSecInteractionNotAllowed { throw StudioRemoteAccessError.unavailable }
        guard status == errSecSuccess else { throw StudioRemoteAccessError.credentialReadFailed }
        guard let data = result as? Data else { throw StudioRemoteAccessError.invalidPairing }
        return try StudioRemoteAccess.decode(data)
    }
    static func save(_ value: StudioRemoteAccess) throws {
        let data = try JSONEncoder().encode(value)
        _ = try StudioRemoteAccess.decode(data)
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var q = query; attributes.forEach { q[$0.key] = $0.value }
            guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw StudioRemoteAccessError.unavailable }
        } else if status != errSecSuccess { throw StudioRemoteAccessError.unavailable }
    }
    static func remove() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw StudioRemoteAccessError.unavailable }
    }
}

final class StudioRemoteAccessUnavailableTransport: StudioLANTransport {
    let usesRemoteAccess = true
    private let error: StudioRemoteAccessError
    init(error: StudioRemoteAccessError = .unavailable) { self.error = error }
    var credentialAccessUnavailable: Bool {
        if case .unavailable = error { return true }
        return false
    }
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        event(.failed(error.localizedDescription))
    }
    func disconnect() {}
    func requestFullStatus() {}
}

/// A private per-client HTTP CONNECT listener. Only the outer carrier changes;
/// URLSession / Network.framework still negotiate and validate the inner TLS.
final class StudioWebSocketProxy: @unchecked Sendable {
    private let pairingGeneration = StudioPairAgain.currentGeneration
    private let queue = DispatchQueue(label: "org.polyform.studio.remote.websocket")
    private let route: StudioRemoteAccess
    private let monitorPresence: StudioMobilePresence?
    private let username = UUID().uuidString.lowercased()
    private let secret = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    /// Only this proxy's internal direct-link signaling client knows it; it is
    /// never part of a ProxyConfiguration, so no other client can signal.
    private let signalingAuthorization = StudioWebSocketProxy.authorization("direct",
        UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
    private var listener: NWListener?
    private var port: NWEndpoint.Port?
    private var stopped = false
    private var waiters: [(Result<ProxyConfiguration, Error>) -> Void] = []
    private var streams: [UUID: StudioWebSocketStream] = [:]
    private var startupTimeout: DispatchWorkItem?
    /// This proxy's hold on the pairing's shared direct link (nil when off).
    private var direct: StudioDirectLink.Lease?

    /// Told when the Mac's own certificate is refused (set before `start` or `configuration`).
    var gatewayVerdict: StudioTrustVerdict?
    init(route: StudioRemoteAccess, monitorPresence: StudioMobilePresence? = nil) throws {
        self.monitorPresence = monitorPresence
        guard route.isValid, route.usesWebSocket else { throw StudioRemoteAccessError.invalidPairing }
        // Transition: an iPad that still holds its original pairing keeps using
        // it, so the app, the Mac and the relay can be updated on different
        // days. Remote access shows "Pairing update needed" until it is paired
        // again (`requiresPairingUpgrade`); a v3 pairing never falls back.
        self.route = route
    }

    func configuration() async throws -> ProxyConfiguration {
        let result = try await withCheckedThrowingContinuation { continuation in
            start { continuation.resume(with: $0) }
        }
        try Task.checkCancellation()
        return result
    }

    func start(_ completion: @escaping @Sendable (Result<ProxyConfiguration, Error>) -> Void) {
        queue.async { [self] in
            guard !self.stopped else { completion(.failure(StudioRemoteAccessError.proxyUnavailable)); return }
            if let port = self.port { completion(.success(self.configuration(port))); return }
            self.waiters.append(completion)
            guard self.listener == nil else { return }
            do {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                let listener = try NWListener(using: parameters)
                self.listener = listener
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self, !self.stopped else { return }
                    switch state {
                    case .ready:
                        guard let port = self.listener?.port else { self.stopOnQueue(); return }
                        self.port = port; self.startupTimeout?.cancel(); self.startupTimeout = nil
                        self.takeDirectLease()
                        let callbacks = self.waiters; self.waiters.removeAll()
                        callbacks.forEach { $0(.success(self.configuration(port))) }
                    case .failed, .cancelled: self.stopOnQueue()
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self, !self.stopped, self.streams.count < 8 else { connection.cancel(); return }
                    // A proxy that started while the owner's switch was off takes
                    // its hold with its first stream after the switch is on again.
                    if self.direct == nil { self.takeDirectLease() }
                    let id = UUID()
                    let stream = StudioWebSocketStream(connection: connection, route: self.route, pairingGeneration: self.pairingGeneration,
                        monitorPresence: self.monitorPresence, localAuthorization: Self.authorization(self.username, self.secret),
                        signalingAuthorization: self.signalingAuthorization, direct: self.direct, queue: self.queue) { [weak self] in
                            self?.streams.removeValue(forKey: id)
                        }
                    self.streams[id] = stream
                    stream.start()
                }
                let timeout = DispatchWorkItem { [weak self] in self?.stopOnQueue() }
                self.startupTimeout = timeout
                self.queue.asyncAfter(deadline: .now() + 5, execute: timeout)
                listener.start(queue: self.queue)
            } catch { self.stopOnQueue() }
        }
    }

    /// Starts one direct-link attempt per pairing, signaled through this
    /// listener. Nil while the owner's switch is off. On `queue`.
    private func takeDirectLease() {
        guard let port, !stopped, route.schemaVersion != 3 else { return }
        direct = StudioDirectLink.lease(for: route, signaler: .init(port: port, authorization: signalingAuthorization))
    }

    static func authorization(_ username: String, _ secret: String) -> String {
        "Basic " + Data("\(username):\(secret)".utf8).base64EncodedString()
    }

    /// Legacy gateways select the ordinary protocol. Only a dedicated printer monitor offers a class.
    static func gatewayProtocols(monitorPresence: StudioMobilePresence?) -> [String] {
        let standard = "studio-mac-gateway-3"
        guard let monitorPresence else { return [standard] }
        return [standard + "-" + monitorPresence.device.rawValue, standard]
    }

    #if targetEnvironment(simulator)
    /// Exercise the same pinned v3 TLS proxy against a disposable loopback gateway.
    func loopbackConfigurationForTests(port: NWEndpoint.Port) -> ProxyConfiguration { configuration(port) }
    #endif

    private func configuration(_ port: NWEndpoint.Port) -> ProxyConfiguration {
        if route.schemaVersion == 3 {
            // Network.framework negotiates Mac TLS through this opaque byte
            // carrier before it sends the CONNECT credentials. The local
            // listener and public relay see ciphertext only.
            let tls = NWProtocolTLS.Options()
            let paired = try! route.gatewayTLSConfiguration() // validated by init
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, paired.baseURL.host!)
            for name in Self.gatewayProtocols(monitorPresence: monitorPresence) {
                sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, name)
            }
            let verdict = gatewayVerdict
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, peerTrust, complete in
                let trust = sec_trust_copy_ref(peerTrust).takeRetainedValue()
                let accepted = StudioControllerTrust.evaluate(trust, configuration: paired)
                if !accepted { verdict?.reject() }
                complete(accepted)
            }, queue)
            var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port), tlsOptions: tls)
            proxy.allowFailover = false
            proxy.applyCredential(username: route.username, password: route.secret)
            return proxy
        }
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
        proxy.allowFailover = false; proxy.applyCredential(username: username, password: secret)
        return proxy
    }
    func cancel() { queue.async { self.stopOnQueue() } }
    private func stopOnQueue() {
        guard !stopped else { return }; stopped = true
        startupTimeout?.cancel(); startupTimeout = nil
        listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil
        listener?.cancel(); listener = nil; port = nil
        // Other proxies may still use the shared link; it idles out after the last.
        direct?.end(); direct = nil
        let active = Array(streams.values); streams.removeAll(); active.forEach { $0.close() }
        let callbacks = waiters; waiters.removeAll()
        callbacks.forEach { $0(.failure(StudioRemoteAccessError.proxyUnavailable)) }
    }
    deinit { startupTimeout?.cancel(); listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel() }
}

/// Pure bounded admission also used by the wire tests. Never forward local auth.
/// The direct-link signaling target is admitted only with `signaling`, the
/// proxy's internal credential, and only it forwards a `Studio-Direct-Offer`.
enum StudioWebSocketAdmission {
    static func request(_ header: Data, authorization: String, route: StudioRemoteAccess, signaling: String? = nil,
                        monitorPresence: StudioMobilePresence? = nil) -> Data? {
        guard header.count <= 8192, let text = String(data: header, encoding: .ascii),
              text.hasSuffix("\r\n\r\n") else { return nil }
        let lines = String(decoding: header.dropLast(4), as: UTF8.self).components(separatedBy: "\r\n")
        guard lines.count <= 33, let first = lines.first else { return nil }
        let fields = first.components(separatedBy: " ")
        let signals = fields.count == 3 && fields[1] == StudioDirectLink.signalingTarget
        guard fields.count == 3, fields[0] == "CONNECT", fields[2] == "HTTP/1.1",
              signals ? signaling != nil : route.permittedTargets.contains(fields[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = String(line[..<colon]).lowercased()
            let raw = line[line.index(after: colon)...]
            guard !name.isEmpty, name.utf8.allSatisfy({ (97...122).contains($0) || $0 == 45 }),
                  raw.utf8.allSatisfy({ (32...126).contains($0) }), headers[name] == nil else { return nil }
            headers[name] = raw.trimmingCharacters(in: .whitespaces)
        }
        guard headers["proxy-authorization"] == (signals ? signaling : authorization),
              headers["host"] == nil || headers["host"] == fields[1],
              headers["content-length"] == nil, headers["transfer-encoding"] == nil else { return nil }
        var additionalHeaders = ""
        if signals {
            guard let value = headers["studio-direct-offer"], StudioDirectBase64URL.isWellFormed(value, limit: 2048) else { return nil }
            additionalHeaders = "Studio-Direct-Offer: \(value)\r\n"
        }
        if let monitorPresence, fields[1] == "\(route.printerHost):8883" {
            additionalHeaders += "X-Polyform-Device-Class: \(monitorPresence.device.rawValue)\r\n"
            additionalHeaders += "X-Polyform-Mobile-Session: \(monitorPresence.session.uuidString.lowercased())\r\n"
        }
        return normalized(target: fields[1], route: route, extra: additionalHeaders)
    }
    /// The normalized CONNECT to the paired controller, exactly as the relay
    /// would send it: the direct link's trust check (the Mac trusts a new link
    /// once one of its streams gets the gateway's 200).
    static func controllerRequest(route: StudioRemoteAccess) -> Data? {
        guard route.isValid, let target = route.controllerTarget else { return nil }
        return normalized(target: target, route: route)
    }
    private static func normalized(target: String, route: StudioRemoteAccess, extra: String = "") -> Data {
        Data("CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\nProxy-Authorization: \(StudioWebSocketProxy.authorization(route.username, route.secret))\r\n\(extra)\r\n".utf8)
    }
    /// The signaling request always rides the WebSocket relay.
    static func isSignaling(_ request: Data) -> Bool {
        request.starts(with: Data("CONNECT \(StudioDirectLink.signalingTarget) ".utf8))
    }
}

/// Diagnostics builds only: relay timing for one stream, logged every five
/// seconds while data arrives — frames and bytes from the peer, the longest
/// gap between them, and how long the local write and its ACK took.
struct StudioRelayStreamMeter {
    #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    private var windowStart = ProcessInfo.processInfo.systemUptime
    private var lastArrival: TimeInterval?
    private var frames = 0, bytes = 0, longestGap = 0.0, longestWrite = 0.0, longestAck = 0.0

    mutating func arrived(_ count: Int, at now: TimeInterval) {
        frames += 1; bytes += count
        if let lastArrival { longestGap = max(longestGap, now - lastArrival) }
        lastArrival = now
    }
    mutating func wrote(since start: TimeInterval, at now: TimeInterval) { longestWrite = max(longestWrite, now - start) }
    mutating func acked(since start: TimeInterval, at now: TimeInterval) { longestAck = max(longestAck, now - start) }
    mutating func report(at now: TimeInterval, port: String, window: Int) -> String? {
        let span = now - windowStart
        guard span >= 5 else { return nil }
        defer { windowStart = now; frames = 0; bytes = 0; longestGap = 0; longestWrite = 0; longestAck = 0 }
        guard frames > 0 else { return nil }
        return String(format: "Relay stream pace: port=%@ window=%d frames=%d kbps=%.0f avgFrameKB=%.1f longestGapMs=%.0f longestWriteMs=%.0f longestAckMs=%.0f",
                      port, window, frames, Double(bytes) * 8 / span / 1000, Double(bytes) / Double(frames) / 1024,
                      longestGap * 1000, longestWrite * 1000, longestAck * 1000)
    }
    #else
    mutating func arrived(_ count: Int, at now: TimeInterval) {}
    mutating func wrote(since start: TimeInterval, at now: TimeInterval) {}
    mutating func acked(since start: TimeInterval, at now: TimeInterval) {}
    mutating func report(at now: TimeInterval, port: String, window: Int) -> String? { nil }
    #endif
}

private final class StudioWebSocketStream: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let connection: NWConnection
    private let pairingGeneration: UUID
    private let route: StudioRemoteAccess
    private let monitorPresence: StudioMobilePresence?
    private let localAuthorization: String
    private let signalingAuthorization: String?
    private let direct: StudioDirectLink.Lease?
    /// Set when this stream rides the shared direct link instead of the relay.
    private var tunnel: StudioDirectTunnel?
    private let queue: DispatchQueue
    private let finished: () -> Void
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var header = Data()
    private var pendingLocal = Data()
    private var remoteHeader = Data()
    private var normalizedRequest = Data()
    private var established = false
    private var localStarted = false
    /// Offer v2 first; a relay that predates it answers 403, and this stream
    /// then retries once offering only v1 (no application bytes were sent).
    private var offersVersionTwo = true
    private var opened = false
    private var receiveSequence: UInt32 = 0
    /// Outbound frames in flight: one for v1, eight for a v2 stream.
    private var outbound = StudioWebSocketWindow(limit: 1)
    /// Resumes local reading once an ACK frees room in the window.
    private var resumeWhenAcked: (() -> Void)?
    /// The local side ended: close only after every sent frame is acknowledged.
    private var finishing = false
    private var closed = false
    private var timer: DispatchSourceTimer?
    private var lastProgress = ProcessInfo.processInfo.systemUptime
    private var byteBudget = StudioRelayByteBudget()
    private var meter = StudioRelayStreamMeter()
    private var targetPort = "?"
    private static let log = Logger(subsystem: "org.polyform.Studio", category: "remote-relay")

    init(connection: NWConnection, route: StudioRemoteAccess, pairingGeneration: UUID,
         monitorPresence: StudioMobilePresence?, localAuthorization: String,
         signalingAuthorization: String? = nil, direct: StudioDirectLink.Lease? = nil,
         queue: DispatchQueue, finished: @escaping () -> Void) {
        self.pairingGeneration = pairingGeneration
        self.monitorPresence = monitorPresence
        self.connection = connection; self.route = route; self.localAuthorization = localAuthorization
        self.signalingAuthorization = signalingAuthorization; self.direct = direct
        self.queue = queue; self.finished = finished
    }
    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }
            if case .cancelled = state { self?.close() }
        }
        connection.start(queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if let line = self.meter.report(at: now, port: self.targetPort, window: self.outbound.limit) {
                Self.log.info("\(line, privacy: .public)")
            }
            if StudioRelayLifetime.expired(lastProgress: self.lastProgress, now: now, established: self.established) { self.close() }
        }
        self.timer = timer; timer.resume()
        if route.schemaVersion == 3 { readTLSStart() } else { readHeader() }
    }
    private func readTLSStart() {
        connection.receive(minimumIncompleteLength: 3, maximumLength: 65531) { [weak self] data, _, _, error in
            guard let self, !self.closed else { return }
            // Only a TLS ClientHello enters the v3 carrier. All credential and
            // target validation occurs inside the pinned Mac TLS endpoint.
            guard error == nil, let data, data.count >= 3, data[0] == 22, data[1] == 3 else { self.close(); return }
            self.normalizedRequest = data
            self.openWebSocket()
        }
    }
    private func readHeader() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65531) { [weak self] data, _, eof, error in
            guard let self, !self.closed else { return }
            guard error == nil, let data, !data.isEmpty else { self.close(); return }
            self.header.append(data)
            if let delimiter = self.header.range(of: Data("\r\n\r\n".utf8)) {
                guard delimiter.upperBound <= 8192,
                      let request = StudioWebSocketAdmission.request(self.header.prefix(delimiter.upperBound),
                            authorization: self.localAuthorization, route: self.route,
                            signaling: self.signalingAuthorization, monitorPresence: self.monitorPresence) else {
                    self.reject(); return
                }
                self.normalizedRequest = request
                if let target = String(decoding: request.prefix(128), as: UTF8.self).split(separator: " ").dropFirst().first,
                   let port = target.split(separator: ":").last { self.targetPort = String(port) }
                self.pendingLocal = self.header.suffix(from: delimiter.upperBound); self.header.removeAll()
                self.chooseCarrier()
            } else if self.header.count >= 8192 || eof { self.reject() }
            else { self.readHeader() }
        }
    }
    private func reject() {
        connection.send(content: Data("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Studio\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { [weak self] _ in self?.close() })
    }
    /// A direct QUIC stream when the shared link is ready (or becomes ready
    /// within a few seconds), otherwise the WebSocket relay exactly as before.
    /// Signaling itself always rides the relay.
    private func chooseCarrier() {
        guard let direct, !StudioWebSocketAdmission.isSignaling(normalizedRequest) else { openWebSocket(); return }
        direct.tunnel(for: connection, queue: queue) { [weak self] tunnel in
            guard let self, !self.closed else { tunnel?.close(); return }
            if let tunnel { self.carry(tunnel) }
            else if StudioDirectLink.isDirectOnly { self.close() }
            else { self.lastProgress = ProcessInfo.processInfo.systemUptime; self.openWebSocket() }
        }
    }
    private func carry(_ tunnel: StudioDirectTunnel) {
        // Until the Mac's first reply byte the stream keeps the 15 s
        // establishment limit; after it, QUIC keep-alive and its idle timeout
        // bound a dead path (the relay's progress and 30-minute limits belong
        // to the WebSocket carrier).
        self.tunnel = tunnel; lastProgress = ProcessInfo.processInfo.systemUptime
        tunnel.onFirstReply = { [weak self] in
            guard let self, !self.closed else { return }
            self.timer?.cancel(); self.timer = nil; self.established = true
        }
        let bytes = pendingLocal; pendingLocal.removeAll()
        tunnel.start(request: normalizedRequest, pending: bytes) { [weak self] in self?.close() }
    }
    private func openWebSocket() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil
        configuration.urlCache = nil; configuration.httpShouldSetCookies = false
        configuration.proxyConfigurations = []
        configuration.timeoutIntervalForRequest = 15
        // URLSession has a total-resource timer independent of our progress
        // watchdog. Disable that practical age ceiling for long-lived streams.
        configuration.timeoutIntervalForResource = .greatestFiniteMagnitude
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        var request = URLRequest(url: route.webSocketURL)
        guard route.schemaVersion == 3, let relayUsername = route.relayUsername, let relaySecret = route.relaySecret else { close(); return }
        request.setValue(StudioWebSocketProxy.authorization(relayUsername, relaySecret), forHTTPHeaderField: "Authorization")
        request.setValue("studio-stream-auth-v3",
                         forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let socket = session.webSocketTask(with: request)
        // The task counts every byte it is holding for us, not one message: with eight frames
        // in flight a video stream fills it at once and the task fails with EMSGSIZE ("Message
        // too long"). Each frame is still checked against 64 KiB when it is decoded.
        socket.maximumMessageSize = StudioWebSocketWindow.receiveBufferBytes
        self.socket = socket; socket.resume()
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?) {
        queue.async {
            guard !self.closed, webSocketTask === self.socket,
                  protocolName == "studio-stream-auth-v3",
                  let limit = StudioWebSocketWindow.limit(forProtocol: protocolName) else { self.close(); return }
            self.opened = true
            self.outbound = StudioWebSocketWindow(limit: limit)
            self.established = true
            self.readRemote()
            self.send(self.normalizedRequest) { self.beginLocal() }
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let expected = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust &&
            StudioControllerOrigin.hostsMatch(challenge.protectionSpace.host, route.proxyHost)
        completionHandler(expected ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let status = (task.response as? HTTPURLResponse)?.statusCode
        let refused = status == 403
        // 410: the relay no longer has this route (design §4.7). The saved setup stays; the
        // Connection page asks for one new pairing.
        if status == 410, route.schemaVersion == 3 { StudioPairAgain.reportFromAnyThread(.routeGone, generation: pairingGeneration) }
        queue.async {
            // A retired attempt's late callback must not end the retry.
            guard task === self.socket else { return }
            if self.route.schemaVersion != 3, refused, !self.opened, self.offersVersionTwo, !self.closed {
                self.offersVersionTwo = false
                self.socket = nil; self.session?.invalidateAndCancel(); self.session = nil
                self.openWebSocket(); return
            }
            self.close()
        }
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        queue.async { if webSocketTask === self.socket { self.close() } }
    }

    /// Sends one frame; `next` runs at once while the window has room, or
    /// after the ACK that makes room (v1: always after the ACK, as before).
    private func send(_ data: Data, next: @escaping () -> Void) {
        guard !closed, let socket, resumeWhenAcked == nil, !data.isEmpty, data.count <= 65531,
              byteBudget.consumeSent(data.count + 5), let sequence = outbound.send() else { close(); return }
        socket.send(.data(StudioWebSocketFrame.data(data, sequence: sequence))) { [weak self] error in
            guard let self else { return }; self.queue.async {
                if error != nil { self.close() }
            }
        }
        if outbound.hasRoom { next() } else { resumeWhenAcked = next }
    }
    /// Local EOF: the stream ends once the peer acknowledged everything sent.
    private func finishAfterAcks() {
        finishing = true
        if outbound.idle { close() }
    }
    private func acknowledge(_ sequence: UInt32) {
        guard !closed, let socket else { return }
        let start = ProcessInfo.processInfo.systemUptime
        socket.send(.data(StudioWebSocketFrame.ack(sequence))) { [weak self] error in
            guard let self else { return }; self.queue.async {
                guard !self.closed else { return }
                self.meter.acked(since: start, at: ProcessInfo.processInfo.systemUptime)
                if error != nil { self.close() } else { self.readRemote() }
            }
        }
    }
    private func beginLocal() {
        guard established, resumeWhenAcked == nil, outbound.hasRoom, !localStarted, !closed else { return }
        localStarted = true
        if pendingLocal.isEmpty { readLocal() }
        else { let bytes = pendingLocal; pendingLocal.removeAll(); send(bytes) { self.readLocal() } }
    }
    private func readLocal() {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65531) { [weak self] data, _, eof, error in
            guard let self, !self.closed else { return }
            guard error == nil else { self.close(); return }
            guard let data, !data.isEmpty else { if eof { self.finishAfterAcks() } else { self.close() }; return }
            self.send(data) { if eof { self.finishAfterAcks() } else { self.readLocal() } }
        }
    }
    private func readRemote() {
        guard !closed, let socket else { return }
        socket.receive { [weak self] result in
            guard let self else { return }
            self.queue.async { [self] in
                guard !self.closed else { return }
                guard case .success(.data(let frame)) = result, let decoded = StudioWebSocketFrame.decode(frame) else { self.close(); return }
                if decoded.kind == 1 {
                    guard self.outbound.acknowledge(decoded.sequence) else { self.close(); return }
                    self.lastProgress = ProcessInfo.processInfo.systemUptime
                    if self.finishing, self.outbound.idle { self.close(); return }
                    if let next = self.resumeWhenAcked, self.outbound.hasRoom { self.resumeWhenAcked = nil; next() }
                    self.readRemote(); return
                }
                guard self.receiveSequence < UInt32.max, decoded.sequence == self.receiveSequence + 1 else { self.close(); return }
                self.receiveSequence = decoded.sequence
                let bytes = decoded.payload
                guard self.byteBudget.consumeReceived(frame.count) else { self.close(); return }
                self.lastProgress = ProcessInfo.processInfo.systemUptime
                let arrived = self.lastProgress
                self.meter.arrived(bytes.count, at: arrived)
                if !self.established {
                    self.remoteHeader.append(bytes)
                    guard let end = self.remoteHeader.range(of: Data("\r\n\r\n".utf8)) else {
                        if self.remoteHeader.count >= 8192 { self.close() } else { self.acknowledge(decoded.sequence) }; return
                    }
                    guard end.upperBound <= 8192,
                          self.remoteHeader.starts(with: Data("HTTP/1.1 200 Connection Established\r\n".utf8)) else { self.close(); return }
                    let initial = self.remoteHeader; self.remoteHeader.removeAll(); self.established = true
                    self.connection.send(content: initial, completion: .contentProcessed { [weak self] error in
                        guard let self, !self.closed else { return }
                        guard error == nil else { self.close(); return }
                        self.beginLocal()
                        self.acknowledge(decoded.sequence)
                    })
                } else {
                    self.connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
                        guard let self, !self.closed else { return }
                        self.meter.wrote(since: arrived, at: ProcessInfo.processInfo.systemUptime)
                        if error == nil { self.acknowledge(decoded.sequence) } else { self.close() }
                    })
                }
            }
        }
    }
    func close() {
        guard !closed else { return }; closed = true
        timer?.cancel(); timer = nil
        let tunnel = self.tunnel; self.tunnel = nil; tunnel?.close()
        connection.stateUpdateHandler = nil; connection.cancel()
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        session?.invalidateAndCancel(); session = nil
        header.removeAll(); pendingLocal.removeAll(); remoteHeader.removeAll(); normalizedRequest.removeAll(); resumeWhenAcked = nil
        finished()
    }
}

/// Outbound flow control. `studio-stream-v1` is stop-and-wait (one frame in
/// flight); a `studio-stream-v2` stream, chosen by the relay only when both
/// ends offer it, allows eight. ACKs arrive one per frame, strictly in order.
struct StudioWebSocketWindow: Equatable {
    static let offeredProtocols = "studio-stream-v2, studio-stream-v1"
    /// The largest frame on the wire (5 header bytes and the payload).
    static let frameBytes = 65536
    /// Room for a whole window of full frames waiting to be read, twice over: the camera's
    /// stream away from home arrives as up to eight 64 KiB frames at a time.
    static let receiveBufferBytes = 2 * 8 * frameBytes
    static func limit(forProtocol name: String?) -> Int? {
        switch name {
        case "studio-stream-v1": return 1
        case "studio-stream-v2", "studio-stream-auth-v3": return 8
        default: return nil
        }
    }
    let limit: Int
    private(set) var sent: UInt32 = 0
    private(set) var acked: UInt32 = 0
    var inFlight: Int { Int(sent - acked) }
    var hasRoom: Bool { inFlight < limit }
    var idle: Bool { sent == acked }
    /// The next frame's sequence, or nil when the window is full or exhausted.
    mutating func send() -> UInt32? {
        guard hasRoom, sent < UInt32.max else { return nil }
        sent += 1; return sent
    }
    /// Accepts only the ACK for the oldest unacknowledged frame.
    mutating func acknowledge(_ sequence: UInt32) -> Bool {
        guard acked < sent, sequence == acked + 1 else { return false }
        acked = sequence; return true
    }
}

/// Framing bounds relay memory to the negotiated window of outstanding payloads
/// in each direction. ACK is sent only after bytes have drained to the local connection.
enum StudioWebSocketFrame {
    struct Decoded { let kind: UInt8; let sequence: UInt32; let payload: Data }
    private static func prefix(_ kind: UInt8, _ sequence: UInt32) -> Data {
        Data([kind, UInt8(truncatingIfNeeded: sequence >> 24), UInt8(truncatingIfNeeded: sequence >> 16),
              UInt8(truncatingIfNeeded: sequence >> 8), UInt8(truncatingIfNeeded: sequence)])
    }
    static func data(_ payload: Data, sequence: UInt32) -> Data { prefix(0, sequence) + payload }
    static func ack(_ sequence: UInt32) -> Data { prefix(1, sequence) }
    static func decode(_ bytes: Data) -> Decoded? {
        guard (5...65536).contains(bytes.count) else { return nil }
        let array = Array(bytes.prefix(5)); let kind = array[0]
        let sequence = array.dropFirst().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard sequence != 0, (kind == 0 && bytes.count > 5) || (kind == 1 && bytes.count == 5) else { return nil }
        return Decoded(kind: kind, sequence: sequence, payload: Data(bytes.dropFirst(5)))
    }
}

/// Progress, not connection age, bounds a live camera/status relay session.
enum StudioRelayLifetime {
    static func expired(lastProgress: TimeInterval, now: TimeInterval, established: Bool) -> Bool {
        now - lastProgress > (established ? 90 : 15)
    }
}

struct StudioRelayByteBudget {
    static let maximum: UInt64 = 2 * 1024 * 1024 * 1024
    private(set) var sent: UInt64 = 0
    private(set) var received: UInt64 = 0
    mutating func consumeSent(_ count: Int) -> Bool {
        guard count > 0, UInt64(count) <= Self.maximum - sent else { return false }
        sent += UInt64(count); return true
    }
    mutating func consumeReceived(_ count: Int) -> Bool {
        guard count > 0, UInt64(count) <= Self.maximum - received else { return false }
        received += UInt64(count); return true
    }
}

/// The further printers of this iPad's list (`StudioPrinterFleet`), readable from the
/// connection and camera queues. Kept current by the fleet.
final class StudioFurtherPrinterRegistry: @unchecked Sendable {
    static let shared = StudioFurtherPrinterRegistry()
    /// As many as the Mac accepts (controller/further_printers.py MAX_PRINTERS).
    static let limit = 7
    private let lock = NSLock()
    private var entries: Set<String> = []

    func set(_ printers: [(host: String, serial: String)]) {
        let value = Set(printers.map { Self.key(host: $0.host, serial: $0.serial) })
        lock.lock(); entries = value; lock.unlock()
    }
    func contains(host: String, serial: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries.contains(Self.key(host: host, serial: serial))
    }
    private static func key(host: String, serial: String) -> String { host + "\u{1f}" + serial.uppercased() }

    /// A home-network IPv4 address in plain form: what the Mac's pipe accepts.
    static func isHomeAddress(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var bytes: [Int] = []
        for part in parts {
            guard let value = Int(part), (0...255).contains(value), String(value) == part else { return false }
            bytes.append(value)
        }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) || (bytes[0] == 192 && bytes[1] == 168)
    }
}
