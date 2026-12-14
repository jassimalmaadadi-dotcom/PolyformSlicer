import Foundation
import Network


/// In-memory policy shared by connection instances. Unknown models are conservative.
final class StudioStatusRequestLimiter: @unchecked Sendable {
    enum Decision: Equatable, Sendable { case sent, deferred(age: TimeInterval, delay: TimeInterval) }
    enum PrintRead: Sendable {
        case review, afterUpload
        var cooldown: TimeInterval { self == .review ? 10 : 3 }
    }
    private struct Record {
        var last: TimeInterval?
        var h2c = false
        var printReads: [PrintRead: TimeInterval] = [:]
    }
    private var records: [String: Record] = [:]
    private let lock = NSLock()
    private let clock: () -> TimeInterval
    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.clock = clock }
    func observeFullModel(_ model: String?, serial: String) {
        guard let model else { return }
        lock.lock(); defer { lock.unlock() }
        var record = records[serial] ?? Record()
        record.h2c = ["O1C", "O1C2", "O1C2-V2"].contains(model)
        records[serial] = record
    }
    /// A review may need a new report within the monitor's five-minute window.
    /// The post-transfer read must be distinct, even for a very small upload.
    /// Neither path schedules a future request or speeds up monitoring.
    func requestForPrint(_ read: PrintRead, serial: String) -> Decision {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        var record = records[serial] ?? Record()
        if let last = record.printReads[read] {
            let age = max(0, now - last)
            if age < read.cooldown { return .deferred(age: age, delay: read.cooldown - age) }
        }
        record.printReads[read] = now
        record.last = now
        records[serial] = record
        return .sent
    }

    func request(serial: String, authenticatedH2CHint: Bool = false) -> Decision {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        var record = records[serial] ?? Record()
        if !record.h2c && !authenticatedH2CHint, let last = record.last {
            let age = max(0, now - last)
            if age < 300 { return .deferred(age: age, delay: 300 - age) }
        }
        record.last = now
        records[serial] = record
        return .sent
    }
}

/// Unique within this process; random starting point also avoids predictable reuse after restart.
final class StudioStatusProbeSequences: @unchecked Sendable {
    private let lock = NSLock()
    private var nextValue = UInt64.random(in: 1_000_000..<90_000_000)
    func next() -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        guard nextValue <= 99_999_999 else { return nil }
        defer { nextValue += 1 }
        return nextValue
    }
}

/// Per-connection probe state. An unconfirmed hint never enters the shared model cache.
struct StudioDeferredStatusBootstrap {
    let serial: String
    let generation: UInt64
    private(set) var probeSequence: String?
    private(set) var acceptedH2C = false

    mutating func beginProbe(serial: String, generation: UInt64, sequence: String) -> Bool {
        guard self.serial == serial, self.generation == generation, probeSequence == nil, !acceptedH2C else { return false }
        probeSequence = sequence
        return true
    }

    mutating func acceptVersion(_ data: Data, serial: String, generation: UInt64, hasDeferredRequest: Bool) -> Bool {
        guard self.serial == serial, self.generation == generation, hasDeferredRequest,
              !acceptedH2C, let sequence = probeSequence, data.count <= 64 * 1024,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let info = root["info"] as? [String: Any], info["command"] as? String == "get_version",
              info["sequence_id"] as? String == sequence,
              info["result"] == nil || info["result"] as? String == "success",
              let modules = info["module"] as? [[String: Any]] else { return false }
        let ota = modules.filter { $0["name"] as? String == "ota" }
        guard ota.count == 1, ota[0]["product_name"] as? String == "Bambu Lab H2C" else { return false }
        acceptedH2C = true
        return true
    }
}

enum StudioLANEvent: Sendable {
    case connecting, authenticating, subscribed, message(Data), failed(String), disconnected
    /// A QoS 1 command's fate on the broker: PUBACK received, or none within
    /// 10 s or before the connection closed. Never followed by a re-send.
    case delivery(sequence: String, acknowledged: Bool)
    /// Only a transport interruption; authentication, trust, permission and
    /// malformed-protocol failures remain terminal. Never authorizes a command retry.
    case interrupted(String)
    /// Local TLS failed before any MQTT CONNECT/access-code bytes were sent.
    /// This rejects the peer; a store may separately try its saved remote route.
    case peerRejectedBeforeAuthentication
}

/// QoS 1 packet IDs: 2 to 65535 (1 is the subscription's), skipping any still
/// waiting for PUBACK; at most 8 waiting at once.
struct StudioMQTTPacketIDs: Equatable, Sendable {
    static let limit = 8
    private var nextID: UInt16 = 2

