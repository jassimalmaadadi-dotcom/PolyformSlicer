import Foundation

/// What the camera's SDP says about its video track (RFC 4566, RFC 6184 §8):
/// the payload type, the track's control URL and the H.264 parameter sets.
struct StudioCameraTrack: Equatable, Sendable {
    let payloadType: Int
    let codec: String
    /// Absolute control URL for SETUP.
    let control: String
    /// SPS and PPS from sprop-parameter-sets (may be empty: then in-band).
    let parameterSets: [Data]

    /// Parses the first video track. `base` is the DESCRIBE URL (or Content-Base).
    static func parse(_ sdp: String, base: String) -> StudioCameraTrack? {
        guard sdp.utf8.count <= 65_536 else { return nil }
        var inVideo = false, payload: Int?, codec: String?, control: String?, sprop: [Data] = []
        var sessionControl: String?
        for raw in sdp.components(separatedBy: .newlines).prefix(2048) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("m=") {
                if inVideo { break }
                inVideo = line.hasPrefix("m=video ")
                if inVideo { payload = line.split(separator: " ").dropFirst(3).first.flatMap { Int($0) } }
                continue
            }
            if !inVideo {
                if line.hasPrefix("a=control:") { sessionControl = String(line.dropFirst(10)) }
                continue
            }
            if line.hasPrefix("a=rtpmap:") {
                let map = line.dropFirst(9).split(separator: " ")
                if map.count == 2, Int(map[0]) == payload { codec = map[1].split(separator: "/").first.map { $0.uppercased() } }
            } else if line.hasPrefix("a=control:") {
                control = String(line.dropFirst(10))
            } else if line.hasPrefix("a=fmtp:"), let range = line.range(of: "sprop-parameter-sets=") {
                let value = line[range.upperBound...].prefix { $0 != ";" && $0 != " " }
                sprop = value.split(separator: ",").compactMap { Data(base64Encoded: String($0)) }.filter { !$0.isEmpty && $0.count <= 1024 }
            }
        }
        guard let payload, (96...127).contains(payload) || payload < 96, let codec else { return nil }
        return StudioCameraTrack(payloadType: payload, codec: codec, control: resolve(control ?? sessionControl ?? "*", base: base),
                                 parameterSets: sprop)
    }

    /// RFC 2326 C.1.1: "*" or a relative control joins the base; an absolute one stays.
    static func resolve(_ control: String, base: String) -> String {
        if control.hasPrefix("rtsp://") || control.hasPrefix("rtsps://") { return control }
        if control == "*" || control.isEmpty { return base }
        return base.hasSuffix("/") ? base + control : base + "/" + control
    }
}

/// Splits the TCP stream after PLAY into interleaved RTP frames ("$", channel,
/// 16-bit length; RFC 2326 §10.12) and the odd RTSP reply (keep-alives).
struct StudioInterleavedReader: Sendable {
    enum Item: Equatable, Sendable { case frame(channel: UInt8, payload: Data), reply(Data) }
    private var buffer = Data()
    static let maximumBuffer = 4 * 1024 * 1024

    mutating func append(_ data: Data) throws -> [Item] {
        buffer.append(data)
        guard buffer.count <= Self.maximumBuffer else { throw StudioRTSPError.responseTooLarge }
        var items: [Item] = []
        while let first = buffer.first {
            if first == 0x24 {
                guard buffer.count >= 4 else { break }
                let start = buffer.startIndex
                let length = Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
                guard buffer.count >= 4 + length else { break }
                items.append(.frame(channel: buffer[start + 1], payload: Data(buffer[(start + 4)..<(start + 4 + length)])))
                buffer = Data(buffer[(start + 4 + length)...])
            } else if first == 0x52 { // "R": an RTSP reply (RTSP/1.0 …)
                guard let end = buffer.range(of: Data([13, 10, 13, 10])) else {
                    if buffer.count > StudioRTSPParser.maximumHeaderBytes { throw StudioRTSPError.malformedResponse }
                    break
                }
                let header = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                var length = 0
                for line in header.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                    length = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
                }
                guard length <= StudioRTSPParser.maximumBodyBytes else { throw StudioRTSPError.responseTooLarge }
                guard buffer.count >= end.upperBound - buffer.startIndex + length else { break }
                let stop = end.upperBound + length
                items.append(.reply(Data(buffer[..<stop])))
                buffer = Data(buffer[stop...])
            } else {
                throw StudioRTSPError.malformedResponse
            }
        }
        return items
    }
}

/// One RTP packet's header (RFC 3550 §5.1).
struct StudioRTPPacket: Equatable, Sendable {
    let payloadType: Int
    let marker: Bool
    let sequence: UInt16
    let timestamp: UInt32
    let payload: Data

