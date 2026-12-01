// The accelerated invitation and simulated registration-loss hooks are DEBUG-only.
#if DEBUG
import CryptoKit
import Foundation
import Network
import StudioPairingCrypto
import XCTest
@testable import StudioPrinterLinkCore

/// A minimal iPad side for loopback tests only (127.0.0.1, never advertised).
/// The real iPad client lives in the app; this one can also misbehave on purpose.
final class V3TestPeer: @unchecked Sendable {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "synthetic.pair3.client")
    init(port: UInt16) {
        connection = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp)
    }
    func open() async throws {
        final class Once: @unchecked Sendable {
            private let lock = NSLock(); private var done = false
            func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = Once()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.claim() { continuation.resume() }
                case .failed(let error), .waiting(let error): if once.claim() { continuation.resume(throwing: error) }
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }
    func send(_ body: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: StudioPairingV3.frame(body), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
    /// The next frame's body, or nil when the server closed.
    func receive(timeout: TimeInterval = 5) async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let lock = NSLock(); var done = false
            func finish(_ value: Data?) { lock.lock(); defer { lock.unlock() }; guard !done else { return }; done = true; continuation.resume(returning: value) }
            queue.asyncAfter(deadline: .now() + timeout) { finish(nil) }
            connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [connection] data, _, _, error in
                guard error == nil, let data, data.count == 4 else { finish(nil); return }
                let length = data.reduce(0) { ($0 << 8) | Int($1) }
                connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, _ in finish(body) }
            }
        }
    }
    func close() { connection.cancel() }
}

/// What a well-behaved iPad does, with knobs to break each step.
struct V3Script {
    var code: String? = nil
    var handoff: StudioPairingHandoffMessage? = nil
    var tamperAck = false
    var tamperWire = false
    var sendExtraBeforeSetup = false
    var skipReceipt = false
    var skipHandoff = false
}

final class V3Result: @unchecked Sendable {
    var offer: StudioPairingOffer?
    var working: [StudioPairingRecord.Stage] = []
    var setup: Data?
    var failed: StudioPairingRecord.Reason?
    var refusedAt: String?
}

func runV3Client(_ session: StudioPairingSession, _ script: V3Script) async -> V3Result {
    let result = V3Result()
    let peer = V3TestPeer(port: session.port); defer { peer.close() }
    do {
        try await peer.open()
        let id = session.sessionID
        let client = try StudioPakeClient(code: script.code ?? session.sixDigitCode, sessionID: id)
        defer { client.cancel() }
        let hello = try StudioPairingV3.packet("hello", id: id, values: ["A": client.hello.publicValue.base64EncodedString(), "cn": client.hello.nonce.base64EncodedString()])
        try await peer.send(hello)
        guard let challengeRaw = await peer.receive() else { result.refusedAt = "challenge"; return result }
        let challenge = try StudioPairingV3.parse(challengeRaw, type: "challenge", id: id, keys: ["salt", "B", "sn"])
        let proof = try client.proof(for: .init(salt: StudioPairingV3.base64(challenge["salt"], count: 16),
            publicValue: StudioPairingV3.base64(challenge["B"], count: 384), nonce: StudioPairingV3.base64(challenge["sn"], count: 32)))
        let proofRaw = try StudioPairingV3.packet("client-proof", id: id, values: ["proof": proof.base64EncodedString()])
        try await peer.send(proofRaw)
        guard let offerRaw = await peer.receive() else { result.refusedAt = "offer"; return result }
        let offerPacket = try StudioPairingV3.parse(offerRaw, type: "offer", id: id, keys: ["proof", "nonce", "ciphertext", "tag"])
        let sealed = StudioPakeSealed(proof: try StudioPairingV3.base64(offerPacket["proof"], count: 32), nonce: try StudioPairingV3.base64(offerPacket["nonce"], count: 12),
                                      ciphertext: try StudioPairingV3.base64(offerPacket["ciphertext"], maximum: 4096), tag: try StudioPairingV3.base64(offerPacket["tag"], count: 16))
        let offer = try StudioPairingOffer.decode(try client.open(sealed), sessionID: id)
        result.offer = offer
        if script.skipHandoff { _ = await peer.receive(timeout: 10); return result }
        var ack = try client.acknowledgement()
        if script.tamperAck { ack[0] ^= 1 }
        var wire = [hello, challengeRaw, proofRaw, offerRaw].map(StudioPairingV3.frame)
        if script.tamperWire { wire[1] = StudioPairingV3.frame(Data(String(decoding: challengeRaw, as: UTF8.self).replacingOccurrences(of: "\"v\":3", with: "\"v\":3 ").utf8)) }
        let keys = try StudioPairingV3.keys(replyKey: offer.replyKey, sessionID: id, wire: wire, offerProof: sealed.proof, offerTag: sealed.tag)
        let message = script.handoff ?? StudioPairingHandoffMessage(printer: nil, confirmsSwitch: false)
        let box = try StudioPairingV3.seal(message.encoded(sessionID: id), key: keys.iPadToMac, type: "handoff", sessionID: id, seq: 1)
        try await peer.send(StudioPairingV3.packet("handoff", id: id, values: ["ack": ack.base64EncodedString(), "box": box.base64EncodedString()]))
        if script.sendExtraBeforeSetup {
            try await peer.send(StudioPairingV3.packet("received", id: id, values: ["seq": 2, "box": box.base64EncodedString()]))
        }
        var expected: UInt64 = 1
        while let raw = await peer.receive(timeout: 10) {
            let object = try JSONSerialization.jsonObject(with: raw) as! [String: Any]
            let type = object["type"] as! String
            let packet = try StudioPairingV3.parse(raw, type: type, id: id, keys: ["seq", "box"])
            let seq = try StudioPairingV3.sequence(packet)
            guard seq == expected else { result.refusedAt = "sequence"; return result }
            expected += 1
            let plain = try StudioPairingV3.open(StudioPairingV3.base64(packet["box"]), key: keys.macToIPad, type: type, sessionID: id, seq: seq)
            switch type {
            case "working": result.working.append(try StudioPairingRecord.decodeWorking(plain))
            case "failed": result.failed = try StudioPairingRecord.decodeFailed(plain); return result
            case "setup":
                result.setup = plain
                if script.skipReceipt { _ = await peer.receive(timeout: 5); return result }
                let receipt = try StudioPairingV3.seal(StudioPairingRecord.received(), key: keys.iPadToMac, type: "received", sessionID: id, seq: 2)
                try await peer.send(StudioPairingV3.packet("received", id: id, values: ["seq": 2, "box": receipt.base64EncodedString()]))
                _ = await peer.receive(timeout: 2)
                return result
            default: result.refusedAt = "type"; return result
            }
        }
        result.refusedAt = result.refusedAt ?? "closed"
    } catch { result.refusedAt = result.refusedAt ?? "error" }
    return result
}

