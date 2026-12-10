import CryptoKit
import Foundation
import Network
import Security
import SwiftUI

/// Only this check's explicitly accepted endpoint may be handed to the player.
/// This is in-memory connection context, never part of the diagnostic report.
struct StudioCameraAcceptedEndpoint: Codable, Equatable, Sendable {
    let host: String
    let serial: String
    let reportedURL: String
    let acceptedURL: String

    func matches(host: String, serial: String, reportedURL: String) -> Bool {
        self.host == host && self.serial == serial && self.reportedURL == reportedURL &&
            StudioCameraAccessCheck.valid(acceptedURL, host: host) &&
            (acceptedURL == reportedURL || acceptedURL == StudioCameraAccessCheck.alternateURL(reportedURL, host: host))
    }
}

struct StudioCameraAccessResult: Equatable, Sendable {
    enum Outcome: Equatable, Sendable { case accepted, open, refused, busy, disabled, failed(String) }
    /// Only known, non-sensitive path names can appear in visible/copied output.
    enum Path: String, Equatable, Sendable {
        case reportedLive = "/streaming/live/1"
        case alternateLive = "/streaming/live/"
        case otherReported = "printer-reported path (redacted)"
        static func label(_ url: String) -> Self {
            guard let parts = URLComponents(string: url), parts.query == nil else { return .otherReported }
            switch parts.percentEncodedPath {
            case "/streaming/live/1": return .reportedLive
            case "/streaming/live/": return .alternateLive
            default: return .otherReported
            }
        }
    }
    var outcome: Outcome
    var statuses: [Int] = []
    var scheme: String?
    var algorithm: String?
    var qop: String?
    var codecs: [String] = []
    var paths: [Path] = []
    var observations: [StudioRTSPChallengeObservation] = []
    var acceptedEndpoint: StudioCameraAcceptedEndpoint?
    /// The refusal came with `stale=true`: by RFC 7616 the code was right and
    /// only the one-time nonce had expired, so it is not a wrong code.
    var staleChallenge = false

    var title: String {
        switch outcome {
        case .accepted, .open: return "Camera access works"
        case .refused: return staleChallenge ? "Printer asked to sign in again" : "Printer refused camera access"
        case .busy: return "Another app is watching"
        case .disabled: return "Live view is off on the printer"
        case .failed: return "Camera check didn't finish"
        }
    }

    var message: String {
        let format = codecs.isEmpty ? "" : " Video format: " + codecs.joined(separator: ", ") + "."
        let pathDetail = paths.isEmpty ? "" : " Paths tried: " + paths.map(\.rawValue).joined(separator: " → ") + "."
        let detail: String
        switch outcome {
        case .accepted:
            detail = "The printer accepted the access code for the camera." + format + " No video was played."
        case .open:
            detail = "The camera answered without asking for the access code." + format + " No video was played."
        case .refused where staleChallenge:
            detail = "The printer asked to sign in again with a new one-time code (stale), which usually means the access code itself was accepted (" +
                statuses.map(String.init).joined(separator: " then ") + "). Camera access has not been confirmed. No further attempt was made."
        case .refused:
            let refusal = statuses == [403] ? "The printer refused camera access before asking for the access code (" : "The printer refused the access code for the camera ("
            detail = refusal + statuses.map(String.init).joined(separator: " then ") +
                "). This does not establish whether the code, camera sign-in support, another viewer, or a printer setting caused it. No further attempt was made."
        case .busy:
            detail = "The camera explicitly reports that its stream is already in use. Close the other viewer before a new check. No video was played."
        case .disabled:
            detail = "The printer explicitly reports LAN live view as disabled. Turn it on at the printer before checking camera access. No connection was made."
        case .failed(let reason): detail = reason
        }
        return detail + pathDetail
    }

    /// Allowlisted facts only: never an address, serial, code, realm or nonce.
    var report: String {
        var parts = ["statuses " + statuses.map(String.init).joined(separator: ",")]
        if let scheme { parts.append("scheme " + scheme) }
        if let algorithm { parts.append("algorithm " + algorithm) }
        if let qop { parts.append("qop " + qop) }
        if staleChallenge { parts.append("stale true") }
        if !codecs.isEmpty { parts.append("video " + codecs.joined(separator: ",")) }
        if !paths.isEmpty { parts.append("paths " + paths.map(\.rawValue).joined(separator: " → ")) }
        for observation in observations {
            // All fields are enums, integer status codes, or optional booleans.
            if let data = try? JSONEncoder().encode(observation), let text = String(data: data, encoding: .utf8) {
                parts.append(text)
            }
        }
        return parts.joined(separator: "; ")
    }
}

/// The fake test session and verified TLS session use the same request policy.
protocol StudioCameraCheckSession: Sendable {
    func open() async throws
    func exchange(_ request: Data, cseq: Int) async throws -> StudioRTSPResponse
    func close()
}

enum StudioCameraAccessCheck {
    enum Failure: Error { case endpoint, trust, connection, timeout, response, challenge }

    /// The camera address from the printer's own report (`ipcam.rtsp_url`),
    /// accepted only as RTSPS on this printer's address, port 322, with no
    /// user info (lan-camera.md §3.1).
    static func cameraURL(_ snapshot: StudioPrinterSnapshot?, host: String) -> String? {
        guard let url = snapshot?.reportTree["ipcam"]?.object?["rtsp_url"]?.text, valid(url, host: host) else { return nil }
        return url
    }

    /// The Digest challenge's nonce (nil without exactly one Digest challenge).
    static func nonce(_ challenges: [String]) -> String? {
        let digest = challenges.filter { $0.lowercased().hasPrefix("digest ") }
        guard digest.count == 1 else { return nil }
        return (try? StudioRTSPAuthentication.parameters(String(digest[0].dropFirst(7))))?["nonce"]
    }