    mutating func next(excluding inFlight: Set<UInt16>) -> UInt16? {
        guard inFlight.count < Self.limit else { return nil }
        for _ in 0..<65534 {
            let id = nextID
            nextID = nextID == UInt16.max ? 2 : nextID + 1
            if !inFlight.contains(id) { return id }
        }
        return nil
    }
}

/// Every asynchronous error path uses the same classification before closing
/// the connection. Receive/send callbacks may precede NWConnection's state
/// callback, so stateUpdateHandler alone cannot enforce terminal trust errors.
// Only a local failure before MQTT authentication has a distinct rejection
// marker; it never makes the rejected TLS peer trusted.
enum StudioLANFailureClassifier {
    static func proxyStartup(_ error: Error) -> StudioLANEvent {
        if case .proxyUnavailable = error as? StudioRemoteAccessError { return .interrupted(error.localizedDescription) }
        return .failed(error.localizedDescription)
    }

    /// `certificateRejected`: one of our own certificate checks refused the peer in this attempt
    /// (StudioTrustVerdict). A TLS error without that is a handshake that broke, an ordinary
    /// interruption: it is retried like any other and never called a trust failure.
    static func event(error: NWError?, localNetworkDenied: Bool, message: String, localBeforeAuthentication: Bool = false,
                      certificateRejected: Bool = true) -> StudioLANEvent {
        if localNetworkDenied {
            return .failed(StudioLANConnectionDeadline.permissionFailure)
        }
        if case .tls? = error {
            guard certificateRejected else { return .interrupted(StudioLANConnectionDeadline.handshakeInterrupted) }
            return localBeforeAuthentication ? .peerRejectedBeforeAuthentication
                : .failed(StudioLANConnectionDeadline.certificateFailure)
        }
        if case .posix(let code)? = error, code == .EACCES || code == .EPERM {
            return .failed("Network access was denied. Check the iPad's network permissions before reconnecting.")
        }
        return .interrupted(message)
    }
}

/// Groups the event callbacks one network read produces, on the thread that
/// delivers them. A consumer that forwards events to another queue may defer
/// that hop to the end of the read, so a read carrying several MQTT messages
/// costs one hop (StudioPrinterReportPipeline). Outside a read, deferred work
/// runs at once; nothing about the events themselves or their order changes.
enum StudioLANReadGroup {
    private final class Group { var deferred: [() -> Void] = [] }
    private static let key = "org.polyform.studio.printer.lan.read-group"

    /// Runs `body`; work its callbacks deferred runs, in order, when it returns.
    static func perform(_ body: () -> Void) {
        let storage = Thread.current.threadDictionary
        guard storage[key] == nil else { body(); return } // Nested: the outer read runs it.
        let group = Group()
        storage[key] = group
        defer {
            storage.removeObject(forKey: key)
            group.deferred.forEach { $0() }
        }
        body()
    }

    /// Runs `work` at the end of the read in progress on this thread, or now.
    static func afterCurrentRead(_ work: @escaping () -> Void) {
        if let group = Thread.current.threadDictionary[key] as? Group { group.deferred.append(work) }
        else { work() }
    }
}

/// One connection generation. Callback receipt begins before parsing and
/// ends after the entire batch has been applied on the main actor. The lock
/// is never held across parsing, a queue hop, or an asynchronous network wait.
final class StudioStopPublicationFence: @unchecked Sendable {
    fileprivate let lock = NSLock()
    fileprivate var pending = 0
    func received() { lock.withLock { pending += 1 } }
    func applied(_ count: Int) { lock.withLock { pending -= count } }
}

/// Valid for one exact, confirmed Stop. Only the transport's serial queue
/// can spend it, immediately around the synchronous enqueue, with no pending
/// input that could replace the task. A denied attempt is never rescheduled.
final class StudioStopPublicationPermit: @unchecked Sendable {
    typealias Receipt = StudioDeviceStore.TransportReceipt
    private let fence: StudioStopPublicationFence
    private let task: StudioPrinterTaskIdentity
    private let serial: String
    private let clock: @Sendable () -> Receipt
    let requested: Receipt
    let timeout: TimeInterval
    let sequence: String
    private var available = true
    private var publication: Receipt?

    init(fence: StudioStopPublicationFence, task: StudioPrinterTaskIdentity, serial: String, sequence: String,
         requested: Receipt, timeout: TimeInterval, clock: @escaping @Sendable () -> Receipt) {
        self.fence = fence; self.task = task; self.serial = serial; self.sequence = sequence
        self.requested = requested; self.timeout = timeout; self.clock = clock
    }

    var publishedAt: Receipt? { fence.lock.withLock { publication } }
    func revoke() { fence.lock.withLock { available = false } }

