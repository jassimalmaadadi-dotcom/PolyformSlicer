import Foundation
import Network

enum ChannelState { case ready, failed(String), closed }

/// One TLS byte stream to the printer's MQTT port. Tests inject a fake.
protocol PrinterChannel: AnyObject {
    var onState: ((ChannelState) -> Void)? { get set }
    /// The chain the pinned vendor policy accepted (leaf first, no anchor).
    var verifiedChain: [Data]? { get }
    func start()
    func receive(_ completion: @escaping (Data?, Bool, String?) -> Void)
    func send(_ data: Data, completion: @escaping (Bool) -> Void)
    func cancel()
}

private final class ChainBox: @unchecked Sendable {
    private let lock = NSLock()
    private var chain: [Data]?
    func set(_ value: [Data]) { lock.lock(); chain = value; lock.unlock() }
    var value: [Data]? { lock.lock(); defer { lock.unlock() }; return chain }
}

/// Network.framework TLS to printer:8883 with the unchanged iPad trust
/// (StudioPrinterTrust): pinned vendor anchors and exact serial identity.
/// `.ready` is delivered only after that policy accepted the peer; there is
/// no insecure or retry fallback. The accepted chain binds the FTPS upload.
final class TLSPrinterChannel: PrinterChannel {
    var onState: ((ChannelState) -> Void)?
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let chain = ChainBox()
    var verifiedChain: [Data]? { chain.value }

    init(host: String, serial: String, queue: DispatchQueue) throws {
        self.queue = queue
        let box = chain
        let tls = try StudioPrinterTrust.makeTLSOptions(serial: serial) { verified in box.set(verified) }
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.preferNoProxies = true
        connection = NWConnection(host: NWEndpoint.Host(host), port: 8883, using: parameters)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.onState?(.ready)
            case .failed(let error): self.onState?(.failed(self.classify(error)))
            case .waiting(let error):
                if case .tls = error { self.onState?(.failed("tls_rejected")) }
                else if self.connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                    self.onState?(.failed("local_network_denied"))
                }
            case .cancelled: self.onState?(.closed)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func receive(_ completion: @escaping (Data?, Bool, String?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, ended, error in
            completion(data, ended, error.map { self?.classify($0) ?? "connection_closed" })
        }
    }

    func send(_ data: Data, completion: @escaping (Bool) -> Void) {
        connection.send(content: data, completion: .contentProcessed { completion($0 == nil) })
    }

    func cancel() { connection.stateUpdateHandler = nil; connection.cancel() }

    private func classify(_ error: NWError) -> String {
        if case .tls = error { return "tls_rejected" }
        if connection.currentPath?.unsatisfiedReason == .localNetworkDenied { return "local_network_denied" }
        return "printer_unreachable"
    }
}

protocol PrinterSessionDelegate: AnyObject {
    func sessionSubscribed(_ session: PrinterSession)
    func sessionReported(_ session: PrinterSession)
    func session(_ session: PrinterSession, replied print: [String: Any], sequence: String, command: String)
    func sessionClosed(_ session: PrinterSession, code: String)
}

enum PublishError: Error { case notSent }

/// One authenticated MQTT session (one epoch; a reconnect is a new instance).
/// Serial-queue confined. It subscribes to the printer's report topic, keeps
/// the merged report, sends the fixed pushall query, and publishes only what
/// the shared codec allows (project_file, get_auto_nozzle_mapping). Replies
/// are matched by sequence_id and command as StudioDeviceStore does.
final class PrinterSession {
    enum Phase: Equatable { case connecting, authenticating, subscribing, subscribed, closed }

    let id = UUID()
    weak var delegate: PrinterSessionDelegate?
    private(set) var phase: Phase = .connecting
    private(set) var report = PrinterReportState()
    private(set) var lastStatusRequest: Double?
    private let serial: String
    private let channel: PrinterChannel
    private let clock: () -> Double
    private var codec = StudioMQTTCodec()
    private var mqtt: StudioMQTTReadSession
    private var connectPacket: Data?
    private var stageDeadline: Double
    private var stageCode = "connection_timeout"
    private var lastSent: Double
    private var pingDeadline: Double?
    private var pendingBytes = 0
    private var pending: [String: String] = [:]
    private var commandSequence: UInt64
    private var querySequence: UInt64 = 0
    private var a1VersionSequence: String?
    private var h2cVersionSequence: String?

    static let connectionSeconds = 25.0
    static let authenticationSeconds = 15.0
    static let subscriptionSeconds = 15.0
    static let keepAliveIdle = 20.0
    static let keepAliveResponse = 10.0

