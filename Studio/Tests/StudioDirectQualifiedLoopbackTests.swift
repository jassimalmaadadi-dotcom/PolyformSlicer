import CryptoKit
import Foundation
import Network
import Security
import XCTest
@testable import Studio

/// AFTER-only real socket/QUIC fixture. No state/grant/stream-token injection.
/// Explicit STUDIO_DIRECT_LINK=1 is required; all discovered/dialed peers are lo0.
@MainActor final class StudioDirectQualifiedLoopbackTests: XCTestCase {
    private final class Paths: StudioDirectPathEvents, @unchecked Sendable {
        private let lock = NSLock()
        private var target: (DispatchQueue, @Sendable () -> Void)?
        func start(queue: DispatchQueue, onUpdate: @escaping @Sendable () -> Void) { lock.lock(); target = (queue, onUpdate); lock.unlock() }
        func cancel() { lock.lock(); target = nil; lock.unlock() }
        func emit() { lock.lock(); let value = target; lock.unlock(); if let value { value.0.async(execute: value.1) } }
    }
    private final class Offers: StudioDirectOfferSource, @unchecked Sendable {
        private let lock = NSLock()
        private var pending: (DispatchQueue, @Sendable (StudioDirectOffer?) -> Void, StudioDirectLocalPorts)?
        func makeOffer(ports: StudioDirectLocalPorts, queue: DispatchQueue, completion: @escaping @Sendable (StudioDirectOffer?) -> Void) -> () -> Void {
            lock.lock(); pending = (queue, completion, ports); lock.unlock()
            return { [weak self] in self?.clear() }
        }
        private func clear() { lock.lock(); pending = nil; lock.unlock() }
        func release(_ copies: Int = 1) {
            lock.lock(); let value = pending; pending = nil; lock.unlock()
            guard let value else { return }
            let candidate = StudioDirectCandidate(address: [127,0,0,1], port: value.2.lan)!
            value.0.async { for _ in 0..<copies { value.1(StudioDirectOffer(candidates: [candidate])) } }
        }
    }
    private final class Peer: @unchecked Sendable {
        let queue = DispatchQueue(label: "test.direct.qualified.peer")
        let secret: String, pin: String, username: String
        var listener: NWListener?, signaler: NWListener?
        var groups: [NWConnectionGroup] = [], streams: [NWConnection] = [], quicStreams: [NWConnection] = []
        var gatewayReplies = 0, invalidRequests = 0, consumedReplies = 0, signalingRequests = 0
        var holdReply = false
        var held: [NWConnection] = []
        var advertisedPin: String
        let identity: SecIdentity
        init(identity: SecIdentity, secret: String, pin: String, username: String) { self.identity = identity; self.secret = secret; self.pin = pin; self.username = username; advertisedPin = pin }
        func start(ready: @escaping @Sendable () -> Void) throws {
            let quic = NWProtocolQUIC.Options(alpn: [StudioDirectLink.alpn])
            guard let local = sec_identity_create(identity) else { throw NSError(domain: "SyntheticIdentity", code: 1) }
            sec_protocol_options_set_local_identity(quic.securityProtocolOptions, local)
            let params = NWParameters(quic: quic)
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: params, on: .any); self.listener = listener
            listener.newConnectionGroupHandler = { [weak self] group in
                guard let self else { group.cancel(); return }
                self.groups.append(group)
                group.newConnectionHandler = { [weak self] stream in
                    guard let self else { stream.cancel(); return }
                    self.quicStreams.append(stream); stream.start(queue: self.queue); self.read(stream, buffer: Data(), signaling: false)
                }
                group.setReceiveHandler { _,_,_ in }
                group.start(queue: self.queue)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    do { try self.startSignaler(ready: ready) } catch { self.invalidRequests += 1; print("Synthetic signaler construction failed: \(error)") }
                case .failed(let error): print("Synthetic QUIC listener failed: \(error)")
                case .waiting(let error): print("Synthetic QUIC listener waiting: \(error)")
                default: break
                }
            }
            listener.start(queue: queue)
        }
        private func startSignaler(ready: @escaping @Sendable () -> Void) throws {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: params, on: .any); signaler = listener
            listener.newConnectionHandler = { [weak self] stream in
                guard let self else { stream.cancel(); return }
                self.streams.append(stream); stream.start(queue: self.queue); self.read(stream, buffer: Data(), signaling: true)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: ready()
                case .failed(let error): print("Synthetic TCP signaler failed: \(error)")
                case .waiting(let error): print("Synthetic TCP signaler waiting: \(error)")
                default: break
                }
            }
            listener.start(queue: queue)
        }
        private func read(_ stream: NWConnection, buffer: Data, signaling: Bool) {
            stream.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] bytes,_,eof,error in
                guard let self else { return }
                var data = buffer; if let bytes { data.append(bytes) }
                guard data.count <= 8192 else { self.invalidRequests += 1; stream.cancel(); return }
                if !data.suffix(4).elementsEqual([13,10,13,10]) {
                    if eof || error != nil { stream.cancel() } else { self.read(stream, buffer: data, signaling: signaling) }; return
                }
                let text = String(decoding: data, as: UTF8.self)
                if signaling { self.answer(stream, text: text) }
                else {
                    let auth = "Basic " + Data("\(self.username):\(self.secret)".utf8).base64EncodedString()
                    let expected = "CONNECT 192.168.1.10:9443 HTTP/1.1\r\nHost: 192.168.1.10:9443\r\nProxy-Authorization: \(auth)\r\n\r\n"
                    guard text == expected else { self.invalidRequests += 1; stream.cancel(); return }
                    if self.holdReply { self.held.append(stream) } else { self.reply(stream) }
                }
            }
        }
        private func answer(_ stream: NWConnection, text: String) {
            signalingRequests += 1
            guard text.hasPrefix("CONNECT \(StudioDirectLink.signalingTarget) HTTP/1.1\r\n"),
                  text.contains("\r\nProxy-Authorization: Basic synthetic-only\r\n"),
                  let encoded = text.components(separatedBy: "\r\n").first(where: { $0.hasPrefix("Studio-Direct-Offer: ") }).map({ String($0.dropFirst("Studio-Direct-Offer: ".utf8.count)) }),
                  let data = StudioDirectBase64URL.decode(encoded, limit: 4096),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let nonce = object["nonce"] as? String,
                  let port = listener?.port else { invalidRequests += 1; stream.cancel(); return }
            let candidates = ["127.0.0.1:\(port.rawValue)"], expires = Int64(Date().timeIntervalSince1970) + 120
            let payload: [String: Any] = ["v":1,"nonce":nonce,"candidates":candidates,"certificate_sha256":advertisedPin,"expires":expires,
                "tag":StudioDirectAnswer.tag(secret: secret, offer: encoded, nonce: nonce, candidates: candidates, certificateSHA256: advertisedPin, expires: expires)]
            guard let body = try? JSONSerialization.data(withJSONObject: payload) else { stream.cancel(); return }
            let reply = "HTTP/1.1 200 Connection Established\r\nStudio-Direct-Answer: \(StudioDirectBase64URL.encode(body))\r\n\r\n"
            stream.send(content: Data(reply.utf8), completion: .idempotent)
        }
        private func reply(_ stream: NWConnection) {
            gatewayReplies += 1
            stream.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .idempotent)
            stream.receive(minimumIncompleteLength:1,maximumLength:1) { [weak self] _,_,eof,error in
                if eof || error != nil { self?.consumedReplies += 1 }
            }
        }
        func releaseReplies() { for stream in held { reply(stream) }; held.removeAll() }
        func closeGroups() { quicStreams.forEach { $0.cancel() }; quicStreams.removeAll(); groups.forEach { $0.cancel() }; groups.removeAll() }
        func stop() { queue.async { self.listener?.cancel(); self.signaler?.cancel(); self.groups.forEach { $0.cancel() }; self.quicStreams.forEach { $0.cancel() }; self.streams.forEach { $0.cancel() } } }
    }

    private func identity() throws -> (SecIdentity, String) {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["STUDIO_SYNTHETIC_QUIC_P12"])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        var imported: CFArray?
        XCTAssertEqual(SecPKCS12Import(bytes as CFData, [kSecImportExportPassphrase as String: "synthetic-fixture-only", kSecImportToMemoryOnly as String: true] as CFDictionary, &imported), errSecSuccess)
        let first = try XCTUnwrap((imported as? [[String: Any]])?.first)
        let item = try XCTUnwrap(first[kSecImportItemIdentity as String])
        let identity = item as! SecIdentity
        var cert: SecCertificate?; XCTAssertEqual(SecIdentityCopyCertificate(identity, &cert), errSecSuccess)
        let der = SecCertificateCopyData(try XCTUnwrap(cert)) as Data
        return (identity, StudioDirectHex.encode(SHA256.hash(data: der)))
    }
    private func route(secret: String, username: String) throws -> StudioRemoteAccess {
        try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: ["schema_version":2,"proxy_host":"synthetic.example.com","proxy_port":443,"username":username,"secret":secret,
            "controller_address":"https://192.168.1.10:9443","controller_certificate_sha256":String(repeating:"b",count:64),"printer_host":"192.168.1.11","printer_serial_sha256":String(repeating:"c",count:64)]))
    }
    private func barrier(_ queue: DispatchQueue) async { await withCheckedContinuation { c in queue.async { c.resume() } } }
    private func state(_ lease: StudioDirectLink.Lease) async -> StudioDirectLink.State { await withCheckedContinuation { c in lease.link.queue.async { c.resume(returning: lease.link.state) } } }
    private func proof(_ lease: StudioDirectLink.Lease) async -> Bool { await withCheckedContinuation { c in lease.link.queue.async { c.resume(returning: lease.link.currentEpochGatewayProven) } } }
    private func policy(_ lease: StudioDirectLink.Lease) async -> TimeInterval { await withCheckedContinuation { c in lease.link.queue.async { c.resume(returning: lease.link.pendingStreamWait()) } } }
    private func assertPolicy(_ lease: StudioDirectLink.Lease, _ expected: TimeInterval, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        let actual = await policy(lease); XCTAssertEqual(actual, expected, message, file: file, line: line)
    }
    private func peerCount(_ peer: Peer, held: Bool = false) async -> Int {
        await withCheckedContinuation { c in peer.queue.async { c.resume(returning: held ? peer.held.count : peer.gatewayReplies) } }
    }
    private func awaitConsumedReply(_ peer: Peer) async throws {
        let deadline = Date().addingTimeInterval(5)
        var count = 0
        repeat {
            count = await withCheckedContinuation { c in peer.queue.async { c.resume(returning:peer.consumedReplies) } }
            if count == 0 { try await Task.sleep(for:.milliseconds(20)) }
        } while count == 0 && Date() < deadline
        XCTAssertGreaterThan(count,0,"Real probe must consume/close the reply stream")
    }
    private func awaitState(_ lease: StudioDirectLink.Lease, _ predicate: (StudioDirectLink.State) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(StudioDirectDialer.timeout + 5)
        while !predicate(await state(lease)), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let finalState = await state(lease)
        XCTAssertTrue(predicate(finalState), "Final lease state: \(finalState)")
    }
    private func setup(badPin: Bool = false, holdReply: Bool = false) async throws -> (Peer, Paths, Offers, StudioDirectLink.Lease) {
        guard StudioDirectLink.isEnabled, !StudioDirectLink.isDirectOnly else {
            XCTFail("Run only this fixture with STUDIO_DIRECT_LINK=1; do not enable public discovery in unrelated selections")
            throw NSError(domain:"SyntheticDirectFixtureDisabled",code:1)
        }
        let (identity,pin) = try identity(), secret = String(repeating:"a",count:64)
        let username = UUID().uuidString.lowercased()
        let peer = Peer(identity: identity, secret: secret, pin: pin, username: username); peer.holdReply = holdReply
        if badPin { peer.advertisedPin = String(repeating:"0",count:64) }
        let ready = expectation(description:"loopback peers listening"); try peer.start { ready.fulfill() }
        await fulfillment(of:[ready],timeout:5)
        let paths = Paths(), offers = Offers()
        let lease = try XCTUnwrap(StudioDirectLink.lease(for: route(secret:secret, username:username),
            signaler:.init(port:try XCTUnwrap(peer.signaler?.port),authorization:"Basic synthetic-only"), enabled:true,
            epochEvents:paths, offerSource:offers, candidateOnLink: { $0 == [127,0,0,1] },
            currentLocalCandidates: { [StudioDirectCandidate(address:[127,0,0,1],port:1)!] }))
        await barrier(lease.link.queue)
        return (peer,paths,offers,lease)
    }
    func testActualLeaseUnknownThenPinnedReadyAndGatewayProof() async throws {
        let (peer,paths,offers,lease) = try await setup(); defer { lease.end(); peer.stop() }
        await assertPolicy(lease,0)
        let relay = expectation(description:"unproven actual request chooses relay")
        lease.tunnel(for:NWConnection(host:"127.0.0.1",port:9,using:.tcp),queue:.main) { tunnel in XCTAssertNil(tunnel); relay.fulfill() }
        await fulfillment(of:[relay],timeout:5)
        offers.release(); try await awaitState(lease) { $0 == .ready }
        // Wait for actual probe callback, not merely QUIC readiness.
        let deadline = Date().addingTimeInterval(5)
        while await peerCount(peer) == 0, Date() < deadline { try await Task.sleep(for:.milliseconds(20)) }
        let received = await peerCount(peer)
        XCTAssertGreaterThan(received,0)
        let proofDeadline = Date().addingTimeInterval(5)
        while !(await proof(lease)), Date() < proofDeadline { try await Task.sleep(for:.milliseconds(20)) }
        let proven = await proof(lease); XCTAssertTrue(proven, "Real authenticated probe completion must be ingested before positive assertion")
        let direct = expectation(description:"actual ready request grants direct tunnel")
        lease.tunnel(for:NWConnection(host:"127.0.0.1",port:9,using:.tcp),queue:.main) { tunnel in XCTAssertNotNil(tunnel); direct.fulfill() }
        await fulfillment(of:[direct],timeout:5)
        peer.queue.async { peer.closeGroups() }
        try await awaitState(lease) { $0 == .attempting }
        await assertPolicy(lease,3,"Only actual current pinned gateway200 qualifies prior-ready head start")
        let flushed = expectation(description:"path callback flushes actual pending request once")
        lease.tunnel(for:NWConnection(host:"127.0.0.1",port:9,using:.tcp),queue:.main) { tunnel in XCTAssertNil(tunnel); flushed.fulfill() }
        await barrier(lease.link.queue); paths.emit()
        await fulfillment(of:[flushed],timeout:5)
        await assertPolicy(lease,0)
    }
    func testWrongSignedCertificatePinNeverGrantsRealLease() async throws {
        let (peer,_,offers,lease) = try await setup(badPin:true); defer { lease.end(); peer.stop() }
        offers.release(); try await awaitState(lease) { if case .failed = $0 { return true }; return false }
        await assertPolicy(lease,0)
        let reason = await withCheckedContinuation { c in lease.link.queue.async { c.resume(returning:lease.link.lastFailure) } }
        XCTAssertEqual(reason,.quicTLS,"Failure must be actual certificate verification, not another discovery/signaling error")
        let relay = expectation(description:"bad pin actual request stays relay")
        lease.tunnel(for:NWConnection(host:"127.0.0.1",port:9,using:.tcp),queue:.main) { tunnel in XCTAssertNil(tunnel); relay.fulfill() }
        await fulfillment(of:[relay],timeout:5)
        let replies = await peerCount(peer)
        XCTAssertEqual(replies,0,"TLS verification rejects before gateway200")
    }
    func testLateRealProbeReplyAfterPathEpochCannotQualify() async throws {
        let (peer,paths,offers,lease) = try await setup(holdReply:true); defer { lease.end(); peer.stop() }
        offers.release(); try await awaitState(lease) { $0 == .ready }
        // Peer queue barrier alone cannot prove request arrival; wait on actual held request count.
        let deadline = Date().addingTimeInterval(5)
        while await peerCount(peer, held:true) == 0, Date() < deadline { try await Task.sleep(for:.milliseconds(20)) }
        let held = await peerCount(peer, held:true)
        XCTAssertGreaterThan(held,0)
        paths.emit(); await barrier(lease.link.queue)
        peer.queue.async { peer.releaseReplies() }; await barrier(peer.queue)
        try await awaitConsumedReply(peer)
        // The late200 may be delivered asynchronously; require no epoch proof
        // both before and after actual group retirement/retry below.
        await barrier(lease.link.queue)
        let beforeRetirement = await proof(lease); XCTAssertFalse(beforeRetirement)
        peer.queue.async { peer.closeGroups() }
        try await awaitState(lease) { $0 == .attempting }
        await assertPolicy(lease,0,"Old-epoch real200 cannot qualify a later request")
    }
    func testActualRegistryReplacementCannotBorrowOldAuthenticatedReply() async throws {
        let (peer,_,offers,old) = try await setup(holdReply:true)
        defer { old.end(); peer.stop() }
        offers.release(); try await awaitState(old) { $0 == .ready }
        let deadline = Date().addingTimeInterval(5)
        while await peerCount(peer, held:true) == 0, Date() < deadline { try await Task.sleep(for:.milliseconds(20)) }
        let held = await peerCount(peer,held:true); XCTAssertGreaterThan(held,0)
        let paths = Paths(), replacementOffers = Offers()
        let replacement = try XCTUnwrap(StudioDirectLink.lease(for:route(secret:String(repeating:"d",count:64),username:peer.username),
            signaler:.init(port:try XCTUnwrap(peer.signaler?.port),authorization:"Basic synthetic-only"), enabled:true,
            epochEvents:paths,offerSource:replacementOffers,candidateOnLink:{ $0 == [127,0,0,1] },
            currentLocalCandidates:{ [StudioDirectCandidate(address:[127,0,0,1],port:1)!] }))
        defer { replacement.end() }
        await barrier(old.link.queue); await barrier(replacement.link.queue)
        let retired = await withCheckedContinuation { c in old.link.queue.async { c.resume(returning:old.link.retired) } }
        XCTAssertTrue(retired)
        peer.queue.async { peer.releaseReplies() }; await barrier(peer.queue); await barrier(old.link.queue)
        let inherited = await proof(replacement); XCTAssertFalse(inherited)
        await assertPolicy(replacement,0)
        let relay = expectation(description:"replacement actual request uses relay")
        replacement.tunnel(for:NWConnection(host:"127.0.0.1",port:9,using:.tcp),queue:.main) { tunnel in XCTAssertNil(tunnel); relay.fulfill() }
        await fulfillment(of:[relay],timeout:5)
    }

    private final class CancellingOffers: StudioDirectOfferSource, @unchecked Sendable {
        var cancellationCalls = 0
        func makeOffer(ports: StudioDirectLocalPorts, queue: DispatchQueue,
                       completion: @escaping @Sendable (StudioDirectOffer?) -> Void) -> () -> Void {
            return { [self] in cancellationCalls += 1; completion(nil) }
        }
    }
    /// AFTER-only adversarial dependency coverage. No certificate or sockets
    /// beyond local port reservation: discovery remains pending until cancel.
    func testSynchronousOfferCancellationDoesNotReenterFailureOrCompleteTwice() async throws {
        guard StudioDirectLink.isEnabled else { XCTFail("Use isolated explicit direct-enabled fixture host"); throw NSError(domain:"FixtureDisabled",code:1) }
        let offers = CancellingOffers(), paths = Paths()
        let lease = try XCTUnwrap(StudioDirectLink.lease(for:route(secret:String(repeating:"a",count:64),username:UUID().uuidString.lowercased()),
            signaler:.init(port:1,authorization:"Basic synthetic-only"),enabled:true,epochEvents:paths,offerSource:offers,
            candidateOnLink:{ $0 == [127,0,0,1] },currentLocalCandidates:{ [StudioDirectCandidate(address:[127,0,0,1],port:1)!] }))
        await barrier(lease.link.queue)
        lease.end(); await barrier(lease.link.queue)
        let cancellations = await withCheckedContinuation { c in lease.link.queue.async { c.resume(returning:offers.cancellationCalls) } }
        let failure = await withCheckedContinuation { c in lease.link.queue.async { c.resume(returning:lease.link.lastFailure) } }
        XCTAssertEqual(cancellations,1)
        XCTAssertNil(failure,"Explicit cancellation must not manufacture noCandidates failure")
        let final = await state(lease); XCTAssertEqual(final,.idle)
        lease.end(); await barrier(lease.link.queue)
        let repeated = await withCheckedContinuation { c in lease.link.queue.async { c.resume(returning:offers.cancellationCalls) } }
        XCTAssertEqual(repeated,1)
    }
    func testDuplicateDiscoveryCompletionStartsOneRealPinnedHandshake() async throws {
        let (peer,_,offers,lease) = try await setup(); defer { lease.end(); peer.stop() }
        offers.release(2)
        try await awaitState(lease) { $0 == .ready }
        await barrier(peer.queue); await barrier(lease.link.queue)
        let count = await withCheckedContinuation { c in peer.queue.async { c.resume(returning:peer.signalingRequests) } }
        XCTAssertEqual(count,1,"Dependency duplicate must not open a second signaling/dial path")
        let invalid = await withCheckedContinuation { c in peer.queue.async { c.resume(returning:peer.invalidRequests) } }
        XCTAssertEqual(invalid,0)
    }

    func testPathEventDuringDiscoveryRequiresRealPostEventProbeReceipt() async throws {
        let (peer,paths,offers,lease) = try await setup(holdReply:true); defer { lease.end(); peer.stop() }
        paths.emit(); await barrier(lease.link.queue)
        await assertPolicy(lease,0)
        offers.release(); try await awaitState(lease) { $0 == .ready }
        let deadline = Date().addingTimeInterval(5)
        while await peerCount(peer,held:true) == 0, Date() < deadline { try await Task.sleep(for:.milliseconds(20)) }
        let held = await peerCount(peer,held:true); XCTAssertGreaterThan(held,0)
        let beforeReply = await proof(lease); XCTAssertFalse(beforeReply,"Post-event TLS ready alone is not gateway200 evidence")
        peer.queue.async { peer.releaseReplies() }
        try await awaitConsumedReply(peer)
        let proofDeadline = Date().addingTimeInterval(5)
        while !(await proof(lease)), Date() < proofDeadline { try await Task.sleep(for:.milliseconds(20)) }
        let afterReply = await proof(lease)
        XCTAssertTrue(afterReply,"Only a real authenticated post-event probe receipt can qualify this epoch")
    }

    private final class ImmediateNilOffers: StudioDirectOfferSource, @unchecked Sendable {
        var completionCalls = 0, cancellationCalls = 0
        func makeOffer(ports: StudioDirectLocalPorts, queue: DispatchQueue,
                       completion: @escaping @Sendable (StudioDirectOffer?) -> Void) -> () -> Void {
            completionCalls += 1
            completion(nil)
            return { [self] in cancellationCalls += 1 }
        }
    }
    func testSynchronousNilOfferDisposesReturnedCleanupOnceWithoutSecondFailure() async throws {
        guard StudioDirectLink.isEnabled else { XCTFail("Use isolated explicit direct-enabled fixture host"); throw NSError(domain:"FixtureDisabled",code:1) }
        let offers = ImmediateNilOffers(), paths = Paths()
        let lease = try XCTUnwrap(StudioDirectLink.lease(for:route(secret:String(repeating:"a",count:64),username:UUID().uuidString.lowercased()),
            signaler:.init(port:1,authorization:"Basic synthetic-only"),enabled:true,epochEvents:paths,offerSource:offers,
            candidateOnLink:{ $0 == [127,0,0,1] },currentLocalCandidates:{ [StudioDirectCandidate(address:[127,0,0,1],port:1)!] }))
        defer { lease.end() }
        await barrier(lease.link.queue)
        let counts = await withCheckedContinuation { c in lease.link.queue.async {
            c.resume(returning:(offers.completionCalls,offers.cancellationCalls,lease.link.consecutiveFailures,lease.link.lastFailure))
        } }
        XCTAssertEqual(counts.0,1,"One immediate discovery completion")
        XCTAssertEqual(counts.1,1,"Cleanup returned after retirement must be invoked exactly once")
        XCTAssertEqual(counts.2,1,"Synchronous nil completion must create exactly one failure")
        XCTAssertEqual(counts.3,.noCandidates)
        let final = await state(lease)
        guard case .failed = final else { return XCTFail("Immediate nil discovery must fail once, never fabricate ready") }
        lease.end(); await barrier(lease.link.queue)
        let afterEnd = await withCheckedContinuation { c in lease.link.queue.async { c.resume(returning:offers.cancellationCalls) } }
        XCTAssertEqual(afterEnd,1)
    }

}
