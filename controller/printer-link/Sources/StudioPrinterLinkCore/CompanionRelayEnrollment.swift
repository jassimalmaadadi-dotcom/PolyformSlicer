import CryptoKit
import Darwin
import Foundation
import Security

/// One HTTP exchange; the live one is an ephemeral URLSession, tests inject a fake.
protocol CompanionHTTP: Sendable {
    func send(_ request: URLRequest) async throws -> (status: Int, headers: [String: String], body: Data)
}

struct CompanionURLSessionHTTP: CompanionHTTP {
    private let session: URLSession
    init() {
        // No cookies, no cache, no stored credentials, system trust, 15 s timeouts.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15; configuration.timeoutIntervalForResource = 15
        configuration.httpCookieStorage = nil; configuration.urlCache = nil; configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData; configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration)
    }
    func send(_ request: URLRequest) async throws -> (status: Int, headers: [String: String], body: Data) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, data.count <= 16384 else { throw CompanionRelayEnrollment.Failure.invalidAnswer }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields { if let key = key as? String, let value = value as? String { headers[key.lowercased()] = value } }
        return (http.statusCode, headers, data)
    }
}

/// The relay's address: one config value in Info.plist (`StudioRelayHost`, owner
/// decision Q2). A DEBUG-only override exists for a local `wrangler dev`.
enum CompanionRelayAddress {
    static func base(info: [String: Any]?, environment: [String: String]) -> URL? {
        #if DEBUG
        if let override = environment["STUDIO_COMPANION_RELAY_OVERRIDE"] {
            guard let url = URL(string: override), ["http://127.0.0.1:8787", "http://localhost:8787"].contains(override) else { return nil }
            return url
        }
        #endif
        guard let host = info?["StudioRelayHost"] as? String, validHost(host) else { return nil }
        return URL(string: "https://" + host)
    }
    static func validHost(_ host: String) -> Bool {
        host.utf8.count <= 253 && host.range(of: "^[a-z0-9-]+(?:\\.[a-z0-9-]+)+$", options: .regularExpression) != nil &&
            host.split(separator: ".").last?.range(of: "[a-z]", options: .regularExpression) != nil
    }
    static func proxyHost(_ base: URL) -> String {
        // A local wrangler dev has no TLS name; keep a valid name in the activation.
        base.scheme == "https" ? (base.host ?? "") : "relay.localhost.test"
    }
}

/// Relay self-enrollment (§4.3): one route per Mac, created by the Mac itself.
///
/// The Mac makes both secrets, sends only their verifiers, solves the proof of
/// work and checks that the answer names the route the challenge determines
/// (review F8a). Secrets live in `private/activation-pending.json` (0600) only
/// between generating them and `prepare-identity`, at most 10 minutes (F8b).
struct CompanionRelayEnrollment: Sendable {
    enum Failure: Error, Equatable {
        /// No answer: offline, DNS, TLS or a timeout. Retry with backoff.
        case offline
        /// 429/503: try again after the given seconds (or the backoff).
        case retryLater(TimeInterval?)
        /// 400/403/409 (after one retry)/413/415: a final refusal; nothing is kept.
        case refused
        case invalidAnswer
    }
    enum RouteStatus: Equatable { case ok, gone, unauthorized, unknown }

    static let client = "companion/1.1.0"
    static let pendingName = "activation-pending.json"
    static let pendingLifetime: TimeInterval = 600

    let base: URL
    let http: any CompanionHTTP
    let privateDirectory: URL
    var random: @Sendable (Int) -> Data = CompanionRelayEnrollment.secureRandom
    var now: @Sendable () -> Date = { Date() }
    var newID: @Sendable () -> String = { UUID().uuidString.lowercased() }

