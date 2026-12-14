import Foundation
import Network

enum ChannelState { case ready, failed(ReportFailure), closed }
protocol ReportChannel: AnyObject {
    var onState: ((ChannelState) -> Void)? { get set }
    func start()
    func receive(_ completion: @escaping (Data?, Bool, ReportFailure?) -> Void)
    func send(_ data: Data, completion: @escaping (Bool) -> Void)
    func cancel()
}

/// Ready is delivered by Network.framework only after the pinned vendor policy
/// accepts TLS. There is no insecure/retry fallback and no arbitrary TLS input.
final class LocalTLSChannel: ReportChannel {
    var onState: ((ChannelState) -> Void)?
    private let connection: NWConnection
    private let queue: DispatchQueue
    init(configuration: ReaderConfiguration, queue: DispatchQueue) throws {
        self.queue = queue
        let tls = try StudioPrinterTrust.makeTLSOptions(serial: configuration.serial)
        connection = NWConnection(host: .init(configuration.host), port: 8883,
                                  using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
    }
    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.onState?(.ready)
            case .failed(let error): self?.onState?(.failed(Self.classify(error)))
            case .waiting(let error):
                if case .tls = error { self?.onState?(.failed(.tls_rejected)) }
            case .cancelled: self?.onState?(.closed)
            default: break
            }
        }
        connection.start(queue: queue)
    }
    func receive(_ completion: @escaping (Data?, Bool, ReportFailure?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, ended, error in
            completion(data, ended, error.map(Self.classify))
        }
    }
    func send(_ data: Data, completion: @escaping (Bool) -> Void) {
        connection.send(content: data, completion: .contentProcessed { completion($0 == nil) })
    }
    func cancel() { connection.stateUpdateHandler = nil; connection.cancel() }
    private static func classify(_ error: NWError) -> ReportFailure {
        if case .tls = error { return .tls_rejected }
        return .network_unavailable
    }
}

/// Serial-queue confined. Tests inject byte streams, TLS outcomes and clocks.
/// Each instance is ONE connection epoch; reconnect creates a new instance/UUID.
final class LocalReader {
    private let configuration: ReaderConfiguration
    private let channel: ReportChannel
    private let clock: () -> Receipt
    private let emit: (ReportEnvelope, Data) throws -> Void
    private let finished: () -> Void
    let sessionID: UUID
    private(set) var stopped = false
    private(set) var subscribed = false
    private var codec = StudioMQTTCodec()
    private var mqtt: StudioMQTTReadSession
    private var connectPacket: Data?
    private var sequence: UInt64 = 0
    private var pendingBytes = 0
    private var stageDeadline: Double
    private var timeoutCode: ReportFailure = .connection_timeout
    private var lastSent: Double
    private var pingDeadline: Double?
    private var lastStatusRequest: Double?
    private var lastVersionRequest: Double?
    private var querySequence: UInt64 = 0

    init(configuration: ReaderConfiguration, accessCode: String, channel: ReportChannel,
         clock: @escaping () -> Receipt = { .now }, sessionID: UUID = UUID(),
         emit: @escaping (ReportEnvelope, Data) throws -> Void, finished: @escaping () -> Void) throws {
        guard configuration.enabled else { throw ReportFailure.disabled }
        guard configuration.statusRefreshSeconds.map({ configuration.requestInitialStatus && (3...300).contains($0) }) ?? true else {
            throw ReportFailure.invalid_configuration
        }
        self.configuration = configuration; self.channel = channel; self.clock = clock
        self.sessionID = sessionID; self.emit = emit; self.finished = finished
        mqtt = StudioMQTTReadSession(serial: configuration.serial)
        let clientID = "Studio-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
        connectPacket = try StudioMQTTCodec.connect(clientID: clientID, accessCode: accessCode, keepAlive: 30)
        stageDeadline = clock().monotonic + 25; lastSent = clock().monotonic
    }

    func start() {
        channel.onState = { [weak self] state in self?.changed(state) }
        channel.start()
    }
    func cancel() { fail(.cancelled) }

    func tick() {
        guard !stopped else { return }
        let now = clock().monotonic
        if !subscribed && now >= stageDeadline { fail(timeoutCode) }
        else if let deadline = pingDeadline, now >= deadline { fail(.keepalive_timeout) }
        else if subscribed, let interval = configuration.statusRefreshSeconds, let previous = lastStatusRequest,
                now - previous >= Double(interval) {
            requestStatus(includeVersion: lastVersionRequest.map { now - $0 >= 20 } ?? true)
        }
        else if subscribed && pingDeadline == nil && now - lastSent >= 20 {
            pingDeadline = now + 10
            send(StudioMQTTCodec.ping)
        }
    }

