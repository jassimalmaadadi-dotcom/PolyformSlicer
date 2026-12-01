import Foundation
import CoreFoundation
import CryptoKit

/// Pairing protocol v3: the record layer on top of the unchanged profile 2 PAKE.
///
/// Pure (no Network). The Mac's one PAKE seal (the offer) carries a fresh
/// 32-byte reply key. Both ends derive one key per direction from it, bound to
/// this PAKE run and to the exact bytes of P1-P4:
///
///     W     = SHA256(P1 ‖ P2 ‖ P3 ‖ P4)            (each as framed on the wire)
///     bind  = SHA256("POLYFORM.STUDIO.PAIR/3/bind" ‖ session16 ‖ W ‖ offer.proof ‖ offer.tag)
///     K_i2m = HKDF-SHA256(RK, salt: bind, info: "POLYFORM.STUDIO.PAIR/3/ipad-to-mac", 32)
///     K_m2i = HKDF-SHA256(RK, salt: bind, info: "POLYFORM.STUDIO.PAIR/3/mac-to-ipad", 32)
///     box   = AES-256-GCM(key, 00000000 ‖ be64(seq), plaintext, AAD(type, seq))
///
/// `bind` is public; all secrecy rests on the reply key. The golden vector is
/// `verification/code-pairing-v3/profile3-golden.json`, made by an independent
/// Python implementation (DESIGN.md §2.4-§2.8). This file is shared byte for
/// byte with the Mac through `controller/printer-link/generate_sources.py`.
enum StudioPairingV3 {
    static let version = 3
    static let suite = "SRP6a3072-SHA1/HKDF-SHA256/AES256GCM"
    static let schemaVersion = 1
    static let replyKeyBytes = 32
    static let maximumSetupBytes = 196_608
    static let bindLabel = Data("POLYFORM.STUDIO.PAIR/3/bind".utf8)
    static let iPadToMacLabel = Data("POLYFORM.STUDIO.PAIR/3/ipad-to-mac".utf8)
    static let macToIPadLabel = Data("POLYFORM.STUDIO.PAIR/3/mac-to-ipad".utf8)
    static let recordLabel = Data("POLYFORM.STUDIO.PAIR/3/record".utf8)
    /// K_i2m seals exactly two records; K_m2i at most 32 working records plus one final one.
    static let maximumWorkingRecords = 32

    enum Failure: Error, Equatable { case invalid }

    struct Keys {
        let w: Data
        let bind: Data
        let iPadToMac: SymmetricKey
        let macToIPad: SymmetricKey
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func sessionBytes(_ sessionID: String) throws -> Data {
        guard validSessionID(sessionID) else { throw Failure.invalid }
        var bytes = Data(capacity: 16), index = sessionID.startIndex
        while index < sessionID.endIndex {
            let next = sessionID.index(index, offsetBy: 2)
            guard let byte = UInt8(sessionID[index..<next], radix: 16) else { throw Failure.invalid }
            bytes.append(byte); index = next
        }
        return bytes
    }

    static func validSessionID(_ value: String) -> Bool { value.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil }

