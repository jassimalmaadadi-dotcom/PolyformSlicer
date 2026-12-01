import CoreFoundation
import CoreMedia
import CryptoKit
import Foundation

struct StudioH264Configuration: Sendable, Equatable {
    let id: String
    let sps: Data
    let pps: Data
    let width: Int
    let height: Int
}

struct StudioH264Picture: Sendable {
    let formatID: String
    let timestamp: UInt32
    let isIDR: Bool
    let nals: [Data]
    let receivedMonotonic: Double
}

enum StudioH264CameraRecord: Sendable {
    case configuration(StudioH264Configuration)
    case picture(StudioH264Picture)
    case closed
    case failed
}

/// Flat camera metadata has no arrays/objects. Reject duplicate keys, including
/// escaped equivalents, before JSONSerialization can fold them together.
enum StudioCameraFlatJSON {
    static func object(_ data: Data) throws -> [String: Any] {
        let bytes = Array(data)
        var offset = 0, keys = Set<String>()
        func whitespace() { while offset < bytes.count, [9, 10, 13, 32].contains(bytes[offset]) { offset += 1 } }
        func string() -> Data? {
            guard offset < bytes.count, bytes[offset] == 34 else { return nil }
            let start = offset; offset += 1
            var escaped = false
            while offset < bytes.count {
                let byte = bytes[offset]; offset += 1
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { return Data(bytes[start..<offset]) }
            }
            return nil
        }
        whitespace()
        guard offset < bytes.count, bytes[offset] == 123 else { throw StudioCameraError.invalidFrame }
        offset += 1
        while true {
            whitespace()
            guard let token = string(),
                  let key = try? JSONSerialization.jsonObject(with: token, options: [.fragmentsAllowed]) as? String,
                  keys.insert(key).inserted else { throw StudioCameraError.invalidFrame }
            whitespace()
            guard offset < bytes.count, bytes[offset] == 58 else { throw StudioCameraError.invalidFrame }
            offset += 1; whitespace()
            guard offset < bytes.count else { throw StudioCameraError.invalidFrame }
            if bytes[offset] == 34 {
                guard string() != nil else { throw StudioCameraError.invalidFrame }
            } else {
                guard bytes[offset] != 123, bytes[offset] != 91 else { throw StudioCameraError.invalidFrame }
                let start = offset
                while offset < bytes.count, bytes[offset] != 44, bytes[offset] != 125 { offset += 1 }
                guard offset > start else { throw StudioCameraError.invalidFrame }
            }
            whitespace()
            guard offset < bytes.count else { throw StudioCameraError.invalidFrame }
            if bytes[offset] == 125 { offset += 1; break }
            guard bytes[offset] == 44 else { throw StudioCameraError.invalidFrame }
            offset += 1
        }
        whitespace()
        guard offset == bytes.count,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == keys else { throw StudioCameraError.invalidFrame }
        return object
    }

    static func integer(_ value: Any?, maximum: UInt64 = UInt64.max) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0,
              number.doubleValue.rounded(.down) == number.doubleValue,
              let result = UInt64(number.stringValue), result <= maximum else { return nil }
        return result
    }
    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
        return number.doubleValue
    }
}

/// One viewer/source epoch. A cached configuration may be old; only original
/// picture receipts can advance freshness. No metadata refresh retimes pixels.
struct StudioH264CameraDecoder {
    static let maximumPayload = 1_048_576
    static let maximumMetadata = 16_384
    static let maximumRecord = 4 + maximumMetadata + maximumPayload
    private var buffer = Data()
    private let session: UUID
    private let printer: String
    private var source: UUID?
    private var serialHash: String?
    private var sequence: UInt64 = 0
    private var terminal = false
    private var format: StudioH264Configuration?
    private var awaitsIDR = true
    private var lastTimestamp: UInt32?
    private var lastReceipt: Double?

    init(session: UUID, printer: String) { self.session = session; self.printer = printer }

