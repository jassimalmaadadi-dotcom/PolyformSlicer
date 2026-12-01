import CoreMedia
import Foundation
import XCTest
@testable import Studio

/// Offline protocol/sample construction only. Minimal VCL NALs are parser
/// fixtures, not decoded pictures. No player instance, transport or API opens.
final class StudioH264CameraTests: XCTestCase {
    private static let viewer = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private static let source = "22222222-2222-4222-8222-222222222222"
    private static let printer = "synthetic-printer"
    private static let serialHash = String(repeating: "a", count: 64)
    private static let sps = Data(base64Encoded: "Z0IACpZTBYmI")!
    private static let pps = Data(base64Encoded: "aMljiA==")!
    private static let formatID = "0fb01f5f08007b3353b3522d6c525f000e6ce31c8911a93d13ae023c0ba0d3b2"
    private static let width = 176, height = 144
    private static let firstRTP: UInt32 = 0xfffffff0

    private func decoder() -> StudioH264CameraDecoder { .init(session: Self.viewer, printer: Self.printer) }
    private func common(_ kind: String, sequence: UInt64, received: Double) -> [String: Any] {
        ["schema_version": 2, "kind": kind, "session_id": Self.viewer.uuidString.lowercased(),
         "printer_id": Self.printer, "source_session_id": Self.source, "serial_sha256": Self.serialHash,
         "sequence": sequence, "received_monotonic": received]
    }
    private func configuration(sequence: UInt64 = 1, received: Double = 1) -> [String: Any] {
        var value = common("config", sequence: sequence, received: received)
        value.merge(["format_id": Self.formatID, "sps": Self.sps.base64EncodedString(), "pps": Self.pps.base64EncodedString(),
                     "width": Self.width, "height": Self.height, "timescale": 90_000]) { _, new in new }
        return value
    }
    private func picture(sequence: UInt64 = 2, timestamp: UInt32 = StudioH264CameraTests.firstRTP, received: Double = 100, idr: Bool = true) -> [String: Any] {
        var value = common("frame", sequence: sequence, received: received)
        value.merge(["format_id": Self.formatID, "rtp_timestamp": timestamp, "is_idr": idr]) { _, new in new }
        return value
    }
    private func be32(_ value: Int) -> Data {
        var value = UInt32(value).bigEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }
    private func avcc(_ nals: [Data]) -> Data {
        nals.reduce(into: Data()) { $0.append(be32($1.count)); $0.append($1) }
    }
    private var idrPayload: Data { avcc([Data([0x65, 0xb8])]) }
    private var pPayload: Data { avcc([Data([0x41, 0xe0])]) }
    private func wire(_ object: [String: Any], payload: Data = Data()) throws -> Data {
        try wire(metadata: JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), payload: payload)
    }
    private func wire(metadata: Data, payload: Data = Data()) -> Data {
        be32(4 + metadata.count + payload.count) + be32(metadata.count) + metadata + payload
    }
    private func feed(_ data: Data, to decoder: inout StudioH264CameraDecoder, chunk: Int = 4093) throws -> [StudioH264CameraRecord] {
        var records: [StudioH264CameraRecord] = [], offset = 0
        while offset < data.count {
            let end = min(data.count, offset + chunk)
            records.append(contentsOf: try decoder.append(data.subdata(in: offset..<end))); offset = end
        }
        return records
    }
    private func pictures(_ records: [StudioH264CameraRecord]) -> [StudioH264Picture] {
        records.compactMap { if case .picture(let value) = $0 { return value }; return nil }
    }

    func testPythonGoldenFramingWorksBytewiseFragmentedAndInOneRead() throws {
        let bytes = try golden()
        for chunk in [1, 7, 503, 65_536] {
            var value = decoder()
            let records = try feed(bytes, to: &value, chunk: chunk)
            guard records.count == 4 else { return XCTFail("Golden must contain four records") }
            guard case .configuration(let config) = records[0], case .closed = records[3] else { return XCTFail("Golden record order") }
            XCTAssertEqual(config.id, Self.formatID); XCTAssertEqual(config.sps, Self.sps); XCTAssertEqual(config.pps, Self.pps)
            XCTAssertEqual(config.width, Self.width); XCTAssertEqual(config.height, Self.height)
            let frames = pictures(records)
            guard frames.count == 2 else { return XCTFail("Golden must contain two pictures") }
            XCTAssertEqual(frames.map(\.timestamp), [Self.firstRTP, 2984])
            XCTAssertEqual(frames.map(\.isIDR), [true, false])
            XCTAssertEqual(frames.map(\.receivedMonotonic), [100, 100.03125])
            XCTAssertEqual(frames[0].nals, [Data([0x65, 0xb8])]); XCTAssertEqual(frames[1].nals, [Data([0x41, 0xe0])])
            XCTAssertNoThrow(try value.finish())
        }
    }

    func testCachedOldConfigurationDoesNotRetimeFreshIDR() throws {
        var value = decoder()
        _ = try value.append(wire(configuration(received: 1)))
        let frame = try XCTUnwrap(pictures(value.append(wire(picture(received: 100), payload: idrPayload))).first)
        XCTAssertEqual(frame.receivedMonotonic, 100)
        let bound = try StudioH264ClockBound(sent: 10, received: 10.25, server: 100)
        XCTAssertEqual(try bound.worstAge(serverReceipt: frame.receivedMonotonic, now: 10.5), 0.5, accuracy: 0.000001)
        XCTAssertThrowsError(try bound.worstAge(serverReceipt: 1, now: 10.5))
    }

    func testSourceSessionPrinterHashAndSequenceChangesAreRejected() throws {
        let changes: [(String, Any)] = [("source_session_id", "33333333-3333-4333-8333-333333333333"),
            ("session_id", "44444444-4444-4444-8444-444444444444"), ("printer_id", "other-printer"),
            ("serial_sha256", String(repeating: "b", count: 64)), ("sequence", 1)]
        for (key, replacement) in changes {
            var value = decoder(); _ = try value.append(wire(configuration()))
            var frame = picture(); frame[key] = replacement
            XCTAssertThrowsError(try value.append(wire(frame, payload: idrPayload))) {
                XCTAssertEqual($0 as? StudioCameraError, .changedSource)
            }
        }
    }

    func testNonIDRStartupMissingFormatAndFalseIDRClaimsAreRejected() throws {
        var missing = decoder()
        XCTAssertThrowsError(try missing.append(wire(picture(), payload: idrPayload)))
        for (flag, payload) in [(false, pPayload), (false, idrPayload), (true, pPayload)] {
            var value = decoder(); _ = try value.append(wire(configuration()))
            XCTAssertThrowsError(try value.append(wire(picture(idr: flag), payload: payload)))
        }
    }

    func testDuplicateRTPAndBackwardReceiptCannotAdvanceFreshness() throws {
        for frame in [picture(sequence: 3), picture(sequence: 3, timestamp: Self.firstRTP &+ 3000, received: 99)] {
            var value = decoder(); _ = try value.append(wire(configuration()))
            _ = try value.append(wire(picture(), payload: idrPayload))
            XCTAssertThrowsError(try value.append(wire(frame, payload: idrPayload)))
        }
    }

    func testRTPWrapPreservesDeltaAndRejectsHalfRangeOrReverseJump() throws {
        var value = decoder()
        let frames = pictures(try feed(golden(), to: &value))
        guard frames.count == 2 else { return XCTFail("Golden must contain two pictures") }
        XCTAssertEqual(frames[1].timestamp &- frames[0].timestamp, 3000)
        for next in [Self.firstRTP, Self.firstRTP &- 1, Self.firstRTP &+ 0x8000_0000] {
            var candidate = decoder(); _ = try candidate.append(wire(configuration()))
            _ = try candidate.append(wire(picture(), payload: idrPayload))
            XCTAssertThrowsError(try candidate.append(wire(picture(sequence: 3, timestamp: next), payload: idrPayload)))
        }
    }

    func testNALBoundsRejectEmptyTruncatedForbiddenAndTooManyUnits() throws {
        let bad = [Data([0, 0, 0, 0]), Data([0, 0, 0, 3, 0x65, 1]), avcc([Data([0xe5, 1])]),
                   avcc(Array(repeating: Data([0x65]), count: 257)), avcc([Self.sps])]
        for payload in bad {
            var value = decoder(); _ = try value.append(wire(configuration()))
            XCTAssertThrowsError(try value.append(wire(picture(), payload: payload)))
        }
    }

    func testPayloadMaximumIsAcceptedAndOneByteMoreIsRejected() throws {
        var nal = Data(repeating: 0, count: StudioH264CameraDecoder.maximumPayload - 4); nal[0] = 0x65
        var value = decoder(); _ = try value.append(wire(configuration()))
        XCTAssertEqual(try pictures(feed(wire(picture(), payload: avcc([nal])), to: &value)).count, 1)
        nal.append(0)
        var oversized = decoder(); _ = try oversized.append(wire(configuration()))
        XCTAssertThrowsError(try feed(wire(picture(), payload: avcc([nal])), to: &oversized))
    }

    func testRecordMetadataAndReadChunkBoundsAreEnforcedBeforeParsing() throws {
        var value = decoder()
        XCTAssertThrowsError(try value.append(be32(StudioH264CameraDecoder.maximumRecord + 1)))
        value = decoder(); XCTAssertThrowsError(try value.append(Data(repeating: 0, count: 65_537)))
        value = decoder(); XCTAssertThrowsError(try value.append(wire(metadata: Data(repeating: 32, count: 16_385))))
        value = decoder(); XCTAssertThrowsError(try value.append(wire(metadata: Data(), payload: Data([1]))))
    }

    func testTruncationAndDataAfterSingleTerminalAreRejected() throws {
        let bytes = try golden()
        var truncated = decoder(); _ = try feed(Data(bytes.dropLast()), to: &truncated)
        XCTAssertThrowsError(try truncated.finish())
        var open = decoder(); _ = try open.append(wire(configuration())); XCTAssertThrowsError(try open.finish())
        var closed = decoder(); _ = try feed(bytes, to: &closed)
        XCTAssertThrowsError(try closed.append(Data([0])))
        var trailing = decoder(); XCTAssertThrowsError(try feed(bytes + wire(picture(sequence: 5), payload: idrPayload), to: &trailing))
    }

    func testKnownErrorIsTerminalAndUnknownErrorCodeIsRejected() throws {
        var metadata = common("error", sequence: 1, received: 100); metadata["code"] = "cancelled"
        var value = decoder()
        let records = try value.append(wire(metadata))
        guard let first = records.first, case .failed = first else { return XCTFail("Expected fixed-code terminal") }
        XCTAssertNoThrow(try value.finish())
        metadata["code"] = "arbitrary-error-text"
        value = decoder(); XCTAssertThrowsError(try value.append(wire(metadata)))
    }

    func testParameterHashDimensionsCanonicalBase64AndTimescaleMatchSPS() throws {
        XCTAssertEqual(StudioH264CameraDecoder.formatID(sps: Self.sps, pps: Self.pps), Self.formatID)
        let cases: [(String, Any)] = [("width", Self.width + 1), ("height", Self.height + 1), ("width", 0), ("width", 3841),
            ("height", 2161), ("timescale", 1000), ("sps", Self.sps.base64EncodedString() + "\n"),
            ("pps", Data([0x68]).base64EncodedString()), ("format_id", String(repeating: "b", count: 64))]
        for (key, replacement) in cases {
            var value = decoder(), metadata = configuration(); metadata[key] = replacement
            XCTAssertThrowsError(try value.append(wire(metadata)), key)
        }
        let invalidSPS = Data([0x67]), invalidPPS = Data([0x68])
        var invalid = configuration()
        invalid["sps"] = invalidSPS.base64EncodedString(); invalid["pps"] = invalidPPS.base64EncodedString()
        invalid["format_id"] = StudioH264CameraDecoder.formatID(sps: invalidSPS, pps: invalidPPS)
        var value = decoder(); XCTAssertThrowsError(try value.append(wire(invalid)))
    }

    func testFrameSchemaNumericBooleansAndMismatchedFormatAreRejected() throws {
        let cases: [(String, Any)] = [("is_idr", 1), ("rtp_timestamp", true), ("rtp_timestamp", UInt64(UInt32.max) + 1),
            ("format_id", String(repeating: "b", count: 64)), ("unexpected", "field")]
        for (key, replacement) in cases {
            var value = decoder(); _ = try value.append(wire(configuration()))
            var metadata = picture(); metadata[key] = replacement
            XCTAssertThrowsError(try value.append(wire(metadata, payload: idrPayload)), key)
        }
    }

    func testFlatJSONRejectsDuplicateEscapedKeysContainersAndTrailingBytes() throws {
        for text in [#"{"kind":"frame","kind":"config"}"#, #"{"kind":"frame","\u006bind":"config"}"#,
                     #"{"x":{}}"#, #"{"x":[]}"#, #"{"x":1} trailing"#, #"{"x":NaN}"#] {
            XCTAssertThrowsError(try StudioCameraFlatJSON.object(Data(text.utf8)))
        }
        XCTAssertEqual(try StudioCameraFlatJSON.object(Data(#"{"text":"braces {} and comma ,","sequence":3}"#.utf8))["text"] as? String, "braces {} and comma ,")
        let duplicate = Data(#"{"schema_version":2,"schema_version":2}"#.utf8)
        var value = decoder(); XCTAssertThrowsError(try value.append(wire(metadata: duplicate)))
    }

    func testFlatJSONNumericUtilitiesRejectBooleansFractionsAndNonfiniteValues() {
        XCTAssertNil(StudioCameraFlatJSON.integer(NSNumber(value: true)))
        XCTAssertNil(StudioCameraFlatJSON.integer(NSNumber(value: 1.5)))
        XCTAssertNil(StudioCameraFlatJSON.integer(NSNumber(value: -1)))
        XCTAssertNil(StudioCameraFlatJSON.integer(NSNumber(value: UInt64(UInt32.max) + 1), maximum: UInt64(UInt32.max)))
        XCTAssertEqual(StudioCameraFlatJSON.integer(NSNumber(value: UInt32.max)), UInt64(UInt32.max))
        XCTAssertNil(StudioCameraFlatJSON.number(NSNumber(value: false)))
        XCTAssertNil(StudioCameraFlatJSON.number(NSNumber(value: Double.infinity)))
        XCTAssertEqual(StudioCameraFlatJSON.number(NSNumber(value: 0.125)), 0.125)
    }

    func testClockUsesRTTBoundsForOriginalReceiptAge() throws {
        let bound = try StudioH264ClockBound(sent: 100, received: 100.25, server: 1000)
        XCTAssertEqual(bound.lowerOffset, -900); XCTAssertEqual(bound.upperOffset, -899.75)
        XCTAssertEqual(try bound.worstAge(serverReceipt: 1000, now: 100.5), 0.5)
        XCTAssertEqual(try bound.worstAge(serverReceipt: 1000.125, now: 100.25), 0.125)
        XCTAssertEqual(try bound.worstAge(serverReceipt: 1000, now: 102.5), 2.5)
        XCTAssertThrowsError(try bound.worstAge(serverReceipt: 1000, now: 102.50001))
        XCTAssertThrowsError(try bound.worstAge(serverReceipt: 1001, now: 100.5))
    }

    func testClockRejectsSlowRTTRollbackNonfiniteAndExpiredMeasurement() throws {
        for tuple in [(0.0, 1.50001, 100.0), (2.0, 1.0, 100.0), (-1.0, 0.0, 100.0),
                      (0.0, 1.0, -1.0), (Double.nan, 1.0, 100.0), (0.0, Double.infinity, 100.0)] {
            XCTAssertThrowsError(try StudioH264ClockBound(sent: tuple.0, received: tuple.1, server: tuple.2))
        }
        let bound = try StudioH264ClockBound(sent: 100, received: 100.25, server: 1000)
        XCTAssertThrowsError(try bound.worstAge(serverReceipt: 1000, now: 100.125))
        XCTAssertThrowsError(try bound.worstAge(serverReceipt: 1006, now: 106.25001))
        XCTAssertThrowsError(try bound.worstAge(serverReceipt: .nan, now: 100.5))
    }

    @MainActor func testSampleUtilityPreservesAVCCPTSAndSyncAttachmentWithoutDecode() throws {
        let description = try XCTUnwrap(StudioH264SampleMaker.makeFormat(sps: Self.sps, pps: Self.pps))
        let size = CMVideoFormatDescriptionGetPresentationDimensions(description, usePixelAspectRatio: true, useCleanAperture: true)
        XCTAssertEqual(size.width, CGFloat(Self.width)); XCTAssertEqual(size.height, CGFloat(Self.height))
        for idr in [true, false] {
            let nals = [Data([idr ? 0x65 : 0x41, 0xb8]), Data([0x06, 0x00])]
            let value = StudioH264Picture(formatID: Self.formatID, timestamp: 2984, isIDR: idr, nals: nals, receivedMonotonic: 100)
            let sample = try StudioH264CameraPlayer.sample(value, format: description, ticks: 6000)
            XCTAssertEqual(CMSampleBufferGetNumSamples(sample), 1)
            XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample), CMTime(value: 6000, timescale: 90_000))
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            var actual = Data(repeating: 0, count: CMBlockBufferGetDataLength(block))
            let status = actual.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            XCTAssertEqual(status, noErr); XCTAssertEqual(actual, avcc(nals))
            let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [NSDictionary])
            XCTAssertEqual(attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool, !idr)
        }
    }

    @MainActor func testSampleUtilityRejectsEmptyAndOversizedPayloadWithoutDecoderConstruction() throws {
        let description = try XCTUnwrap(StudioH264SampleMaker.makeFormat(sps: Self.sps, pps: Self.pps))
        for nals in [[], [Data(repeating: 0x65, count: StudioH264CameraDecoder.maximumPayload)]] {
            let value = StudioH264Picture(formatID: Self.formatID, timestamp: 0, isIDR: true, nals: nals, receivedMonotonic: 100)
            XCTAssertThrowsError(try StudioH264CameraPlayer.sample(value, format: description, ticks: 0))
        }
    }

    private func golden() throws -> Data {
        let text = Self.pythonGoldenHex.filter { !$0.isWhitespace }
        XCTAssertEqual(text.count % 2, 0)
        var result = Data(), offset = text.startIndex
        while offset < text.endIndex {
            let end = text.index(offset, offsetBy: 2)
            result.append(try XCTUnwrap(UInt8(text[offset..<end], radix: 16))); offset = end
        }
        return result
    }

    // Generated by active Python H264CameraProvider._packet; 1,654 synthetic
    // wire bytes. Keep synchronized with golden-provenance.json in the draft.
    private static let pythonGoldenHex = """
    000001d1000001cd7b22736368656d615f76657273696f6e223a322c226b696e64223a22636f6e666967222c22736573
    73696f6e5f6964223a2231313131313131312d313131312d343131312d383131312d313131313131313131313131222c
    2273657269616c5f736861323536223a2261616161616161616161616161616161616161616161616161616161616161
    616161616161616161616161616161616161616161616161616161616161616161222c2273657175656e6365223a312c
    2272656365697665645f6d6f6e6f746f6e6963223a312e302c22666f726d61745f6964223a2230666230316635663038
    303037623333353362333532326436633532356630303065366365333163383931316139336431336165303233633062
    613064336232222c22737073223a225a30494143705a5442596d49222c22707073223a22614d6c6a69413d3d222c2277
    69647468223a3137362c22686569676874223a3134342c2274696d657363616c65223a39303030302c227072696e7465
    725f6964223a2273796e7468657469632d7072696e746572222c22736f757263655f73657373696f6e5f6964223a2232
    323232323232322d323232322d343232322d383232322d323232323232323232323232227d000001b0000001a67b2273
    6368656d615f76657273696f6e223a322c226b696e64223a226672616d65222c2273657373696f6e5f6964223a223131
    3131313131312d313131312d343131312d383131312d313131313131313131313131222c2273657269616c5f73686132
    3536223a2261616161616161616161616161616161616161616161616161616161616161616161616161616161616161
    616161616161616161616161616161616161616161222c2273657175656e6365223a322c2272656365697665645f6d6f
    6e6f746f6e6963223a3130302e302c22666f726d61745f6964223a223066623031663566303830303762333335336233
    3532326436633532356630303065366365333163383931316139336431336165303233633062613064336232222c2272
    74705f74696d657374616d70223a343239343936373238302c2269735f696472223a747275652c227072696e7465725f
    6964223a2273796e7468657469632d7072696e746572222c22736f757263655f73657373696f6e5f6964223a22323232
    32323232322d323232322d343232322d383232322d323232323232323232323232227d0000000265b8000001af000001
    a57b22736368656d615f76657273696f6e223a322c226b696e64223a226672616d65222c2273657373696f6e5f696422
    3a2231313131313131312d313131312d343131312d383131312d313131313131313131313131222c2273657269616c5f
    736861323536223a22616161616161616161616161616161616161616161616161616161616161616161616161616161
    61616161616161616161616161616161616161616161616161222c2273657175656e6365223a332c2272656365697665
    645f6d6f6e6f746f6e6963223a3130302e30333132352c22666f726d61745f6964223a22306662303166356630383030
    376233333533623335323264366335323566303030653663653331633839313161393364313361653032336330626130
    64336232222c227274705f74696d657374616d70223a323938342c2269735f696472223a66616c73652c227072696e74
    65725f6964223a2273796e7468657469632d7072696e746572222c22736f757263655f73657373696f6e5f6964223a22
    32323232323232322d323232322d343232322d383232322d323232323232323232323232227d0000000241e000000136
    000001327b22736368656d615f76657273696f6e223a322c226b696e64223a22636c6f736564222c2273657373696f6e
    5f6964223a2231313131313131312d313131312d343131312d383131312d313131313131313131313131222c22736572
    69616c5f736861323536223a226161616161616161616161616161616161616161616161616161616161616161616161
    6161616161616161616161616161616161616161616161616161616161222c2273657175656e6365223a342c22726563
    65697665645f6d6f6e6f746f6e6963223a3130302e303632352c227072696e7465725f6964223a2273796e7468657469
    632d7072696e746572222c22736f757263655f73657373696f6e5f6964223a2232323232323232322d323232322d3432
    32322d383232322d323232323232323232323232227d
    """
}