    /// The key schedule of §2.5. `wire` is P1, P2, P3 and P4 exactly as framed (length + JSON).
    static func keys(replyKey: Data, sessionID: String, wire: [Data], offerProof: Data, offerTag: Data) throws -> Keys {
        guard replyKey.count == replyKeyBytes, wire.count == 4, wire.allSatisfy({ $0.count > 4 }),
              offerProof.count == 32, offerTag.count == 16 else { throw Failure.invalid }
        let w = sha256(wire.reduce(Data(), +))
        let bind = sha256(bindLabel + (try sessionBytes(sessionID)) + w + offerProof + offerTag)
        let ikm = SymmetricKey(data: replyKey)
        let i2m = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: bind, info: iPadToMacLabel, outputByteCount: 32)
        let m2i = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: bind, info: macToIPadLabel, outputByteCount: 32)
        return Keys(w: w, bind: bind, iPadToMac: i2m, macToIPad: m2i)
    }

    static func nonce(_ seq: UInt64) -> Data {
        var value = seq.bigEndian
        return Data(count: 4) + withUnsafeBytes(of: &value) { Data($0) }
    }

    static func aad(type: String, sessionID: String, seq: UInt64) -> Data {
        var value = seq.bigEndian
        return recordLabel + Data([0]) + Data(type.utf8) + Data([0]) + Data(sessionID.utf8) + Data([0]) + withUnsafeBytes(of: &value) { Data($0) }
    }

    /// ciphertext ‖ tag(16), in a buffer of its own that starts at index 0. CryptoKit's
    /// `ciphertext` is a slice of nonce ‖ ciphertext ‖ tag that starts at index 12, and
    /// `ciphertext + tag` keeps that start, so a wipe over `0..<count` wrote in front of the
    /// buffer (heap corruption, found by the v3 interop run under AddressSanitizer, 15 Nov 2026).
    static func seal(_ plaintext: Data, key: SymmetricKey, type: String, sessionID: String, seq: UInt64) throws -> Data {
        guard seq >= 1, validSessionID(sessionID) else { throw Failure.invalid }
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: try AES.GCM.Nonce(data: nonce(seq)),
                                      authenticating: aad(type: type, sessionID: sessionID, seq: seq))
        var box = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
        box.append(sealed.ciphertext); box.append(sealed.tag)
        return box
    }

    static func open(_ box: Data, key: SymmetricKey, type: String, sessionID: String, seq: UInt64) throws -> Data {
        guard box.count >= 17, seq >= 1, validSessionID(sessionID) else { throw Failure.invalid }
        do {
            let sealed = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: nonce(seq)),
                                               ciphertext: box.prefix(box.count - 16), tag: box.suffix(16))
            return try AES.GCM.open(sealed, using: key, authenticating: aad(type: type, sessionID: sessionID, seq: seq))
        } catch { throw Failure.invalid }
    }

    // MARK: Canonical JSON (the framing rules of §2.3)

    static func canonical(_ value: Any) throws -> Data {
        guard JSONSerialization.isValidJSONObject(value) else { throw Failure.invalid }
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// Exact keys, and re-encoding must equal the bytes (this also refuses duplicate keys).
    static func object(_ raw: Data, keys: Set<String>) throws -> [String: Any] {
        guard let value = try? JSONSerialization.jsonObject(with: raw) as? [String: Any], Set(value.keys) == keys,
              (try? canonical(value)) == raw else { throw Failure.invalid }
        return value
    }

    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)), number.doubleValue.rounded() == number.doubleValue,
              abs(number.doubleValue) < 1e15 else { return nil }
        return number.intValue
    }

    static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func base64(_ value: Any?, count: Int? = nil, maximum: Int? = nil) throws -> Data {
        guard let text = value as? String, let bytes = Data(base64Encoded: text), bytes.base64EncodedString() == text, !bytes.isEmpty,
              count == nil || bytes.count == count!, maximum == nil || bytes.count <= maximum! else { throw Failure.invalid }
        return bytes
    }

    static func isSHA256(_ value: Any?) -> Bool { (value as? String)?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil }

    // MARK: Framing

    /// 4-byte big-endian length, then the canonical JSON body.
    static func frame(_ body: Data) -> Data {
        var length = UInt32(body.count).bigEndian
        return withUnsafeBytes(of: &length) { Data($0) } + body
    }

    static func packet(_ type: String, id: String, values: [String: Any]) throws -> Data {
        var result: [String: Any] = ["v": version, "suite": suite, "type": type, "id": id]
        for (key, value) in values {
            guard result[key] == nil else { throw Failure.invalid }
            result[key] = value
        }
        return try canonical(result)
    }

    /// A v3 packet body: exact keys, canonical, integer `v` 3, the suite, type and session.
    static func parse(_ raw: Data, type: String, id: String, keys: Set<String>) throws -> [String: Any] {
        let value = try object(raw, keys: keys.union(["v", "suite", "type", "id"]))
        guard integer(value["v"]) == version, value["suite"] as? String == suite, value["type"] as? String == type,
              value["id"] as? String == id else { throw Failure.invalid }
        return value
    }

    /// `seq` of a record packet: an integer ≥ 1.
    static func sequence(_ value: [String: Any]) throws -> UInt64 {
        guard let seq = integer(value["seq"]), seq >= 1 else { throw Failure.invalid }
        return UInt64(seq)
    }

    /// Maximum JSON body per packet type (§2.4), checked before allocation.
    static let limits: [String: Int] = ["hello": 2048, "challenge": 2048, "client-proof": 2048, "offer": 8192,
                                        "handoff": 4096, "working": 1024, "setup": 263_168, "failed": 1024, "received": 1024]

    // MARK: Validation shared by both ends

    static func privateIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var bytes: [UInt8] = []
        for part in parts {
            guard (1...3).contains(part.count), part.allSatisfy({ $0.isASCII && $0.isNumber }), let byte = UInt8(part),
                  String(byte) == part else { return false }
            bytes.append(byte)
        }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) || (bytes[0] == 192 && bytes[1] == 168)
    }

    static func validSerial(_ value: String) -> Bool { value.range(of: "^[A-Z0-9]{10,32}$", options: .regularExpression) != nil }

    /// 1-80 characters (Unicode scalars, as the Mac's installer counts), trimmed, no control characters.
    static func validName(_ value: String) -> Bool {
        (1...80).contains(value.unicodeScalars.count) && value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    /// The printer access code: 1-128 UTF-8 bytes, no control characters (the Mac's Keychain rule).
    static func validAccessCode(_ value: Data) -> Bool {
        guard !value.isEmpty, value.count <= 128, let text = String(data: value, encoding: .utf8) else { return false }
        return !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
}

/// The offer (P4 plaintext, sealed by the PAKE): who the Mac is and the reply key.
struct StudioPairingOffer: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let sessionID: String
    /// The Mac's controller TLS pin (64 hex).
    let certificateSHA256: String
    /// SHA-256 of the Mac's current main printer serial, or nil for a new Mac.
    let printerSerialSHA256: String?
    let replyKey: Data
    var description: String { "<private Studio pairing offer>" }
    var debugDescription: String { description }

    static let keys: Set<String> = ["accepts", "kind", "mac", "protocol", "reply_key", "schema_version", "session"]

    func encoded() throws -> Data {
        guard StudioPairingV3.validSessionID(sessionID), StudioPairingV3.isSHA256(certificateSHA256),
              printerSerialSHA256.map(StudioPairingV3.isSHA256) ?? true, replyKey.count == StudioPairingV3.replyKeyBytes else {
            throw StudioPairingV3.Failure.invalid
        }
        return try StudioPairingV3.canonical([
            "accepts": ["printer"], "kind": "studio_pair_offer",
            "mac": ["certificate_sha256": certificateSHA256, "printer_serial_sha256": printerSerialSHA256 ?? NSNull()] as [String: Any],
            "protocol": StudioPairingV3.version, "reply_key": replyKey.base64EncodedString(),
            "schema_version": StudioPairingV3.schemaVersion, "session": sessionID] as [String: Any])
    }

    /// Strict: kind, protocol 3, this session, schema 1 and a 32-byte reply key, exactly (§2.4).
    static func decode(_ raw: Data, sessionID: String) throws -> StudioPairingOffer {
        let value = try StudioPairingV3.object(raw, keys: keys)
        guard value["kind"] as? String == "studio_pair_offer", StudioPairingV3.integer(value["protocol"]) == StudioPairingV3.version,
              StudioPairingV3.integer(value["schema_version"]) == StudioPairingV3.schemaVersion,
              value["session"] as? String == sessionID, StudioPairingV3.validSessionID(sessionID),
              (value["accepts"] as? [String]) == ["printer"],
              let mac = value["mac"] as? [String: Any], Set(mac.keys) == ["certificate_sha256", "printer_serial_sha256"],
              StudioPairingV3.isSHA256(mac["certificate_sha256"]),
              mac["printer_serial_sha256"] is NSNull || StudioPairingV3.isSHA256(mac["printer_serial_sha256"]) else {
            throw StudioPairingV3.Failure.invalid
        }
        let key = try StudioPairingV3.base64(value["reply_key"], count: StudioPairingV3.replyKeyBytes)
        return .init(sessionID: sessionID, certificateSHA256: mac["certificate_sha256"] as! String,
                     printerSerialSHA256: mac["printer_serial_sha256"] as? String, replyKey: key)
    }
}