    /// A Digest challenge marked stale=true (RFC 7616 §3.3).
    static func isStale(_ challenges: [String]) -> Bool {
        challenges.contains { challenge in
            guard challenge.lowercased().hasPrefix("digest ") else { return false }
            return (try? StudioRTSPAuthentication.parameters(String(challenge.dropFirst(7))))?["stale"]?.lowercased() == "true"
        }
    }

    static func valid(_ url: String, host: String) -> Bool {
        guard url.utf8.count <= 512, url.utf8.allSatisfy({ (33...126).contains($0) }),
              url.hasPrefix("rtsps://\(host)/") || url.hasPrefix("rtsps://\(host):322/"),
              let parts = URLComponents(string: url), parts.scheme == "rtsps", parts.host == host,
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 322, parts.fragment == nil,
              !parts.path.isEmpty, parts.path.utf8.count <= 256, parts.path.first == "/",
              parts.percentEncodedPath.range(of: "%0[ad]", options: [.regularExpression, .caseInsensitive]) == nil else { return false }
        return true
    }

    static func request(uri: String, cseq: Int, authorization: String? = nil) -> Data {
        request(method: "DESCRIBE", uri: uri, cseq: cseq,
                headers: ["Accept: application/sdp"] + (authorization.map { ["Authorization: \($0)"] } ?? []))
    }

