import Foundation

// MQTT 3.1.1 framing, independent of Network.framework and printer credentials.
// Protocol: https://docs.oasis-open.org/mqtt/mqtt/v3.1.1/os/mqtt-v3.1.1-os.html
enum StudioMQTTError: Error, Equatable {
    case malformedPacket, packetTooLarge, truncatedPacket, invalidInput
    case unexpectedPacket, authenticationRejected(UInt8), subscriptionRejected
}

struct StudioMQTTPacket: Equatable {
    let header: UInt8
    let body: Data
    var type: UInt8 { header >> 4 }
}

struct StudioMQTTCodec {
    static let maximumFrameBody = 512 * 1024
    static let maximumJSONBytes = 256 * 1024
    // One incomplete maximum frame plus the transport's next bounded read.
    static let maximumBufferedBytes = maximumFrameBody + 5 + 64 * 1024
    private(set) var buffered = Data()

    mutating func append(_ incoming: Data) throws -> [StudioMQTTPacket] {
        guard incoming.count <= Self.maximumBufferedBytes - buffered.count else { throw StudioMQTTError.packetTooLarge }
        buffered.append(incoming)
        var packets: [StudioMQTTPacket] = []
        var cursor = 0
        while cursor < buffered.count {
            let start = cursor
            let header = buffered[start]
            try Self.validateHeader(header)
            var length = 0
            var multiplier = 1
            var lengthBytes = 0
            var complete = false
            while lengthBytes < 4 {
                let index = start + 1 + lengthBytes
                guard index < buffered.count else { break }
                let digit = buffered[index]
                length += Int(digit & 0x7f) * multiplier
                lengthBytes += 1
                guard length <= Self.maximumFrameBody else { throw StudioMQTTError.packetTooLarge }
                if digit & 0x80 == 0 {
                    guard lengthBytes == 1 || digit != 0 else { throw StudioMQTTError.malformedPacket }
                    complete = true
                    break
                }
                if lengthBytes == 4 { throw StudioMQTTError.malformedPacket }
                multiplier *= 128
            }
            guard complete else { break }
            let bodyStart = start + 1 + lengthBytes
            guard length <= buffered.count - bodyStart else { break }
            guard packets.count < 4096 else { throw StudioMQTTError.packetTooLarge }
            packets.append(StudioMQTTPacket(header: header, body: Data(buffered[bodyStart..<(bodyStart + length)])))
            cursor = bodyStart + length
        }
        if cursor > 0 { buffered = Data(buffered.dropFirst(cursor)) }
        return packets
    }

    func finish() throws {
        guard buffered.isEmpty else { throw StudioMQTTError.truncatedPacket }
    }

    static func validSerial(_ serial: String) -> Bool {
        !serial.isEmpty && serial.utf8.count <= 63 && serial.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }

    static func connect(clientID: String, accessCode: String, keepAlive: UInt16 = 30) throws -> Data {
        guard !clientID.isEmpty, clientID.utf8.count <= 64, !accessCode.isEmpty,
              accessCode.utf8.count <= 128, keepAlive > 0 else { throw StudioMQTTError.invalidInput }
        var body = try string("MQTT")
        body.append(contentsOf: [4, 0xc2]) // 3.1.1; username, password, clean session; no Will.
        body.append(contentsOf: word(keepAlive))
        body.append(try string(clientID))
        body.append(try string("bblp"))
        // MQTT passwords are binary data, not the protocol's UTF-8 String type.
        let password = Data(accessCode.utf8)
        body.append(contentsOf: word(UInt16(password.count)))
        body.append(password)
        return try frame(header: 0x10, body: body)
    }

    static func subscribe(serial: String, packetID: UInt16) throws -> Data {
        guard validSerial(serial), packetID != 0 else { throw StudioMQTTError.invalidInput }
        var body = Data(word(packetID))
        body.append(try string("device/\(serial)/report"))
        body.append(1) // Accept QoS 0 or 1; do not request QoS 2.
        return try frame(header: 0x82, body: body)
    }

    static func puback(packetID: UInt16) throws -> Data {
        guard packetID != 0 else { throw StudioMQTTError.invalidInput }
        return Data([0x40, 2] + word(packetID))
    }

    static let ping = Data([0xc0, 0])
    static let disconnect = Data([0xe0, 0])

    // These two fixed queries are the entire application PUBLISH surface.
    // Wire reference: github.com/Doridian/OpenBambuAPI/blob/main/mqtt.md
    static func readQueries(serial: String, sequence: UInt64) throws -> [Data] {
        guard validSerial(serial), sequence < UInt64.max else { throw StudioMQTTError.invalidInput }
        let queries: [[String: Any]] = [
            ["pushing": ["sequence_id": String(sequence), "command": "pushall", "version": 1, "push_target": 1]],
            ["info": ["sequence_id": String(sequence + 1), "command": "get_version"]]
        ]
        return try queries.map { query in
            var body = try string("device/\(serial)/request")
            body.append(try JSONSerialization.data(withJSONObject: query, options: [.sortedKeys]))
            return try frame(header: 0x30, body: body) // QoS 0, no retain.
        }
    }