/// The printer the iPad hands to the Mac. The access code is never part of any description.
final class StudioPrinterHandoff: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let name: String
    let host: String
    let serial: String
    private(set) var accessCode: Data
    var description: String { "<private Studio printer handoff>" }
    var debugDescription: String { description }

    init(name: String, host: String, serial: String, accessCode: Data) throws {
        guard StudioPairingV3.validName(name), StudioPairingV3.privateIPv4(host), StudioPairingV3.validSerial(serial),
              StudioPairingV3.validAccessCode(accessCode) else { throw StudioPairingV3.Failure.invalid }
        self.name = name; self.host = host; self.serial = serial; self.accessCode = accessCode
    }
    /// Best effort (review F9): `String`/JSON copies made while coding cannot be cleared.
    /// Over the code's own indices: a code handed in as a slice does not start at 0.
    func wipe() { accessCode.resetBytes(in: accessCode.startIndex..<accessCode.endIndex); accessCode.removeAll() }
    deinit { accessCode.resetBytes(in: accessCode.startIndex..<accessCode.endIndex) }

    var serialSHA256: String { StudioPairingV3.sha256(Data(serial.utf8)).map { String(format: "%02x", $0) }.joined() }
    func sameEndpoint(as other: StudioPrinterHandoff) -> Bool { serial == other.serial && host == other.host }
}

