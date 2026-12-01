import CryptoKit
import Darwin
import Foundation
import Network
import os
import Security

/// Direct link v1 (docs/DIRECT_LINK_20261102.md). Away from home the relay
/// stays the meeting point and the fallback: the iPad and the paired Mac swap
/// addresses through one relay stream, then run one QUIC connection straight
/// between them. Each QUIC stream carries exactly what a relay stream carries
/// (the normalized CONNECT, then inner TLS), so the Mac gateway still does all
/// authentication and target checks. One link per pairing, shared by the
/// printer session, the controller client and the camera.
///
/// A ready link ends only for a real reason: the group's own failure (QUIC
/// keep-alive and idle timeout find a dead path; read from `state`, since a
/// ready group's failure comes without a callback), the local address it rides
/// disappearing (`StudioDirectPathWatch`), streams going unanswered on a link
/// the Mac already trusts (`StudioDirectStreamHealth`), or no proxy using it
/// for `idleTimeout`. Interface-list churn never ends it.
final class StudioDirectLink: @unchecked Sendable {
    static let signalingTarget = "direct.studio.invalid:1"
    static let alpn = "studio-direct-1"
    /// QUIC idle timeout; also how long the link outlives its last proxy.
    static let idleTimeout: TimeInterval = 30
    /// The longest a pairing stays relay-only before the next attempt.
    static let retryDelay: TimeInterval = 30
    /// After consecutive failed attempts: 5 s, then 15 s, then every 30 s, so
    /// one unlucky attempt (path still settling, a lost answer) costs seconds.
    /// A retry starts by itself while any proxy holds the link, so the camera
    /// finds the link ready the next time it opens a stream. Reset once a link
    /// carries the gateway's 200.
    static let retryDelays: [TimeInterval] = [5, 15, StudioDirectLink.retryDelay]
    static func retryInterval(afterFailures count: Int) -> TimeInterval {
        retryDelays[min(max(count, 1), retryDelays.count) - 1]
    }
    /// After a working (trusted) link is lost: a new network path tries again
    /// after 2 s (time for the new address to settle), a link whose streams
    /// went unanswered waits the longest delay, anything else the shortest.
    static func retryInterval(afterLoss reason: StudioDirectReason) -> TimeInterval {
        switch reason {
        case .pathChange: return 2
        case .streamFailures: return retryDelay
        default: return retryDelays[0]
        }
    }
    /// A link lost before it ever carried a 200 also counts as a failed
    /// attempt, so a link the Mac keeps refusing backs off like any failure.
    static func retryInterval(afterLoss reason: StudioDirectReason, trusted: Bool, failures: Int) -> TimeInterval {
        trusted ? retryInterval(afterLoss: reason) : max(retryInterval(afterLoss: reason), retryInterval(afterFailures: failures))
    }
    /// Posted (on any queue, no payload) when a pairing's link becomes ready or
    /// stops being ready. Read the new value with `isReady(username:)`.
    static let readinessDidChange = Notification.Name("org.polyform.studio.direct-link.readiness")
    private static let readyUsernames = OSAllocatedUnfairLock(initialState: Set<String>())
    /// Whether this pairing's shared link is ready, so new streams (the camera,
    /// the Mac's controller) ride it instead of the relay.
    static func isReady(username: String) -> Bool { readyUsernames.withLock { $0.contains(username) } }
    /// The Mac grants 16 bidirectional streams per connection. A 17th would wait
    /// for a slot, so the relay carries it instead.
    static let streamLimit = 16
    static let log = Logger(subsystem: "org.polyform.Studio", category: "remote-direct")

    enum State: Equatable { case idle, attempting, ready, failed(retryAfter: TimeInterval) }
    /// How an attempt reaches the relay: the owning proxy's loopback listener,
    /// with a credential only its internal signaling client knows.
    struct Signaler: Sendable { let port: NWEndpoint.Port; let authorization: String }

    /// `STUDIO_DIRECT_LINK=0` keeps every stream on the relay. Hosted unit tests
    /// and UI-test sessions never contact STUN servers or a Mac unless they set
    /// `STUDIO_DIRECT_LINK=1`.
    static let disabledKey = "StudioDirectLinkDisabled"
    static var isEnabled: Bool {
        // The owner's switch (Printer & connection › Advanced) wins on every install.
        if UserDefaults.standard.bool(forKey: disabledKey) { return false }
        let environment = ProcessInfo.processInfo.environment
        switch environment["STUDIO_DIRECT_LINK"] {
        case "0": return false
        case "1": return true
        default: return NSClassFromString("XCTestCase") == nil && environment["STUDIO_UI_TEST_SESSION"] == nil
        }
    }
    /// Diagnostics: refuse the relay fallback, so a working stream proves the direct path.
    static var isDirectOnly: Bool { ProcessInfo.processInfo.environment["STUDIO_DIRECT_LINK_ONLY"] == "1" }

    private static let registry = OSAllocatedUnfairLock(initialState: [String: StudioDirectLink]())

    private let waitEvidence = OSAllocatedUnfairLock(initialState: StudioDirectWaitEvidence())
    private let epochEvents: StudioDirectPathEvents
    private var epochEventsStarted = false
    private let offerSource: StudioDirectOfferSource?
    private let candidateOnLink: (@Sendable ([UInt8]) -> Bool)?
    private let currentLocalCandidates: @Sendable () -> [StudioDirectCandidate]
    private let waitEvidenceRouteID = UUID()
    private var readyAttemptID: UUID?
    private struct CapturedReceipt { let epoch: UUID; let attempt: UUID }
    private var streamEpochs: [UUID: CapturedReceipt] = [:]
    private var currentWaitEpoch: UUID { waitEvidence.withLock { $0.epoch } }
    private func startEpochMonitorIfEnabled() {
        guard mayConnect, !epochEventsStarted else { return }
        epochEventsStarted = true
        epochEvents.start(queue: queue) { [weak self] in
            guard let self else { return }
            self.waitEvidence.withLock { $0.networkChanged() }
            if !Self.isDirectOnly { self.flushWaiters() }
        }
    }

    /// A hold on the pairing's shared link, or nil when the direct link is off.
    /// Starts an attempt if none is running or due. A new route for the same
    /// pairing (a re-pairing) replaces the link and retires the old one.
    /// (`enabled` is for tests: a link still checks the switch before it
    /// starts or carries anything.)
    static func lease(for route: StudioRemoteAccess, signaler: Signaler, enabled: Bool = isEnabled,
                      epochEvents: StudioDirectPathEvents? = nil, offerSource: StudioDirectOfferSource? = nil,
                      candidateOnLink: (@Sendable ([UInt8]) -> Bool)? = nil,
                      currentLocalCandidates: (@Sendable () -> [StudioDirectCandidate])? = nil) -> Lease? {
        guard route.isValid, route.usesWebSocket, enabled else { return nil }
        let (link, replaced, cleared) = registry.withLock { (links) -> (StudioDirectLink, StudioDirectLink?, Bool) in
            if let existing = links[route.username], existing.route == route { return (existing, nil, false) }
            let replaced = links[route.username]
            let link = StudioDirectLink(route: route, epochEvents: epochEvents ?? StudioDirectNWPathEvents(),
                                        offerSource: offerSource, candidateOnLink: candidateOnLink,
                                        currentLocalCandidates: currentLocalCandidates ?? {
                                            let host = StudioDirectCandidate.hostCandidates(ipv4Port: 1, ipv6Port: 1)
                                            return host.ipv4 + host.ipv6
                                        }); links[route.username] = link
            // The new link is not ready yet, and the replaced one no longer speaks for the pairing.
            let cleared = replaced != nil && readyUsernames.withLock { $0.remove(route.username) != nil }
            return (link, replaced, cleared)
        }
        if let replaced { replaced.queue.async { replaced.retire() } }
        if cleared { NotificationCenter.default.post(name: readinessDidChange, object: nil) }
        return Lease(link: link, signaler: signaler)
    }

    /// The owner's switch (Printer & connection › Advanced) changed. Off: every
    /// link stops now (its attempt, its retry and its QUIC connection with every
    /// direct stream), so all streams take the relay. On: links that proxies
    /// still hold start an attempt.
    static func ownerSwitchDidChange() {
        let links = registry.withLock { Array($0.values) }
        for link in links { link.queue.async { link.applySwitch() } }
    }

    /// One proxy's hold. Ending it (or releasing it) never tears down a link
    /// other proxies use; the last one ending starts the idle countdown.
    final class Lease: @unchecked Sendable {
        let id = UUID()
        let link: StudioDirectLink
        private let signaler: Signaler
        fileprivate init(link: StudioDirectLink, signaler: Signaler) {
            self.link = link; self.signaler = signaler
            let id = self.id
            link.queue.async { link.attach(id, signaler: signaler) }
        }
        /// Calls `deliver` on `queue` with a tunnel for `local` on a direct stream
        /// when the link is ready (or becomes ready within a few seconds), else nil.
        func tunnel(for local: NWConnection, queue: DispatchQueue, deliver: @escaping @Sendable (StudioDirectTunnel?) -> Void) {
            let link = self.link, id = self.id, signaler = self.signaler
            let wait: TimeInterval = StudioDirectLink.isDirectOnly ? 14 : 3
            link.queue.async {
                link.request(from: id, signaler: signaler, wait: wait) { granted in
                    let tunnel = granted.map { granted in
                        StudioDirectTunnel(local: local, remote: granted.stream, queue: queue, released: { replied in
                            link.queue.async { link.released(granted.token, replied: replied) }
                        }, status: { ok in
                            link.queue.async { link.answered(granted.token, granted: ok) }
                        })
                    }
                    queue.async { deliver(tunnel) }
                }
            }
        }
        func end() { let link = self.link, id = self.id; link.queue.async { link.detach(id) } }
        deinit { let link = self.link, id = self.id; link.queue.async { link.detach(id) } }
    }