    /// Run on the MQTT queue, which also owns the decoder. An incomplete
    /// PUBLISH may already identify a replacement, before any callback exists.
    func publish(serial: String, codec: StudioMQTTCodec, _ enqueue: () -> Void) -> Bool {
        guard codec.buffered.isEmpty else { revoke(); return false }
        return publish(serial: serial, enqueue)
    }

    func publish(serial: String, _ enqueue: () -> Void) -> Bool {
        fence.lock.withLock {
            guard available else { return false }
            available = false
            let now = clock()
            guard serial == self.serial, fence.pending == 0, now.receivedAt >= requested.receivedAt,
                  (0..<timeout).contains(now.receivedUptime - requested.receivedUptime),
                  task.isFresh(at: now.receivedAt, uptime: now.receivedUptime) else { return false }
            publication = now
            enqueue()
            return true
        }
    }
}

protocol StudioLANTransport: AnyObject {
    var usesRemoteAccess: Bool { get }
    @MainActor var storedPrintRoute: StudioUsageSharing.Route { get }
    /// A remote transport whose pairing's shared direct link is ready (new
    /// streams ride it rather than the relay). Read on any thread.
    var directLinkReady: Bool { get }
    /// The printer certificate chain this session verified (leaf first), if any.
    var verifiedCertificateChain: [Data]? { get }
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void)
    func disconnect()
    func requestFullStatus()
    func requestFullStatus(completion: @escaping @Sendable (StudioStatusRequestLimiter.Decision?) -> Void)
    func requestPrintStatus(_ read: StudioStatusRequestLimiter.PrintRead, serial: String) -> StudioStatusRequestLimiter.Decision
    func observeFullPrinterModel(_ model: String?, serial: String, receivedUptime: TimeInterval)
    func observeVersionReply(_ data: Data)
    /// Publish one allowed printer command (see StudioMQTTCodec.printerCommands)
    /// on the subscribed session. `completion` reports whether it was handed to
    /// the network; the printer's answer arrives as a normal report message.
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void)
    func sendConfirmedStop(_ json: Data, permit: StudioStopPublicationPermit, completion: @escaping @Sendable (Bool) -> Void)
    /// The network just changed: find out now whether this session still answers, instead of
    /// waiting for its next keep-alive (owner, 13 Nov 2026: switching in and out of the home
    /// network took too long). No answer ends the session as an ordinary interruption.
    func probe()
}

extension StudioLANTransport {
    func requestFullStatus(completion: @escaping @Sendable (StudioStatusRequestLimiter.Decision?) -> Void) { requestFullStatus(); completion(.sent) }
    func requestPrintStatus(_ read: StudioStatusRequestLimiter.PrintRead, serial: String) -> StudioStatusRequestLimiter.Decision {
        requestFullStatus()
        return .sent
    }
    func observeFullPrinterModel(_ model: String?, serial: String, receivedUptime: TimeInterval) {}
    func observeVersionReply(_ data: Data) {}
    var usesRemoteAccess: Bool { false }
    @MainActor var storedPrintRoute: StudioUsageSharing.Route { usesRemoteAccess ? .unknown : .direct }
    var directLinkReady: Bool { false }
    var verifiedCertificateChain: [Data]? { nil }
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { completion(false) }
    // Never fall back to an unguarded or asynchronously queued command.
    func sendConfirmedStop(_ json: Data, permit: StudioStopPublicationPermit, completion: @escaping @Sendable (Bool) -> Void) {
        completion(false)
    }
    func probe() {}
}

enum StudioLANValidationError: LocalizedError {
    case invalidHost, invalidSerial, invalidAccessCode
    var errorDescription: String? {
        switch self {
        case .invalidHost: return "Enter the printer's private or link-local IP address from its network settings."
        case .invalidSerial: return "Enter the printer's serial number using letters and numbers only."
        case .invalidAccessCode: return "Enter the LAN access code shown on the printer."
        }
    }
}

/// Network.framework can report a denied local path while the first permission
/// prompt is still awaiting the owner. Waiting must not restart or abandon this
/// finite window; a terminal TLS rejection is a separate failure.
struct StudioLANConnectionDeadline {
    enum Stage { case connection, authentication, subscription }
    let stage: Stage
    let expiresAt: TimeInterval
    static let certificateFailure = "The printer's secure connection could not be verified. Check its serial number, date and firmware."
    static let permissionFailure = "Local Network access is denied. Enable it for Polyform Slicer in Settings, then reconnect."
    /// A secure connection that broke before any certificate was refused.
    static let handshakeInterrupted = "The connection to the printer was interrupted."

    init(stage: Stage, startedAt: TimeInterval, connectionTimeout: TimeInterval = 25) {
        self.stage = stage
        let timeout = connectionTimeout.isFinite ? min(25, max(1, connectionTimeout)) : 25
        expiresAt = startedAt + (stage == .connection ? timeout : 15)
    }