    init(serial: String, accessCode: String, channel: PrinterChannel, clock: @escaping () -> Double,
         firstSequence: UInt64 = UInt64.random(in: 10_000_000..<90_000_000)) throws {
        self.serial = serial; self.channel = channel; self.clock = clock
        mqtt = StudioMQTTReadSession(serial: serial)
        let clientID = "Studio-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
        connectPacket = try StudioMQTTCodec.connect(clientID: String(clientID), accessCode: accessCode, keepAlive: 30)
        commandSequence = firstSequence
        let now = clock()
        stageDeadline = now + Self.connectionSeconds; lastSent = now
    }

    var isSubscribed: Bool { phase == .subscribed }
    var verifiedChain: [Data]? { channel.verifiedChain }

    func start() {
        channel.onState = { [weak self] state in self?.changed(state) }
        channel.start()
    }

    func tick() {
        guard phase != .closed else { return }
        let now = clock()
        if phase != .subscribed && now >= stageDeadline { close(stageCode) }
        else if let deadline = pingDeadline, now >= deadline { close("keepalive_timeout") }
        else if phase == .subscribed && pingDeadline == nil && now - lastSent >= Self.keepAliveIdle {
            pingDeadline = now + Self.keepAliveResponse
            send(StudioMQTTCodec.ping)
        }
    }

    /// The fixed read-only pushall query. False if nothing could be sent.
    @discardableResult
    func requestStatus() -> Bool {
        guard phase == .subscribed, querySequence <= UInt64.max - 2,
              let pushall = (try? StudioMQTTCodec.readQueries(serial: serial, sequence: querySequence))?.first,
              pushall.count <= 64 * 1024 - pendingBytes else { return false }
        querySequence += 2
        lastStatusRequest = clock()
        send(pushall)
        return phase == .subscribed
    }

    /// The fixed read-only version query, scoped to the current project
    /// check and this authenticated command subscription.
    func requestA1Version() -> Bool {
        guard phase == .subscribed, querySequence < UInt64.max,
              let packet = try? StudioMQTTCodec.versionReadQuery(serial: serial, sequence: querySequence),
              packet.count <= 64 * 1024 - pendingBytes else { return false }
        a1VersionSequence = String(querySequence)
        querySequence += 1
        report.requestA1Version()
        send(packet)
        return phase == .subscribed
    }

    /// Use a nonzero per-session request ID, never an uncorrelated version broadcast.
    func requestH2CVersion() -> Bool {
        let sequence = nextSequence()
        guard phase == .subscribed, let id = UInt64(sequence),
              let packet = try? StudioMQTTCodec.versionReadQuery(serial: serial, sequence: id),
              packet.count <= 64 * 1024 - pendingBytes else { return false }
        h2cVersionSequence = sequence
        report.requestH2CVersion()
        send(packet)
        return phase == .subscribed
    }

    func nextSequence() -> String {
        commandSequence = commandSequence < 99_999_999 ? commandSequence + 1 : 10_000_000
        return String(commandSequence)
    }

    /// Hands one allowed printer command to the transport, at most once.
    /// Throws only when nothing was handed over; after a normal return the
    /// command may have reached the printer.
    func publish(_ fields: [String: Any], sequence: String) throws {
        guard phase == .subscribed, let command = fields["command"] as? String, pending[sequence] == nil else {
            throw PublishError.notSent
        }
        var print = fields
        print["sequence_id"] = sequence
        let object: [String: Any] = ["print": print]
        // Bambu's own JSON leaves "/" unescaped (url, param), as the iPad sends it.
        guard JSONSerialization.isValidJSONObject(object),
              let json = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let packet = try? StudioMQTTCodec.printerCommand(serial: serial, json: json),
              packet.count <= 64 * 1024 - pendingBytes else { throw PublishError.notSent }
        pending[sequence] = command
        send(packet)
    }

    func forget(_ sequence: String) { pending[sequence] = nil }

    /// Ends the session. `notify: false` for closes the owner asked for.
    func close(_ code: String, notify: Bool = true) {
        guard phase != .closed else { return }
        let wasSubscribed = phase == .subscribed
        phase = .closed
        connectPacket = nil; pending.removeAll()
        if wasSubscribed && !notify {
            channel.send(StudioMQTTCodec.disconnect) { _ in }
        }
        channel.onState = nil
        channel.cancel()
        if notify { delegate?.sessionClosed(self, code: code) }
    }