    /// Module-visible read-only executor for synchronized transport observations.
    /// Tests inspect the actual queue; this exposes no state or trust mutation.
    let queue = DispatchQueue(label: "org.polyform.studio.remote.direct")
    private let route: StudioRemoteAccess
    private(set) var state = State.idle {
        didSet { if state != oldValue { publishReadiness(); publishStatus() } }
    }
    /// Attempts that failed since a link last carried the gateway's 200 (sets the retry delay).
    private(set) var consecutiveFailures = 0
    /// Set once a re-pairing replaced this link (`lease`): it never starts or carries again.
    private(set) var retired = false
    /// The owner's switch is on and no re-pairing replaced this link.
    private var mayConnect: Bool { !retired && Self.isEnabled }
    private var users: [UUID: Signaler] = [:]
    private var attempt: Attempt?
    private var group: NWConnectionGroup?
    private var monitor: NWPathMonitor?
    private var liveness: DispatchSourceTimer?
    /// The ready link's family and the local addresses its attempt offered.
    private var linkPath: (family: StudioDirectCandidate.Family, offered: [StudioDirectCandidate])?
    private var pathWatch = StudioDirectPathWatch()
    private var pathCheck: DispatchWorkItem?
    /// Open direct streams (the trust check included), with the uptime each was granted.
    fileprivate var streams: [UUID: TimeInterval] = [:]
    private var health = StudioDirectStreamHealth()
    private var trustProbe: StudioDirectTrustProbe?
    private var waiters: [UUID: Waiter] = [:]
    private var teardown: DispatchWorkItem?
    private var retryTimer: DispatchWorkItem?
    // Connection details (counts, times and reason codes only).
    private var attempts = 0
    private var lastAttemptAt: Date?
    private var lastResult: StudioDirectLinkSnapshot.AttemptResult?
    private(set) var lastFailure: StudioDirectReason?
    private var lastHandshakeMs: Int?
    private var lastAttemptMs: Int?
    private var family: StudioDirectCandidate.Family?
    private var readySince: Date?
    private var retryAt: Date?
    private var published: StudioDirectLinkSnapshot?

    private struct Waiter { let deliver: (Granted?) -> Void; let timeout: DispatchWorkItem }
    fileprivate struct Granted { let stream: NWConnection; let token: UUID }

    private init(route: StudioRemoteAccess, epochEvents: StudioDirectPathEvents,
                 offerSource: StudioDirectOfferSource?, candidateOnLink: (@Sendable ([UInt8]) -> Bool)?,
                 currentLocalCandidates: @escaping @Sendable () -> [StudioDirectCandidate]) {
        self.route = route; self.epochEvents = epochEvents; self.offerSource = offerSource; self.candidateOnLink = candidateOnLink
        self.currentLocalCandidates = currentLocalCandidates
    }
    /// A replaced link is released once its last proxy lets go: nothing it
    /// opened outlives it, and a stream still waiting for it takes the relay.
    deinit {
        epochEvents.cancel()
        attempt?.cancel(); retryTimer?.cancel(); teardown?.cancel(); pathCheck?.cancel()
        trustProbe?.cancel(); liveness?.cancel()
        group?.stateUpdateHandler = nil; group?.cancel()
        monitor?.pathUpdateHandler = nil; monitor?.cancel()
        for waiter in waiters.values { waiter.timeout.cancel(); waiter.deliver(nil) }
    }
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: Users (all on `queue`)

