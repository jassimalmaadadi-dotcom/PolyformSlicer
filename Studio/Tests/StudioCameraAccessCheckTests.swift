import XCTest
@testable import Studio

/// The one supervised camera check (lan-camera.md §7 C1): address rules, the
/// bounded response parser, the one Digest answer, and words without secrets.
final class StudioCameraAccessCheckTests: XCTestCase {
    private let url = "rtsps://192.168.1.20/streaming/live/1"

    func testOnlyThePrintersOwnRTSPSAddressIsUsed() {
        XCTAssertTrue(StudioCameraAccessCheck.valid(url, host: "192.168.1.20"))
        XCTAssertTrue(StudioCameraAccessCheck.valid("rtsps://192.168.1.20:322/streaming/live/1", host: "192.168.1.20"))
        XCTAssertFalse(StudioCameraAccessCheck.valid("rtsp://192.168.1.20/streaming/live/1", host: "192.168.1.20"), "Plain RTSP would send the code in the clear")
        XCTAssertFalse(StudioCameraAccessCheck.valid(url, host: "192.168.1.21"), "Another host")
        XCTAssertFalse(StudioCameraAccessCheck.valid("rtsps://bblp:x@192.168.1.20/streaming/live/1", host: "192.168.1.20"), "User info")
        XCTAssertFalse(StudioCameraAccessCheck.valid("rtsps://192.168.1.20:8554/streaming/live/1", host: "192.168.1.20"), "Other port")
        XCTAssertFalse(StudioCameraAccessCheck.valid("disable", host: "192.168.1.20"))
        var snapshot = StudioPrinterSnapshot()
        snapshot.reportTree = ["ipcam": PrinterJSON(["rtsp_url": url])]
        XCTAssertEqual(StudioCameraAccessCheck.cameraURL(snapshot, host: "192.168.1.20"), url)
        XCTAssertNil(StudioCameraAccessCheck.cameraURL(StudioPrinterSnapshot(), host: "192.168.1.20"))
    }

    func testTheParserReadsOneBoundedResponse() throws {
        let challenge = "RTSP/1.0 401 Unauthorized\r\nCSeq: 1\r\nWWW-Authenticate: Digest realm=\"Bambu\", nonce=\"abc123\", qop=\"auth\"\r\n\r\n"
        XCTAssertNil(try StudioRTSPParser.parse(Data(challenge.utf8.dropLast(2)), expectedCSeq: 1), "Incomplete")
        let response = try XCTUnwrap(StudioRTSPParser.parse(Data(challenge.utf8), expectedCSeq: 1))
        XCTAssertEqual(response.status, 401)
        XCTAssertEqual(response.headers["www-authenticate"]?.count, 1)
        XCTAssertThrowsError(try StudioRTSPParser.parse(Data(challenge.utf8), expectedCSeq: 2), "Wrong CSeq")
        let sdp = "v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\n"
        let ok = "RTSP/1.0 200 OK\r\nCSeq: 2\r\nContent-Type: application/sdp\r\nContent-Length: \(sdp.utf8.count)\r\n\r\n" + sdp
        let described = try XCTUnwrap(StudioRTSPParser.parse(Data(ok.utf8), expectedCSeq: 2))
        XCTAssertEqual(try StudioRTSPParser.codecs(described), ["H264"])
    }