final class Outcomes: @unchecked Sendable {
    private let lock = NSLock(); private var values: [StudioPairingServerV3.Event] = []
    func add(_ event: StudioPairingServerV3.Event) { lock.lock(); values.append(event); lock.unlock() }
    var outcome: StudioPairingServerV3.Outcome? {
        lock.lock(); defer { lock.unlock() }
        for value in values { if case let .finished(outcome) = value { return outcome } }
        return nil
    }
    var claimed: Bool { lock.lock(); defer { lock.unlock() }; return values.contains { if case .claimed = $0 { return true }; return false } }
    func wait(seconds: Double = 10) async -> StudioPairingServerV3.Outcome? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if let outcome { return outcome }; try? await Task.sleep(nanoseconds: 20_000_000) }
        return outcome
    }
}

final class Handled: @unchecked Sendable {
    private let lock = NSLock()
    private var printers: [StudioPrinterHandoff?] = []
    private var switches: [Bool] = []
    func add(_ message: StudioPairingHandoffMessage) { lock.lock(); printers.append(message.printer); switches.append(message.confirmsSwitch); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return printers.count }
    var first: (name: String, host: String, serial: String, switched: Bool)? {
        lock.lock(); defer { lock.unlock() }
        guard let printer = printers.first.flatMap({ $0 }) else { return nil }
        return (printer.name, printer.host, printer.serial, switches[0])
    }
}

final class PairingV3LoopbackTests: XCTestCase {
    static let pin = String(repeating: "c3", count: 32)
    static let timing = StudioPairingServerV3.Timing(lifetime: 30, peer: 3, offerToHandoff: 2, working: 0.15, setupCap: 4, receipt: 1, startup: 5)
    private var servers: [StudioPairingServerV3] = []
    override func tearDown() { servers.forEach { $0.cancel() }; servers.removeAll() }

    func start(_ timing: StudioPairingServerV3.Timing = timing, reply: @escaping @Sendable (StudioPairingHandoffMessage) async -> StudioPairingServerV3.Reply,
               handled: Handled = Handled(), events: Outcomes) async throws -> (StudioPairingServerV3, StudioPairingSession) {
        let server = StudioPairingServerV3(testLoopbackTiming: timing)
        servers.append(server)  // the window keeps its server alive the same way
        let session = try await server.start(displayName: "Synthetic Mac", offer: .init(certificateSHA256: Self.pin, printerSerialSHA256: nil),
                                             state: .new, advertise: false, handler: { message, progress in
            handled.add(message); progress(.preparing)
            return await reply(message)
        }, events: { events.add($0) })
        return (server, session)
    }
    static func printer() throws -> StudioPrinterHandoff {
        try StudioPrinterHandoff(name: "Synthetic H2C", host: "192.168.1.22", serial: "SYNTHETIC12345", accessCode: Data("12345678".utf8))
    }