    private func attach(_ id: UUID, signaler: Signaler) {
        users[id] = signaler
        startEpochMonitorIfEnabled()
        teardown?.cancel(); teardown = nil
        startIfDue(signaler, owner: id)
        publishStatus()
    }
    private func detach(_ id: UUID) {
        guard users.removeValue(forKey: id) != nil else { return }
        // The signaling client rides this proxy's listener; another proxy takes over.
        if let attempt, attempt.owner == id, attempt.dialer == nil {
            attempt.cancel(); self.attempt = nil
            if let next = users.first, mayConnect { begin(next.value, owner: next.key) } else { state = .idle; flushWaiters() }
        }
        guard users.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in self?.idleTeardown() }
        teardown = work
        queue.asyncAfter(deadline: .now() + Self.idleTimeout, execute: work)
        // Nothing retries without a proxy.
        publishStatus()
    }
    /// Ends the link now: its attempt, its retry and its QUIC connection (every
    /// direct stream with it), so new streams take the relay.
    private func stop() {
        retryTimer?.cancel(); retryTimer = nil
        attempt?.cancel(); attempt = nil
        if group != nil { Self.log.info("Direct link closed: switched off or replaced") }
        closeGroup()
        retryAt = nil
        state = .idle
        flushWaiters()
        publishStatus()
    }
    /// The owner's switch changed (`ownerSwitchDidChange`).
    private func applySwitch() {
        guard mayConnect else { stop(); return }
        if let user = users.first { startIfDue(user.value, owner: user.key); publishStatus() }
    }
    /// A re-pairing replaced this link (`lease`): it ends now and never starts
    /// again, so its proxies' streams take the relay until they are replaced too.
    private func retire() {
        retired = true
        stop()
    }
    private func idleTeardown() {
        guard users.isEmpty else { return }
        teardown = nil
        retryTimer?.cancel(); retryTimer = nil
        attempt?.cancel(); attempt = nil
        if group != nil { Self.log.info("Direct link closed after its last proxy ended") }
        closeGroup()
        if case .failed = state {} else { state = .idle }
        flushWaiters()
        publishStatus()
    }

    private func request(from id: UUID, signaler: Signaler, wait: TimeInterval, deliver: @escaping (Granted?) -> Void) {
        guard users[id] != nil, mayConnect else { deliver(nil); return }
        startIfDue(signaler, owner: id)
        switch state {
        case .ready: deliver(grant())
        case .attempting:
            let wait = pendingStreamWait(base: wait, directOnly: Self.isDirectOnly)
            guard wait > 0 else { deliver(nil); return }
            let key = UUID()
            let timeout = DispatchWorkItem { [weak self] in self?.waiters.removeValue(forKey: key)?.deliver(nil) }
            waiters[key] = Waiter(deliver: deliver, timeout: timeout)
            queue.asyncAfter(deadline: .now() + wait, execute: timeout)
        default: deliver(nil)
        }
    }
    var currentEpochGatewayProven: Bool { waitEvidence.withLock { $0.hasProof(route: waitEvidenceRouteID) } }
    /// Read-only policy seam, shared by request and controlled transport tests.
    func pendingStreamWait(base: TimeInterval = 3, directOnly: Bool = false) -> TimeInterval {
        guard case .attempting = state else { return 0 }
        let known = currentEpochGatewayProven
        return Self.streamWait(base, failures: consecutiveFailures, directOnly: directOnly, networkPreviouslyTrusted: known)
    }
    /// A stream ended. Only a link the Mac already trusts can be judged by its
    /// streams (`StudioDirectStreamHealth`); one whose streams then keep going
    /// unanswered (while QUIC keep-alives hold the connection up) is demoted,
    /// so new connections use the relay.
    fileprivate func released(_ token: UUID, replied: Bool) {
        guard let granted = streams.removeValue(forKey: token) else { return }
        streamEpochs.removeValue(forKey: token)
        publishStatus()
        if health.ended(replied: replied, age: Self.now - granted) { lost(.streamFailures) }
    }
    /// A stream's first 12 reply bytes arrived: `granted` for the gateway's 200.
    fileprivate func answered(_ token: UUID, granted: Bool) {
        guard case .ready = state, streams[token] != nil else { return }
        noteAnswer(granted: granted, capturedReceipt: streamEpochs[token])
    }
    private func noteAnswer(granted: Bool, capturedReceipt: CapturedReceipt?) {
        guard let capturedReceipt, capturedReceipt.attempt == readyAttemptID else { return }
        let wasTrusted = health.trusted
        health.answered(granted: granted)
        waitEvidence.withLock { $0.observedGatewayResponse(granted: granted, route: waitEvidenceRouteID,
                                                          capturedEpoch: capturedReceipt.epoch) }
        guard health.trusted, !wasTrusted else { return }
        consecutiveFailures = 0
        Self.log.info("Direct link trusted by the computer")
        publishStatus()
    }
    private func grant() -> Granted? {
        guard case .ready = state, let group, streams.count < Self.streamLimit, mayConnect else { return nil }
        guard let readyAttemptID else { return nil }
        let capturedEpoch = CapturedReceipt(epoch: currentWaitEpoch, attempt: readyAttemptID)
        guard let stream = group.extract(connectionTo: nil, using: nil) else {
            // A dead connection opens no stream; end it now instead of
            // leaving a ready-looking link that sends everything to the relay.
            if let reason = Self.lossReason(group.state) { lost(reason) }
            return nil
        }
        let token = UUID(); streams[token] = Self.now
        streamEpochs[token] = capturedEpoch
        publishStatus()
        return Granted(stream: stream, token: token)
    }
    /// How often a ready link reads its group's state (see `lossReason`).
    static let livenessInterval: TimeInterval = 2
    /// A ready group's own end. Network.framework moves `state` to `.failed`
    /// when the QUIC connection dies (idle timeout, the Mac closing it) but,
    /// verified on macOS 27 against the Mac server, never calls a ready
    /// multiplex group's `stateUpdateHandler`, so the link also reads `state`.
    static func lossReason(_ state: NWConnectionGroup.State) -> StudioDirectReason? {
        switch state {
        case .failed: return .quicFailed
        case .cancelled: return .quicClosed
        default: return nil  // .waiting recovers or ends in .failed (idle timeout).
        }
    }
    private func flushWaiters() {
        let pending = waiters.values; waiters.removeAll()
        for waiter in pending { waiter.timeout.cancel(); waiter.deliver(grant()) }
    }

    // MARK: Attempt (all on `queue`)

    private final class Attempt: @unchecked Sendable {
        let owner: UUID
        let id = UUID()
        var cancelOffer: (() -> Void)?
        var offerAccepted = false
        private(set) var cancelled = false
        let started = StudioDirectLink.now
        var probe: StudioDirectSTUNProbe?
        var signaling: StudioDirectSignaling?
        var dialer: StudioDirectDialer?
        init(owner: UUID) { self.owner = owner }
        func cancel() {
            guard !cancelled else { return }
            cancelled = true
            let cancelOffer = self.cancelOffer
            self.cancelOffer = nil
            cancelOffer?()
            probe?.cancel(); signaling?.cancel(); dialer?.cancel()
            probe = nil; signaling = nil; dialer = nil
        }
    }

    private func startIfDue(_ signaler: Signaler, owner: UUID) {
        guard mayConnect else { return }
        switch state {
        case .idle: begin(signaler, owner: owner)
        case .failed(let retryAfter):
            if Self.now >= retryAfter { begin(signaler, owner: owner) }
            // An idle teardown cancels the timer; a proxy coming back re-arms it.
            else if retryTimer == nil { scheduleRetry(after: retryAfter - Self.now) }
        default: break
        }
    }
    /// How long a new stream waits for an attempt in progress before it takes
    /// the relay: the full wait on a first attempt (it usually succeeds), none
    /// once attempts have failed. A retry then runs in the background and the
    /// next stream uses the link when it is ready, so a network that blocks
    /// the direct path never delays the camera or the controller.
    static func streamWait(_ base: TimeInterval, failures: Int, directOnly: Bool) -> TimeInterval {
        directOnly || failures == 0 ? base : 0
    }
    /// Production context: only this exact route's authenticated prior success
    /// in the current opaque network epoch may retain the legacy head start.
    static func streamWait(_ base: TimeInterval, failures: Int, directOnly: Bool,
                           networkPreviouslyTrusted: Bool) -> TimeInterval {
        guard directOnly || networkPreviouslyTrusted else { return 0 }
        return streamWait(base, failures: failures, directOnly: directOnly)
    }
    /// The scheduled retry: starts the next attempt through any current proxy,
    /// so the link comes back without waiting for a new stream to ask for it.
    private func scheduleRetry(after delay: TimeInterval) {
        retryTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.retryWhenDue() }
        retryTimer = work
        queue.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }
    private func retryWhenDue() {
        retryTimer = nil
        guard mayConnect, case .failed(let retryAfter) = state, let user = users.first else { publishStatus(); return }
        if Self.now >= retryAfter { begin(user.value, owner: user.key) } else { scheduleRetry(after: retryAfter - Self.now) }
    }

    /// One attempt: STUN, one signaling stream on the relay, then QUIC. A new
    /// attempt cancels the previous one outright (its signaling stream too);
    /// it never waits for it.
    private func begin(_ signaler: Signaler, owner: UUID) {
        attempt?.cancel()
        retryTimer?.cancel(); retryTimer = nil
        let attempt = Attempt(owner: owner)
        self.attempt = attempt
        // A cancelled attempt never shows an earlier attempt's result.
        attempts += 1; lastAttemptAt = Date(); retryAt = nil; lastResult = nil
        state = .attempting
        publishStatus()
        Self.log.info("Direct link attempt \(self.attempts, privacy: .public) started")
        guard let ports = StudioDirectLocalPorts.reserve() else { fail(attempt, .localPort); return }
        if let offerSource {
            let cancelOffer = offerSource.makeOffer(ports: ports, queue: queue) { [weak self] offer in
                guard let self, self.attempt === attempt else { return }
                self.acceptOffer(offer, ports: ports, attempt: attempt, signaler: signaler)
            }
            // A source may complete synchronously before returning cleanup.
            // If completion already failed/canceled this attempt, dispose of
            // the returned resource now rather than retaining it on a dead attempt.
            if self.attempt === attempt, !attempt.cancelled {
                attempt.cancelOffer = cancelOffer
            } else {
                cancelOffer()
            }
            return
        }
        let probe = StudioDirectSTUNProbe(port: ports.ipv4, queue: queue)
        attempt.probe = probe
        probe.run { [weak self] mapped in
            guard let self, self.attempt === attempt else { return }
            attempt.probe = nil
            let host = StudioDirectCandidate.hostCandidates(ipv4Port: ports.ipv4, ipv6Port: ports.ipv6)
            let candidates = StudioDirectCandidate.offer(publicIPv4: mapped, ipv6: host.ipv6, privateIPv4: host.ipv4)
            self.acceptOffer(StudioDirectOffer(candidates: candidates), ports: ports, attempt: attempt, signaler: signaler)
        }
    }
    private func acceptOffer(_ value: StudioDirectOffer?, ports: StudioDirectLocalPorts, attempt: Attempt, signaler: Signaler) {
        guard self.attempt === attempt, !attempt.cancelled, !attempt.offerAccepted else { return }
        attempt.offerAccepted = true
        guard let offer = value else { fail(attempt, .noCandidates); return }
        let signaling = StudioDirectSignaling(port: signaler.port, request: offer.request(authorization: signaler.authorization), queue: self.queue)
        attempt.signaling = signaling
        signaling.run { [weak self] response in
            guard let self, self.attempt === attempt else { return }
            attempt.signaling = nil
            guard let response else { self.fail(attempt, .signalNoResponse); return }
            guard let encoded = StudioDirectAnswer.header(inResponse: response) else { self.fail(attempt, .answerMissing); return }
            switch StudioDirectAnswer.validate(encoded, offer: offer.encoded, nonce: offer.nonce, secret: self.route.secret,
                                               now: Date().timeIntervalSince1970) {
            case .failure(let reason): self.fail(attempt, reason)
            case .success(let answer): self.dial(answer, offer: offer, ports: ports, attempt: attempt)
            }
        }
    }

    private func dial(_ answer: StudioDirectAnswer, offer: StudioDirectOffer, ports: StudioDirectLocalPorts, attempt: Attempt) {
        let order = StudioDirectCandidate.dialOrder(answer.candidates, offered: offer.candidates, isOnLink: candidateOnLink ?? StudioDirectCandidate.onLinkNow())
        let plan = StudioDirectCandidate.dialPlan(order, ports: ports)
        let local = order.filter { StudioDirectCandidate.isLocalScopeIPv4($0.address) }.count
        Self.log.info("Direct link answer: v4=\(answer.candidates.filter { $0.family == .v4 }.count, privacy: .public) v6=\(answer.candidates.filter { $0.family == .v6 }.count, privacy: .public); dialing v6=\(order.filter { $0.family == .v6 }.count, privacy: .public) v4=\(order.count - local - order.filter { $0.family == .v6 }.count, privacy: .public) lan=\(local, privacy: .public)")
        guard !plan.isEmpty else { fail(attempt, .noUsableCandidate); return }
        let started = Self.now
        let dialer = StudioDirectDialer(dials: plan, certificateSHA256: answer.certificateSHA256, queue: queue)
        attempt.dialer = dialer
        dialer.start { [weak self] outcome in
            guard let self, self.attempt === attempt else { if case .success(let won) = outcome { won.group.cancel() }; return }
            self.attempt = nil
            switch outcome {
            case .failure(let reason): self.fail(nil, reason)
            case .success(let won):
                self.ready(won.group, authenticatedAttempt: attempt.id, family: won.family, offered: offer.candidates,
                           handshakeMs: Int((Self.now - started) * 1000), attemptMs: Int((Self.now - attempt.started) * 1000))
            }
        }
    }

    private func ready(_ group: NWConnectionGroup, authenticatedAttempt: UUID, family: StudioDirectCandidate.Family, offered: [StudioDirectCandidate],
                       handshakeMs: Int, attemptMs: Int) {
        self.readyAttemptID = authenticatedAttempt
        self.group = group; streams.removeAll(); streamEpochs.removeAll(); health = StudioDirectStreamHealth()
        self.family = family; readySince = Date(); retryAt = nil
        lastHandshakeMs = handshakeMs; lastAttemptMs = attemptMs; lastResult = .connected
        linkPath = (family, offered); pathWatch = StudioDirectPathWatch()
        state = .ready
        // Keep-alive on the group's QUIC metadata does send PINGs (an idle link
        // outlives the 30 s idle timeout), though reading it back says .off.
        let metadata = group.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
        metadata?.keepAlive = .seconds(10)
        Self.log.info("Direct link ready: family=\(family.rawValue, privacy: .public) handshakeMs=\(handshakeMs, privacy: .public) attemptMs=\(attemptMs, privacy: .public) keepAlive=\(metadata != nil, privacy: .public)")
        group.stateUpdateHandler = { [weak self, weak group] state in
            guard let self, let group, group === self.group, let reason = Self.lossReason(state) else { return }
            self.lost(reason)
        }
        // The handler is not called for a ready group's failure; read the state too.
        let liveness = DispatchSource.makeTimerSource(queue: queue)
        liveness.schedule(deadline: .now() + Self.livenessInterval, repeating: Self.livenessInterval, leeway: .milliseconds(500))
        liveness.setEventHandler { [weak self] in
            guard let self, case .ready = self.state, let group = self.group, let reason = Self.lossReason(group.state) else { return }
            Self.log.error("Direct link group ended without a callback")
            self.lost(reason)
        }
        liveness.resume()
        self.liveness = liveness
        // Path updates only re-check that the link's own local address still
        // exists; a new interface order or a temporary address never ends it.
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] _ in
            guard let self, let monitor, monitor === self.monitor else { return }
            self.checkPath()
        }
        monitor.start(queue: queue)
        // The trust check goes first: the Mac lets one stream reach its gateway
        // until a 200, and closes a link that has none within 10 s.
        startTrustProbe()
        flushWaiters()
        publishStatus()
    }

    /// One CONNECT to the paired controller (the Mac's own service) on a new
    /// link, so the Mac trusts it even when every client is still on the relay.
    private func startTrustProbe() {
        guard let request = StudioWebSocketAdmission.controllerRequest(route: route), let group,
              streams.count < Self.streamLimit else { return }
        guard let readyAttemptID else { return }
        let capturedEpoch = CapturedReceipt(epoch: currentWaitEpoch, attempt: readyAttemptID)
        guard let stream = group.extract(connectionTo: nil, using: nil) else {
            if let reason = Self.lossReason(group.state) { lost(reason) }
            return
        }
        let token = UUID(); streams[token] = Self.now
        streamEpochs[token] = capturedEpoch
        let probe = StudioDirectTrustProbe(stream: stream, queue: queue)
        trustProbe = probe
        probe.run(request: request) { [weak self, weak probe] granted in
            guard let self, let probe, probe === self.trustProbe else { return }
            self.trustProbe = nil
            self.streams.removeValue(forKey: token)
            self.streamEpochs.removeValue(forKey: token)
            Self.log.info("Direct link trust check: \(granted.map { $0 ? "granted" : "refused" } ?? "no answer", privacy: .public)")
            if let granted, case .ready = self.state { self.noteAnswer(granted: granted, capturedReceipt: capturedEpoch) }
            self.publishStatus()
        }
    }

    private func checkPath() {
        guard case .ready = state, let linkPath else { return }
        let current = currentLocalCandidates()
        let remains = StudioDirectCandidate.localAddressRemains(family: linkPath.family, offered: linkPath.offered,
                                                                 current: current)
        switch pathWatch.observe(addressRemains: remains, now: Self.now) {
        case .keep:
            pathCheck?.cancel(); pathCheck = nil
        case .recheck(let after):
            guard pathCheck == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pathCheck = nil; self.checkPath()
            }
            pathCheck = work
            queue.asyncAfter(deadline: .now() + after, execute: work)
        case .drop:
            lost(.pathChange)
        }
    }

    private func lost(_ reason: StudioDirectReason) {
        guard case .ready = state else { return }
        let trusted = health.trusted
        if trusted { consecutiveFailures = 0 } else { consecutiveFailures += 1 }
        let delay = Self.retryInterval(afterLoss: reason, trusted: trusted, failures: consecutiveFailures)
        lastFailure = reason
        Self.log.error("Direct link lost: reason=\(reason.rawValue, privacy: .public) trusted=\(trusted, privacy: .public); next attempt after \(Int(delay), privacy: .public) s")
        closeGroup()
        enterFailed(after: delay)
    }
    private func fail(_ attempt: Attempt?, _ reason: StudioDirectReason) {
        if let attempt { guard self.attempt === attempt else { return }; attempt.cancel(); self.attempt = nil }
        consecutiveFailures += 1
        let delay = Self.retryInterval(afterFailures: consecutiveFailures)
        lastFailure = reason; lastResult = .failed
        Self.log.error("Direct link failed: reason=\(reason.rawValue, privacy: .public); relay only for \(Int(delay), privacy: .public) s")
        enterFailed(after: delay)
        flushWaiters()
    }
    private func enterFailed(after delay: TimeInterval) {
        retryAt = Date(timeIntervalSinceNow: delay)
        // Armed first, so the published status already shows the retry.
        scheduleRetry(after: delay)
        state = .failed(retryAfter: Self.now + delay)
    }
    /// Keeps `isReady(username:)` current and tells observers (the route the
    /// owner sees). No address, port or credential is part of it.
    private func publishReadiness() {
        let ready = state == .ready, username = route.username
        // Under the registry lock, so a link replaced meanwhile never changes it.
        let changed = Self.registry.withLock { links -> Bool in
            let current = links[username] === self
            return Self.readyUsernames.withLock { names in
                Self.updateReadiness(&names, username: username, ready: ready, current: current)
            }
        }
        if changed { NotificationCenter.default.post(name: Self.readinessDidChange, object: nil) }
    }
    /// Only the pairing's current link changes its readiness: a replaced link
    /// that is lost or retired never clears its successor's. True when changed.
    static func updateReadiness(_ names: inout Set<String>, username: String, ready: Bool, current: Bool) -> Bool {
        guard current else { return false }
        return ready ? names.insert(username).inserted : names.remove(username) != nil
    }
    /// Connection details' phase: a failed link is waiting only while a proxy
    /// holds it and its retry is armed; with neither, nothing retries.
    static func statusPhase(_ state: State, retrying: Bool) -> StudioDirectLinkSnapshot.Phase {
        switch state {
        case .idle: return .idle
        case .attempting: return .attempting
        case .ready: return .ready
        case .failed: return retrying ? .waiting : .idle
        }
    }
    /// Connection details: hands the current snapshot to the main actor
    /// (coalesced there to at most two updates a second).
    private func publishStatus() {
        // A replaced link no longer speaks for the pairing.
        guard Self.registry.withLock({ $0[route.username] === self }) else { return }
        var value = StudioDirectLinkSnapshot()
        value.phase = Self.statusPhase(state, retrying: !users.isEmpty && retryTimer != nil)
        switch value.phase {
        case .ready: value.family = family; value.readySince = readySince; value.trusted = health.trusted
        case .waiting: value.retryAt = retryAt
        case .idle, .attempting: break
        }
        value.attempts = attempts; value.lastAttemptAt = lastAttemptAt; value.lastResult = lastResult
        value.lastFailure = lastFailure; value.lastHandshakeMs = lastHandshakeMs; value.lastAttemptMs = lastAttemptMs
        value.openStreams = streams.count
        guard value != published else { return }
        published = value
        StudioDirectLinkStatus.coalescer.submit(value)
    }
    private func closeGroup() {
        trustProbe?.cancel(); trustProbe = nil
        liveness?.cancel(); liveness = nil
        group?.stateUpdateHandler = nil; group?.cancel(); group = nil
        monitor?.pathUpdateHandler = nil; monitor?.cancel(); monitor = nil
        pathCheck?.cancel(); pathCheck = nil; linkPath = nil
        readyAttemptID = nil
        streams.removeAll(); streamEpochs.removeAll()
        family = nil; readySince = nil
    }
}

