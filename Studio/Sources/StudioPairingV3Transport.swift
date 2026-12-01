import Foundation
import Network
import StudioPairingCrypto

/// The v3 records' plaintexts, by the names the iPad's screens and tests use. The record layer
/// itself (`StudioPairingHandoff.swift`) is shared byte for byte with Studio Companion.
typealias StudioPairingWorkingStage = StudioPairingRecord.Stage
typealias StudioPairingFailedReason = StudioPairingRecord.Reason

/// Pairing v3 framing on the iPad (design §2.3-§2.4): the shared layer's canonical packets, with
/// the size of each packet type checked before it is parsed. A v3 session never accepts a v2
/// packet. The v2 transport (`StudioPairingTransport.swift`) is left exactly as it is.
enum StudioPairingV3Wire {
    static let serviceType = "_studio-pair._tcp"
    /// JSON body limits, checked against the length header before anything is allocated.
    static let handshakeLimit = 2048, offerLimit = 8192, handoffLimit = 4096
    static let recordLimit = 1024, setupLimit = 263_168
    /// Box sizes (ciphertext ‖ tag).
    static let tagBytes = 16
    static let handoffBox = 17...2048, smallBox = 17...256, setupBox = 17...(StudioPairingV3.maximumSetupBytes + tagBytes)
    static let offerCiphertext = 1...4096
    /// K_i2m: the handoff (seq 1) and the receipt (seq 2). K_m2i: 32 working records and one final record.
    static let handoffSeq: UInt64 = 1, receiptSeq: UInt64 = 2, lastMacSeq: UInt64 = 33

    static func limit(for type: String) -> Int? { StudioPairingV3.limits[type] }

    /// One packet body of `type`, within its size limit.
    static func body(_ type: String, id: String, values: [String: Any]) throws -> Data {
        let data = try StudioPairingV3.packet(type, id: id, values: values)
        guard let limit = limit(for: type), data.count <= limit else { throw StudioPairingV3.Failure.invalid }
        return data
    }

    /// The exact bytes on the wire: the length header, then the JSON body.
    static func frame(_ body: Data) -> Data { StudioPairingV3.frame(body) }

    /// The packet's type, after the common keys and its size limit have been checked. Nothing
    /// else is trusted yet.
    static func type(of raw: Data, id: String) throws -> String {
        guard let value = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let type = value["type"] as? String, let limit = limit(for: type), raw.count <= limit,
              StudioPairingV3.integer(value["v"]) == StudioPairingV3.version,
              value["suite"] as? String == StudioPairingV3.suite, value["id"] as? String == id else { throw StudioPairingV3.Failure.invalid }
        return type
    }

    static func parse(_ raw: Data, type: String, id: String, keys: Set<String>) throws -> [String: Any] {
        guard let limit = limit(for: type), !raw.isEmpty, raw.count <= limit else { throw StudioPairingV3.Failure.invalid }
        return try StudioPairingV3.parse(raw, type: type, id: id, keys: keys)
    }

    static func data(_ value: [String: Any], _ key: String, count: ClosedRange<Int>) throws -> Data {
        let bytes = try StudioPairingV3.base64(value[key])
        guard count.contains(bytes.count) else { throw StudioPairingV3.Failure.invalid }
        return bytes
    }
    static func data(_ value: [String: Any], _ key: String, count: Int) throws -> Data { try data(value, key, count: count...count) }

    static func seq(_ value: [String: Any]) throws -> UInt64 { try StudioPairingV3.sequence(value) }

    static func privateIPv4(_ value: IPv4Address) -> Bool {
        let bytes = Array(value.rawValue)
        guard bytes.count == 4 else { return false }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) || (bytes[0] == 192 && bytes[1] == 168)
    }
    static func privatePeer(_ connection: NWConnection) -> Bool {
        let endpoint = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        guard case let .hostPort(host, _) = endpoint, case let .ipv4(address) = host else { return false }
        return privateIPv4(address)
    }
    static func validEndpoint(_ endpoint: NWEndpoint, id: String) -> Bool {
        switch endpoint {
        case let .service(name, type, domain, _):
            return name == id && [serviceType, serviceType + "."].contains(type) && ["local.", "local"].contains(domain)
        case let .hostPort(host, port):
            guard case let .ipv4(address) = host else { return false }
            return privateIPv4(address) && port.rawValue >= 1024
        default: return false
        }
    }
    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options(); tcp.connectionTimeout = 8
        let parameters = NWParameters(tls: nil, tcp: tcp)
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        parameters.includePeerToPeer = false; parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }
}