    /// One RTSP/1.0 request; Studio names itself, never another client.
    static func request(method: String, uri: String, cseq: Int, headers: [String] = []) -> Data {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        let lines = ["\(method) \(uri) RTSP/1.0", "CSeq: \(cseq)"] + headers + ["User-Agent: Studio/\(version) (iPadOS)"]
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    /// The extra path is opt-in for one check, and only this exact advertised
    /// endpoint qualifies. Query strings and arbitrary paths are never rewritten.
    static func alternateURL(_ url: String, host: String) -> String? {
        guard valid(url, host: host), var parts = URLComponents(string: url),
              parts.percentEncodedPath == "/streaming/live/1", parts.query == nil else { return nil }
        parts.percentEncodedPath = "/streaming/live/"
        guard let alternate = parts.string, valid(alternate, host: host) else { return nil }
        return alternate
    }

    static func liveViewIsDisabled(_ snapshot: StudioPrinterSnapshot?) -> Bool {
        snapshot?.reportTree["ipcam"]?.object?["rtsp_url"]?.text == "disable"
    }

    /// One verified TLS connection, one ordinary login, optionally one explicitly
    /// requested extra DESCRIBE on the alternate path after a refusal. Never PLAY.
    static func run(host: String, serial: String, accessCode: String, chain: [Data], url: String,
                    allowAlternatePath: Bool = false) async -> StudioCameraAccessResult {
        if url == "disable" { return .init(outcome: .disabled) }
        guard valid(url, host: host) else { return .init(outcome: .failed("The printer doesn't report a usable camera address.")) }
        let anchors: [SecCertificate]
        do { anchors = try StudioPrinterTrust.bundledAnchors() } catch {
            return .init(outcome: .failed("The printer certificate bundle is missing. Reinstall this version of Polyform Slicer."))
        }
        let session = StudioCameraTLSSession(host: host, serial: serial, intermediates: Array(chain.dropFirst()), anchors: anchors)
        return await run(host: host, serial: serial, accessCode: accessCode, url: url,
                         allowAlternatePath: allowAlternatePath, session: session)
    }

    /// Offline seam. The caller cannot choose alternate credentials or destination:
    /// both authenticated requests use this same session and this same access code.
    static func run(host: String, serial: String, accessCode: String, url: String,
                    allowAlternatePath: Bool = false, session: any StudioCameraCheckSession) async -> StudioCameraAccessResult {
        defer { session.close() }
        if url == "disable" { return .init(outcome: .disabled) }
        guard valid(url, host: host) else { return .init(outcome: .failed("The printer doesn't report a usable camera address.")) }
        var result = StudioCameraAccessResult(outcome: .failed(""))
        var diagnostics = StudioRTSPChallengeDiagnostics()
        defer { diagnostics.clearComparison() }
        func finalOutcome(_ response: StudioRTSPResponse, acceptedURL: String, authenticated: Bool) {
            if response.explicitStreamInUse { result.outcome = .busy; return }
            switch response.status {
            case 200:
                result.codecs = (try? StudioRTSPParser.codecs(response)) ?? []
                result.outcome = authenticated ? .accepted : .open
                result.acceptedEndpoint = .init(host: host, serial: serial, reportedURL: url, acceptedURL: acceptedURL)
            case 401, 403:
                result.outcome = .refused
                result.staleChallenge = authenticated && StudioCameraAccessCheck.isStale(response.headers["www-authenticate"] ?? [])
            default:
                result.outcome = .failed("The camera answered \(response.status). This response does not establish whether another app is watching or live view is off. No video was played.")
            }
        }
        do {
            try Task.checkCancellation()
            try await session.open()
            try Task.checkCancellation()
            result.paths.append(.label(url))
            let first = try await session.exchange(request(uri: url, cseq: 1), cseq: 1)
            result.statuses.append(first.status)
            result.observations.append(diagnostics.observe(first))
            guard first.status == 401 else {
                finalOutcome(first, acceptedURL: url, authenticated: false)
                return result
            }
            let challenges = first.headers["www-authenticate"] ?? []
            let cnonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let answer = try StudioRTSPAuthentication.respond(to: challenges, password: accessCode, uri: url, cnonce: cnonce)
            result.scheme = answer.scheme; result.algorithm = answer.algorithm; result.qop = answer.qop
            try Task.checkCancellation()
            let second = try await session.exchange(request(uri: url, cseq: 2, authorization: answer.header), cseq: 2)
            result.statuses.append(second.status)
            result.observations.append(diagnostics.observe(second))
            finalOutcome(second, acceptedURL: url, authenticated: true)
            guard result.outcome == .refused, allowAlternatePath,
                  let alternate = alternateURL(url, host: host) else { return result }
            // One extra authenticated DESCRIBE, never a new challenge/answer loop.
            // Prefer the latest challenge; malformed/unsupported challenges stop.
            let latest = second.headers["www-authenticate"] ?? challenges
            // Reusing an unchanged nonce with nc=1 again looks like a replay to a
            // strict server (RFC 7616 §3.4): count on with the same cnonce instead.
            let sameNonce = Self.nonce(latest) != nil && Self.nonce(latest) == Self.nonce(challenges)
            let alternateAnswer = try StudioRTSPAuthentication.respond(to: latest, password: accessCode, uri: alternate,
                cnonce: cnonce, nonceCount: sameNonce ? 2 : 1)
            guard answer.scheme != "Digest" || alternateAnswer.scheme == "Digest" else {
                throw StudioRTSPError.unsupportedChallenge
            }
            try Task.checkCancellation()
            result.paths.append(.alternateLive)
            let third = try await session.exchange(request(uri: alternate, cseq: 3, authorization: alternateAnswer.header), cseq: 3)
            result.statuses.append(third.status)
            result.observations.append(diagnostics.observe(third))
            finalOutcome(third, acceptedURL: alternate, authenticated: true)
        } catch is CancellationError {
            result.outcome = .failed("Camera check canceled. No further attempt was made.")
        } catch Failure.trust {
            result.outcome = .failed("The camera's secure connection could not be verified. No further attempt was made.")
        } catch Failure.timeout {
            result.outcome = .failed("The camera didn't answer in time. This does not establish whether live view is off or another app is watching. No further attempt was made.")
        } catch Failure.challenge, StudioRTSPError.unsupportedChallenge, StudioRTSPError.malformedChallenge {
            result.outcome = .failed("The camera asked for a kind of sign-in Polyform Slicer doesn't support. No further sign-in answer was sent.")
        } catch {
            result.outcome = .failed("The camera couldn't be reached or returned an invalid response. No further attempt was made.")
        }
        return result
    }
}

/// One TLS connection to the camera, bounded and closed after the check.
final class StudioCameraTLSSession: StudioCameraCheckSession, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "org.polyform.Studio.camera-check")
    /// Set by the TLS check when the camera's identity didn't verify.
    private let trustFailure: StudioOnce

    /// `proxy`: away from home, the paired relay's local CONNECT listener. The
    /// camera's own TLS and printer-certificate check are unchanged inside it.
    init(host: String, serial: String, intermediates: [Data], anchors: [SecCertificate], proxy: ProxyConfiguration? = nil) {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_set_tls_server_name(security, serial)
        sec_protocol_options_set_tls_resumption_enabled(security, false)
        sec_protocol_options_set_tls_tickets_enabled(security, false)
        sec_protocol_options_set_tls_false_start_enabled(security, false)
        let verifyQueue = DispatchQueue(label: "org.polyform.Studio.camera-trust")
        let failure = StudioOnce()
        sec_protocol_options_set_verify_block(security, { _, peerTrust, complete in
            let trust = sec_trust_copy_ref(peerTrust).takeRetainedValue()
            guard let peer = SecTrustCopyCertificateChain(trust) as? [SecCertificate], !peer.isEmpty, peer.count <= 16 else {
                failure.run {}; complete(false); return
            }
            // The camera leaves out its intermediate: add the ones this
            // session's printer connection verified, as untrusted extras.
            var certificates = peer
            let present = Set(peer.map { SecCertificateCopyData($0) as Data })
            for der in intermediates where !present.contains(der) {
                if let certificate = SecCertificateCreateWithData(nil, der as CFData) { certificates.append(certificate) }
            }
            var combined: SecTrust?
            guard SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &combined) == errSecSuccess,
                  let combined, StudioPrinterTrust.evaluate(combined, serial: serial, anchors: anchors) else {
                failure.run {}; complete(false); return
            }
            complete(true)
        }, verifyQueue)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        if let proxy {
            let privacy = NWParameters.PrivacyContext(description: "Studio paired WSS camera")
            privacy.proxyConfigurations = [proxy]
            parameters.setPrivacyContext(privacy)
        }
        connection = NWConnection(host: NWEndpoint.Host(host), port: 322, using: parameters)
        trustFailure = failure
    }

    private var didFailTrust: Bool { trustFailure.used }

    func open() async throws {
        try await withTimeout(10) { [self] in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = StudioOnce()
                connection.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready: once.run { continuation.resume() }
                    case .failed, .waiting:
                        let trust = self?.didFailTrust == true
                        once.run { continuation.resume(throwing: trust ? StudioCameraAccessCheck.Failure.trust : StudioCameraAccessCheck.Failure.connection) }
                    case .cancelled: once.run { continuation.resume(throwing: StudioCameraAccessCheck.Failure.connection) }
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        }
    }

    private var leftover = Data()

    /// Sends one request and reads exactly one bounded response; bytes after
    /// it (RTP after PLAY) are kept for `takeLeftover`.
    func exchange(_ request: Data, cseq: Int) async throws -> StudioRTSPResponse {
        try await send(request)
        return try await withTimeout(10) { [self] in
            var accumulator = StudioRTSPExchangeAccumulator(expectedCSeq: cseq)
            var chunk = takeLeftover() ?? Data()
            while true {
                if let (response, media) = try accumulator.append(chunk) {
                    keep(media)
                    return response
                }
                chunk = try await receiveRaw()
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withTimeout(10) { [self] in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
            }
        }
    }

    /// The next bytes from the camera, waiting at most `timeout` seconds.
    func receiveChunk(timeout: Double) async throws -> Data {
        try await withTimeout(timeout) { [self] in try await receiveRaw() }
    }

    func takeLeftover() -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard !leftover.isEmpty else { return nil }
        let data = leftover; leftover = Data(); return data
    }

    private let lock = NSLock()
    private func keep(_ data: Data) { lock.lock(); leftover = data; lock.unlock() }

    private func receiveRaw() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else if complete { continuation.resume(throwing: StudioCameraAccessCheck.Failure.response) }
                else { continuation.resume(returning: Data()) }
            }
        }
    }

    func close() { connection.cancel() }

    private func withTimeout<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await StudioCameraCheckDeadline.run(seconds: seconds, close: { self.close() }, body: body)
    }
}

