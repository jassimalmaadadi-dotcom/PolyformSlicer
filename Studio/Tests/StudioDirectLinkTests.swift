import CryptoKit
import Foundation
import Network
import Security
import XCTest
@testable import Studio

/// Direct link v1 (docs/DIRECT_LINK_20261102.md): wire formats, answer checks
/// and relay admission. No STUN server, Mac or relay is contacted; the tunnel
/// test uses loopback sockets only.
@MainActor final class StudioDirectLinkTests: XCTestCase {
    private let secret = String(repeating: "a", count: 64)
    private let nonce = "00112233445566778899aabbccddeeff"
    private let now: TimeInterval = 1_793_600_000

    // MARK: Tag

    func testSpecTagVector() {
        XCTAssertEqual(StudioDirectAnswer.tag(secret: secret, offer: "eyJ2IjoxfQ", nonce: nonce,
                                              candidates: ["192.0.2.1:4000", "[2001:db8::1]:4000"],
                                              certificateSHA256: String(repeating: "b", count: 64), expires: 1_793_600_000),
                       "07ec1970602bfa814f5881683da4a9ad054a6cf511bb2790e94a672daa0aa9f8")
    }

    func testSpecVectorValidatesAsAWholeAnswer() throws {
        let answer = encode(["v": 1, "nonce": nonce, "candidates": ["192.0.2.1:4000", "[2001:db8::1]:4000"],
                             "certificate_sha256": String(repeating: "b", count: 64), "expires": 1_793_600_000,
                             "tag": "07ec1970602bfa814f5881683da4a9ad054a6cf511bb2790e94a672daa0aa9f8"])
        let value = try StudioDirectAnswer.validate(answer, offer: "eyJ2IjoxfQ", nonce: nonce, secret: secret, now: now).get()
        XCTAssertEqual(value.candidates.map(\.text), ["192.0.2.1:4000", "[2001:db8::1]:4000"])
        XCTAssertEqual(value.certificateSHA256, String(repeating: "b", count: 64))
        XCTAssertEqual(reason(StudioDirectAnswer.validate(answer, offer: "eyJ2IjoyfQ", nonce: nonce, secret: secret, now: now)), .answerTag,
                       "The tag covers the offer exactly as sent")
        XCTAssertEqual(reason(StudioDirectAnswer.validate(answer, offer: "eyJ2IjoxfQ", nonce: nonce,
                                                          secret: String(repeating: "c", count: 64), now: now)), .answerTag)
    }

    // MARK: Answer

    private func encode(_ object: [String: Any]) -> String {
        StudioDirectBase64URL.encode(try! JSONSerialization.data(withJSONObject: object))
    }
    private func reason(_ result: Result<StudioDirectAnswer, StudioDirectReason>) -> StudioDirectReason? {
        if case .failure(let reason) = result { return reason }
        return nil
    }
    private func answer(offer: StudioDirectOffer, change: (inout [String: Any]) -> Void = { _ in }) -> String {
        let candidates = ["[2001:db8::57]:47123", "203.0.113.10:47123", "192.168.100.57:47123"]
        let certificate = String(repeating: "c", count: 64), expires: Int64 = Int64(now) + 120
        var object: [String: Any] = ["v": 1, "nonce": offer.nonce, "candidates": candidates, "certificate_sha256": certificate,
            "expires": expires, "tag": StudioDirectAnswer.tag(secret: secret, offer: offer.encoded, nonce: offer.nonce,
                candidates: candidates, certificateSHA256: certificate, expires: expires)]
        change(&object)
        return encode(object)
    }
    private func offer() throws -> StudioDirectOffer {
        try XCTUnwrap(StudioDirectOffer(candidates: [XCTUnwrap(StudioDirectCandidate("198.51.100.4:50000")),
                                                     XCTUnwrap(StudioDirectCandidate("[2001:db8::4]:50000"))], nonce: nonce))
    }
    private func validate(_ encoded: String, _ offer: StudioDirectOffer, at time: TimeInterval? = nil) -> Result<StudioDirectAnswer, StudioDirectReason> {
        StudioDirectAnswer.validate(encoded, offer: offer.encoded, nonce: offer.nonce, secret: secret, now: time ?? now)
    }

    func testGoodAnswerIsAccepted() throws {
        let offer = try offer()
        let value = try validate(answer(offer: offer), offer).get()
        XCTAssertEqual(value.candidates.map(\.text), ["[2001:db8::57]:47123", "203.0.113.10:47123", "192.168.100.57:47123"])
        XCTAssertEqual(value.certificateSHA256, String(repeating: "c", count: 64))
        // Expiry window: expires (now + 120) may be at most 60 s behind and 600 s ahead of our clock.
        XCTAssertNoThrow(try validate(answer(offer: offer), offer, at: now + 180).get())
        XCTAssertNoThrow(try validate(answer(offer: offer), offer, at: now - 480).get())
    }

    func testTamperedOrForeignAnswersAreRejected() throws {
        let offer = try offer()
        let good = answer(offer: offer)
        XCTAssertEqual(reason(validate(answer(offer: offer) { object in
            var tag = Array(object["tag"] as! String); tag[0] = tag[0] == "0" ? "1" : "0"; object["tag"] = String(tag)
        }, offer)), .answerTag)
        XCTAssertEqual(reason(validate(answer(offer: offer) { $0["tag"] = String(repeating: "A", count: 64) }, offer)), .answerTag)
        XCTAssertEqual(reason(validate(answer(offer: offer) { $0["tag"] = "00" }, offer)), .answerTag)
        // A candidate swapped by the relay breaks the tag.
        XCTAssertEqual(reason(validate(answer(offer: offer) { $0["candidates"] = ["203.0.113.66:47123"] }, offer)), .answerTag)
        // A different Mac's certificate breaks the tag.
        XCTAssertEqual(reason(validate(answer(offer: offer) { $0["certificate_sha256"] = String(repeating: "d", count: 64) }, offer)), .answerTag)
        // Another offer's nonce.
        let other = try XCTUnwrap(StudioDirectOffer(candidates: offer.candidates, nonce: String(repeating: "f", count: 32)))
        XCTAssertEqual(reason(validate(good, other)), .answerNonce)
        XCTAssertEqual(reason(validate(answer(offer: offer) { $0["nonce"] = String(repeating: "0", count: 32) }, offer)), .answerNonce)
        // Expired or too far ahead.
        XCTAssertEqual(reason(validate(good, offer, at: now + 181)), .answerExpired)
        XCTAssertEqual(reason(validate(good, offer, at: now - 481)), .answerExpired)
        XCTAssertEqual(reason(validate(answer(offer: offer) { $0["expires"] = 1.5 }, offer)), .answerExpired)
        XCTAssertEqual(reason(validate(answer(offer: offer) { $0["expires"] = "1793600120" }, offer)), .answerExpired)
        // Exact keys.
        XCTAssertEqual(reason(validate(answer(offer: offer) { $0["extra"] = true }, offer)), .answerKeys)
        for key in StudioDirectAnswer.keys {
            XCTAssertEqual(reason(validate(answer(offer: offer) { $0.removeValue(forKey: key) }, offer)), .answerKeys, key)
        }
        // Version 1 only, as an integer.
        XCTAssertEqual(reason(validate(answer(offer: offer) { $0["v"] = 2 }, offer)), .answerVersion)
        XCTAssertEqual(reason(validate(answer(offer: offer) { $0["v"] = true }, offer)), .answerVersion)
        XCTAssertEqual(reason(validate(answer(offer: offer) { $0["v"] = "1" }, offer)), .answerVersion)
        // Pinned fingerprint: 64 lowercase hex.
        for bad in [String(repeating: "C", count: 64), String(repeating: "c", count: 63), String(repeating: "g", count: 64), ""] {
            XCTAssertEqual(reason(validate(answer(offer: offer) { $0["certificate_sha256"] = bad }, offer)), .answerCertificate, bad)
        }
        // Candidates: numeric, 1–8.
        for bad: Any in [[String](), ["mac.example:47123"], ["203.0.113.10"], Array(repeating: "203.0.113.10:47123", count: 9), [1]] {
            XCTAssertEqual(reason(validate(answer(offer: offer) { $0["candidates"] = bad }, offer)), .answerCandidates)
        }
        // Not base64url JSON.
        for bad in ["", "not base64!", "W10", StudioDirectBase64URL.encode(Data("[1]".utf8))] {
            XCTAssertEqual(reason(validate(bad, offer)), .answerFormat, bad)
        }
    }

