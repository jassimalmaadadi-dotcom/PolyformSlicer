import XCTest
import Network
#if STUDIO_TRUST_STANDALONE
@testable import StudioLANProbe
#else
@testable import Studio
#endif

final class StudioMQTTTests: XCTestCase {
    private let serial = "TESTSERIAL123"

    func testInitialPermissionWaitRemainsFiniteAndCanProceedAfterOwnerAllows() {
        let opening = StudioLANConnectionDeadline(stage: .connection, startedAt: 100)
        for instant in [100.0, 104, 112, 124.99] {
            XCTAssertNil(StudioLANConnectionDeadline.failureWhileWaiting(.posix(.ENETDOWN)))
            XCTAssertNil(opening.failure(at: instant, localNetworkDenied: true),
                         "A denied path before the deadline can still represent an unanswered first-use prompt.")
        }
        // The owner grants access, then TLS readiness starts a separate bounded
        // authentication window; previous denied-path observations aren't sticky.
        let authentication = StudioLANConnectionDeadline(stage: .authentication, startedAt: 112)
        XCTAssertTrue(authentication.failure(at: 127, localNetworkDenied: false)?.contains("access code") == true)
        XCTAssertNil(authentication.failure(at: 126.99, localNetworkDenied: false))
        XCTAssertNotEqual(authentication.failure(at: 127, localNetworkDenied: false), StudioLANConnectionDeadline.permissionFailure)
        XCTAssertEqual(opening.failure(at: 125, localNetworkDenied: true), StudioLANConnectionDeadline.permissionFailure)
        XCTAssertNotEqual(opening.failure(at: 125, localNetworkDenied: false), StudioLANConnectionDeadline.permissionFailure)
    }

    func testTLSWaitingFailureNeverGetsPermissionGraceAndSubscriptionRemainsBounded() {
        XCTAssertEqual(StudioLANConnectionDeadline.failureWhileWaiting(.tls(-9808)), StudioLANConnectionDeadline.certificateFailure)
        let subscription = StudioLANConnectionDeadline(stage: .subscription, startedAt: 200)
        XCTAssertNil(subscription.failure(at: 214.99, localNetworkDenied: false))
        let missingStatus = subscription.failure(at: 215, localNetworkDenied: false)
        XCTAssertTrue(missingStatus?.contains("Sign-in succeeded") == true)
        XCTAssertFalse(missingStatus?.contains("access code") == true)
        XCTAssertEqual(subscription.failure(at: 215, localNetworkDenied: true), StudioLANConnectionDeadline.permissionFailure)
    }

    func testConnectDeclaresMQTT311CleanSessionAndCredentials() throws {
        let packet = try decode(StudioMQTTCodec.connect(clientID: "Studio-iPad-test", accessCode: "testcode", keepAlive: 30))
        XCTAssertEqual(packet.header, 0x10)
        XCTAssertEqual(Array(packet.body.prefix(10)), [0, 4, 77, 81, 84, 84, 4, 0xc2, 0, 30])
        var offset = 10
        XCTAssertEqual(try readString(packet.body, offset: &offset), "Studio-iPad-test")
        XCTAssertEqual(try readString(packet.body, offset: &offset), "bblp")
        XCTAssertEqual(try readString(packet.body, offset: &offset), "testcode")
        XCTAssertEqual(offset, packet.body.count)
    }

    func testEveryFragmentBoundaryAndCoalescedPackets() throws {
        let message = try report(json: ["print": ["command": "push_status", "gcode_state": "IDLE", "padding": String(repeating: "x", count: 400)]])
        let wire = try StudioMQTTCodec.frame(header: message.header, body: message.body)
        for boundary in 0...wire.count {
            var decoder = StudioMQTTCodec()
            let first = try decoder.append(Data(wire.prefix(boundary)))
            let second = try decoder.append(Data(wire.dropFirst(boundary)))
            XCTAssertEqual(first + second, [message], "Boundary \(boundary)")
            XCTAssertNoThrow(try decoder.finish())
        }
        var decoder = StudioMQTTCodec()
        let all = try decoder.append(Data([0x20, 2, 0, 0, 0x90, 3, 0, 1, 1]) + wire + Data([0xd0, 0]))
        XCTAssertEqual(all.map(\.type), [2, 9, 3, 13])
        XCTAssertEqual(all[2], message)
        XCTAssertTrue(decoder.buffered.isEmpty)
    }