/// Closing the underlying transport resumes its suspended continuations, so a
/// timeout/cancellation cannot hang while a task group awaits a losing child.
/// Tests inject a suspended fake transport; no Network connection is needed.
enum StudioCameraCheckDeadline {
    static func run<T: Sendable>(seconds: Double, close: @escaping @Sendable () -> Void,
                                body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask { try Task.checkCancellation(); return try await body() }
                group.addTask {
                    try await Task.sleep(for: .seconds(seconds))
                    throw StudioCameraAccessCheck.Failure.timeout
                }
                defer { group.cancelAll() }
                do {
                    guard let first = try await group.next() else { throw StudioCameraAccessCheck.Failure.timeout }
                    try Task.checkCancellation()
                    return first
                } catch {
                    close()
                    if Task.isCancelled { throw CancellationError() }
                    throw error
                }
            }
        } onCancel: { close() }
    }
}

/// Runs a closure at most once (continuations resume exactly once).
private final class StudioOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var used: Bool { lock.lock(); defer { lock.unlock() }; return done }
    func run(_ body: () -> Void) {
        lock.lock(); let first = !done; done = true; lock.unlock()
        if first { body() }
    }
}

enum StudioRTSPError: Error { case responseTooLarge, malformedResponse, wrongSequence, unexpectedData, unsupportedChallenge, malformedChallenge, invalidInput }

/// RTSP over TCP permits complete interleaved media frames before a response.
/// Consume framing, never scan payload bytes for a response delimiter, and
/// return the prelude and response tail in their original wire order.
struct StudioRTSPExchangeAccumulator {
    static let maximumMediaBytes = 4 * 1024 * 1024
    private let expectedCSeq: Int
    private var buffer = Data()
    private var media = Data()

    init(expectedCSeq: Int) { self.expectedCSeq = expectedCSeq }

    mutating func append(_ chunk: Data) throws -> (StudioRTSPResponse, Data)? {
        let maximum = Self.maximumMediaBytes + StudioRTSPParser.maximumHeaderBytes + StudioRTSPParser.maximumBodyBytes
        guard chunk.count <= maximum - media.count - buffer.count else { throw StudioRTSPError.responseTooLarge }
        buffer.append(chunk)
        while let first = buffer.first, first == 0x24 {
            guard buffer.count >= 4 else { return nil }
            let start = buffer.startIndex
            let length = Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
            let frameSize = 4 + length
            guard frameSize <= Self.maximumMediaBytes - media.count else { throw StudioRTSPError.responseTooLarge }
            guard buffer.count >= frameSize else { return nil }
            media.append(buffer.prefix(frameSize))
            buffer = Data(buffer.dropFirst(frameSize))
        }
        guard let first = buffer.first else { return nil }
        guard first == 0x52 else { throw StudioRTSPError.malformedResponse }
        guard let (response, used) = try StudioRTSPParser.parsePrefix(buffer, expectedCSeq: expectedCSeq) else { return nil }
        let tail = buffer.dropFirst(used)
        guard tail.count <= Self.maximumMediaBytes - media.count else { throw StudioRTSPError.responseTooLarge }
        media.append(contentsOf: tail)
        return (response, media)
    }
}

struct StudioRTSPResponse: Equatable, Sendable {
    let status: Int
    let headers: [String: [String]]
    let body: Data
    /// Set only from an exact, explicit server statement, never a generic status.
    var explicitStreamInUse = false
}

/// One RTSP/1.0 response, bounded (ported from the reviewed camera probe,
/// verification/camera/Sources/CameraTrustPolicy/RTSPDescribeProtocol.swift).
enum StudioRTSPParser {
    static let maximumHeaderBytes = 16_384, maximumBodyBytes = 65_536