    func testSignalingReplyHeader() {
        func reply(_ text: String) -> Data { Data(text.utf8) }
        XCTAssertEqual(StudioDirectAnswer.header(inResponse: reply(
            "HTTP/1.1 200 Connection Established\r\nStudio-Direct-Answer: eyJ2IjoxfQ\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")), "eyJ2IjoxfQ")
        XCTAssertEqual(StudioDirectAnswer.header(inResponse: reply("HTTP/1.1 200 OK\r\nstudio-direct-answer:  abcd_-\r\n\r\n")), "abcd_-")
        for bad in ["HTTP/1.1 403 Forbidden\r\nStudio-Direct-Answer: abc\r\n\r\n",
                    "HTTP/1.1 200 Connection Established\r\nContent-Length: 0\r\n\r\n",
                    "HTTP/1.1 200 Connection Established\r\nStudio-Direct-Answer: abc\r\nStudio-Direct-Answer: abc\r\n\r\n",
                    "HTTP/1.1 200 Connection Established\r\nStudio-Direct-Answer: a+b/c=\r\n\r\n",
                    "HTTP/1.1 200 Connection Established\r\nStudio-Direct-Answer: abc\r\n",
                    "HTTP/1.0 200 Connection Established\r\nStudio-Direct-Answer: abc\r\n\r\n"] {
            XCTAssertNil(StudioDirectAnswer.header(inResponse: reply(bad)), bad)
        }
    }

    // MARK: STUN

    private func bytes(_ hex: String) -> Data { StudioDirectHex.decode(hex.replacingOccurrences(of: " ", with: ""))! }
    private let transaction: [UInt8] = [0xb7, 0xe7, 0xa7, 0x01, 0xbc, 0x34, 0xd6, 0x86, 0xfa, 0x87, 0xdf, 0xae]

    func testSTUNBindingRequest() throws {
        let request = try XCTUnwrap(StudioDirectSTUN.request(transactionID: transaction))
        XCTAssertEqual(request, bytes("0001 0000 2112a442 b7e7a701 bc34d686 fa87dfae"))
        XCTAssertNil(StudioDirectSTUN.request(transactionID: Array(transaction.prefix(11))))
    }

    /// RFC 5769 §2.2 and §2.3 sample responses (SOFTWARE, XOR-MAPPED-ADDRESS,
    /// MESSAGE-INTEGRITY, FINGERPRINT); only XOR-MAPPED-ADDRESS is used.
    func testSTUNXORMappedAddressRFC5769Vectors() throws {
        let ipv4 = bytes("0101 003c 2112a442 b7e7a701 bc34d686 fa87dfae 8022 000b 74657374 20766563 746f7220"
            + " 0020 0008 0001a147 e112a643 0008 0014 2b91f599 fd9e90c3 8c7489f9 2af9ba53 f06be7d7 8028 0004 c07d4c96")
        let mapped4 = try XCTUnwrap(StudioDirectSTUN.mappedAddress(in: ipv4, transactionID: transaction))
        XCTAssertEqual(mapped4.family, .v4); XCTAssertEqual(mapped4.text, "192.0.2.1:32853")
        let ipv6 = bytes("0101 0048 2112a442 b7e7a701 bc34d686 fa87dfae 8022 000b 74657374 20766563 746f7220"
            + " 0020 0014 0002a147 0113a9fa a5d3f179 bc25f4b5 bed2b9d9"
            + " 0008 0014 a382954e 4be67bf1 1784c97c 8292c275 bfe3ed41 8028 0004 c8fb0b4c")
        let mapped6 = try XCTUnwrap(StudioDirectSTUN.mappedAddress(in: ipv6, transactionID: transaction))
        XCTAssertEqual(mapped6.family, .v6); XCTAssertEqual(mapped6.text, "[2001:db8:1234:5678:11:2233:4455:6677]:32853")

        var otherTransaction = transaction; otherTransaction[11] ^= 1
        XCTAssertNil(StudioDirectSTUN.mappedAddress(in: ipv4, transactionID: otherTransaction))
        var errorResponse = ipv4; errorResponse[1] = 0x11
        XCTAssertNil(StudioDirectSTUN.mappedAddress(in: errorResponse, transactionID: transaction))
        var wrongCookie = ipv4; wrongCookie[4] = 0
        XCTAssertNil(StudioDirectSTUN.mappedAddress(in: wrongCookie, transactionID: transaction))
        XCTAssertNil(StudioDirectSTUN.mappedAddress(in: ipv4.prefix(ipv4.count - 4), transactionID: transaction), "Length mismatch")
        var overrun = ipv4; overrun[22] = 0x00; overrun[23] = 0xff
        XCTAssertNil(StudioDirectSTUN.mappedAddress(in: overrun, transactionID: transaction), "Attribute runs past the message")
        XCTAssertNil(StudioDirectSTUN.mappedAddress(in: bytes("0101 0000 2112a442 b7e7a701 bc34d686 fa87dfae"), transactionID: transaction))
    }

    func testSTUNXORRoundTripForAnyAddress() throws {
        // XOR-MAPPED-ADDRESS for 203.0.113.7:61000 built by hand from the RFC 5389 rules.
        let port = UInt16(61000) ^ 0x2112, address: [UInt8] = [203, 0, 113, 7]
        let xored = zip(address, StudioDirectSTUN.cookie).map { $0 ^ $1 }
        let message = Data([0x01, 0x01, 0x00, 0x0c] + StudioDirectSTUN.cookie + transaction
            + [0x00, 0x20, 0x00, 0x08, 0x00, 0x01, UInt8(port >> 8), UInt8(port & 0xff)] + xored)
        XCTAssertEqual(StudioDirectSTUN.mappedAddress(in: message, transactionID: transaction)?.text, "203.0.113.7:61000")
    }

    // MARK: Candidates

    func testCandidateParsingAndFormatting() throws {
        for (text, family) in [("192.0.2.1:4000", StudioDirectCandidate.Family.v4), ("0.0.0.0:1", .v4), ("255.255.255.255:65535", .v4),
                               ("[2001:db8::1]:4000", .v6), ("[::1]:1", .v6), ("[2001:db8:1234:5678:11:2233:4455:6677]:32853", .v6)] {
            let candidate = try XCTUnwrap(StudioDirectCandidate(text), text)
            XCTAssertEqual(candidate.family, family); XCTAssertEqual(candidate.text, text)
            XCTAssertEqual(StudioDirectCandidate(candidate.text), candidate)
            _ = candidate.endpoint
        }
        XCTAssertEqual(StudioDirectCandidate("[2001:0DB8:0:0:0:0:0:1]:4000")?.text, "[2001:db8::1]:4000")
        for bad in ["192.0.2.1", "192.0.2.1:0", "192.0.2.1:65536", "192.0.2.1:04000", "192.0.2.01:4000", "192.0.2.256:4000",
                    "1.2.3:4", "1.2.3.4.5:6", "example.com:443", "[fe80::1%en0]:4000", "2001:db8::1:4000", "[2001:db8::1]",
                    "[]:1", "[2001:db8::g]:1", " 192.0.2.1:4000", "192.0.2.1:+80", "192.0.2.1:4000 ", "[192.0.2.1]:4000", ""] {
            XCTAssertNil(StudioDirectCandidate(bad), bad)
        }
        XCTAssertNil(StudioDirectCandidate(address: [1, 2, 3], port: 1))
        XCTAssertNil(StudioDirectCandidate(address: [1, 2, 3, 4], port: 0))
    }

    func testHostCandidateClassification() throws {
        func v6(_ text: String) throws -> [UInt8] { try XCTUnwrap(StudioDirectCandidate("[\(text)]:1")).address }
        XCTAssertTrue(StudioDirectCandidate.isPrivateIPv4([10, 1, 2, 3]))
        XCTAssertTrue(StudioDirectCandidate.isPrivateIPv4([172, 16, 0, 1])); XCTAssertTrue(StudioDirectCandidate.isPrivateIPv4([172, 31, 9, 9]))
        XCTAssertTrue(StudioDirectCandidate.isPrivateIPv4([192, 168, 100, 57]))
        for other: [UInt8] in [[172, 32, 0, 1], [8, 8, 8, 8], [127, 0, 0, 1], [169, 254, 1, 1], [100, 64, 0, 1]] {
            XCTAssertFalse(StudioDirectCandidate.isPrivateIPv4(other), "\(other)")
        }
        XCTAssertTrue(StudioDirectCandidate.isGlobalIPv6(try v6("2001:db8::5")))
        XCTAssertTrue(StudioDirectCandidate.isGlobalIPv6(try v6("2a02:1a10::57")))
        for other in ["fe80::1", "febf::1", "fc00::1", "fd12:3456::1", "::1", "::", "ff02::1", "::ffff:192.0.2.1"] {
            XCTAssertFalse(StudioDirectCandidate.isGlobalIPv6(try v6(other)), other)
        }
    }

