import CoreMedia
import Network
import XCTest
@testable import Studio

/// The direct camera's offline parts (lan-camera.md §9, step C2): RTP,
/// H.264 reassembly with loss, interleaved framing, SDP and samples.
final class StudioLANCameraTests: XCTestCase {
    // RFC 6184 §8.2.1's example parameter sets.
    private let sps = Data(base64Encoded: "Z0IACpZTBYmI")!
    private let pps = Data(base64Encoded: "aMljiA==")!

    private func rtp(_ payload: [UInt8], sequence: UInt16, timestamp: UInt32 = 1000, marker: Bool = false, type: UInt8 = 96) -> StudioRTPPacket {
        var bytes: [UInt8] = [0x80, (marker ? 0x80 : 0) | type, UInt8(sequence >> 8), UInt8(sequence & 0xFF),
                              UInt8(timestamp >> 24), UInt8((timestamp >> 16) & 0xFF), UInt8((timestamp >> 8) & 0xFF), UInt8(timestamp & 0xFF),
                              0, 0, 0, 1]
        bytes += payload
        return StudioRTPPacket(Data(bytes))!
    }

    func testRTPHeaders() {
        let packet = rtp([0x65, 1, 2], sequence: 7, timestamp: 90_000, marker: true)
        XCTAssertEqual(packet.payloadType, 96)
        XCTAssertTrue(packet.marker)
        XCTAssertEqual(packet.sequence, 7)
        XCTAssertEqual(packet.timestamp, 90_000)
        XCTAssertEqual([UInt8](packet.payload), [0x65, 1, 2])
        // Padding (last byte counts it) and a header extension are stripped.
        var padded: [UInt8] = [0xA0, 96, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0x41, 9, 0, 0, 3]
        XCTAssertEqual([UInt8](StudioRTPPacket(Data(padded))!.payload), [0x41, 9])
        padded = [0x90, 96, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0xBE, 0xDE, 0, 1, 1, 2, 3, 4, 0x41]
        XCTAssertEqual([UInt8](StudioRTPPacket(Data(padded))!.payload), [0x41])
        XCTAssertNil(StudioRTPPacket(Data([0x40, 96, 0, 1])), "Too short, wrong version")
    }

    func testFragmentsMakeAPictureAndWaitForTheFirstIDR() {
        var assembler = StudioH264Assembler(parameterSets: [sps, pps])
        // A P-frame before any IDR is not shown.
        XCTAssertEqual(assembler.consume(rtp([0x41, 1, 2], sequence: 1, timestamp: 1, marker: true)), [])
        // IDR in three FU-A fragments: indicator 0x7C (NRI 3, type 28), header S/E bits + type 5.
        XCTAssertEqual(assembler.consume(rtp([0x7C, 0x85, 0xAA], sequence: 2, timestamp: 2)), [])
        XCTAssertEqual(assembler.consume(rtp([0x7C, 0x05, 0xBB], sequence: 3, timestamp: 2)), [])
        let units = assembler.consume(rtp([0x7C, 0x45, 0xCC], sequence: 4, timestamp: 2, marker: true))
        XCTAssertEqual(units.count, 1)
        XCTAssertTrue(units.first?.isIDR ?? false)
        XCTAssertEqual(units.first.map { [UInt8]($0.nalUnits[0]) }, [0x65, 0xAA, 0xBB, 0xCC])
        // Then P-frames show.
        XCTAssertEqual(assembler.consume(rtp([0x41, 7], sequence: 5, timestamp: 3, marker: true)).count, 1)
    }

    func testALostPacketDropsThePictureUntilTheNextIDR() {
        var assembler = StudioH264Assembler(parameterSets: [sps, pps])
        _ = assembler.consume(rtp([0x65, 1], sequence: 1, timestamp: 1, marker: true))
        // Sequence 3 arrives without 2: the fragment set is broken.
        XCTAssertEqual(assembler.consume(rtp([0x5C, 0x81, 1], sequence: 3, timestamp: 2)), [])
        XCTAssertEqual(assembler.consume(rtp([0x5C, 0x41, 2], sequence: 4, timestamp: 2, marker: true)), [])
        XCTAssertEqual(assembler.consume(rtp([0x41, 3], sequence: 5, timestamp: 3, marker: true)), [], "Waits for an IDR after a loss")
        XCTAssertEqual(assembler.consume(rtp([0x65, 4], sequence: 6, timestamp: 4, marker: true)).count, 1)
        XCTAssertEqual(assembler.consume(rtp([0x41, 5], sequence: 7, timestamp: 5, marker: true)).count, 1)
    }

    func testSTAPACarriesTheParameterSetsInBand() {
        var assembler = StudioH264Assembler()
        var stap: [UInt8] = [0x78]
        for nal in [[UInt8](sps), [UInt8](pps), [0x65, 9, 9]] { stap += [UInt8(nal.count >> 8), UInt8(nal.count & 0xFF)] + nal }
        let units = assembler.consume(rtp(stap, sequence: 1, timestamp: 1, marker: true))
        XCTAssertEqual(assembler.sps, sps)
        XCTAssertEqual(assembler.pps, pps)
        XCTAssertEqual(units.first?.nalUnits.map { [UInt8]($0) }, [[0x65, 9, 9]], "Parameter sets stay out of the sample")
    }

    func testInterleavedFramesAcrossChunksAndAReply() throws {
        var reader = StudioInterleavedReader()
        let frame: [UInt8] = [0x24, 0, 0, 3, 7, 8, 9]
        XCTAssertEqual(try reader.append(Data(frame.prefix(5))), [])
        XCTAssertEqual(try reader.append(Data(frame.suffix(2))), [.frame(channel: 0, payload: Data([7, 8, 9]))])
        let reply = Data("RTSP/1.0 200 OK\r\nCSeq: 5\r\n\r\n".utf8)
        let items = try reader.append(reply + Data([0x24, 1, 0, 1, 42]))
        XCTAssertEqual(items, [.reply(reply), .frame(channel: 1, payload: Data([42]))])
        XCTAssertThrowsError(try reader.append(Data([0x00, 1])), "Anything else is refused")
    }

    func testTheSDPGivesTheTrackAndItsParameterSets() {
        let sdp = """
        v=0\r
        o=- 0 0 IN IP4 0.0.0.0\r
        a=control:*\r
        m=video 0 RTP/AVP 96\r
        a=rtpmap:96 H264/90000\r
        a=fmtp:96 packetization-mode=1;sprop-parameter-sets=Z0IACpZTBYmI,aMljiA==;profile-level-id=42000a\r
        a=control:trackID=1\r
        """
        let track = StudioCameraTrack.parse(sdp, base: "rtsps://192.168.1.20/streaming/live/1")
        XCTAssertEqual(track?.payloadType, 96)
        XCTAssertEqual(track?.codec, "H264")
        XCTAssertEqual(track?.control, "rtsps://192.168.1.20/streaming/live/1/trackID=1")
        XCTAssertEqual(track?.parameterSets, [sps, pps])
        XCTAssertEqual(StudioCameraTrack.resolve("rtsps://other/x", base: "rtsps://a/b"), "rtsps://other/x")
    }

    func testAPictureBecomesASampleWithItsFormat() throws {
        let format = try XCTUnwrap(StudioH264SampleMaker.makeFormat(sps: sps, pps: pps))
        XCTAssertGreaterThan(CMVideoFormatDescriptionGetDimensions(format).width, 0)
        var maker = StudioH264SampleMaker()
        let unit = StudioH264Assembler.AccessUnit(nalUnits: [Data([0x65, 1, 2, 3])], isIDR: true, timestamp: 1)
        let sample = try XCTUnwrap(maker.sample(unit, sps: sps, pps: pps))
        XCTAssertEqual(CMSampleBufferGetTotalSampleSize(sample), 8, "A 4-byte length, then the NAL unit")
    }

    func testFirstPLAYTailProducesPictureBeforeAnyFurtherRead() throws {
        func frame(_ nal: [UInt8], sequence: UInt16, timestamp: UInt8) -> Data {
            let packet: [UInt8] = [0x80, 0xE0, UInt8(sequence >> 8), UInt8(sequence & 0xFF),
                                   0, 0, 0, timestamp, 0, 0, 0, 1] + nal
            return Data([0x24, 0, UInt8(packet.count >> 8), UInt8(packet.count & 0xFF)] + packet)
        }
        // A complete IDR and part of the next P frame arrive with PLAY's reply.
        let first = frame([0x65, 1, 2, 3], sequence: 1, timestamp: 1)
        let second = frame([0x41, 4, 5], sequence: 2, timestamp: 2)
        var decoder = StudioLANCameraFrameDecoder(parameterSets: [sps, pps], payloadType: 96)
        let samples = try decoder.samples(from: first + second.prefix(6))
        XCTAssertEqual(samples.count, 1, "The PLAY tail must not wait for another network read")
        XCTAssertEqual(CMSampleBufferGetTotalSampleSize(try XCTUnwrap(samples.first)), 8)
        XCTAssertEqual(try decoder.samples(from: Data(second.dropFirst(6))).count, 1,
                       "Partial following packets keep their framing across the tail/read boundary")
    }

    private func playbackDescription(base: String? = nil, control: String = "trackID=1") -> StudioRTSPResponse {
        let sdp = "v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\na=control:\(control)\r\n"
        return .init(status: 200, headers: base.map { ["content-base": [$0]] } ?? [:], body: Data(sdp.utf8))
    }

    func testPlaybackTargetsKeepAcceptedPathAndAllowOnlySameSecurePrinter() throws {
        let host = "192.168.1.20", requested = "rtsps://192.168.1.20/streaming/live/"
        let relative = try XCTUnwrap(StudioLANCameraPlaybackDescription(response: playbackDescription(), requestedURL: requested, host: host))
        XCTAssertEqual(relative.base, requested)
        XCTAssertEqual(relative.track.control, requested + "trackID=1")
        let base = "rtsps://192.168.1.20:322/streaming/live/"
        let absolute = base + "trackID=2"
        let supplied = try XCTUnwrap(StudioLANCameraPlaybackDescription(response: playbackDescription(base: base, control: absolute), requestedURL: requested, host: host))
        XCTAssertEqual(supplied.base, base, "Do not strip a server's significant trailing slash from PLAY")
        XCTAssertEqual(supplied.track.control, absolute)
    }