/// What can go wrong for the iPad during a v3 pairing. Each maps to one plain line (I-4).
enum StudioPairingV3Failure: Error, Equatable, Sendable, CustomStringConvertible {
    /// The connection could not start, or ended before the Mac answered at all.
    case unavailable
    /// The PAKE refused the code: the Mac closed after the proof, or its proof did not check.
    case wrongCode
    /// No answer within the deadline, or the Mac stopped mid-way.
    case timedOut
    /// The Mac reported why it stopped.
    case macFailed(StudioPairingFailedReason)
    /// A record that breaks the protocol (order, number, size, seal, flood).
    case invalidResponse
    /// The person said no in a dialog, or it closed by itself (`timedOut`).
    case declined(timedOut: Bool)
    /// The setup the Mac sent was refused or not saved on this iPad (the acceptor says why).
    case setupRefused
    case cancelled
    var description: String { "<Studio pairing v3 failure>" }
}

struct StudioPairingV3Timing: Sendable, Equatable {
    /// From the start until the offer (P4), as v2's overall client deadline.
    var untilOffer: Duration = .seconds(20)
    /// Between records from the Mac after the handoff; any valid working record resets it.
    var idle: Duration = .seconds(15)
    /// From the handoff to the setup record.
    var setupCap: Duration = .seconds(180)
    /// More than `floodLimit` working records within `floodWindow` ends the session.
    var floodWindow: Duration = .seconds(1)
    var floodLimit = 2
    static let standard = StudioPairingV3Timing()
}

enum StudioPairingV3Decision: Sendable, Equatable {
    /// Go on; `switchPrinter` is the person's yes to "Use this printer on your Mac?".
    case proceed(switchPrinter: Bool)
    case cancel(timedOut: Bool)
}

enum StudioPairingV3Progress: Sendable, Equatable {
    case offered, handedOff, working(StudioPairingWorkingStage), received
}

/// A framed, bidirectional pairing connection. Bodies only: the channel adds and checks the
/// 4-byte length. Every call ends when the channel is closed or its task is cancelled.
protocol StudioPairingFrameChannel: AnyObject, Sendable {
    func open() async throws
    func send(_ body: Data) async throws
    func receive(maximum: Int) async throws -> Data
    func close()
}

/// The channel over one Network.framework TCP connection.
final class StudioPairingNWChannel: StudioPairingFrameChannel, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "org.polyform.studio.pair3.channel")
    private let peerAllowed: @Sendable (NWConnection) -> Bool
    private let lock = NSLock()
    private var closed = false
    private var opening: CheckedContinuation<Void, Error>?

    /// `peerAllowed` is the peer policy: RFC1918 IPv4 for every real pairing.
    init(connection: NWConnection, peerAllowed: @escaping @Sendable (NWConnection) -> Bool = { StudioPairingV3Wire.privatePeer($0) }) {
        self.connection = connection; self.peerAllowed = peerAllowed
    }

    private var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    func open() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    guard !isClosed else { continuation.resume(throwing: StudioPairingV3Failure.cancelled); return }
                    opening = continuation
                    connection.stateUpdateHandler = { [weak self] state in self?.changed(state) }
                    connection.start(queue: queue)
                }
            }
        }, onCancel: { self.close() })
    }

    private func changed(_ state: NWConnection.State) {
        switch state {
        case .ready:
            guard let opening else { return }
            self.opening = nil
            if peerAllowed(connection) { opening.resume() }
            else { opening.resume(throwing: StudioPairingV3Failure.unavailable); close() }
        case .failed, .waiting:
            opening?.resume(throwing: StudioPairingV3Failure.unavailable); opening = nil
            close()
        case .cancelled:
            opening?.resume(throwing: StudioPairingV3Failure.cancelled); opening = nil
        default: break
        }
    }

    func send(_ body: Data) async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !isClosed else { continuation.resume(throwing: StudioPairingV3Failure.cancelled); return }
                connection.send(content: StudioPairingV3Wire.frame(body), completion: .contentProcessed { error in
                    if error == nil { continuation.resume() } else { continuation.resume(throwing: StudioPairingV3Failure.unavailable) }
                })
            }
        }, onCancel: { self.close() })
    }

    func receive(maximum: Int) async throws -> Data {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                guard !isClosed else { continuation.resume(throwing: StudioPairingV3Failure.cancelled); return }
                connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [connection] data, _, _, error in
                    guard error == nil, let data, data.count == 4 else { continuation.resume(throwing: StudioPairingV3Failure.unavailable); return }
                    let length = data.reduce(0) { ($0 << 8) | Int($1) }
                    // Malformed or oversized headers fail before the body is allocated.
                    guard length > 0, length <= maximum else { continuation.resume(throwing: StudioPairingV3Failure.invalidResponse); return }
                    connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, error in
                        guard error == nil, let data, data.count == length else { continuation.resume(throwing: StudioPairingV3Failure.unavailable); return }
                        continuation.resume(returning: data)
                    }
                }
            }
        }, onCancel: { self.close() })
    }

    func close() {
        lock.lock(); let already = closed; closed = true; lock.unlock()
        guard !already else { return }
        connection.cancel()
    }
    deinit { connection.cancel() }
}