    func testOfferAndDialOrder() throws {
        func c(_ text: String) throws -> StudioDirectCandidate { try XCTUnwrap(StudioDirectCandidate(text)) }
        let mapped = try c("198.51.100.4:50000")
        let ipv6 = try (1...7).map { try c("[2001:db8::\($0)]:50000") }
        let lan = try [c("192.168.1.20:50000"), c("10.0.0.2:50000"), c("172.16.0.2:50000")]
        let offer = StudioDirectCandidate.offer(publicIPv4: mapped, ipv6: ipv6, privateIPv4: lan)
        XCTAssertEqual(offer.map(\.text), [mapped.text] + ipv6.prefix(5).map(\.text) + lan.prefix(2).map(\.text))
        XCTAssertEqual(StudioDirectCandidate.offer(publicIPv4: nil, ipv6: [], privateIPv4: [lan[0], lan[0]]), [lan[0]])
        XCTAssertEqual(StudioDirectCandidate.offer(publicIPv4: lan[0], ipv6: [], privateIPv4: [lan[0]]), [lan[0]], "No NAT: one candidate")

        let answer = try [c("203.0.113.10:47123"), c("[2001:db8::57]:47123"), c("192.168.100.57:47123"), c("203.0.113.10:47123")]
        let home: ([UInt8]) -> Bool = { _ in true }
        XCTAssertEqual(StudioDirectCandidate.dialOrder(answer, offered: offer, isOnLink: home).map(\.text),
                       ["[2001:db8::57]:47123", "203.0.113.10:47123", "192.168.100.57:47123"], "IPv6 first, no duplicates")
        XCTAssertEqual(StudioDirectCandidate.dialOrder(answer, offered: [mapped], isOnLink: home).map(\.text),
                       ["203.0.113.10:47123", "192.168.100.57:47123"], "No IPv6 offered: the Mac never allowlisted ours")
    }

    // MARK: Dialing

    private func candidate(_ text: String) throws -> StudioDirectCandidate { try XCTUnwrap(StudioDirectCandidate(text)) }

    func testLocalScopeIPv4Classification() {
        for local: [UInt8] in [[10, 0, 0, 7], [172, 16, 0, 1], [172, 31, 255, 255], [192, 168, 100, 57], [100, 64, 0, 1],
                               [100, 127, 255, 254], [169, 254, 3, 4], [127, 0, 0, 1]] {
            XCTAssertTrue(StudioDirectCandidate.isLocalScopeIPv4(local), "\(local)")
        }
        for global: [UInt8] in [[100, 63, 255, 255], [100, 128, 0, 1], [172, 32, 0, 1], [203, 0, 113, 10], [8, 8, 8, 8], [192, 169, 0, 1]] {
            XCTAssertFalse(StudioDirectCandidate.isLocalScopeIPv4(global), "\(global)")
        }
        XCTAssertFalse(StudioDirectCandidate.isLocalScopeIPv4([10, 0, 0]))
    }

    func testLANAndCGNATCandidatesAreDialedOnlyWhenOnLink() throws {
        let offer = try [candidate("198.51.100.4:50000"), candidate("[2001:db8::4]:50002"), candidate("172.20.10.2:50000")]
        let answer = try [candidate("[2001:db8::57]:47123"), candidate("203.0.113.10:47123"), candidate("192.168.100.57:47123"),
                          candidate("100.72.1.9:47123"), candidate("10.0.0.5:47123")]
        // Away from home (an iPhone hotspot): none of the Mac's LAN-scope addresses is on our subnets.
        var asked: [[UInt8]] = []
        let away = StudioDirectCandidate.dialOrder(answer, offered: offer, isOnLink: { asked.append($0); return false })
        XCTAssertEqual(away.map(\.text), ["[2001:db8::57]:47123", "203.0.113.10:47123"])
        XCTAssertEqual(asked, [[192, 168, 100, 57], [100, 72, 1, 9], [10, 0, 0, 5]], "Every LAN-scope candidate is checked; public ones never are")
        // At home the Mac's LAN subnet is on-link: one LAN dial, the first on-link one.
        let home = StudioDirectCandidate.dialOrder(answer, offered: offer, isOnLink: { $0[0] == 192 || $0[0] == 10 })
        XCTAssertEqual(home.map(\.text), ["[2001:db8::57]:47123", "203.0.113.10:47123", "192.168.100.57:47123"])
        // A CGNAT-only Mac address is dialed only when that subnet is ours too.
        let cgnat = try [candidate("100.72.1.9:47123")]
        XCTAssertEqual(StudioDirectCandidate.dialOrder(cgnat, offered: offer, isOnLink: { _ in false }), [])
        XCTAssertEqual(StudioDirectCandidate.dialOrder(cgnat, offered: offer, isOnLink: { _ in true }).map(\.text), ["100.72.1.9:47123"])
        // A non-global IPv6 is never dialed.
        XCTAssertEqual(StudioDirectCandidate.dialOrder(try [candidate("[fd00::57]:47123"), candidate("[fe80::1]:47123")],
                                                       offered: offer, isOnLink: { _ in true }), [])
        // The production check is StudioRouteRace's on-link helper.
        let loopback: [UInt8] = [127, 0, 0, 1]
        XCTAssertEqual(StudioDirectCandidate.onLinkNow()(loopback), StudioRouteRace.isOnLink(loopback, subnets: StudioRouteRace.interfaceSubnets()))
        XCTAssertFalse(StudioDirectCandidate.onLinkNow()([192, 0, 2, 200]), "TEST-NET-1 is never a local subnet")
    }

    func testEachFamilyDialsFromItsOwnLocalPort() throws {
        let ports = StudioDirectLocalPorts(ipv4: 50000, ipv6: 50002, lan: 50004)
        let order = try [candidate("[2001:db8::57]:47123"), candidate("203.0.113.10:47123"), candidate("192.168.100.57:47123")]
        let plan = StudioDirectCandidate.dialPlan(order, ports: ports)
        XCTAssertEqual(plan.map(\.candidate), order, "Happy-eyeballs order is kept")
        XCTAssertEqual(plan.map(\.localPort), [50002, 50000, 50004],
                       "IPv6 uses its own offered port, the public IPv4 keeps the STUN-mapped port, a LAN dial a third")
        XCTAssertEqual(Set(plan.map(\.localPort)).count, plan.count, "No two dials ever share a local port")
        // Whatever the answer holds, dialOrder yields at most one dial per kind, so ports stay distinct.
        let crowded = try [candidate("[2001:db8::57]:1"), candidate("[2001:db8::58]:1"), candidate("203.0.113.10:1"),
                           candidate("203.0.113.11:1"), candidate("192.168.1.2:1"), candidate("10.1.1.1:1")]
        let offered = try [candidate("198.51.100.4:50000"), candidate("[2001:db8::4]:50002")]
        let crowdedPlan = StudioDirectCandidate.dialPlan(StudioDirectCandidate.dialOrder(crowded, offered: offered, isOnLink: { _ in true }), ports: ports)
        XCTAssertEqual(crowdedPlan.map(\.candidate.text), ["[2001:db8::57]:1", "203.0.113.10:1", "192.168.1.2:1"])
        XCTAssertEqual(Set(crowdedPlan.map(\.localPort)).count, 3)
    }

    func testLocalPortsAreReservedDistinct() {
        var supply: [UInt16?] = [50000, 50000, 0, 50002, 50000, 50004]
        let ports = StudioDirectLocalPorts.reserve { supply.isEmpty ? nil : supply.removeFirst() }
        XCTAssertEqual(ports, StudioDirectLocalPorts(ipv4: 50000, ipv6: 50002, lan: 50004))
        var same: [UInt16?] = Array(repeating: 50000, count: 20)
        XCTAssertNil(StudioDirectLocalPorts.reserve { same.isEmpty ? nil : same.removeFirst() }, "Never two dials on one port")
        XCTAssertEqual(same.count, 12, "Gives up after eight tries")
        XCTAssertNil(StudioDirectLocalPorts.reserve { nil })
        // The real reservation on this host: three distinct, nonzero ports.
        let real = StudioDirectLocalPorts.reserve()
        XCTAssertNotNil(real)
        if let real { XCTAssertEqual(Set([real.ipv4, real.ipv6, real.lan]).count, 3); XCTAssertFalse([real.ipv4, real.ipv6, real.lan].contains(0)) }
    }

    func testHostCandidatesCarryTheirFamilysPort() {
        let host = StudioDirectCandidate.hostCandidates(ipv4Port: 41000, ipv6Port: 42000)
        XCTAssertTrue(host.ipv4.allSatisfy { $0.family == .v4 && $0.port == 41000 && StudioDirectCandidate.isPrivateIPv4($0.address) })
        XCTAssertTrue(host.ipv6.allSatisfy { $0.family == .v6 && $0.port == 42000 && StudioDirectCandidate.isGlobalIPv6($0.address) })
    }

    // MARK: Ready link