    func testUntrustedContentBaseCannotProducePlaybackTargets() {
        let requested = "rtsps://192.168.1.20/streaming/live/1"
        for base in ["rtsps://192.168.1.21/live/", "rtsp://192.168.1.20/live/",
                     "rtsps://192.168.1.20:8554/live/", "rtsps://bblp:secret@192.168.1.20/live/",
                     "rtsps://192.168.1.20/live/#fragment", "rtsps://192.168.1.20/live/%0d%0aInjected", "/relative/"] {
            XCTAssertNil(StudioLANCameraPlaybackDescription(response: playbackDescription(base: base), requestedURL: requested, host: "192.168.1.20"),
                         "An invalid Content-Base must prevent both SETUP and PLAY: \(base)")
        }
    }

    func testUntrustedAbsoluteSDPControlCannotProducePlaybackTargets() {
        let requested = "rtsps://192.168.1.20/streaming/live/1"
        for control in ["rtsps://192.168.1.21/track", "rtsp://192.168.1.20/track",
                        "RTSP://192.168.1.20/track", "https://192.168.1.20/track", "//192.168.1.21/track",
                        "rtsps://192.168.1.20:8554/track", "rtsps://bblp:secret@192.168.1.20/track",
                        "rtsps://192.168.1.20/track#fragment", "rtsps://192.168.1.20/track%0aInjected"] {
            XCTAssertNil(StudioLANCameraPlaybackDescription(response: playbackDescription(control: control), requestedURL: requested, host: "192.168.1.20"),
                         "An absolute SDP track must remain inside the verified secure printer endpoint: \(control)")
        }
    }

    func testAmbiguousContentBaseAndInvalidOriginalEndpointAreRejected() {
        let requested = "rtsps://192.168.1.20/streaming/live/1"
        let description = playbackDescription()
        let ambiguous = StudioRTSPResponse(status: 200, headers: ["content-base": [requested, requested + "/"]], body: description.body)
        XCTAssertNil(StudioLANCameraPlaybackDescription(response: ambiguous, requestedURL: requested, host: "192.168.1.20"))
        XCTAssertNil(StudioLANCameraPlaybackDescription(response: description, requestedURL: requested, host: "192.168.1.21"))
    }

    func testDigestAnswersFollowTheMethodAndCount() throws {
        var state = try StudioRTSPDigestState(challenges: ["Digest realm=\"Bambu\", nonce=\"abc\", qop=\"auth\""], password: "12345678")
        let first = try state.answer(method: "SETUP", uri: "rtsps://h/x/trackID=1")
        let second = try state.answer(method: "PLAY", uri: "rtsps://h/x")
        XCTAssertTrue(first.contains("nc=00000001") && second.contains("nc=00000002"))
        XCTAssertTrue(first.contains("uri=\"rtsps://h/x/trackID=1\""))
        XCTAssertThrowsError(try StudioRTSPDigestState(challenges: ["Negotiate abc"], password: "12345678"))
    }
}


/// Synthetic stream/renderer inputs only. These tests cannot open a connection.
@MainActor final class StudioLANCameraPlayerLifecycleTests: XCTestCase {
    private func start(_ player: StudioLANCameraPlayer, remote: Bool = false, still: Bool = false) {
        player.start(host: "synthetic.invalid", serial: "synthetic", accessCode: "synthetic",
                     chain: [], url: "rtsps://synthetic.invalid/streaming/live/", remote: remote, still: still)
    }

    private func sample() throws -> CMSampleBuffer {
        var maker = StudioH264SampleMaker()
        return try XCTUnwrap(maker.sample(.init(nalUnits: [Data([0x65, 1, 2, 3])], isIDR: true, timestamp: 1),
                                         sps: Data(base64Encoded: "Z0IACpZTBYmI")!, pps: Data(base64Encoded: "aMljiA==")!))
    }