    func testStopPublicationRejectsBufferedReplacementFrame() throws {
        let replacement = try report(json: ["print": ["command": "push_status", "msg": 0,
            "gcode_state": "PAUSE", "job_id": "0", "task_id": "41028", "gcode_file": "bracket.gcode"]])
        let wire = try StudioMQTTCodec.frame(header: replacement.header, body: replacement.body)
        let now = StudioDeviceStore.TransportReceipt(receivedAt: Date(), receivedUptime: 100)
        let session = UUID()
        func permit(_ taskID: String) -> StudioStopPublicationPermit {
            let task = StudioPrinterTaskIdentity(transportSessionID: session, printerSerialSHA256: String(repeating: "a", count: 64),
                jobID: nil, taskID: taskID, filename: "bracket.gcode", state: "PAUSE",
                receivedAt: now.receivedAt, receivedUptime: now.receivedUptime)
            return StudioStopPublicationPermit(fence: .init(), task: task, serial: serial, sequence: "987",
                                               requested: now, timeout: 10, clock: { now })
        }
        var publications = 0
        for boundary in 1..<wire.count {
            var codec = StudioMQTTCodec()
            let approved = permit("41027")
            XCTAssertTrue(try codec.append(Data(wire.prefix(boundary))).isEmpty)
            XCTAssertFalse(codec.buffered.isEmpty)
            XCTAssertFalse(approved.publish(serial: serial, codec: codec) { publications += 1 })
            XCTAssertEqual(try codec.append(Data(wire.dropFirst(boundary))), [replacement])
            XCTAssertTrue(codec.buffered.isEmpty)
            XCTAssertFalse(approved.publish(serial: serial, codec: codec) { publications += 1 },
                           "Finishing the frame cannot resurrect the old confirmation.")
        }
        XCTAssertEqual(publications, 0)
        let fresh = permit("41028")
        XCTAssertTrue(fresh.publish(serial: serial, codec: .init()) { publications += 1 })
        XCTAssertEqual(publications, 1)
    }

    func testBytewiseMultibyteRemainingLength() throws {
        let packet = try report(json: ["print": ["padding": String(repeating: "x", count: 17000)]])
        let wire = try StudioMQTTCodec.frame(header: packet.header, body: packet.body)
        var decoder = StudioMQTTCodec()
        var received: [StudioMQTTPacket] = []
        for byte in wire { received += try decoder.append(Data([byte])) }
        XCTAssertEqual(received, [packet])
        XCTAssertNoThrow(try decoder.finish())
    }

    func testMalformedRemainingLengthsReservedFlagsAndTruncation() throws {
        let malformed: [[UInt8]] = [[0x30, 0x80, 0], [0x30, 0x80, 0x80, 0x80, 0x80], [0x21, 2, 0, 0],
                                    [0, 0], [0xf0, 0], [0x34, 0], [0x36, 0], [0x38, 0]]
        for bytes in malformed {
            var decoder = StudioMQTTCodec()
            XCTAssertThrowsError(try decoder.append(Data(bytes)), "Malformed frame \(bytes)")
        }
        let truncated: [[UInt8]] = [[0x30], [0x30, 0x80], [0x20, 2, 0], [0x30, 3, 0, 1]]
        for bytes in truncated {
            var decoder = StudioMQTTCodec()
            XCTAssertEqual(try decoder.append(Data(bytes)), [])
            XCTAssertThrowsError(try decoder.finish()) { XCTAssertEqual($0 as? StudioMQTTError, .truncatedPacket) }
        }
    }

    func testDeclaredFrameAndBufferLimitsFailBeforeGrowing() throws {
        var decoder = StudioMQTTCodec()
        // 524289, one byte above the maximum body size, with no body received.
        XCTAssertThrowsError(try decoder.append(Data([0x30, 0x81, 0x80, 0x20]))) {
            XCTAssertEqual($0 as? StudioMQTTError, .packetTooLarge)
        }
        decoder = StudioMQTTCodec()
        XCTAssertThrowsError(try decoder.append(Data(repeating: 0, count: StudioMQTTCodec.maximumBufferedBytes + 1)))
        XCTAssertTrue(decoder.buffered.isEmpty)
        decoder = StudioMQTTCodec()
        XCTAssertThrowsError(try decoder.append(Data(Array(repeating: [UInt8(0xd0), 0], count: 4097).joined())))
    }

    func testConnackAndSubackEstablishSubscriptionOnlyAfterCorrectAck() throws {
        var session = StudioMQTTReadSession(serial: serial)
        let actions = try session.receive(StudioMQTTPacket(header: 0x20, body: Data([0, 0])))
        XCTAssertEqual(session.phase, .awaitingSuback)
        XCTAssertEqual(actions, [.send(try StudioMQTTCodec.subscribe(serial: serial, packetID: 1))])
        let subscribe = try decode(StudioMQTTCodec.subscribe(serial: serial, packetID: 1))
        XCTAssertEqual(subscribe.header, 0x82)
        XCTAssertEqual(Array(subscribe.body.prefix(2)), [0, 1])
        var offset = 2
        XCTAssertEqual(try readString(subscribe.body, offset: &offset), "device/\(serial)/report")
        XCTAssertEqual(Array(subscribe.body.dropFirst(offset)), [1])
        XCTAssertEqual(try session.receive(StudioMQTTPacket(header: 0x90, body: Data([0, 1, 1]))), [.subscribed])
        XCTAssertEqual(session.phase, .subscribed)
    }