    func testHappyPathHandsOverThePrinterKeepsTheIPadWaitingAndEndsWithAReceipt() async throws {
        let events = Outcomes(), handled = Handled()
        let (_, session) = try await start(reply: { _ in try? await Task.sleep(nanoseconds: 600_000_000); return .setup(Data("{\"synthetic\":true}".utf8)) },
                                           handled: handled, events: events)
        let result = await runV3Client(session, V3Script(handoff: .init(printer: try Self.printer(), confirmsSwitch: true)))
        XCTAssertNil(result.refusedAt); XCTAssertEqual(result.setup, Data("{\"synthetic\":true}".utf8))
        XCTAssertEqual(result.offer?.certificateSHA256, Self.pin); XCTAssertNil(result.offer?.printerSerialSHA256)
        XCTAssertGreaterThanOrEqual(result.working.count, 2, "Working records keep a long setup alive")
        let outcome = await events.wait()
        XCTAssertEqual(outcome, .received)
        XCTAssertEqual(handled.count, 1)
        let got = try XCTUnwrap(handled.first)
        XCTAssertEqual(got.serial, "SYNTHETIC12345"); XCTAssertEqual(got.host, "192.168.1.22"); XCTAssertTrue(got.switched)
    }

    func testSlicedSetupPayloadIsSentIntactAndEndsWithAReceipt() async throws {
        // sendFinal must wipe the setup slice using its own indices, then send the
        // complete encrypted payload. AddressSanitizer also checks the wipe bounds.
        let prefix = Data(repeating: 0xa5, count: 32)
        let payload = Data(repeating: 0x5a, count: 4096)
        let backing = prefix + payload
        let sliced = backing.dropFirst(prefix.count)
        XCTAssertEqual(sliced.startIndex, prefix.count)
        let events = Outcomes()
        let (_, session) = try await start(reply: { _ in .setup(sliced) }, events: events)
        let result = await runV3Client(session, V3Script())
        XCTAssertNil(result.refusedAt)
        XCTAssertEqual(result.setup, payload)
        XCTAssertEqual(backing.prefix(prefix.count), prefix)
        XCTAssertEqual(backing.suffix(payload.count), payload)
        let outcome = await events.wait()
        XCTAssertEqual(outcome, .received)
    }

    func testNoPrinterAndFailureReasonsReachTheIPad() async throws {
        let events = Outcomes()
        let (_, session) = try await start(reply: { message in message.printer == nil ? .failed(.needsPrinter) : .setup(Data("x".utf8)) }, events: events)
        let result = await runV3Client(session, V3Script())
        XCTAssertEqual(result.failed, .needsPrinter); XCTAssertNil(result.setup)
        let outcome = await events.wait()
        XCTAssertEqual(outcome, .sentFailure(.needsPrinter))
    }

    func testWrongCodesUseUpTheCodeAndAnEmptyConnectCounts() async throws {
        let events = Outcomes(), handled = Handled()
        let (_, session) = try await start(reply: { _ in .setup(Data("x".utf8)) }, handled: handled, events: events)
        let wrong = session.sixDigitCode == "000000" ? "111111" : "000000"
        let first = await runV3Client(session, V3Script(code: wrong))
        XCTAssertEqual(first.refusedAt, "offer")
        // An empty connect is an attempt too (F1).
        let empty = V3TestPeer(port: session.port); try await empty.open(); empty.close()
        try await Task.sleep(nanoseconds: 200_000_000)
        let third = await runV3Client(session, V3Script(code: wrong))
        XCTAssertEqual(third.refusedAt, "offer")
        let outcome = await events.wait()
        XCTAssertEqual(outcome, .usedUp)
        // The right code no longer gets in.
        let late = await runV3Client(session, V3Script())
        XCTAssertNotNil(late.refusedAt); XCTAssertEqual(handled.count, 0)
    }

    func testUntriedCodeExpiresUntriedAndATriedOneCounts() async throws {
        var timing = Self.timing; timing.lifetime = 1
        let untried = Outcomes()
        _ = try await start(timing, reply: { _ in .setup(Data("x".utf8)) }, events: untried)
        let first = await untried.wait(seconds: 4)
        XCTAssertEqual(first, .expired(tried: false))
        let tried = Outcomes()
        let (_, session) = try await start(timing, reply: { _ in .setup(Data("x".utf8)) }, events: tried)
        _ = await runV3Client(session, V3Script(code: session.sixDigitCode == "000000" ? "111111" : "000000"))
        let second = await tried.wait(seconds: 4)
        XCTAssertEqual(second, .expired(tried: true))
    }