    func testExchangePreservesFragmentedInterleavedPreludeAndResponseTail() throws {
        // The first packet contains a fake header delimiter and RTSP text: it
        // must remain media, never become a candidate response.
        let payload = Data([0x0d, 0x0a, 0x0d, 0x0a]) + Data("RTSP/1.0".utf8)
        func frame(_ channel: UInt8, _ data: Data) -> Data {
            Data([0x24, channel, UInt8(data.count >> 8), UInt8(data.count & 255)]) + data
        }
        let prelude = frame(1, payload) + frame(0, Data([0x80, 0x60, 1, 2]))
        let tail = frame(0, Data([3, 4, 5])) + frame(1, Data([6, 7]))
        let response = Data("RTSP/1.0 200 OK\r\nCSeq:\t5\r\nSession: abc\t;timeout=60\r\n\r\n".utf8)
        // Fragment every part of the prelude, header and tail, including the
        // byte boundary at which the response is completed.
        var accumulator = StudioRTSPExchangeAccumulator(expectedCSeq: 5)
        var result: (StudioRTSPResponse, Data)?
        for byte in (prelude + response).dropLast() {
            XCTAssertNil(try accumulator.append(Data([byte])))
        }
        result = try accumulator.append(Data([response.last!]) + tail)
        let parsed = try XCTUnwrap(result)
        XCTAssertEqual(parsed.0.status, 200)
        XCTAssertEqual(parsed.0.headers["session"]?.first, "abc\t;timeout=60")
        XCTAssertEqual(parsed.1, prelude + tail)
    }

    func testExchangeRejectsMalformedOrOversizedInputAndWrongSequence() throws {
        func rejected(_ bytes: Data, sequence: Int = 5) {
            var accumulator = StudioRTSPExchangeAccumulator(expectedCSeq: sequence)
            XCTAssertThrowsError(try accumulator.append(bytes))
        }
        rejected(Data("garbage RTSP/1.0 200 OK\r\nCSeq: 5\r\n\r\n".utf8))
        rejected(Data("RTSP/1.0 200 OK\r\nCSeq: 4\r\n\r\n".utf8))
        rejected(Data("RTSP/1.0 200 OK\r\nCSeq: 5\r\nCSeq: 5\r\n\r\n".utf8))
        rejected(Data("RTSP/1.0 200 OK\r\nCSeq: 5\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n".utf8))
        rejected(Data("RTSP/1.0 200 OK\r\nCSeq: 5\r\nBad\tName: x\r\n\r\n".utf8))
        rejected(Data("RTSP/1.0\t200 OK\r\nCSeq: 5\r\n\r\n".utf8))
        rejected(Data("RTSP/1.0 200 OK\r\nCSeq: 5\r\nValue: a\u{0001}b\r\n\r\n".utf8))
        rejected(Data(repeating: 0x24, count: StudioRTSPExchangeAccumulator.maximumMediaBytes + StudioRTSPParser.maximumHeaderBytes + StudioRTSPParser.maximumBodyBytes + 1))
        var mediaLimit = StudioRTSPExchangeAccumulator(expectedCSeq: 5)
        let fullFrame = Data([0x24, 0, 0xff, 0xff]) + Data(repeating: 0, count: 65_535)
        for _ in 0..<63 { XCTAssertNil(try mediaLimit.append(fullFrame)) }
        XCTAssertThrowsError(try mediaLimit.append(fullFrame))
    }

    func testParserAllowsHorizontalTabSpacingWithoutAcceptingOtherControls() throws {
        let reply = Data("RTSP/1.0 200 OK\r\nCSeq:\t5\r\nSession:\tabc\t\r\nRTP-Info:\turl=rtsps://fixture.invalid/live\r\n\r\n".utf8)
        let parsed = try XCTUnwrap(StudioRTSPParser.parse(reply, expectedCSeq: 5))
        XCTAssertEqual(parsed.status, 200)
        XCTAssertEqual(parsed.headers["session"], ["abc"])
        let invalid = Data("RTSP/1.0 200 OK\r\nCSeq: 5\r\nServer: a\rb\r\n\r\n".utf8)
        XCTAssertThrowsError(try StudioRTSPParser.parse(invalid, expectedCSeq: 5))
    }