    private func waitUntil(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), description, file: file, line: line)
        if !condition() { throw LANCameraTestError.timedOut }
    }

    /// Runs `reader` on another thread while the main thread waits, as in a
    /// main-thread hitch: no main-actor job (watchdog or step) runs meanwhile.
    private func blockingMainThread(_ reader: @escaping @Sendable () -> Void) {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { reader(); done.signal() }
        done.wait()
    }

    func testNewPlayerNeedsExplicitPlayAndRefusalNeverRetries() async throws {
        let fake = LANCameraFake(), player = fake.player()
        defer { player.stop(); fake.finishAll() }
        XCTAssertTrue(player.stoppedByOwner)
        XCTAssertEqual(player.phase, .stopped)
        await Task.yield()
        XCTAssertEqual(fake.starts.count, 0)
        start(player)
        try await waitUntil("Explicit Play starts once") { fake.starts.count == 1 }
        XCTAssertEqual(fake.starts[0].url, "rtsps://synthetic.invalid/streaming/live/", "The accepted path is not rewritten")
        start(player)
        fake.finish(0, outcome: "The camera refused the access code.")
        try await waitUntil("Refusal retires the stream") { player.phase == .unavailable }
        XCTAssertTrue(player.stoppedByOwner)
        XCTAssertEqual(player.message, "The camera refused the access code.")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(fake.starts.count, 1, "A refusal and duplicate Play cannot queue another connection")
        XCTAssertTrue(player.diagnostics.ended)
        XCTAssertEqual(fake.cancelledAtExit, [false], "A refusal is a natural single-session failure")
    }

    func testStopAndWaitKeepsSlotUntilCloseAndRejectsLateSamples() async throws {
        let fake = LANCameraFake(), player = fake.player(), compressed = try sample()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("First stream started") { fake.starts.count == 1 }
        var finishedWaiting = false
        let waiter = Task { await player.stopAndWait(); finishedWaiting = true }
        try await waitUntil("Stop waits for stream cleanup") { player.phase == .stopping }
        player.stop(); start(player)
        XCTAssertFalse(fake.show(0, sample: compressed))
        XCTAssertEqual(fake.enqueued, 0)
        XCTAssertFalse(finishedWaiting)
        XCTAssertEqual(fake.starts.count, 1)
        fake.finish(0)
        await waiter.value
        XCTAssertEqual(player.phase, .stopped)
        XCTAssertTrue(player.stoppedByOwner)
        XCTAssertEqual(fake.starts.count, 1, "Finishing cleanup must not start a queued session")
        XCTAssertEqual(fake.cancelledAtExit, [true], "Stop must propagate cancellation into the stream task")
        start(player)
        try await waitUntil("A later explicit Play starts a second session") { fake.starts.count == 2 }
        XCTAssertFalse(fake.show(0, sample: compressed), "Retired generation cannot feed the new layer")
        XCTAssertTrue(fake.show(1, sample: compressed))
        XCTAssertEqual(fake.enqueued, 1)
        player.stop(); fake.finish(1)
        try await waitUntil("Second cleanup finished") { player.phase == .stopped }
    }

    func testStopBeforeInitialFlushPreventsConnectionAndWaitsForFlush() async throws {
        let fake = LANCameraFake(), flush = LANCameraTestGate()
        fake.beforeReset = { await flush.wait() }
        let player = fake.player()
        defer { flush.finish(); player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Initial flush is suspended") { flush.waiting }
        player.stop(); start(player)
        XCTAssertEqual(player.phase, .stopping)
        XCTAssertEqual(fake.starts.count, 0)
        flush.finish()
        try await waitUntil("Cancelled initial flush retires without opening a stream") { player.phase == .stopped }
        XCTAssertEqual(fake.starts.count, 0)
        XCTAssertTrue(player.stoppedByOwner)
    }

    func testEnqueueIsNotLiveUntilRendererHasFirstDisplayableFrame() async throws {
        let fake = LANCameraFake(), player = fake.player()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        fake.now = 0.2
        XCTAssertTrue(fake.show(0, sample: try sample()))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(player.phase, .connecting)
        XCTAssertNil(player.diagnostics.firstFrameReadyAfterSeconds)
        XCTAssertEqual(player.diagnostics.enqueuedSamples, 1)
        fake.ready = true
        try await waitUntil("Decoder readiness permits Live") { player.phase == .live }
        XCTAssertEqual(try XCTUnwrap(player.diagnostics.firstFrameReadyAfterSeconds), 0.2, accuracy: 0.001)
        XCTAssertEqual(fake.starts.count, 1)
    }

    func testAwayStillClosesAtTheFirstDisplayablePicture() async throws {
        let fake = LANCameraFake(), player = fake.player()
        defer { player.stop(); fake.finishAll() }
        start(player, remote: true, still: true)
        try await waitUntil("Synthetic still stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample()))
        fake.ready = true
        try await waitUntil("First picture closes the still stream") { player.phase == .stopping }
        XCTAssertFalse(fake.show(0, sample: try sample()), "No more pictures can reach the stopped reader")
        fake.finish(0)
        try await waitUntil("The reader is closed but the still is retained") { player.phase == .stopped }
        XCTAssertTrue(player.awayStillAvailable)
        XCTAssertFalse(player.awayLivePaused)
        XCTAssertEqual(fake.cancelledAtExit, [true])
        player.stop()
        XCTAssertFalse(player.awayStillAvailable)
    }

    func testAwayLiveHasOneFiveMinuteWindowIncludingReconnects() async throws {
        let fake = LANCameraFake(), player = fake.eventPlayer()
        defer { player.stop(); fake.finishAll() }
        start(player, remote: true)
        try await waitUntil("Synthetic remote stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample()))
        fake.ready = true
        try await waitUntil("Remote camera shows live") { player.phase == .live }
        fake.now = StudioAwayCameraPolicy.playbackSeconds - 0.1
        fake.event(0, .reconnecting)
        fake.now = StudioAwayCameraPolicy.playbackSeconds
        try await waitUntil("Time limit cancels even during recovery") { player.phase == .stopping }
        XCTAssertTrue(player.awayLivePaused)
        fake.finish(0)
        try await waitUntil("Relayed reader closed") { player.phase == .stopped }
        XCTAssertEqual(fake.cancelledAtExit, [true])
        XCTAssertEqual(fake.starts.count, 1)
        XCTAssertTrue(player.awayStillAvailable)
    }

    func testFiveSecondDeadlineExpiresQueuedButUndisplayablePictureDuringStalledRead() async throws {
        let fake = LANCameraFake(), player = fake.player()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample()))
        fake.now = 5.1
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotEqual(player.phase, .stopping, "Five seconds is too short for connect, sign-in, SETUP, PLAY and a keyframe")
        fake.now = StudioLANCameraPlayer.firstPictureSeconds + 0.1
        try await waitUntil("Independent first-frame watchdog cancels stalled reader") { player.phase == .stopping }
        XCTAssertTrue(player.stoppedByOwner)
        XCTAssertNil(player.diagnostics.firstFrameReadyAfterSeconds)
        XCTAssertEqual(player.message, "The camera didn't show a picture within ten seconds.")
        fake.ready = true
        XCTAssertFalse(fake.show(0, sample: try sample()))
        fake.finish(0)
        try await waitUntil("Deadline result survives stream cleanup") { player.phase == .unavailable }
        XCTAssertNil(player.diagnostics.firstFrameReadyAfterSeconds)
        XCTAssertEqual(fake.starts.count, 1)
    }

    func testRendererFailureCannotRemainLiveOrBeHiddenByMoreCompressedSamples() async throws {
        let fake = LANCameraFake(), player = fake.player()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample())); fake.ready = true
        try await waitUntil("Live") { player.phase == .live }
        fake.failed = true
        XCTAssertFalse(fake.show(0, sample: try sample()))
        XCTAssertEqual(player.phase, .stopping)
        fake.finish(0)
        try await waitUntil("Renderer failure survives cleanup") { player.phase == .unavailable }
        XCTAssertEqual(player.message, "The camera picture couldn't be displayed.")
        XCTAssertEqual(fake.enqueued, 1)
    }

    func testLiveFrameDeadlineRunsWithoutAnotherNetworkChunk() async throws {
        let fake = LANCameraFake(), player = fake.player()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample())); fake.ready = true
        try await waitUntil("Live") { player.phase == .live }
        fake.now = 3.1
        try await waitUntil("Stalled network cannot leave an old image marked Live") { player.phase == .stopping }
        XCTAssertTrue(player.stoppedByOwner)
        fake.finish(0)
        try await waitUntil("Stalled stream closed") { player.phase == .unavailable }
        XCTAssertEqual(player.message, "The camera stopped sending pictures.")
        XCTAssertEqual(fake.starts.count, 1)
    }

    // MARK: Live, not delayed (2 Nov 2026)

    func testCatchUpKeepsThePictureUntilTheNewSessionsFirstPicture() async throws {
        let fake = LANCameraFake(), player = fake.eventPlayer()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample())); fake.ready = true
        try await waitUntil("Live") { player.phase == .live }
        fake.now = 1
        fake.event(0, .catchingUp)
        XCTAssertEqual(player.recovery, .catchingUp)
        // A restart over a slow route takes longer than the 3 s picture gap
        // allowed while live; the old picture stays up meanwhile.
        fake.now = 5
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(player.phase, .live, "Catching up is not a stalled stream")
        XCTAssertTrue(fake.show(0, sample: try sample()), "The new session's keyframe is shown")
        XCTAssertNil(player.recovery, "The first new picture is live again")
        XCTAssertEqual(player.diagnostics.recoveries, 1)
        XCTAssertEqual(fake.starts.count, 1, "The stream reopens itself; the player never starts another")
        fake.now = 8.1
        try await waitUntil("The stall watchdog applies again after catching up") { player.phase == .stopping }
        fake.finish(0)
        try await waitUntil("Ended") { player.phase == .unavailable }
        XCTAssertEqual(player.message, "The camera stopped sending pictures.")
    }

    func testCatchUpThatNeverShowsAPictureEndsAfterTheFirstPictureBudget() async throws {
        let fake = LANCameraFake(), player = fake.eventPlayer()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample())); fake.ready = true
        try await waitUntil("Live") { player.phase == .live }
        fake.now = 1
        fake.event(0, .catchingUp)
        fake.now = 1 + StudioLANCameraPlayer.firstPictureSeconds - 0.5
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(player.phase, .live)
        fake.now = 1 + StudioLANCameraPlayer.firstPictureSeconds + 0.1
        try await waitUntil("A restart that never delivers ends") { player.phase == .stopping }
        XCTAssertNil(player.recovery)
        fake.finish(0)
        try await waitUntil("Ended") { player.phase == .unavailable }
        XCTAssertEqual(player.message, "The camera couldn't catch up with the live picture.")
        XCTAssertEqual(fake.starts.count, 1)
    }

    func testReconnectShowsItsOwnNoteAndLateEventsAreIgnored() async throws {
        let fake = LANCameraFake(), player = fake.eventPlayer()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample())); fake.ready = true
        try await waitUntil("Live") { player.phase == .live }
        fake.event(0, .reconnecting)
        XCTAssertEqual(player.recovery, .reconnecting)
        XCTAssertEqual(StudioLANCameraRecoveryText.note(player.recovery), "Reconnecting…")
        player.stop()
        XCTAssertNil(player.recovery, "Stop clears the note")
        fake.event(0, .catchingUp)
        XCTAssertNil(player.recovery, "A retired session cannot set a note")
        fake.finish(0)
        try await waitUntil("Stopped") { player.phase == .stopped }
    }

    func testAwayFromHomeAStartGetsTwentySeconds() async throws {
        let fake = LANCameraFake(), player = fake.player()
        defer { player.stop(); fake.finishAll() }
        player.start(host: "synthetic.invalid", serial: "synthetic", accessCode: "synthetic",
                     chain: [], url: "rtsps://synthetic.invalid/streaming/live/", remote: true)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.starts[0].remote)
        fake.now = StudioLANCameraPlayer.firstPictureSeconds + 0.1
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(player.phase, .connecting, "Relay round trips make a slow start normal away from home")
        fake.now = StudioLANCameraPlayer.remoteFirstPictureSeconds + 0.1
        try await waitUntil("The longer budget still ends a start that never shows a picture") { player.phase == .stopping }
        fake.finish(0)
        try await waitUntil("Ended") { player.phase == .unavailable }
        XCTAssertEqual(player.message, "The camera didn't show a picture within twenty seconds.")
    }

    // MARK: Smooth on every link (2 Nov 2026)

    func testASlowRouteShowsACalmNoteThatYieldsToACatchUp() async throws {
        let fake = LANCameraFake(), player = fake.eventPlayer()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample())); fake.ready = true
        try await waitUntil("Live") { player.phase == .live }
        fake.event(0, .slowConnection(true))
        XCTAssertTrue(player.slowConnection)
        XCTAssertNil(player.recovery, "A slow route is not a new session")
        XCTAssertEqual(StudioLANCameraRecoveryText.note(player.recovery, slowConnection: player.slowConnection), "Slow connection")
        fake.event(0, .catchingUp)
        XCTAssertEqual(StudioLANCameraRecoveryText.note(player.recovery, slowConnection: player.slowConnection), "Catching up…",
                       "A new session in progress says so first")
        XCTAssertTrue(fake.show(0, sample: try sample()))
        XCTAssertNil(player.recovery)
        XCTAssertEqual(StudioLANCameraRecoveryText.note(player.recovery, slowConnection: player.slowConnection), "Slow connection")
        XCTAssertEqual(player.diagnostics.recoveries, 1, "Only new sessions count as recoveries")
        fake.event(0, .slowConnection(false))
        XCTAssertNil(StudioLANCameraRecoveryText.note(player.recovery, slowConnection: player.slowConnection))
        fake.event(0, .slowConnection(true))
        player.stop()
        XCTAssertFalse(player.slowConnection, "Stop clears the note")
        fake.event(0, .slowConnection(true))
        XCTAssertFalse(player.slowConnection, "A retired session cannot set it")
        fake.finish(0)
        try await waitUntil("Stopped") { player.phase == .stopped }
        XCTAssertNil(StudioLANCameraRecoveryText.note(nil, slowConnection: false))
        XCTAssertNil(StudioLANCameraRecoveryText.note(.slowConnection(true)))
    }

    func testABriefLossOfDisplayReadinessDoesNotEndLivePlayback() async throws {
        let fake = LANCameraFake(), player = fake.player()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample())); fake.ready = true
        try await waitUntil("Live") { player.phase == .live }
        // A flush before a keyframe may clear readiness until that keyframe is decoded.
        fake.now = 0.5; fake.ready = false
        try await Task.sleep(for: .milliseconds(40))
        fake.now = 0.5 + StudioLANCameraPlayer.notReadyGrace - 0.1
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(player.phase, .live, "Within the grace a working stream stays live")
        fake.ready = true
        try await Task.sleep(for: .milliseconds(40))
        fake.now = 1.6; fake.ready = false
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(player.phase, .live, "Ready again restarts the grace")
        fake.now = 1.6 + StudioLANCameraPlayer.notReadyGrace + 0.05
        try await waitUntil("A display that stays unready still ends playback") { player.phase == .stopping }
        fake.finish(0)
        try await waitUntil("Ended") { player.phase == .unavailable }
        XCTAssertEqual(player.message, "The camera stopped sending pictures.")
    }

    func testPicturesSubmittedOffTheMainActorReachTheDisplayAtOnce() async throws {
        let fake = LANCameraFake(), player = fake.player()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        let sink = fake.sink(0), first = StudioCameraFrameSink.Picture(sample: try sample(), timestamp: 3000, keyframe: true)
        let accepted = await Task.detached { sink.submit([first]).accepted }.value
        XCTAssertTrue(accepted)
        XCTAssertEqual(fake.enqueued, 1, "Enqueued on the reader's thread, not on a later main-actor turn")
        try await waitUntil("The books follow in one batched step") { player.diagnostics.enqueuedSamples == 1 }
        fake.ready = true
        try await waitUntil("Live") { player.phase == .live }
        player.stop()
        XCTAssertFalse(sink.isOpen, "The reader sees the stop without a hop")
        let late = StudioCameraFrameSink.Picture(sample: try sample(), timestamp: 6000, keyframe: true)
        let refused = await Task.detached { sink.submit([late]).accepted }.value
        XCTAssertFalse(refused)
        XCTAssertEqual(fake.enqueued, 1)
        fake.finish(0)
        try await waitUntil("Stopped") { player.phase == .stopped }
    }

    // MARK: Review of build 123 (2 Nov 2026)

    func testTheStallWatchdogBooksPicturesStillWaitingForTheirStepBeforeJudging() async throws {
        let steps = LANCameraSteps(), fake = LANCameraFake(), player = fake.player(scheduleStep: steps.schedule)
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample())); fake.ready = true
        try await waitUntil("Live") { player.phase == .live }
        // A main-thread hitch past the 3 s rule: the reader keeps feeding the
        // display meanwhile, and the books for its picture wait for a
        // main-actor step that has not run when the watchdog next looks.
        let sink = fake.sink(0), next = StudioCameraFrameSink.Picture(sample: try sample(), timestamp: 6000, keyframe: false)
        fake.now = 3.1
        blockingMainThread { sink.submit([next]) }
        XCTAssertEqual(fake.enqueued, 2)
        XCTAssertEqual(steps.scheduled, 1)
        XCTAssertEqual(player.diagnostics.enqueuedSamples, 1, "Its step has not run")
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(player.phase, .live, "A picture shown during a main-thread hitch is not a stalled stream")
        XCTAssertEqual(player.diagnostics.enqueuedSamples, 2, "The watchdog booked it before judging")
        steps.runAll()
        XCTAssertEqual(player.diagnostics.enqueuedSamples, 2, "The late step finds nothing left")
        fake.now = 6.2
        try await waitUntil("A real stall still ends playback") { player.phase == .stopping }
        fake.finish(0)
        try await waitUntil("Ended") { player.phase == .unavailable }
        XCTAssertEqual(player.message, "The camera stopped sending pictures.")
    }

    func testPicturesLeftOutUntilAKeyframeAreNotAStalledStream() async throws {
        let fake = LANCameraFake(), player = fake.player()
        defer { player.stop(); fake.finishAll() }
        start(player)
        try await waitUntil("Stream started") { fake.starts.count == 1 }
        XCTAssertTrue(fake.show(0, sample: try sample())); fake.ready = true
        try await waitUntil("Live") { player.phase == .live }
        let sink = fake.sink(0), compressed = try sample()
        var timestamp: UInt32 = 6000
        func pictures(_ count: Int, keyframe: Bool = false) -> [StudioCameraFrameSink.Picture] {
            (0..<count).map { index in
                defer { timestamp &+= 3000 }
                return .init(sample: compressed, timestamp: timestamp, keyframe: keyframe && index == 0)
            }
        }
        // The display reports a backlog: 2.5 s of pictures go in, then the
        // rest are left out until the next keyframe (a long GOP).
        fake.display.backlogged = true
        fake.now = 0.5
        XCTAssertEqual(sink.submit(pictures(90)).shown, 76)
        for now in [2.0, 3.4, 4.8] {
            // The camera keeps sending; each read arrives as the clock moves.
            fake.now = now
            XCTAssertEqual(sink.submit(pictures(30)), .init(accepted: true, skipped: 30))
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(player.phase, .live, "Waiting for a keyframe is not a stalled stream (\(now) s)")
        }
        XCTAssertEqual(player.diagnostics.enqueuedSamples, 77, "Only pictures shown count as enqueued")
        fake.now = 5.0
        XCTAssertEqual(sink.submit(pictures(3, keyframe: true)).shown, 3, "The keyframe resumes the picture")
        XCTAssertEqual(fake.display.flushes, 1)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(player.phase, .live)
        fake.now = 8.1
        try await waitUntil("No arrivals for three seconds still ends playback") { player.phase == .stopping }
        fake.finish(0)
        try await waitUntil("Ended") { player.phase == .unavailable }
        XCTAssertEqual(player.message, "The camera stopped sending pictures.")
    }
}

