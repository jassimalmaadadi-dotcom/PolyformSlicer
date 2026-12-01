import XCTest
@testable import Studio

/// QoS 1 for Bambu's acknowledged commands (docs/specs/mqtt-qos1.md): framing,
/// the table, packet IDs, PUBACK handling, and never a re-send or DUP flag.
final class StudioMQTTQoSTests: XCTestCase {
    private let serial = "0948BB4A1700123"

    private func command(_ envelope: String, _ name: String, sequence: String = "42") throws -> Data {
        try JSONSerialization.data(withJSONObject: [envelope: ["command": name, "sequence_id": sequence]], options: [.sortedKeys])
    }

    func testTheTableIsBambuStudios() {
        XCTAssertEqual(StudioMQTTCodec.acknowledgedRoutes, [
            "info.get_version", "print.stop", "print.pause", "print.resume", "print.idle_ignore", "print.ignore",
            "print.close_air_filt", "print.buzzer_ctrl", "print.set_nozzle_temp", "print.refresh_nozzle", "print.set_ctt",
            "print.select_extruder", "print.skip_objects",
        ])
        for route in ["print.project_file", "pushing.pushall", "print.gcode_line", "print.ams_change_filament"] {
            XCTAssertFalse(StudioMQTTCodec.acknowledgedRoutes.contains(route), route)
        }
    }

    func testQoS1FramingPutsThePacketIDAfterTheTopic() throws {
        guard StudioMQTTCodec.appCommandRoutes.contains("print.pause") else { throw XCTSkip("Pause isn't an app command") }
        let json = try command("print", "pause")
        let plain = try StudioMQTTCodec.appPrinterCommand(serial: serial, json: json)
        XCTAssertEqual(plain.first, 0x30, "Without a packet ID it stays QoS 0, as before")
        let acknowledged = try StudioMQTTCodec.appPrinterCommand(serial: serial, json: json, packetID: 0x1234)
        XCTAssertEqual(acknowledged.first, 0x32, "QoS 1, DUP 0, no retain")
        let topic = Data("device/\(serial)/request".utf8)
        let topicEnd = try XCTUnwrap(acknowledged.range(of: topic)).upperBound
        XCTAssertEqual(Array(acknowledged[topicEnd..<topicEnd + 2]), [0x12, 0x34])
        XCTAssertEqual(acknowledged.count, plain.count + 2)
        XCTAssertThrowsError(try StudioMQTTCodec.appPrinterCommand(serial: serial, json: json, packetID: 1), "1 is the subscription's")
        // A QoS 0 route ignores the packet ID.
        if StudioMQTTCodec.appCommandRoutes.contains("print.gcode_line") {
            let line = try JSONSerialization.data(withJSONObject: ["print": ["command": "gcode_line", "param": "M400", "sequence_id": "7"]],
                                                  options: [.sortedKeys])
            if let framed = try? StudioMQTTCodec.appPrinterCommand(serial: serial, json: line, packetID: 9) {
                XCTAssertEqual(framed.first, 0x30)
            }
        }
        XCTAssertEqual(StudioMQTTCodec.commandIdentity(json)?.route, "print.pause")
        XCTAssertEqual(StudioMQTTCodec.commandIdentity(json)?.sequence, "42")
    }

    func testPacketIDsSkipInFlightAndStopAtEight() {
        var ids = StudioMQTTPacketIDs()
        XCTAssertEqual(ids.next(excluding: []), 2, "Never 0 or 1")
        XCTAssertEqual(ids.next(excluding: [3, 4]), 5, "In-flight IDs are skipped")
        XCTAssertNil(ids.next(excluding: Set(10...17)), "A ninth waiting command is refused, never queued")
        var wrapping = StudioMQTTPacketIDs()
        for _ in 0..<65533 { _ = wrapping.next(excluding: []) }
        XCTAssertEqual(wrapping.next(excluding: []), 65535)
        XCTAssertEqual(wrapping.next(excluding: []), 2, "Wraps past 65535 to 2")
    }

    func testPUBACKIsReportedAndMalformedOnesAreRefused() throws {
        var session = StudioMQTTReadSession(serial: serial)
        _ = try session.receive(StudioMQTTPacket(header: 0x20, body: Data([0, 0])))
        _ = try session.receive(StudioMQTTPacket(header: 0x90, body: Data([0, 1, 1])))
        XCTAssertEqual(session.phase, .subscribed)
        XCTAssertEqual(try session.receive(StudioMQTTPacket(header: 0x40, body: Data([0x12, 0x34]))), [.acknowledged(0x1234)])
        XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x41, body: Data([0, 2]))))
        XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x40, body: Data([0, 2, 3]))))
        XCTAssertThrowsError(try session.receive(StudioMQTTPacket(header: 0x40, body: Data([0, 0]))), "ID 0 isn't valid")
        var early = StudioMQTTReadSession(serial: serial)
        XCTAssertThrowsError(try early.receive(StudioMQTTPacket(header: 0x40, body: Data([0, 2]))), "No PUBACK before the session")
    }

    func testNoFrameEverSetsDUPOrRetain() throws {
        for route in StudioMQTTCodec.acknowledgedRoutes where StudioMQTTCodec.appCommandRoutes.contains(route) {
            let parts = route.split(separator: ".").map(String.init)
            let json = try command(parts[0], parts[1])
            for id in [nil, UInt16(2), UInt16(65535)] as [UInt16?] {
                guard let frame = try? StudioMQTTCodec.appPrinterCommand(serial: serial, json: json, packetID: id) else { continue }
                XCTAssertEqual(frame.first! & 0x09, 0, "\(route): no DUP, no retain")
            }
        }
    }

    func testDeliveryWording() {
        XCTAssertEqual(StudioFilamentCommandError.receivedUnconfirmed.errorDescription,
                       "The printer received the command but hasn't confirmed it. Check the printer before trying again.")
        XCTAssertTrue(StudioFilamentCommandError.notAcknowledged.errorDescription?.contains("It may not have arrived") ?? false)
    }
}