    /// One response at the start of `bytes` and how many bytes it used; nil while incomplete.
    static func parsePrefix(_ bytes: Data, expectedCSeq: Int) throws -> (StudioRTSPResponse, Int)? {
        guard let split = bytes.range(of: Data([13, 10, 13, 10])) else {
            guard bytes.count <= maximumHeaderBytes else { throw StudioRTSPError.responseTooLarge }
            return nil
        }
        let header = String(decoding: bytes[..<split.lowerBound], as: UTF8.self)
        var length = 0
        for line in header.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            length = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? -1
        }
        guard length >= 0, length <= maximumBodyBytes else { throw StudioRTSPError.responseTooLarge }
        let end = split.upperBound - bytes.startIndex + length
        guard bytes.count >= end else { return nil }
        guard let response = try parse(Data(bytes.prefix(end)), expectedCSeq: expectedCSeq) else { return nil }
        return (response, end)
    }

    /// Nil while incomplete.
    static func parse(_ bytes: Data, expectedCSeq: Int) throws -> StudioRTSPResponse? {
        guard bytes.count <= maximumHeaderBytes + maximumBodyBytes else { throw StudioRTSPError.responseTooLarge }
        guard let split = bytes.range(of: Data([13, 10, 13, 10])) else {
            guard bytes.count <= maximumHeaderBytes else { throw StudioRTSPError.responseTooLarge }
            return nil
        }
        guard split.upperBound <= maximumHeaderBytes else { throw StudioRTSPError.responseTooLarge }
        let headerData = bytes[..<split.lowerBound]
        guard headerData.allSatisfy({ $0 == 9 || $0 == 13 || $0 == 10 || (32...126).contains($0) }),
              let text = String(data: headerData, encoding: .ascii) else { throw StudioRTSPError.malformedResponse }
        let lines = text.components(separatedBy: "\r\n")
        guard (1...65).contains(lines.count), let statusLine = lines.first else { throw StudioRTSPError.malformedResponse }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard statusLine.utf8.allSatisfy({ (32...126).contains($0) }), statusParts.count >= 2, statusParts[0] == "RTSP/1.0", statusParts[1].count == 3,
              let status = Int(statusParts[1]), (100...599).contains(status) else { throw StudioRTSPError.malformedResponse }
        var headers: [String: [String]] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { throw StudioRTSPError.malformedResponse }
            let name = String(line[..<colon]).lowercased()
            guard name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else {
                throw StudioRTSPError.malformedResponse
            }
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard value.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { throw StudioRTSPError.malformedResponse }
            if headers[name] != nil && name != "www-authenticate" { throw StudioRTSPError.malformedResponse }
            headers[name, default: []].append(value)
            guard headers[name]!.count <= 4 else { throw StudioRTSPError.malformedResponse }
        }
        guard headers["transfer-encoding"] == nil else { throw StudioRTSPError.malformedResponse }
        guard let sequence = headers["cseq"]?.first, Int(sequence) == expectedCSeq,
              sequence.utf8.allSatisfy({ (48...57).contains($0) }) else { throw StudioRTSPError.wrongSequence }
        var length = 0
        if let declared = headers["content-length"]?.first {
            guard !declared.isEmpty, declared.utf8.allSatisfy({ (48...57).contains($0) }), let count = Int(declared),
                  count <= maximumBodyBytes else { throw StudioRTSPError.responseTooLarge }
            length = count
        }
        let expected = split.upperBound + length
        guard bytes.count <= expected else { throw StudioRTSPError.unexpectedData }
        guard bytes.count == expected else { return nil }
        // These statements are evidence of an occupied stream. A generic 453,
        // 503, 401, connection refusal or an arbitrary reason is not evidence.
        let reason = statusParts.count == 3 ? statusParts[2].lowercased() : ""
        let inUse = [453, 503].contains(status) &&
            ["camera stream already in use", "another app is watching"].contains(reason)
        return StudioRTSPResponse(status: status, headers: headers, body: Data(bytes[split.upperBound...]), explicitStreamInUse: inUse)
    }

    /// The video codecs an SDP description offers, by allowlisted name.
    static func codecs(_ response: StudioRTSPResponse) throws -> [String] {
        guard response.status == 200, !response.body.isEmpty, response.body.count <= maximumBodyBytes,
              let sdp = String(data: response.body, encoding: .utf8) else { throw StudioRTSPError.malformedResponse }
        let allowed: Set<String> = ["H264", "H265", "HEVC", "JPEG", "MP4V-ES", "VP8", "VP9", "AV1"]
        var video = false, codecs = Set<String>()
        for raw in sdp.components(separatedBy: .newlines).prefix(2048) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("m=") { video = line.hasPrefix("m=video ") }
            guard video, line.hasPrefix("a=rtpmap:") else { continue }
            let map = line.dropFirst(9).split(separator: " ")
            guard map.count == 2, let name = map[1].split(separator: "/").first?.uppercased() else { continue }
            codecs.insert(allowed.contains(name) ? name : "other")
        }
        return codecs.sorted()
    }
}

/// One answer to the camera's challenge (ported from the reviewed probe):
/// Digest (MD5, SHA-256, their -sess forms with qop=auth), never downgraded
/// to Basic when Digest is offered; Basic only when nothing else is.
enum StudioRTSPAuthentication {
    struct Answer: Equatable, Sendable {
        let header: String
        let scheme: String
        let algorithm: String?
        let qop: String?
    }

    static func respond(to challenges: [String], username: String = "bblp", password: String, uri: String,
                        cnonce: String = UUID().uuidString.replacingOccurrences(of: "-", with: ""),
                        method: String = "DESCRIBE", nonceCount: Int = 1) throws -> Answer {
        guard !challenges.isEmpty, challenges.count <= 4, !password.isEmpty, password.utf8.count <= 256,
              [username, password, uri, cnonce].allSatisfy({ $0.utf8.allSatisfy { (32...126).contains($0) } }),
              !username.contains(":"), !cnonce.isEmpty else { throw StudioRTSPError.invalidInput }
        let digest = challenges.filter { $0.lowercased().hasPrefix("digest ") }
        if !digest.isEmpty {
            guard digest.count == 1 else { throw StudioRTSPError.unsupportedChallenge }
            return try digestAnswer(digest[0], username: username, password: password, uri: uri, cnonce: cnonce,
                                    method: method, nonceCount: nonceCount)
        }
        let basic = challenges.filter { $0.lowercased().hasPrefix("basic ") }
        guard basic.count == 1 else { throw StudioRTSPError.unsupportedChallenge }
        let fields = try parameters(String(basic[0].dropFirst(6)))
        guard fields["realm"] != nil, fields["charset"].map({ $0.lowercased() == "utf-8" }) ?? true else {
            throw StudioRTSPError.unsupportedChallenge
        }
        return Answer(header: "Basic " + Data("\(username):\(password)".utf8).base64EncodedString(), scheme: "Basic", algorithm: nil, qop: nil)
    }