extension StudioPairingClient {
    /// Pairs with a Mac that advertises v3: proves the code, hands over this iPad's printer
    /// (or none, for the second-iPad shortcut) and returns once the Mac's setup bundle was
    /// accepted by `accept` and the receipt was sent. `decide` runs after the Mac has proved
    /// its code and before anything is sent; it shows the dialogs.
    static func pairV3(endpoint: NWEndpoint, sessionID: String, code: String, printer: StudioPrinterHandoff?,
                       timing: StudioPairingV3Timing = .standard,
                       decide: @escaping @Sendable (StudioPairingOffer) async -> StudioPairingV3Decision,
                       progress: @escaping @Sendable (StudioPairingV3Progress) -> Void,
                       accept: @escaping @Sendable (Data) async throws -> Void) async throws -> StudioPairingOffer {
        guard StudioPairingV3.validSessionID(sessionID), StudioPairingV3.suite == StudioPakeCrypto.suite, StudioPakeCrypto.validateCode(code),
              StudioPairingV3Wire.validEndpoint(endpoint, id: sessionID) else { throw StudioPairingV3Failure.unavailable }
        let channel = StudioPairingNWChannel(connection: NWConnection(to: endpoint, using: StudioPairingV3Wire.parameters()))
        return try await StudioPairingV3Client.run(channel: channel, sessionID: sessionID, code: code, printer: printer,
                                                   timing: timing, decide: decide, progress: progress, accept: accept)
    }
}

/// The iPad's side of one v3 session, over any channel. Linear: one packet at a time, every
/// wait bounded. The access code is sealed only after the Mac has proved the six digits.
enum StudioPairingV3Client {
    static func run(channel: any StudioPairingFrameChannel, sessionID: String, code: String, printer: StudioPrinterHandoff?,
                    timing: StudioPairingV3Timing,
                    decide: @escaping @Sendable (StudioPairingOffer) async -> StudioPairingV3Decision,
                    progress: @escaping @Sendable (StudioPairingV3Progress) -> Void,
                    accept: @escaping @Sendable (Data) async throws -> Void) async throws -> StudioPairingOffer {
        let core: StudioPakeClient
        do { core = try StudioPakeClient(code: code, sessionID: sessionID) } catch { throw StudioPairingV3Failure.unavailable }
        defer { core.cancel(); channel.close() }
        do {
            return try await session(channel: channel, core: core, id: sessionID, printer: printer, timing: timing,
                                     decide: decide, progress: progress, accept: accept)
        } catch let failure as StudioPairingV3Failure {
            throw Task.isCancelled ? StudioPairingV3Failure.cancelled : failure
        } catch {
            throw Task.isCancelled ? StudioPairingV3Failure.cancelled : StudioPairingV3Failure.invalidResponse
        }
    }

