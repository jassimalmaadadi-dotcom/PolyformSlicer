import CryptoKit
import Foundation
import os
import XCTest
@testable import Studio

@MainActor final class StudioCompanionReleaseGateTests: XCTestCase {
    private let signingKey = P256.Signing.PrivateKey()
    private let timestamp = 1_800_000_000
    private let base = "https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/"
    private let tag = "v1.1.4-companion.12476"
    private let mac = "Polyform-Slicer-Companion-macOS-arm64-build31.zip"
    private let setup = "Polyform-Slicer-Companion-Windows-x64-Setup.exe"

    private struct Reply: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data

        init(_ body: Data = Data(), status: Int = 200, headers: [String: String] = [:]) {
            self.status = status
            self.headers = headers
            self.body = body
        }

        static func page(_ html: String) -> Self { Reply(Data(html.utf8), headers: ["Content-Type": "text/html; charset=utf-8"]) }
        static func link(_ url: String) -> Self { page("<a class=\"download\" href=\"\(url)\">Download</a>") }
        static func redirect(_ url: String) -> Self { Reply(status: 302, headers: ["Location": url]) }
        static func asset(_ size: Int) -> Self {
            Reply(headers: ["Content-Type": "application/octet-stream", "Content-Length": String(size)])
        }
    }

    private actor Server {
        nonisolated let time: OSAllocatedUnfairLock<Date>
        private var replies: [Reply]
        private(set) var requests: [URLRequest] = []

        init(_ replies: [Reply], timestamp: Int) {
            self.replies = replies
            time = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: TimeInterval(timestamp)))
        }

        nonisolated func advance(_ seconds: TimeInterval) { time.withLock { $0.addTimeInterval(seconds) } }

        func respond(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
            requests.append(request)
            guard !replies.isEmpty, let url = request.url else { throw URLError(.notConnectedToInternet) }
            let reply = replies.removeFirst()
            guard reply.status != 0 else { throw URLError(.timedOut) }
            return (HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!, reply.body)
        }
    }

    private func fixture(_ replies: [Reply], pin: Data? = nil) -> (StudioCompanionReleaseGate, Server) {
        let server = Server(replies, timestamp: timestamp)
        let gate = StudioCompanionReleaseGate(pin: pin ?? signingKey.publicKey.x963Representation,
            now: { server.time.withLock { $0 } }, fetch: { request, _ in try await server.respond(request) })
        return (gate, server)
    }

    private func signed(_ changes: [String: Any] = [:], duplicate: Bool = false) throws -> Data {
        var fields: [String: Any] = ["schema": "polyform-slicer-companion-update-v1", "channel": "stable",
            "platform": "macos-arm64", "build": "31", "tag": tag, "issued": timestamp, "expires": timestamp + 86400,
            "size": 1024, "sha256": String(repeating: "a", count: 64)]
        fields.merge(changes) { _, new in new }
        var body = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
        if duplicate { body = Data(body.dropLast()) + Data(#","build":"31"}"#.utf8) }
        let signature = try signingKey.signature(for: body).derRepresentation
        return try JSONSerialization.data(withJSONObject: ["manifest": body.base64EncodedString(),
            "signature": signature.base64EncodedString()], options: .sortedKeys)
    }

    private func expect(_ gate: StudioCompanionReleaseGate, _ value: Bool, _ platform: StudioCompanionUpgradePlatform = .mac,
                        file: StaticString = #filePath, line: UInt = #line) async {
        let actual = await gate.isAvailable(for: platform)
        XCTAssertEqual(actual, value, file: file, line: line)
    }

    func testPublicIndexAndExactInstallersAcrossBothPlatforms() async throws {
        let assetHost = "https://release-assets.githubusercontent.com/github-production-release-asset/1/example?token=synthetic"
        let macURL = base + tag + "/" + mac
        let windowsURL = base + tag + "/" + setup
        let windows = try signed(["build": "124.76", "platform": "windows-x64"])
        let (gate, server) = fixture([.redirect(assetHost), Reply(try signed()), .link(macURL), .redirect(assetHost), .asset(1024),
                                      Reply(windows), .page("<a href='\(windowsURL)' rel='noopener'>Setup</a>"), .asset(2048)])
        await expect(gate, true)
        await expect(gate, true, .windows)
        let requests = await server.requests
        XCTAssertEqual(requests.map { $0.url?.absoluteString }, [base + "companion-updates-v1/macos-arm64.json", assetHost,
            "https://polyform.qa/slicer", macURL, assetHost, base + "companion-updates-v1/windows-x64.json",
            "https://polyform.qa/slicer", windowsURL])
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "GET", "HEAD", "HEAD", "GET", "GET", "HEAD"])
        for request in requests {
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "PolyformSlicer")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Language"), "*")
            for name in ["Authorization", "Cookie", "Referer"] { XCTAssertNil(request.value(forHTTPHeaderField: name)) }
        }
    }

    func testWindowsBuildsAreNumericAndSetupIsIndependentOfUpdateZIP() async throws {
        for (build, suffix, accepted) in [("124.75", "12475", false), ("124.076", "124076", false),
                                           ("124.76", "12477", false), ("124.100", "124100", true), ("125.0", "1250", true)] {
            let release = "v1.1.5-companion." + suffix
            let data = try signed(["platform": "windows-x64", "tag": release, "build": build])
            let (gate, server) = fixture([Reply(data), .link(base + release + "/" + setup), .asset(5000)])
            await expect(gate, accepted, .windows)
            let requests = await server.requests
            XCTAssertEqual(requests.count, accepted ? 3 : 1, build)
        }
        let data = try signed(["platform": "windows-x64", "build": "124.76"])
        let (gate, server) = fixture([Reply(data), .link(base + tag + "/Polyform-Slicer-Companion-Windows-x64-Update.zip"), .asset(1024)])
        await expect(gate, false, .windows)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 2)
    }

    func testRejectInvalidSignedFieldsBeforeLookingUpDownloads() async throws {
        let changes: [[String: Any]] = [["schema": "wrong"], ["channel": "beta"], ["platform": "windows-x64"],
            ["build": "30"], ["build": "031"], ["build": "31\n"], ["build": 31], ["tag": tag + "/extra"],
            ["issued": timestamp + 301], ["expires": timestamp], ["expires": timestamp + 30 * 86400 + 1],
            ["issued": timestamp + 20, "expires": timestamp + 10], ["size": true], ["size": 4.5],
            ["size": 536_870_913], ["sha256": String(repeating: "A", count: 64)], ["anotherField": "untrusted"]]
        for change in changes {
            let (gate, server) = fixture([Reply(try signed(change))])
            await expect(gate, false)
            let requests = await server.requests
            XCTAssertEqual(requests.count, 1, "\(change)")
        }
    }

    func testBadPinSignatureDuplicateFieldsAndOversizedResponsesFailClosed() async throws {
        let valid = try signed()
        let wrongPin = P256.Signing.PrivateKey().publicKey.x963Representation
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: String])
        let other = try XCTUnwrap(JSONSerialization.jsonObject(with: signed(["build": "32"])) as? [String: String])
        envelope["signature"] = other["signature"]
        let tampered = try JSONSerialization.data(withJSONObject: envelope)
        let duplicate = Data(valid.dropLast()) + Data(#","manifest":""}"#.utf8)
        let cases: [(Data, Data?)] = [(valid, wrongPin), (valid, Data()), (tampered, nil), (try signed(duplicate: true), nil),
                                      (duplicate, nil), (valid + Data(repeating: 32, count: 16 * 1024), nil)]
        for (data, key) in cases {
            let (gate, server) = fixture([Reply(data)], pin: key)
            await expect(gate, false)
            let requests = await server.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testStaleOrInactivePageLinksAndMissingInstallerStaySilent() async throws {
        let url = base + tag + "/" + mac
        let anchor = "<a href=\"\(url)\">Get</a>"
        let index = Reply(try signed())
        for html in [url, "<!-- \(anchor) -->", "<script>\(anchor)</script>", "<a data-href=\"\(url)\">",
                     anchor.replacingOccurrences(of: tag, with: "v1.1.3-companion.12474"),
                     anchor.replacingOccurrences(of: "github.com", with: "github.com.invalid"),
                     anchor.replacingOccurrences(of: mac, with: mac + "?redirect=1")] {
            let (gate, server) = fixture([index, .page(html), .asset(1024)])
            await expect(gate, false)
            let requests = await server.requests
            XCTAssertEqual(requests.count, 2)
        }
        for asset in [Reply(status: 404), Reply(status: 0), .asset(0), .asset(1023), .page("unavailable"),
                      .redirect("https://unauthorized.invalid/asset")] {
            let (gate, _) = fixture([index, .link(url), asset])
            await expect(gate, false)
        }
    }

    func testRedirectPolicyAndResponseBounds() async throws {
        let target = "https://objects.githubusercontent.com/asset"
        for path in ["http://objects.githubusercontent.com/asset", "https://objects.githubusercontent.com.invalid/a",
                     "https://user@objects.githubusercontent.com/a", "https://github.com/elsewhere",
                     target + "#unexpected", target + String(repeating: "x", count: 8192)] {
            let (gate, server) = fixture([.redirect(path)])
            await expect(gate, false)
            let requests = await server.requests
            XCTAssertEqual(requests.count, 1)
        }
        let index = Reply(try signed())
        for replies in [[.redirect(target), .redirect(target), .redirect(target)], [index, .redirect(target)],
                        [index, .page(String(repeating: "a", count: 512 * 1024 + 1))],
                        [Reply(try signed(), headers: ["Content-Length": "2"])]] {
            let (gate, server) = fixture(replies)
            await expect(gate, false)
            let requests = await server.requests
            XCTAssertEqual(requests.count, replies.count)
        }
    }

    func testCoalescingFailureRetryAndExpiry() async throws {
        let index = Reply(try signed(["expires": timestamp + 930]))
        let (gate, server) = fixture([Reply(status: 404), index, .link(base + tag + "/" + mac), .asset(1024), index])
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<20 { group.addTask { await gate.isAvailable(for: .mac) } }
            for await result in group { XCTAssertFalse(result) }
        }
        server.advance(899)
        await expect(gate, false)
        let throttled = await server.requests
        XCTAssertEqual(throttled.count, 1)
        server.advance(1)
        await expect(gate, true)
        server.advance(9)
        await expect(gate, false)
        server.advance(21)
        await expect(gate, false)
        let refreshed = await server.requests
        XCTAssertEqual(refreshed.count, 5)
    }

    func testNewPresentationRequiresFreshLinkAfterSuccess() async throws {
        let index = Reply(try signed())
        let (gate, server) = fixture([index, .link(base + tag + "/" + mac), .asset(1024),
                                      index, .page("<p>Download withdrawn</p>")])
        await expect(gate, true)
        await expect(gate, false)
        server.advance(10)
        await expect(gate, false)
        let requests = await server.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "HEAD", "GET", "GET"])
    }

    func testCancelledCallerCannotLeaveAReusablePositiveResult() async throws {
        let index = Reply(try signed())
        let server = Server([index, .link(base + tag + "/" + mac), .asset(1024), index,
                             .page("<p>Download withdrawn</p>")], timestamp: timestamp)
        let caller = OSAllocatedUnfairLock<Task<Bool, Never>?>(initialState: nil)
        let gate = StudioCompanionReleaseGate(pin: signingKey.publicKey.x963Representation,
            now: { server.time.withLock { $0 } }, fetch: { request, _ in
                let response = try await server.respond(request)
                // Simulate a transport that returns success despite cancellation.
                if request.httpMethod == "HEAD" { caller.withLock { $0?.cancel() } }
                return response
            })
        let attempt = Task { await gate.isAvailable(for: .mac) }
        caller.withLock { $0 = attempt }
        let interrupted = await attempt.value
        XCTAssertFalse(interrupted)
        await expect(gate, false)
        server.advance(10)
        await expect(gate, false)
        let requests = await server.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "HEAD", "GET", "GET"])
    }

    func testInterruptedCheckStillPreventsRollbackAndAcceptsRenewal() async throws {
        let build32 = base + tag + "/" + mac.replacingOccurrences(of: "31", with: "32")
        let (gate, server) = fixture([Reply(try signed(["build": "32", "expires": timestamp + 30])), Reply(status: 0),
            Reply(try signed()), Reply(try signed(["build": "32", "sha256": String(repeating: "f", count: 64)])),
            Reply(try signed(["build": "32", "issued": timestamp - 1])), Reply(try signed(["build": "32", "issued": timestamp + 3600])),
            .link(build32), .asset(1024)])
        for _ in 0..<4 {
            await expect(gate, false)
            server.advance(900)
        }
        await expect(gate, true)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 8)
    }
}