    /// The existing version read, independently addressable for a deferred bootstrap.
    static func versionReadQuery(serial: String, sequence: UInt64) throws -> Data {
        guard validSerial(serial) else { throw StudioMQTTError.invalidInput }
        let query: [String: Any] = ["info": ["sequence_id": String(sequence), "command": "get_version"]]
        var body = try string("device/\(serial)/request")
        body.append(try JSONSerialization.data(withJSONObject: query, options: [.sortedKeys]))
        return try frame(header: 0x30, body: body)
    }

    /// The only printer commands this app sends, over the owner's local
    /// connection (LAN-only + Developer Mode): start a print of an uploaded
    /// project, and the read-only H2C hotend assignment query Bambu Studio
    /// sends before such a print. Anything else is rejected here.
    static let printerCommands: Set<String> = ["project_file", "get_auto_nozzle_mapping"]

    static func printerCommand(serial: String, json: Data) throws -> Data {
        guard validSerial(serial), !json.isEmpty, json.count <= 64 * 1024,
              let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any], object.count == 1,
              let print = object["print"] as? [String: Any],
              let command = print["command"] as? String, printerCommands.contains(command),
              let sequence = print["sequence_id"] as? String, !sequence.isEmpty, sequence.utf8.count <= 20,
              sequence.utf8.allSatisfy({ (48...57).contains($0) }) else { throw StudioMQTTError.invalidInput }
        var body = try string("device/\(serial)/request")
        body.append(json)
        // QoS 0, no retain. Bambu Studio builds project_file inside its closed plugin,
        // so its QoS there can't be seen; QoS 0 until a supervised check says otherwise.
        return try frame(header: 0x30, body: body)
    }

    /// The commands Bambu Studio publishes with QoS 1 (DeviceManager publish_json(…, 1),
    /// docs/specs/mqtt-qos1.md 3.1). Everything else stays QoS 0.
    static let acknowledgedRoutes: Set<String> = [
        "info.get_version", "print.stop", "print.pause", "print.resume", "print.idle_ignore", "print.ignore",
        "print.close_air_filt", "print.buzzer_ctrl", "print.set_nozzle_temp", "print.refresh_nozzle", "print.set_ctt",
        "print.select_extruder", "print.skip_objects",
    ]

    /// A command's route ("print.pause") and sequence ID, from its one-envelope JSON.
    static func commandIdentity(_ json: Data) -> (route: String, sequence: String)? {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any], object.count == 1,
              let envelope = object.keys.first, let payload = object[envelope] as? [String: Any],
              let command = payload["command"] as? String, let sequence = payload["sequence_id"] as? String else { return nil }
        return (envelope + "." + command, sequence)
    }

    static func publication(_ packet: StudioMQTTPacket, expectedTopic: String) throws -> (data: Data, packetID: UInt16?) {
        guard packet.type == 3, packet.body.count >= 2 else { throw StudioMQTTError.malformedPacket }
        try validateHeader(packet.header)
        let body = packet.body
        let topicLength = Int(body[0]) * 256 + Int(body[1])
        guard topicLength > 0, topicLength <= body.count - 2 else { throw StudioMQTTError.malformedPacket }
        guard let topic = String(data: body[2..<(2 + topicLength)], encoding: .utf8), topic == expectedTopic else {
            throw StudioMQTTError.unexpectedPacket
        }
        var position = 2 + topicLength
        var packetID: UInt16?
        if (packet.header >> 1) & 3 == 1 {
            guard body.count - position >= 2 else { throw StudioMQTTError.malformedPacket }
            let identifier = UInt16(body[position]) * 256 + UInt16(body[position + 1])
            guard identifier != 0 else { throw StudioMQTTError.malformedPacket }
            packetID = identifier
            position += 2
        }
        guard body.count - position <= maximumJSONBytes else { throw StudioMQTTError.packetTooLarge }
        let json = Data(body.dropFirst(position))
        guard !json.isEmpty, (try? JSONSerialization.jsonObject(with: json)) is [String: Any] else {
            throw StudioMQTTError.malformedPacket
        }
        return (json, packetID)
    }

    static func frame(header: UInt8, body: Data) throws -> Data {
        guard body.count <= maximumFrameBody else { throw StudioMQTTError.packetTooLarge }
        try validateHeader(header)
        var output = Data([header])
        var remaining = body.count
        repeat {
            var digit = UInt8(remaining % 128)
            remaining /= 128
            if remaining > 0 { digit |= 0x80 }
            output.append(digit)
        } while remaining > 0
        output.append(body)
        return output
    }

    private static func validateHeader(_ header: UInt8) throws {
        let type = header >> 4
        let flags = header & 0x0f
        guard (1...14).contains(type) else { throw StudioMQTTError.malformedPacket }
        if type == 3 {
            let qos = (flags >> 1) & 3
            guard qos <= 1, !(qos == 0 && flags & 8 != 0) else { throw StudioMQTTError.malformedPacket }
        } else {
            let expected: UInt8 = [6, 8, 10].contains(type) ? 2 : 0
            guard flags == expected else { throw StudioMQTTError.malformedPacket }
        }
    }

    private static func word(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xff)] }

    private static func string(_ value: String) throws -> Data {
        let bytes = Data(value.utf8)
        guard bytes.count <= 65535, !value.unicodeScalars.contains(where: {
            $0.value == 0 || (0xfdd0...0xfdef).contains($0.value) || $0.value & 0xffff >= 0xfffe
        }) else { throw StudioMQTTError.invalidInput }
        var result = Data(word(UInt16(bytes.count)))
        result.append(bytes)
        return result
    }
}