private enum LANCameraTestError: Error { case timedOut }

@MainActor private final class LANCameraTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var finished = false
    var waiting: Bool { continuation != nil }
    func wait() async {
        if finished { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func finish() {
        finished = true
        let pending = continuation; continuation = nil; pending?.resume()
    }
}

@MainActor private final class LANCameraFake {
    var starts: [StudioLANCameraPlayer.Request] = []
    private var sinks: [StudioCameraFrameSink] = []
    private var continuations: [CheckedContinuation<String, Never>?] = []
    var now: TimeInterval = 0
    var ready = false
    /// Pictures go here from whichever thread submits them, as on the device.
    let display = LANCameraFakeDisplay()
    var failed: Bool {
        get { display.failed }
        set { display.failed = newValue }
    }
    var enqueued: Int { display.enqueuedCount }
    var cancelledAtExit: [Bool] = []
    var beforeReset: (() async -> Void)?
    private var eventSinks: [StudioLANCameraPlayer.StreamEvents] = []
    private var timestamp: UInt32 = 0

    /// The same fake, also holding each stream's event callback.
    func eventPlayer() -> StudioLANCameraPlayer {
        StudioLANCameraPlayer(runEventStream: { [self] request, sink, events in
            starts.append(request); sinks.append(sink); eventSinks.append(events)
            let result: String = await withCheckedContinuation { continuations.append($0) }
            cancelledAtExit.append(Task.isCancelled)
            return result
        }, display: display.target,
           renderState: { [self] in .init(firstFrameReady: ready, failed: failed) },
           resetRenderer: { [self] in
               await beforeReset?()
               ready = false; failed = false
           }, uptime: { [self] in now }, pollInterval: .milliseconds(5))
    }
    func event(_ index: Int, _ event: StudioLANCameraPlayer.StreamEvent) { eventSinks[index](event) }

    /// `scheduleStep`: when the sink's batched bookkeeping runs for pictures
    /// submitted off the main thread (on the main thread it runs at once).
    func player(scheduleStep: @escaping StudioCameraFrameSink.Scheduler = StudioCameraFrameSink.mainQueue) -> StudioLANCameraPlayer {
        StudioLANCameraPlayer(runStream: { [self] request, sink in
            starts.append(request); sinks.append(sink)
            // Deliberately holds cancellation until the test acknowledges close.
            // This makes overlapping/queued starts observable without a network.
            let result: String = await withCheckedContinuation { continuations.append($0) }
            cancelledAtExit.append(Task.isCancelled)
            return result
        }, display: display.target,
           renderState: { [self] in .init(firstFrameReady: ready, failed: failed) },
           resetRenderer: { [self] in
               await beforeReset?()
               ready = false; failed = false
           }, uptime: { [self] in now }, pollInterval: .milliseconds(5), scheduleStep: scheduleStep)
    }
    /// One keyframe from stream `index`, as its reader would hand it over.
    func show(_ index: Int, sample: CMSampleBuffer) -> Bool {
        timestamp &+= 3000
        return sinks[index].submit([.init(sample: sample, timestamp: timestamp, keyframe: true)]).accepted
    }
    func sink(_ index: Int) -> StudioCameraFrameSink { sinks[index] }
    func finish(_ index: Int, outcome: String = "") {
        guard continuations.indices.contains(index) else { return }
        let pending = continuations[index]; continuations[index] = nil
        pending?.resume(returning: outcome)
    }
    func finishAll() { for index in continuations.indices { finish(index) } }
}

/// A display target any thread can feed and the tests can read.
final class LANCameraFakeDisplay: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [CMSampleBuffer] = []
    private var flushCount = 0
    private var flushedAt: [Int] = []
    private var isBacklogged = false
    private var isFailed = false

    var enqueuedCount: Int { lock.withLock { samples.count } }
    var flushes: Int { lock.withLock { flushCount } }
    /// How many pictures had been enqueued at each flush.
    var flushPositions: [Int] { lock.withLock { flushedAt } }
    /// Each enqueued picture's size and whether it was marked as a keyframe.
    var enqueued: [(size: Int, keyframe: Bool)] {
        lock.withLock {
            samples.map { sample in
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [NSDictionary]
                let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? NSNumber)?.boolValue ?? false
                return (CMSampleBufferGetTotalSampleSize(sample), !notSync)
            }
        }
    }
    var backlogged: Bool {
        get { lock.withLock { isBacklogged } }
        set { lock.withLock { isBacklogged = newValue } }
    }
    var failed: Bool {
        get { lock.withLock { isFailed } }
        set { lock.withLock { isFailed = newValue } }
    }
    var target: StudioCameraDisplayTarget {
        StudioCameraDisplayTarget(enqueue: { [self] sample in lock.withLock { samples.append(sample) } },
                                  flush: { [self] in lock.withLock { flushCount += 1; flushedAt.append(samples.count) } },
                                  isBacklogged: { [self] in backlogged },
                                  hasFailed: { [self] in failed })
    }
}

extension StudioLANCameraTests {
    func testPlaybackParserFailureDoesNotBlameLiveview() {
        let malformed = Data("RTSP/1.0 nope Bad\r\nCSeq: 1\r\n\r\n".utf8)
        XCTAssertThrowsError(try StudioRTSPParser.parse(malformed, expectedCSeq: 1)) { error in
            let message = StudioLANCameraFailureText.error(error)
            XCTAssertEqual(message, "Polyform Slicer couldn't read the camera's response.")
            XCTAssertFalse(message.lowercased().contains("live view"))
            XCTAssertFalse(message.lowercased().contains("access code"))
        }
        for error in [StudioRTSPError.responseTooLarge, .wrongSequence, .unexpectedData, .invalidInput] {
            XCTAssertEqual(StudioLANCameraFailureText.error(error), StudioLANCameraFailureText.invalidResponse)
        }
        XCTAssertNotEqual(StudioLANCameraFailureText.error(StudioCameraAccessCheck.Failure.response),
                          StudioLANCameraFailureText.invalidResponse,
                          "Connection closure is not a malformed protocol response")
    }