    private static func digestAnswer(_ challenge: String, username: String, password: String, uri: String, cnonce: String,
                                     method: String, nonceCount: Int) throws -> Answer {
        guard method.utf8.allSatisfy({ (65...90).contains($0) || $0 == 95 }), (1...0xFFFF_FFFF).contains(nonceCount) else {
            throw StudioRTSPError.invalidInput
        }
        let nc = String(format: "%08x", nonceCount)
        let fields = try parameters(String(challenge.dropFirst(7)))
        guard let realm = fields["realm"], let nonce = fields["nonce"], !nonce.isEmpty,
              fields["charset"].map({ $0.lowercased() == "utf-8" }) ?? true,
              fields["userhash"].map({ $0.lowercased() == "false" }) ?? true else { throw StudioRTSPError.unsupportedChallenge }
        let algorithm = (fields["algorithm"] ?? "MD5").uppercased()
        guard ["MD5", "MD5-SESS", "SHA-256", "SHA-256-SESS"].contains(algorithm) else { throw StudioRTSPError.unsupportedChallenge }
        var qop: String?
        if let offered = fields["qop"] {
            guard offered.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }).contains("auth") else {
                throw StudioRTSPError.unsupportedChallenge
            }
            qop = "auth"
        }
        // Session algorithms need a cnonce, which the no-qop form forbids: unsupported, never guessed.
        guard !algorithm.hasSuffix("-SESS") || qop != nil else { throw StudioRTSPError.unsupportedChallenge }
        func hash(_ value: String) -> String {
            if algorithm.hasPrefix("SHA-256") { return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() }
            return Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        var ha1 = hash("\(username):\(realm):\(password)")
        if algorithm.hasSuffix("-SESS") { ha1 = hash("\(ha1):\(nonce):\(cnonce)") }
        let ha2 = hash("\(method):\(uri)")
        let response = qop == nil ? hash("\(ha1):\(nonce):\(ha2)") : hash("\(ha1):\(nonce):\(nc):\(cnonce):auth:\(ha2)")
        var values = ["username=\(quote(username))", "realm=\(quote(realm))", "nonce=\(quote(nonce))",
                      "uri=\(quote(uri))", "response=\(quote(response))"]
        // Echo the algorithm only when the challenge named one, as FFmpeg does
        // (the client known to work with Bambu printers); MD5 is the default.
        if let named = fields["algorithm"] { values.append("algorithm=\(named)") }
        if let opaque = fields["opaque"] { values.append("opaque=\(quote(opaque))") }
        if qop != nil { values += ["qop=auth", "nc=\(nc)", "cnonce=\(quote(cnonce))"] }
        return Answer(header: "Digest " + values.joined(separator: ", "), scheme: "Digest", algorithm: algorithm, qop: qop)
    }

    private static func quote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Strict, bounded auth-param scanner: duplicates, controls or an
    /// unterminated quote fail closed.
    static func parameters(_ text: String) throws -> [String: String] {
        let bytes = Array(text.utf8)
        guard bytes.count <= 4096, bytes.allSatisfy({ (32...126).contains($0) }) else { throw StudioRTSPError.malformedChallenge }
        var result: [String: String] = [:]
        var i = 0
        while i < bytes.count {
            while i < bytes.count && bytes[i] == 32 { i += 1 }
            let keyStart = i
            while i < bytes.count && ((65...90).contains(bytes[i]) || (97...122).contains(bytes[i]) || bytes[i] == 45) { i += 1 }
            guard i > keyStart else { throw StudioRTSPError.malformedChallenge }
            let key = String(decoding: bytes[keyStart..<i], as: UTF8.self).lowercased()
            while i < bytes.count && bytes[i] == 32 { i += 1 }
            guard i < bytes.count && bytes[i] == 61 else { throw StudioRTSPError.malformedChallenge }
            i += 1
            while i < bytes.count && bytes[i] == 32 { i += 1 }
            var value: [UInt8] = []
            if i < bytes.count && bytes[i] == 34 {
                i += 1
                var closed = false
                while i < bytes.count {
                    let byte = bytes[i]; i += 1
                    if byte == 34 { closed = true; break }
                    if byte == 92 {
                        guard i < bytes.count else { throw StudioRTSPError.malformedChallenge }
                        value.append(bytes[i]); i += 1
                    } else { value.append(byte) }
                }
                guard closed else { throw StudioRTSPError.malformedChallenge }
            } else {
                let punctuation = Set("!#$%&'*+-.^_`|~".utf8)
                while i < bytes.count && bytes[i] != 44 && bytes[i] != 32 {
                    let byte = bytes[i]
                    guard (65...90).contains(byte) || (97...122).contains(byte) ||
                          (48...57).contains(byte) || punctuation.contains(byte) else { throw StudioRTSPError.malformedChallenge }
                    value.append(byte); i += 1
                }
                guard !value.isEmpty else { throw StudioRTSPError.malformedChallenge }
            }
            guard result[key] == nil else { throw StudioRTSPError.malformedChallenge }
            result[key] = String(decoding: value, as: UTF8.self)
            while i < bytes.count && bytes[i] == 32 { i += 1 }
            if i < bytes.count {
                guard bytes[i] == 44 else { throw StudioRTSPError.malformedChallenge }
                i += 1
                guard i < bytes.count else { throw StudioRTSPError.malformedChallenge }
            }
        }
        return result
    }
}


