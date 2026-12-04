import Foundation
import CoreFoundation
import Network
import StudioPairingCrypto

enum StudioPairingError: Error, LocalizedError, Equatable {
    case invalidInvitation, expired, unavailable, refused, invalidResponse, timedOut, cancelled
    var errorDescription: String? {
        switch self {
        case .invalidInvitation: return "Enter the six-digit code shown in Polyform Slicer Companion."
        case .expired: return "This pairing code expired. Create a new one on your computer."
        case .unavailable: return "Pairing couldn't start. Keep your iPad and computer on the same local network."
        case .refused, .invalidResponse: return "Pairing couldn't be checked. Check the code or create a new one on your computer."
        case .timedOut: return "Pairing took too long. Create a new code on your computer and try again."
        case .cancelled: return "Pairing was canceled."
        }
    }
}
struct StudioPairingSession: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let sessionID: String
    let sixDigitCode: String
    let expiresAt: Int64
    let port: UInt16
    var description: String { "<private Studio pairing session>" }
    var debugDescription: String { description }
}
private enum StudioPairingWire {
    static let maximumPayload = 196_608
    static let handshakeLimit = 2048
    static let setupLimit = 263_168
    static let serviceType = "_studio-pair._tcp"
    static func validID(_ id: String) -> Bool { id.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil }
    static func privateIPv4(_ value: IPv4Address) -> Bool {
        // A scoped address's description includes "%interface"; authorize its
        // four address bytes instead of reparsing a diagnostic string.
        let bytes = Array(value.rawValue)
        guard bytes.count == 4 else { return false }
        #if STUDIO_PAIRING_TESTS
        if bytes[0] == 127 { return true }
        #endif
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) || (bytes[0] == 192 && bytes[1] == 168)
    }
    static func privatePeer(_ connection: NWConnection) -> Bool {
        let endpoint = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        guard case let .hostPort(host, _) = endpoint, case let .ipv4(address) = host else { return false }
        return privateIPv4(address)
    }
    static func validEndpoint(_ endpoint: NWEndpoint, id: String) -> Bool {
        switch endpoint {
        case let .service(name, type, domain, _): return name == id && [serviceType, serviceType + "."].contains(type) && ["local.", "local"].contains(domain)
        case let .hostPort(host, port):
            guard case let .ipv4(address) = host else { return false }
            return privateIPv4(address) && port.rawValue >= 1024
        default: return false
        }
    }
    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options(); tcp.connectionTimeout = 8
        let parameters = NWParameters(tls: nil, tcp: tcp)
        // Filter Bonjour DNS resolution to the same IP family our peer policy permits.
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        parameters.includePeerToPeer = false; parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }
    static func packet(_ type: String, id: String, values: [String: String]) -> [String: Any] {
        var result: [String: Any] = ["v": 2, "suite": StudioPakeCrypto.suite, "type": type, "id": id]
        values.forEach { result[$0.key] = $0.value }; return result
    }
    static func canonical(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) }
    static func parse(_ raw: Data, type: String, id: String, keys: Set<String>) throws -> [String: Any] {
        guard let value = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              Set(value.keys) == keys.union(["v", "suite", "type", "id"]), (try? canonical(value)) == raw,
              let version = value["v"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.stringValue == "2", !["f", "d"].contains(String(cString: version.objCType)),
              value["suite"] as? String == StudioPakeCrypto.suite, value["type"] as? String == type,
              value["id"] as? String == id else { throw StudioPairingError.invalidResponse }
        return value
    }
    static func data(_ value: [String: Any], _ key: String, count: Int? = nil, maximum: Int? = nil) throws -> Data {
        guard let text = value[key] as? String, let bytes = Data(base64Encoded: text), bytes.base64EncodedString() == text,
              !bytes.isEmpty, count == nil || bytes.count == count!, maximum == nil || bytes.count <= maximum! else { throw StudioPairingError.invalidResponse }
        return bytes
    }
    static func send(_ value: [String: Any], over connection: NWConnection, completion: @escaping @Sendable (Bool) -> Void) {
        guard let data = try? canonical(value), data.count <= setupLimit else { completion(false); return }
        var length = UInt32(data.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }; frame.append(data)
        connection.send(content: frame, completion: .contentProcessed { completion($0 == nil) })
    }
    static func receive(_ connection: NWConnection, maximum: Int, completion: @escaping @Sendable (Result<Data, StudioPairingError>) -> Void) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { data, _, _, error in
            guard error == nil, let data, data.count == 4 else { completion(.failure(.invalidResponse)); return }
            let length = data.reduce(0) { ($0 << 8) | Int($1) }
            guard length > 0, length <= maximum else { completion(.failure(.invalidResponse)); return }
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, error in
                guard error == nil, let data, data.count == length else { completion(.failure(.invalidResponse)); return }
                completion(.success(data))
            }
        }
    }
}
private final class StudioPairingPeer: @unchecked Sendable {
    let connection: NWConnection
    var core: StudioPakeServer?
    var reading = false
    init(_ connection: NWConnection) { self.connection = connection }
}
/// Pure startup state: TCP readiness alone does not prove Bonjour registration.
/// The server serial queue owns this value and filters service identity before events.
private struct StudioPairingListenerStartup {
    enum Event {
        case listenerReady(UInt16), registrationAdded(NWEndpoint), registrationRemoved(NWEndpoint)
        case timedOut, cancelled
    }
    enum Update: Equatable { case pending, ready(UInt16), unavailable, cancelled }
    private let requiresRegistration: Bool
    private var port: UInt16?
    private var registrations: Set<NWEndpoint> = []
    private var delivered = false, ended = false
    init(requiresRegistration: Bool) { self.requiresRegistration = requiresRegistration }
    mutating func apply(_ event: Event) -> Update {
        guard !ended else { return .pending }
        switch event {
        case let .listenerReady(port): self.port = port
        case let .registrationAdded(endpoint): registrations.insert(endpoint)
        case let .registrationRemoved(endpoint):
            if registrations.remove(endpoint) != nil && registrations.isEmpty {
                ended = true; return .unavailable
            }
        case .timedOut:
            guard !delivered else { return .pending }
            ended = true; return .unavailable
        case .cancelled: ended = true; return .cancelled
        }
        guard !delivered, let port, !requiresRegistration || !registrations.isEmpty else { return .pending }
        delivered = true; return .ready(port)
    }
}
/// One temporary code/session; all mutable transport state is on this serial queue.
final class StudioPairingServer: @unchecked Sendable {
    enum State: Sendable { case waiting, connected, transferred, expired, cancelled, failed }
    private let queue = DispatchQueue(label: "org.polyform.studio.pair2.server")
    private var listener: NWListener?
    private var peers: [UUID: StudioPairingPeer] = [:]
    private var peerDeadlines: [UUID: DispatchWorkItem] = [:]
    private var deadline: DispatchWorkItem?
    private var startupDeadline: DispatchWorkItem?
    private var startup: StudioPairingListenerStartup?
    private var payload = Data(), code = Data()
    private var sessionID = ""
    private var expiresAt: Int64 = 0
    private var callback: (@Sendable (State) -> Void)?
    private var pending: CheckedContinuation<StudioPairingSession, Error>?
    private var started = false, ended = false, claimed = false
    private var attempts = 0
    func start(payload: Data, displayName: String, lifetime: TimeInterval = 180, advertise: Bool = true,
               state: @escaping @Sendable (State) -> Void) async throws -> StudioPairingSession {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !started, !ended, !payload.isEmpty, payload.count <= StudioPairingWire.maximumPayload,
                          lifetime >= 1, lifetime <= 180, !displayName.isEmpty, displayName.utf8.count <= 80,
                          displayName == displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                          !displayName.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                        continuation.resume(throwing: StudioPairingError.unavailable); return
                    }
                    started = true; self.payload = payload; callback = state; pending = continuation
                    startup = StudioPairingListenerStartup(requiresRegistration: advertise)
                    do {
                        code = Data(try StudioPakeCrypto.generateCode().utf8); sessionID = try StudioPakeCrypto.generateSessionID()
                        expiresAt = Int64(Date().timeIntervalSince1970 + lifetime)
                        let parameters = StudioPairingWire.parameters()
                        #if STUDIO_PAIRING_TESTS
                        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(IPv4Address("127.0.0.1")!), port: .any)
                        #else
                        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.any), port: .any)
                        #endif
                        let listener = try NWListener(using: parameters); self.listener = listener
                        if advertise {
                            listener.service = NWListener.Service(name: sessionID, type: StudioPairingWire.serviceType, domain: "local.",
                                txtRecord: NWTXTRecord(["v": "2", "id": sessionID, "name": displayName]).data)
                        }
                        if advertise {
                            listener.serviceRegistrationUpdateHandler = { [weak self] update in
                                guard let self, !self.ended, !self.claimed else { return }
                                switch update {
                                case let .add(endpoint):
                                    guard self.matchesService(endpoint) else { return }
                                    self.updateStartup(.registrationAdded(endpoint))
                                case let .remove(endpoint):
                                    guard self.matchesService(endpoint) else { return }
                                    self.updateStartup(.registrationRemoved(endpoint))
                                @unknown default: self.finish(.failed, error: .unavailable)
                                }
                            }
                        }
                        listener.newConnectionHandler = { [weak self] in self?.admit($0) }
                        listener.stateUpdateHandler = { [weak self] update in
                            guard let self, !self.ended, !self.claimed else { return }
                            switch update {
                            case .ready:
                                guard let port = self.listener?.port else { self.finish(.failed, error: .unavailable); return }
                                self.updateStartup(.listenerReady(port.rawValue))
                            case .failed, .waiting: self.finish(.failed, error: .unavailable)
                            case .cancelled: self.finish(.cancelled, error: .cancelled)
                            default: break
                            }
                        }
                        let startupDeadline = DispatchWorkItem { [weak self] in self?.updateStartup(.timedOut, error: .timedOut) }
                        self.startupDeadline = startupDeadline; queue.asyncAfter(deadline: .now() + 15, execute: startupDeadline)
                        let deadline = DispatchWorkItem { [weak self] in self?.finish(.expired, error: .expired) }
                        self.deadline = deadline; queue.asyncAfter(deadline: .now() + lifetime, execute: deadline)
                        listener.start(queue: queue)
                    } catch { finish(.failed, error: .unavailable) }
                }
            }
        }, onCancel: { self.cancel() })
    }
    func cancel() { queue.async { self.finish(.cancelled, error: .cancelled) } }
    private func matchesService(_ endpoint: NWEndpoint) -> Bool {
        guard case .service = endpoint else { return false }
        return StudioPairingWire.validEndpoint(endpoint, id: sessionID)
    }
    private func updateStartup(_ event: StudioPairingListenerStartup.Event, error: StudioPairingError = .unavailable) {
        guard !ended, !claimed, let update = startup?.apply(event) else { return }
        switch update {
        case let .ready(port):
            guard let pending else { return }
            self.pending = nil; startupDeadline?.cancel(); startupDeadline = nil
            pending.resume(returning: .init(sessionID: sessionID, sixDigitCode: String(decoding: code, as: UTF8.self), expiresAt: expiresAt, port: port))
            callback?(.waiting)
        case .unavailable: finish(.failed, error: error)
        case .cancelled: finish(.cancelled, error: .cancelled)
        case .pending: break
        }
    }
    private func admit(_ connection: NWConnection) {
        guard !ended, !claimed, pending == nil, attempts < 3, peers.count < 2, StudioPairingWire.privatePeer(connection) else { connection.cancel(); return }
        // Attempts belong to the entire displayed code, never reset on disconnect.
        attempts += 1
        let id = UUID(), peer = StudioPairingPeer(connection); peers[id] = peer
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.peers[id] != nil else { return }
            if self.claimed { self.finish(.failed, error: .timedOut) } else { self.remove(id) }
        }
        peerDeadlines[id] = timeout; queue.asyncAfter(deadline: .now() + 15, execute: timeout)
        connection.stateUpdateHandler = { [weak self, weak peer] update in
            guard let self, let peer, !self.ended, self.peers[id] === peer else { return }
            switch update {
            case .ready:
                guard !peer.reading else { return }; peer.reading = true
                self.receiveHello(id, peer)
            case .failed, .cancelled:
                if self.claimed { self.finish(.failed, error: .refused) } else { self.remove(id) }
            default: break
            }
        }
        connection.start(queue: queue)
    }
    private func receiveHello(_ id: UUID, _ peer: StudioPairingPeer) {
        StudioPairingWire.receive(peer.connection, maximum: StudioPairingWire.handshakeLimit) { [weak self, weak peer] result in
            guard let self, let peer, !self.ended, self.peers[id] === peer else { return }
            do {
                let raw = try result.get()
                let hello = try StudioPairingWire.parse(raw, type: "hello", id: self.sessionID, keys: ["A", "cn"])
                let core = try StudioPakeServer(code: String(decoding: self.code, as: UTF8.self), sessionID: self.sessionID,
                    hello: .init(publicValue: try StudioPairingWire.data(hello, "A", count: 384), nonce: try StudioPairingWire.data(hello, "cn", count: 32)))
                peer.core = core
                let challenge = core.challenge
                StudioPairingWire.send(StudioPairingWire.packet("challenge", id: self.sessionID,
                    values: ["salt": challenge.salt.base64EncodedString(), "B": challenge.publicValue.base64EncodedString(), "sn": challenge.nonce.base64EncodedString()]), over: peer.connection) { [weak self, weak peer] sent in
                    guard let self, let peer, !self.ended else { return }
                    if sent { self.receiveProof(id, peer) } else { self.remove(id) }
                }
            } catch { self.remove(id) }
        }
    }
    private func receiveProof(_ id: UUID, _ peer: StudioPairingPeer) {
        StudioPairingWire.receive(peer.connection, maximum: StudioPairingWire.handshakeLimit) { [weak self, weak peer] result in
            guard let self, let peer, !self.ended, self.peers[id] === peer else { return }
            do {
                guard !self.claimed, Date().timeIntervalSince1970 < Double(self.expiresAt), let core = peer.core else { throw StudioPairingError.refused }
                let proof = try StudioPairingWire.parse(result.get(), type: "client-proof", id: self.sessionID, keys: ["proof"])
                try core.authenticate(StudioPairingWire.data(proof, "proof", count: 32))
                // Consume globally before encryption/send; no lost receipt permits replay.
                self.claimed = true
                self.listener?.serviceRegistrationUpdateHandler = nil; self.listener?.stateUpdateHandler = nil; self.listener?.newConnectionHandler = nil; self.listener?.cancel(); self.listener = nil
                for other in Array(self.peers.keys) where other != id { self.remove(other) }
                self.callback?(.connected)
                let sealed = try core.seal(self.payload)
                self.payload.resetBytes(in: 0..<self.payload.count); self.payload.removeAll()
                self.code.resetBytes(in: 0..<self.code.count); self.code.removeAll()
                StudioPairingWire.send(StudioPairingWire.packet("setup", id: self.sessionID, values: ["proof": sealed.proof.base64EncodedString(),
                    "nonce": sealed.nonce.base64EncodedString(), "ciphertext": sealed.ciphertext.base64EncodedString(), "tag": sealed.tag.base64EncodedString()]), over: peer.connection) { [weak self, weak peer] sent in
                    guard let self, let peer, !self.ended else { return }
                    if sent { self.receiveReceipt(id, peer) } else { self.finish(.failed, error: .refused) }
                }
            } catch {
                if self.claimed { self.finish(.failed, error: .refused) } else { self.remove(id) }
            }
        }
    }
    private func receiveReceipt(_ id: UUID, _ peer: StudioPairingPeer) {
        StudioPairingWire.receive(peer.connection, maximum: StudioPairingWire.handshakeLimit) { [weak self, weak peer] result in
            guard let self, let peer, !self.ended, self.peers[id] === peer else { return }
            do {
                let receipt = try StudioPairingWire.parse(result.get(), type: "received", id: self.sessionID, keys: ["proof"])
                guard let core = peer.core else { throw StudioPairingError.refused }
                try core.acknowledge(StudioPairingWire.data(receipt, "proof", count: 32))
                self.finish(.transferred, error: .refused)
            } catch { self.finish(.failed, error: .refused) }
        }
    }
    private func remove(_ id: UUID) {
        peerDeadlines.removeValue(forKey: id)?.cancel()
        if let peer = peers.removeValue(forKey: id) { peer.core?.cancel(); peer.connection.stateUpdateHandler = nil; peer.connection.cancel() }
        if attempts >= 3 && peers.isEmpty && !claimed { finish(.failed, error: .refused) }
    }
    private func finish(_ state: State, error: StudioPairingError) {
        guard !ended else { return }; ended = true
        deadline?.cancel(); deadline = nil; startupDeadline?.cancel(); startupDeadline = nil
        _ = startup?.apply(.cancelled); startup = nil
        listener?.serviceRegistrationUpdateHandler = nil; listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel(); listener = nil
        for id in Array(peers.keys) { remove(id) }
        payload.resetBytes(in: 0..<payload.count); payload.removeAll(); code.resetBytes(in: 0..<code.count); code.removeAll()
        pending?.resume(throwing: error); pending = nil
        let callback = callback; self.callback = nil; callback?(state)
    }
    deinit {
        deadline?.cancel(); startupDeadline?.cancel(); peerDeadlines.values.forEach { $0.cancel() }
        listener?.serviceRegistrationUpdateHandler = nil; listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel()
        peers.values.forEach { $0.core?.cancel(); $0.connection.stateUpdateHandler = nil; $0.connection.cancel() }
        payload.resetBytes(in: 0..<payload.count); code.resetBytes(in: 0..<code.count)
    }
}