    // MARK: The shared formulas (relay-enroll-golden.json)

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    static func verifier(role: String, secret: String) -> String {
        hex(Data(SHA256.hash(data: Data(("studio-relay/3/" + role + "-secret").utf8) + Data([0]) + Data(secret.utf8))))
    }
    static func base32Lower(_ data: Data) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        var output = "", buffer = 0, bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte); bits += 8
            while bits >= 5 { output.append(alphabet[(buffer >> (bits - 5)) & 31]); bits -= 5 }
        }
        if bits > 0 { output.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return output
    }
    static func route(challenge: Data) -> String {
        base32Lower(Data(SHA256.hash(data: Data("studio-relay/3/route".utf8) + challenge)).prefix(16))
    }
    static func leadingZeroBits(_ digest: Data) -> Int {
        var bits = 0
        for byte in digest {
            if byte == 0 { bits += 8; continue }
            return bits + byte.leadingZeroBitCount
        }
        return bits
    }
    static func workDigest(challenge: Data, work: Data, appVerifier: String, hostVerifier: String) -> Data {
        Data(SHA256.hash(data: Data("studio-relay/3/enroll-work".utf8) + challenge + work + Data(appVerifier.utf8) + Data(hostVerifier.utf8)))
    }
    /// About 4 million hashes at 22 bits, roughly a second on Apple silicon.
    static func solve(challenge: Data, appVerifier: String, hostVerifier: String, difficulty: Int,
                      cancelled: () -> Bool = { Task.isCancelled }) -> Data? {
        var prefix = SHA256()
        prefix.update(data: Data("studio-relay/3/enroll-work".utf8)); prefix.update(data: challenge)
        let suffix = Data(appVerifier.utf8) + Data(hostVerifier.utf8)
        var counter: UInt64 = 0
        while counter < UInt64(1) << 40 {
            if counter & 0xffff == 0, cancelled() { return nil }
            var value = counter.bigEndian
            let work = Data(count: 8) + withUnsafeBytes(of: &value) { Data($0) }
            var hash = prefix; hash.update(data: work); hash.update(data: suffix)
            if leadingZeroBits(Data(hash.finalize())) >= difficulty { return work }
            counter += 1
        }
        return nil
    }
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func fromBase64URL(_ text: String) -> Data? {
        guard text.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else { return nil }
        var value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while value.count % 4 != 0 { value += "=" }
        guard let data = Data(base64Encoded: value), base64URL(data) == text else { return nil }
        return data
    }
    static func secureRandom(_ count: Int) -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        precondition(status == errSecSuccess)
        return data
    }

    // MARK: Enrollment

    private struct Pending {
        var challenge: String
        var appSecret: String
        var hostSecret: String
        var work: String?
        var created: Int
    }

    /// The `studio_remote_activation` for `prepare-identity`, canonical JSON.
    /// The pending file stays until the caller passed it on (`finish()`).
    func enroll() async throws -> Data {
        try removeStalePending()
        var retried = false
        while true {
            do { return try await attempt() }
            catch Failure.refused {
                // A final refusal keeps nothing; 409 (expired challenge) gets one new challenge.
                deletePending()
                if retried { throw Failure.refused }
                retried = true
            }
        }
    }

    private func attempt() async throws -> Data {
        var pending = try loadPending()
        if pending == nil {
            let (status, headers, body) = try await exchange(method: "GET", path: "/studio/v3/enroll", body: nil)
            try checkStatus(status, headers: headers)
            guard let value = try? StudioPairingV3.object(body, keys: ["challenge", "difficulty", "expires_in", "kind", "schema_version"]),
                  value["kind"] as? String == "studio_enroll_challenge", StudioPairingV3.integer(value["schema_version"]) == 1,
                  let challenge = value["challenge"] as? String, Self.fromBase64URL(challenge)?.count == 48,
                  let difficulty = StudioPairingV3.integer(value["difficulty"]), (16...26).contains(difficulty),
                  StudioPairingV3.integer(value["expires_in"]) != nil else { throw Failure.invalidAnswer }
            // Both secrets are made here and never leave this Mac.
            var made = Pending(challenge: challenge, appSecret: Self.hex(random(32)), hostSecret: Self.hex(random(32)), work: nil,
                               created: Int(now().timeIntervalSince1970))
            guard made.appSecret != made.hostSecret else { throw Failure.invalidAnswer }
            try writePending(made)
            let appVerifier = Self.verifier(role: "app", secret: made.appSecret), hostVerifier = Self.verifier(role: "host", secret: made.hostSecret)
            guard let raw = Self.fromBase64URL(challenge), let work = await Task.detached(priority: .userInitiated, operation: {
                Self.solve(challenge: raw, appVerifier: appVerifier, hostVerifier: hostVerifier, difficulty: difficulty)
            }).value else { throw CancellationError() }
            made.work = Self.base64URL(work); try writePending(made)
            pending = made
        }
        guard let pending, let work = pending.work, let challenge = Self.fromBase64URL(pending.challenge) else { throw Failure.invalidAnswer }
        let appVerifier = Self.verifier(role: "app", secret: pending.appSecret), hostVerifier = Self.verifier(role: "host", secret: pending.hostSecret)
        let request = try StudioPairingV3.canonical(["app_verifier": appVerifier, "challenge": pending.challenge, "client": Self.client,
            "host_verifier": hostVerifier, "kind": "studio_enroll", "schema_version": 1, "work": work] as [String: Any])
        let (status, headers, body) = try await exchange(method: "POST", path: "/studio/v3/enroll", body: request)
        try checkStatus(status, headers: headers)
        guard status == 200 || status == 201,
              let value = try? StudioPairingV3.object(body, keys: ["app_username", "host_username", "idle_expiry_days", "kind", "route", "schema_version"]),
              value["kind"] as? String == "studio_relay_route", StudioPairingV3.integer(value["schema_version"]) == 1 else { throw Failure.invalidAnswer }
        // The route is the challenge's; the relay cannot pick another (F8a).
        let route = Self.route(challenge: challenge)
        guard value["route"] as? String == route, value["app_username"] as? String == "sr3a-" + route,
              value["host_username"] as? String == "sr3h-" + route else { deletePending(); throw Failure.invalidAnswer }
        return try StudioPairingV3.canonical(["schema_version": 2, "kind": "studio_remote_activation", "activation_id": newID(),
            "proxy_host": CompanionRelayAddress.proxyHost(base), "app_username": "sr3a-" + route, "app_secret": pending.appSecret,
            "host_username": "sr3h-" + route, "host_secret": pending.hostSecret, "remote_protocol": 3] as [String: Any])
    }

    /// After `prepare-identity` stored the activation, the pending secrets go.
    func finish() { deletePending() }

    private func checkStatus(_ status: Int, headers: [String: String]) throws {
        switch status {
        case 200, 201, 204: return
        case 429, 503: throw Failure.retryLater(headers["retry-after"].flatMap(TimeInterval.init).map { min(max($0, 10), 86_400) })
        case 400, 403, 413, 415: throw Failure.refused
        case 409: throw Failure.refused
        default: throw Failure.retryLater(nil)
        }
    }

    private func exchange(method: String, path: String, body: Data?, authorization: String? = nil) async throws -> (Int, [String: String], Data) {
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else { throw Failure.invalidAnswer }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = method; request.httpShouldHandleCookies = false
        if let body { request.httpBody = body; request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        do { let answer = try await http.send(request); return (answer.status, answer.headers, answer.body) }
        catch is CancellationError { throw CancellationError() }
        catch let failure as Failure { throw failure }
        catch { throw Failure.offline }
    }

    // MARK: Route check (§4.3, review relay #2)

    /// GET /studio/v3/route with the host credential: 204 fine, 410 gone. Only for sr3h- hosts.
    func routeStatus(hostUsername: String, hostSecret: String) async -> RouteStatus {
        guard hostUsername.range(of: "^sr3h-[a-z2-7]{26}$", options: .regularExpression) != nil, LinkJSON.isHex(hostSecret, count: 64) else { return .unknown }
        let authorization = "Basic " + Data((hostUsername + ":" + hostSecret).utf8).base64EncodedString()
        guard let (status, _, _) = try? await exchange(method: "GET", path: "/studio/v3/route", body: nil, authorization: authorization) else { return .unknown }
        switch status {
        case 204: return .ok
        case 410: return .gone
        case 401: return .unauthorized
        default: return .unknown
        }
    }

    // MARK: Pending file

    private var pendingURL: URL { privateDirectory.appendingPathComponent(Self.pendingName) }

    private func ensureDirectory() throws {
        var info = stat()
        if lstat(privateDirectory.path, &info) != 0 {
            try FileManager.default.createDirectory(at: privateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard lstat(privateDirectory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o700 else { throw Failure.invalidAnswer }
    }

    private func writePending(_ pending: Pending) throws {
        try ensureDirectory()
        var value: [String: Any] = ["schema_version": 1, "challenge": pending.challenge, "app_secret": pending.appSecret,
                                    "host_secret": pending.hostSecret, "created": pending.created]
        if let work = pending.work { value["work"] = work }
        let data = try StudioPairingV3.canonical(value)
        let temporary = privateDirectory.appendingPathComponent(".pending-" + UUID().uuidString)
        try CompanionSetupFiles.writeNew(data, to: temporary)
        guard rename(temporary.path, pendingURL.path) == 0 else { unlink(temporary.path); throw Failure.invalidAnswer }
    }

    private func loadPending() throws -> Pending? {
        guard FileManager.default.fileExists(atPath: pendingURL.path) else { return nil }
        guard let raw = try? CompanionSetupFiles.read(pendingURL.path, maximum: 4096),
              let value = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let challenge = value["challenge"] as? String, let app = value["app_secret"] as? String, let host = value["host_secret"] as? String,
              LinkJSON.isHex(app, count: 64), LinkJSON.isHex(host, count: 64), let created = StudioPairingV3.integer(value["created"]) else {
            deletePending(); return nil
        }
        guard now().timeIntervalSince1970 - Double(created) < Self.pendingLifetime else { deletePending(); return nil }
        // Written before the work was solved, and the window closed or crashed then: nothing
        // was sent with these secrets, so start over instead of refusing for 10 minutes (F8b).
        guard let work = value["work"] as? String else { deletePending(); return nil }
        return Pending(challenge: challenge, appSecret: app, hostSecret: host, work: work, created: created)
    }

    /// At the next start, a pending file older than the challenge's 10 minutes is useless.
    func removeStalePending() throws { _ = try loadPending() }

    func deletePending() { unlink(pendingURL.path) }
    var pendingExists: Bool { FileManager.default.fileExists(atPath: pendingURL.path) }
}