    func testRejectedMalformedDuplicateAndWrongIdentifierAcknowledgements() throws {
        for code: UInt8 in 1...5 {
            var session = StudioMQTTReadSession(serial: serial)
            XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x20, body: Data([0, code])))) {
                XCTAssertEqual($0 as? StudioMQTTError, .authenticationRejected(code))
            }
        }
        for body in [Data([1, 0]), Data([2, 0]), Data([0, 6]), Data([0]), Data([0, 0, 0])] {
            var session = StudioMQTTReadSession(serial: serial)
            XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x20, body: body)))
        }
        for body in [Data([0, 2, 1]), Data([0, 0, 1]), Data([0, 1, 2]), Data([0, 1, 0x80]), Data([0, 1]), Data([0, 1, 1, 1])] {
            var session = try waitingForSuback()
            XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x90, body: body)))
        }
        var session = try subscribed()
        XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x20, body: Data([0, 0]))))
        XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x90, body: Data([0, 1, 1]))))
    }

    func testEarlyReportsAreAcknowledgedButDeliveredOnlyAfterSuback() throws {
        var session = try waitingForSuback()
        let packet = try report(json: ["print": ["gcode_state": "IDLE"]], packetID: 42)
        let expected = try StudioMQTTCodec.publication(packet, expectedTopic: "device/\(serial)/report").data
        XCTAssertEqual(try session.receive(packet), [.send(Data([0x40, 2, 0, 42]))])
        XCTAssertEqual(try session.receive(StudioMQTTPacket(header: 0x90, body: Data([0, 1, 0]))), [.subscribed, .message(expected)])
        var beforeAuth = StudioMQTTReadSession(serial: serial)
        XCTAssertThrowsError(try beforeAuth.receive(packet))
        var bounded = try waitingForSuback()
        for _ in 0..<16 { _ = try bounded.receive(packet) }
        XCTAssertThrowsError(try bounded.receive(packet))
    }

    func testQoSZeroAndOneReportsAndPingResponse() throws {
        var session = try subscribed()
        let zero = try report(json: ["info": ["command": "get_version"]])
        let one = try report(json: ["print": ["gcode_state": "RUNNING"]], packetID: 65535, duplicate: true)
        let first = try session.receive(zero)
        guard case .message? = first.first else { return XCTFail("QoS 0 must deliver without PUBACK") }
        XCTAssertEqual(first.count, 1)
        let second = try session.receive(one)
        XCTAssertEqual(second.first, .send(Data([0x40, 2, 255, 255])))
        XCTAssertEqual(second.count, 2)
        XCTAssertEqual(try session.receive(StudioMQTTPacket(header: 0xd0, body: Data())), [.pingResponse])
        XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0xd0, body: Data([0]))))
    }

    func testRetainedReportsCannotBeDeliveredAsFreshStatus() throws {
        var session = try subscribed()
        let packet = try report(json: ["print": ["gcode_state": "RUNNING"]], packetID: 9)
        let retained = StudioMQTTPacket(header: packet.header | 1, body: packet.body)
        XCTAssertEqual(try session.receive(retained), [.send(Data([0x40, 2, 0, 9]))])
    }

    func testWrongTopicInvalidJSONAndInvalidPublicationLengthsReject() throws {
        var session = try subscribed()
        let foreign = try report(json: ["print": [:]], topic: "device/OTHER/report")
        XCTAssertThrowsError(try session.receive(foreign))
        let request = try report(json: ["print": [:]], topic: "device/\(serial)/request")
        XCTAssertThrowsError(try session.receive(request))
        for bytes in [Data(), Data([0]), Data([0, 0]), Data([255, 255, 1])] {
            XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x30, body: bytes)))
        }
        let topic = "device/\(serial)/report"
        let prefix = Data([0, UInt8(topic.utf8.count)]) + Data(topic.utf8)
        for json in [Data(), Data("[]".utf8), Data("null".utf8), Data("not json".utf8), Data([0xff])] {
            XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x30, body: prefix + json)))
        }
        XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x32, body: prefix + Data([0, 0]) + Data("{}".utf8))))
        XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x32, body: prefix + Data([0]))))
        XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x30,
            body: prefix + Data(repeating: 32, count: StudioMQTTCodec.maximumJSONBytes + 1))))
    }

    func testOnlyFixedReadQueriesArePublished() throws {
        let wires = try StudioMQTTCodec.readQueries(serial: serial, sequence: 7)
        XCTAssertEqual(wires.count, 2)
        var objects: [[String: Any]] = []
        for wire in wires {
            let packet = try decode(wire)
            XCTAssertEqual(packet.header, 0x30, "Read requests use QoS 0 and are never retained")
            var offset = 0
            XCTAssertEqual(try readString(packet.body, offset: &offset), "device/\(serial)/request")
            objects.append(try XCTUnwrap(JSONSerialization.jsonObject(with: packet.body.dropFirst(offset)) as? [String: Any]))
        }
        XCTAssertEqual(Set(objects[0].keys), ["pushing"])
        let pushing = try XCTUnwrap(objects[0]["pushing"] as? [String: Any])
        XCTAssertEqual(Set(pushing.keys), ["sequence_id", "command", "version", "push_target"])
        XCTAssertEqual(pushing["command"] as? String, "pushall")
        XCTAssertEqual(pushing["sequence_id"] as? String, "7")
        XCTAssertEqual(pushing["version"] as? Int, 1)
        XCTAssertEqual(pushing["push_target"] as? Int, 1)
        XCTAssertEqual(Set(objects[1].keys), ["info"])
        let info = try XCTUnwrap(objects[1]["info"] as? [String: Any])
        XCTAssertEqual(Set(info.keys), ["sequence_id", "command"])
        XCTAssertEqual(info["command"] as? String, "get_version")
        XCTAssertEqual(info["sequence_id"] as? String, "8")
        XCTAssertThrowsError(try StudioMQTTCodec.readQueries(serial: serial, sequence: .max))
    }

    func testPureEndpointValidationRejectsInternetWildcardAndSecretErrors() throws {
        for host in ["192.168.1.20", "10.0.0.5", "172.16.0.2", "172.31.255.1", "169.254.8.5", "fd12::1", "fe80::1"] {
            XCTAssertNoThrow(try StudioLANConnection.validate(host: host, serial: serial, accessCode: "testcode"))
        }
        for host in ["8.8.8.8", "127.0.0.1", "172.15.0.1", "172.32.0.1", "0.0.0.0", "255.255.255.255", "224.0.0.1", "::1", "::", "ff02::1", "2001:4860:4860::8888", "example.com", "192.168.1.1:8883"] {
            XCTAssertThrowsError(try StudioLANConnection.validate(host: host, serial: serial, accessCode: "testcode"))
        }
        for invalid in ["", "A/B", "A+", "A#", "A B", "Ａ", String(repeating: "x", count: 65)] {
            XCTAssertThrowsError(try StudioLANConnection.validate(host: "192.168.1.2", serial: invalid, accessCode: "testcode"))
        }
        for invalid in ["", "secret\ncode", String(repeating: "S", count: 129)] {
            XCTAssertThrowsError(try StudioLANConnection.validate(host: "192.168.1.2", serial: serial, accessCode: invalid)) {
                XCTAssertEqual($0.localizedDescription, "Enter the LAN access code shown on the printer.")
            }
        }
    }

    private func decode(_ data: Data) throws -> StudioMQTTPacket {
        var codec = StudioMQTTCodec()
        let packets = try codec.append(data)
        try codec.finish()
        XCTAssertEqual(packets.count, 1)
        return try XCTUnwrap(packets.first)
    }

    private func waitingForSuback() throws -> StudioMQTTReadSession {
        var session = StudioMQTTReadSession(serial: serial)
        _ = try session.receive(StudioMQTTPacket(header: 0x20, body: Data([0, 0])))
        return session
    }

    private func subscribed() throws -> StudioMQTTReadSession {
        var session = try waitingForSuback()
        _ = try session.receive(StudioMQTTPacket(header: 0x90, body: Data([0, 1, 1])))
        return session
    }

    private func report(json: [String: Any], packetID: UInt16? = nil, duplicate: Bool = false, topic: String? = nil) throws -> StudioMQTTPacket {
        let topic = topic ?? "device/\(serial)/report"
        var body = Data([UInt8(topic.utf8.count >> 8), UInt8(topic.utf8.count & 0xff)]) + Data(topic.utf8)
        if let id = packetID { body.append(contentsOf: [UInt8(id >> 8), UInt8(id & 0xff)]) }
        body.append(try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]))
        return StudioMQTTPacket(header: 0x30 | (packetID == nil ? 0 : 2) | (duplicate ? 8 : 0), body: body)
    }

    private func readString(_ data: Data, offset: inout Int) throws -> String {
        guard data.count - offset >= 2 else { throw StudioMQTTError.truncatedPacket }
        let length = Int(data[offset]) * 256 + Int(data[offset + 1])
        offset += 2
        guard length <= data.count - offset else { throw StudioMQTTError.truncatedPacket }
        let result = try XCTUnwrap(String(data: data[offset..<(offset + length)], encoding: .utf8))
        offset += length
        return result
    }
}