    func testReadyLinkSurvivesPathChurn() throws {
        // IPv4 link from an iPhone hotspot: the offer listed 172.20.10.2.
        let offered4 = try [candidate("198.51.100.4:50000"), candidate("172.20.10.2:50000"), candidate("[2001:db8:1:2::5]:50002")]
        let reordered = try [candidate("10.20.30.40:1"), candidate("172.20.10.2:1"), candidate("[2001:db8:9::1]:1")]
        XCTAssertEqual(StudioDirectCandidate.localAddressRemains(family: .v4, offered: offered4, current: reordered), true,
                       "A new interface or order keeps the link")
        XCTAssertEqual(StudioDirectCandidate.localAddressRemains(family: .v4, offered: offered4, current: try [candidate("172.20.10.3:1")]), false)
        XCTAssertEqual(StudioDirectCandidate.localAddressRemains(family: .v4, offered: offered4, current: []), false)
        XCTAssertNil(StudioDirectCandidate.localAddressRemains(family: .v4, offered: try [candidate("198.51.100.4:50000")], current: []),
                     "No local IPv4 offered: nothing to compare, the link is kept")
        // IPv6 by /64: a rotated temporary address keeps the link; a new prefix does not.
        XCTAssertEqual(StudioDirectCandidate.localAddressRemains(family: .v6, offered: offered4,
                                                                 current: try [candidate("[2001:db8:1:2:abcd::99]:1")]), true)
        XCTAssertEqual(StudioDirectCandidate.localAddressRemains(family: .v6, offered: offered4,
                                                                 current: try [candidate("[2001:db8:1:3::5]:1"), candidate("172.20.10.2:1")]), false)
        XCTAssertNil(StudioDirectCandidate.localAddressRemains(family: .v6, offered: try [candidate("172.20.10.2:1")], current: []))

        // The watch: churn and unknowns keep; a missing address waits out the grace, then drops.
        var watch = StudioDirectPathWatch()
        XCTAssertEqual(watch.observe(addressRemains: true, now: 100), .keep)
        XCTAssertEqual(watch.observe(addressRemains: nil, now: 101), .keep)
        XCTAssertEqual(watch.observe(addressRemains: false, now: 102), .recheck(after: StudioDirectPathWatch.grace))
        XCTAssertEqual(watch.observe(addressRemains: false, now: 103), .recheck(after: StudioDirectPathWatch.grace - 1))
        XCTAssertEqual(watch.observe(addressRemains: true, now: 104), .keep, "A blip that comes back keeps the link")
        XCTAssertNil(watch.missingSince)
        XCTAssertEqual(watch.observe(addressRemains: false, now: 110), .recheck(after: StudioDirectPathWatch.grace))
        XCTAssertEqual(watch.observe(addressRemains: false, now: 110 + StudioDirectPathWatch.grace), .drop)
        XCTAssertEqual(StudioDirectPathWatch.grace, 3)
    }

    func testSilentStreamsCountOnlyOnATrustedLinkAfterFifteenSeconds() {
        var health = StudioDirectStreamHealth()
        // Before the first 200 the Mac holds every stream but one: silence proves nothing.
        for _ in 0..<10 { XCTAssertFalse(health.ended(replied: false, age: 60)) }
        XCTAssertEqual(health.silent, 0)
        health.answered(granted: false)
        XCTAssertFalse(health.trusted, "Another status (502, 403) is an answer, not trust")
        health.answered(granted: true)
        XCTAssertTrue(health.trusted)
        // Streams their owner closed sooner than 15 s never count.
        for _ in 0..<10 { XCTAssertFalse(health.ended(replied: false, age: StudioDirectStreamHealth.silentAfter - 0.1)) }
        XCTAssertEqual(health.silent, 0)
        XCTAssertFalse(health.ended(replied: false, age: 15))
        XCTAssertFalse(health.ended(replied: false, age: 40))
        XCTAssertEqual(health.silent, 2)
        XCTAssertFalse(health.ended(replied: true, age: 1), "Any reply clears the count")
        XCTAssertEqual(health.silent, 0)
        XCTAssertFalse(health.ended(replied: false, age: 16)); XCTAssertFalse(health.ended(replied: false, age: 16))
        health.answered(granted: false)
        XCTAssertEqual(health.silent, 0, "A status line on another stream clears it too")
        XCTAssertFalse(health.ended(replied: false, age: 16)); XCTAssertFalse(health.ended(replied: false, age: 16))
        XCTAssertTrue(health.ended(replied: false, age: 16), "Three silent streams in a row demote the link")
        XCTAssertEqual(StudioDirectStreamHealth.limit, 3)
        XCTAssertEqual(StudioDirectStreamHealth.silentAfter, 15)
    }

