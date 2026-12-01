import Foundation
import Network
import Security
import StudioPairingCrypto

/// The Mac side of pairing protocol v3 (DESIGN.md §2): one code, one session.
///
/// P1-P3 run the unchanged profile 2 PAKE. P4 (offer) carries the reply key in
/// the PAKE's one seal. P5 (handoff) brings the iPad's printer, sealed; the
/// handler sets the Mac up while P6 (working) keeps the iPad waiting; P7 (setup)
/// or P7' (failed) ends it, and P8 (received) only decides when the Mac says
/// "All set". Guessing limits per code: 3 attempts (any connection that does not
/// end in a valid client proof), at most 2 peers, RFC 1918 peers only. A claimed
/// session is never cut by the code's lifetime (the v2 behaviour, §2.6).
///
/// All mutable state is on one serial queue. The code, the reply key and the
/// handoff are cleared at the end; nothing here logs or describes them.
final class StudioPairingServerV3: @unchecked Sendable {
    struct Timing: Sendable {
        var lifetime: TimeInterval = 180
        var peer: TimeInterval = 15
        var offerToHandoff: TimeInterval = 60
        var working: TimeInterval = 5
        var setupCap: TimeInterval = 150
        var receipt: TimeInterval = 15
        var startup: TimeInterval = 15
    }
    struct Offer: Sendable {
        let certificateSHA256: String
        let printerSerialSHA256: String?
    }
    enum Reply: Sendable { case setup(Data), failed(StudioPairingRecord.Reason) }
    enum Outcome: Sendable, Equatable {
        /// The iPad confirmed it saved the setup.
        case received
        /// The setup went out, the receipt did not come back; the Mac is set up anyway.
        case sentWithoutReceipt
        /// The Mac told the iPad why it could not finish.
        case sentFailure(StudioPairingRecord.Reason)
        /// Nobody claimed the code in time. `tried` says whether anyone attempted it.
        case expired(tried: Bool)
        /// All attempts of this code were used without a valid proof.
        case usedUp
        case cancelled
        /// The listener could not start, or stopped being advertised (for example after a
        /// Bonjour name clash). `tried` says whether anyone attempted this code first: a tried
        /// code counts toward the guessing limits like a used-up one (F1).
        case unavailable(tried: Bool)
        /// After a valid proof, the iPad went away or broke the protocol.
        case broken
    }
    enum Event: Sendable {
        case waiting
        /// macOS has not allowed (or not yet answered) Local Network for this app.
        case localNetworkDenied
        /// A valid client proof: the code is consumed.
        case claimed
        /// A valid handoff arrived; the handler runs now.
        case settingUp
        case finished(Outcome)
    }
    typealias Handler = @Sendable (StudioPairingHandoffMessage, @escaping @Sendable (StudioPairingRecord.Stage) -> Void) async -> Reply

    private final class Peer: @unchecked Sendable {
        let connection: NWConnection
        var core: StudioPakeServer?
        var wire: [Data] = []
        var reading = false
        init(_ connection: NWConnection) { self.connection = connection }
    }

    private let queue = DispatchQueue(label: "org.polyform.studio.pair3.server")
    private let timing: Timing
    private let loopback: Bool
    private var listener: NWListener?
    private var peers: [UUID: Peer] = [:]
    private var timers: [String: DispatchWorkItem] = [:]
    private var code = Data(), replyKey = Data()
    private var sessionID = ""
    private var callback: (@Sendable (Event) -> Void)?
    private var pending: CheckedContinuation<StudioPairingSession, Error>?
    private var handler: Handler?
    private var offer: Offer?
    private var started = false, ended = false, claimed = false, registered = false, denied = false
    private var port: UInt16?
    private var attempts = 0
    private var winner: UUID?
    private var keys: StudioPairingV3.Keys?
    private var sendSeq: UInt64 = 0
    private var workingSent = 0
    private var stage = StudioPairingRecord.Stage.saving
    private var finalSent = false, setupSent = false