enum StudioPairingClient {
    static func receive(endpoint: NWEndpoint, sessionID: String, code: String) async throws -> Data {
        guard StudioPairingWire.validID(sessionID), StudioPakeCrypto.validateCode(code), StudioPairingWire.validEndpoint(endpoint, id: sessionID) else { throw StudioPairingError.invalidInvitation }
        let operation = try StudioPairingReceive(endpoint: endpoint, id: sessionID, code: code)
        return try await withTaskCancellationHandler(operation: { try await operation.run() }, onCancel: { operation.cancel() })
    }
}
private final class StudioPairingReceive: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.polyform.studio.pair2.client")
    private let endpoint: NWEndpoint, id: String, core: StudioPakeClient
    private var connection: NWConnection?
    private var continuation: CheckedContinuation<Data, Error>?
    private var timeout: DispatchWorkItem?
    private var ended = false, receiving = false
    init(endpoint: NWEndpoint, id: String, code: String) throws { self.endpoint = endpoint; self.id = id; core = try StudioPakeClient(code: code, sessionID: id) }
    func cancel() { queue.async { self.finish(.failure(.cancelled)) } }
    func run() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !ended else { continuation.resume(throwing: StudioPairingError.cancelled); return }
                self.continuation = continuation
                let connection = NWConnection(to: endpoint, using: StudioPairingWire.parameters()); self.connection = connection
                let timeout = DispatchWorkItem { [weak self] in self?.finish(.failure(.timedOut)) }
                self.timeout = timeout; queue.asyncAfter(deadline: .now() + 20, execute: timeout)
                connection.stateUpdateHandler = { [weak self] update in
                    guard let self, !self.ended else { return }
                    switch update {
                    case .ready:
                        guard !self.receiving else { return }; self.receiving = true
                        guard StudioPairingWire.privatePeer(connection) else { self.finish(.failure(.refused)); return }
                        let hello = self.core.hello
                        StudioPairingWire.send(StudioPairingWire.packet("hello", id: self.id,
                            values: ["A": hello.publicValue.base64EncodedString(), "cn": hello.nonce.base64EncodedString()]), over: connection) { [weak self] sent in
                            guard let self, !self.ended else { return }
                            if sent { self.receiveChallenge(connection) } else { self.finish(.failure(.refused)) }
                        }
                    case .failed, .waiting: self.finish(.failure(.refused))
                    case .cancelled: self.finish(.failure(.cancelled))
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        }
    }
    private func receiveChallenge(_ connection: NWConnection) {
        StudioPairingWire.receive(connection, maximum: StudioPairingWire.handshakeLimit) { [weak self] result in
            guard let self, !self.ended else { return }
            do {
                let value = try StudioPairingWire.parse(result.get(), type: "challenge", id: self.id, keys: ["salt", "B", "sn"])
                let proof = try self.core.proof(for: .init(salt: StudioPairingWire.data(value, "salt", count: 16),
                    publicValue: StudioPairingWire.data(value, "B", count: 384), nonce: StudioPairingWire.data(value, "sn", count: 32)))
                StudioPairingWire.send(StudioPairingWire.packet("client-proof", id: self.id, values: ["proof": proof.base64EncodedString()]), over: connection) { [weak self] sent in
                    guard let self, !self.ended else { return }
                    if sent { self.receiveSetup(connection) } else { self.finish(.failure(.refused)) }
                }
            } catch { self.finish(.failure(.refused)) }
        }
    }
    private func receiveSetup(_ connection: NWConnection) {
        StudioPairingWire.receive(connection, maximum: StudioPairingWire.setupLimit) { [weak self] result in
            guard let self, !self.ended else { return }
            do {
                let value = try StudioPairingWire.parse(result.get(), type: "setup", id: self.id, keys: ["proof", "nonce", "ciphertext", "tag"])
                var plaintext = try self.core.open(.init(proof: StudioPairingWire.data(value, "proof", count: 32), nonce: StudioPairingWire.data(value, "nonce", count: 12),
                    ciphertext: StudioPairingWire.data(value, "ciphertext", maximum: StudioPairingWire.maximumPayload), tag: StudioPairingWire.data(value, "tag", count: 16)))
                let ack: Data
                do { ack = try self.core.acknowledgement() }
                catch { plaintext.resetBytes(in: 0..<plaintext.count); throw error }
                StudioPairingWire.send(StudioPairingWire.packet("received", id: self.id, values: ["proof": ack.base64EncodedString()]), over: connection) { [weak self, plaintext] sent in
                    self?.finish(sent ? .success(plaintext) : .failure(.refused))
                }
            } catch { self.finish(.failure(.refused)) }
        }
    }
    private func finish(_ result: Result<Data, StudioPairingError>) {
        guard !ended else { return }; ended = true
        timeout?.cancel(); timeout = nil; core.cancel()
        connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil
        let continuation = continuation; self.continuation = nil
        switch result { case .success(let bytes): continuation?.resume(returning: bytes); case .failure(let error): continuation?.resume(throwing: error) }
    }
}
