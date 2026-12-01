import CryptoKit
import Foundation
import Network
import XCTest
@testable import Studio

/// Pairing v3 records (the shared layer, StudioPairingHandoff.swift) against the iPad side's golden
/// file (verification/code-pairing-20261025/protocol/profile3-golden.json, format in PROFILE3.md),
/// byte for byte, plus the strict decoders.
final class StudioPairingHandoffTests: XCTestCase {
    private var golden: [String: Any] = [:]
    private func section(_ name: String) -> [String: Any] { golden[name] as? [String: Any] ?? [:] }
    private func text(_ section: String, _ key: String) -> String { self.section(section)[key] as? String ?? "" }
    private func bytes(_ section: String, _ key: String) -> Data { Data(hex: text(section, key)) }
    private var session: String { text("inputs", "session") }

    override func setUpWithError() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "profile3-golden", withExtension: "json"),
                                "profile3-golden.json is a resource of the unit tests")
        golden = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(golden["format"] as? String, "profile3-golden/1")
        XCTAssertEqual(golden["synthetic"] as? Bool, true)
    }

    /// K_i2m and K_m2i for any bind (the negative vectors give their own).
    private func keys(bind: Data) -> (i2m: SymmetricKey, m2i: SymmetricKey) {
        let material = SymmetricKey(data: bytes("inputs", "reply_key"))
        return (HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: bind, info: StudioPairingV3.iPadToMacLabel, outputByteCount: 32),
                HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: bind, info: StudioPairingV3.macToIPadLabel, outputByteCount: 32))
    }
    private func key(_ direction: String, bind: Data? = nil) -> SymmetricKey {
        let pair = keys(bind: bind ?? bytes("layer", "bind"))
        return direction == "ipad_to_mac" ? pair.i2m : pair.m2i
    }
    private func p1p4() throws -> [Data] {
        let pake = section("pake")
        func b64(_ key: String) -> String { Data(hex: pake[key] as? String ?? "").base64EncodedString() }
        return [
            try StudioPairingV3Wire.body("hello", id: session,
                values: ["A": b64("A"), "cn": bytes("inputs", "client_nonce").base64EncodedString()]),
            try StudioPairingV3Wire.body("challenge", id: session,
                values: ["salt": bytes("inputs", "salt").base64EncodedString(), "B": b64("B"),
                         "sn": bytes("inputs", "server_nonce").base64EncodedString()]),
            try StudioPairingV3Wire.body("client-proof", id: session, values: ["proof": b64("client_proof")]),
            try StudioPairingV3Wire.body("offer", id: session,
                values: ["proof": b64("server_proof"), "nonce": b64("offer_nonce"), "ciphertext": b64("offer_ciphertext"), "tag": b64("offer_tag")])]
    }

    func testWireBytesFramingAndKeyScheduleMatchTheGoldenFile() throws {
        let bodies = try p1p4()
        for (body, key) in zip(bodies, ["p1_hello", "p2_challenge", "p3_client_proof", "p4_offer"]) {
            XCTAssertEqual(String(decoding: body, as: UTF8.self), text("wire", key), key)
        }
        let frames = bodies.map(StudioPairingV3Wire.frame)
        XCTAssertEqual(frames.reduce(Data(), +), bytes("wire", "p1_p4_frames"))
        _ = try StudioPairingV3Wire.parse(bodies[0], type: "hello", id: session, keys: ["A", "cn"])
        _ = try StudioPairingV3Wire.parse(bodies[3], type: "offer", id: session, keys: ["proof", "nonce", "ciphertext", "tag"])

        let keys = try StudioPairingV3.keys(replyKey: bytes("inputs", "reply_key"), sessionID: session, wire: frames,
                                            offerProof: bytes("pake", "server_proof"), offerTag: bytes("pake", "offer_tag"))
        XCTAssertEqual(keys.w, bytes("layer", "wire_sha256"))
        XCTAssertEqual(keys.bind, bytes("layer", "bind"))
        XCTAssertEqual(keys.iPadToMac.withUnsafeBytes { Data($0) }, bytes("layer", "k_ipad_to_mac"))
        XCTAssertEqual(keys.macToIPad.withUnsafeBytes { Data($0) }, bytes("layer", "k_mac_to_ipad"))
        XCTAssertNotEqual(bytes("layer", "k_ipad_to_mac"), bytes("layer", "k_mac_to_ipad"))
        XCTAssertEqual(StudioPairingV3.nonce(1), bytes("layer", "nonce_seq_1"))
        XCTAssertEqual(StudioPairingV3.aad(type: "handoff", sessionID: session, seq: 1), bytes("layer", "aad_handoff_seq_1"))
    }

    /// The C core's one seal (OpenSSL, AAD = T) is reproduced by CryptoKit with profile 2's keys,
    /// and the offer inside it decodes strictly and re-encodes to the same bytes.
    func testOfferSealAndAcknowledgementMatchTheCCore() throws {
        let keys = bytes("pake", "keys"), transcript = bytes("pake", "transcript")
        XCTAssertEqual(keys.count, 140)
        let offer = Data(text("plaintexts", "offer").utf8)
        let sealed = try AES.GCM.seal(offer, using: SymmetricKey(data: keys[64..<96]), nonce: AES.GCM.Nonce(data: keys[128..<140]),
                                      authenticating: transcript)
        XCTAssertEqual(sealed.ciphertext, bytes("pake", "offer_ciphertext"))
        XCTAssertEqual(sealed.tag, bytes("pake", "offer_tag"))
        XCTAssertEqual(Data(keys[128..<140]), bytes("pake", "offer_nonce"))
        var acknowledged = Data("received".utf8); acknowledged.append(transcript); acknowledged.append(sealed.tag)
        XCTAssertEqual(Data(HMAC<SHA256>.authenticationCode(for: acknowledged, using: SymmetricKey(data: keys[96..<128]))), bytes("pake", "ack"))

        let decoded = try StudioPairingOffer.decode(offer, sessionID: session)
        XCTAssertEqual(decoded.replyKey, bytes("inputs", "reply_key"))
        XCTAssertEqual(decoded.certificateSHA256, text("inputs", "certificate_sha256"))
        XCTAssertNil(decoded.printerSerialSHA256)
        XCTAssertEqual(try decoded.encoded(), offer)
        let withPrinter = try StudioPairingOffer.decode(Data(text("plaintexts", "offer_with_printer").utf8), sessionID: session)
        XCTAssertEqual(withPrinter.printerSerialSHA256, text("plaintexts", "handoff_printer_serial_sha256"))
        XCTAssertEqual(try withPrinter.encoded(), Data(text("plaintexts", "offer_with_printer").utf8))
    }

    func testEveryRecordSealsAndOpensByteForByte() throws {
        let records = try XCTUnwrap(golden["records"] as? [[String: Any]])
        XCTAssertEqual(records.count, 5)
        for record in records {
            let name = try XCTUnwrap(record["name"] as? String), type = try XCTUnwrap(record["type"] as? String)
            let seq = UInt64(try XCTUnwrap(record["seq"] as? Int)), box = Data(hex: record["box"] as? String ?? "")
            let plaintext = Data(text("plaintexts", name).utf8)
            let key = key(record["direction"] as? String ?? "")
            XCTAssertEqual(try StudioPairingV3.seal(plaintext, key: key, type: type, sessionID: session, seq: seq), box, name)
            XCTAssertEqual(try StudioPairingV3.open(box, key: key, type: type, sessionID: session, seq: seq), plaintext, name)
        }
        // The codecs read and write the same plaintexts.
        let handoff = try StudioPairingHandoffMessage.decode(Data(text("plaintexts", "handoff").utf8), sessionID: session)
        let printer = try XCTUnwrap(handoff.printer), expected = try XCTUnwrap(section("inputs")["handoff_printer"] as? [String: String])
        XCTAssertEqual(printer.serial, expected["serial"]); XCTAssertEqual(printer.host, expected["host"])
        XCTAssertEqual(printer.name, expected["name"]); XCTAssertEqual(printer.accessCode, Data((expected["access_code"] ?? "").utf8))
        XCTAssertFalse(handoff.confirmsSwitch)
        XCTAssertEqual(try handoff.encoded(sessionID: session), Data(text("plaintexts", "handoff").utf8))
        XCTAssertEqual(printer.serialSHA256, text("plaintexts", "handoff_printer_serial_sha256"))
        let shortcut = try StudioPairingHandoffMessage.decode(Data(text("plaintexts", "handoff_no_printer").utf8), sessionID: session)
        XCTAssertNil(shortcut.printer)
        XCTAssertEqual(try StudioPairingHandoffMessage(printer: nil, confirmsSwitch: false).encoded(sessionID: session),
                       Data(text("plaintexts", "handoff_no_printer").utf8))
        XCTAssertEqual(try StudioPairingRecord.decodeWorking(Data(text("plaintexts", "working").utf8)), .saving)
        XCTAssertEqual(try StudioPairingRecord.working(.saving), Data(text("plaintexts", "working").utf8))
        XCTAssertEqual(try StudioPairingRecord.decodeFailed(Data(text("plaintexts", "failed").utf8)), .printerRefused)
        XCTAssertEqual(try StudioPairingRecord.failed(.printerRefused), Data(text("plaintexts", "failed").utf8))
        XCTAssertNoThrow(try StudioPairingRecord.decodeReceived(Data(text("plaintexts", "received").utf8)))
        XCTAssertEqual(try StudioPairingRecord.received(), Data(text("plaintexts", "received").utf8))

        // P5-P8 as the iPad's wire writes them.
        func box(_ name: String) -> String { Data(hex: records.first { $0["name"] as? String == name }?["box"] as? String ?? "").base64EncodedString() }
        let p5 = try StudioPairingV3Wire.body("handoff", id: session, values: ["ack": bytes("pake", "ack").base64EncodedString(), "box": box("handoff")])
        XCTAssertEqual(String(decoding: p5, as: UTF8.self), text("wire", "p5_handoff"))
        for (type, key, name, seq) in [("working", "p6_working", "working", 1), ("setup", "p7_setup", "setup", 2),
                                       ("failed", "p7_failed", "failed", 2), ("received", "p8_received", "received", 2)] {
            let body = try StudioPairingV3Wire.body(type, id: session, values: ["seq": seq, "box": box(name)])
            XCTAssertEqual(String(decoding: body, as: UTF8.self), text("wire", key), type)
            let parsed = try StudioPairingV3Wire.parse(body, type: type, id: session, keys: ["seq", "box"])
            XCTAssertEqual(try StudioPairingV3Wire.seq(parsed), UInt64(seq))
        }
    }

    func testNegativeRecordsAreRefused() throws {
        let records = try XCTUnwrap(golden["negative_records"] as? [[String: Any]])
        XCTAssertEqual(Set(records.compactMap { $0["name"] as? String }),
                       ["tag_flip", "wrong_aad_type", "seq_plus_one", "swapped_direction_key", "receipt_seq_3",
                        "wrong_bind_other_offer_tag", "changed_cleartext_v_in_p1"])
        for record in records {
            let name = record["name"] as? String ?? ""
            var bind = bytes("layer", "bind")
            if let other = record["bind"] as? String { bind = Data(hex: other) }
            if let p1 = record["p1"] as? String {
                // A changed cleartext byte in P1 gives another W and another bind.
                var frames = [Data(p1.utf8)]
                for key in ["p2_challenge", "p3_client_proof", "p4_offer"] { frames.append(Data(text("wire", key).utf8)) }
                let changed = try StudioPairingV3.keys(replyKey: bytes("inputs", "reply_key"), sessionID: session,
                                                       wire: frames.map(StudioPairingV3Wire.frame),
                                                       offerProof: bytes("pake", "server_proof"), offerTag: bytes("pake", "offer_tag"))
                XCTAssertEqual(changed.w, Data(hex: record["wire_sha256"] as? String ?? ""))
                XCTAssertNotEqual(changed.w, bytes("layer", "wire_sha256"))
                XCTAssertEqual(changed.bind, bind)
                XCTAssertThrowsError(try StudioPairingV3Wire.parse(Data(p1.utf8), type: "hello", id: session, keys: ["A", "cn"]))
            }
            let type = try XCTUnwrap(record["type"] as? String)
            XCTAssertThrowsError(try StudioPairingV3.open(Data(hex: record["box"] as? String ?? ""), key: key(record["direction"] as? String ?? "", bind: bind),
                                                         type: type, sessionID: session, seq: UInt64(record["seq"] as? Int ?? 0)), name)
        }
    }

    func testNegativeOffersAreRefusedByTheStrictDecoder() throws {
        let offers = try XCTUnwrap(golden["negative_offers"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(offers.count, 9)
        for offer in offers {
            XCTAssertThrowsError(try StudioPairingOffer.decode(Data((offer["plaintext"] as? String ?? "").utf8), sessionID: session),
                                 offer["name"] as? String ?? "")
        }
        // A v2 setup bundle is never an offer, and an offer is never a setup bundle.
        XCTAssertThrowsError(try StudioSetupBundle.decode(Data(text("plaintexts", "offer").utf8)))
    }

    func testHandoffDecoderRefusesEveryOddShape() throws {
        let valid = Data(text("plaintexts", "handoff").utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
        func refused(_ change: (inout [String: Any]) -> Void, _ label: String) throws {
            var value = object; change(&value)
            let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
            XCTAssertThrowsError(try StudioPairingHandoffMessage.decode(data, sessionID: session), label)
        }
        func printer(_ key: String, _ value: Any) -> (inout [String: Any]) -> Void {
            { var p = $0["printer"] as! [String: Any]; p[key] = value; $0["printer"] = p }
        }
        try refused({ $0["extra"] = 1 }, "extra key")
        try refused({ $0.removeValue(forKey: "switch") }, "missing switch")
        try refused({ $0["switch"] = 1 }, "integer switch")
        try refused({ $0["schema_version"] = 2 }, "schema 2")
        try refused({ $0["schema_version"] = true }, "boolean schema")
        try refused({ $0["kind"] = "studio_setup" }, "kind")
        try refused({ $0["session"] = String(repeating: "f", count: 32) }, "other session")
        try refused(printer("host", "8.8.8.8"), "public address")
        try refused(printer("host", "192.168.001.20"), "leading zero")
        try refused(printer("host", "printer.local"), "name, not address")
        try refused(printer("serial", "synthetic0000001"), "lowercase serial")
        try refused(printer("serial", "SHORT"), "short serial")
        try refused(printer("access_code", ""), "empty code")
        try refused(printer("access_code", "abc\ndef"), "control in code")
        try refused(printer("access_code", String(repeating: "a", count: 129)), "long code")
        try refused(printer("name", " padded"), "untrimmed name")
        try refused(printer("name", String(repeating: "n", count: 81)), "long name")
        try refused(printer("extra", "x"), "extra printer key")
        // Non-canonical bytes of an otherwise valid record.
        XCTAssertThrowsError(try StudioPairingHandoffMessage.decode(Data(String(decoding: valid, as: UTF8.self)
            .replacingOccurrences(of: "\"kind\":", with: "\"kind\": ").utf8), sessionID: session))
        XCTAssertThrowsError(try StudioPairingRecord.decodeWorking(Data(#"{"kind":"studio_pair_working","schema_version":1,"stage":"done"}"#.utf8)))
        XCTAssertThrowsError(try StudioPairingRecord.decodeFailed(Data(#"{"kind":"studio_pair_failed","reason":"other","schema_version":1}"#.utf8)))
        XCTAssertThrowsError(try StudioPairingRecord.decodeReceived(Data(#"{"kind":"studio_pair_received","schema_version":1,"x":1}"#.utf8)))
        XCTAssertThrowsError(try StudioPairingRecord.decodeReceived(Data(#"{"kind":"studio_pair_received","schema_version":1.0}"#.utf8)))
    }

    func testWireRefusesOtherVersionsKeysAndSizes() throws {
        let hello = Data(text("wire", "p1_hello").utf8)
        XCTAssertNoThrow(try StudioPairingV3Wire.parse(hello, type: "hello", id: session, keys: ["A", "cn"]))
        let v2 = Data(String(decoding: hello, as: UTF8.self).replacingOccurrences(of: "\"v\":3", with: "\"v\":2").utf8)
        XCTAssertThrowsError(try StudioPairingV3Wire.parse(v2, type: "hello", id: session, keys: ["A", "cn"]), "a v3 session never takes v2")
        let floatV = Data(String(decoding: hello, as: UTF8.self).replacingOccurrences(of: "\"v\":3", with: "\"v\":3.0").utf8)
        XCTAssertThrowsError(try StudioPairingV3Wire.parse(floatV, type: "hello", id: session, keys: ["A", "cn"]))
        XCTAssertThrowsError(try StudioPairingV3Wire.parse(hello, type: "hello", id: String(repeating: "e", count: 32), keys: ["A", "cn"]))
        XCTAssertThrowsError(try StudioPairingV3Wire.parse(hello, type: "challenge", id: session, keys: ["A", "cn"]))
        XCTAssertThrowsError(try StudioPairingV3Wire.parse(hello, type: "hello", id: session, keys: ["A"]))
        let records = try XCTUnwrap(golden["records"] as? [[String: Any]])
        let working = Data(hex: records[1]["box"] as? String ?? "").base64EncodedString()
        // seq must be a positive JSON integer.
        for seq in [0, -1] as [Any] {
            let body = try StudioPairingV3Wire.body("working", id: session, values: ["seq": seq, "box": working])
            XCTAssertThrowsError(try StudioPairingV3Wire.seq(StudioPairingV3Wire.parse(body, type: "working", id: session, keys: ["seq", "box"])))
        }
        let boolean = try StudioPairingV3.packet("working", id: session, values: ["seq": true, "box": working])
        XCTAssertThrowsError(try StudioPairingV3Wire.seq(StudioPairingV3Wire.parse(boolean, type: "working", id: session, keys: ["seq", "box"])))
        // A working record over its own limit is refused even though a setup could be that big.
        let big = Data(repeating: 1, count: 900).base64EncodedString()
        XCTAssertThrowsError(try StudioPairingV3Wire.body("working", id: session, values: ["seq": 1, "box": big]))
        let raw = try StudioPairingV3.packet("working", id: session, values: ["seq": 1, "box": big])
        XCTAssertThrowsError(try StudioPairingV3Wire.type(of: raw, id: session))
        XCTAssertThrowsError(try StudioPairingV3Wire.parse(raw, type: "working", id: session, keys: ["seq", "box"]))
        // Non-canonical base64.
        XCTAssertNil(try? StudioPairingV3.base64("AQ", count: 1))
        XCTAssertNil(try? StudioPairingV3.base64("AQ==\n", count: 1))
        XCTAssertEqual(try StudioPairingV3.base64("AQ==", count: 1), Data([1]))
    }

    func testNothingSecretAppearsInADescription() throws {
        let code = "synthAC01"
        let printer = try StudioPrinterHandoff(name: "Bambu printer", host: "192.168.7.20", serial: "SYNTHETIC0000001", accessCode: Data(code.utf8))
        let message = StudioPairingHandoffMessage(printer: printer, confirmsSwitch: true)
        let offer = try StudioPairingOffer.decode(Data(text("plaintexts", "offer").utf8), sessionID: session)
        let texts = [String(describing: printer), String(reflecting: printer), String(describing: message), String(reflecting: message),
                     String(describing: offer), String(reflecting: offer), String(describing: StudioPairingV3.Failure.invalid),
                     String(describing: StudioPairingV3Failure.macFailed(.printerRefused)), String(describing: StudioPairingV3Failure.wrongCode)]
        for text in texts {
            XCTAssertFalse(text.contains(code)); XCTAssertFalse(text.contains("SYNTHETIC")); XCTAssertFalse(text.contains("192.168"))
            XCTAssertFalse(text.contains(offer.replyKey.base64EncodedString()))
        }
        for failure in [StudioPairingV3Failure.wrongCode, .timedOut, .unavailable, .invalidResponse, .setupRefused,
                        .declined(timedOut: true), .macFailed(.codeNotSaved)] {
            XCTAssertFalse((StudioMacPairingWords.line(for: failure) ?? "").contains(code))
        }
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

/// The Mac side's golden file (verification/code-pairing-v3/profile3-golden.json, written by Studio
/// Companion's independent generator) through the iPad's own wire and the shared record layer:
/// both ends agree byte for byte.
final class StudioPairingCompanionGoldenTests: XCTestCase {
    private var golden: [String: Any] = [:]
    private func hex(_ key: String) -> Data { Data(hex: golden[key] as? String ?? "") }
    private func nested(_ section: String, _ key: String) -> Data { Data(hex: (golden[section] as? [String: Any])?[key] as? String ?? "") }
    private var session: String { golden["session"] as? String ?? "" }

    override func setUpWithError() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "profile3-golden", withExtension: "json", subdirectory: "code-pairing-v3"),
                                "code-pairing-v3/profile3-golden.json is a resource of the unit tests")
        golden = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(golden["profile"] as? Int, 3); XCTAssertEqual(golden["synthetic"] as? Bool, true)
    }

    func testTheIPadReadsAndWritesTheCompanionVectors() throws {
        let wire = try XCTUnwrap(golden["wire"] as? [String: String])
        let frames = ["p1", "p2", "p3", "p4"].map { Data(hex: wire[$0] ?? "") }
        // Every packet is one the iPad's strict v3 wire accepts, framed exactly.
        let shapes: [(String, String, Set<String>)] = [("p1", "hello", ["A", "cn"]), ("p2", "challenge", ["salt", "B", "sn"]),
            ("p3", "client-proof", ["proof"]), ("p4", "offer", ["proof", "nonce", "ciphertext", "tag"]), ("p5", "handoff", ["ack", "box"]),
            ("p6", "working", ["seq", "box"]), ("p7", "setup", ["seq", "box"]), ("p7_failed", "failed", ["seq", "box"]), ("p8", "received", ["seq", "box"])]
        var offer: [String: Any] = [:]
        for (key, type, keys) in shapes {
            let framed = Data(hex: wire[key] ?? "")
            let body = framed.dropFirst(4)
            XCTAssertEqual(StudioPairingV3Wire.frame(Data(body)), framed, key)
            XCTAssertEqual(try StudioPairingV3Wire.type(of: Data(body), id: session), type, key)
            let parsed = try StudioPairingV3Wire.parse(Data(body), type: type, id: session, keys: keys)
            if type == "offer" { offer = parsed }
        }
        let keys = try StudioPairingV3.keys(replyKey: hex("reply_key"), sessionID: session, wire: frames,
                                            offerProof: try StudioPairingV3Wire.data(offer, "proof", count: 32),
                                            offerTag: try StudioPairingV3Wire.data(offer, "tag", count: 16))
        XCTAssertEqual(keys.w, hex("w")); XCTAssertEqual(keys.bind, hex("bind"))
        XCTAssertEqual(keys.iPadToMac.withUnsafeBytes { Data($0) }, hex("k_i2m"))
        XCTAssertEqual(keys.macToIPad.withUnsafeBytes { Data($0) }, hex("k_m2i"))
        // The offer as the C core sealed it, and as the iPad decodes it.
        let pakeKeys = nested("pake", "keys"), transcript = nested("pake", "transcript")
        let sealed = try AES.GCM.seal(hex("offer_plaintext"), using: SymmetricKey(data: pakeKeys[64..<96]),
                                      nonce: AES.GCM.Nonce(data: pakeKeys[128..<140]), authenticating: transcript)
        XCTAssertEqual(sealed.ciphertext, hex("offer_ciphertext")); XCTAssertEqual(sealed.tag, hex("offer_tag"))
        let decoded = try StudioPairingOffer.decode(hex("offer_plaintext"), sessionID: session)
        XCTAssertEqual(decoded.replyKey, hex("reply_key"))
        // Every record opens with the direction key and type the iPad uses.
        for (name, type, seq, iPadToMac) in [("handoff", "handoff", 1, true), ("handoff_null", "handoff", 1, true), ("working", "working", 1, false),
                                             ("setup", "setup", 2, false), ("failed", "failed", 2, false), ("received", "received", 2, true)] {
            let opened = try StudioPairingV3.open(nested("boxes", name), key: iPadToMac ? keys.iPadToMac : keys.macToIPad,
                                                  type: type, sessionID: session, seq: UInt64(seq))
            XCTAssertEqual(opened, nested("plaintexts", name), name)
        }
        XCTAssertNotNil(try StudioPairingHandoffMessage.decode(nested("plaintexts", "handoff"), sessionID: session).printer)
        XCTAssertNil(try StudioPairingHandoffMessage.decode(nested("plaintexts", "handoff_null"), sessionID: session).printer)
        _ = try StudioPairingRecord.decodeWorking(nested("plaintexts", "working"))
        _ = try StudioPairingRecord.decodeFailed(nested("plaintexts", "failed"))
        try StudioPairingRecord.decodeReceived(nested("plaintexts", "received"))
    }

    func testTheCompanionNegativeVectorsAreRefusedOnTheIPad() throws {
        let negative = try XCTUnwrap(golden["negative"] as? [String: Any])
        for (name, value) in try XCTUnwrap(negative["offer"] as? [String: String]) {
            XCTAssertThrowsError(try StudioPairingOffer.decode(Data(hex: value), sessionID: session), name)
        }
        for (name, value) in try XCTUnwrap(negative["handoff"] as? [String: String]) {
            XCTAssertThrowsError(try StudioPairingHandoffMessage.decode(Data(hex: value), sessionID: session), name)
        }
        for (name, entry) in try XCTUnwrap(negative["crypto"] as? [String: [String: Any]]) {
            let key: Data
            if let given = entry["key_hex"] as? String { key = Data(hex: given) }
            else { key = hex(entry["key"] as? String == "k_m2i" ? "k_m2i" : "k_i2m") }
            XCTAssertThrowsError(try StudioPairingV3.open(Data(hex: entry["box"] as? String ?? ""), key: SymmetricKey(data: key),
                                                         type: entry["type"] as? String ?? "", sessionID: session,
                                                         seq: UInt64(entry["seq"] as? Int ?? 0)), name)
        }
    }

    /// The Mac's advert builder and the iPad's discovery agree on what a v3 TXT record is.
    func testCompanionAdvertsDecodeOnTheIPad() throws {
        let session = String(repeating: "c", count: 32)
        let record = try StudioPairingAdvert.txt(sessionID: session, name: "Workshop Mac", macHint: "0123456789abcdef", state: .ready)
        let computer = StudioDiscoveredComputer.decode(endpoint: .service(name: session, type: "_studio-pair._tcp", domain: "local.", interface: nil),
                                                       record: NWTXTRecord(record))
        XCTAssertEqual(computer?.version, 3); XCTAssertEqual(computer?.isReady, true); XCTAssertEqual(computer?.macHint, "0123456789abcdef")
        XCTAssertEqual(StudioPairingAdvert.macHint(certificateSHA256: String(repeating: "a", count: 64)), String(repeating: "a", count: 16))
        for (key, value) in [("mac", "0123456789ABCDEF"), ("state", "Ready"), ("v", "2"), ("code", "123456")] {
            var odd = record; odd[key] = value
            let decoded = StudioDiscoveredComputer.decode(endpoint: .service(name: session, type: "_studio-pair._tcp", domain: "local.", interface: nil),
                                                          record: NWTXTRecord(odd))
            XCTAssertEqual(decoded?.version == 3, StudioPairingAdvert.valid(odd), key)
        }
    }
}

extension Data {
    init(hex: String) {
        var data = Data(capacity: hex.utf8.count / 2), chars = Array(hex.utf8), index = 0
        func value(_ c: UInt8) -> UInt8 { c >= 97 ? c - 87 : c >= 65 ? c - 55 : c - 48 }
        while index + 1 < chars.count { data.append(value(chars[index]) << 4 | value(chars[index + 1])); index += 2 }
        self = data
    }
}