    static func failureWhileWaiting(_ error: NWError) -> String? {
        if case .tls = error { return certificateFailure }
        return nil
    }

    func failure(at now: TimeInterval, localNetworkDenied: Bool) -> String? {
        guard now >= expiresAt else { return nil }
        if localNetworkDenied { return Self.permissionFailure }
        switch stage {
        case .connection:
            return "The printer could not be reached. Check Local Network permission, the printer’s IP address and LAN settings."
        case .authentication:
            return "Printer sign-in timed out. Check the eight-character LAN access code on the printer and try again."
        case .subscription:
            return "Sign-in succeeded, but the printer did not confirm status updates. Check the serial number and LAN settings, then reconnect."
        }
    }
}

// All mutable state is confined to queue. Callbacks carry generation checks and
// never publish a previous connection's result into the next session.
final class StudioLANConnection: StudioLANTransport, @unchecked Sendable {
    private let remoteAccess: StudioRemoteAccess?
    private let monitorPresence: StudioMobilePresence?
    var usesRemoteAccess: Bool { remoteAccess != nil }
    @MainActor var storedPrintRoute: StudioUsageSharing.Route {
        guard let remoteAccess else { return .direct }
        // v3 MQTT uses the relay-only TLS stream. A direct link being
        // available says nothing about the carrier of an older stream.
        return remoteAccess.schemaVersion == 3 ? .relay : .unknown
    }
    /// This attempt's certificate verdict (nil before the first attempt: treated as refused).
    private var trustVerdict: StudioTrustVerdict?
    var directLinkReady: Bool {
        guard let remoteAccess, remoteAccess.usesWebSocket else { return false }
        return StudioDirectLink.isReady(username: remoteAccess.username)
    }
    private let connectionTimeout: TimeInterval
    init(remoteAccess: StudioRemoteAccess? = nil, connectionTimeout: TimeInterval = 25, monitorPresence: StudioMobilePresence? = nil) {
        self.remoteAccess = remoteAccess; self.connectionTimeout = connectionTimeout
        self.monitorPresence = monitorPresence
    }
    @MainActor static func production(route: StudioConnectionRoute) -> (any StudioLANTransport)? {
        if route == .local { return StudioLANConnection(connectionTimeout: 5) }
        do {
            guard let pairing = try StudioRemoteAccessKeychain.read() else { return nil }
            return StudioLANConnection(remoteAccess: pairing, monitorPresence: StudioMobilePresence.current)
        } catch let error as StudioRemoteAccessError { return StudioRemoteAccessUnavailableTransport(error: error) }
        catch { return StudioRemoteAccessUnavailableTransport(error: .invalidPairing) }
    }
    @MainActor static func production() -> any StudioLANTransport {
        do { return StudioLANConnection(remoteAccess: try StudioRemoteAccessKeychain.read(), monitorPresence: StudioMobilePresence.current) }
        catch let error as StudioRemoteAccessError { return StudioRemoteAccessUnavailableTransport(error: error) }
        catch { return StudioRemoteAccessUnavailableTransport(error: .invalidPairing) }
    }
    private let queue = DispatchQueue(label: "org.polyform.studio.printer.lan")
    private var connection: NWConnection?
    private var remoteBridge: StudioWebSocketProxy?
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    private var generation: UInt64 = 0
    private var codec = StudioMQTTCodec()
    private var session: StudioMQTTReadSession?
    private var connectPacket: Data?
    private var timer: DispatchSourceTimer?
    private var attemptDeadline: StudioLANConnectionDeadline?
    private var lastSent: TimeInterval = 0
    private var pingDeadline: TimeInterval?
    private static let fullRequestLimiter = StudioStatusRequestLimiter()
    private static let probeSequences = StudioStatusProbeSequences()
    private var deferredFullRequest: DispatchWorkItem?
    private var deferredFullRequestID: UUID?
    private var deferredRequestedAt: TimeInterval?
    private var statusBootstrap: StudioDeferredStatusBootstrap?
    private var notificationGeneration: UInt64 = 0
    private var sequence: UInt64 = 0
    private var pendingSendBytes = 0
    /// QoS 1 commands awaiting PUBACK: packet ID → (sequence ID, sent at).
    private var unacknowledged: [UInt16: (sequence: String, sentAt: TimeInterval)] = [:]
    private var packetIDs = StudioMQTTPacketIDs()
    private let keepAlive: UInt16 = 30
    private let chainLock = NSLock()
    private var verifiedChain: [Data]?
    var verifiedCertificateChain: [Data]? { chainLock.lock(); defer { chainLock.unlock() }; return verifiedChain }