/// Reason codes for diagnostics: never addresses, ports, offers or answers.
enum StudioDirectReason: String, Error, Sendable {
    case localPort = "local-port", noCandidates = "no-candidates", signalNoResponse = "signal-no-response"
    case answerMissing = "answer-missing", answerFormat = "answer-format", answerKeys = "answer-keys"
    case answerVersion = "answer-version", answerNonce = "answer-nonce", answerCertificate = "answer-certificate"
    case answerExpired = "answer-expired", answerCandidates = "answer-candidates", answerTag = "answer-tag"
    case noUsableCandidate = "no-usable-candidate", quicTimeout = "quic-timeout", quicTLS = "quic-tls"
    case quicFailed = "quic-failed", quicClosed = "quic-closed", pathChange = "path-change"
    case streamFailures = "stream-failures"
}

// MARK: - Wire formats (pure)

/// A numeric `a.b.c.d:port` or `[ipv6]:port` candidate; never a host name.
struct StudioDirectCandidate: Equatable, Hashable, Sendable {
    enum Family: String, Sendable { case v4, v6 }
    let address: [UInt8]
    let port: UInt16
    var family: Family { address.count == 4 ? .v4 : .v6 }

    init?(address: [UInt8], port: UInt16) {
        guard address.count == 4 || address.count == 16, port != 0 else { return nil }
        self.address = address; self.port = port
    }
    init?(_ text: String) {
        guard text.utf8.count <= 64, let colon = text.lastIndex(of: ":") else { return nil }
        let host = text[..<colon], digits = text[text.index(after: colon)...]
        guard (1...5).contains(digits.utf8.count), digits.first != "0",
              digits.utf8.allSatisfy({ (48...57).contains($0) }), let port = UInt16(digits) else { return nil }
        var bytes: [UInt8]
        if host.first == "[", host.last == "]", host.count > 2 {
            let inner = String(host.dropFirst().dropLast())
            guard inner.utf8.allSatisfy({ (48...58).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 46 }) else { return nil }
            var storage = in6_addr()
            guard inet_pton(AF_INET6, inner, &storage) == 1 else { return nil }
            bytes = withUnsafeBytes(of: &storage) { Array($0) }
        } else {
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4 else { return nil }
            bytes = []
            for part in parts {
                guard (1...3).contains(part.utf8.count), part.utf8.allSatisfy({ (48...57).contains($0) }),
                      part.count == 1 || part.first != "0", let value = UInt8(part) else { return nil }
                bytes.append(value)
            }
        }
        self.init(address: bytes, port: port)
    }

