import CryptoKit
import Foundation
import Network
import StudioPairingCrypto
import XCTest
@testable import Studio

/// The iPad's v3 client against an in-process fake Mac that speaks v3 (design §2.4-§2.6), over
/// real TCP on 127.0.0.1 and over an in-memory pipe. Bonjour is never used; nothing leaves
/// this process. Every value is synthetic.
final class StudioPairingV3LoopbackTests: XCTestCase {
    static let code = "042917"
    static let printer = { try! StudioPrinterHandoff(name: "Workshop H2C", host: "192.168.1.11", serial: "31BTEST000001", accessCode: Data("12345678".utf8)) }()
    /// Fast timers for the tests; the defaults are checked separately.
    static let fast = StudioPairingV3Timing(untilOffer: .seconds(5), idle: .milliseconds(600), setupCap: .seconds(4),
                                            floodWindow: .milliseconds(150), floodLimit: 2)

    private func session() -> String { (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined() }

    // MARK: Happy paths

    func testLoopbackPairingHandsThePrinterOverAndReceivesTheSetup() async throws {
        let mac = FakeMac(script: .init(records: [.working(.saving), .working(.preparing), .setup(FakeMac.bundle())]))
        let result = try await runOverTCP(mac: mac, printer: Self.printer)
        let accepted = try XCTUnwrap(result.accepted)
        let setup = try StudioSetupBundle.decode(accepted)
        XCTAssertNoThrow(try setup.validateHandoff(Self.printer))
        XCTAssertEqual(result.stages, [.saving, .preparing])
        let outcome = await mac.outcome
        let handoff = try XCTUnwrap(outcome.handoff), printer = try XCTUnwrap(handoff.printer)
        XCTAssertEqual([printer.name, printer.host, printer.serial], [Self.printer.name, Self.printer.host, Self.printer.serial])
        XCTAssertEqual(printer.accessCode, Self.printer.accessCode, "The Mac opened the printer and its code")
        XCTAssertFalse(handoff.confirmsSwitch)
        XCTAssertTrue(outcome.acknowledged, "The ack was checked before the box was opened")
        XCTAssertTrue(outcome.receiptOpened, "P8 is a sealed record (K_i2m, seq 2)")
        XCTAssertNil(result.failure)
    }

    func testShortcutSendsNoPrinterAndTakesTheMacs() async throws {
        let mac = FakeMac(script: .init(macPrinterSHA256: Self.printer.serialSHA256, records: [.setup(FakeMac.bundle())]))
        let result = try await runOverPipe(mac: mac, printer: nil)
        XCTAssertNotNil(result.accepted)
        let outcome = await mac.outcome
        XCTAssertNotNil(outcome.handoff); XCTAssertNil(outcome.handoff?.printer)
        XCTAssertTrue(outcome.receiptOpened)
    }

    func testSwitchFlagFollowsThePersonsAnswer() async throws {
        let other = String(repeating: "c", count: 64)
        for answer in [true, false] {
            let mac = FakeMac(script: .init(macPrinterSHA256: other, records: [.setup(FakeMac.bundle())]))
            let offered = OfferBox()
            let result = try await runOverPipe(mac: mac, printer: Self.printer, decide: { offer in
                offered.set(offer)
                let dialogs = StudioMacPairingRules.dialogs(for: offer, ownSerialSHA256: Self.printer.serialSHA256, pairedPin: nil, macName: "Mac")
                XCTAssertEqual(dialogs, [.switchPrinter])
                return answer ? .proceed(switchPrinter: true) : .cancel(timedOut: false)
            })
            XCTAssertEqual(offered.value?.printerSerialSHA256, other)
            let outcome = await mac.outcome
            if answer {
                XCTAssertEqual(outcome.handoff?.confirmsSwitch, true); XCTAssertNotNil(result.accepted)
            } else {
                XCTAssertEqual(result.failure, .declined(timedOut: false))
                XCTAssertNil(outcome.handoff, "Nothing is sent after Cancel")
            }
        }
    }

    // MARK: The code

    func testWrongCodeIsRefusedBeforeAnythingIsSent() async throws {
        let mac = FakeMac(script: .init(code: "111111", records: [.setup(FakeMac.bundle())]))
        let result = try await runOverTCP(mac: mac, printer: Self.printer)
        XCTAssertEqual(result.failure, .wrongCode)
        let outcome = await mac.outcome
        XCTAssertTrue(outcome.proofRefused); XCTAssertNil(outcome.handoff)
        XCTAssertEqual(StudioMacPairingWords.line(for: StudioPairingV3Failure.wrongCode), StudioMacPairingWords.wrongCode)
    }

    func testAFakeMacWithoutTheCodeNeverReceivesTheAccessCode() async throws {
        // The fake accepts any proof and seals an offer with keys it cannot have: the iPad's
        // server-proof check inside open stops it, and the access code is never sealed.
        let mac = FakeMac(script: .init(code: "999999", acceptsAnyProof: true, records: [.setup(FakeMac.bundle())]))
        let result = try await runOverPipe(mac: mac, printer: Self.printer)
        XCTAssertEqual(result.failure, .wrongCode)
        let outcome = await mac.outcome
        XCTAssertNil(outcome.handoff); XCTAssertFalse(outcome.sawHandoffPacket)
    }

    // MARK: Versions and offers

    func testV3ClientRefusesAV2ChallengeAndAV2Setup() async throws {
        // A Mac answering in v2 framing.
        var mac = FakeMac(script: .init(challengeVersion: 2, records: []))
        var result = try await runOverPipe(mac: mac, printer: Self.printer)
        XCTAssertEqual(result.failure, .invalidResponse)
        // A v2 "setup" packet where the offer belongs.
        mac = FakeMac(script: .init(offerType: "setup", records: []))
        result = try await runOverPipe(mac: mac, printer: Self.printer)
        XCTAssertEqual(result.failure, .invalidResponse)
        // A v2 setup bundle sealed as the offer: the kind is wrong, nothing is sent.
        mac = FakeMac(script: .init(offerPlaintext: FakeMac.bundle(), records: []))
        result = try await runOverPipe(mac: mac, printer: Self.printer)
        XCTAssertEqual(result.failure, .invalidResponse)
        let outcome = await mac.outcome
        XCTAssertFalse(outcome.sawHandoffPacket)
    }

    func testV3MacRefusesAV2Hello() async throws {
        let mac = FakeMac(script: .init(records: []))
        let pipe = StudioPairingMemoryPipe()
        let session = session()
        let server = Task { await mac.serve(pipe.mac, session: session) }
        // The hello exactly as a v2 iPad writes it.
        let client = try StudioPakeClient(code: Self.code, sessionID: session)
        let hello: [String: Any] = ["v": 2, "suite": StudioPakeCrypto.suite, "type": "hello", "id": session,
                                    "A": client.hello.publicValue.base64EncodedString(), "cn": client.hello.nonce.base64EncodedString()]
        try await pipe.ipad.open()
        try await pipe.ipad.send(try StudioPairingV3.canonical(hello))
        do { _ = try await pipe.ipad.receive(maximum: 2048); XCTFail("A v3 Mac never answers a v2 hello") } catch {}
        _ = await server.value
        let outcome = await mac.outcome
        XCTAssertTrue(outcome.helloRefused)
        client.cancel()
    }

    func testOfferWithWrongProtocolSessionOrReplyKeyIsRefused() async throws {
        let session = session()
        let base: [String: Any] = ["accepts": ["printer"], "kind": "studio_pair_offer",
            "mac": ["certificate_sha256": String(repeating: "a", count: 64), "printer_serial_sha256": NSNull()] as [String: Any],
            "protocol": 3, "reply_key": Data(repeating: 7, count: 32).base64EncodedString(), "schema_version": 1, "session": session]
        let changes: [(String, Any)] = [("protocol", 2), ("session", String(repeating: "f", count: 32)),
                                        ("reply_key", Data(repeating: 7, count: 33).base64EncodedString()), ("kind", "studio_setup")]
        for (key, value) in changes {
            var offer = base; offer[key] = value
            let mac = FakeMac(script: .init(offerPlaintext: try StudioPairingV3.canonical(offer), records: []))
            let result = try await runOverPipe(mac: mac, printer: Self.printer, session: session)
            XCTAssertEqual(result.failure, .invalidResponse, key)
            let outcome = await mac.outcome
            XCTAssertFalse(outcome.sawHandoffPacket, key)
        }
    }

    // MARK: Records after the handoff

    func testRecordsOutOfOrderTamperedOrSwappedEndTheSession() async throws {
        let cases: [(String, FakeMac.Tamper)] = [("replay", .replayWorking), ("skip", .skipSeq), ("tamper", .flipWorkingTag),
                                                  ("swapped key", .sealWithIPadKey), ("wrong type in AAD", .workingSealedAsSetup),
                                                  ("oversized working", .oversizedWorking), ("handoff type from Mac", .handoffTypeFromMac),
                                                  ("33rd working record", .tooManyWorking)]
        for (label, tamper) in cases {
            let mac = FakeMac(script: .init(tamper: tamper, records: [.working(.saving), .working(.preparing), .setup(FakeMac.bundle())]))
            let result = try await runOverPipe(mac: mac, printer: Self.printer, timing: .init(untilOffer: .seconds(5), idle: .seconds(2),
                                                                                              setupCap: .seconds(6), floodWindow: .milliseconds(1), floodLimit: 40))
            XCTAssertEqual(result.failure, .invalidResponse, label + ": " + Self.name(result.failure))
            XCTAssertNil(result.accepted, label)
            let outcome = await mac.outcome
            XCTAssertFalse(outcome.receiptOpened, label)
        }
    }

    func testFailedRecordGivesItsLineAndNoReceipt() async throws {
        for reason in StudioPairingFailedReason.allCases {
            let mac = FakeMac(script: .init(records: [.working(.saving), .failed(reason)]))
            let result = try await runOverPipe(mac: mac, printer: Self.printer)
            XCTAssertEqual(result.failure, .macFailed(reason))
            let outcome = await mac.outcome
            XCTAssertFalse(outcome.receiptOpened)
            XCTAssertEqual(StudioMacPairingWords.line(for: .macFailed(reason)), StudioMacPairingWords.line(for: reason))
        }
    }

    func testReceiptOnlyAfterAnAcceptedSetup() async throws {
        let mac = FakeMac(script: .init(records: [.setup(FakeMac.bundle())]))
        let result = try await runOverPipe(mac: mac, printer: Self.printer, accept: { _ in throw StudioSetupError.invalidFile })
        XCTAssertEqual(result.failure, .setupRefused)
        let outcome = await mac.outcome
        XCTAssertFalse(outcome.receiptOpened, "A setup the iPad refused gets no receipt")
    }

    // MARK: Timers

    func testWorkingRecordsKeepALongSetupAlive() async throws {
        // Scaled: idle 1 s, records every 0.25 s for about 2 s (the real Mac: every 5 s, idle 15 s). The
        // flood guard has its own test; a loaded simulator can hand two records over at once.
        let records: [FakeMac.Record] = Array(repeating: [FakeMac.Record.pause(.milliseconds(250)), .working(.preparing)], count: 8).flatMap { $0 }
            + [.setup(FakeMac.bundle())]
        let mac = FakeMac(script: .init(records: records))
        let timing = StudioPairingV3Timing(untilOffer: .seconds(5), idle: .seconds(1), setupCap: .seconds(8),
                                           floodWindow: .milliseconds(1), floodLimit: 40)
        let result = try await runOverPipe(mac: mac, printer: Self.printer, timing: timing)
        XCTAssertNil(result.failure, Self.name(result.failure)); XCTAssertNotNil(result.accepted)
        XCTAssertEqual(result.stages.count, 8)
    }

    func testNoWorkingRecordMeansTheIPadStopsAtItsIdleDeadline() async throws {
        let mac = FakeMac(script: .init(records: [.pause(.seconds(3)), .setup(FakeMac.bundle())]))
        let started = ContinuousClock.now
        let result = try await runOverPipe(mac: mac, printer: Self.printer)
        XCTAssertEqual(result.failure, .timedOut)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2.5), "Stopped at the 0.6 s idle deadline, not at the Mac's pace")
        XCTAssertEqual(StudioMacPairingWords.line(for: StudioPairingV3Failure.timedOut), StudioMacPairingWords.noAnswer)
    }

    func testTheSetupCapEndsAnEndlessStreamOfWorkingRecords() async throws {
        let records: [FakeMac.Record] = Array(repeating: [FakeMac.Record.pause(.milliseconds(300)), .working(.checking)], count: 40).flatMap { $0 }
        let mac = FakeMac(script: .init(records: records))
        let timing = StudioPairingV3Timing(untilOffer: .seconds(5), idle: .seconds(1), setupCap: .seconds(2),
                                           floodWindow: .milliseconds(100), floodLimit: 2)
        let started = ContinuousClock.now
        let result = try await runOverPipe(mac: mac, printer: Self.printer, timing: timing)
        XCTAssertTrue(result.failure == .timedOut || result.failure == .invalidResponse, "\(String(describing: result.failure))")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(4))
    }

    func testAFloodOfWorkingRecordsEndsTheSession() async throws {
        let mac = FakeMac(script: .init(records: [.working(.saving), .working(.preparing), .working(.starting), .setup(FakeMac.bundle())]))
        let timing = StudioPairingV3Timing(untilOffer: .seconds(5), idle: .seconds(1), setupCap: .seconds(3),
                                           floodWindow: .seconds(1), floodLimit: 2)
        let result = try await runOverPipe(mac: mac, printer: Self.printer, timing: timing)
        XCTAssertEqual(result.failure, .invalidResponse, "Three working records within one second")
    }

    func testDialogsRunWithoutAnIPadTimer() async throws {
        // The person may take longer than the idle deadline to answer; no timer of the iPad runs then.
        let mac = FakeMac(script: .init(records: [.setup(FakeMac.bundle())]))
        let result = try await runOverPipe(mac: mac, printer: Self.printer, decide: { _ in
            try? await Task.sleep(for: .milliseconds(900))
            return .proceed(switchPrinter: false)
        })
        XCTAssertNil(result.failure); XCTAssertNotNil(result.accepted)
    }

    func testAMacThatNeverAnswersStopsAtTheOfferDeadline() async throws {
        let mac = FakeMac(script: .init(silentAfterHello: true, records: []))
        let timing = StudioPairingV3Timing(untilOffer: .milliseconds(500), idle: .seconds(1), setupCap: .seconds(2))
        let result = try await runOverPipe(mac: mac, printer: Self.printer, timing: timing)
        XCTAssertEqual(result.failure, .timedOut)
    }

    func testCancellingStopsAtOnce() async throws {
        let mac = FakeMac(script: .init(records: [.pause(.seconds(10)), .setup(FakeMac.bundle())]))
        let pipe = StudioPairingMemoryPipe(), session = session()
        let server = Task { await mac.serve(pipe.mac, session: session) }
        let client = Task {
            try await StudioPairingV3Client.run(channel: pipe.ipad, sessionID: session, code: Self.code, printer: Self.printer, timing: .standard,
                                                decide: { _ in .proceed(switchPrinter: false) }, progress: { _ in }, accept: { _ in })
        }
        try await Task.sleep(for: .milliseconds(600))
        let cancelled = ContinuousClock.now
        client.cancel()
        do { _ = try await client.value; XCTFail("cancelled") }
        catch { XCTAssertEqual(error as? StudioPairingV3Failure, .cancelled) }
        XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(1))
        pipe.mac.close(); server.cancel(); _ = await server.value
    }

    func testStandardTimersAreTheDesignsValues() {
        let timing = StudioPairingV3Timing.standard
        XCTAssertEqual(timing.untilOffer, .seconds(20)); XCTAssertEqual(timing.idle, .seconds(15))
        XCTAssertEqual(timing.setupCap, .seconds(180)); XCTAssertEqual(timing.floodWindow, .seconds(1)); XCTAssertEqual(timing.floodLimit, 2)
    }

    // MARK: Framing over TCP

    func testOversizedHeadersAreRefusedBeforeTheBody() async throws {
        let mac = FakeMac(script: .init(oversizedChallengeHeader: true, records: []))
        let result = try await runOverTCP(mac: mac, printer: Self.printer)
        XCTAssertEqual(result.failure, .invalidResponse)
    }

    func testProductionEntryRefusesLoopbackAndOddEndpoints() async {
        // The real entry point keeps the RFC1918-only rule; only these tests bypass it on purpose.
        let id = session()
        for endpoint in [NWEndpoint.hostPort(host: "127.0.0.1", port: 4000), .hostPort(host: "8.8.8.8", port: 4000),
                         .hostPort(host: "192.168.1.5", port: 80), .service(name: "other", type: "_studio-pair._tcp", domain: "local.", interface: nil)] {
            do {
                _ = try await StudioPairingClient.pairV3(endpoint: endpoint, sessionID: id, code: Self.code, printer: Self.printer,
                    decide: { _ in .proceed(switchPrinter: false) }, progress: { _ in }, accept: { _ in })
                XCTFail("\(endpoint)")
            } catch { XCTAssertEqual(error as? StudioPairingV3Failure, .unavailable) }
        }
        do {
            _ = try await StudioPairingClient.pairV3(endpoint: .hostPort(host: "192.168.1.5", port: 4000), sessionID: id, code: "12345", printer: nil,
                decide: { _ in .proceed(switchPrinter: false) }, progress: { _ in }, accept: { _ in })
            XCTFail("five digits")
        } catch { XCTAssertEqual(error as? StudioPairingV3Failure, .unavailable) }
    }

    /// The failure's case, for a failing test's message (descriptions are redacted on purpose).
    static func name(_ failure: StudioPairingV3Failure?) -> String {
        guard let failure else { return "none" }
        switch failure {
        case .unavailable: return "unavailable"
        case .wrongCode: return "wrongCode"
        case .timedOut: return "timedOut"
        case .macFailed(let reason): return "macFailed(\(reason.rawValue))"
        case .invalidResponse: return "invalidResponse"
        case .declined(let timedOut): return "declined(\(timedOut))"
        case .setupRefused: return "setupRefused"
        case .cancelled: return "cancelled"
        }
    }

    // MARK: Running a pairing

    struct Result {
        var accepted: Data?
        var stages: [StudioPairingWorkingStage] = []
        var failure: StudioPairingV3Failure?
    }

    private func runOverPipe(mac: FakeMac, printer: StudioPrinterHandoff?, session: String? = nil, timing: StudioPairingV3Timing = fast,
                             decide: @escaping @Sendable (StudioPairingOffer) async -> StudioPairingV3Decision = { _ in .proceed(switchPrinter: false) },
                             accept: (@Sendable (Data) async throws -> Void)? = nil) async throws -> Result {
        let pipe = StudioPairingMemoryPipe(), session = session ?? self.session()
        let server = Task { await mac.serve(pipe.mac, session: session) }
        let result = await run(channel: pipe.ipad, session: session, printer: printer, timing: timing, decide: decide, accept: accept)
        // Anything the iPad sent is still delivered; a Mac that is pausing stops now.
        pipe.mac.close(); server.cancel(); _ = await server.value
        return result
    }

    private func runOverTCP(mac: FakeMac, printer: StudioPrinterHandoff?) async throws -> Result {
        let session = session()
        let listener = try StudioLoopbackListener()
        let server = Task { () -> Void in
            guard let connection = await listener.accept() else { return }
            await mac.serve(StudioPairingNWChannel(connection: connection, peerAllowed: { _ in true }), session: session)
        }
        let port = try await listener.port()
        let connection = NWConnection(host: "127.0.0.1", port: port, using: StudioPairingV3Wire.parameters())
        let result = await run(channel: StudioPairingNWChannel(connection: connection, peerAllowed: { _ in true }), session: session,
                               printer: printer, timing: Self.fast, decide: { _ in .proceed(switchPrinter: false) }, accept: nil)
        _ = await server.value; listener.cancel()
        return result
    }

    private func run(channel: any StudioPairingFrameChannel, session: String, printer: StudioPrinterHandoff?, timing: StudioPairingV3Timing,
                     decide: @escaping @Sendable (StudioPairingOffer) async -> StudioPairingV3Decision,
                     accept: (@Sendable (Data) async throws -> Void)?) async -> Result {
        let box = ResultBox()
        do {
            _ = try await StudioPairingV3Client.run(channel: channel, sessionID: session, code: Self.code, printer: printer, timing: timing,
                decide: decide,
                progress: { if case let .working(stage) = $0 { box.add(stage) } },
                accept: { data in
                    if let accept { try await accept(data) }
                    box.accept(data)
                })
        } catch { box.fail(error as? StudioPairingV3Failure ?? .invalidResponse) }
        return box.result
    }
}