    deinit {
        timer?.cancel()
        connection?.cancel()
        remoteBridge?.cancel()
    }

    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        // Convert the secret immediately; no String property/long-lived callback retains it.
        let packet: Data
        do {
            try Self.validate(host: host, serial: serial, accessCode: accessCode)
            // MQTT 3.1.1 requires brokers to support IDs up to 23 bytes.
            let clientID = "Studio-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
            packet = try StudioMQTTCodec.connect(clientID: clientID, accessCode: accessCode, keepAlive: keepAlive)
        } catch {
            queue.async { [weak self] in
                guard let self else { return }
                self.close(notify: false)
                event(.failed("Enter a local printer IP address, serial number and LAN access code."))
            }
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.close(notify: false)
            self.callback = event
            self.session = StudioMQTTReadSession(serial: serial)
            self.connectPacket = packet
            self.attemptDeadline = StudioLANConnectionDeadline(stage: .connection, startedAt: Self.now,
                connectionTimeout: self.connectionTimeout)
            self.lastSent = Self.now
            let token = self.generation
            do {
                self.chainLock.lock(); self.verifiedChain = nil; self.chainLock.unlock()
                // One verdict per attempt, written by the printer's and the Mac's certificate checks.
                let verdict = StudioTrustVerdict(); self.trustVerdict = verdict
                let tls = try StudioPrinterTrust.makeTLSOptions(serial: serial, verdict: verdict) { [weak self] chain in
                    guard let self else { return }
                    self.chainLock.lock(); self.verifiedChain = chain; self.chainLock.unlock()
                }
                let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
                if let remoteAccess = self.remoteAccess {
                    try remoteAccess.carries(printerHost: host, serial: serial)
                    if remoteAccess.usesWebSocket {
                        let bridge = try StudioWebSocketProxy(route: remoteAccess, monitorPresence: self.monitorPresence)
                        bridge.gatewayVerdict = verdict
                        self.remoteBridge = bridge
                        event(.connecting)
                        self.startTimer(generation: token)
                        bridge.start { [weak self] result in
                            guard let self else { bridge.cancel(); return }
                            self.queue.async {
                                guard self.generation == token else { bridge.cancel(); return }
                                do {
                                    let privacy = NWParameters.PrivacyContext(description: "Studio paired WSS printer")
                                    privacy.proxyConfigurations = [try result.get()]
                                    parameters.setPrivacyContext(privacy)
                                    self.startConnection(host: host, parameters: parameters, generation: token)
                                } catch { self.endAttempt(with: StudioLANFailureClassifier.proxyStartup(error)) }
                            }
                        }
                        return
                    }
                    let privacy = NWParameters.PrivacyContext(description: "Studio paired remote printer")
                    privacy.proxyConfigurations = [try remoteAccess.proxyConfiguration()]
                    parameters.setPrivacyContext(privacy)
                }
                event(.connecting)
                self.startTimer(generation: token)
                self.startConnection(host: host, parameters: parameters, generation: token)
            } catch let error as StudioRemoteAccessError {
                self.fail(error.localizedDescription)
            } catch {
                self.fail("Printer certificate verification is unavailable. Reinstall this build before connecting.")
            }
        }
    }

    private func startConnection(host: String, parameters: NWParameters, generation token: UInt64) {
        let connection = NWConnection(host: NWEndpoint.Host(host), port: 8883, using: parameters)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == token else { return }
            self.changed(state, generation: token)
        }
        connection.start(queue: queue)
    }

    func disconnect() {
        queue.async { [weak self] in self?.close(notify: true) }
    }

    /// How long a keep-alive sent after a network change may go unanswered.
    static let probeSeconds: TimeInterval = 4

    /// One keep-alive now with a short wait. A keep-alive already on its way is not doubled
    /// (the printer answers each one); its wait is shortened instead.
    func probe() {
        queue.async { [weak self] in
            guard let self, self.session?.phase == .subscribed else { return }
            let deadline = Self.now + Self.probeSeconds
            if let pending = self.pingDeadline {
                self.pingDeadline = min(pending, deadline)
            } else {
                self.pingDeadline = deadline
                self.send(StudioMQTTCodec.ping, generation: self.generation)
            }
        }
    }

    func requestFullStatus() { requestFullStatus { _ in } }
    func requestFullStatus(completion: @escaping @Sendable (StudioStatusRequestLimiter.Decision?) -> Void) {
        queue.async { [weak self] in completion(self?.sendReadQueries()) }
    }
    func requestPrintStatus(_ read: StudioStatusRequestLimiter.PrintRead, serial: String) -> StudioStatusRequestLimiter.Decision {
        let token = currentNotificationGeneration()
        let decision = Self.fullRequestLimiter.requestForPrint(read, serial: serial)
        if decision == .sent {
            queue.async { [weak self] in
                guard let self, self.generation == token, self.remoteAccess == nil,
                      self.session?.phase == .subscribed, self.session?.serial == serial else { return }
                self.publishReadQueries(serial: serial, skipBundledVersion: true)
            }
        }
        return decision
    }

    private func currentNotificationGeneration() -> UInt64 {
        chainLock.lock(); defer { chainLock.unlock() }; return notificationGeneration
    }
    func observeFullPrinterModel(_ model: String?, serial: String, receivedUptime: TimeInterval) {
        let token = currentNotificationGeneration()
        queue.async { [weak self] in
            guard let self, self.generation == token, self.session?.phase == .subscribed,
                  self.session?.serial == serial else { return }
            if let requestedAt = self.deferredRequestedAt, receivedUptime >= requestedAt {
                self.deferredFullRequest?.cancel(); self.deferredFullRequest = nil; self.deferredFullRequestID = nil
                self.deferredRequestedAt = nil; self.statusBootstrap = nil
            }
            Self.fullRequestLimiter.observeFullModel(model, serial: serial)
        }
    }
    func observeVersionReply(_ data: Data) {
        let token = currentNotificationGeneration()
        queue.async { [weak self] in self?.acceptDeferredVersionHint(data, generation: token) }
    }

    /// Printer details › Advanced connection settings (QoS 1 acknowledged commands, docs/specs/mqtt-qos1.md); off by default.
    static let acknowledgedCommandsKey = "studio.mqtt.qos1"

    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) {
        enqueueCommand(json, permit: nil, completion: completion)
    }

    func sendConfirmedStop(_ json: Data, permit: StudioStopPublicationPermit, completion: @escaping @Sendable (Bool) -> Void) {
        enqueueCommand(json, permit: permit, completion: completion)
    }

    private func enqueueCommand(_ json: Data, permit: StudioStopPublicationPermit?, completion: @escaping @Sendable (Bool) -> Void) {
        let token = currentNotificationGeneration()
        queue.async { [weak self] in
            guard let self, self.session?.phase == .subscribed, let serial = self.session?.serial else {
                completion(false); return
            }
            var packetID: UInt16?
            let identity = StudioMQTTCodec.commandIdentity(json)
            if UserDefaults.standard.bool(forKey: Self.acknowledgedCommandsKey), let identity,
               StudioMQTTCodec.acknowledgedRoutes.contains(identity.route) {
                // At most 8 waiting for PUBACK; a ninth is refused, never queued.
                guard let id = self.packetIDs.next(excluding: Set(self.unacknowledged.keys)) else { completion(false); return }
                packetID = id
            }
            guard let packet = try? StudioMQTTCodec.appPrinterCommand(serial: serial, json: json, packetID: packetID) else {
                completion(false); return
            }
            func publish() {
                if let packetID, let identity { self.unacknowledged[packetID] = (identity.sequence, Self.now) }
                self.send(packet, generation: self.generation)
            }
            if let permit {
                // Check capacity outside the permit. A synchronous connection
                // failure calls the event handler, which takes the same fence.
                guard token == self.generation, self.connection != nil, identity?.route == "print.stop",
                      identity?.sequence == permit.sequence, packet.count <= 64 * 1024 - self.pendingSendBytes else {
                    completion(false); return
                }
                completion(permit.publish(serial: serial, codec: self.codec, publish))
            } else {
                publish()
                completion(self.connection != nil)
            }
        }
    }

    private func changed(_ state: NWConnection.State, generation token: UInt64) {
        switch state {
        case .ready:
            guard let packet = connectPacket else { return }
            connectPacket = nil
            attemptDeadline = StudioLANConnectionDeadline(stage: .authentication, startedAt: Self.now)
            callback?(.authenticating)
            send(packet, generation: token)
            receive(generation: token)
        case .waiting(let error):
            if StudioLANConnectionDeadline.failureWhileWaiting(error) != nil {
                transportInterrupted(StudioLANConnectionDeadline.certificateFailure, error: error)
            }
            // Network.framework may wait for the permission prompt or connectivity.
            // A first-use denied path can change after the owner answers. Keep
            // the original deadline and inspect the current path when it expires.
        case .failed(let error):
            if connection?.currentPath?.unsatisfiedReason == .localNetworkDenied {
                fail("Local Network access is denied. Enable it for Polyform Slicer in Settings, then reconnect.")
            } else {
                transportInterrupted("Could not reach the printer. Check its IP address and local network.", error: error)
            }
        case .cancelled:
            close(notify: true)
        default: break
        }
    }

    private func receive(generation token: UInt64) {
        guard generation == token, let connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, ended, error in
            guard let self, self.generation == token else { return }
            // One read can carry several MQTT messages: their callbacks form
            // one group, so a consumer hops to the main queue once per read.
            StudioLANReadGroup.perform { self.handleRead(data, ended: ended, error: error, generation: token) }
        }
    }

    private func handleRead(_ data: Data?, ended: Bool, error: NWError?, generation token: UInt64) {
        do {
            if let data, !data.isEmpty {
                for packet in try self.codec.append(data) {
                    guard self.generation == token else { return }
                    guard var session = self.session else { return }
                    let oldPhase = session.phase
                    let actions = try session.receive(packet)
                    self.session = session
                    if oldPhase == .awaitingConnack && session.phase == .awaitingSuback {
                        self.attemptDeadline = StudioLANConnectionDeadline(stage: .subscription, startedAt: Self.now)
                    }
                    for action in actions {
                        guard self.generation == token else { return }
                        switch action {
                        case .send(let bytes): self.send(bytes, generation: token)
                        case .subscribed:
                            self.attemptDeadline = nil
                            self.callback?(.subscribed)
                            if let serial = self.session?.serial {
                                self.statusBootstrap = StudioDeferredStatusBootstrap(serial: serial, generation: token)
                            }
                            self.sendReadQueries(allowVersionProbe: true)
                        case .message(let bytes): self.callback?(.message(bytes))
                        case .pingResponse:
                            guard self.pingDeadline != nil else { throw StudioMQTTError.unexpectedPacket }
                            self.pingDeadline = nil
                        case .acknowledged(let id):
                            // An ID we're not waiting for (already acknowledged) is ignored.
                            if let entry = self.unacknowledged.removeValue(forKey: id) {
                                self.callback?(.delivery(sequence: entry.sequence, acknowledged: true))
                            }
                        }
                    }
                }
            }
            guard self.generation == token else { return }
            if ended || error != nil {
                // A TCP/WSS interruption may cut a valid MQTT packet in
                // half. Discard that partial packet when closing, then let
                // monitoring reconnect. Malformed complete packets still
                // fail in append/session.receive above.
                self.transportInterrupted("The printer connection closed.", error: error)
            } else { self.receive(generation: token) }
        } catch {
            self.fail(Self.message(for: error))
        }
    }

    private func acceptDeferredVersionHint(_ data: Data, generation token: UInt64) {
        guard generation == token, session?.phase == .subscribed, let serial = session?.serial,
              var bootstrap = statusBootstrap,
              bootstrap.acceptVersion(data, serial: serial, generation: token,
                                      hasDeferredRequest: deferredFullRequestID != nil) else { return }
        statusBootstrap = bootstrap
        // The matching version has already arrived; send only the pending pushall.
        sendReadQueries(skipBundledVersion: true)
    }

    @discardableResult private func sendReadQueries(allowVersionProbe: Bool = false,
                                                    skipBundledVersion: Bool = false) -> StudioStatusRequestLimiter.Decision? {
        guard session?.phase == .subscribed, let serial = session?.serial else { return nil }
        let hint = statusBootstrap?.acceptedH2C == true
        let decision = Self.fullRequestLimiter.request(serial: serial, authenticatedH2CHint: hint)
        deferredFullRequest?.cancel(); deferredFullRequest = nil; deferredFullRequestID = nil
        deferredRequestedAt = nil
        switch decision {
        case .deferred(_, let delay):
            deferredRequestedAt = Self.now
            let token = generation, requestID = UUID()
            deferredFullRequestID = requestID
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.generation == token, self.deferredFullRequestID == requestID else { return }
                self.sendReadQueries()
            }
            deferredFullRequest = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
            if allowVersionProbe, var bootstrap = statusBootstrap {
                do {
                    guard let probeNumber = Self.probeSequences.next() else { return decision }
                    let version = try StudioMQTTCodec.versionReadQuery(serial: serial, sequence: probeNumber)
                    if bootstrap.beginProbe(serial: serial, generation: generation, sequence: String(probeNumber)) {
                        statusBootstrap = bootstrap
                        send(version, generation: generation)
                    }
                } catch { fail("Could not prepare a printer status request.") }
            }
        case .sent:
            publishReadQueries(serial: serial, skipBundledVersion: skipBundledVersion)
        }
        return decision
    }

    private func publishReadQueries(serial: String, skipBundledVersion: Bool) {
        do {
            let packets = try StudioMQTTCodec.readQueries(serial: serial, sequence: sequence)
            sequence = sequence <= UInt64.max - 2 ? sequence + 2 : 0
            for (index, packet) in packets.enumerated() {
                if skipBundledVersion && index == 1 { continue }
                send(packet, generation: generation)
            }
        } catch { fail("Could not prepare a printer status request.") }
    }

    private func send(_ bytes: Data, generation token: UInt64) {
        guard generation == token, let connection else { return }
        guard bytes.count <= 64 * 1024 - pendingSendBytes else {
            fail("The printer connection is not accepting status acknowledgements. Reconnect to continue.")
            return
        }
        pendingSendBytes += bytes.count
        lastSent = Self.now
        let count = bytes.count
        connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
            guard let self, self.generation == token else { return }
            self.pendingSendBytes -= count
            if let error { self.transportInterrupted("The printer connection stopped responding.", error: error) }
        })
    }

    private func startTimer(generation token: UInt64) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == token else { return }
            let now = Self.now
            // No PUBACK in 10 s: report it and forget it. Never re-sent.
            for (id, entry) in self.unacknowledged where now - entry.sentAt >= 10 {
                self.unacknowledged.removeValue(forKey: id)
                self.callback?(.delivery(sequence: entry.sequence, acknowledged: false))
            }
            if let failure = self.attemptDeadline?.failure(at: now,
                localNetworkDenied: self.connection?.currentPath?.unsatisfiedReason == .localNetworkDenied) {
                if self.attemptDeadline?.stage == .connection {
                    self.transportInterrupted(failure)
                } else {
                    self.fail(failure)
                }
            } else if let deadline = self.pingDeadline, now >= deadline {
                self.transportInterrupted("The printer stopped responding.")
            } else if self.session?.phase == .subscribed, self.pingDeadline == nil, now - self.lastSent >= 20 {
                self.pingDeadline = now + 10
                self.send(StudioMQTTCodec.ping, generation: token)
            }
        }
        self.timer = timer
        timer.resume()
    }

    private func transportInterrupted(_ message: String, error: NWError? = nil) {
        let failure = StudioLANFailureClassifier.event(error: error,
            localNetworkDenied: connection?.currentPath?.unsatisfiedReason == .localNetworkDenied,
            message: message,
            localBeforeAuthentication: !usesRemoteAccess && attemptDeadline?.stage == .connection && connectPacket != nil,
            certificateRejected: trustVerdict?.rejected ?? true)
        endAttempt(with: failure)
    }

    private func fail(_ message: String) {
        endAttempt(with: .failed(message))
    }

    private func endAttempt(with failure: StudioLANEvent) {
        let event = callback
        close(notify: false)
        event?(failure)
    }

    private func close(notify: Bool) {
        let event = callback
        // Clean session: what the broker hadn't acknowledged is forgotten, never replayed.
        for entry in unacknowledged.values { event?(.delivery(sequence: entry.sequence, acknowledged: false)) }
        unacknowledged.removeAll()
        generation &+= 1
        chainLock.lock(); notificationGeneration = generation; chainLock.unlock()
        timer?.cancel(); timer = nil
        // Cancel promptly; no pending write may hold a disconnect open indefinitely.
        connection?.stateUpdateHandler = nil
        connection?.cancel(); connection = nil
        remoteBridge?.cancel(); remoteBridge = nil
        callback = nil; session = nil; connectPacket = nil
        codec = StudioMQTTCodec()
        attemptDeadline = nil; pingDeadline = nil
        deferredFullRequest?.cancel(); deferredFullRequest = nil; deferredFullRequestID = nil
        deferredRequestedAt = nil; statusBootstrap = nil
        sequence = 0; pendingSendBytes = 0
        if notify { event?(.disconnected) }
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    static func validate(host: String, serial: String, accessCode: String) throws {
        guard isLocalAddress(host) else { throw StudioLANValidationError.invalidHost }
        guard StudioMQTTCodec.validSerial(serial) else { throw StudioLANValidationError.invalidSerial }
        guard !accessCode.isEmpty, accessCode.utf8.count <= 128,
              !accessCode.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw StudioLANValidationError.invalidAccessCode
        }
    }

    static func isLocalAddress(_ host: String) -> Bool {
        if let address = IPv4Address(host) {
            let bytes = Array(address.rawValue)
            return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
                (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 169 && bytes[1] == 254)
        }
        if let address = IPv6Address(host) {
            let bytes = Array(address.rawValue)
            return bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
        }
        return false
    }

    private static func message(for error: Error) -> String {
        switch error {
        case StudioMQTTError.authenticationRejected(4), StudioMQTTError.authenticationRejected(5):
            return "The printer rejected the LAN access code. Check the code on the printer and reconnect."
        case StudioMQTTError.authenticationRejected:
            return "The printer rejected this monitoring session. Check LAN mode and firmware support."
        case StudioMQTTError.subscriptionRejected:
            return "The printer did not allow its status subscription. Check the serial number and LAN access."
        case StudioMQTTError.packetTooLarge:
            return "The printer sent more status data than this build supports. The connection was closed."
        case StudioMQTTError.truncatedPacket:
            return "The printer connection ended during a status message. Reconnect to try again."
        default:
            return "The printer sent an unsupported or invalid status message. The connection was closed."
        }
    }
}