    var text: String {
        if family == .v4 { return address.map(String.init).joined(separator: ".") + ":\(port)" }
        var storage = in6_addr()
        withUnsafeMutableBytes(of: &storage) { $0.copyBytes(from: address) }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &storage, &buffer, socklen_t(buffer.count)) != nil else { return "[::]:\(port)" }
        return "[" + String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) + "]:\(port)"
    }
    var endpoint: NWEndpoint {
        let host: NWEndpoint.Host = family == .v4 ? .ipv4(IPv4Address(Data(address))!) : .ipv6(IPv6Address(Data(address))!)
        return .hostPort(host: host, port: NWEndpoint.Port(rawValue: port)!)
    }

    static func isPrivateIPv4(_ bytes: [UInt8]) -> Bool {
        bytes.count == 4 && (bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) || (bytes[0] == 192 && bytes[1] == 168))
    }
    /// Addresses that only mean something on their own network: RFC 1918,
    /// carrier-grade NAT 100.64/10, link-local 169.254/16 and loopback.
    static func isLocalScopeIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        return isPrivateIPv4(bytes) || (bytes[0] == 100 && (64...127).contains(bytes[1])) ||
            (bytes[0] == 169 && bytes[1] == 254) || bytes[0] == 127
    }
    /// Global unicast (2000::/3) only: never link-local fe80::/10, ULA fc00::/7,
    /// loopback, multicast or IPv4-mapped.
    static func isGlobalIPv6(_ bytes: [UInt8]) -> Bool { bytes.count == 16 && bytes[0] & 0xe0 == 0x20 }

    /// Offer order: public IPv4, global IPv6, private IPv4; at most eight.
    static func offer(publicIPv4: StudioDirectCandidate?, ipv6: [StudioDirectCandidate], privateIPv4: [StudioDirectCandidate]) -> [StudioDirectCandidate] {
        var result: [StudioDirectCandidate] = []
        for candidate in [publicIPv4].compactMap({ $0 }) + ipv6.prefix(5) + privateIPv4.prefix(2) where !result.contains(candidate) {
            result.append(candidate)
        }
        return Array(result.prefix(8))
    }
    /// Whether an IPv4 address is inside the subnet of a current interface
    /// (StudioRouteRace's check, read once per call of the returned closure).
    static func onLinkNow() -> ([UInt8]) -> Bool {
        { StudioRouteRace.isOnLink($0, subnets: StudioRouteRace.interfaceSubnets()) }
    }
    /// The Mac's candidates to dial, at most one of each kind: its global IPv6,
    /// its public IPv4, then its LAN-scope IPv4 (RFC 1918, CGNAT) only when that
    /// subnet is on one of our interfaces. Away from home a LAN address is
    /// someone else's network or nothing, and a third dial only adds a socket
    /// that can take another attempt's datagrams. Families we offered only: the
    /// Mac allowlists and punches toward offer addresses.
    static func dialOrder(_ answer: [StudioDirectCandidate], offered: [StudioDirectCandidate],
                          isOnLink: ([UInt8]) -> Bool = StudioDirectCandidate.onLinkNow()) -> [StudioDirectCandidate] {
        let families = Set(offered.map(\.family))
        let ipv6 = answer.first { $0.family == .v6 && families.contains(.v6) && isGlobalIPv6($0.address) }
        let ipv4 = answer.first { $0.family == .v4 && families.contains(.v4) && !isLocalScopeIPv4($0.address) }
        let lan = answer.first { $0.family == .v4 && families.contains(.v4) && isLocalScopeIPv4($0.address) && isOnLink($0.address) }
        return [ipv6, ipv4, lan].compactMap { $0 }
    }
    /// Each dial's local port: the public IPv4 keeps the STUN-mapped port (the
    /// Mac punches toward that mapping), IPv6 its own offered port, a LAN dial
    /// a third. No two dials ever share a port.
    static func dialPlan(_ order: [StudioDirectCandidate], ports: StudioDirectLocalPorts) -> [StudioDirectDial] {
        order.map { candidate in
            let port = candidate.family == .v6 ? ports.ipv6 : isLocalScopeIPv4(candidate.address) ? ports.lan : ports.ipv4
            return StudioDirectDial(candidate: candidate, localPort: port)
        }
    }
    /// Whether a local address the ready link may be riding still exists: IPv4
    /// by exact address, IPv6 by /64 (temporary addresses rotate inside it).
    /// nil when the attempt offered no such address, so there is nothing to
    /// compare and the link is kept.
    static func localAddressRemains(family: Family, offered: [StudioDirectCandidate], current: [StudioDirectCandidate]) -> Bool? {
        switch family {
        case .v4:
            let mine = Set(offered.filter { $0.family == .v4 && isPrivateIPv4($0.address) }.map(\.address))
            guard !mine.isEmpty else { return nil }
            return current.contains { $0.family == .v4 && mine.contains($0.address) }
        case .v6:
            let prefixes = Set(offered.filter { $0.family == .v6 }.map { Array($0.address.prefix(8)) })
            guard !prefixes.isEmpty else { return nil }
            return current.contains { $0.family == .v6 && prefixes.contains(Array($0.address.prefix(8))) }
        }
    }

    /// A free UDP port on both families (released here; later sockets bind it
    /// with local-endpoint reuse).
    static func reservePort() -> UInt16? {
        let descriptor = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var off: Int32 = 0
        _ = setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_addr = in6addr_any
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        let port = UInt16(bigEndian: address.sin6_port)
        return bound && port != 0 ? port : nil
    }

    /// Host candidates: private IPv4 interface addresses with `ipv4Port` and
    /// global IPv6 ones with `ipv6Port`, Wi-Fi/Ethernet first, then cellular.
    /// VPN, AWDL and hotspot interfaces are skipped.
    static func hostCandidates(ipv4Port: UInt16, ipv6Port: UInt16) -> (ipv6: [StudioDirectCandidate], ipv4: [StudioDirectCandidate]) {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return ([], []) }
        defer { freeifaddrs(head) }
        var found: [(rank: Int, candidate: StudioDirectCandidate)] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }).map(\.pointee) {
            let flags = Int32(truncatingIfNeeded: entry.ifa_flags)
            guard let address = entry.ifa_addr, flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let rank = interfaceRank(String(cString: entry.ifa_name)) else { continue }
            let bytes: [UInt8]
            let port: UInt16
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in withUnsafeBytes(of: pointer.pointee.sin_addr) { Array($0) } }
                guard isPrivateIPv4(bytes) else { continue }
                port = ipv4Port
            case AF_INET6:
                bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in withUnsafeBytes(of: pointer.pointee.sin6_addr) { Array($0) } }
                guard isGlobalIPv6(bytes) else { continue }
                port = ipv6Port
            default: continue
            }
            if let candidate = StudioDirectCandidate(address: bytes, port: port), !found.contains(where: { $0.candidate == candidate }) {
                found.append((rank, candidate))
            }
        }
        let ordered = found.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element.candidate)
        return (ordered.filter { $0.family == .v6 }, ordered.filter { $0.family == .v4 })
    }
    private static func interfaceRank(_ name: String) -> Int? {
        if name.hasPrefix("en") { return 0 }
        if name.hasPrefix("pdp_ip") { return 1 }
        if ["utun", "ipsec", "awdl", "llw", "ap", "bridge", "lo", "anpi", "gif", "stf"].contains(where: { name.hasPrefix($0) }) { return nil }
        return 2
    }
}

/// One QUIC dial: a Mac candidate and the local UDP port it leaves from.
struct StudioDirectDial: Equatable, Sendable {
    let candidate: StudioDirectCandidate
    let localPort: UInt16
}

/// One attempt's local UDP ports, all different, so one dial's socket can never
/// receive another dial's datagrams (a QUIC Retry included).
struct StudioDirectLocalPorts: Equatable, Sendable {
    /// STUN and the public IPv4 dial: the Mac punches toward this mapping.
    let ipv4: UInt16
    /// Offered with every IPv6 host candidate; the IPv6 dial leaves from it.
    let ipv6: UInt16
    /// A dial to the Mac's LAN address (only when its subnet is on-link).
    let lan: UInt16

    static func reserve(_ next: () -> UInt16? = StudioDirectCandidate.reservePort) -> Self? {
        var ports: [UInt16] = []
        for _ in 0..<8 where ports.count < 3 {
            if let port = next(), port != 0, !ports.contains(port) { ports.append(port) }
        }
        guard ports.count == 3 else { return nil }
        return Self(ipv4: ports[0], ipv6: ports[1], lan: ports[2])
    }
}
/// RFC 5389 Binding request and XOR-MAPPED-ADDRESS (IPv4 and IPv6).
enum StudioDirectSTUN {
    static let cookie: [UInt8] = [0x21, 0x12, 0xa4, 0x42]
    static func request(transactionID: [UInt8]) -> Data? {
        guard transactionID.count == 12 else { return nil }
        return Data([0x00, 0x01, 0x00, 0x00] + cookie + transactionID)
    }
    /// The mapped address of a Binding success response to `transactionID`.
    static func mappedAddress(in data: Data, transactionID: [UInt8]) -> StudioDirectCandidate? {
        let bytes = [UInt8](data)
        guard transactionID.count == 12, (20...1280).contains(bytes.count), bytes[0] == 0x01, bytes[1] == 0x01,
              Int(bytes[2]) << 8 | Int(bytes[3]) == bytes.count - 20, bytes.count % 4 == 0,
              Array(bytes[4..<8]) == cookie, Array(bytes[8..<20]) == transactionID else { return nil }
        var offset = 20
        while offset + 4 <= bytes.count {
            let type = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            let length = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            let start = offset + 4
            guard start + length <= bytes.count else { return nil }
            if type == 0x0020 { return xorAddress(Array(bytes[start..<(start + length)]), transactionID: transactionID) }
            offset = start + (length + 3) / 4 * 4
        }
        return nil
    }
    private static func xorAddress(_ value: [UInt8], transactionID: [UInt8]) -> StudioDirectCandidate? {
        guard value.count >= 4 else { return nil }
        let port = (UInt16(value[2]) << 8 | UInt16(value[3])) ^ 0x2112
        let key = cookie + transactionID
        switch (value[1], value.count) {
        case (0x01, 8): return StudioDirectCandidate(address: zip(value[4...], key).map { $0 ^ $1 }, port: port)
        case (0x02, 20): return StudioDirectCandidate(address: zip(value[4...], key).map { $0 ^ $1 }, port: port)
        default: return nil
        }
    }
}