    private func changed(_ state: ChannelState) {
        guard phase != .closed else { return }
        switch state {
        case .ready:
            guard phase == .connecting, let packet = connectPacket else { return close("protocol_rejected") }
            connectPacket = nil
            phase = .authenticating
            stageDeadline = clock() + Self.authenticationSeconds; stageCode = "authentication_timeout"
            send(packet)
            if phase != .closed { receive() }
        case .failed(let code): close(code)
        case .closed: close("connection_closed")
        }
    }

    private func receive() {
        channel.receive { [weak self] bytes, ended, error in
            guard let self, self.phase != .closed else { return }
            let receipt = self.clock()
            do {
                if let bytes, !bytes.isEmpty {
                    for packet in try self.codec.append(bytes) {
                        guard self.phase != .closed else { return }
                        let oldPhase = self.mqtt.phase
                        let actions = try self.mqtt.receive(packet)
                        if oldPhase == .awaitingConnack && self.mqtt.phase == .awaitingSuback {
                            self.phase = .subscribing
                            self.stageDeadline = receipt + Self.subscriptionSeconds
                            self.stageCode = "subscription_timeout"
                        }
                        for action in actions {
                            guard self.phase != .closed else { return }
                            switch action {
                            case .send(let data): self.send(data)
                            case .subscribed:
                                self.phase = .subscribed
                                self.delegate?.sessionSubscribed(self)
                            case .message(let data):
                                // As the reader: reports released on SUBACK and
                                // DUP/retained deliveries are not fresh evidence.
                                guard oldPhase == .subscribed, packet.type == 3, packet.header & 9 == 0 else { continue }
                                self.message(data, at: receipt)
                            case .acknowledged:
                                // Broker receipt is not a project_file reply or
                                // print-start evidence. This sender keeps its
                                // command QoS unchanged and never retries it.
                                break
                            case .pingResponse:
                                guard self.pingDeadline != nil else { throw StudioMQTTError.unexpectedPacket }
                                self.pingDeadline = nil
                            }
                        }
                    }
                }
                guard self.phase != .closed else { return }
                if let error { self.close(error) }
                else if ended { self.close("connection_closed") }
                else { self.receive() }
            } catch let error as StudioMQTTError {
                switch error {
                case .authenticationRejected: self.close("authentication_rejected")
                case .subscriptionRejected: self.close("subscription_rejected")
                default: self.close("protocol_rejected")
                }
            } catch { self.close("protocol_rejected") }
        }
    }

    private func message(_ data: Data, at receipt: Double) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let info = object["info"] as? [String: Any], info["command"] as? String == "get_version" {
            let sequence = info["sequence_id"] as? String ?? LinkJSON.int(info["sequence_id"]).map(String.init)
            let correlated = h2cVersionSequence != nil && sequence == h2cVersionSequence
            report.observeH2CVersion(info, correlated: correlated, at: receipt)
            if correlated {
                h2cVersionSequence = nil
                // Demand a separate, subsequent full status even if an old
                // one was queued while the version request was in flight.
                guard object["print"] == nil, report.h2cVersion != nil,
                      requestStatus() else { return close("printer_identity_unavailable") }
                return
            }
        }
        if let expected = a1VersionSequence, let info = object["info"] as? [String: Any],
           info["command"] as? String == "get_version",
           (info["sequence_id"] as? String ?? LinkJSON.int(info["sequence_id"]).map(String.init)) == expected {
            a1VersionSequence = nil
            report.observeA1Version(info)
            delegate?.sessionReported(self)
        }
        guard let print = object["print"] as? [String: Any], let command = print["command"] as? String else { return }
        // A reply to one of our commands is consumed before status handling
        // (StudioDeviceStore.consumeCommandReply): same ID and same command.
        if !pending.isEmpty, StudioMQTTCodec.printerCommands.contains(command) {
            let sequence = (print["sequence_id"] as? String) ?? (print["sequence_id"] as? NSNumber)?.stringValue
            if let sequence, pending[sequence] == command {
                pending[sequence] = nil
                delegate?.session(self, replied: print, sequence: sequence, command: command)
                return
            }
        }
        guard command == "push_status" else { return }
        report.apply(print, at: receipt)
        delegate?.sessionReported(self)
    }

    private func send(_ bytes: Data) {
        guard phase != .closed else { return }
        guard bytes.count <= 64 * 1024 - pendingBytes else { return close("protocol_rejected") }
        pendingBytes += bytes.count; lastSent = clock()
        channel.send(bytes) { [weak self] okay in
            guard let self, self.phase != .closed else { return }
            self.pendingBytes -= bytes.count
            if !okay { self.close("connection_lost") }
        }
    }
}