    func testStatusLinePrefix() {
        XCTAssertEqual(StudioDirectStatusLine.isGranted(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)), true)
        XCTAssertEqual(StudioDirectStatusLine.isGranted(Data("HTTP/1.1 200".utf8)), true)
        XCTAssertEqual(StudioDirectStatusLine.isGranted(Data("HTTP/1.1 502 Bad Gateway\r\n\r\n".utf8)), false)
        XCTAssertEqual(StudioDirectStatusLine.isGranted(Data("HTTP/1.0 200 OK\r\n".utf8)), false)
        XCTAssertNil(StudioDirectStatusLine.isGranted(Data("HTTP/1.1 20".utf8)), "Not decided before 12 bytes")
        XCTAssertNil(StudioDirectStatusLine.isGranted(Data()))
        XCTAssertEqual(StudioDirectStatusLine.isGranted(Data("xxHTTP/1.1 200 OK".utf8).dropFirst(2)), true, "A Data slice works too")
    }

    // MARK: Offer

    func testOfferEncoding() throws {
        let candidates = try ["203.0.113.5:51000", "[2001:db8::5]:51000", "10.0.0.7:51000"].map { try XCTUnwrap(StudioDirectCandidate($0)) }
        let offer = try XCTUnwrap(StudioDirectOffer(candidates: candidates, nonce: nonce))
        XCTAssertEqual(offer.json, "{\"v\":1,\"nonce\":\"\(nonce)\",\"candidates\":[\"203.0.113.5:51000\",\"[2001:db8::5]:51000\",\"10.0.0.7:51000\"]}")
        XCTAssertTrue(StudioDirectBase64URL.isWellFormed(offer.encoded, limit: 2048))
        XCTAssertFalse(offer.encoded.contains("="))
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StudioDirectBase64URL.decode(offer.encoded))) as? [String: Any])
        XCTAssertEqual(Set(decoded.keys), ["v", "nonce", "candidates"])
        XCTAssertEqual(decoded["v"] as? Int, 1); XCTAssertEqual(decoded["nonce"] as? String, nonce)
        XCTAssertEqual(decoded["candidates"] as? [String], candidates.map(\.text))
        XCTAssertEqual(String(decoding: offer.request(authorization: "Basic internal"), as: UTF8.self),
            "CONNECT direct.studio.invalid:1 HTTP/1.1\r\nHost: direct.studio.invalid:1\r\nProxy-Authorization: Basic internal\r\nStudio-Direct-Offer: \(offer.encoded)\r\n\r\n")

        XCTAssertNil(StudioDirectOffer(candidates: [], nonce: nonce))
        XCTAssertNil(StudioDirectOffer(candidates: Array(repeating: candidates[0], count: 9), nonce: nonce))
        XCTAssertNil(StudioDirectOffer(candidates: candidates, nonce: nonce.uppercased()))
        XCTAssertNil(StudioDirectOffer(candidates: candidates, nonce: "0011"))
        let random = try XCTUnwrap(StudioDirectOffer(candidates: candidates))
        XCTAssertTrue(StudioDirectHex.isLowercase(random.nonce, length: 32))
        XCTAssertNotEqual(random.nonce, try XCTUnwrap(StudioDirectOffer(candidates: candidates)).nonce)
        // Eight of the longest IPv6 candidates still fit one 2048-byte header line.
        let longest = try XCTUnwrap(StudioDirectCandidate("[2001:db8:ffff:ffff:ffff:ffff:ffff:ffff]:65535"))
        XCTAssertNotNil(StudioDirectOffer(candidates: Array(repeating: longest, count: 8), nonce: nonce))
    }

    func testBase64URL() {
        XCTAssertEqual(StudioDirectBase64URL.encode(Data([0xfb, 0xff, 0xbf])), "-_-_")
        XCTAssertEqual(StudioDirectBase64URL.encode(Data("{\"v\":1}".utf8)), "eyJ2IjoxfQ")
        XCTAssertEqual(StudioDirectBase64URL.decode("-_-_"), Data([0xfb, 0xff, 0xbf]))
        XCTAssertEqual(StudioDirectBase64URL.decode("eyJ2IjoxfQ"), Data("{\"v\":1}".utf8))
        for bad in ["", "a", "abcde", "ab+c", "ab/c", "ab=", "ab c"] { XCTAssertNil(StudioDirectBase64URL.decode(bad), bad) }
        XCTAssertFalse(StudioDirectBase64URL.isWellFormed(String(repeating: "A", count: 2049), limit: 2048))
        XCTAssertTrue(StudioDirectBase64URL.isWellFormed(String(repeating: "A", count: 2048), limit: 2048))
    }

    // MARK: Relay admission

    private func route(secret: String? = nil) throws -> StudioRemoteAccess {
        let object: [String: Any] = ["schema_version": 2, "proxy_host": "studio.example.com", "proxy_port": 443,
            "username": "synthetic-client-0001", "secret": secret ?? self.secret,
            "controller_address": "https://192.168.1.10:9443", "controller_certificate_sha256": String(repeating: "b", count: 64),
            "printer_host": "192.168.1.11", "printer_serial_sha256": String(repeating: "c", count: 64)]
        return try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: object))
    }
    private func header(_ target: String, auth: String, extra: String = "") -> Data {
        Data("CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\nProxy-Authorization: \(auth)\r\n\(extra)\r\n".utf8)
    }

    func testSignalingTargetIsAdmittedOnlyForTheInternalClient() throws {
        let route = try route(), local = "Basic local-only", inner = "Basic internal-only"
        let target = StudioDirectLink.signalingTarget, offer = "eyJ2IjoxfQ"
        let request = try XCTUnwrap(StudioWebSocketAdmission.request(header(target, auth: inner, extra: "Studio-Direct-Offer: \(offer)\r\n"),
                                                                     authorization: local, route: route, signaling: inner))
        XCTAssertEqual(String(decoding: request, as: UTF8.self),
            "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\nProxy-Authorization: \(StudioWebSocketProxy.authorization(route.username, route.secret))\r\nStudio-Direct-Offer: \(offer)\r\n\r\n")
        XCTAssertTrue(StudioWebSocketAdmission.isSignaling(request))
        // URLSession / Network.framework clients hold only the local credential.
        XCTAssertNil(StudioWebSocketAdmission.request(header(target, auth: local, extra: "Studio-Direct-Offer: \(offer)\r\n"),
                                                      authorization: local, route: route, signaling: inner))
        // A proxy without an internal client never admits it.
        XCTAssertNil(StudioWebSocketAdmission.request(header(target, auth: inner, extra: "Studio-Direct-Offer: \(offer)\r\n"),
                                                      authorization: local, route: route))
        // The offer must be present, base64url only and at most 2048 bytes.
        for extra in ["", "Studio-Direct-Offer: a+b/\r\n", "Studio-Direct-Offer: \(offer)=\r\n",
                      "Studio-Direct-Offer: \(String(repeating: "A", count: 2049))\r\n",
                      "Studio-Direct-Offer: \(offer)\r\nStudio-Direct-Offer: \(offer)\r\n",
                      "Studio-Direct-Offer: \(offer)\r\nContent-Length: 0\r\n"] {
            XCTAssertNil(StudioWebSocketAdmission.request(header(target, auth: inner, extra: extra),
                                                          authorization: local, route: route, signaling: inner), extra)
        }
        XCTAssertNotNil(StudioWebSocketAdmission.request(header(target, auth: inner, extra: "Studio-Direct-Offer: \(String(repeating: "A", count: 2048))\r\n"),
                                                         authorization: local, route: route, signaling: inner))
        XCTAssertNil(StudioWebSocketAdmission.request(Data("CONNECT \(target) HTTP/1.1\r\nHost: 192.168.1.10:9443\r\nProxy-Authorization: \(inner)\r\nStudio-Direct-Offer: \(offer)\r\n\r\n".utf8),
                                                      authorization: local, route: route, signaling: inner))
        for other in ["direct.studio.invalid:2", "direct.studio.invalid:443", "DIRECT.studio.invalid:1"] {
            XCTAssertNil(StudioWebSocketAdmission.request(header(other, auth: inner, extra: "Studio-Direct-Offer: \(offer)\r\n"),
                                                          authorization: local, route: route, signaling: inner), other)
        }
    }

    func testNormalTargetsKeepTheirAdmissionAndNeverForwardAnOffer() throws {
        let route = try route(), local = "Basic local-only", inner = "Basic internal-only"
        for target in route.permittedTargets {
            let plain = try XCTUnwrap(StudioWebSocketAdmission.request(header(target, auth: local), authorization: local, route: route))
            XCTAssertEqual(StudioWebSocketAdmission.request(header(target, auth: local), authorization: local, route: route, signaling: inner), plain)
            XCTAssertEqual(StudioWebSocketAdmission.request(header(target, auth: local, extra: "Studio-Direct-Offer: eyJ2IjoxfQ\r\n"),
                                                            authorization: local, route: route, signaling: inner), plain,
                           "Other headers, the offer included, are still dropped")
            XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("Studio-Direct-Offer"))
            XCTAssertFalse(StudioWebSocketAdmission.isSignaling(plain))
            XCTAssertNil(StudioWebSocketAdmission.request(header(target, auth: inner), authorization: local, route: route, signaling: inner),
                         "The internal credential opens only the signaling target")
        }
        for target in ["192.168.1.11:22", "8.8.8.8:443", "localhost:9443"] {
            XCTAssertNil(StudioWebSocketAdmission.request(header(target, auth: local), authorization: local, route: route, signaling: inner))
        }
    }

    // MARK: Link policy

    func testHostedTestsNeverStartADirectLink() throws {
        guard ProcessInfo.processInfo.environment["STUDIO_DIRECT_LINK"] != "1" else { throw XCTSkip("Direct link explicitly enabled") }
        XCTAssertFalse(StudioDirectLink.isEnabled)
        XCTAssertNil(StudioDirectLink.lease(for: try route(), signaler: .init(port: 1, authorization: "Basic internal-only")))
    }

    func testRetryDelaysAfterFailuresAndLosses() {
        XCTAssertEqual((1...6).map { StudioDirectLink.retryInterval(afterFailures: $0) }, [5, 15, 30, 30, 30, 30],
                       "One unlucky attempt keeps the relay for 5 s; never more than 30 s")
        XCTAssertEqual(StudioDirectLink.retryInterval(afterFailures: 0), 5)
        XCTAssertEqual(StudioDirectLink.retryDelay, 30)
        XCTAssertEqual(StudioDirectLink.retryInterval(afterLoss: .pathChange), 2, "A new network path retries once it settles")
        XCTAssertEqual(StudioDirectLink.retryInterval(afterLoss: .streamFailures), 30)
        XCTAssertEqual(StudioDirectLink.retryInterval(afterLoss: .quicFailed), 5)
        XCTAssertEqual(StudioDirectLink.retryInterval(afterLoss: .quicClosed), 5)
        // A trusted link that drops retries quickly; one the Mac never trusted backs off like a failed attempt.
        XCTAssertEqual(StudioDirectLink.retryInterval(afterLoss: .quicFailed, trusted: true, failures: 0), 5)
        XCTAssertEqual((1...4).map { StudioDirectLink.retryInterval(afterLoss: .quicFailed, trusted: false, failures: $0) }, [5, 15, 30, 30])
        XCTAssertEqual(StudioDirectLink.retryInterval(afterLoss: .pathChange, trusted: false, failures: 1), 5)
        XCTAssertEqual(StudioDirectLink.retryInterval(afterLoss: .streamFailures, trusted: true, failures: 0), 30)
        XCTAssertEqual(StudioDirectDialer.timeout, 10, "QUIC Retry on lossy cellular needs more than 5 s")
        XCTAssertEqual(StudioDirectDialer.stagger, 0.25)
        // New streams wait for a first attempt only; background retries never delay them.
        XCTAssertEqual(StudioDirectLink.streamWait(3, failures: 0, directOnly: false), 3)
        XCTAssertEqual(StudioDirectLink.streamWait(3, failures: 1, directOnly: false), 0)
        XCTAssertEqual(StudioDirectLink.streamWait(3, failures: 7, directOnly: false), 0)
        XCTAssertEqual(StudioDirectLink.streamWait(14, failures: 7, directOnly: true), 14, "Direct-only diagnostics always wait")
    }

    /// A ready group's failure arrives without a callback (verified against the
    /// Mac server): the link reads `state` and ends only for failed/cancelled.
    func testReadyGroupLossIsReadFromItsState() {
        XCTAssertEqual(StudioDirectLink.lossReason(.failed(.posix(.EINVAL))), .quicFailed)
        XCTAssertEqual(StudioDirectLink.lossReason(.failed(.posix(.ETIMEDOUT))), .quicFailed)
        XCTAssertEqual(StudioDirectLink.lossReason(.cancelled), .quicClosed)
        XCTAssertNil(StudioDirectLink.lossReason(.ready))
        XCTAssertNil(StudioDirectLink.lossReason(.setup))
        XCTAssertNil(StudioDirectLink.lossReason(.waiting(.posix(.ENETDOWN))), "A waiting path may recover; QUIC's idle timeout decides")
        XCTAssertEqual(StudioDirectLink.livenessInterval, 2)
    }

    // MARK: Owner's switch and re-pairing

    /// Turns the owner's switch off for one test (so no link can contact
    /// anything, whatever the environment says) and returns the restore step.
    private func switchDirectLinkOff() -> () -> Void {
        let defaults = UserDefaults.standard, key = StudioDirectLink.disabledKey
        let previous = defaults.object(forKey: key) as? Bool
        defaults.set(true, forKey: key)
        return { if let previous { defaults.set(previous, forKey: key) } else { defaults.removeObject(forKey: key) } }
    }
    /// Asks `lease` for a direct stream and expects the relay (no tunnel).
    private func expectRelay(_ lease: StudioDirectLink.Lease, _ message: String) async {
        let delivered = expectation(description: message)
        lease.tunnel(for: NWConnection(host: "127.0.0.1", port: 9, using: .tcp), queue: DispatchQueue(label: "test.direct.deliver")) { tunnel in
            XCTAssertNil(tunnel, message)
            delivered.fulfill()
        }
        await fulfillment(of: [delivered], timeout: 5)
    }

    /// Switched off while a proxy holds the link: no attempt starts, no stream
    /// rides it, and it stays idle (so the route reads relay).
    func testOffSwitchKeepsAHeldLinkIdleAndEveryStreamOnTheRelay() async throws {
        let restore = switchDirectLinkOff()
        defer { restore() }
        XCTAssertFalse(StudioDirectLink.isEnabled, "The owner's switch wins on every install")
        let route = try route()
        // A hold taken while the switch was still on.
        let lease = try XCTUnwrap(StudioDirectLink.lease(for: route, signaler: .init(port: 1, authorization: "Basic internal-only"),
                                                         enabled: true))
        StudioDirectLink.ownerSwitchDidChange()
        await expectRelay(lease, "A switched-off link grants no direct stream")
        XCTAssertEqual(lease.link.state, .idle, "No attempt starts while the switch is off")
        XCTAssertFalse(lease.link.retired)
        XCTAssertFalse(StudioDirectLink.isReady(username: route.username))
        lease.end()
    }

    /// A re-pairing (same pairing, new route) replaces the shared link and
    /// retires the old one at once; once its proxies let go nothing keeps it.
    func testRepairingRetiresTheReplacedLink() async throws {
        let restore = switchDirectLinkOff()
        defer { restore() }
        let signaler = StudioDirectLink.Signaler(port: 1, authorization: "Basic internal-only")
        var old: StudioDirectLink.Lease? = try XCTUnwrap(StudioDirectLink.lease(for: route(), signaler: signaler, enabled: true))
        var sharing: StudioDirectLink.Lease? = try XCTUnwrap(StudioDirectLink.lease(for: route(), signaler: signaler, enabled: true))
        XCTAssertTrue(old?.link === sharing?.link, "One link per pairing and route")
        let repaired = try XCTUnwrap(StudioDirectLink.lease(for: route(secret: String(repeating: "d", count: 64)),
                                                            signaler: signaler, enabled: true))
        XCTAssertFalse(repaired.link === old?.link)
        if let old { await expectRelay(old, "A retired link grants no direct stream") }
        XCTAssertEqual(old?.link.retired, true, "The replaced link ends at once")
        XCTAssertEqual(old?.link.state, .idle)
        XCTAssertFalse(repaired.link.retired)
        XCTAssertFalse(StudioDirectLink.isReady(username: try route().username))
        weak let released = old?.link
        old = nil; sharing = nil
        for _ in 0..<100 where released != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(released, "A replaced link is released once its proxies let go")
        repaired.end()
    }

    /// Readiness belongs to the pairing's current link: a replaced link that is
    /// lost (or retired) never clears the new link's readiness.
    func testOnlyThePairingsCurrentLinkChangesItsReadiness() {
        var names: Set<String> = ["pairing"]
        XCTAssertFalse(StudioDirectLink.updateReadiness(&names, username: "pairing", ready: false, current: false))
        XCTAssertEqual(names, ["pairing"], "A replaced link's loss leaves the new link ready")
        XCTAssertFalse(StudioDirectLink.updateReadiness(&names, username: "other", ready: true, current: false))
        XCTAssertEqual(names, ["pairing"])
        XCTAssertFalse(StudioDirectLink.updateReadiness(&names, username: "pairing", ready: true, current: true), "Already ready")
        XCTAssertTrue(StudioDirectLink.updateReadiness(&names, username: "pairing", ready: false, current: true))
        XCTAssertEqual(names, [])
        XCTAssertTrue(StudioDirectLink.updateReadiness(&names, username: "pairing", ready: true, current: true))
        XCTAssertEqual(names, ["pairing"])
    }

    /// After the last proxy ends nothing retries: Connection details reads idle
    /// (no "Trying again", the reason as earlier) instead of waiting forever.
    func testAFailedLinkNothingRetriesReadsIdle() {
        let failed = StudioDirectLink.State.failed(retryAfter: 0)
        XCTAssertEqual(StudioDirectLink.statusPhase(failed, retrying: true), .waiting)
        XCTAssertEqual(StudioDirectLink.statusPhase(failed, retrying: false), .idle)
        XCTAssertEqual(StudioDirectLink.statusPhase(.idle, retrying: true), .idle)
        XCTAssertEqual(StudioDirectLink.statusPhase(.attempting, retrying: false), .attempting)
        XCTAssertEqual(StudioDirectLink.statusPhase(.ready, retrying: false), .ready)
        let now = Date()
        var snapshot = StudioDirectLinkSnapshot()
        snapshot.phase = StudioDirectLink.statusPhase(failed, retrying: false)
        snapshot.attempts = 2; snapshot.lastAttemptAt = now.addingTimeInterval(-90); snapshot.lastResult = .failed
        snapshot.lastFailure = .quicTimeout
        let details = StudioConnectionDetails(route: .home, snapshot: snapshot, enabled: true)
        XCTAssertEqual(details.value(.directLink, now: now), "Not needed for a local connection")
        XCTAssertEqual(details.value(.reason, now: now), "Earlier: " + StudioConnectionDetails.plainText(.quicTimeout))
        XCTAssertFalse(details.ticks(.directLink))
    }

    // MARK: Connection details

    private final class ManualSchedule: @unchecked Sendable {
        var delays: [TimeInterval] = []
        var work: [@MainActor @Sendable () -> Void] = []
        @MainActor func runAll() { let pending = work; work.removeAll(); pending.forEach { $0() } }
    }
    private final class Clock: @unchecked Sendable { var now: TimeInterval = 1000 }
    private final class Delivered: @unchecked Sendable { var snapshots: [StudioDirectLinkSnapshot] = [] }

    func testSnapshotsReachTheMainActorCoalescedAtMostTwiceASecond() {
        let clock = Clock(), schedule = ManualSchedule(), delivered = Delivered()
        let coalescer = StudioDirectLinkStatusCoalescer(now: { clock.now }, schedule: { delay, work in
            schedule.delays.append(delay); schedule.work.append(work)
        }, deliver: { delivered.snapshots.append($0) })
        var snapshot = StudioDirectLinkSnapshot()
        snapshot.phase = .attempting; snapshot.attempts = 1
        coalescer.submit(snapshot)
        snapshot.openStreams = 2; coalescer.submit(snapshot)
        snapshot.phase = .ready; coalescer.submit(snapshot)
        XCTAssertEqual(schedule.delays, [0], "A burst costs one main-queue hop, right away")
        schedule.runAll()
        XCTAssertEqual(delivered.snapshots, [snapshot], "Only the latest snapshot is delivered")
        // Within half a second of a delivery the next one waits for the rest of it.
        clock.now += 0.2
        snapshot.openStreams = 3; coalescer.submit(snapshot)
        snapshot.openStreams = 4; coalescer.submit(snapshot)
        XCTAssertEqual(schedule.delays.count, 2)
        XCTAssertEqual(schedule.delays[1], 0.3, accuracy: 1e-9)
        clock.now += 0.3
        schedule.runAll()
        XCTAssertEqual(delivered.snapshots.last?.openStreams, 4); XCTAssertEqual(delivered.snapshots.count, 2)
        // After a quiet second it is immediate again.
        clock.now += 1
        coalescer.submit(snapshot)
        XCTAssertEqual(schedule.delays.last, 0)
        XCTAssertEqual(StudioDirectLinkStatusCoalescer.minimumInterval, 0.5)
    }

    func testStatusStorePublishesOnlyChanges() {
        let status = StudioDirectLinkStatus()
        var changes = 0
        let observation = status.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        status.apply(StudioDirectLinkSnapshot())
        XCTAssertEqual(changes, 0, "An equal snapshot is not a SwiftUI update")
        var ready = StudioDirectLinkSnapshot(); ready.phase = .ready; ready.family = .v4
        status.apply(ready); status.apply(ready)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(status.snapshot, ready)
    }

    func testCoalescerDeliversToTheSharedStatusOnTheMainQueue() async {
        var snapshot = StudioDirectLinkSnapshot()
        snapshot.phase = .waiting; snapshot.attempts = 41; snapshot.lastFailure = .quicTimeout
        StudioDirectLinkStatus.coalescer.submit(snapshot)
        for _ in 0..<100 where StudioDirectLinkStatus.shared.snapshot != snapshot { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(StudioDirectLinkStatus.shared.snapshot, snapshot)
        StudioDirectLinkStatus.coalescer.submit(StudioDirectLinkSnapshot())
        for _ in 0..<100 where StudioDirectLinkStatus.shared.snapshot != StudioDirectLinkSnapshot() { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(StudioDirectLinkStatus.shared.snapshot, StudioDirectLinkSnapshot())
    }

    func testConnectionDetailsInPlainWords() {
        let now = Date(timeIntervalSince1970: 1_793_600_000)
        typealias Row = StudioConnectionDetails.Row
        XCTAssertEqual(Row.allCases.map(\.accessibilityIdentifier), ["connection.details.route", "connection.details.directLink",
                                                                     "connection.details.lastAttempt", "connection.details.reason"])
        XCTAssertEqual(Row.allCases.map(\.title), ["Route", "Direct link", "Last attempt", "Reason"])

        let fresh = StudioConnectionDetails(route: nil, snapshot: StudioDirectLinkSnapshot(), enabled: true)
        XCTAssertEqual(Row.allCases.map { fresh.value($0, now: now) }, ["Not connected", "Not in use", "None yet", "None"])
        XCTAssertFalse(Row.allCases.contains { fresh.ticks($0) }, "Nothing redraws with the clock")
        XCTAssertEqual(StudioConnectionDetails(route: .home, snapshot: StudioDirectLinkSnapshot(), enabled: true).value(.directLink, now: now),
                       "Not needed for a local connection")
        let off = StudioConnectionDetails(route: .macRelay, snapshot: StudioDirectLinkSnapshot(), enabled: false)
        XCTAssertEqual(off.value(.route, now: now), "Non-local connection via Companion relay")
        XCTAssertEqual(off.value(.directLink, now: now), "Off")
        XCTAssertEqual(off.value(.reason, now: now), "Direct connection is off, so the relay is used")
        XCTAssertEqual(StudioConnectionDetails(route: .home, snapshot: StudioDirectLinkSnapshot(), enabled: false).value(.reason, now: now), "None")

        var ready = StudioDirectLinkSnapshot()
        ready.phase = .ready; ready.family = .v6; ready.trusted = true; ready.attempts = 2
        ready.lastAttemptAt = now.addingTimeInterval(-245); ready.readySince = now.addingTimeInterval(-243)
        ready.lastResult = .connected; ready.lastAttemptMs = 1430; ready.lastHandshakeMs = 240; ready.openStreams = 3
        ready.lastFailure = .quicTimeout
        let up = StudioConnectionDetails(route: .macDirect, snapshot: ready, enabled: true)
        XCTAssertEqual(up.value(.route, now: now), "Non-local connection via Companion")
        XCTAssertEqual(up.value(.directLink, now: now), "Connected over IPv6 for 4 min, 3 streams open")
        XCTAssertEqual(up.value(.lastAttempt, now: now), "Attempt 2, 4 min ago, connected in 1.4 s (handshake 240 ms)")
        XCTAssertEqual(up.value(.reason, now: now), "Earlier: Your computer couldn't be reached directly in time. This network may block it.")
        XCTAssertTrue(up.ticks(.directLink)); XCTAssertTrue(up.ticks(.lastAttempt)); XCTAssertFalse(up.ticks(.reason))

        var waiting = StudioDirectLinkSnapshot()
        waiting.phase = .waiting; waiting.attempts = 3; waiting.lastAttemptAt = now.addingTimeInterval(-20)
        waiting.lastResult = .failed; waiting.lastFailure = .answerMissing; waiting.retryAt = now.addingTimeInterval(12.4)
        let down = StudioConnectionDetails(route: .macRelay, snapshot: waiting, enabled: true)
        XCTAssertEqual(down.value(.directLink, now: now), "Not connected. Trying again in 12 s")
        XCTAssertEqual(down.value(.directLink, now: now.addingTimeInterval(12)), "Not connected. Trying again shortly")
        XCTAssertEqual(down.value(.lastAttempt, now: now), "Attempt 3, 20 s ago, didn't connect")
        XCTAssertEqual(down.value(.reason, now: now), "Your computer turned the direct connection down. It may be off or need an update.")

        var connecting = waiting; connecting.phase = .attempting; connecting.attempts = 4; connecting.lastAttemptAt = now
        let trying = StudioConnectionDetails(route: .macRelay, snapshot: connecting, enabled: true)
        XCTAssertEqual(trying.value(.directLink, now: now), "Connecting…")
        XCTAssertEqual(trying.value(.lastAttempt, now: now), "Attempt 4, 0 s ago, in progress")
        XCTAssertEqual(trying.value(.reason, now: now), "Earlier: Your computer turned the direct connection down. It may be off or need an update.")

        // Every reason code has words, and none of them is the bare code.
        let codes: [StudioDirectReason] = [.localPort, .noCandidates, .signalNoResponse, .answerMissing, .answerFormat, .answerKeys,
            .answerVersion, .answerNonce, .answerCertificate, .answerExpired, .answerCandidates, .answerTag, .noUsableCandidate,
            .quicTimeout, .quicTLS, .quicFailed, .quicClosed, .pathChange, .streamFailures]
        for code in codes {
            let words = StudioConnectionDetails.plainText(code)
            XCTAssertFalse(words.isEmpty); XCTAssertFalse(words.contains(code.rawValue), code.rawValue)
        }
        XCTAssertEqual(["0 s", "59 s", "1 min", "59 min", "1 h", "1 h 5 min"],
                       [0, 59.9, 60, 3599, 3600, 3900].map(StudioConnectionDetails.span))
        XCTAssertEqual(StudioConnectionDetails.span(-5), "0 s")
        XCTAssertEqual([0, 999, 1000, 1449].map(StudioConnectionDetails.milliseconds), ["0 ms", "999 ms", "1.0 s", "1.4 s"])
    }

    func testControllerTrustRequestIsTheNormalizedRelayRequest() throws {
        let route = try route(), local = "Basic local-only"
        let target = try XCTUnwrap(route.controllerTarget)
        XCTAssertEqual(target, "192.168.1.10:9443")
        XCTAssertTrue(route.permittedTargets.contains(target))
        let request = try XCTUnwrap(StudioWebSocketAdmission.controllerRequest(route: route))
        XCTAssertEqual(request, StudioWebSocketAdmission.request(header(target, auth: local), authorization: local, route: route),
                       "Exactly what a relay stream to the controller sends: the gateway's checks are unchanged")
        XCTAssertFalse(StudioWebSocketAdmission.isSignaling(request))
        XCTAssertTrue(String(decoding: request, as: UTF8.self).hasPrefix("CONNECT 192.168.1.10:9443 HTTP/1.1\r\n"))
    }

    func testReadinessIsPerPairingAndOffWithoutALink() throws {
        let route = try route()
        XCTAssertFalse(StudioDirectLink.isReady(username: route.username))
        XCTAssertFalse(StudioLANConnection().directLinkReady, "A home transport never rides the direct link")
        XCTAssertFalse(StudioLANConnection(remoteAccess: route).directLinkReady, "No link is ready in hosted tests")
        XCTAssertTrue(StudioLANConnection(remoteAccess: route).usesRemoteAccess)
    }

    func testLeafCertificatePinning() throws {
        let der = StudioControllerTestFixture.certificate
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
        let peer = try XCTUnwrap(trust)
        XCTAssertTrue(StudioDirectDialer.leafMatches(peer, certificateSHA256: StudioControllerConfiguration.sha256(der)))
        XCTAssertFalse(StudioDirectDialer.leafMatches(peer, certificateSHA256: String(repeating: "0", count: 64)))
        XCTAssertFalse(StudioDirectDialer.leafMatches(peer, certificateSHA256: StudioControllerConfiguration.sha256(der).uppercased()))
    }

    // MARK: Tunnel (loopback only)

    private final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data(), finished = false
        private var waits: [(Data, Bool, XCTestExpectation)] = []
        init(_ connection: NWConnection) { read(connection) }
        private func read(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] chunk, _, complete, error in
                lock.lock()
                if let chunk { data.append(chunk) }
                if complete || error != nil { finished = true }
                check(); lock.unlock()
                if !(complete || error != nil) { read(connection) }
            }
        }
        /// Fulfilled once everything received so far equals `text` (and EOF arrived, if asked).
        func expect(_ text: String, eof: Bool = false) -> XCTestExpectation {
            let expectation = XCTestExpectation(description: text)
            lock.lock(); waits.append((Data(text.utf8), eof, expectation)); check(); lock.unlock()
            return expectation
        }
        private func check() {
            waits.removeAll { want in
                guard data == want.0, !want.1 || finished else { return false }
                want.2.fulfill(); return true
            }
        }
    }
    private final class Accepted: @unchecked Sendable { var connection: NWConnection? }
    private func listen(_ queue: DispatchQueue, _ accepted: Accepted, _ arrived: XCTestExpectation) async throws -> (NWListener, NWEndpoint.Port) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let ready = expectation(description: "listener ready")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { connection in accepted.connection = connection; connection.start(queue: queue); arrived.fulfill() }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 5)
        return (listener, try XCTUnwrap(listener.port))
    }

    func testTunnelCarriesTheRequestBothWaysAndPassesEOF() async throws {
        let queue = DispatchQueue(label: "test.direct.tunnel")
        let local = Accepted(), mac = Accepted()
        let localArrived = expectation(description: "local accepted"), macArrived = expectation(description: "remote accepted")
        let (proxyListener, proxyPort) = try await listen(queue, local, localArrived)
        let (macListener, macPort) = try await listen(queue, mac, macArrived)
        defer { proxyListener.cancel(); macListener.cancel() }

        let client = NWConnection(host: "127.0.0.1", port: proxyPort, using: .tcp)
        client.start(queue: queue)
        defer { client.cancel() }
        let clientReader = Reader(client)
        await fulfillment(of: [localArrived], timeout: 5)
        let accepted = try XCTUnwrap(local.connection)
        // Stands in for a QUIC stream: any NWConnection carries the same pump.
        let remote = NWConnection(host: "127.0.0.1", port: macPort, using: .tcp)
        let released = expectation(description: "stream slot released"), finished = expectation(description: "owner finished")
        let status = expectation(description: "status reported once")
        let tunnel = StudioDirectTunnel(local: accepted, remote: remote, queue: queue, released: { replied in
            XCTAssertTrue(replied); released.fulfill()
        }, status: { granted in XCTAssertTrue(granted, "The gateway's 200 is reported"); status.fulfill() })
        queue.async { tunnel.start(request: Data("CONNECT x HTTP/1.1\r\n\r\n".utf8), pending: Data("early".utf8)) { finished.fulfill() } }
        await fulfillment(of: [macArrived], timeout: 5)
        let macSide = try XCTUnwrap(mac.connection)
        let macReader = Reader(macSide)

        await fulfillment(of: [macReader.expect("CONNECT x HTTP/1.1\r\n\r\nearly")], timeout: 5)
        macSide.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .idempotent)
        await fulfillment(of: [clientReader.expect("HTTP/1.1 200 Connection Established\r\n\r\n"), status], timeout: 5)
        client.send(content: Data("hello".utf8), contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        await fulfillment(of: [macReader.expect("CONNECT x HTTP/1.1\r\n\r\nearlyhello", eof: true)], timeout: 5)
        // After the client's EOF the other direction still finishes.
        macSide.send(content: Data("bye".utf8), contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        await fulfillment(of: [clientReader.expect("HTTP/1.1 200 Connection Established\r\n\r\nbye", eof: true), released, finished], timeout: 5)
        macSide.cancel()
    }

    func testClosingTheTunnelEndsBothSidesOnce() async throws {
        let queue = DispatchQueue(label: "test.direct.tunnel.close")
        let local = Accepted(), mac = Accepted()
        let localArrived = expectation(description: "local accepted"), macArrived = expectation(description: "remote accepted")
        let (proxyListener, proxyPort) = try await listen(queue, local, localArrived)
        let (macListener, macPort) = try await listen(queue, mac, macArrived)
        defer { proxyListener.cancel(); macListener.cancel() }
        let client = NWConnection(host: "127.0.0.1", port: proxyPort, using: .tcp)
        client.start(queue: queue)
        defer { client.cancel() }
        let clientReader = Reader(client)
        await fulfillment(of: [localArrived], timeout: 5)
        let released = expectation(description: "released once"), finished = expectation(description: "finished once")
        let noStatus = expectation(description: "no status without a reply"); noStatus.isInverted = true
        let tunnel = StudioDirectTunnel(local: try XCTUnwrap(local.connection), remote: NWConnection(host: "127.0.0.1", port: macPort, using: .tcp),
                                        queue: queue, released: { replied in XCTAssertFalse(replied); released.fulfill() },
                                        status: { _ in noStatus.fulfill() })
        queue.async { tunnel.start(request: Data("CONNECT x HTTP/1.1\r\n\r\n".utf8), pending: Data()) { finished.fulfill() } }
        await fulfillment(of: [macArrived], timeout: 5)
        let macReader = Reader(try XCTUnwrap(mac.connection))
        await fulfillment(of: [macReader.expect("CONNECT x HTTP/1.1\r\n\r\n")], timeout: 5)
        queue.async { tunnel.close(); tunnel.close() }
        await fulfillment(of: [released, finished, clientReader.expect("", eof: true), macReader.expect("CONNECT x HTTP/1.1\r\n\r\n", eof: true)], timeout: 5)
        await fulfillment(of: [noStatus], timeout: 0.2)
        mac.connection?.cancel()
    }

    private final class ProbeResult: @unchecked Sendable { var value: Bool?; var finished = false }

    /// The new-link trust check sends only the normalized CONNECT, reports the
    /// gateway's status from its 12-byte prefix, then closes its stream.
    func testTrustProbeReportsTheGatewayStatusAndSendsNothingElse() async throws {
        let queue = DispatchQueue(label: "test.direct.trust")
        let request = "CONNECT 192.168.1.10:9443 HTTP/1.1\r\n\r\n"
        let cases: [(reply: String, expected: Bool?)] = [("HTTP/1.1 200 Connection Established\r\n\r\n", true),
                                                         ("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n", false),
                                                         ("", nil)]
        for (reply, expected) in cases {
            let mac = Accepted(), arrived = expectation(description: "accepted")
            let (listener, port) = try await listen(queue, mac, arrived)
            defer { listener.cancel() }
            let probe = StudioDirectTrustProbe(stream: NWConnection(host: "127.0.0.1", port: port, using: .tcp), queue: queue)
            let result = ProbeResult(), done = expectation(description: "probe finished once")
            queue.async { probe.run(request: Data(request.utf8)) { granted in result.value = granted; result.finished = true; done.fulfill() } }
            await fulfillment(of: [arrived], timeout: 5)
            let side = try XCTUnwrap(mac.connection)
            let reader = Reader(side)
            await fulfillment(of: [reader.expect(request)], timeout: 5)
            if reply.isEmpty { side.cancel() } else { side.send(content: Data(reply.utf8), completion: .idempotent) }
            await fulfillment(of: [done], timeout: 5)
            XCTAssertTrue(result.finished); XCTAssertEqual(result.value, expected, reply)
            if !reply.isEmpty { await fulfillment(of: [reader.expect(request, eof: true)], timeout: 5) }
            side.cancel()
        }
    }
}