    func testPlaybackUnsupportedCapabilitiesDoNotBlameTheAccessCode() {
        XCTAssertThrowsError(try StudioRTSPAuthentication.respond(
            to: ["Digest realm=\"private-realm\", nonce=\"private-nonce\", algorithm=NOT-SUPPORTED"],
            password: "private-access-code", uri: "rtsps://private.invalid/private-path")) { error in
                let message = StudioLANCameraFailureText.error(error)
                XCTAssertEqual(message, "Polyform Slicer couldn't complete camera sign-in.")
                XCTAssertFalse(message.contains("private"))
                XCTAssertNotEqual(message, StudioLANCameraFailureText.response(status: 401))
            }
        let challenges: [any Error] = [StudioCameraAccessCheck.Failure.challenge, StudioRTSPError.malformedChallenge]
        for error in challenges {
            XCTAssertEqual(StudioLANCameraFailureText.error(error), "Polyform Slicer couldn't complete camera sign-in.")
        }
        XCTAssertEqual(StudioLANCameraFailureText.unsupportedVideo,
                       "This camera's video format isn't supported yet.")
    }

    func testPlaybackResponseMessagesDoNotExposeStatusOrInferBusyOrDisabled() {
        for status in [401, 403] {
            let message = StudioLANCameraFailureText.response(status: status)
            XCTAssertEqual(message, "The printer refused camera access.")
            XCTAssertFalse(message.contains(String(status)))
            XCTAssertFalse(message.lowercased().contains("code"), "Refusal does not prove a wrong access code")
        }
        for status in [400, 404, 453, 454, 500, 503] {
            let message = StudioLANCameraFailureText.response(status: status)
            XCTAssertEqual(message, "The camera couldn't start a video stream.")
            XCTAssertFalse(message.contains(String(status)))
            XCTAssertFalse(message.contains("watching"))
            XCTAssertFalse(message.contains("off"))
        }
        XCTAssertEqual(StudioLANCameraFailureText.response(status: 200),
                       StudioLANCameraFailureText.invalidResponse,
                       "SETUP200 without required session metadata is not an access refusal")
    }

    func testPlaybackTransportTimeoutAndTrustMessagesStayDistinct() {
        let unreachable: [any Error] = [StudioCameraAccessCheck.Failure.connection,
                                       NWError.posix(.ECONNREFUSED), NWError.posix(.ENETUNREACH)]
        for error in unreachable {
            XCTAssertEqual(StudioLANCameraFailureText.error(error), "The camera connection is unavailable.")
        }
        XCTAssertEqual(StudioLANCameraFailureText.error(StudioCameraAccessCheck.Failure.response),
                       "The camera connection ended.")
        XCTAssertEqual(StudioLANCameraFailureText.error(StudioCameraAccessCheck.Failure.timeout),
                       "The camera didn't respond in time.",
                       "A transport deadline can happen before any picture exists")
        XCTAssertEqual(StudioLANCameraFailureText.error(StudioCameraAccessCheck.Failure.trust),
                       "The camera's secure connection could not be verified.")
        XCTAssertEqual(StudioLANCameraFailureText.error(StudioCameraAccessCheck.Failure.endpoint),
                       "The printer doesn't report a usable camera address.")
    }

    func testPlaybackUnknownErrorFallbackCannotExposePrivateDescriptions() {
        let secret = "rtsps://private-user:private-access-code@private.invalid/private-path?token=private-token " +
            "Authorization: Digest realm=private-realm nonce=private-nonce"
        let errors: [any Error] = [PrivatePlaybackError(detail: secret),
                                  NSError(domain: secret, code: 987654, userInfo: [NSLocalizedDescriptionKey: secret])]
        for error in errors {
            let message = StudioLANCameraFailureText.error(error)
            XCTAssertEqual(message, "The camera couldn't be opened.")
            for value in ["rtsps", "private", "Authorization", "Digest", "realm", "nonce", "987654"] {
                XCTAssertFalse(message.contains(value), value)
            }
        }
    }

    private struct PrivatePlaybackError: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }
}

/// Live, not delayed (2 Nov 2026): the latency cap and what follows a session.
final class StudioCameraLatencyCapTests: XCTestCase {
    private func timestamp(_ seconds: Double, base: UInt32 = 0) -> UInt32 {
        base &+ UInt32(truncatingIfNeeded: Int64((seconds * StudioCameraLatencyCap.clockRate).rounded()))
    }

    func testOnTimePicturesWithJitterAndShortStallsNeverRestart() {
        var cap = StudioCameraLatencyCap()
        for frame in 0..<(30 * 120) {
            let media = Double(frame) / 30
            // Up to 0.3 s of jitter, and every 5 s a 1.2 s stall that then arrives in a burst.
            let jitter = Double(frame % 7) * 0.05
            let stallEnd = (media / 5).rounded(.down) * 5 + 1.2
            let shown = 100 + max(media + jitter, media < stallEnd ? stallEnd : 0)
            XCTAssertEqual(cap.observe(timestamp: timestamp(media), shownAt: shown), .keep, "frame \(frame)")
        }
        XCTAssertLessThan(cap.lag, StudioCameraLatencyCap.maximumLag)
    }

    func testAShortSpikeAboveTheCapRecoversWithoutARestart() {
        var cap = StudioCameraLatencyCap()
        for frame in 0..<(30 * 30) {
            let media = Double(frame) / 30
            // On time, then a 4 s stall whose backlog drains in about half a second.
            let shown = media < 10 ? media : max(media, 14 + 0.25 * (media - 10))
            XCTAssertEqual(cap.observe(timestamp: timestamp(media), shownAt: shown), .keep, "frame \(frame)")
        }
    }

    func testARouteSlowerThanTheCameraRestartsOnceTheDelayStaysAboveTheCap() throws {
        var cap = StudioCameraLatencyCap()
        var restartAt: TimeInterval?
        // The v1 relay carries about 80% of the camera's bitrate: each second of
        // video takes 1.25 s, so the delay grows by a quarter second per second.
        for frame in 0..<(30 * 60) {
            let media = Double(frame) / 30, shown = 50 + media * 1.25
            if cap.observe(timestamp: timestamp(media), shownAt: shown) == .restart { restartAt = shown; break }
        }
        // 2.5 s behind at media 10 s (shown 62.5), then 2 s sustained.
        XCTAssertEqual(try XCTUnwrap(restartAt), 64.5, accuracy: 0.1)
        XCTAssertGreaterThan(cap.lag, StudioCameraLatencyCap.maximumLag)
        cap.newSession()
        XCTAssertEqual(cap.lag, 0)
        XCTAssertEqual(cap.observe(timestamp: timestamp(0, base: 777), shownAt: 70), .keep, "A new session measures afresh")
    }