    func testOneDigestAnswerAndNeverADowngrade() throws {
        let answer = try StudioRTSPAuthentication.respond(to: ["Digest realm=\"Bambu\", nonce=\"abc123\", qop=\"auth\""],
                                                          password: "12345678", uri: url, cnonce: "0a4f113b")
        XCTAssertEqual(answer.scheme, "Digest")
        XCTAssertEqual(answer.algorithm, "MD5")
        XCTAssertEqual(answer.qop, "auth")
        XCTAssertTrue(answer.header.contains("response=\"5a626ba1a85e0f814bf83f89fad38e44\""), answer.header)
        let legacy = try StudioRTSPAuthentication.respond(to: ["Digest realm=\"Bambu\", nonce=\"abc123\""], password: "12345678", uri: url)
        XCTAssertTrue(legacy.header.contains("response=\"9ca97e336a85cef8d6b51dd611b971fd\""), legacy.header)
        XCTAssertFalse(legacy.header.contains("cnonce"), "No cnonce without qop")
        let both = try StudioRTSPAuthentication.respond(to: ["Basic realm=\"Bambu\"", "Digest realm=\"Bambu\", nonce=\"n\""],
                                                        password: "12345678", uri: url)
        XCTAssertEqual(both.scheme, "Digest", "Digest is never downgraded to Basic")
        XCTAssertThrowsError(try StudioRTSPAuthentication.respond(to: ["Digest realm=\"Bambu\", nonce=\"n\", algorithm=MD5-sess"],
                                                                  password: "12345678", uri: url), "-sess without qop is refused")
    }

    func testTheResultNeverCarriesSecrets() {
        var result = StudioCameraAccessResult(outcome: .refused, statuses: [401, 401], scheme: "Digest", algorithm: "MD5", qop: "auth")
        XCTAssertEqual(result.report, "statuses 401,401; scheme Digest; algorithm MD5; qop auth")
        XCTAssertTrue(result.message.contains("401 then 401"))
        result = StudioCameraAccessResult(outcome: .accepted, statuses: [401, 200], scheme: "Digest", codecs: ["H264"])
        XCTAssertTrue(result.message.contains("H264"))
        XCTAssertFalse(result.report.contains("192.168"))
    }

    private let challenge = "Digest realm=\"private-realm\", nonce=\"private-nonce\", qop=\"auth\""
    private func response(_ status: Int, challenge: String? = nil) -> StudioRTSPResponse {
        .init(status: status, headers: challenge.map { ["www-authenticate": [$0]] } ?? [:],
              body: status == 200 ? Data("v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\n".utf8) : Data())
    }

    private final class FakeSession: StudioCameraCheckSession, @unchecked Sendable {
        var replies: [Result<StudioRTSPResponse, Error>]
        var openingFailure: Error?
        private(set) var opens = 0
        private(set) var closes = 0
        private(set) var requests: [(Data, Int)] = []
        init(_ responses: [StudioRTSPResponse]) { replies = responses.map { .success($0) } }
        func open() async throws {
            opens += 1
            if let openingFailure { throw openingFailure }
        }
        func close() { closes += 1 }
        func exchange(_ request: Data, cseq: Int) async throws -> StudioRTSPResponse {
            requests.append((request, cseq))
            guard !replies.isEmpty else { throw StudioCameraAccessCheck.Failure.response }
            return try replies.removeFirst().get()
        }
        var texts: [String] { requests.map { String(decoding: $0.0, as: UTF8.self) } }
    }

    private func check(_ session: FakeSession, alternate: Bool = false, endpoint: String? = nil) async -> StudioCameraAccessResult {
        await StudioCameraAccessCheck.run(host: "192.168.1.20", serial: "synthetic-printer", accessCode: "private-code",
                                          url: endpoint ?? url, allowAlternatePath: alternate, session: session)
    }

    func testDefaultCheckAnswersOnceThenStopsOnRefusal() async {
        let session = FakeSession([response(401, challenge: challenge), response(401, challenge: challenge), response(200)])
        let result = await check(session)
        XCTAssertEqual(result.outcome, .refused)
        XCTAssertEqual(result.statuses, [401, 401])
        XCTAssertEqual(result.paths, [.reportedLive])
        XCTAssertEqual(session.requests.count, 2)
        XCTAssertEqual(session.opens, 1); XCTAssertEqual(session.closes, 1)
        XCTAssertFalse(session.texts[0].contains("Authorization:"))
        XCTAssertTrue(session.texts[1].contains("Authorization: Digest"))
        XCTAssertEqual(result.title, "Printer refused camera access")
        XCTAssertTrue(result.message.contains("does not establish"))
        XCTAssertFalse(result.message.contains("Another app is watching"))
        XCTAssertFalse(result.message.contains("Live view is off"))
        XCTAssertNil(result.acceptedEndpoint)
    }