enum StudioDirectBase64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    /// The base64url alphabet only, no padding, at most `limit` bytes.
    static func isWellFormed(_ text: String, limit: Int) -> Bool {
        (1...limit).contains(text.utf8.count) && text.utf8.count % 4 != 1 && text.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }
    static func decode(_ text: String, limit: Int = 8192) -> Data? {
        guard isWellFormed(text, limit: limit) else { return nil }
        let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: standard + String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4))
    }
}

enum StudioDirectHex {
    static func encode<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 { bytes.map { String(format: "%02x", $0) }.joined() }
    static func isLowercase(_ text: String, length: Int) -> Bool {
        text.utf8.count == length && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func decode(_ text: String) -> Data? {
        guard text.utf8.count % 2 == 0, isLowercase(text, length: text.utf8.count) else { return nil }
        let digits = Array(text.utf8).map { $0 <= 57 ? $0 - 48 : $0 - 87 }
        return Data(stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] })
    }
    static func random(bytes count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return encode((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

/// The iPad's offer: `{"v":1,"nonce":…,"candidates":[…]}`, sent base64url.
struct StudioDirectOffer: Equatable, Sendable {
    let nonce: String
    let candidates: [StudioDirectCandidate]
    let json: String
    /// Exactly as sent; the answer tag covers this string.
    let encoded: String

    init?(candidates: [StudioDirectCandidate], nonce: String = StudioDirectHex.random(bytes: 16)) {
        guard (1...8).contains(candidates.count), StudioDirectHex.isLowercase(nonce, length: 32) else { return nil }
        let list = candidates.map { "\"\($0.text)\"" }.joined(separator: ",")
        let json = "{\"v\":1,\"nonce\":\"\(nonce)\",\"candidates\":[\(list)]}"
        let encoded = StudioDirectBase64URL.encode(Data(json.utf8))
        guard "Studio-Direct-Offer: \(encoded)".utf8.count <= 2048 else { return nil }
        self.nonce = nonce; self.candidates = candidates; self.json = json; self.encoded = encoded
    }
    /// The signaling CONNECT sent to the proxy's own loopback listener.
    func request(authorization: String) -> Data {
        let target = StudioDirectLink.signalingTarget
        return Data("CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\nProxy-Authorization: \(authorization)\r\nStudio-Direct-Offer: \(encoded)\r\n\r\n".utf8)
    }
}

/// The Mac's tagged answer: its candidates and its pinned QUIC certificate.
struct StudioDirectAnswer: Equatable, Sendable {
    let candidates: [StudioDirectCandidate]
    let certificateSHA256: String
    static let keys: Set<String> = ["v", "nonce", "candidates", "certificate_sha256", "expires", "tag"]

    /// The `Studio-Direct-Answer` value of a `200` signaling reply header.
    static func header(inResponse response: Data) -> String? {
        guard response.count <= 8192, let text = String(data: response, encoding: .ascii), text.hasSuffix("\r\n\r\n") else { return nil }
        // Bytes, not Characters: "\r\n" is a single Swift Character.
        let lines = String(decoding: response.dropLast(4), as: UTF8.self).components(separatedBy: "\r\n")
        guard let status = lines.first, status.hasPrefix("HTTP/1.1 200 ") else { return nil }
        var value: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            guard line[..<colon].lowercased() == "studio-direct-answer" else { continue }
            guard value == nil else { return nil }
            value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let value, StudioDirectBase64URL.isWellFormed(value, limit: 4096) else { return nil }
        return value
    }

    static func tagKey(secret: String) -> SymmetricKey {
        SymmetricKey(data: SHA256.hash(data: Data("studio-direct-v1|\(secret)".utf8)))
    }
    static func tagMessage(offer: String, nonce: String, candidates: [String], certificateSHA256: String, expires: Int64) -> Data {
        Data(["studio-direct-v1", offer, nonce, candidates.joined(separator: ","), certificateSHA256, String(expires)].joined(separator: "\n").utf8)
    }
    static func tag(secret: String, offer: String, nonce: String, candidates: [String], certificateSHA256: String, expires: Int64) -> String {
        StudioDirectHex.encode(HMAC<SHA256>.authenticationCode(for: tagMessage(offer: offer, nonce: nonce, candidates: candidates,
            certificateSHA256: certificateSHA256, expires: expires), using: tagKey(secret: secret)))
    }

    /// Exact keys, v 1, our nonce, a pinned fingerprint, an unexpired window
    /// (expires ≥ now − 60 and ≤ now + 600), numeric candidates, then the tag in
    /// constant time over `offer` exactly as sent. The tag binds the certificate
    /// to the pairing secret, so a compromised relay cannot substitute another Mac.
    static func validate(_ encoded: String, offer: String, nonce expected: String, secret: String,
                         now: TimeInterval) -> Result<Self, StudioDirectReason> {
        guard let data = StudioDirectBase64URL.decode(encoded, limit: 4096),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failure(.answerFormat) }
        guard Set(object.keys) == keys else { return .failure(.answerKeys) }
        guard let version = integer(object["v"]), version == 1 else { return .failure(.answerVersion) }
        guard let nonce = object["nonce"] as? String, StudioDirectHex.isLowercase(expected, length: 32), nonce == expected else {
            return .failure(.answerNonce)
        }
        guard let certificate = object["certificate_sha256"] as? String,
              StudioDirectHex.isLowercase(certificate, length: 64) else { return .failure(.answerCertificate) }
        guard let expires = integer(object["expires"]), Double(expires) >= now - 60, Double(expires) <= now + 600 else {
            return .failure(.answerExpired)
        }
        guard let texts = object["candidates"] as? [String], (1...8).contains(texts.count) else { return .failure(.answerCandidates) }
        let candidates = texts.compactMap(StudioDirectCandidate.init)
        guard candidates.count == texts.count else { return .failure(.answerCandidates) }
        guard let tag = object["tag"] as? String, let code = StudioDirectHex.decode(tag), code.count == 32,
              HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: tagMessage(offer: offer, nonce: nonce,
                  candidates: texts, certificateSHA256: certificate, expires: expires), using: tagKey(secret: secret)) else {
            return .failure(.answerTag)
        }
        return .success(Self(candidates: candidates, certificateSHA256: certificate))
    }
    /// A JSON integer: not a boolean, not a fraction.
    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), !CFNumberIsFloatType(number as CFNumber) else { return nil }
        return number.int64Value
    }
}

// MARK: - Network pieces

/// STUN over IPv4 from the attempt's IPv4 port: the first answer within one second wins.
final class StudioDirectSTUNProbe: @unchecked Sendable {
    static let servers: [(host: String, port: UInt16)] = [("stun.l.google.com", 19302), ("stun.cloudflare.com", 3478)]
    private let port: UInt16
    private let queue: DispatchQueue
    private var connections: [NWConnection] = []
    private var timers: [DispatchWorkItem] = []
    private var completion: ((StudioDirectCandidate?) -> Void)?

    init(port: UInt16, queue: DispatchQueue) { self.port = port; self.queue = queue }

    func run(_ completion: @escaping (StudioDirectCandidate?) -> Void) {
        self.completion = completion
        guard let local = NWEndpoint.Port(rawValue: port) else { finish(nil); return }
        for server in Self.servers {
            let transaction = (0..<12).map { _ in UInt8.random(in: .min ... .max) }
            guard let request = StudioDirectSTUN.request(transactionID: transaction),
                  let remote = NWEndpoint.Port(rawValue: server.port) else { continue }
            let parameters = NWParameters.udp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.any), port: local)
            parameters.allowLocalEndpointReuse = true
            (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
            let connection = NWConnection(host: NWEndpoint.Host(server.host), port: remote, using: parameters)
            connections.append(connection)
            connection.start(queue: queue)
            connection.send(content: request, completion: .idempotent)
            receive(on: connection, transaction: transaction)
            // One retransmission covers a single lost datagram inside the budget.
            let retry = DispatchWorkItem { [weak connection] in connection?.send(content: request, completion: .idempotent) }
            timers.append(retry)
            queue.asyncAfter(deadline: .now() + .milliseconds(400), execute: retry)
        }
        let deadline = DispatchWorkItem { [weak self] in self?.finish(nil) }
        timers.append(deadline)
        queue.asyncAfter(deadline: .now() + 1, execute: deadline)
    }
    private func receive(on connection: NWConnection, transaction: [UInt8]) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, self.completion != nil else { return }
            if let data, let mapped = StudioDirectSTUN.mappedAddress(in: data, transactionID: transaction), mapped.family == .v4 {
                self.finish(mapped)
            } else if error == nil { self.receive(on: connection, transaction: transaction) }
        }
    }
    private func finish(_ mapped: StudioDirectCandidate?) {
        guard let completion else { return }
        cancel(); completion(mapped)
    }
    func cancel() {
        completion = nil
        timers.forEach { $0.cancel() }; timers.removeAll()
        connections.forEach { $0.cancel() }; connections.removeAll()
    }
}

/// The internal signaling client: one CONNECT to the proxy's own loopback
/// listener, which carries it over the WebSocket relay like any stream.
/// Returns the reply header, or nil (403/407/503, relay error, timeout).
final class StudioDirectSignaling: @unchecked Sendable {
    static let timeout: TimeInterval = 8
    private let connection: NWConnection
    private let request: Data
    private let queue: DispatchQueue
    private var buffer = Data()
    private var timer: DispatchWorkItem?
    private var completion: ((Data?) -> Void)?