    private static func session(channel: any StudioPairingFrameChannel, core: StudioPakeClient, id: String,
                                printer: StudioPrinterHandoff?, timing: StudioPairingV3Timing,
                                decide: @escaping @Sendable (StudioPairingOffer) async -> StudioPairingV3Decision,
                                progress: @escaping @Sendable (StudioPairingV3Progress) -> Void,
                                accept: @escaping @Sendable (Data) async throws -> Void) async throws -> StudioPairingOffer {
        let clock = ContinuousClock()
        let offerDeadline = clock.now.advanced(by: timing.untilOffer)
        var frames: [Data] = []

        try await bounded(offerDeadline, channel: channel, failure: .unavailable) { try await channel.open() }
        // P1 hello
        let hello = core.hello
        let p1 = try StudioPairingV3Wire.body("hello", id: id,
            values: ["A": hello.publicValue.base64EncodedString(), "cn": hello.nonce.base64EncodedString()])
        frames.append(StudioPairingV3Wire.frame(p1))
        try await bounded(offerDeadline, channel: channel, failure: .unavailable) { try await channel.send(p1) }
        // P2 challenge
        let p2 = try await bounded(offerDeadline, channel: channel, failure: .timedOut, ended: .unavailable) {
            try await channel.receive(maximum: StudioPairingV3Wire.handshakeLimit)
        }
        let challenge = try StudioPairingV3Wire.parse(p2, type: "challenge", id: id, keys: ["salt", "B", "sn"])
        frames.append(StudioPairingV3Wire.frame(p2))
        let proof = try core.proof(for: .init(salt: StudioPairingV3Wire.data(challenge, "salt", count: 16),
            publicValue: StudioPairingV3Wire.data(challenge, "B", count: 384), nonce: StudioPairingV3Wire.data(challenge, "sn", count: 32)))
        // P3 client proof
        let p3 = try StudioPairingV3Wire.body("client-proof", id: id, values: ["proof": proof.base64EncodedString()])
        frames.append(StudioPairingV3Wire.frame(p3))
        try await bounded(offerDeadline, channel: channel, failure: .wrongCode) { try await channel.send(p3) }
        // P4 offer: a Mac that refused the proof closes here.
        let p4 = try await bounded(offerDeadline, channel: channel, failure: .timedOut, ended: .wrongCode) {
            try await channel.receive(maximum: StudioPairingV3Wire.offerLimit)
        }
        let offerPacket = try StudioPairingV3Wire.parse(p4, type: "offer", id: id, keys: ["proof", "nonce", "ciphertext", "tag"])
        frames.append(StudioPairingV3Wire.frame(p4))
        let sealed = StudioPakeSealed(proof: try StudioPairingV3Wire.data(offerPacket, "proof", count: 32),
                                      nonce: try StudioPairingV3Wire.data(offerPacket, "nonce", count: 12),
                                      ciphertext: try StudioPairingV3Wire.data(offerPacket, "ciphertext", count: StudioPairingV3Wire.offerCiphertext),
                                      tag: try StudioPairingV3Wire.data(offerPacket, "tag", count: StudioPairingV3Wire.tagBytes))
        // The server proof is checked inside open: a Mac without the code stops here.
        var plaintext: Data
        do { plaintext = try core.open(sealed) } catch { throw StudioPairingV3Failure.wrongCode }
        let offer: StudioPairingOffer
        do { offer = try StudioPairingOffer.decode(plaintext, sessionID: id) }
        catch { plaintext.resetBytes(in: plaintext.startIndex..<plaintext.endIndex); throw StudioPairingV3Failure.invalidResponse }
        plaintext.resetBytes(in: plaintext.startIndex..<plaintext.endIndex)
        progress(.offered)

        // Dialogs. No timer of ours runs here: the Mac allows 60 s from its offer for the whole
        // choice, and the page closes its dialogs 50 s after the first one appeared, all together.
        let switchPrinter: Bool
        switch await decide(offer) {
        case .cancel(let timedOut): throw StudioPairingV3Failure.declined(timedOut: timedOut)
        case .proceed(let confirmed): switchPrinter = confirmed
        }
        try Task.checkCancellation()

        let ack = try core.acknowledgement()
        let keys = try StudioPairingV3.keys(replyKey: offer.replyKey, sessionID: id, wire: frames,
                                            offerProof: sealed.proof, offerTag: sealed.tag)
        var handoff = try StudioPairingHandoffMessage(printer: printer, confirmsSwitch: switchPrinter).encoded(sessionID: id)
        let box: Data
        do { box = try StudioPairingV3.seal(handoff, key: keys.iPadToMac, type: "handoff", sessionID: id, seq: StudioPairingV3Wire.handoffSeq) }
        catch { handoff.resetBytes(in: handoff.startIndex..<handoff.endIndex); throw error }
        handoff.resetBytes(in: handoff.startIndex..<handoff.endIndex)
        // P5 handoff
        let p5 = try StudioPairingV3Wire.body("handoff", id: id,
            values: ["ack": ack.base64EncodedString(), "box": box.base64EncodedString()])
        let handedOff = clock.now
        try await bounded(handedOff.advanced(by: timing.idle), channel: channel, failure: .timedOut) { try await channel.send(p5) }
        progress(.handedOff)

        // P6 working ... P7 setup or P7' failed, strictly in order.
        let cap = handedOff.advanced(by: timing.setupCap)
        var expected: UInt64 = 1
        var recent: [ContinuousClock.Instant] = []
        while true {
            let idle = clock.now.advanced(by: timing.idle)
            let raw = try await bounded(min(idle, cap), channel: channel, failure: .timedOut, ended: .timedOut) {
                try await channel.receive(maximum: StudioPairingV3Wire.setupLimit)
            }
            let type = try StudioPairingV3Wire.type(of: raw, id: id)
            guard ["working", "setup", "failed"].contains(type) else { throw StudioPairingV3Failure.invalidResponse }
            let record = try StudioPairingV3Wire.parse(raw, type: type, id: id, keys: ["seq", "box"])
            let seq = try StudioPairingV3Wire.seq(record)
            guard seq == expected, seq <= (type == "working" ? UInt64(StudioPairingV3.maximumWorkingRecords) : StudioPairingV3Wire.lastMacSeq) else {
                throw StudioPairingV3Failure.invalidResponse
            }
            let boxRange = type == "setup" ? StudioPairingV3Wire.setupBox : StudioPairingV3Wire.smallBox
            var opened = try StudioPairingV3.open(try StudioPairingV3Wire.data(record, "box", count: boxRange), key: keys.macToIPad,
                                                  type: type, sessionID: id, seq: seq)
            expected += 1
            switch type {
            case "working":
                let stage = try StudioPairingRecord.decodeWorking(opened)
                let now = clock.now
                recent = recent.filter { now - $0 < timing.floodWindow } + [now]
                guard recent.count <= timing.floodLimit else { throw StudioPairingV3Failure.invalidResponse }
                progress(.working(stage))
            case "failed":
                throw StudioPairingV3Failure.macFailed(try StudioPairingRecord.decodeFailed(opened))
            default: // setup
                defer { opened.resetBytes(in: opened.startIndex..<opened.endIndex) }
                do { try await accept(opened) }
                catch let failure as StudioPairingV3Failure { throw failure }
                catch { throw StudioPairingV3Failure.setupRefused }
                // P8: only after a setup this iPad accepted.
                let receipt = try StudioPairingV3.seal(try StudioPairingRecord.received(), key: keys.iPadToMac, type: "received",
                                                       sessionID: id, seq: StudioPairingV3Wire.receiptSeq)
                let p8 = try StudioPairingV3Wire.body("received", id: id,
                    values: ["seq": Int(StudioPairingV3Wire.receiptSeq), "box": receipt.base64EncodedString()])
                // The setup is already saved: a lost receipt only delays "All set" on the Mac.
                try? await bounded(clock.now.advanced(by: timing.idle), channel: channel, failure: .timedOut) { try await channel.send(p8) }
                progress(.received)
                return offer
            }
        }
    }

    /// Runs one channel step until `deadline`. A timeout closes the channel, which ends the step.
    /// A step that fails on its own (the peer closed) throws `ended` when given, else `failure`.
    private static func bounded<T: Sendable>(_ deadline: ContinuousClock.Instant, channel: any StudioPairingFrameChannel,
                                             failure: StudioPairingV3Failure, ended: StudioPairingV3Failure? = nil,
                                             _ step: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await step() }
            group.addTask { try await Task.sleep(until: deadline, clock: ContinuousClock()); return nil }
            defer { group.cancelAll() }
            do {
                guard let first = try await group.next(), let value = first else {
                    channel.close(); throw failure
                }
                return value
            } catch let refused as StudioPairingV3Failure where refused == .invalidResponse {
                throw refused
            } catch is CancellationError {
                channel.close(); throw Task.isCancelled ? StudioPairingV3Failure.cancelled : failure
            } catch let other as StudioPairingV3Failure where other == failure {
                throw other
            } catch {
                channel.close(); throw Task.isCancelled ? StudioPairingV3Failure.cancelled : (ended ?? failure)
            }
        }
    }
}