    func testRestartsAreAtLeastTenSecondsApart() {
        var cap = StudioCameraLatencyCap()
        var restarts: [TimeInterval] = []
        var sessionStart: TimeInterval = 0, frame = 0
        while restarts.count < 3, frame < 100_000 {
            let media = Double(frame) / 30, shown = sessionStart + media * 3
            if cap.observe(timestamp: timestamp(media), shownAt: shown) == .restart {
                restarts.append(shown); cap.newSession(); sessionStart = shown + 1; frame = 0
                continue
            }
            frame += 1
        }
        XCTAssertEqual(restarts.count, 3)
        XCTAssertEqual(restarts.first ?? 0, 5.8, accuracy: 0.05, "The first restart is not delayed")
        for (earlier, later) in zip(restarts, restarts.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later - earlier, StudioCameraLatencyCap.minimumRestartInterval - 0.001)
        }
    }

    func testTheRTPClockWrapsWithoutLookingBehind() {
        var cap = StudioCameraLatencyCap()
        let base = UInt32.max - 45_000 // wraps half a second in
        for frame in 0..<300 {
            let media = Double(frame) / 30
            XCTAssertEqual(cap.observe(timestamp: timestamp(media, base: base), shownAt: 10 + media), .keep)
            XCTAssertLessThan(cap.lag, 0.01, "frame \(frame)")
        }
    }

    func testACameraClockJumpIsMeasuredAfreshInsteadOfRestarting() {
        var cap = StudioCameraLatencyCap()
        for frame in 0..<150 {
            let media = Double(frame) / 30
            XCTAssertEqual(cap.observe(timestamp: timestamp(media), shownAt: media), .keep)
        }
        // The camera's clock goes back an hour; pictures keep arriving on time.
        let jumped = timestamp(5) &- timestamp(3600)
        for frame in 0..<300 {
            let media = Double(frame) / 30
            XCTAssertEqual(cap.observe(timestamp: jumped &+ timestamp(media), shownAt: 5 + media), .keep, "frame \(frame)")
            XCTAssertLessThan(cap.lag, 0.01)
        }
    }

    func testOnlyACatchUpOrADroppedConnectionReopensAndNeverTheFirstFailure() {
        typealias Stream = StudioLANCameraStream
        XCTAssertEqual(Stream.next(after: .ended(""), reopened: true, retried: false, now: 100, lastReopen: nil), .finish(""))
        XCTAssertEqual(Stream.next(after: .ended("The camera connection ended."), reopened: false, retried: false, now: 100, lastReopen: nil),
                       .finish("The camera connection ended."))
        XCTAssertEqual(Stream.next(after: .fellBehind, reopened: false, retried: false, now: 100, lastReopen: nil),
                       .reopen(after: .milliseconds(300), event: .catchingUp))
        XCTAssertEqual(Stream.next(after: .lost("Lost"), reopened: false, retried: false, now: 100, lastReopen: nil),
                       .reopen(after: .seconds(1), event: .reconnecting))
        XCTAssertEqual(Stream.next(after: .lost("Lost"), reopened: true, retried: false, now: 100, lastReopen: 95),
                       .finish("Lost"), "A route that keeps dropping can't spin")
        XCTAssertEqual(Stream.next(after: .lost("Lost"), reopened: true, retried: false, now: 100, lastReopen: 90),
                       .reopen(after: .seconds(1), event: .reconnecting))
        // The first session's failure (or refusal) ends playback, as before.
        XCTAssertEqual(Stream.next(after: .failedToStart("No", retryable: true), reopened: false, retried: false, now: 100, lastReopen: nil),
                       .finish("No"))
        // A reopened session may lose the race for the printer's viewer slot once.
        XCTAssertEqual(Stream.next(after: .failedToStart("No", retryable: true), reopened: true, retried: false, now: 100, lastReopen: 99),
                       .reopen(after: .seconds(1), event: nil))
        XCTAssertEqual(Stream.next(after: .failedToStart("No", retryable: true), reopened: true, retried: true, now: 100, lastReopen: 99),
                       .finish("No"))
        XCTAssertEqual(Stream.next(after: .failedToStart("Refused", retryable: false), reopened: true, retried: false, now: 100, lastReopen: 99),
                       .finish("Refused"), "A refusal is never retried")
    }

    func testOnlyTransportFailuresAreRetriedOrTreatedAsADroppedConnection() {
        XCTAssertFalse(StudioLANCameraFailureText.retryable(status: 401))
        XCTAssertFalse(StudioLANCameraFailureText.retryable(status: 403))
        XCTAssertFalse(StudioLANCameraFailureText.retryable(status: 200))
        XCTAssertTrue(StudioLANCameraFailureText.retryable(status: 453))
        XCTAssertTrue(StudioLANCameraFailureText.retryable(status: 503))
        XCTAssertTrue(StudioLANCameraFailureText.retryable(StudioCameraAccessCheck.Failure.connection))
        XCTAssertTrue(StudioLANCameraFailureText.retryable(StudioCameraAccessCheck.Failure.timeout))
        XCTAssertFalse(StudioLANCameraFailureText.retryable(StudioCameraAccessCheck.Failure.trust))
        XCTAssertFalse(StudioLANCameraFailureText.retryable(StudioCameraAccessCheck.Failure.challenge))
        XCTAssertFalse(StudioLANCameraFailureText.retryable(StudioRTSPError.malformedResponse))
        XCTAssertTrue(StudioLANCameraFailureText.connectionDropped(StudioCameraAccessCheck.Failure.connection))
        XCTAssertTrue(StudioLANCameraFailureText.connectionDropped(StudioCameraAccessCheck.Failure.response))
        XCTAssertFalse(StudioLANCameraFailureText.connectionDropped(StudioCameraAccessCheck.Failure.timeout),
                       "A stalled read belongs to the player's watchdog")
        XCTAssertFalse(StudioLANCameraFailureText.connectionDropped(CancellationError()))
    }

    func testDecodedFramesKeepTheirCaptureTime() throws {
        func frame(_ nal: [UInt8], sequence: UInt16, timestamp: UInt32) -> Data {
            let packet: [UInt8] = [0x80, 0xE0, UInt8(sequence >> 8), UInt8(sequence & 0xFF),
                                   UInt8(timestamp >> 24), UInt8((timestamp >> 16) & 0xFF), UInt8((timestamp >> 8) & 0xFF), UInt8(timestamp & 0xFF),
                                   0, 0, 0, 1] + nal
            return Data([0x24, 0, UInt8(packet.count >> 8), UInt8(packet.count & 0xFF)] + packet)
        }
        var decoder = StudioLANCameraFrameDecoder(parameterSets: [Data(base64Encoded: "Z0IACpZTBYmI")!, Data(base64Encoded: "aMljiA==")!],
                                                  payloadType: 96)
        let frames = try decoder.frames(from: frame([0x65, 1, 2], sequence: 1, timestamp: 90_000) +
                                        frame([0x41, 3], sequence: 2, timestamp: 93_000))
        XCTAssertEqual(frames.map(\.timestamp), [90_000, 93_000])
    }
}

// MARK: - Smooth on every link (2 Nov 2026)

/// The direct camera on a route too slow for it: restarts stop being the answer.
extension StudioCameraLatencyCapTests {
    /// Sessions on a route that takes `rate(session)` seconds per second of
    /// video; a restart opens the next session `reopen(session)` seconds later.
    private func simulate(rate: (Int) -> Double, reopen: (Int) -> TimeInterval = { _ in 3.4 },
                          until end: TimeInterval) -> (restarts: [TimeInterval], changes: [(at: TimeInterval, slow: Bool)]) {
        var cap = StudioCameraLatencyCap()
        var restarts: [TimeInterval] = [], changes: [(at: TimeInterval, slow: Bool)] = []
        var session = 0, sessionStart: TimeInterval = 0, frame = 0
        cap.newSession()
        while true {
            let media = Double(frame) / 30, shown = sessionStart + media * rate(session)
            guard shown <= end else { break }
            let decision = cap.observe(timestamp: timestamp(media), shownAt: shown)
            if let slow = cap.slowLinkChange() { changes.append((shown, slow)) }
            if decision == .restart {
                restarts.append(shown)
                session += 1; sessionStart = shown + reopen(session); frame = 0
                cap.newSession(afterCatchUp: true)
                continue
            }
            frame += 1
        }
        return (restarts, changes)
    }

    func testARouteThatCantCarryTheStreamStopsTheTenSecondRestarts() throws {
        // The v1 relay: each second of video takes 1.25 s; a restart takes 3.4 s to show a picture.
        let run = simulate(rate: { _ in 1.25 }, until: 160)
        XCTAssertGreaterThanOrEqual(run.restarts.count, 4)
        XCTAssertEqual(run.restarts[0], 14.5, accuracy: 0.15, "The first fall behind restarts as before")
        XCTAssertEqual(run.restarts[1], 32.5, accuracy: 0.2, "So does the second")
        // The session after that falls behind again within 15 s: the route is too slow.
        XCTAssertEqual(run.changes.count, 1)
        XCTAssertTrue(run.changes[0].slow)
        XCTAssertEqual(run.changes[0].at, 50.4, accuracy: 0.25)
        // No third restart at the old cap: the picture plays on until it is more than 8 s behind.
        XCTAssertEqual(run.restarts[2], 77.9, accuracy: 0.3)
        for (earlier, later) in zip(run.restarts.dropFirst(), run.restarts.dropFirst(2)) {
            XCTAssertGreaterThanOrEqual(later - earlier, StudioCameraLatencyCap.slowLinkRestartInterval)
        }
    }

    func testRoutesThatOnlyStallNowAndThenKeepThePlainRestart() {
        // About 10% short: a session keeps up for 25 s before it falls behind.
        let run = simulate(rate: { _ in 1.1 }, until: 400)
        XCTAssertGreaterThanOrEqual(run.restarts.count, 8)
        XCTAssertTrue(run.changes.isEmpty, "Sessions that keep up for a while are passing stalls")
        for (earlier, later) in zip(run.restarts, run.restarts.dropFirst()) {
            XCTAssertLessThan(later - earlier, 40, "The plain restart still keeps the picture near live")
        }
    }

    func testQuickFallsMoreThanAMinuteApartDoNotMakeTheRouteSlow() throws {
        // The second session took 50 s to start: its restart is more than a minute after the first.
        let run = simulate(rate: { _ in 1.25 }, reopen: { $0 == 1 ? 50 : 3.4 }, until: 140)
        XCTAssertEqual(run.restarts.count, 3)
        XCTAssertEqual(run.restarts[0], 14.5, accuracy: 0.15)
        XCTAssertEqual(run.restarts[1], 79.1, accuracy: 0.3)
        XCTAssertEqual(run.restarts[2], 97.0, accuracy: 0.4, "Two quick falls, but a minute apart: still restarts")
        XCTAssertEqual(run.changes.first?.slow, true)
        XCTAssertEqual(run.changes.first?.at ?? 0, 115.0, accuracy: 0.5, "Two quick falls within a minute: slow")
    }

    func testASlowRouteThatCarriesTheStreamAgainEndsTheSlowState() throws {
        // From the fourth session on the route keeps up (the direct link took over).
        let run = simulate(rate: { $0 >= 3 ? 1.0 : 1.25 }, until: 220)
        XCTAssertEqual(run.restarts.count, 3, "No restart once the route keeps up")
        XCTAssertEqual(run.changes.map(\.slow), [true, false])
        let recovered = try XCTUnwrap(run.changes.last?.at)
        XCTAssertEqual(recovered - (run.restarts[2] + 3.4), StudioCameraLatencyCap.calmPeriod, accuracy: 0.1,
                       "A minute of live pictures")
    }
}

/// Which pictures go to the display: only whole GOPs are ever left out.
final class StudioCameraBacklogTests: XCTestCase {
    private typealias Picture = StudioCameraBacklog.Picture
    private func pictures(_ pattern: String, from start: UInt32 = 0) -> [Picture] {
        pattern.enumerated().map { .init(keyframe: $0.element == "K", timestamp: start &+ UInt32($0.offset) * 3000) }
    }

    func testABatchStartsAtItsNewestKeyframeAndNeverMidGOP() {
        var backlog = StudioCameraBacklog()
        XCTAssertEqual(backlog.plan(pictures("KPPP"), displayBacklogged: false), .init(keep: 0..<4))
        XCTAssertEqual(backlog.plan(pictures("PPKP"), displayBacklogged: false), .init(keep: 2..<4, skipped: 2),
                       "Older pictures before a keyframe would only flash past")
        XCTAssertEqual(backlog.plan(pictures("PKPPKP"), displayBacklogged: false), .init(keep: 4..<6, skipped: 4),
                       "Whole GOPs go, up to the newest keyframe")
        XCTAssertEqual(backlog.plan(pictures("PPPP"), displayBacklogged: false), .init(keep: 0..<4),
                       "Without a keyframe every picture is a reference for the next")
        XCTAssertEqual(backlog.plan([], displayBacklogged: true), .init(keep: 0..<0))
    }