// Pure receive-side state machine; only it can establish a subscribed session.
struct StudioMQTTReadSession {
    enum Phase: Equatable { case awaitingConnack, awaitingSuback, subscribed }
    /// `acknowledged`: the broker's PUBACK for one of our QoS 1 commands.
    enum Action: Equatable { case send(Data), subscribed, message(Data), pingResponse, acknowledged(UInt16) }
    let serial: String
    let subscriptionID: UInt16 = 1
    private(set) var phase: Phase = .awaitingConnack
    private var earlyMessages: [Data] = []
    private var earlyBytes = 0

    init(serial: String) { self.serial = serial }

    mutating func receive(_ packet: StudioMQTTPacket) throws -> [Action] {
        switch packet.type {
        case 2:
            guard phase == .awaitingConnack, packet.header == 0x20, packet.body.count == 2,
                  packet.body[0] == 0, packet.body[1] <= 5 else { throw StudioMQTTError.unexpectedPacket }
            guard packet.body[1] == 0 else { throw StudioMQTTError.authenticationRejected(packet.body[1]) }
            phase = .awaitingSuback
            return [.send(try StudioMQTTCodec.subscribe(serial: serial, packetID: subscriptionID))]
        case 9:
            guard phase == .awaitingSuback, packet.header == 0x90, packet.body.count == 3,
                  UInt16(packet.body[0]) * 256 + UInt16(packet.body[1]) == subscriptionID else {
                throw StudioMQTTError.unexpectedPacket
            }
            guard packet.body[2] == 0 || packet.body[2] == 1 else { throw StudioMQTTError.subscriptionRejected }
            phase = .subscribed
            let actions: [Action] = [.subscribed] + earlyMessages.map { .message($0) }
            earlyMessages.removeAll(); earlyBytes = 0
            return actions
        case 3:
            guard phase != .awaitingConnack else { throw StudioMQTTError.unexpectedPacket }
            let publication = try StudioMQTTCodec.publication(packet, expectedTopic: "device/\(serial)/report")
            var actions: [Action] = []
            if let id = publication.packetID { actions.append(.send(try StudioMQTTCodec.puback(packetID: id))) }
            // The callback has no retained/freshness field. A stored broker report
            // must not masquerade as fresh printer telemetry; request a new snapshot.
            if packet.header & 1 != 0 { return actions }
            if phase == .subscribed { actions.append(.message(publication.data)) }
            else {
                // MQTT permits reports before SUBACK; retain a bounded prefix until acceptance.
                guard earlyMessages.count < 16, publication.data.count <= StudioMQTTCodec.maximumJSONBytes - earlyBytes else {
                    throw StudioMQTTError.packetTooLarge
                }
                earlyMessages.append(publication.data); earlyBytes += publication.data.count
            }
            return actions
        case 13:
            guard phase == .subscribed, packet.header == 0xd0, packet.body.isEmpty else { throw StudioMQTTError.unexpectedPacket }
            return [.pingResponse]
        case 4:
            // PUBACK for a QoS 1 command: exactly a two-byte, non-zero packet ID.
            guard phase == .subscribed, packet.header == 0x40, packet.body.count == 2 else { throw StudioMQTTError.unexpectedPacket }
            let identifier = UInt16(packet.body[0]) * 256 + UInt16(packet.body[1])
            guard identifier != 0 else { throw StudioMQTTError.malformedPacket }
            return [.acknowledged(identifier)]
        default:
            throw StudioMQTTError.unexpectedPacket
        }
    }
}