    private func changed(_ state: ChannelState) {
        guard !stopped else { return }
        switch state {
        case .ready:
            guard let packet = connectPacket else { return fail(.protocol_rejected) }
            connectPacket = nil
            stageDeadline = clock().monotonic + 15; timeoutCode = .authentication_timeout
            send(packet)
            if !stopped { receive() }
        case .failed(let error): fail(error)
        case .closed: disconnect()
        }
    }

    private func receive() {
        channel.receive { [weak self] bytes, ended, error in
            guard let self, !self.stopped else { return }
            // Capture exactly once at the original transport callback, before
            // codec/session buffering or potentially blocking private IPC writes.
            let original = self.clock()
            do {
                if let bytes, !bytes.isEmpty {
                    for packet in try self.codec.append(bytes) {
                        guard !self.stopped else { return }
                        let oldPhase = self.mqtt.phase
                        let actions = try self.mqtt.receive(packet)
                        if oldPhase == .awaitingConnack && self.mqtt.phase == .awaitingSuback {
                            self.stageDeadline = original.monotonic + 15
                            self.timeoutCode = .subscription_timeout
                        }
                        for action in actions {
                            guard !self.stopped else { return }
                            switch action {
                            case .send(let data): self.send(data)
                            case .subscribed:
                                self.subscribed = true
                                try self.emit(.init(kind: "subscribed", session: self.sessionID,
                                    serialHash: self.configuration.serialHash, sequence: 0, receipt: original), Data())
                                if self.configuration.requestInitialStatus {
                                    self.requestStatus(includeVersion: true)
                                }
                            case .message(let data):
                                // Native codec acknowledges retained reports and
                                // bounds early data. Here early reports released
                                // on SUBACK and DUP redeliveries cannot get a new
                                // receipt. Discard them, then await a fresh report.
                                guard oldPhase == .subscribed, packet.type == 3, packet.header & 9 == 0 else { continue }
                                guard data.count <= IPCFrame.maximumPayload, self.sequence < UInt64.max - 1 else {
                                    throw ReportFailure.protocol_rejected
                                }
                                self.sequence += 1
                                try self.emit(.init(kind: "report", session: self.sessionID,
                                    serialHash: self.configuration.serialHash, sequence: self.sequence, receipt: original), data)
                            case .acknowledged:
                                // This read-only subscriber sends its status queries at QoS 0.
                                throw ReportFailure.protocol_rejected
                            case .pingResponse:
                                guard self.pingDeadline != nil else { throw ReportFailure.protocol_rejected }
                                self.pingDeadline = nil
                            }
                        }
                    }
                }
                if let error { self.fail(error) }
                else if ended { self.disconnect() }
                else if !self.stopped { self.receive() }
            } catch let error as StudioMQTTError {
                switch error {
                case .authenticationRejected: self.fail(.authentication_rejected)
                case .subscriptionRejected: self.fail(.subscription_rejected)
                default: self.fail(.protocol_rejected)
                }
            } catch let error as ReportFailure { self.fail(error) }
            catch { self.fail(.protocol_rejected) }
        }
    }

    private func requestStatus(includeVersion: Bool) {
        guard subscribed, !stopped else { return }
        do {
            guard querySequence <= UInt64.max - 2 else { throw ReportFailure.protocol_rejected }
            let queries = try StudioMQTTCodec.readQueries(serial: configuration.serial, sequence: querySequence)
            querySequence += 2
            lastStatusRequest = clock().monotonic
            // Bound version refresh to one per 20 s, with no catch-up burst.
            if includeVersion { lastVersionRequest = lastStatusRequest }
            for packet in (includeVersion ? queries : Array(queries.prefix(1))) {
                if stopped { return }
                send(packet)
            }
        } catch { fail(.protocol_rejected) }
    }

    private func send(_ bytes: Data) {
        guard !stopped else { return }
        guard bytes.count <= 64 * 1024 - pendingBytes else { return fail(.protocol_rejected) }
        pendingBytes += bytes.count; lastSent = clock().monotonic
        channel.send(bytes) { [weak self] okay in
            guard let self, !self.stopped else { return }
            self.pendingBytes -= bytes.count
            if !okay { self.fail(.network_unavailable) }
        }
    }

    private func fail(_ error: ReportFailure) { terminate(kind: "error", error: error) }
    private func disconnect() {
        if subscribed { terminate(kind: "disconnected") }
        else { fail(.network_unavailable) }
    }
    private func terminate(kind: String, error: ReportFailure? = nil) {
        guard !stopped else { return }
        stopped = true; connectPacket = nil
        channel.onState = nil; channel.cancel()
        if subscribed && sequence < UInt64.max { sequence += 1 }
        try? emit(.init(kind: kind, session: sessionID, serialHash: configuration.serialHash,
                        sequence: sequence, receipt: clock(), error: error), Data())
        finished()
    }
}