    func testOpenAndAuthenticatedSuccessStopWithoutAlternateEvenWhenEnabled() async {
        for authenticated in [false, true] {
            let session = FakeSession(authenticated ? [response(401, challenge: challenge), response(200)] : [response(200)])
            let result = await check(session, alternate: true)
            XCTAssertEqual(result.outcome, authenticated ? .accepted : .open)
            XCTAssertEqual(session.requests.count, authenticated ? 2 : 1)
            XCTAssertEqual(result.codecs, ["H264"])
            XCTAssertEqual(result.title, "Camera access works")
            XCTAssertTrue(result.message.contains("No video was played"))
            XCTAssertEqual(result.acceptedEndpoint?.acceptedURL, url)
            XCTAssertTrue(result.acceptedEndpoint?.matches(host: "192.168.1.20", serial: "synthetic-printer", reportedURL: url) == true)
        }
    }

    func testAlternateWithUnchangedNonceCountsOnInsteadOfReplayingNonceCountOne() async throws {
        let session = FakeSession([response(401, challenge: challenge), response(401, challenge: challenge), response(200)])
        let result = await check(session, alternate: true)
        XCTAssertEqual(result.statuses, [401, 401, 200])
        func field(_ name: String, _ text: String) -> String? {
            text.components(separatedBy: ", ").first { $0.hasPrefix(name + "=") }
                .map { String($0.dropFirst(name.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\"\r\n")) }
        }
        let second = try XCTUnwrap(session.texts[1].components(separatedBy: "Authorization: ").last)
        let third = try XCTUnwrap(session.texts[2].components(separatedBy: "Authorization: ").last)
        XCTAssertEqual(field("nc", second), "00000001")
        XCTAssertEqual(field("nc", third), "00000002", "A strict server treats nc=1 again on the same nonce as a replay")
        XCTAssertEqual(field("cnonce", second), field("cnonce", third))
        XCTAssertFalse(third.contains("algorithm="), "No algorithm is echoed when the challenge named none")
    }

    func testStaleRefusalIsNotReportedAsAWrongCode() async {
        let stale = "Digest realm=\"private-realm\", nonce=\"fresh-private-nonce\", qop=\"auth\", stale=true"
        let session = FakeSession([response(401, challenge: challenge), response(401, challenge: stale)])
        let result = await check(session)
        XCTAssertEqual(result.outcome, .refused)
        XCTAssertTrue(result.staleChallenge)
        XCTAssertEqual(result.title, "Printer asked to sign in again")
        XCTAssertFalse(result.message.contains("refused the access code"))
        XCTAssertTrue(result.report.contains("stale true"))
        XCTAssertTrue(result.message.contains("access has not been confirmed"))
        XCTAssertFalse(result.message.contains("should get through"))
    }