/// An allowlisted projection of one challenge. No input string is retained in
/// an Encodable field. Missing booleans mean unknown/not comparable, not false.
struct StudioRTSPChallengeSummary: Codable, Equatable, Sendable {
    enum Scheme: String, Codable, Sendable { case digest, basic, other }
    enum ParseState: String, Codable, Sendable { case parsed, malformed, unrecognizedScheme = "unrecognized_scheme" }
    enum Algorithm: String, Codable, Sendable {
        case unavailable, notApplicable = "not_applicable", md5Default = "md5_default", md5
        case md5Session = "md5_sess", sha256 = "sha256", sha256Session = "sha256_sess"
        case sha512_256 = "sha512_256", sha512_256Session = "sha512_256_sess", other
    }
    enum QOP: String, Codable, Sendable {
        case unavailable, notApplicable = "not_applicable", absent, auth
        case authInt = "auth_int", authAndAuthInt = "auth_and_auth_int"
        case authWithOther = "auth_with_other", authIntWithOther = "auth_int_with_other", other
    }
    let scheme: Scheme
    let parseState: ParseState
    let algorithm: Algorithm
    let qop: QOP
    let stale: Bool?
    var nonceChanged: Bool?
}

struct StudioRTSPChallengeObservation: Codable, Equatable, Sendable {
    enum HeaderSet: String, Codable, Sendable { case missing, single, multiple, overLimit = "over_limit" }
    let responseStatus: Int
    let headerSet: HeaderSet
    let challenges: [StudioRTSPChallengeSummary]
}

/// Diagnostic state only: this type cannot authorize a request or schedule a
/// retry. The sole private comparison value is dropped on finish or ambiguity.
/// The recorder itself deliberately does not conform to Encodable.
struct StudioRTSPChallengeDiagnostics {
    private struct DigestIdentity {
        let realm: String
        let nonce: String
    }
    private var previousDigest: DigestIdentity?

    init() {}

    mutating func clearComparison() { previousDigest = nil }

    mutating func observe(_ response: StudioRTSPResponse) -> StudioRTSPChallengeObservation {
        let headers = response.headers["www-authenticate"] ?? []
        guard headers.count <= 4 else {
            clearComparison()
            return StudioRTSPChallengeObservation(responseStatus: response.status, headerSet: .overLimit, challenges: [])
        }
        let parsed = headers.map(Self.summarize)
        var summaries = parsed.map(\.summary)
        let digestIndices = summaries.indices.filter { summaries[$0].scheme == .digest }
        // Digest takes precedence over Basic in the unchanged auth policy. A
        // second Digest header is ambiguous even if one header is malformed.
        if digestIndices.count == 1, let index = digestIndices.first,
           let current = parsed[index].identity {
            if let previousDigest, current.realm == previousDigest.realm {
                summaries[index].nonceChanged = current.nonce != previousDigest.nonce
            }
            previousDigest = current
        } else { clearComparison() }
        let set: StudioRTSPChallengeObservation.HeaderSet = headers.isEmpty ? .missing : headers.count == 1 ? .single : .multiple
        return StudioRTSPChallengeObservation(responseStatus: response.status, headerSet: set, challenges: summaries)
    }

    private static func summarize(_ header: String) -> (summary: StudioRTSPChallengeSummary, identity: DigestIdentity?) {
        // Check before case folding/scanning to keep even direct test inputs bounded.
        guard header.utf8.count <= 4_103 else {
            return (StudioRTSPChallengeSummary(scheme: .other, parseState: .malformed,
                                        algorithm: .unavailable, qop: .unavailable, stale: nil, nonceChanged: nil), nil)
        }
        let lower = header.lowercased()
        let scheme: StudioRTSPChallengeSummary.Scheme = lower.hasPrefix("digest ") ? .digest : lower.hasPrefix("basic ") ? .basic : .other
        guard scheme != .other else {
            return (StudioRTSPChallengeSummary(scheme: .other, parseState: .unrecognizedScheme,
                                        algorithm: .unavailable, qop: .unavailable, stale: nil, nonceChanged: nil), nil)
        }
        let fields: [String: String]
        do { fields = try StudioRTSPAuthentication.parameters(String(header.dropFirst(scheme == .digest ? 7 : 6))) }
        catch {
            return (StudioRTSPChallengeSummary(scheme: scheme, parseState: .malformed,
                                        algorithm: .unavailable, qop: .unavailable, stale: nil, nonceChanged: nil), nil)
        }
        guard scheme == .digest else {
            return (StudioRTSPChallengeSummary(scheme: .basic, parseState: fields["realm"] == nil ? .malformed : .parsed,
                                        algorithm: .notApplicable, qop: .notApplicable, stale: nil, nonceChanged: nil), nil)
        }
        let algorithm: StudioRTSPChallengeSummary.Algorithm
        switch fields["algorithm"]?.uppercased() {
        case nil: algorithm = .md5Default
        case "MD5": algorithm = .md5
        case "MD5-SESS": algorithm = .md5Session
        case "SHA-256": algorithm = .sha256
        case "SHA-256-SESS": algorithm = .sha256Session
        case "SHA-512-256": algorithm = .sha512_256
        case "SHA-512-256-SESS": algorithm = .sha512_256Session
        default: algorithm = .other
        }
        let qop: StudioRTSPChallengeSummary.QOP
        if let raw = fields["qop"] {
            let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            let offered = Set(parts)
            if offered == ["auth"] { qop = .auth }
            else if offered == ["auth-int"] { qop = .authInt }
            else if offered == ["auth", "auth-int"] { qop = .authAndAuthInt }
            else if offered.contains("auth") { qop = .authWithOther }
            else if offered.contains("auth-int") { qop = .authIntWithOther }
            else { qop = .other }
        } else { qop = .absent }
        let stale: Bool?
        let staleValid: Bool
        switch fields["stale"]?.lowercased() {
        case nil: stale = nil; staleValid = true
        case "true": stale = true; staleValid = true
        case "false": stale = false; staleValid = true
        default: stale = nil; staleValid = false
        }
        let valid = fields["realm"] != nil && !(fields["nonce"]?.isEmpty ?? true) && staleValid
        let summary = StudioRTSPChallengeSummary(scheme: .digest, parseState: valid ? .parsed : .malformed,
                                           algorithm: algorithm, qop: qop, stale: stale, nonceChanged: nil)
        return (summary, valid ? DigestIdentity(realm: fields["realm"]!, nonce: fields["nonce"]!) : nil)
    }
}