    func testABackloggedDisplayTakesAtMostTwoAndAHalfSecondsThenWaitsForAKeyframe() {
        var backlog = StudioCameraBacklog()
        XCTAssertEqual(backlog.plan(pictures("KPPPP"), displayBacklogged: false), .init(keep: 0..<5))
        var kept = 0, timestamp: UInt32 = 5 * 3000
        for _ in 0..<10 { // 3 s of pictures while the display holds a backlog
            let plan = backlog.plan(pictures("PPPPPPPPP", from: timestamp), displayBacklogged: true)
            timestamp &+= 9 * 3000
            XCTAssertFalse(plan.flushFirst)
            XCTAssertTrue(plan.keep.isEmpty || plan.keep.lowerBound == 0)
            kept += plan.keep.count
        }
        XCTAssertEqual(kept, 76, "2.5 s after the first backlogged picture, then none")
        XCTAssertEqual(backlog.plan(pictures("PP", from: timestamp), displayBacklogged: false), .init(keep: 2..<2, skipped: 2),
                       "Once a picture is left out, the next one shown is a keyframe")
        timestamp &+= 2 * 3000
        XCTAssertEqual(backlog.plan(pictures("PKP", from: timestamp), displayBacklogged: false),
                       .init(keep: 1..<3, flushFirst: true, skipped: 1), "Stale queued pictures go before the keyframe")
        timestamp &+= 3 * 3000
        XCTAssertEqual(backlog.plan(pictures("PP", from: timestamp), displayBacklogged: false), .init(keep: 0..<2))
    }

    func testAKeyframeWhileTheDisplayHoldsABacklogFlushesItFirst() {
        var backlog = StudioCameraBacklog()
        XCTAssertEqual(backlog.plan(pictures("KP"), displayBacklogged: true), .init(keep: 0..<2, flushFirst: true))
        XCTAssertEqual(backlog.plan(pictures("PPKP", from: 6000), displayBacklogged: true),
                       .init(keep: 2..<4, flushFirst: true, skipped: 2))
        XCTAssertEqual(backlog.plan(pictures("PP", from: 18000), displayBacklogged: true), .init(keep: 0..<2),
                       "Within the bound pictures keep going in")
    }

    func testRandomStreamsNeverBreakTheDecodingChain() {
        struct Generator {
            var state: UInt64
            mutating func next(_ bound: Int) -> Int {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return Int((state >> 33) % UInt64(bound))
            }
        }
        for seed in 1...40 {
            var random = Generator(state: UInt64(seed)), backlog = StudioCameraBacklog()
            var stream: [Picture] = []
            // Starts near the 32-bit wrap so the bound is measured across it too.
            var time = UInt32.max - 400_000
            while stream.count < 3000 {
                let gop = 5 + random.next(85)
                for index in 0..<gop { stream.append(.init(keyframe: index == 0, timestamp: time)); time &+= 3000 }
            }
            var position = 0, lastKept: Int?, backlogged = false, runStart: UInt32?
            while position < stream.count {
                if random.next(8) == 0 { backlogged.toggle() }
                let batch = Array(stream[position..<min(stream.count, position + 1 + random.next(12))])
                let plan = backlog.plan(batch, displayBacklogged: backlogged)
                XCTAssertTrue(plan.keep.lowerBound >= 0 && plan.keep.upperBound <= batch.count)
                XCTAssertEqual(plan.skipped, batch.count - plan.keep.count)
                if let newest = batch.lastIndex(where: \.keyframe) {
                    XCTAssertEqual(plan.keep, newest..<batch.count, "seed \(seed): a keyframe always resumes the picture")
                }
                if plan.flushFirst { XCTAssertTrue(batch[plan.keep.lowerBound].keyframe, "seed \(seed): a flush is followed by a keyframe") }
                if !backlogged || plan.flushFirst { runStart = nil }
                for index in plan.keep {
                    let global = position + index
                    if !stream[global].keyframe {
                        XCTAssertEqual(lastKept, global - 1, "seed \(seed): picture \(global) shown without its reference")
                    }
                    if backlogged, !plan.flushFirst {
                        let start = runStart ?? stream[global].timestamp
                        runStart = start
                        XCTAssertLessThanOrEqual(StudioCameraBacklog.seconds(from: start, to: stream[global].timestamp),
                                                 StudioCameraBacklog.maximumBacklog + 1e-9, "seed \(seed)")
                    }
                    lastKept = global
                }
                position += batch.count
            }
        }
    }
}

/// Pictures reach the display without the main actor; the books follow in batches.
final class StudioCameraFrameSinkTests: XCTestCase {
    // The fixed SPS below describes a 176×144 picture. Bookkeeping must carry that exact size.
    private static let fixtureSize = CGSize(width: 176, height: 144)
    private static let sps = Data(base64Encoded: "Z0IACpZTBYmI")!
    private static let pps = Data(base64Encoded: "aMljiA==")!

    /// Picture `index`: its NAL unit is `index + 2` bytes, so its sample is `index + 6`.
    private static func nal(_ index: Int, keyframe: Bool) -> [UInt8] {
        [keyframe ? 0x65 : 0x41] + Array(repeating: UInt8(index & 0xFF), count: index + 1)
    }

    private func picture(_ index: Int, keyframe: Bool) throws -> StudioCameraFrameSink.Picture {
        var maker = StudioH264SampleMaker()
        let unit = StudioH264Assembler.AccessUnit(nalUnits: [Data(Self.nal(index, keyframe: keyframe))], isIDR: keyframe,
                                                  timestamp: UInt32(index * 3000))
        let sample = try XCTUnwrap(maker.sample(unit, sps: Self.sps, pps: Self.pps))
        return .init(sample: sample, timestamp: UInt32(index * 3000), keyframe: keyframe)
    }

    private static func interleaved(_ payload: [UInt8], sequence: UInt16, timestamp: UInt32, marker: Bool = true) -> Data {
        let packet: [UInt8] = [0x80, (marker ? 0x80 : 0) | 96, UInt8(sequence >> 8), UInt8(sequence & 0xFF),
                               UInt8(timestamp >> 24), UInt8((timestamp >> 16) & 0xFF), UInt8((timestamp >> 8) & 0xFF),
                               UInt8(timestamp & 0xFF), 0, 0, 0, 1] + payload
        return Data([0x24, 0, UInt8(packet.count >> 8), UInt8(packet.count & 0xFF)] + packet)
    }

    func testTheReaderFeedsTheDisplayWithoutTheMainActorAndTheBooksAreBatched() async throws {
        let display = LANCameraFakeDisplay(), steps = LANCameraSteps(), books = LANCameraDeliveries()
        let sink = StudioCameraFrameSink(display: display.target, delivered: { books.append($0); return true },
                                         schedule: steps.schedule, clock: { 0 })
        let pictures = try (0..<90).map { try picture($0, keyframe: $0 % 30 == 0) }
        let enqueued = await Task.detached { () -> Int in
            XCTAssertFalse(Thread.isMainThread)
            for picture in pictures { XCTAssertTrue(sink.submit([picture]).accepted) }
            return display.enqueuedCount
        }.value
        XCTAssertEqual(enqueued, 90, "Every picture reached the display before the main actor ran anything")
        XCTAssertEqual(steps.scheduled, 1, "One bookkeeping step pending, however many reads")
        XCTAssertEqual(books.all, [])
        await steps.runAll()
        XCTAssertEqual(books.all, [.init(pictures: 90, dimensions: Self.fixtureSize)])
    }

    func testBookkeepingWaitsTheMinimumIntervalUnlessItMattersNow() async throws {
        let display = LANCameraFakeDisplay(), steps = LANCameraSteps(), books = LANCameraDeliveries(), clock = LANCameraClock()
        let sink = StudioCameraFrameSink(display: display.target, delivered: { books.append($0); return true },
                                         schedule: steps.schedule, clock: { clock.now })
        let a = try picture(0, keyframe: true), b = try picture(1, keyframe: false)
        let c = try picture(2, keyframe: true), d = try picture(3, keyframe: false)
        await Task.detached { _ = sink.submit([a]) }.value
        XCTAssertEqual(steps.delays, [0], "A sink's first pictures are reported at once")
        await steps.runAll()
        clock.now = 0.02
        await Task.detached { _ = sink.submit([b]) }.value
        XCTAssertEqual(steps.delays.last ?? -1, StudioCameraFrameSink.minimumStepInterval - 0.02, accuracy: 1e-9)
        clock.now = 0.1
        await steps.runAll()
        clock.now = 0.12
        await Task.detached { sink.newSession(); _ = sink.submit([c]) }.value
        XCTAssertEqual(steps.delays.last, 0, "A new session's first picture ends a catch-up note at once")
        await steps.runAll()
        clock.now = 0.13; display.failed = true
        let refused = await Task.detached { sink.submit([d]) }.value
        XCTAssertFalse(refused.accepted)
        XCTAssertEqual(steps.delays.last, 0, "A renderer failure is reported at once")
        await steps.runAll()
        XCTAssertEqual(books.all, [.init(pictures: 1, dimensions: Self.fixtureSize), .init(pictures: 1, dimensions: Self.fixtureSize), .init(pictures: 1, dimensions: Self.fixtureSize), .init(failed: true)])
        XCTAssertEqual(display.enqueuedCount, 3, "Nothing goes into a failed renderer")
    }

    func testSettlingBooksPendingPicturesBeforeAStreamEvent() async throws {
        let display = LANCameraFakeDisplay(), steps = LANCameraSteps(), books = LANCameraDeliveries(), clock = LANCameraClock()
        let sink = StudioCameraFrameSink(display: display.target, delivered: { books.append($0); return true },
                                         schedule: steps.schedule, clock: { clock.now })
        let a = try picture(0, keyframe: true), b = try picture(1, keyframe: false)
        await Task.detached { _ = sink.submit([a]) }.value
        await steps.runAll()
        clock.now = 0.02
        await Task.detached { _ = sink.submit([b]) }.value
        XCTAssertEqual(books.all.count, 1, "The second picture's books wait for the interval")
        await sink.settle()
        XCTAssertEqual(books.all, [.init(pictures: 1, dimensions: Self.fixtureSize), .init(pictures: 1, dimensions: Self.fixtureSize)], "Booked before the event that follows")
        await steps.runAll()
        XCTAssertEqual(books.all.count, 2, "The delayed step finds nothing left")
    }