    func testOptInAlternateIsExactlyOneAuthenticatedDescribeOnSameSession() async throws {
        let changed = "Digest realm=\"private-realm\", nonce=\"fresh-private-nonce\", qop=\"auth\", stale=true"
        let session = FakeSession([response(401, challenge: challenge), response(401, challenge: changed), response(200), response(200)])
        let result = await check(session, alternate: true)
        XCTAssertEqual(session.opens, 1); XCTAssertEqual(session.closes, 1)
        XCTAssertEqual(session.requests.map { $0.1 }, [1, 2, 3])
        XCTAssertEqual(result.statuses, [401, 401, 200])
        XCTAssertEqual(result.paths, [.reportedLive, .alternateLive])
        XCTAssertEqual(result.outcome, .accepted)
        let alternate = "rtsps://192.168.1.20/streaming/live/"
        XCTAssertTrue(session.texts[2].hasPrefix("DESCRIBE \(alternate) RTSP/1.0"))
        XCTAssertTrue(session.texts[2].contains("nonce=\"fresh-private-nonce\""))
        XCTAssertTrue(session.texts[2].contains("username=\"bblp\""))
        XCTAssertTrue(session.texts.allSatisfy { $0.contains("User-Agent: Studio/") && !$0.contains("BambuStudio") })
        let endpoint = try XCTUnwrap(result.acceptedEndpoint)
        XCTAssertEqual(endpoint.acceptedURL, alternate)
        XCTAssertEqual(try JSONDecoder().decode(StudioCameraAcceptedEndpoint.self, from: JSONEncoder().encode(endpoint)), endpoint)
        XCTAssertFalse(endpoint.matches(host: "192.168.1.21", serial: endpoint.serial, reportedURL: url))
        XCTAssertFalse(endpoint.matches(host: endpoint.host, serial: "other-printer", reportedURL: url))
        XCTAssertFalse(endpoint.matches(host: endpoint.host, serial: endpoint.serial, reportedURL: alternate))
        XCTAssertEqual(result.observations[1].challenges.first?.nonceChanged, true)
        XCTAssertEqual(result.observations[1].challenges.first?.stale, true)
        for secret in ["192.168.1.20", "private-code", "private-realm", "private-nonce", "fresh-private-nonce", "synthetic-printer"] {
            XCTAssertFalse(result.report.contains(secret)); XCTAssertFalse(result.message.contains(secret))
        }
    }

    func testAlternateRefusalAndClosedConnectionNeverRetryOrReopen() async {
        for closed in [false, true] {
            let session = FakeSession([response(401, challenge: challenge), response(403), response(401, challenge: challenge)])
            if closed { session.replies[2] = .failure(StudioCameraAccessCheck.Failure.connection) }
            let result = await check(session, alternate: true)
            XCTAssertEqual(session.requests.count, 3)
            XCTAssertEqual(session.opens, 1); XCTAssertEqual(session.closes, 1)
            XCTAssertNil(result.acceptedEndpoint)
            if !closed { XCTAssertEqual(result.outcome, .refused) }
            XCTAssertTrue(result.message.contains("No further attempt"))
        }
    }

    func testFallbackCannotChangeHostPortQueryOrArbitraryReportedPath() async {
        XCTAssertEqual(StudioCameraAccessCheck.alternateURL("rtsps://192.168.1.20:322/streaming/live/1", host: "192.168.1.20"),
                       "rtsps://192.168.1.20:322/streaming/live/")
        for endpoint in ["rtsps://192.168.1.20/streaming/live/", "rtsps://192.168.1.20/private-path", url + "?token=private-query"] {
            XCTAssertNil(StudioCameraAccessCheck.alternateURL(endpoint, host: "192.168.1.20"))
            let session = FakeSession([response(401, challenge: challenge), response(401)])
            let result = await check(session, alternate: true, endpoint: endpoint)
            XCTAssertEqual(session.requests.count, 2)
            XCTAssertFalse(result.report.contains("private-path")); XCTAssertFalse(result.report.contains("private-query"))
        }
        for endpoint in ["rtsps://192.168.1.21/streaming/live/1", "rtsps://192.168.1.20:8554/streaming/live/1", "rtsp://192.168.1.20/streaming/live/1"] {
            let session = FakeSession([])
            _ = await check(session, alternate: true, endpoint: endpoint)
            XCTAssertEqual(session.opens, 0); XCTAssertTrue(session.requests.isEmpty)
        }
    }

    func testGenericServerFailuresDoNotClaimBusyOrDisabledAndDoNotFallback() async {
        for status in [403, 404, 453, 486, 500, 503, 302] {
            let session = FakeSession([response(status)])
            let result = await check(session, alternate: true)
            XCTAssertEqual(session.requests.count, 1)
            XCTAssertNotEqual(result.outcome, .disabled)
            XCTAssertFalse(result.title.contains("watching"))
            XCTAssertNil(result.acceptedEndpoint)
        }
    }

