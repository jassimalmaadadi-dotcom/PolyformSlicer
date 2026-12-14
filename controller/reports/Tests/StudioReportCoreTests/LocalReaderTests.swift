import Foundation
import XCTest
@testable import StudioReportCore

private final class FakeTLS: ReportChannel {
    var onState: ((ChannelState) -> Void)?
    var pending: ((Data?, Bool, ReportFailure?) -> Void)?
    var writes: [Data] = []
    var cancelled = false
    var sendOkay = true
    func start() {}
    func receive(_ completion: @escaping (Data?, Bool, ReportFailure?) -> Void) { pending = completion }
    func send(_ data: Data, completion: @escaping (Bool) -> Void) { writes.append(data); completion(sendOkay) }
    func cancel() { cancelled = true }
    func bytes(_ data: Data, ended: Bool = false) {
        let callback = pending; pending = nil; callback?(data, ended, nil)
    }
}

final class LocalReaderTests: XCTestCase {
    private var channel: FakeTLS!
    private var reader: LocalReader!
    private var now = Receipt(wall: 1_800_000_000, monotonic: 100)
    private var frames: [(ReportEnvelope, Data)] = []
    private var finishes = 0
    private let serial = "TESTH2C123456789"
    private let report = Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","home_flag":131079}}"#.utf8)

    override func setUpWithError() throws { try makeReader() }

    private func makeReader(readQueries: Bool = false, outputFailure: Bool = false, refresh: Int? = nil) throws {
        channel = FakeTLS(); frames = []; finishes = 0
        let config = ReaderConfiguration(enabled: true, host: "192.168.1.2", serial: serial,
                                         credentialSource: "pipe", requestInitialStatus: readQueries, statusRefreshSeconds: refresh)
        reader = try LocalReader(configuration: config, accessCode: "SYNTHETIC-ONLY", channel: channel,
            clock: { self.now }, emit: { header, payload in
                if outputFailure { throw ReportFailure.output_unavailable }
                self.frames.append((header, payload))
            }, finished: { self.finishes += 1 })
        reader.start()
    }
    private func ready() { channel.onState?(.ready) }
    private func connack() { channel.bytes(Data([0x20, 2, 0, 0])) }
    private func suback() { channel.bytes(Data([0x90, 3, 0, 1, 1])) }
    private func subscribe() { ready(); connack(); suback() }
    private func advance(_ value: Double) { now = .init(wall: now.wall + value, monotonic: now.monotonic + value) }
    private func publication(_ payload: Data? = nil, topic: String? = nil, header: UInt8 = 0x32, id: UInt16 = 9) throws -> Data {
        let topic = Data((topic ?? "device/\(serial)/report").utf8)
        var body = Data([UInt8(topic.count >> 8), UInt8(topic.count & 255)])
        body.append(topic)
        if (header >> 1) & 3 == 1 { body.append(contentsOf: [UInt8(id >> 8), UInt8(id & 255)]) }
        body.append(payload ?? report)
        return try StudioMQTTCodec.frame(header: header, body: body)
    }
    private func error(_ code: ReportFailure) {
        XCTAssertEqual(frames.last?.0.kind, "error")
        XCTAssertEqual(frames.last?.0.code, code.rawValue)
        XCTAssertTrue(channel.cancelled)
        XCTAssertEqual(finishes, 1)
    }