/// P5 plaintext (K_i2m, seq 1).
struct StudioPairingHandoffMessage: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let printer: StudioPrinterHandoff?
    /// True when the iPad confirmed "Use this printer on your Mac?".
    let confirmsSwitch: Bool
    var description: String { "<private Studio pairing handoff>" }
    var debugDescription: String { description }

    static let keys: Set<String> = ["kind", "printer", "schema_version", "session", "switch"]
    static let printerKeys: Set<String> = ["access_code", "host", "name", "serial"]

    func encoded(sessionID: String) throws -> Data {
        guard StudioPairingV3.validSessionID(sessionID) else { throw StudioPairingV3.Failure.invalid }
        var printerValue: Any = NSNull()
        if let printer {
            guard let code = String(data: printer.accessCode, encoding: .utf8) else { throw StudioPairingV3.Failure.invalid }
            printerValue = ["access_code": code, "host": printer.host, "name": printer.name, "serial": printer.serial]
        }
        return try StudioPairingV3.canonical(["kind": "studio_printer_handoff", "printer": printerValue,
            "schema_version": StudioPairingV3.schemaVersion, "session": sessionID, "switch": confirmsSwitch] as [String: Any])
    }

    static func decode(_ raw: Data, sessionID: String) throws -> StudioPairingHandoffMessage {
        let value = try StudioPairingV3.object(raw, keys: keys)
        guard value["kind"] as? String == "studio_printer_handoff", StudioPairingV3.integer(value["schema_version"]) == StudioPairingV3.schemaVersion,
              value["session"] as? String == sessionID, let confirms = StudioPairingV3.boolean(value["switch"]) else {
            throw StudioPairingV3.Failure.invalid
        }
        if value["printer"] is NSNull { return .init(printer: nil, confirmsSwitch: confirms) }
        guard let printer = value["printer"] as? [String: Any], Set(printer.keys) == printerKeys,
              let name = printer["name"] as? String, let host = printer["host"] as? String, let serial = printer["serial"] as? String,
              let code = printer["access_code"] as? String else { throw StudioPairingV3.Failure.invalid }
        return .init(printer: try StudioPrinterHandoff(name: name, host: host, serial: serial, accessCode: Data(code.utf8)), confirmsSwitch: confirms)
    }
}