    init(port: NWEndpoint.Port, request: Data, queue: DispatchQueue) {
        connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        self.request = request; self.queue = queue
    }
    func run(_ completion: @escaping (Data?) -> Void) {
        self.completion = completion
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.finish(nil) }
        }
        connection.start(queue: queue)
        connection.send(content: request, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.finish(nil) }
        })
        read()
        let timer = DispatchWorkItem { [weak self] in self?.finish(nil) }
        self.timer = timer
        queue.asyncAfter(deadline: .now() + Self.timeout, execute: timer)
    }
    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, eof, error in
            guard let self, self.completion != nil else { return }
            if let data { self.buffer.append(data) }
            if let end = self.buffer.range(of: Data("\r\n\r\n".utf8)), end.upperBound <= 8192 {
                self.finish(self.buffer.prefix(upTo: end.upperBound))
            } else if error != nil || eof || self.buffer.count >= 8192 || data?.isEmpty != false {
                self.finish(nil)
            } else { self.read() }
        }
    }
    private func finish(_ header: Data?) {
        guard let completion else { return }
        cancel(); completion(header.map { Data($0) })
    }
    func cancel() {
        completion = nil
        timer?.cancel(); timer = nil
        connection.stateUpdateHandler = nil; connection.cancel()
        buffer.removeAll()
    }
}

/// QUIC to the Mac's candidates, happy-eyeballs style: IPv6 first, each next
/// dial 250 ms later, each from its own local port (`StudioDirectDial`). The
/// first `.ready` wins and the rest are cancelled; every dial keeps going until
/// then, until all have failed, or until the window ends.
final class StudioDirectDialer: @unchecked Sendable {
    struct Won { let group: NWConnectionGroup; let family: StudioDirectCandidate.Family }
    static let stagger: TimeInterval = 0.25
    /// A QUIC Retry costs one more round trip and cellular loses packets: in
    /// the field 5 s ended attempts that were still completing.
    static let timeout: TimeInterval = 10
    private let dials: [StudioDirectDial]
    private let certificateSHA256: String
    private let queue: DispatchQueue
    private var groups: [NWConnectionGroup] = []
    private var timers: [DispatchWorkItem] = []
    private var failures = 0
    private var sawTLSFailure = false
    /// Each dial's last state, for the log only (families and states, no addresses).
    private var progress: [String]
    private var completion: ((Result<Won, StudioDirectReason>) -> Void)?

    init(dials: [StudioDirectDial], certificateSHA256: String, queue: DispatchQueue) {
        self.dials = dials; self.certificateSHA256 = certificateSHA256; self.queue = queue
        progress = dials.map { _ in "pending" }
    }

    /// ALPN `studio-direct-1`, 30 s idle timeout, and only the answer's leaf
    /// certificate (by SHA-256 of its DER); no system trust.
    static func parameters(family: StudioDirectCandidate.Family, localPort: UInt16, certificateSHA256: String,
                           queue: DispatchQueue, rejectedLeaf: @escaping @Sendable () -> Void) -> NWParameters? {
        guard let port = NWEndpoint.Port(rawValue: localPort) else { return nil }
        let quic = NWProtocolQUIC.Options(alpn: [StudioDirectLink.alpn])
        quic.idleTimeout = Int(StudioDirectLink.idleTimeout * 1000)
        sec_protocol_options_set_verify_block(quic.securityProtocolOptions, { _, trust, complete in
            let matched = leafMatches(sec_trust_copy_ref(trust).takeRetainedValue(), certificateSHA256: certificateSHA256)
            if !matched { rejectedLeaf() }
            complete(matched)
        }, queue)
        let parameters = NWParameters(quic: quic)
        parameters.requiredLocalEndpoint = .hostPort(host: family == .v6 ? .ipv6(.any) : .ipv4(.any), port: port)
        parameters.allowLocalEndpointReuse = true
        return parameters
    }
    static func leafMatches(_ trust: SecTrust, certificateSHA256: String) -> Bool {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return false }
        return StudioDirectHex.encode(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)) == certificateSHA256
    }

    func start(_ completion: @escaping (Result<Won, StudioDirectReason>) -> Void) {
        self.completion = completion
        for (index, dial) in dials.enumerated() {
            let launch = DispatchWorkItem { [weak self] in self?.launch(dial, index: index) }
            timers.append(launch)
            queue.asyncAfter(deadline: .now() + Self.stagger * Double(index), execute: launch)
        }
        let deadline = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.finish(.failure(self.sawTLSFailure ? .quicTLS : .quicTimeout))
        }
        timers.append(deadline)
        queue.asyncAfter(deadline: .now() + Self.timeout, execute: deadline)
    }
    private func launch(_ dial: StudioDirectDial, index: Int) {
        guard completion != nil, let parameters = Self.parameters(family: dial.candidate.family, localPort: dial.localPort,
                                                                  certificateSHA256: certificateSHA256, queue: queue,
                                                                  rejectedLeaf: { [weak self] in
            guard let self, self.completion != nil else { return }
            self.sawTLSFailure = true
        }) else { return }
        let group = NWConnectionGroup(with: NWMultiplexGroup(to: dial.candidate.endpoint), using: parameters)
        groups.append(group)
        progress[index] = "setup"
        group.stateUpdateHandler = { [weak self, weak group] state in
            guard let self, let group, self.completion != nil else { return }
            self.progress[index] = Self.word(state)
            switch state {
            case .ready: self.finish(.success(Won(group: group, family: dial.candidate.family)))
            case .failed(let error):
                if case .tls = error { self.sawTLSFailure = true }
                self.failures += 1
                if self.failures == self.dials.count { self.finish(.failure(self.sawTLSFailure ? .quicTLS : .quicFailed)) }
            default: break  // Includes a transient .waiting just before .ready.
            }
        }
        // Network.framework never starts a multiplex group without these
        // (verified against the Mac server); the Mac opens no streams of its
        // own, so anything inbound is refused.
        group.newConnectionHandler = { $0.cancel() }
        group.setReceiveHandler { _, _, _ in }
        group.start(queue: queue)
    }
    private static func word(_ state: NWConnectionGroup.State) -> String {
        switch state {
        case .setup: return "setup"
        case .waiting: return "waiting"
        case .ready: return "ready"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        @unknown default: return "other"
        }
    }
    /// "v6=waiting v4=failed lan=pending": how far each dial got.
    private var summary: String {
        zip(dials, progress).map { dial, state in
            let kind = dial.candidate.family == .v6 ? "v6" : StudioDirectCandidate.isLocalScopeIPv4(dial.candidate.address) ? "lan" : "v4"
            return "\(kind)=\(state)"
        }.joined(separator: " ")
    }
    private func finish(_ outcome: Result<Won, StudioDirectReason>) {
        guard let completion else { return }
        self.completion = nil
        if case .failure(let reason) = outcome {
            StudioDirectLink.log.error("Direct link dial ended: reason=\(reason.rawValue, privacy: .public) \(self.summary, privacy: .public)")
        }
        let winner = try? outcome.get().group
        stop(keeping: winner)
        completion(outcome)
    }
    func cancel() { completion = nil; stop(keeping: nil) }
    private func stop(keeping winner: NWConnectionGroup?) {
        timers.forEach { $0.cancel() }; timers.removeAll()
        for group in groups where group !== winner { group.stateUpdateHandler = nil; group.cancel() }
        groups.removeAll()
    }
}

/// The gateway's status prefix: the same 12 bytes the Mac inspects to trust a link.
enum StudioDirectStatusLine {
    static let granted = Data("HTTP/1.1 200".utf8)
    /// true for the gateway's 200, false for any other status, nil until 12 bytes arrived.
    static func isGranted(_ prefix: Data) -> Bool? {
        guard prefix.count >= granted.count else { return nil }
        return prefix.prefix(granted.count) == granted
    }
}

/// A new link's trust check: the Mac lets one stream reach its gateway until
/// one gets a 200, and closes a link without one within 10 s. This sends the
/// normalized CONNECT to the paired controller (the Mac's own service), reads
/// the status line and closes the stream; no inner bytes are ever sent.
final class StudioDirectTrustProbe: @unchecked Sendable {
    static let timeout: TimeInterval = 10
    private let stream: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private var timer: DispatchWorkItem?
    private var completion: ((Bool?) -> Void)?

    init(stream: NWConnection, queue: DispatchQueue) { self.stream = stream; self.queue = queue }

    /// `completion` gets true for a 200, false for another status, nil for no answer.
    func run(request: Data, _ completion: @escaping (Bool?) -> Void) {
        self.completion = completion
        stream.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish(nil)
            default: break
            }
        }
        stream.start(queue: queue)
        stream.send(content: request, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.finish(nil) }
        })
        read()
        let timer = DispatchWorkItem { [weak self] in self?.finish(nil) }
        self.timer = timer
        queue.asyncAfter(deadline: .now() + Self.timeout, execute: timer)
    }
    private func read() {
        stream.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self] data, _, eof, error in
            guard let self, self.completion != nil else { return }
            if let data { self.buffer.append(data) }
            if let granted = StudioDirectStatusLine.isGranted(self.buffer) { self.finish(granted) }
            else if error != nil || eof || data?.isEmpty != false { self.finish(nil) }
            else { self.read() }
        }
    }
    private func finish(_ granted: Bool?) {
        guard let completion else { return }
        cancel(); completion(granted)
    }
    func cancel() {
        completion = nil
        timer?.cancel(); timer = nil
        stream.stateUpdateHandler = nil; stream.cancel()
        buffer.removeAll()
    }
}