private final class OfferBox: @unchecked Sendable {
    private let lock = NSLock()
    private var offer: StudioPairingOffer?
    var value: StudioPairingOffer? { lock.lock(); defer { lock.unlock() }; return offer }
    func set(_ offer: StudioPairingOffer) { lock.lock(); self.offer = offer; lock.unlock() }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = StudioPairingV3LoopbackTests.Result()
    var result: StudioPairingV3LoopbackTests.Result { lock.lock(); defer { lock.unlock() }; return value }
    func add(_ stage: StudioPairingWorkingStage) { lock.lock(); value.stages.append(stage); lock.unlock() }
    func accept(_ data: Data) { lock.lock(); value.accepted = data; lock.unlock() }
    func fail(_ failure: StudioPairingV3Failure) { lock.lock(); value.failure = failure; lock.unlock() }
}

// MARK: - The fake Mac

/// A scripted Mac speaking v3: the real C PAKE server, the real v3 records, and the ways a
/// broken or hostile Mac could misbehave.
actor FakeMac {
    enum Record: Sendable { case working(StudioPairingWorkingStage), setup(Data), failed(StudioPairingFailedReason), pause(Duration) }
    enum Tamper: Sendable {
        case replayWorking, skipSeq, flipWorkingTag, sealWithIPadKey, workingSealedAsSetup, oversizedWorking, handoffTypeFromMac, tooManyWorking
    }
    struct Script: Sendable {
        var code = StudioPairingV3LoopbackTests.code
        var acceptsAnyProof = false
        var certificateSHA256 = String(repeating: "d", count: 64)
        var macPrinterSHA256: String? = nil
        var offerPlaintext: Data? = nil
        var offerType = "offer"
        var challengeVersion = 3
        var silentAfterHello = false
        var oversizedChallengeHeader = false
        var tamper: Tamper? = nil
        var records: [Record]
    }
    struct Outcome: Sendable {
        var helloRefused = false, proofRefused = false, acknowledged = false, sawHandoffPacket = false, receiptOpened = false
        var handoff: StudioPairingHandoffMessage?
    }
    let script: Script
    private(set) var outcome = Outcome()
    init(script: Script) { self.script = script }

    /// A valid synthetic setup bundle for `StudioPairingV3LoopbackTests.printer`.
    nonisolated static func bundle() -> Data {
        let cert = StudioControllerTestFixture.certificate
        let pin = StudioControllerConfiguration.sha256(cert)
        let value: [String: Any] = ["schema_version": 1, "kind": "studio_setup",
            "printer": ["name": "Workshop H2C", "host": "192.168.1.11", "serial": "31BTEST000001", "access_code": "12345678"],
            "controller": ["schema_version": 1, "address": "https://192.168.1.10:9443",
                           "certificate_pem": "-----BEGIN CERTIFICATE-----\n" + cert.base64EncodedString() + "\n-----END CERTIFICATE-----",
                           "certificate_sha256": pin, "token": "synthetic-controller-token"],
            "remote": ["schema_version": 2, "proxy_host": "studio.example.com", "proxy_port": 443,
                       "username": "synthetic-client-0001", "secret": String(repeating: "a", count: 64),
                       "controller_address": "https://192.168.1.10:9443", "controller_certificate_sha256": pin,
                       "printer_host": "192.168.1.11",
                       "printer_serial_sha256": StudioControllerConfiguration.sha256(Data("31BTEST000001".utf8))]]
        return try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    func serve(_ channel: any StudioPairingFrameChannel, session id: String) async {
        defer { channel.close() }
        do {
            try await channel.open()
            var frames: [Data] = []
            let p1 = try await channel.receive(maximum: StudioPairingV3Wire.handshakeLimit)
            guard let hello = try? StudioPairingV3Wire.parse(p1, type: "hello", id: id, keys: ["A", "cn"]) else { outcome.helloRefused = true; return }
            frames.append(StudioPairingV3Wire.frame(p1))
            if script.silentAfterHello { try await Task.sleep(for: .seconds(5)); return }
            let core = try StudioPakeServer(code: script.code, sessionID: id, hello: .init(
                publicValue: try StudioPairingV3Wire.data(hello, "A", count: 384), nonce: try StudioPairingV3Wire.data(hello, "cn", count: 32)))
            defer { core.cancel() }
            let challenge: [String: Any] = ["v": script.challengeVersion, "suite": StudioPairingV3.suite, "type": "challenge", "id": id,
                "salt": core.challenge.salt.base64EncodedString(), "B": core.challenge.publicValue.base64EncodedString(),
                "sn": core.challenge.nonce.base64EncodedString()]
            let p2 = try StudioPairingV3.canonical(challenge)
            if script.oversizedChallengeHeader {
                try await channel.send(Data(count: StudioPairingV3Wire.handshakeLimit + 1)); return
            }
            try await channel.send(p2); frames.append(StudioPairingV3Wire.frame(p2))
            let p3 = try await channel.receive(maximum: StudioPairingV3Wire.handshakeLimit)
            let proof = try StudioPairingV3Wire.parse(p3, type: "client-proof", id: id, keys: ["proof"])
            frames.append(StudioPairingV3Wire.frame(p3))
            do { try core.authenticate(try StudioPairingV3Wire.data(proof, "proof", count: 32)) }
            catch {
                outcome.proofRefused = true
                guard script.acceptsAnyProof else { return }
                // A Mac without the code can only make up a proof and a seal.
                let fake = try StudioPairingV3.packet(script.offerType, id: id, values: ["proof": Data(repeating: 1, count: 32).base64EncodedString(),
                    "nonce": Data(repeating: 2, count: 12).base64EncodedString(), "ciphertext": Data(repeating: 3, count: 64).base64EncodedString(),
                    "tag": Data(repeating: 4, count: 16).base64EncodedString()])
                try await channel.send(fake)
                if let raw = try? await channel.receive(maximum: StudioPairingV3Wire.handoffLimit), !raw.isEmpty { outcome.sawHandoffPacket = true }
                return
            }
            let replyKey = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            let offerPlaintext = try script.offerPlaintext ?? StudioPairingOffer(sessionID: id, certificateSHA256: script.certificateSHA256,
                printerSerialSHA256: script.macPrinterSHA256, replyKey: replyKey).encoded()
            let sealed = try core.seal(offerPlaintext)
            let p4 = try StudioPairingV3.packet(script.offerType, id: id, values: [
                "proof": sealed.proof.base64EncodedString(), "nonce": sealed.nonce.base64EncodedString(),
                "ciphertext": sealed.ciphertext.base64EncodedString(), "tag": sealed.tag.base64EncodedString()])
            try await channel.send(p4); frames.append(StudioPairingV3Wire.frame(p4))

            // P5: the ack first, then the keys, then the box (design §2.5 order on the Mac).
            let p5 = try await channel.receive(maximum: StudioPairingV3Wire.handoffLimit)
            outcome.sawHandoffPacket = true
            let packet = try StudioPairingV3Wire.parse(p5, type: "handoff", id: id, keys: ["ack", "box"])
            try core.acknowledge(try StudioPairingV3Wire.data(packet, "ack", count: 32))
            outcome.acknowledged = true
            let keys = try StudioPairingV3.keys(replyKey: replyKey, sessionID: id, wire: frames, offerProof: sealed.proof, offerTag: sealed.tag)
            let plaintext = try StudioPairingV3.open(try StudioPairingV3Wire.data(packet, "box", count: StudioPairingV3Wire.handoffBox),
                                                     key: keys.iPadToMac, type: "handoff", sessionID: id, seq: 1)
            outcome.handoff = try StudioPairingHandoffMessage.decode(plaintext, sessionID: id)

            var seq = 1
            var finished = false
            func send(_ type: String, _ plaintext: Data, sequence: Int, key: SymmetricKey? = nil, sealType: String? = nil) async throws {
                var box = try StudioPairingV3.seal(plaintext, key: key ?? keys.macToIPad, type: sealType ?? type, sessionID: id, seq: UInt64(sequence))
                if script.tamper == .flipWorkingTag, type == "working" { box[box.count - 1] ^= 1 }
                try await channel.send(try StudioPairingV3.packet(type, id: id, values: ["seq": sequence, "box": box.base64EncodedString()]))
            }
            if script.tamper == .tooManyWorking {
                for _ in 0..<33 { try await send("working", try StudioPairingRecord.working(.saving), sequence: seq); seq += 1 }
            }
            for record in script.records {
                switch record {
                case .pause(let duration): try await Task.sleep(for: duration)
                case .working(let stage):
                    let plain = try StudioPairingRecord.working(stage)
                    switch script.tamper {
                    case .replayWorking where seq == 2: try await send("working", plain, sequence: 1)
                    case .skipSeq where seq == 2: try await send("working", plain, sequence: 3)
                    case .sealWithIPadKey: try await send("working", plain, sequence: seq, key: keys.iPadToMac)
                    case .workingSealedAsSetup: try await send("working", plain, sequence: seq, sealType: "setup")
                    case .oversizedWorking:
                        let box = Data(repeating: 9, count: 800).base64EncodedString()
                        try await channel.send(try StudioPairingV3.packet("working", id: id, values: ["seq": seq, "box": box]))
                    case .handoffTypeFromMac: try await send("handoff", plain, sequence: seq)
                    default: try await send("working", plain, sequence: seq)
                    }
                    seq += 1
                case .setup(let bundle): try await send("setup", bundle, sequence: seq); seq += 1; finished = true
                case .failed(let reason): try await send("failed", try StudioPairingRecord.failed(reason), sequence: seq); seq += 1; return
                }
                if finished { break }
            }
            guard finished else { return }
            let p8 = try await channel.receive(maximum: StudioPairingV3Wire.recordLimit)
            let receipt = try StudioPairingV3Wire.parse(p8, type: "received", id: id, keys: ["seq", "box"])
            guard try StudioPairingV3Wire.seq(receipt) == 2 else { return }
            let opened = try StudioPairingV3.open(try StudioPairingV3Wire.data(receipt, "box", count: StudioPairingV3Wire.smallBox),
                                                  key: keys.iPadToMac, type: "received", sessionID: id, seq: 2)
            try StudioPairingRecord.decodeReceived(opened)
            outcome.receiptOpened = true
        } catch {}
    }
}

// MARK: - Channels for the tests

/// Two connected in-memory channel ends (the iPad's and the Mac's).
final class StudioPairingMemoryPipe: @unchecked Sendable {
    let ipad: End, mac: End
    init() {
        let a = Queue(), b = Queue()
        ipad = End(inbox: a, outbox: b); mac = End(inbox: b, outbox: a)
    }

    final class Queue: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Data] = []
        private var waiter: CheckedContinuation<Data?, Never>?
        private var closed = false
        func push(_ data: Data) {
            lock.lock()
            if let waiter { self.waiter = nil; lock.unlock(); waiter.resume(returning: data); return }
            if !closed { items.append(data) }
            lock.unlock()
        }
        func close() {
            lock.lock(); closed = true; let waiter = waiter; self.waiter = nil; lock.unlock()
            waiter?.resume(returning: nil)
        }
        func pop() async -> Data? {
            await withCheckedContinuation { continuation in
                lock.lock()
                if !items.isEmpty { let first = items.removeFirst(); lock.unlock(); continuation.resume(returning: first); return }
                if closed { lock.unlock(); continuation.resume(returning: nil); return }
                waiter = continuation; lock.unlock()
            }
        }
    }

    final class End: StudioPairingFrameChannel, @unchecked Sendable {
        private let inbox: Queue, outbox: Queue
        init(inbox: Queue, outbox: Queue) { self.inbox = inbox; self.outbox = outbox }
        func open() async throws {}
        func send(_ body: Data) async throws { outbox.push(StudioPairingV3Wire.frame(body)) }
        func receive(maximum: Int) async throws -> Data {
            try await withTaskCancellationHandler(operation: {
                guard let frame = await inbox.pop() else { throw StudioPairingV3Failure.unavailable }
                guard frame.count >= 4 else { throw StudioPairingV3Failure.unavailable }
                let length = frame.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                guard length > 0, length <= maximum else { throw StudioPairingV3Failure.invalidResponse }
                guard frame.count == length + 4 else { throw StudioPairingV3Failure.unavailable }
                return frame.dropFirst(4)
            }, onCancel: { self.close() })
        }
        func close() { inbox.close(); outbox.close() }
    }
}