/// The other v3 records: working (P6), failed (P7'), received (P8).
enum StudioPairingRecord {
    enum Stage: String, CaseIterable, Sendable { case saving, preparing, starting, checking }
    enum Reason: String, CaseIterable, Error, Sendable {
        case codeNotSaved = "code_not_saved", setupFailed = "setup_failed", busy, needsPrinter = "needs_printer"
        case needsSwitch = "needs_switch", printerRefused = "printer_refused", printerUnreachable = "printer_unreachable"
    }

    static func working(_ stage: Stage) throws -> Data {
        try StudioPairingV3.canonical(["kind": "studio_pair_working", "schema_version": 1, "stage": stage.rawValue] as [String: Any])
    }
    static func decodeWorking(_ raw: Data) throws -> Stage {
        let value = try StudioPairingV3.object(raw, keys: ["kind", "schema_version", "stage"])
        guard value["kind"] as? String == "studio_pair_working", StudioPairingV3.integer(value["schema_version"]) == 1,
              let stage = (value["stage"] as? String).flatMap(Stage.init(rawValue:)) else { throw StudioPairingV3.Failure.invalid }
        return stage
    }
    static func failed(_ reason: Reason) throws -> Data {
        try StudioPairingV3.canonical(["kind": "studio_pair_failed", "reason": reason.rawValue, "schema_version": 1] as [String: Any])
    }
    static func decodeFailed(_ raw: Data) throws -> Reason {
        let value = try StudioPairingV3.object(raw, keys: ["kind", "reason", "schema_version"])
        guard value["kind"] as? String == "studio_pair_failed", StudioPairingV3.integer(value["schema_version"]) == 1,
              let reason = (value["reason"] as? String).flatMap(Reason.init(rawValue:)) else { throw StudioPairingV3.Failure.invalid }
        return reason
    }
    static func received() throws -> Data {
        try StudioPairingV3.canonical(["kind": "studio_pair_received", "schema_version": 1] as [String: Any])
    }
    static func decodeReceived(_ raw: Data) throws {
        let value = try StudioPairingV3.object(raw, keys: ["kind", "schema_version"])
        guard value["kind"] as? String == "studio_pair_received", StudioPairingV3.integer(value["schema_version"]) == 1 else {
            throw StudioPairingV3.Failure.invalid
        }
    }
}

/// The v3 Bonjour TXT record (§2.2): exactly {v:"3", id, name, mac, state}. Hints only, never trusted.
enum StudioPairingAdvert {
    enum State: String { case new, ready }
    static func txt(sessionID: String, name: String, macHint: String, state: State) throws -> [String: String] {
        let record = ["v": "3", "id": sessionID, "name": name, "mac": macHint, "state": state.rawValue]
        guard valid(record) else { throw StudioPairingV3.Failure.invalid }
        return record
    }
    /// The first 16 hex characters of the controller certificate's SHA-256.
    static func macHint(certificateSHA256: String) -> String? {
        StudioPairingV3.isSHA256(certificateSHA256) ? String(certificateSHA256.prefix(16)) : nil
    }
    static func valid(_ record: [String: String]) -> Bool {
        guard Set(record.keys) == ["v", "id", "name", "mac", "state"], record["v"] == "3",
              let id = record["id"], StudioPairingV3.validSessionID(id),
              let name = record["name"], !name.isEmpty, name.utf8.count <= 80,
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let mac = record["mac"], mac.range(of: "^[0-9a-f]{16}$", options: .regularExpression) != nil,
              let state = record["state"], State(rawValue: state) != nil else { return false }
        return record.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 2 } <= 512
    }
}