/// One admitted local CONNECT on one QUIC stream: the same normalized request
/// the relay would send (plus any bytes the client already sent), then bytes
/// both ways, each read waiting for the previous write. EOF one way is passed
/// on and the other way may finish for up to `linger`; errors close both.
final class StudioDirectTunnel: @unchecked Sendable {
    static let linger: TimeInterval = 10
    private let local: NWConnection
    private let remote: NWConnection
    private let queue: DispatchQueue
    private var released: ((Bool) -> Void)?
    private var status: ((Bool) -> Void)?
    private var finished: (() -> Void)?
    /// Runs once on `queue` when the Mac's first byte arrives (its CONNECT reply).
    var onFirstReply: (() -> Void)?
    private var replied = false
    private var statusPrefix = Data()
    private var localDone = false, remoteDone = false, closed = false
    private var lingerTimer: DispatchWorkItem?

    /// `released` runs once when the tunnel closes (whether any reply byte
    /// arrived); `status` once when the reply's 12-byte status prefix is in
    /// (true for the gateway's 200).
    init(local: NWConnection, remote: NWConnection, queue: DispatchQueue, released: @escaping (_ replied: Bool) -> Void,
         status: @escaping (_ granted: Bool) -> Void = { _ in }) {
        self.local = local; self.remote = remote; self.queue = queue; self.released = released; self.status = status
    }
    /// Runs on `queue`; `finished` runs once when both sides are closed.
    func start(request: Data, pending: Data, finished: @escaping () -> Void) {
        guard !closed else { finished(); return }
        self.finished = finished
        remote.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        remote.start(queue: queue)
        remote.send(content: request + pending, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil { self.close() } else { self.pump(from: self.local, to: self.remote, isLocal: true) }
        })
        pump(from: remote, to: local, isLocal: false)
    }
    private func pump(from source: NWConnection, to destination: NWConnection, isLocal: Bool) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, eof, error in
            guard let self, !self.closed else { return }
            let bytes = data ?? Data()
            guard error == nil, !bytes.isEmpty || eof else { self.close(); return }
            if !isLocal, !bytes.isEmpty {
                if !self.replied {
                    self.replied = true
                    let first = self.onFirstReply; self.onFirstReply = nil; first?()
                }
                self.noteStatus(bytes)
            }
            destination.send(content: bytes.isEmpty ? nil : bytes, contentContext: eof ? .finalMessage : .defaultMessage,
                             isComplete: true, completion: .contentProcessed { [weak self] error in
                guard let self, !self.closed else { return }
                if error != nil { self.close() }
                else if eof { self.ended(isLocal: isLocal) }
                else { self.pump(from: source, to: destination, isLocal: isLocal) }
            })
        }
    }
    private func noteStatus(_ bytes: Data) {
        guard status != nil else { return }
        statusPrefix.append(bytes.prefix(max(0, StudioDirectStatusLine.granted.count - statusPrefix.count)))
        guard let granted = StudioDirectStatusLine.isGranted(statusPrefix) else { return }
        let report = status; status = nil; statusPrefix.removeAll()
        report?(granted)
    }
    private func ended(isLocal: Bool) {
        if isLocal { localDone = true } else { remoteDone = true }
        if localDone && remoteDone { close(); return }
        guard lingerTimer == nil else { return }
        let timer = DispatchWorkItem { [weak self] in self?.close() }
        lingerTimer = timer
        queue.asyncAfter(deadline: .now() + Self.linger, execute: timer)
    }
    /// Idempotent; frees the link's stream slot and ends the owning proxy stream.
    func close() {
        guard !closed else { return }
        closed = true
        lingerTimer?.cancel(); lingerTimer = nil
        remote.stateUpdateHandler = nil; remote.cancel(); local.cancel()
        let released = self.released, finished = self.finished
        self.released = nil; self.finished = nil; self.status = nil; onFirstReply = nil
        released?(replied); finished?()
    }
}

// MARK: - Ready-link decisions (pure)

/// Whether a ready link still answers. Only a link the Mac already trusts (a
/// stream got the gateway's 200) is judged by its streams: until then the Mac
/// lets one stream reach the gateway and the rest wait, so silence proves
/// nothing. A stream counts as silent only when it got no byte for
/// `silentAfter` seconds; one its owner closed sooner counts for nothing, and
/// any reply clears the count.
struct StudioDirectStreamHealth: Equatable, Sendable {
    static let silentAfter: TimeInterval = 15
    static let limit = 3
    private(set) var trusted = false
    private(set) var silent = 0

    /// A stream's status line arrived (`granted` for the gateway's 200).
    mutating func answered(granted: Bool) {
        silent = 0
        if granted { trusted = true }
    }
    /// A stream ended after `age` seconds; true when the link should be demoted.
    mutating func ended(replied: Bool, age: TimeInterval) -> Bool {
        if replied { silent = 0; return false }
        guard trusted, age >= Self.silentAfter else { return false }
        silent += 1
        return silent >= Self.limit
    }
}

/// Ready-link path decisions. Interface-list churn (a new interface or order,
/// a rotated temporary IPv6 address, a short unsatisfied blip) never ends a
/// ready link: QUIC keep-alive, its idle timeout and the group's own failure
/// cover a dead path. Only the local address the link rides being gone for
/// `grace` seconds does, because the Mac allowlists by address and drops a
/// migrated path, so that link can never carry another byte.
struct StudioDirectPathWatch: Equatable, Sendable {
    enum Step: Equatable, Sendable { case keep, recheck(after: TimeInterval), drop }
    static let grace: TimeInterval = 3
    private(set) var missingSince: TimeInterval?

    /// `addressRemains` from `StudioDirectCandidate.localAddressRemains` (nil: unknown, kept).
    mutating func observe(addressRemains: Bool?, now: TimeInterval) -> Step {
        guard addressRemains == false else { missingSince = nil; return .keep }
        let since = missingSince ?? now
        missingSince = since
        let waited = now - since
        return waited >= Self.grace ? .drop : .recheck(after: Self.grace - waited)
    }
}

// MARK: - Connection details snapshot

/// What the shared direct link is doing, for Connection details. Counts, times
/// and reason codes only: never an address, port, offer or credential.
struct StudioDirectLinkSnapshot: Equatable, Sendable {
    enum Phase: String, Sendable { case idle, attempting, ready, waiting }
    enum AttemptResult: String, Sendable { case connected, failed }
    var phase = Phase.idle
    /// The ready link's family (nil unless ready).
    var family: StudioDirectCandidate.Family?
    /// Whether the ready link carried the gateway's 200 (the Mac trusts it).
    var trusted = false
    /// Attempts started since the app launched.
    var attempts = 0
    var lastAttemptAt: Date?
    /// How the last finished attempt ended (nil before one finished).
    var lastResult: AttemptResult?
    /// The last failed attempt's or lost link's reason.
    var lastFailure: StudioDirectReason?
    /// The last ready link's QUIC handshake, and its attempt start to ready.
    var lastHandshakeMs: Int?
    var lastAttemptMs: Int?
    var readySince: Date?
    var openStreams = 0
    /// When a waiting link tries again (by itself while a proxy holds it).
    var retryAt: Date?
}

/// Hands link snapshots to the main actor at most twice a second; the latest
/// one wins, so a burst of stream changes costs one SwiftUI update.
final class StudioDirectLinkStatusCoalescer: @unchecked Sendable {
    typealias Schedule = @Sendable (_ delay: TimeInterval, _ work: @escaping @MainActor @Sendable () -> Void) -> Void
    static let minimumInterval: TimeInterval = 0.5
    static let onMainQueue: Schedule = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay)) { MainActor.assumeIsolated { work() } }
    }
    private struct Pending: Sendable {
        var latest: StudioDirectLinkSnapshot?
        var scheduled = false
        var lastDelivery = -TimeInterval.infinity
    }
    private let pending = OSAllocatedUnfairLock(initialState: Pending())
    private let now: @Sendable () -> TimeInterval
    private let schedule: Schedule
    private let deliver: @MainActor @Sendable (StudioDirectLinkSnapshot) -> Void

    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         schedule: @escaping Schedule = StudioDirectLinkStatusCoalescer.onMainQueue,
         deliver: @escaping @MainActor @Sendable (StudioDirectLinkSnapshot) -> Void) {
        self.now = now; self.schedule = schedule; self.deliver = deliver
    }

    /// Any queue. At most one main-queue hop is pending at a time.
    func submit(_ snapshot: StudioDirectLinkSnapshot) {
        let time = now()
        let delay = pending.withLock { state -> TimeInterval? in
            state.latest = snapshot
            guard !state.scheduled else { return nil }
            state.scheduled = true
            return max(0, state.lastDelivery + Self.minimumInterval - time)
        }
        guard let delay else { return }
        schedule(delay) { [self] in self.flush() }
    }
    @MainActor private func flush() {
        let time = now()
        let snapshot = pending.withLock { state -> StudioDirectLinkSnapshot? in
            defer { state.latest = nil }
            state.scheduled = false; state.lastDelivery = time
            return state.latest
        }
        if let snapshot { deliver(snapshot) }
    }
}

/// The latest direct-link snapshot on the main actor, for Connection details.
@MainActor final class StudioDirectLinkStatus: ObservableObject {
    static let shared = StudioDirectLinkStatus()
    /// Links submit from their own queue; see `StudioDirectLinkStatusCoalescer`.
    nonisolated static let coalescer = StudioDirectLinkStatusCoalescer { StudioDirectLinkStatus.shared.apply($0) }
    @Published private(set) var snapshot: StudioDirectLinkSnapshot

    init(snapshot: StudioDirectLinkSnapshot = StudioDirectLinkSnapshot()) { self.snapshot = snapshot }
    func apply(_ snapshot: StudioDirectLinkSnapshot) {
        if self.snapshot != snapshot { self.snapshot = snapshot }
    }
}