extension StudioDirectLinkTests {
    /// Thread-safe fake receipt state uses the exact production evidence DTO.
    /// Only the real probe completion feeds the response, never a fabricated Bool.
    private final class GatewayEpochReceipt: @unchecked Sendable {
        private let lock = NSLock()
        private var evidence = StudioDirectWaitEvidence()
        func capturedEpoch() -> UUID { lock.lock(); defer { lock.unlock() }; return evidence.epoch }
        func pathChanged() { lock.lock(); defer { lock.unlock() }; evidence.networkChanged() }
        func received(_ result: Bool?, route: UUID, captured: UUID) {
            lock.lock(); defer { lock.unlock() }
            guard let result else { return }
            evidence.observedGatewayResponse(granted: result, route: route, capturedEpoch: captured)
        }
        func wait(route: UUID) -> TimeInterval {
            lock.lock(); defer { lock.unlock() }
            return StudioDirectLink.streamWait(3, failures: 0, directOnly: false,
                                                networkPreviouslyTrusted: evidence.hasProof(route: route))
        }
    }

    /// TCP loopback exercises actual status-line ingestion and asynchronous
    /// completion, not QUIC/TLS authentication (which remains a separate gate).
    func testGatewayProbeReceiptQualifiesOnlyCurrentLinkAndEpoch() async throws {
        let queue = DispatchQueue(label: "test.direct.gateway-epoch")
        let request = "CONNECT 192.168.1.10:9443 HTTP/1.1\r\n\r\n"
        for scenario in ["accepted", "refused", "noReply", "lateEpoch", "replacement"] {
            let receipt = GatewayEpochReceipt(), route = UUID(), replacement = UUID()
            let captured = receipt.capturedEpoch()
            XCTAssertEqual(receipt.wait(route: route), 0, "No callback has qualified this link")
            let mac = Accepted(), arrived = expectation(description: "accepted")
            let (listener, port) = try await listen(queue, mac, arrived)
            defer { listener.cancel() }
            let probe = StudioDirectTrustProbe(stream: NWConnection(host: "127.0.0.1", port: port, using: .tcp), queue: queue)
            let done = expectation(description: "real gateway callback")
            queue.async {
                probe.run(request: Data(request.utf8)) { result in
                    receipt.received(result, route: route, captured: captured)
                    done.fulfill()
                }
            }
            await fulfillment(of: [arrived], timeout: 5)
            let side = try XCTUnwrap(mac.connection), reader = Reader(side)
            await fulfillment(of: [reader.expect(request)], timeout: 5)
            // Change occurs before the old real reply arrives.
            if scenario == "lateEpoch" { receipt.pathChanged() }
            if scenario == "noReply" { side.cancel() }
            else {
                let reply = scenario == "refused" ? "HTTP/1.1 502 Bad Gateway\r\n\r\n" : "HTTP/1.1 200 Connection Established\r\n\r\n"
                side.send(content: Data(reply.utf8), completion: .idempotent)
            }
            await fulfillment(of: [done], timeout: 5)
            XCTAssertEqual(receipt.wait(route: route), ["accepted", "replacement"].contains(scenario) ? 3 : 0, scenario)
            XCTAssertEqual(receipt.wait(route: replacement), 0, "A different pairing/link never borrows a real reply")
            if scenario == "accepted" {
                receipt.pathChanged()
                XCTAssertEqual(receipt.wait(route: route), 0, "Path callback invalidates prior real 200 proof")
            }
            side.cancel()
        }
    }
}