/// Device ⋯ ▸ Check camera access…: one explicit check, with a per-check
/// alternate-path opt-in that resets every time this sheet is opened.
struct StudioCameraAccessCheckPrompt: ViewModifier {
    @ObservedObject var device: StudioDeviceStore
    @Binding var requested: Bool
    var onAccepted: (StudioCameraAcceptedEndpoint) -> Void = { _ in }
    var prepareCheck: () async -> Void = {}
    var onCheckingChanged: (Bool) -> Void = { _ in }
    @Environment(\.scenePhase) private var scenePhase
    @State private var running = false
    @State private var result: StudioCameraAccessResult?
    @State private var allowAlternatePath = false
    @State private var showsAdvanced = false
    @State private var checkTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $requested) {
            NavigationStack {
                Form {
                    if let result {
                        Section(result.title) {
                            Text(cameraCheckMessage(result))
                                .accessibilityIdentifier("camera.check.result")
                            if let endpoint = result.acceptedEndpoint, result.codecs.contains("H264") {
                                Button("Use this camera") {
                                    // The parent revalidates and stores the printer-bound path.
                                    // Selecting the source does not itself request playback.
                                    onAccepted(endpoint)
                                    requested = false
                                }
                                .accessibilityIdentifier("camera.check.use")
                            }
                            DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                                Text(result.report).studioFont(.footnote).textSelection(.enabled)
                                Button("Copy safe details") { UIPasteboard.general.string = result.report }
                                    .frame(minHeight: StudioSize.minimumTarget)
                            }
                            .accessibilityIdentifier("camera.check.advanced")
                        }
                    } else {
                        Section {
                            Text("Use your saved printer connection for one camera access check. No video plays during this check.")
                            Text("Turn on LAN-only Liveview at the printer and close other camera viewers first.")
                                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                            DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                                Toggle("Try the alternate live-view path once", isOn: $allowAlternatePath)
                                    .disabled(running)
                                    .frame(minHeight: StudioSize.minimumTarget)
                                    .accessibilityIdentifier("camera.check.alternate")
                                Text("Off for each new check. Only after a refusal, try /streaming/live/ once with the same printer, secure connection and saved access code. There are no further retries.")
                                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                            }
                            .accessibilityIdentifier("camera.check.advanced")
                            if running {
                                ProgressView("Checking camera access…")
                            } else {
                                Button("Check once") { start() }
                                    .accessibilityIdentifier("camera.check.start")
                            }
                        }
                    }
                }
                .studioFormSheet().tint(StudioColor.textPrimary)
                .navigationTitle("Check camera access")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(running ? "Cancel" : "Done") {
                            checkTask?.cancel()
                            requested = false
                        }
                    }
                }
            }
            .onAppear {
                allowAlternatePath = false
                showsAdvanced = false
                result = nil
            }
            .onDisappear { checkTask?.cancel() }
        }
        .onDisappear { checkTask?.cancel() }
        .onChange(of: device.localPrintAccess()?.session) { _, _ in
            if running { checkTask?.cancel(); requested = false }
        }
        .onChange(of: device.snapshot?.reportTree["ipcam"]?.object?["rtsp_url"]?.text) { _, _ in
            if running { checkTask?.cancel(); requested = false }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { checkTask?.cancel(); requested = false }
        }
    }

    private func cameraCheckMessage(_ result: StudioCameraAccessResult) -> String {
        switch result.outcome {
        case .accepted: return "The printer accepted camera access. No video was played."
        case .open: return "The camera answered. No video was played."
        case .refused where result.staleChallenge:
            return "The camera asked to sign in again. Access hasn't been confirmed. No further attempt was made."
        case .refused:
            return "The printer didn't allow camera access. Check live view is on and close other camera viewers before trying a new check."
        case .busy: return "Another app is watching. Close that viewer before trying a new check."
        case .disabled: return "Turn on LAN-only Liveview on the printer, then check again. No connection was made."
        case .failed(let reason): return reason
        }
    }

    private func start() {
        guard !running, result == nil else { return }
        if StudioCameraAccessCheck.liveViewIsDisabled(device.snapshot) {
            result = .init(outcome: .disabled)
            return
        }
        guard let access = device.localPrintAccess(), let url = StudioCameraAccessCheck.cameraURL(device.snapshot, host: access.host) else {
            result = .init(outcome: .failed("Connect to the printer on the local network first. The printer must report a usable camera address."))
            return
        }
        running = true
        onCheckingChanged(true)
        let alternate = allowAlternatePath
        checkTask = Task { @MainActor in
            defer { running = false; onCheckingChanged(false) }
            await prepareCheck()
            guard !Task.isCancelled else { return }
            guard let current = device.localPrintAccess(), current.session == access.session,
                  current.host == access.host, current.serial == access.serial,
                  StudioCameraAccessCheck.cameraURL(device.snapshot, host: current.host) == url else {
                result = .init(outcome: .failed("The selected printer connection changed. No camera check was started."))
                return
            }
            let answer = await StudioCameraAccessCheck.run(host: access.host, serial: access.serial, accessCode: access.accessCode,
                                                           chain: access.chain, url: url, allowAlternatePath: alternate)
            guard !Task.isCancelled else { return }
            result = answer
        }
    }
}