    func testACodeThatStopsBeingVisibleSaysWhetherItWasTried() async throws {
        // Review protocol #1: Bonjour can drop the service (a name clash) after wrong tries.
        let tried = Outcomes()
        let (server, session) = try await start(reply: { _ in .setup(Data("x".utf8)) }, events: tried)
        _ = await runV3Client(session, V3Script(code: session.sixDigitCode == "000000" ? "111111" : "000000"))
        server.testRegistrationLost()
        let first = await tried.wait()
        XCTAssertEqual(first, .unavailable(tried: true))
        let untried = Outcomes()
        let (other, _) = try await start(reply: { _ in .setup(Data("x".utf8)) }, events: untried)
        other.testRegistrationLost()
        let second = await untried.wait()
        XCTAssertEqual(second, .unavailable(tried: false))
    }

    func testAClaimedSessionIsNotCutByTheCodeLifetime() async throws {
        var timing = Self.timing; timing.lifetime = 1
        let events = Outcomes()
        let (_, session) = try await start(timing, reply: { _ in try? await Task.sleep(nanoseconds: 1_600_000_000); return .setup(Data("late".utf8)) }, events: events)
        let result = await runV3Client(session, V3Script())
        XCTAssertEqual(result.setup, Data("late".utf8))
        let outcome = await events.wait()
        XCTAssertEqual(outcome, .received)
    }

    func testBadAckTamperedWireAndExtraPacketsEndTheSessionWithoutSetup() async throws {
        for script in [V3Script(tamperAck: true), V3Script(tamperWire: true), V3Script(sendExtraBeforeSetup: true)] {
            let events = Outcomes(), handled = Handled()
            let (_, session) = try await start(reply: { _ in try? await Task.sleep(nanoseconds: 300_000_000); return .setup(Data("x".utf8)) },
                                               handled: handled, events: events)
            let result = await runV3Client(session, script)
            XCTAssertNil(result.setup)
            let outcome = await events.wait()
            XCTAssertEqual(outcome, .broken)
            if !script.sendExtraBeforeSetup { XCTAssertEqual(handled.count, 0, "Nothing reaches the Mac's setup before the handoff opens") }
        }
    }

    func testMissingHandoffAndMissingReceipt() async throws {
        let silent = Outcomes()
        let (_, session) = try await start(reply: { _ in .setup(Data("x".utf8)) }, events: silent)
        _ = await runV3Client(session, V3Script(skipHandoff: true))
        let first = await silent.wait()
        XCTAssertEqual(first, .broken)
        let noReceipt = Outcomes()
        let (_, other) = try await start(reply: { _ in .setup(Data("x".utf8)) }, events: noReceipt)
        let result = await runV3Client(other, V3Script(skipReceipt: true))
        XCTAssertEqual(result.setup, Data("x".utf8))
        let second = await noReceipt.wait()
        XCTAssertEqual(second, .sentWithoutReceipt)
    }

    func testSetupCapSendsSetupFailed() async throws {
        var timing = Self.timing; timing.setupCap = 0.5
        let events = Outcomes()
        let (_, session) = try await start(timing, reply: { _ in try? await Task.sleep(nanoseconds: 2_000_000_000); return .setup(Data("x".utf8)) }, events: events)
        let result = await runV3Client(session, V3Script())
        XCTAssertEqual(result.failed, .setupFailed)
        let outcome = await events.wait()
        XCTAssertEqual(outcome, .sentFailure(.setupFailed))
    }

    func testAV2HelloIsRefusedCleanly() async throws {
        let events = Outcomes(), handled = Handled()
        let (_, session) = try await start(reply: { _ in .setup(Data("x".utf8)) }, handled: handled, events: events)
        // The exact v2 hello a v2-only iPad sends (TXT downgrade, §2.5): the v3 Mac never answers it.
        let client = try StudioPakeClient(code: session.sixDigitCode, sessionID: session.sessionID); defer { client.cancel() }
        let hello = try JSONSerialization.data(withJSONObject: ["v": 2, "suite": StudioPakeCrypto.suite, "type": "hello", "id": session.sessionID,
            "A": client.hello.publicValue.base64EncodedString(), "cn": client.hello.nonce.base64EncodedString()], options: [.sortedKeys, .withoutEscapingSlashes])
        let peer = V3TestPeer(port: session.port); try await peer.open(); defer { peer.close() }
        try await peer.send(hello)
        let answer = await peer.receive(timeout: 3)
        XCTAssertNil(answer)
        XCTAssertEqual(handled.count, 0); XCTAssertFalse(events.claimed)
    }

    func testCancelEndsWithCancelled() async throws {
        let events = Outcomes()
        let (server, _) = try await start(reply: { _ in .setup(Data("x".utf8)) }, events: events)
        server.cancel()
        let outcome = await events.wait()
        XCTAssertEqual(outcome, .cancelled)
    }
}
#endif