    mutating func append(_ bytes: Data) throws -> [StudioH264CameraRecord] {
        guard !terminal, bytes.count <= 65_536,
              buffer.count + bytes.count <= Self.maximumRecord + 65_540 else { throw StudioCameraError.invalidFrame }
        buffer.append(bytes)
        var output: [StudioH264CameraRecord] = []
        while buffer.count >= 4 {
            let length = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard (5...Self.maximumRecord).contains(length) else { throw StudioCameraError.invalidFrame }
            guard buffer.count >= length + 4 else { break }
            guard !terminal else { throw StudioCameraError.invalidFrame }
            let metadataLength = buffer.dropFirst(4).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard (1...Self.maximumMetadata).contains(metadataLength), metadataLength <= length - 4 else {
                throw StudioCameraError.invalidFrame
            }
            let metadata = buffer.subdata(in: 8..<(8 + metadataLength))
            let payload = buffer.subdata(in: (8 + metadataLength)..<(4 + length))
            buffer = Data(buffer.dropFirst(4 + length))
            output.append(try record(metadata, payload: payload))
        }
        return output
    }

    mutating func finish() throws {
        guard buffer.isEmpty, terminal else { throw StudioCameraError.invalidFrame }
    }

    private mutating func record(_ metadata: Data, payload: Data) throws -> StudioH264CameraRecord {
        let object = try StudioCameraFlatJSON.object(metadata)
        let common: Set<String> = ["schema_version", "kind", "session_id", "printer_id", "source_session_id", "serial_sha256", "sequence", "received_monotonic"]
        guard StudioCameraFlatJSON.integer(object["schema_version"]) == 2,
              let kind = object["kind"] as? String,
              let id = object["session_id"] as? String, UUID(uuidString: id) == session,
              object["printer_id"] as? String == printer,
              let sourceText = object["source_session_id"] as? String, let incomingSource = UUID(uuidString: sourceText),
              let hash = object["serial_sha256"] as? String, Self.hash(hash),
              let incoming = StudioCameraFlatJSON.integer(object["sequence"]), incoming > sequence,
              let received = StudioCameraFlatJSON.number(object["received_monotonic"]),
              source == nil || source == incomingSource, serialHash == nil || serialHash == hash else {
            throw StudioCameraError.changedSource
        }
        source = incomingSource; serialHash = hash; sequence = incoming
        switch kind {
        case "config":
            guard Set(object.keys) == common.union(["format_id", "sps", "pps", "width", "height", "timescale"]), payload.isEmpty,
                  let id = object["format_id"] as? String, Self.hash(id),
                  let spsText = object["sps"] as? String, let sps = Data(base64Encoded: spsText),
                  let ppsText = object["pps"] as? String, let pps = Data(base64Encoded: ppsText),
                  !sps.isEmpty, sps.count <= 4096, !pps.isEmpty, pps.count <= 4096,
                  sps.base64EncodedString() == spsText, pps.base64EncodedString() == ppsText,
                  sps.first.map({ $0 & 31 == 7 }) == true, pps.first.map({ $0 & 31 == 8 }) == true,
                  let width = StudioCameraFlatJSON.integer(object["width"], maximum: 3840), width > 0,
                  let height = StudioCameraFlatJSON.integer(object["height"], maximum: 2160), height > 0,
                  StudioCameraFlatJSON.integer(object["timescale"]) == 90_000,
                  Self.formatID(sps: sps, pps: pps) == id,
                  let description = StudioH264SampleMaker.makeFormat(sps: sps, pps: pps) else {
                throw StudioCameraError.invalidFrame
            }
            let size = CMVideoFormatDescriptionGetPresentationDimensions(description, usePixelAspectRatio: true, useCleanAperture: true)
            guard size.width.isFinite, size.height.isFinite,
                  Int(size.width.rounded()) == Int(width), Int(size.height.rounded()) == Int(height) else {
                throw StudioCameraError.invalidFrame
            }
            let value = StudioH264Configuration(id: id, sps: sps, pps: pps, width: Int(width), height: Int(height))
            format = value; awaitsIDR = true
            return .configuration(value)
        case "frame":
            guard Set(object.keys) == common.union(["format_id", "rtp_timestamp", "is_idr"]),
                  let format, object["format_id"] as? String == format.id,
                  let timestamp = StudioCameraFlatJSON.integer(object["rtp_timestamp"], maximum: UInt64(UInt32.max)),
                  let flag = object["is_idr"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
                  !payload.isEmpty, payload.count <= Self.maximumPayload,
                  lastReceipt == nil || received >= lastReceipt! else { throw StudioCameraError.invalidFrame }
            let nals = try Self.nals(payload)
            let isIDR = nals.contains { $0.first.map { $0 & 31 == 5 } == true }
            guard isIDR == flag.boolValue, nals.contains(where: { $0.first.map { [1, 5].contains(Int($0 & 31)) } == true }),
                  !awaitsIDR || isIDR else { throw StudioCameraError.invalidFrame }
            let stamp = UInt32(timestamp)
            if let lastTimestamp {
                let delta = stamp &- lastTimestamp
                guard delta > 0, delta < 0x8000_0000 else { throw StudioCameraError.invalidFrame }
            }
            awaitsIDR = false; lastTimestamp = stamp; lastReceipt = received
            return .picture(.init(formatID: format.id, timestamp: stamp, isIDR: isIDR,
                                  nals: nals, receivedMonotonic: received))
        case "closed", "error":
            guard payload.isEmpty,
                  Set(object.keys) == (kind == "error" ? common.union(["code"]) : common) else { throw StudioCameraError.invalidFrame }
            if kind == "error" {
                guard let code = object["code"] as? String,
                      ["invalid_configuration", "credential_unavailable", "invalid_credential", "trust_unavailable", "tls_rejected",
                       "network_unavailable", "authentication_rejected", "protocol_rejected", "connection_timeout", "first_frame_timeout",
                       "frame_stale", "output_unavailable", "cancelled", "unsupported_video", "source_changed", "camera_busy"].contains(code) else {
                    throw StudioCameraError.invalidFrame
                }
            }
            terminal = true
            return kind == "closed" ? .closed : .failed
        default: throw StudioCameraError.invalidFrame
        }
    }

    static func formatID(sps: Data, pps: Data) -> String {
        var bytes = Data()
        for item in [sps, pps] {
            var size = UInt32(item.count).bigEndian
            withUnsafeBytes(of: &size) { bytes.append(contentsOf: $0) }; bytes.append(item)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    private static func hash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func nals(_ bytes: Data) throws -> [Data] {
        var offset = 0, output: [Data] = []
        while offset < bytes.count {
            guard output.count < 256, bytes.count - offset >= 4 else { throw StudioCameraError.invalidFrame }
            let count = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }; offset += 4
            guard count > 0, count <= bytes.count - offset else { throw StudioCameraError.invalidFrame }
            let nal = bytes.subdata(in: offset..<(offset + count)); offset += count
            guard let first = nal.first, first & 0x80 == 0, (1...23).contains(first & 31) else { throw StudioCameraError.invalidFrame }
            output.append(nal)
        }
        return output
    }
}

struct StudioH264Heartbeat: Sendable {
    let sessionID: UUID
    let printerID: String
    let nonce: UUID
    let serverMonotonic: Double
}

/// If the server clock was sampled between request send and response receive,
/// its offset lies in [send-server, receive-server]. Use the older bound for
/// worst-case picture age, including network delay. Never equate device uptimes.
struct StudioH264ClockBound: Sendable {
    let lowerOffset: Double
    let upperOffset: Double
    let measuredAt: Double
    init(sent: Double, received: Double, server: Double) throws {
        guard sent.isFinite, received.isFinite, server.isFinite, sent >= 0, server >= 0,
              received >= sent, received - sent <= 1.5 else { throw StudioCameraError.staleFrame }
        lowerOffset = sent - server; upperOffset = received - server; measuredAt = received
    }
    func worstAge(serverReceipt: Double, now: Double) throws -> Double {
        guard serverReceipt.isFinite, serverReceipt >= 0, now.isFinite, now >= measuredAt,
              now - measuredAt <= 6 else { throw StudioCameraError.staleFrame }
        let oldest = now - serverReceipt - lowerOffset
        // A negative youngest candidate can be ordinary RTT uncertainty. A
        // negative oldest candidate would be future-dated under every offset.
        guard oldest >= 0, oldest <= 2.5 else { throw StudioCameraError.staleFrame }
        return oldest
    }
}