    init(timing: Timing = Timing()) { self.timing = timing; loopback = false }
    #if DEBUG
    /// Tests only: bind and admit 127.0.0.1, never advertised. Not in release builds.
    init(testLoopbackTiming timing: Timing) { self.timing = timing; loopback = true }
    #endif

    /// Advertises one new code (v3 TXT) and waits for an iPad. Returns once the
    /// listener is ready and, when advertising, registered with Bonjour.
    func start(displayName: String, offer: Offer, state: StudioPairingAdvert.State, advertise: Bool = true,
               handler: @escaping Handler, events: @escaping @Sendable (Event) -> Void) async throws -> StudioPairingSession {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !started, !ended, timing.lifetime >= 1, timing.lifetime <= 180,
                          StudioPairingV3.isSHA256(offer.certificateSHA256), offer.printerSerialSHA256.map(StudioPairingV3.isSHA256) ?? true,
                          let hint = StudioPairingAdvert.macHint(certificateSHA256: offer.certificateSHA256) else {
                        continuation.resume(throwing: StudioPairingError.unavailable); return
                    }
                    started = true; self.offer = offer; self.handler = handler; callback = events; pending = continuation
                    do {
                        code = Data(try StudioPakeCrypto.generateCode().utf8); sessionID = try StudioPakeCrypto.generateSessionID()
                        let txt = try StudioPairingAdvert.txt(sessionID: sessionID, name: displayName, macHint: hint, state: state)
                        let tcp = NWProtocolTCP.Options(); tcp.connectionTimeout = 8
                        let parameters = NWParameters(tls: nil, tcp: tcp)
                        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
                        parameters.includePeerToPeer = false; parameters.prohibitedInterfaceTypes = [.cellular]
                        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(loopback ? IPv4Address("127.0.0.1")! : .any), port: .any)
                        let listener = try NWListener(using: parameters); self.listener = listener
                        let advertised = advertise && !loopback
                        if advertised {
                            listener.service = NWListener.Service(name: sessionID, type: "_studio-pair._tcp", domain: "local.", txtRecord: NWTXTRecord(txt).data)
                            listener.serviceRegistrationUpdateHandler = { [weak self] update in
                                guard let self, !self.ended, !self.claimed else { return }
                                switch update {
                                case let .add(endpoint): if self.ownService(endpoint) { self.registered = true; self.deliverReady() }
                                case let .remove(endpoint): if self.ownService(endpoint) { self.registrationLost() }
                                @unknown default: self.finish(.unavailable(tried: self.attempts > 0))
                                }
                            }
                        } else { registered = true }
                        listener.newConnectionHandler = { [weak self] in self?.admit($0) }
                        listener.stateUpdateHandler = { [weak self] update in
                            guard let self, !self.ended, !self.claimed else { return }
                            switch update {
                            case .ready:
                                guard let port = self.listener?.port else { self.finish(.unavailable(tried: self.attempts > 0)); return }
                                self.port = port.rawValue; self.deliverReady()
                            case let .waiting(error):
                                // Keep the session while the Local Network prompt is unanswered (§3.7);
                                // any other wait ends at the startup deadline.
                                if Self.policyDenied(error) { self.markDenied() }
                            case let .failed(error):
                                if Self.policyDenied(error) { self.markDenied() }
                                self.finish(.unavailable(tried: self.attempts > 0))
                            case .cancelled: self.finish(.cancelled)
                            default: break
                            }
                        }
                        schedule("startup", after: timing.startup) { [weak self] in
                            guard let self, !self.denied else { return }
                            if self.pending != nil { self.finish(.unavailable(tried: self.attempts > 0)) }
                        }
                        schedule("lifetime", after: timing.lifetime) { [weak self] in
                            guard let self, !self.claimed else { return }
                            self.finish(.expired(tried: self.attempts > 0))
                        }
                        listener.start(queue: queue)
                    } catch { finish(.unavailable(tried: self.attempts > 0)) }
                }
            }
        }, onCancel: { self.cancel() })
    }

    func cancel() { queue.async { self.finish(.cancelled) } }

    // MARK: Startup

    private static func policyDenied(_ error: NWError) -> Bool {
        if case let .dns(code) = error { return code == -65570 } // kDNSServiceErr_PolicyDenied
        return false
    }
    private func markDenied() {
        guard !denied else { return }
        denied = true; cancelTimer("startup")
        callback?(.localNetworkDenied)
    }
    /// Bonjour dropped this session's own service (for example when another device claims its
    /// name). Wrong tries made before still count (F1).
    private func registrationLost() { finish(.unavailable(tried: attempts > 0)) }
    #if DEBUG
    /// Tests only: what a Bonjour `.remove` of this session's own service does.
    func testRegistrationLost() { queue.async { guard !self.ended, !self.claimed else { return }; self.registrationLost() } }
    #endif
    private func ownService(_ endpoint: NWEndpoint) -> Bool {
        guard case let .service(name, type, domain, _) = endpoint else { return false }
        return name == sessionID && ["_studio-pair._tcp", "_studio-pair._tcp."].contains(type) && ["local.", "local"].contains(domain)
    }
    private func deliverReady() {
        guard !ended, let port, registered, let pending else { return }
        self.pending = nil; cancelTimer("startup")
        pending.resume(returning: .init(sessionID: sessionID, sixDigitCode: String(decoding: code, as: UTF8.self),
                                        expiresAt: Int64(Date().timeIntervalSince1970 + timing.lifetime), port: port))
        callback?(.waiting)
    }

    // MARK: Timers

    private func schedule(_ name: String, after seconds: TimeInterval, _ body: @escaping () -> Void) {
        timers[name]?.cancel()
        let item = DispatchWorkItem(block: body); timers[name] = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }
    private func cancelTimer(_ name: String) { timers.removeValue(forKey: name)?.cancel() }

    // MARK: Wire

    private func privatePeer(_ connection: NWConnection) -> Bool {
        let endpoint = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        guard case let .hostPort(host, _) = endpoint, case let .ipv4(address) = host else { return false }
        let b = Array(address.rawValue)
        guard b.count == 4 else { return false }
        if loopback { return b[0] == 127 }
        return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
    }

    private func send(_ body: Data, to peer: Peer, then: @escaping @Sendable (Bool) -> Void) {
        let frame = StudioPairingV3.frame(body)
        peer.connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            self?.queue.async { then(error == nil) }
        })
    }

    /// One framed packet; the length is checked against `maximum` before the body is read.
    private func receive(_ peer: Peer, maximum: Int, _ completion: @escaping @Sendable (Data?) -> Void) {
        peer.connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { data, _, _, error in
            guard error == nil, let data, data.count == 4 else { completion(nil); return }
            let length = data.reduce(0) { ($0 << 8) | Int($1) }
            guard length > 0, length <= maximum else { completion(nil); return }
            peer.connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, error in
                guard error == nil, let body, body.count == length else { completion(nil); return }
                completion(body)
            }
        }
    }

    // MARK: Handshake

    private func admit(_ connection: NWConnection) {
        guard !ended, !claimed, pending == nil, attempts < 3, peers.count < 2, privatePeer(connection) else { connection.cancel(); return }
        // Attempts belong to the whole code and never reset on disconnect (F1).
        attempts += 1
        let id = UUID(), peer = Peer(connection); peers[id] = peer
        schedule("peer-" + id.uuidString, after: timing.peer) { [weak self] in
            guard let self, self.peers[id] != nil, self.winner != id else { return }
            self.remove(id)
        }
        connection.stateUpdateHandler = { [weak self, weak peer] update in
            guard let self, let peer, !self.ended, self.peers[id] === peer else { return }
            switch update {
            case .ready:
                guard !peer.reading else { return }; peer.reading = true
                self.receiveHello(id, peer)
            case .failed, .cancelled:
                if self.winner == id { self.finish(self.setupSent ? .sentWithoutReceipt : .broken) } else { self.remove(id) }
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveHello(_ id: UUID, _ peer: Peer) {
        receive(peer, maximum: StudioPairingV3.limits["hello"]!) { [weak self, weak peer] raw in
            guard let self, let peer, !self.ended, self.peers[id] === peer else { return }
            do {
                guard let raw else { throw StudioPairingV3.Failure.invalid }
                let hello = try StudioPairingV3.parse(raw, type: "hello", id: self.sessionID, keys: ["A", "cn"])
                let core = try StudioPakeServer(code: String(decoding: self.code, as: UTF8.self), sessionID: self.sessionID,
                    hello: .init(publicValue: try StudioPairingV3.base64(hello["A"], count: 384), nonce: try StudioPairingV3.base64(hello["cn"], count: 32)))
                peer.core = core; peer.wire = [StudioPairingV3.frame(raw)]
                let challenge = try StudioPairingV3.packet("challenge", id: self.sessionID, values: ["salt": core.challenge.salt.base64EncodedString(),
                    "B": core.challenge.publicValue.base64EncodedString(), "sn": core.challenge.nonce.base64EncodedString()])
                peer.wire.append(StudioPairingV3.frame(challenge))
                self.send(challenge, to: peer) { [weak self, weak peer] sent in
                    guard let self, let peer, !self.ended, self.peers[id] === peer else { return }
                    if sent { self.receiveProof(id, peer) } else { self.remove(id) }
                }
            } catch { self.remove(id) }
        }
    }

    private func receiveProof(_ id: UUID, _ peer: Peer) {
        receive(peer, maximum: StudioPairingV3.limits["client-proof"]!) { [weak self, weak peer] raw in
            guard let self, let peer, !self.ended, self.peers[id] === peer else { return }
            do {
                guard !self.claimed, let raw, let core = peer.core else { throw StudioPairingV3.Failure.invalid }
                let proof = try StudioPairingV3.parse(raw, type: "client-proof", id: self.sessionID, keys: ["proof"])
                try core.authenticate(StudioPairingV3.base64(proof["proof"], count: 32))
                peer.wire.append(StudioPairingV3.frame(raw))
                self.claim(id, peer, core)
            } catch { self.remove(id) }
        }
    }

    /// The code is consumed before anything is sealed; the lifetime no longer applies.
    private func claim(_ id: UUID, _ peer: Peer, _ core: StudioPakeServer) {
        claimed = true; winner = id
        cancelTimer("lifetime"); cancelTimer("peer-" + id.uuidString)
        listener?.serviceRegistrationUpdateHandler = nil; listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil
        listener?.cancel(); listener = nil
        for other in Array(peers.keys) where other != id { remove(other) }
        code.resetBytes(in: code.startIndex..<code.endIndex); code.removeAll()
        callback?(.claimed)
        do {
            var key = Data(count: StudioPairingV3.replyKeyBytes)
            let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, StudioPairingV3.replyKeyBytes, $0.baseAddress!) }
            guard status == errSecSuccess, let offer else { throw StudioPairingV3.Failure.invalid }
            replyKey = key; key.resetBytes(in: key.startIndex..<key.endIndex)
            var plaintext = try StudioPairingOffer(sessionID: sessionID, certificateSHA256: offer.certificateSHA256,
                                                   printerSerialSHA256: offer.printerSerialSHA256, replyKey: replyKey).encoded()
            defer { plaintext.resetBytes(in: plaintext.startIndex..<plaintext.endIndex) }
            let sealed = try core.seal(plaintext)
            let body = try StudioPairingV3.packet("offer", id: sessionID, values: ["proof": sealed.proof.base64EncodedString(),
                "nonce": sealed.nonce.base64EncodedString(), "ciphertext": sealed.ciphertext.base64EncodedString(), "tag": sealed.tag.base64EncodedString()])
            peer.wire.append(StudioPairingV3.frame(body))
            schedule("handoff", after: timing.offerToHandoff) { [weak self] in self?.finish(.broken) }
            send(body, to: peer) { [weak self] sent in
                guard let self, !self.ended else { return }
                if sent { self.receiveHandoff(peer, core, proof: sealed.proof, tag: sealed.tag) } else { self.finish(.broken) }
            }
        } catch { finish(.broken) }
    }

    private func receiveHandoff(_ peer: Peer, _ core: StudioPakeServer, proof: Data, tag: Data) {
        receive(peer, maximum: StudioPairingV3.limits["handoff"]!) { [weak self] raw in
            guard let self, !self.ended else { return }
            self.cancelTimer("handoff")
            do {
                guard let raw else { throw StudioPairingV3.Failure.invalid }
                let packet = try StudioPairingV3.parse(raw, type: "handoff", id: self.sessionID, keys: ["ack", "box"])
                // The ack proves the iPad opened this offer; only then are keys derived.
                try core.acknowledge(StudioPairingV3.base64(packet["ack"], count: 32))
                let box = try StudioPairingV3.base64(packet["box"], maximum: 2048)
                guard box.count >= 17 else { throw StudioPairingV3.Failure.invalid }
                let keys = try StudioPairingV3.keys(replyKey: self.replyKey, sessionID: self.sessionID, wire: peer.wire, offerProof: proof, offerTag: tag)
                self.replyKey.resetBytes(in: self.replyKey.startIndex..<self.replyKey.endIndex); self.replyKey.removeAll()
                self.keys = keys
                var plaintext = try StudioPairingV3.open(box, key: keys.iPadToMac, type: "handoff", sessionID: self.sessionID, seq: 1)
                defer { plaintext.resetBytes(in: plaintext.startIndex..<plaintext.endIndex) }
                let handoff = try StudioPairingHandoffMessage.decode(plaintext, sessionID: self.sessionID)
                self.setUp(peer, handoff)
            } catch { self.finish(.broken) }
        }
    }

    // MARK: Setting up

    private func setUp(_ peer: Peer, _ handoff: StudioPairingHandoffMessage) {
        callback?(.settingUp)
        // Anything the iPad sends before the final record ends the session; after it, it is the receipt.
        receive(peer, maximum: StudioPairingV3.limits["received"]!) { [weak self] raw in
            guard let self, !self.ended else { return }
            guard self.setupSent else { self.finish(.broken); return }
            guard let raw else { self.finish(.sentWithoutReceipt); return }
            do {
                let packet = try StudioPairingV3.parse(raw, type: "received", id: self.sessionID, keys: ["seq", "box"])
                guard try StudioPairingV3.sequence(packet) == 2, let keys = self.keys else { throw StudioPairingV3.Failure.invalid }
                let plaintext = try StudioPairingV3.open(StudioPairingV3.base64(packet["box"], maximum: 256), key: keys.iPadToMac,
                                                         type: "received", sessionID: self.sessionID, seq: 2)
                try StudioPairingRecord.decodeReceived(plaintext)
                self.finish(.received)
            } catch { self.finish(.sentWithoutReceipt) }
        }
        sendWorking(peer)
        schedule("setup-cap", after: timing.setupCap) { [weak self] in self?.sendFinal(peer, .failed(.setupFailed)) }
        guard let handler else { sendFinal(peer, .failed(.setupFailed)); return }
        let progress: @Sendable (StudioPairingRecord.Stage) -> Void = { [weak self] stage in
            guard let self else { return }
            self.queue.async { self.stage = stage }
        }
        Task { [weak self] in
            let reply = await handler(handoff, progress)
            handoff.printer?.wipe()
            guard let self else { return }
            self.queue.async { self.sendFinal(peer, reply) }
        }
    }

    private func sendWorking(_ peer: Peer) {
        guard !ended, !finalSent, let keys, workingSent < StudioPairingV3.maximumWorkingRecords else { return }
        do {
            sendSeq += 1; workingSent += 1
            let box = try StudioPairingV3.seal(StudioPairingRecord.working(stage), key: keys.macToIPad, type: "working", sessionID: sessionID, seq: sendSeq)
            let body = try StudioPairingV3.packet("working", id: sessionID, values: ["seq": sendSeq, "box": box.base64EncodedString()])
            send(body, to: peer) { [weak self] sent in
                guard let self, !self.ended else { return }
                if !sent { self.finish(.broken) }
            }
            schedule("working", after: timing.working) { [weak self] in self?.sendWorking(peer) }
        } catch { finish(.broken) }
    }

    private func sendFinal(_ peer: Peer, _ reply: Reply) {
        guard !ended, !finalSent, let keys else { return }
        finalSent = true; cancelTimer("working"); cancelTimer("setup-cap")
        do {
            sendSeq += 1
            let type: String, plaintext: Data
            switch reply {
            case var .setup(data):
                guard !data.isEmpty, data.count <= StudioPairingV3.maximumSetupBytes else { throw StudioPairingV3.Failure.invalid }
                type = "setup"; plaintext = data; data.resetBytes(in: data.startIndex..<data.endIndex)
            case let .failed(reason): type = "failed"; plaintext = try StudioPairingRecord.failed(reason)
            }
            var sealed = try StudioPairingV3.seal(plaintext, key: keys.macToIPad, type: type, sessionID: sessionID, seq: sendSeq)
            let body = try StudioPairingV3.packet(type, id: sessionID, values: ["seq": sendSeq, "box": sealed.base64EncodedString()])
            sealed.resetBytes(in: sealed.startIndex..<sealed.endIndex)
            send(body, to: peer) { [weak self] sent in
                guard let self, !self.ended else { return }
                switch reply {
                case .setup:
                    guard sent else { self.finish(.broken); return }
                    self.setupSent = true
                    self.schedule("receipt", after: self.timing.receipt) { [weak self] in self?.finish(.sentWithoutReceipt) }
                case let .failed(reason): self.finish(sent ? .sentFailure(reason) : .broken)
                }
            }
        } catch { finish(.broken) }
    }

    // MARK: Ending

    private func remove(_ id: UUID) {
        cancelTimer("peer-" + id.uuidString)
        if let peer = peers.removeValue(forKey: id) { peer.core?.cancel(); peer.connection.stateUpdateHandler = nil; peer.connection.cancel() }
        if attempts >= 3 && peers.isEmpty && !claimed { finish(.usedUp) }
    }

    private func finish(_ outcome: Outcome) {
        guard !ended else { return }; ended = true
        timers.values.forEach { $0.cancel() }; timers.removeAll()
        listener?.serviceRegistrationUpdateHandler = nil; listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil
        listener?.cancel(); listener = nil
        for (_, peer) in peers { peer.core?.cancel(); peer.connection.stateUpdateHandler = nil; peer.connection.cancel() }
        peers.removeAll()
        code.resetBytes(in: code.startIndex..<code.endIndex); code.removeAll(); replyKey.resetBytes(in: replyKey.startIndex..<replyKey.endIndex); replyKey.removeAll()
        keys = nil; handler = nil
        pending?.resume(throwing: outcome == .cancelled ? StudioPairingError.cancelled : StudioPairingError.unavailable); pending = nil
        let callback = callback; self.callback = nil; callback?(.finished(outcome))
    }

    deinit {
        timers.values.forEach { $0.cancel() }
        listener?.cancel()
        peers.values.forEach { $0.core?.cancel(); $0.connection.cancel() }
        code.resetBytes(in: code.startIndex..<code.endIndex); replyKey.resetBytes(in: replyKey.startIndex..<replyKey.endIndex)
    }
}