    func testTLSFailureNeverSendsMQTTPasswordOrSubscribes() {
        channel.onState?(.failed(.tls_rejected))
        XCTAssertTrue(channel.writes.isEmpty)
        error(.tls_rejected)
        XCTAssertEqual(frames.last?.0.sequence, 0)
    }
    func testOnlyMatchingAcceptedSUBACKEstablishesSubscription() {
        ready(); connack()
        XCTAssertTrue(frames.isEmpty)
        suback()
        XCTAssertEqual(frames.map { $0.0.kind }, ["subscribed"])
        XCTAssertEqual(frames[0].0.sequence, 0)
        XCTAssertTrue(frames[0].1.isEmpty)
    }
    func testWrongSubackRejects() {
        ready(); connack(); channel.bytes(Data([0x90, 3, 0, 2, 1]))
        error(.protocol_rejected)
        XCTAssertFalse(reader.subscribed)
    }
    func testRejectedAuthenticationHasNoSubscribeOrReport() {
        ready(); channel.bytes(Data([0x20, 2, 0, 4]))
        error(.authentication_rejected)
        XCTAssertEqual(channel.writes.count, 1)
    }
    func testRejectedSubscriptionIsTerminal() {
        ready(); connack(); channel.bytes(Data([0x90, 3, 0, 1, 0x80]))
        error(.subscription_rejected)
    }
    func testEarlyReportsAreAckedButNotReclockedWhenSubackArrives() throws {
        ready(); connack()
        channel.bytes(try publication())
        XCTAssertEqual(channel.writes.last, Data([0x40, 2, 0, 9]))
        advance(10); suback()
        XCTAssertEqual(frames.map { $0.0.kind }, ["subscribed"])
        advance(1); channel.bytes(try publication())
        XCTAssertEqual(frames.last?.0.received_monotonic, 111)
        XCTAssertEqual(frames.last?.1, report)
    }
    func testRetainedAndDUPReportsNeverBecomeFreshEvidence() throws {
        subscribe()
        channel.bytes(try publication(header: 0x33))
        channel.bytes(try publication(header: 0x3a))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(channel.writes.suffix(2), [Data([0x40, 2, 0, 9]), Data([0x40, 2, 0, 9])])
        channel.bytes(try publication(header: 0x32))
        XCTAssertEqual(frames.last?.0.sequence, 1)
    }
    func testFragmentedTCPPreservesOriginalBytesAndCompletionReceipt() throws {
        subscribe()
        let packet = try publication()
        channel.bytes(packet.prefix(8)); advance(2)
        channel.bytes(packet.dropFirst(8))
        XCTAssertEqual(frames.last?.1, report)
        XCTAssertEqual(frames.last?.0.received_monotonic, 102)
        XCTAssertEqual(frames.last?.0.received_at, 1_800_000_002)
    }
    func testMultipleReportsHaveIncreasingSequenceAndSameOriginalReadClock() throws {
        subscribe()
        var both = try publication(id: 9); both.append(try publication(id: 10))
        channel.bytes(both)
        XCTAssertEqual(frames.map { $0.0.sequence }, [0, 1, 2])
        XCTAssertEqual(frames[1].0.received_monotonic, frames[2].0.received_monotonic)
    }
    func testWrongTopicInvalidJSONAndOversizedPayloadAreTerminal() throws {
        for packet in [try publication(topic: "device/OTHER/report"), try publication(Data("[]".utf8)),
                       try publication(Data(repeating: 65, count: IPCFrame.maximumPayload + 1))] {
            try makeReader(); subscribe(); channel.bytes(packet)
            error(.protocol_rejected)
            XCTAssertEqual(frames.count, 2)
        }
    }
    func testNormalMonitoringPublishesNoRequestsOrActuation() throws {
        subscribe(); channel.bytes(try publication())
        var codec = StudioMQTTCodec()
        let packets = try channel.writes.flatMap { try codec.append($0) }
        XCTAssertEqual(packets.map(\.type), [1, 8, 4])
    }
    func testOptionalQueriesAreOnlyExactReadQueriesAndSentOnce() throws {
        try makeReader(readQueries: true); subscribe(); reader.tick()
        var codec = StudioMQTTCodec()
        let packets = try channel.writes.flatMap { try codec.append($0) }.filter { $0.type == 3 }
        XCTAssertEqual(packets.count, 2)
        for packet in packets {
            let bytes = try StudioMQTTCodec.publication(packet, expectedTopic: "device/\(serial)/request").data
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertTrue(Set(json.keys) == ["pushing"] || Set(json.keys) == ["info"])
            let text = String(decoding: bytes, as: UTF8.self)
            XCTAssertTrue(text.contains("pushall") || text.contains("get_version"))
        }
    }
    func testExplicitPeriodicPushallIsBoundedAndNeverFabricatesAReportReceipt() throws {
        try makeReader(readQueries: true, refresh: 10)
        ready(); connack(); advance(10); reader.tick()
        XCTAssertTrue(frames.isEmpty)
        suback()
        func queries() throws -> [[String: Any]] {
            var codec = StudioMQTTCodec()
            return try channel.writes.flatMap { try codec.append($0) }.filter { $0.type == 3 }.map {
                let payload = try StudioMQTTCodec.publication($0, expectedTopic: "device/\(serial)/request").data
                return try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            }
        }
        XCTAssertEqual(try queries().count, 2)
        advance(9); reader.tick(); XCTAssertEqual(try queries().count, 2)
        advance(1); reader.tick(); XCTAssertEqual(try queries().count, 3)
        advance(100); reader.tick(); reader.tick()
        let all = try queries()
        XCTAssertEqual(all.count, 5) // One refresh, no catch-up burst.
        let versions = all.compactMap { $0["info"] as? [String: Any] }
        XCTAssertEqual(versions.compactMap { $0["sequence_id"] as? String }, ["1", "5"])
        XCTAssertTrue(versions.allSatisfy { $0["command"] as? String == "get_version" })
        let pushes = all.compactMap { $0["pushing"] as? [String: Any] }
        XCTAssertEqual(pushes.compactMap { $0["command"] as? String }, ["pushall", "pushall", "pushall"])
        XCTAssertEqual(pushes.compactMap { $0["sequence_id"] as? String }, ["0", "2", "4"])
        XCTAssertEqual(frames.map { $0.0.kind }, ["subscribed"])
        channel.bytes(try publication())
        XCTAssertEqual(frames.last?.0.received_at, now.wall)
        XCTAssertEqual(frames.last?.0.received_monotonic, now.monotonic)
        reader.cancel(); let sent = channel.writes.count
        advance(100); reader.tick(); XCTAssertEqual(channel.writes.count, sent)
    }
    func testExplicitThreeSecondRefreshWaitsForSubscriptionAndDoesNotBurst() throws {
        try makeReader(readQueries: true, refresh: 3)
        ready(); connack(); advance(3); reader.tick()
        XCTAssertTrue(frames.isEmpty)
        suback(); let initialWrites = channel.writes.count
        advance(2); reader.tick(); XCTAssertEqual(channel.writes.count, initialWrites)
        advance(1); reader.tick(); XCTAssertEqual(channel.writes.count, initialWrites + 1)
        advance(100); reader.tick(); reader.tick()
        XCTAssertEqual(channel.writes.count, initialWrites + 3) // status + one bounded version renewal
        XCTAssertEqual(frames.map { $0.0.kind }, ["subscribed"])
        reader.cancel(); let stoppedWrites = channel.writes.count
        advance(10); reader.tick(); XCTAssertEqual(channel.writes.count, stoppedWrites)
    }
    func testPeriodicRefreshRequiresExplicitInitialReadPermission() throws {
        XCTAssertThrowsError(try makeReader(refresh: 10))
        XCTAssertThrowsError(try makeReader(readQueries: true, refresh: 2))
    }
    func testConnectAuthenticationSubscriptionDeadlinesAreFinite() throws {
        advance(25); reader.tick(); error(.connection_timeout)
        try makeReader(); ready(); advance(15); reader.tick(); error(.authentication_timeout)
        try makeReader(); ready(); connack(); advance(15); reader.tick(); error(.subscription_timeout)
    }
    func testKeepaliveNeverRefreshesReportsAndHasFiniteTimeout() {
        subscribe(); advance(20); reader.tick()
        XCTAssertEqual(channel.writes.last, StudioMQTTCodec.ping)
        XCTAssertEqual(frames.count, 1)
        advance(10); reader.tick(); error(.keepalive_timeout)
        XCTAssertEqual(frames.last?.0.sequence, 1)
    }
    func testPingResponseOnlyAcceptedAfterPingAndDoesNotCreateReceipt() {
        subscribe(); advance(20); reader.tick(); channel.bytes(Data([0xd0, 0]))
        XCTAssertEqual(frames.count, 1)
        advance(11); reader.tick(); XCTAssertFalse(reader.stopped)
        channel.bytes(Data([0xd0, 0])); error(.protocol_rejected)
    }
    func testEOFAndCancellationRetireEpochWithoutReportReuse() throws {
        subscribe(); channel.bytes(try publication()); channel.bytes(Data(), ended: true)
        XCTAssertEqual(frames.map { $0.0.sequence }, [0, 1, 2])
        XCTAssertEqual(frames.last?.0.kind, "disconnected")
        let old = reader.sessionID
        try makeReader(); XCTAssertNotEqual(reader.sessionID, old)
        subscribe(); reader.cancel(); error(.cancelled)
        XCTAssertEqual(frames.last?.0.sequence, 1)
    }
    func testPartialPacketEOFIsDisconnectNotFreshMessage() throws {
        subscribe(); channel.bytes(try publication().prefix(12), ended: true)
        XCTAssertEqual(frames.map { $0.0.kind }, ["subscribed", "disconnected"])
    }
    func testEOFBeforeSubackIsPreSubscriptionErrorNotAnUnboundDisconnect() {
        ready(); connack(); channel.bytes(Data(), ended: true)
        error(.network_unavailable)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].0.sequence, 0)
    }
    func testOutputFailureCancelsNetworkAndNoFurtherReports() throws {
        try makeReader(outputFailure: true); subscribe()
        XCTAssertTrue(channel.cancelled); XCTAssertTrue(reader.stopped); XCTAssertEqual(finishes, 1)
    }
    func testSendFailureDoesNotWaitForAuthenticationDeadline() {
        channel.sendOkay = false; ready(); error(.network_unavailable)
    }
}