    func testAPlayerThatNoLongerWantsPicturesClosesTheSinkForTheReader() async throws {
        let display = LANCameraFakeDisplay(), steps = LANCameraSteps(), books = LANCameraDeliveries()
        let sink = StudioCameraFrameSink(display: display.target, delivered: { books.append($0); return false },
                                         schedule: steps.schedule, clock: { 0 })
        let a = try picture(0, keyframe: true), b = try picture(1, keyframe: false)
        let first = await Task.detached { sink.submit([a]) }.value
        XCTAssertTrue(first.accepted)
        XCTAssertTrue(sink.isOpen)
        await steps.runAll()
        XCTAssertFalse(sink.isOpen, "The next read sees it with a lock read, not a hop")
        let late = await Task.detached { sink.submit([b]) }.value
        XCTAssertEqual(late, .init(accepted: false))
        XCTAssertEqual(display.enqueuedCount, 1)
        XCTAssertEqual(steps.scheduled, 1, "A closed sink schedules nothing")
        sink.close()
        XCTAssertFalse(sink.isOpen)
    }

    func testABackloggedDisplayIsFlushedRightBeforeTheNextKeyframe() async throws {
        let display = LANCameraFakeDisplay(), steps = LANCameraSteps()
        let sink = StudioCameraFrameSink(display: display.target, delivered: { _ in true }, schedule: steps.schedule, clock: { 0 })
        let pictures = try (0..<100).map { try picture($0, keyframe: $0 == 0 || $0 == 90) }
        await Task.detached {
            _ = sink.submit([pictures[0]])
            display.backlogged = true
            for picture in pictures.dropFirst() { _ = sink.submit([picture]) }
        }.value
        let shown = display.enqueued
        // 0, then 2.5 s (76 pictures) from picture 1, nothing until the keyframe at 90, then 90...99.
        XCTAssertEqual(shown.map(\.size), Array(0...76).map { $0 + 6 } + Array(90...99).map { $0 + 6 })
        XCTAssertEqual(display.flushPositions, [77], "One flush, right before the keyframe")
        XCTAssertTrue(shown[77].keyframe)
    }

    func testSyntheticNALUnitsReachTheDisplayFromTheNewestKeyframeWithoutTheMainActor() async throws {
        let display = LANCameraFakeDisplay(), steps = LANCameraSteps()
        let sink = StudioCameraFrameSink(display: display.target, delivered: { _ in true }, schedule: steps.schedule, clock: { 0 })
        // Ten pictures with keyframes at 0, 4 and 7; picture 7 is three FU-A fragments split across reads.
        let keyframes: Set<Int> = [0, 4, 7]
        var sequence: UInt16 = 0
        func single(_ index: Int) -> Data {
            defer { sequence &+= 1 }
            return Self.interleaved(Self.nal(index, keyframe: keyframes.contains(index)), sequence: sequence, timestamp: UInt32(index * 3000))
        }
        func fragment(_ part: Int) -> Data {
            defer { sequence &+= 1 }
            let body = Array(repeating: UInt8(7), count: 8), slices = [0..<3, 3..<6, 6..<8]
            let header: UInt8 = part == 0 ? 0x85 : part == 2 ? 0x45 : 0x05
            return Self.interleaved([0x7C, header] + Array(body[slices[part]]), sequence: sequence, timestamp: 7 * 3000, marker: part == 2)
        }
        let reads = [single(0) + single(1),
                     single(2) + single(3) + single(4) + single(5),
                     single(6) + fragment(0),
                     fragment(1) + fragment(2) + single(8) + single(9)]
        let parameterSets = [Self.sps, Self.pps]
        let outcomes = try await Task.detached { () -> [StudioLANCameraStream.ChunkOutcome] in
            XCTAssertFalse(Thread.isMainThread)
            var decoder = StudioLANCameraFrameDecoder(parameterSets: parameterSets, payloadType: 96)
            var cap = StudioCameraLatencyCap(), pace = StudioCameraPaceMeter(now: 0)
            cap.newSession()
            var outcomes: [StudioLANCameraStream.ChunkOutcome] = []
            for (index, read) in reads.enumerated() {
                outcomes.append(try StudioLANCameraStream.handle(read, decoder: &decoder, cap: &cap, sink: sink, pace: &pace,
                                                                 now: Double(index) * 0.1))
            }
            return outcomes
        }.value
        XCTAssertEqual(outcomes, Array(repeating: .keepReading, count: 4))
        let shown = display.enqueued
        XCTAssertEqual(shown.map(\.size), [0, 1, 4, 5, 6, 7, 8, 9].map { $0 + 6 },
                       "Pictures 2 and 3 only led up to keyframe 4 in the same read")
        XCTAssertEqual(shown.map(\.keyframe), [true, false, true, false, false, true, false, false])
        XCTAssertEqual(display.flushes, 0, "Nothing stale was queued")
        XCTAssertEqual(steps.scheduled, 1, "Four reads, one pending main-actor step")
    }

    func testAReadThatFallsTooFarBehindIsNotShown() async throws {
        let display = LANCameraFakeDisplay(), steps = LANCameraSteps()
        let sink = StudioCameraFrameSink(display: display.target, delivered: { _ in true }, schedule: steps.schedule, clock: { 0 })
        // One picture per read, every half second of wall time for 1/30 s of video.
        let reads = (0..<20).map { Self.interleaved(Self.nal($0, keyframe: $0 == 0), sequence: UInt16($0), timestamp: UInt32($0 * 3000)) }
        let parameterSets = [Self.sps, Self.pps]
        let outcomes = try await Task.detached { () -> [StudioLANCameraStream.ChunkOutcome] in
            var decoder = StudioLANCameraFrameDecoder(parameterSets: parameterSets, payloadType: 96)
            var cap = StudioCameraLatencyCap(), pace = StudioCameraPaceMeter(now: 0)
            cap.newSession()
            var outcomes: [StudioLANCameraStream.ChunkOutcome] = []
            for (index, read) in reads.enumerated() {
                let outcome = try StudioLANCameraStream.handle(read, decoder: &decoder, cap: &cap, sink: sink, pace: &pace,
                                                               now: Double(index) * 0.5)
                outcomes.append(outcome)
                if outcome != .keepReading { break }
            }
            return outcomes
        }.value
        XCTAssertEqual(outcomes.last, .fellBehind)
        XCTAssertEqual(display.enqueuedCount, outcomes.count - 1, "The late read is not shown; the last picture stays up")
    }

    func testPicturesLeftOutUntilAKeyframeAreStillBooked() async throws {
        let display = LANCameraFakeDisplay(), steps = LANCameraSteps(), books = LANCameraDeliveries()
        let sink = StudioCameraFrameSink(display: display.target, delivered: { books.append($0); return true },
                                         schedule: steps.schedule, clock: { 0 })
        let pictures = try (0..<90).map { try picture($0, keyframe: $0 == 0) }
        await Task.detached {
            _ = sink.submit([pictures[0]])
            display.backlogged = true
            _ = sink.submit(Array(pictures[1...80]))
        }.value
        await steps.runAll()
        // 0, then 2.5 s (76 pictures) from picture 1; 77...80 wait for the next keyframe.
        XCTAssertEqual(books.all, [.init(pictures: 77, skipped: 4, dimensions: Self.fixtureSize)])
        let waiting = await Task.detached { sink.submit(Array(pictures[81...89])) }.value
        XCTAssertEqual(waiting, .init(accepted: true, skipped: 9))
        XCTAssertEqual(steps.scheduled, 2, "A read left out whole is still booked: the camera is sending")
        await steps.runAll()
        XCTAssertEqual(books.all.last, .init(skipped: 9))
        XCTAssertEqual(display.enqueuedCount, 77)
    }

    func testAFailedRendererEndsTheReadAsADisplayFailureWhileAStepIsPending() async throws {
        let display = LANCameraFakeDisplay(), steps = LANCameraSteps(), books = LANCameraDeliveries()
        let sink = StudioCameraFrameSink(display: display.target, delivered: { books.append($0); return true },
                                         schedule: steps.schedule, clock: { 0 })
        let reads = (0..<2).map { Self.interleaved(Self.nal($0, keyframe: $0 == 0), sequence: UInt16($0), timestamp: UInt32($0 * 3000)) }
        let parameterSets = [Self.sps, Self.pps]
        let outcomes = try await Task.detached { () -> [StudioLANCameraStream.ChunkOutcome] in
            var decoder = StudioLANCameraFrameDecoder(parameterSets: parameterSets, payloadType: 96)
            var cap = StudioCameraLatencyCap(), pace = StudioCameraPaceMeter(now: 0)
            cap.newSession()
            let first = try StudioLANCameraStream.handle(reads[0], decoder: &decoder, cap: &cap, sink: sink, pace: &pace, now: 0)
            display.failed = true
            let second = try StudioLANCameraStream.handle(reads[1], decoder: &decoder, cap: &cap, sink: sink, pace: &pace, now: 0.033)
            return [first, second]
        }.value
        // The player may finish this session before its batched step reports
        // the failure; the session's own end must carry the reason.
        XCTAssertEqual(outcomes, [.keepReading, .displayFailed])
        XCTAssertEqual(steps.scheduled, 1, "The step that will report it is still pending")
        XCTAssertEqual(books.all, [])
        XCTAssertEqual(display.enqueuedCount, 1, "Nothing goes into a failed renderer")
        XCTAssertEqual(StudioLANCameraFailureText.display, "The camera picture couldn't be displayed.")
    }
}

/// Main-actor steps the tests run when they choose.
final class LANCameraSteps: @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [@Sendable () -> Void] = []
    private var allDelays: [TimeInterval] = []

    var scheduled: Int { lock.withLock { allDelays.count } }
    var delays: [TimeInterval] { lock.withLock { allDelays } }
    var schedule: StudioCameraFrameSink.Scheduler {
        { [self] delay, step in lock.withLock { queued.append(step); allDelays.append(delay) } }
    }
    @MainActor func runAll() {
        let pending = lock.withLock { defer { queued.removeAll() }; return queued }
        for step in pending { step() }
    }
}

final class LANCameraDeliveries: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [StudioCameraFrameSink.Delivery] = []
    var all: [StudioCameraFrameSink.Delivery] { lock.withLock { items } }
    func append(_ delivery: StudioCameraFrameSink.Delivery) { lock.withLock { items.append(delivery) } }
}

final class LANCameraClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 0
    var now: TimeInterval {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