/// A TCP listener on 127.0.0.1 for the loopback tests (no Bonjour).
final class StudioLoopbackListener: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "org.polyform.studio.tests.pair3.listener")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var waiter: CheckedContinuation<NWConnection?, Never>?
    private var ready: CheckedContinuation<NWEndpoint.Port, Error>?
    private var readyPort: NWEndpoint.Port?

    init() throws {
        let parameters = StudioPairingV3Wire.parameters()
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(IPv4Address("127.0.0.1")!), port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.lock.lock()
            if let waiter = self.waiter { self.waiter = nil; self.lock.unlock(); waiter.resume(returning: connection); return }
            self.connections.append(connection); self.lock.unlock()
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.lock.lock(); let ready = self.ready
            if case .ready = state, let port = self.listener.port { self.readyPort = port; self.ready = nil; self.lock.unlock(); ready?.resume(returning: port); return }
            if case .failed = state { self.ready = nil; self.lock.unlock(); ready?.resume(throwing: StudioPairingV3Failure.unavailable); return }
            self.lock.unlock()
        }
        listener.start(queue: queue)
    }
    func port() async throws -> NWEndpoint.Port {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let readyPort { lock.unlock(); continuation.resume(returning: readyPort); return }
            ready = continuation; lock.unlock()
        }
    }
    func accept() async -> NWConnection? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if !connections.isEmpty { let first = connections.removeFirst(); lock.unlock(); continuation.resume(returning: first); return }
            waiter = continuation; lock.unlock()
        }
    }
    func cancel() {
        listener.cancel()
        lock.lock(); let waiter = waiter; self.waiter = nil; lock.unlock()
        waiter?.resume(returning: nil)
    }
}