    func testBusyMessageRequiresAnExplicitAllowlistedServerStatement() async throws {
        for reason in ["Camera stream already in use", "Another app is watching"] {
            let raw = "RTSP/1.0 503 \(reason)\r\nCSeq: 1\r\n\r\n"
            let response = try XCTUnwrap(StudioRTSPParser.parse(Data(raw.utf8), expectedCSeq: 1))
            let session = FakeSession([response])
            let result = await check(session, alternate: true)
            XCTAssertEqual(result.outcome, .busy)
            XCTAssertEqual(result.title, "Another app is watching")
            XCTAssertTrue(result.message.contains("explicitly reports"))
            XCTAssertEqual(session.requests.count, 1)
        }
        for status in [401, 403, 453, 503] {
            let raw = "RTSP/1.0 \(status) private-raw-reason\r\nCSeq: 1\r\n\r\n"
            let response = try XCTUnwrap(StudioRTSPParser.parse(Data(raw.utf8), expectedCSeq: 1))
            XCTAssertFalse(response.explicitStreamInUse)
            let result = await check(FakeSession([response]))
            XCTAssertNotEqual(result.outcome, .busy)
            XCTAssertFalse(result.report.contains("private-raw-reason"))
            XCTAssertFalse(result.message.contains("private-raw-reason"))
        }
    }

    func testMalformedOrUnsupportedLatestChallengeCannotTriggerMoreRequestsOrDowngrade() async {
        for latest in ["Digest realm=\"private-realm\", nonce=\"n\", algorithm=UNSUPPORTED",
                       "Digest realm=\"broken", "Basic realm=\"private-realm\""] {
            let session = FakeSession([response(401, challenge: challenge), response(401, challenge: latest), response(200)])
            let result = await check(session, alternate: true)
            XCTAssertEqual(session.requests.count, 2)
            XCTAssertNil(result.acceptedEndpoint)
            XCTAssertTrue(result.message.contains("No further sign-in answer"))
        }
    }

    func testMalformedFirstChallengeAndTrustFailureSendNoCredentials() async {
        let malformed = FakeSession([response(401, challenge: "Digest realm=\"broken")])
        let malformedResult = await check(malformed, alternate: true)
        XCTAssertEqual(malformed.requests.count, 1)
        XCTAssertFalse(malformed.texts[0].contains("Authorization:"))
        XCTAssertTrue(malformedResult.message.contains("doesn't support"))
        let trust = FakeSession([]); trust.openingFailure = StudioCameraAccessCheck.Failure.trust
        let result = await check(trust, alternate: true)
        XCTAssertTrue(trust.requests.isEmpty); XCTAssertEqual(trust.closes, 1)
        XCTAssertTrue(result.message.contains("could not be verified"))
    }

    func testExplicitDisabledEndpointMakesNoConnectionOrRequests() async {
        let session = FakeSession([])
        let result = await check(session, alternate: true, endpoint: "disable")
        XCTAssertEqual(result.outcome, .disabled)
        XCTAssertEqual(session.opens, 0)
        XCTAssertTrue(session.requests.isEmpty)
        XCTAssertTrue(result.paths.isEmpty)
    }

    func testOffMessageRequiresExplicitDisabledReport() {
        var snapshot = StudioPrinterSnapshot()
        XCTAssertFalse(StudioCameraAccessCheck.liveViewIsDisabled(snapshot))
        snapshot.reportTree = ["ipcam": PrinterJSON(["rtsp_url": "disable"])]
        XCTAssertTrue(StudioCameraAccessCheck.liveViewIsDisabled(snapshot))
        XCTAssertEqual(StudioCameraAccessResult(outcome: .disabled).title, "Live view is off on the printer")
        XCTAssertTrue(StudioCameraAccessResult(outcome: .disabled).message.contains("No connection was made"))
        snapshot.reportTree = ["ipcam": PrinterJSON(["rtsp_url": ""])]
        XCTAssertFalse(StudioCameraAccessCheck.liveViewIsDisabled(snapshot))
    }

