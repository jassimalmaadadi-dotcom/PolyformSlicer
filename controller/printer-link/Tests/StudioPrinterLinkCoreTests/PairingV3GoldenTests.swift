import CryptoKit
import Foundation
import XCTest
@testable import StudioPrinterLinkCore

/// The shared profile 3 golden vector (made by verification/code-pairing-v3/independent_vectors_v3.py,
/// an independent Python implementation) reproduced byte for byte through the Mac's generated copy.
final class PairingV3GoldenTests: XCTestCase {
    static let repository = GeneratedSourcesTests.packageRoot.deletingLastPathComponent().deletingLastPathComponent()
    static func golden(_ name: String) throws -> [String: Any] {
        let url = repository.appendingPathComponent("tests/fixtures/pairing/code-pairing-v3/" + name)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }
    static func hex(_ text: Any?) -> Data {
        let chars = Array((text as? String ?? "").utf8); var data = Data()
        for i in stride(from: 0, to: chars.count, by: 2) { data.append(UInt8(String(decoding: chars[i..<i + 2], as: UTF8.self), radix: 16)!) }
        return data
    }
    static func raw(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

    var g: [String: Any] = [:]
    var pake: [String: Any] { g["pake"] as! [String: Any] }
    var wire: [String: Any] { g["wire"] as! [String: Any] }
    var session: String { g["session"] as! String }
    override func setUpWithError() throws { g = try Self.golden("profile3-golden.json") }

    func testOfferOpensWithThePakeKeysAndReEncodesExactly() throws {
        let keys = Self.hex(pake["keys"]), transcript = Self.hex(pake["transcript"])
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: Self.hex(g["offer_nonce"])),
                                        ciphertext: Self.hex(g["offer_ciphertext"]), tag: Self.hex(g["offer_tag"]))
        let plain = try AES.GCM.open(box, using: SymmetricKey(data: keys[64..<96]), authenticating: transcript)
        XCTAssertEqual(plain, Self.hex(g["offer_plaintext"]))
        XCTAssertEqual(Self.hex(g["offer_nonce"]), keys[128..<140])
        let offer = try StudioPairingOffer.decode(plain, sessionID: session)
        XCTAssertEqual(offer.replyKey, Self.hex(g["reply_key"])); XCTAssertNil(offer.printerSerialSHA256)
        XCTAssertEqual(offer.certificateSHA256, g["certificate_sha256"] as? String)
        XCTAssertEqual(try offer.encoded(), plain)
        XCTAssertFalse(String(describing: offer).contains(offer.certificateSHA256))
        // The ack the C core makes (profile 2 formula) for this offer's tag.
        let ack = Data(HMAC<SHA256>.authenticationCode(for: Data("received".utf8) + transcript + Self.hex(g["offer_tag"]),
                                                      using: SymmetricKey(data: keys[96..<128])))
        XCTAssertEqual(ack, Self.hex(g["ack"]))
    }

    func testWirePacketsAndKeySchedule() throws {
        func b64(_ key: String, _ from: [String: Any]) -> String { Self.hex(from[key]).base64EncodedString() }
        let p1 = StudioPairingV3.frame(try StudioPairingV3.packet("hello", id: session, values: ["A": b64("A", pake), "cn": Data((80..<112).map { UInt8($0) }).base64EncodedString()]))
        let p2 = StudioPairingV3.frame(try StudioPairingV3.packet("challenge", id: session, values: ["B": b64("B", pake),
            "salt": Data((161..<177).map { UInt8($0) }).base64EncodedString(), "sn": Data((112..<144).map { UInt8($0) }).base64EncodedString()]))
        let p3 = StudioPairingV3.frame(try StudioPairingV3.packet("client-proof", id: session, values: ["proof": b64("client_proof", pake)]))
        let p4 = StudioPairingV3.frame(try StudioPairingV3.packet("offer", id: session, values: ["ciphertext": b64("offer_ciphertext", g),
            "nonce": b64("offer_nonce", g), "proof": b64("server_proof", pake), "tag": b64("offer_tag", g)]))
        XCTAssertEqual([p1, p2, p3, p4], ["p1", "p2", "p3", "p4"].map { Self.hex(wire[$0]) })
        let keys = try StudioPairingV3.keys(replyKey: Self.hex(g["reply_key"]), sessionID: session, wire: [p1, p2, p3, p4],
                                            offerProof: Self.hex(pake["server_proof"]), offerTag: Self.hex(g["offer_tag"]))
        XCTAssertEqual(keys.w, Self.hex(g["w"])); XCTAssertEqual(keys.bind, Self.hex(g["bind"]))
        XCTAssertEqual(Self.raw(keys.iPadToMac), Self.hex(g["k_i2m"])); XCTAssertEqual(Self.raw(keys.macToIPad), Self.hex(g["k_m2i"]))
        XCTAssertEqual(StudioPairingV3.nonce(1), Self.hex(g["nonce_seq_1"]))
        XCTAssertEqual(StudioPairingV3.aad(type: "handoff", sessionID: session, seq: 1), Self.hex(g["aad_handoff_1"]))
    }

    func testRecordsAndPacketsSealExactly() throws {
        let plaintexts = g["plaintexts"] as! [String: Any], boxes = g["boxes"] as! [String: Any]
        let i2m = SymmetricKey(data: Self.hex(g["k_i2m"])), m2i = SymmetricKey(data: Self.hex(g["k_m2i"]))
        for (name, key, type, seq) in [("handoff", i2m, "handoff", UInt64(1)), ("handoff_null", i2m, "handoff", 1), ("working", m2i, "working", 1),
                                       ("setup", m2i, "setup", 2), ("failed", m2i, "failed", 2), ("received", i2m, "received", 2)] {
            let box = try StudioPairingV3.seal(Self.hex(plaintexts[name]), key: key, type: type, sessionID: session, seq: seq)
            XCTAssertEqual(box, Self.hex(boxes[name]), name)
            XCTAssertEqual(try StudioPairingV3.open(box, key: key, type: type, sessionID: session, seq: seq), Self.hex(plaintexts[name]), name)
        }
        // The plaintexts are what the Swift codecs make.
        let printer = try StudioPrinterHandoff(name: "Synthetic H2C", host: "192.168.1.22", serial: "SYNTHETIC12345", accessCode: Data("12345678".utf8))
        XCTAssertEqual(try StudioPairingHandoffMessage(printer: printer, confirmsSwitch: false).encoded(sessionID: session), Self.hex(plaintexts["handoff"]))
        XCTAssertEqual(try StudioPairingHandoffMessage(printer: nil, confirmsSwitch: false).encoded(sessionID: session), Self.hex(plaintexts["handoff_null"]))
        XCTAssertEqual(try StudioPairingRecord.working(.saving), Self.hex(plaintexts["working"]))
        XCTAssertEqual(try StudioPairingRecord.failed(.printerRefused), Self.hex(plaintexts["failed"]))
        XCTAssertEqual(try StudioPairingRecord.received(), Self.hex(plaintexts["received"]))
        let decoded = try StudioPairingHandoffMessage.decode(Self.hex(plaintexts["handoff"]), sessionID: session)
        XCTAssertEqual(decoded.printer?.serial, "SYNTHETIC12345"); XCTAssertEqual(decoded.printer?.accessCode, Data("12345678".utf8))
        XCTAssertFalse(String(describing: decoded).contains("12345678")); XCTAssertFalse(String(reflecting: decoded.printer!).contains("12345678"))
        XCTAssertEqual(try StudioPairingRecord.decodeFailed(Self.hex(plaintexts["failed"])), .printerRefused)
        // P5-P8 frames.
        func box(_ name: String) -> String { Self.hex(boxes[name]).base64EncodedString() }
        XCTAssertEqual(StudioPairingV3.frame(try StudioPairingV3.packet("handoff", id: session, values: ["ack": Self.hex(g["ack"]).base64EncodedString(), "box": box("handoff")])), Self.hex(wire["p5"]))
        XCTAssertEqual(StudioPairingV3.frame(try StudioPairingV3.packet("working", id: session, values: ["seq": 1, "box": box("working")])), Self.hex(wire["p6"]))
        XCTAssertEqual(StudioPairingV3.frame(try StudioPairingV3.packet("setup", id: session, values: ["seq": 2, "box": box("setup")])), Self.hex(wire["p7"]))
        XCTAssertEqual(StudioPairingV3.frame(try StudioPairingV3.packet("failed", id: session, values: ["seq": 2, "box": box("failed")])), Self.hex(wire["p7_failed"]))
        XCTAssertEqual(StudioPairingV3.frame(try StudioPairingV3.packet("received", id: session, values: ["seq": 2, "box": box("received")])), Self.hex(wire["p8"]))
        for name in ["p5", "p6", "p7", "p8"] {
            let raw = Self.hex(wire[name]).dropFirst(4)
            XCTAssertNoThrow(try StudioPairingV3.object(Data(raw), keys: Set((try JSONSerialization.jsonObject(with: Data(raw)) as! [String: Any]).keys)))
        }
    }

    func testNegativeVectorsAreRefused() throws {
        let negative = g["negative"] as! [String: Any]
        let keys = ["k_i2m": SymmetricKey(data: Self.hex(g["k_i2m"])), "k_m2i": SymmetricKey(data: Self.hex(g["k_m2i"]))]
        for (name, value) in negative["crypto"] as! [String: [String: Any]] {
            let key = value["key_hex"].map { SymmetricKey(data: Self.hex($0)) } ?? keys[value["key"] as! String]!
            XCTAssertThrowsError(try StudioPairingV3.open(Self.hex(value["box"]), key: key, type: value["type"] as! String,
                                                          sessionID: session, seq: UInt64(value["seq"] as! Int)), name)
        }
        // A changed cleartext byte in P1 or P2 gives other keys (W), so the handoff cannot open (review F5).
        let crypto = negative["crypto"] as! [String: [String: Any]]
        for (name, field, index) in [("changed_cleartext_v_in_p1", "p1_wire", 0), ("changed_suite_byte_in_p2", "p2_wire", 1)] {
            var frames = ["p1", "p2", "p3", "p4"].map { Self.hex(wire[$0]) }; frames[index] = Self.hex(crypto[name]![field])
            let other = try StudioPairingV3.keys(replyKey: Self.hex(g["reply_key"]), sessionID: session, wire: frames,
                                                 offerProof: Self.hex(pake["server_proof"]), offerTag: Self.hex(g["offer_tag"]))
            XCTAssertEqual(Self.raw(other.iPadToMac), Self.hex(crypto[name]!["key_hex"]), name)
        }
        for (name, value) in negative["offer"] as! [String: String] {
            XCTAssertThrowsError(try StudioPairingOffer.decode(Self.hex(value), sessionID: session), name)
        }
        for (name, value) in negative["handoff"] as! [String: String] {
            XCTAssertThrowsError(try StudioPairingHandoffMessage.decode(Self.hex(value), sessionID: session), name)
        }
        XCTAssertThrowsError(try StudioPairingV3.keys(replyKey: Data(count: 33), sessionID: session, wire: Array(repeating: Data(count: 8), count: 4),
                                                      offerProof: Data(count: 32), offerTag: Data(count: 16)))
    }

    func testV3PacketParsingIsStrict() throws {
        let body = try StudioPairingV3.packet("hello", id: session, values: ["A": "QQ==", "cn": "QQ=="])
        XCTAssertNoThrow(try StudioPairingV3.parse(body, type: "hello", id: session, keys: ["A", "cn"]))
        let text = String(decoding: body, as: UTF8.self)
        for bad in [text.replacingOccurrences(of: "\"v\":3", with: "\"v\":2"), text.replacingOccurrences(of: "\"v\":3", with: "\"v\":3.0"),
                    text.replacingOccurrences(of: "\"v\":3", with: "\"v\":true"), text.replacingOccurrences(of: ",\"cn\"", with: ", \"cn\""),
                    text.replacingOccurrences(of: "\"type\":\"hello\"", with: "\"type\":\"offer\""),
                    text.replacingOccurrences(of: "}", with: ",\"x\":1}")] {
            XCTAssertThrowsError(try StudioPairingV3.parse(Data(bad.utf8), type: "hello", id: session, keys: ["A", "cn"]), bad)
        }
        XCTAssertThrowsError(try StudioPairingV3.packet("hello", id: session, values: ["v": 2]))
    }

    func testAdvertIsExactAndCarriesNoSecrets() throws {
        let pin = String(repeating: "ab", count: 32)
        let txt = try StudioPairingAdvert.txt(sessionID: session, name: "Workshop Mac", macHint: StudioPairingAdvert.macHint(certificateSHA256: pin)!, state: .new)
        XCTAssertEqual(txt, ["v": "3", "id": session, "name": "Workshop Mac", "mac": String(pin.prefix(16)), "state": "new"])
        XCTAssertThrowsError(try StudioPairingAdvert.txt(sessionID: session, name: " padded", macHint: "abababababababab", state: .ready))
        XCTAssertThrowsError(try StudioPairingAdvert.txt(sessionID: session, name: "ok", macHint: "ABABABABABABABAB", state: .ready))
        XCTAssertFalse(StudioPairingAdvert.valid(txt.merging(["code": "123456"]) { a, _ in a }))
        XCTAssertNil(StudioPairingAdvert.macHint(certificateSHA256: "short"))
    }

    /// The v3 interop run (15 Nov 2026) found the Mac's server wiping a sealed box over
    /// `0..<count` while the box started at index 12 (CryptoKit's ciphertext is a slice): zeroes
    /// written in front of the buffer. A box from `seal` is now a buffer of its own from index 0,
    /// and a handed-over code is wiped over its own indices.
    func testSealedBoxesStartAtZeroAndWipesStayInside() throws {
        let key = SymmetricKey(size: .bits256), id = String(repeating: "7", count: 32)
        for size in [1, 33, 4096] {
            let plaintext = Data(repeating: 0x5a, count: size)
            var box = try StudioPairingV3.seal(plaintext, key: key, type: "working", sessionID: id, seq: 1)
            XCTAssertEqual(box.startIndex, 0); XCTAssertEqual(box.count, size + 16)
            XCTAssertEqual(try StudioPairingV3.open(box, key: key, type: "working", sessionID: id, seq: 1), plaintext)
            box.resetBytes(in: 0..<box.count)
            XCTAssertTrue(box.allSatisfy { $0 == 0 })
        }
        let parent = Data("xx12345678".utf8), slice = parent.dropFirst(2)
        XCTAssertEqual(slice.startIndex, 2)
        let printer = try StudioPrinterHandoff(name: "Bambu printer", host: "192.168.7.20", serial: "SYNTHETIC0000001", accessCode: slice)
        printer.wipe()
        XCTAssertTrue(printer.accessCode.isEmpty)
        XCTAssertEqual(parent, Data("xx12345678".utf8), "The caller's buffer stays its own")
    }
}