    init?(_ data: Data) {
        guard data.count >= 12 else { return nil }
        let bytes = [UInt8](data)
        guard bytes[0] >> 6 == 2 else { return nil }
        let padding = bytes[0] & 0x20 != 0, extensionBit = bytes[0] & 0x10 != 0, csrc = Int(bytes[0] & 0x0F)
        marker = bytes[1] & 0x80 != 0
        payloadType = Int(bytes[1] & 0x7F)
        sequence = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        timestamp = UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
        var start = 12 + 4 * csrc
        guard bytes.count >= start else { return nil }
        if extensionBit {
            guard bytes.count >= start + 4 else { return nil }
            start += 4 + 4 * (Int(bytes[start + 2]) << 8 | Int(bytes[start + 3]))
            guard bytes.count >= start else { return nil }
        }
        var end = bytes.count
        if padding {
            let count = Int(bytes[bytes.count - 1])
            guard count > 0, end - count >= start else { return nil }
            end -= count
        }
        payload = Data(bytes[start..<end])
    }
}

/// Reassembles H.264 access units from RTP (RFC 6184: single NAL units,
/// STAP-A and FU-A). Waits for the first IDR; a lost packet drops the
/// access unit and waits for the next IDR, never showing a broken picture.
struct StudioH264Assembler: Sendable {
    struct AccessUnit: Equatable, Sendable {
        let nalUnits: [Data]
        let isIDR: Bool
        let timestamp: UInt32
    }

    private(set) var sps: Data?
    private(set) var pps: Data?
    private var units: [Data] = []
    private var fragment: Data?
    private var timestamp: UInt32?
    private var lastSequence: UInt16?
    private var broken = false
    private var waitingForIDR = true
    static let maximumAccessUnit = 2 * 1024 * 1024

    init(parameterSets: [Data] = []) {
        for set in parameterSets { remember(set) }
    }

    private mutating func remember(_ nal: Data) {
        guard let header = nal.first else { return }
        switch header & 0x1F {
        case 7: sps = nal
        case 8: pps = nal
        default: break
        }
    }

    /// The access units this packet completes (the marker bit, or a new timestamp).
    mutating func consume(_ packet: StudioRTPPacket) -> [AccessUnit] {
        var finished: [AccessUnit] = []
        if let lastSequence, packet.sequence != lastSequence &+ 1 {
            // A gap: what's being built is incomplete.
            broken = true; fragment = nil
        }
        lastSequence = packet.sequence
        if let timestamp, packet.timestamp != timestamp, !units.isEmpty || fragment != nil || broken {
            if let unit = finish() { finished.append(unit) }
        }
        timestamp = packet.timestamp
        let payload = packet.payload
        guard let header = payload.first else { return finished }
        switch header & 0x1F {
        case 1...23:
            add(payload)
        case 24: // STAP-A: 16-bit sizes, then NAL units.
            var index = payload.startIndex + 1
            while index + 2 <= payload.endIndex {
                let size = Int(payload[index]) << 8 | Int(payload[index + 1])
                index += 2
                guard size > 0, index + size <= payload.endIndex else { broken = true; break }
                add(Data(payload[index..<(index + size)]))
                index += size
            }
        case 28: // FU-A
            guard payload.count >= 2 else { broken = true; break }
            let indicator = payload[payload.startIndex], fu = payload[payload.startIndex + 1]
            let start = fu & 0x80 != 0, end = fu & 0x40 != 0
            let body = payload.dropFirst(2)
            if start {
                fragment = Data([(indicator & 0xE0) | (fu & 0x1F)]) + body
            } else if fragment != nil {
                fragment?.append(body)
            } else {
                broken = true
            }
            if (fragment?.count ?? 0) > Self.maximumAccessUnit { fragment = nil; broken = true }
            if end, let whole = fragment { fragment = nil; add(whole) }
        default:
            // STAP-B, MTAP, FU-B and reserved types aren't used by this camera profile.
            broken = true
        }
        if packet.marker, let unit = finish() { finished.append(unit) }
        return finished
    }

    private mutating func add(_ nal: Data) {
        guard !nal.isEmpty else { return }
        remember(nal)
        units.append(nal)
        if units.reduce(0, { $0 + $1.count }) > Self.maximumAccessUnit { units.removeAll(); broken = true }
    }

    private mutating func finish() -> AccessUnit? {
        defer { units.removeAll(); fragment = nil; broken = false }
        guard !units.isEmpty, !broken else {
            if broken { waitingForIDR = true }
            return nil
        }
        let isIDR = units.contains { ($0.first ?? 0) & 0x1F == 5 }
        if waitingForIDR {
            guard isIDR, sps != nil, pps != nil else { return nil }
            waitingForIDR = false
        }
        // Parameter sets travel in the format description, not in samples.
        let pictures = units.filter { let type = ($0.first ?? 0) & 0x1F; return type != 7 && type != 8 && type != 9 }
        guard !pictures.isEmpty else { return nil }
        return AccessUnit(nalUnits: pictures, isIDR: isIDR, timestamp: timestamp ?? 0)
    }
}