    func testDiagnosticProjectionDoesNotRetainChallengeSecretsOrCompareAmbiguity() throws {
        var recorder = StudioRTSPChallengeDiagnostics()
        _ = recorder.observe(response(401, challenge: challenge))
        let same = recorder.observe(response(401, challenge: challenge))
        XCTAssertEqual(same.challenges.first?.nonceChanged, false)
        let multiple = StudioRTSPResponse(status: 401, headers: ["www-authenticate": [challenge, challenge]], body: Data())
        XCTAssertEqual(recorder.observe(multiple).headerSet, .multiple)
        XCTAssertNil(recorder.observe(response(401, challenge: challenge)).challenges.first?.nonceChanged)
        let malformed = recorder.observe(response(401, challenge: "Digest realm=\"private-realm\", nonce=\"n\", stale=private-secret"))
        XCTAssertEqual(malformed.challenges.first?.parseState, .malformed)
        let encoded = String(decoding: try JSONEncoder().encode(malformed), as: UTF8.self)
        XCTAssertFalse(encoded.contains("private"))
        XCTAssertEqual(recorder.observe(.init(status: 401, headers: ["www-authenticate": Array(repeating: challenge, count: 5)], body: Data())).headerSet, .overLimit)
        recorder.clearComparison()
        XCTAssertNil(recorder.observe(response(401, challenge: challenge)).challenges.first?.nonceChanged)
    }

    /// Models NWConnection's callback-based wait: task cancellation alone does
    /// not resume it. Closing the transport does, including close-before-wait.
    private final class SuspendedTransport: @unchecked Sendable {
        let lock = NSLock()
        var continuation: CheckedContinuation<Int, Error>?
        var closed = false
        let waiting = XCTestExpectation(description: "transport wait entered")
        func wait() async throws -> Int {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                let alreadyClosed = closed
                if !alreadyClosed { self.continuation = continuation }
                lock.unlock()
                waiting.fulfill()
                if alreadyClosed { continuation.resume(throwing: StudioCameraAccessCheck.Failure.connection) }
            }
        }
        func close() {
            lock.lock(); closed = true; let pending = continuation; continuation = nil; lock.unlock()
            pending?.resume(throwing: StudioCameraAccessCheck.Failure.connection)
        }
    }

    func testDeadlineClosesSuspendedTransportBeforeAwaitingTaskGroup() async {
        let transport = SuspendedTransport()
        let done = expectation(description: "deadline returned")
        let task = Task {
            defer { done.fulfill() }
            do {
                _ = try await StudioCameraCheckDeadline.run(seconds: 0.02, close: { transport.close() }) { try await transport.wait() }
                XCTFail("Must time out")
            } catch StudioCameraAccessCheck.Failure.timeout {} catch { XCTFail("Unexpected deadline error") }
        }
        await fulfillment(of: [done], timeout: 1)
        task.cancel()
        XCTAssertTrue(transport.closed)
    }

    func testCancellationClosesSuspendedTransportAndReturnsWithoutRetry() async {
        let transport = SuspendedTransport()
        let done = expectation(description: "cancel returned")
        let task = Task {
            defer { done.fulfill() }
            do {
                _ = try await StudioCameraCheckDeadline.run(seconds: 60, close: { transport.close() }) { try await transport.wait() }
                XCTFail("Must cancel")
            } catch is CancellationError {} catch { XCTFail("Unexpected cancellation error") }
        }
        await fulfillment(of: [transport.waiting], timeout: 1)
        task.cancel()
        await fulfillment(of: [done], timeout: 1)
        XCTAssertTrue(transport.closed)
    }

    func testCompletedDeadlineDoesNotCloseSuccessfulSession() async throws {
        let transport = SuspendedTransport()
        let value = try await StudioCameraCheckDeadline.run(seconds: 1, close: { transport.close() }) { 7 }
        XCTAssertEqual(value, 7)
        XCTAssertFalse(transport.closed)
    }

}
