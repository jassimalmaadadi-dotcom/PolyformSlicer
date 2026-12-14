import CryptoKit
import Foundation

enum StudioCompanionUpgradePlatform: String, Sendable {
    case mac, windows

    fileprivate var feedName: String { self == .mac ? "macos-arm64" : "windows-x64" }
}

/// Only called after the paired, idle Companion has been identified as eligible.
/// A signed update ZIP alone does not establish that the public installer is live.
actor StudioCompanionReleaseGate {
    static let shared = StudioCompanionReleaseGate()
    private static let base = "https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/"
    private static let indexLimit = 16 * 1024
    private static let archiveLimit = 512 * 1024 * 1024

    typealias Fetch = @Sendable (URLRequest, Int) async throws -> (HTTPURLResponse, Data)
    private let fetch: Fetch
    private let now: @Sendable () -> Date
    private let pin: Data
    private let defaults: UserDefaults?
    private var highest: [StudioCompanionUpgradePlatform: Data] = [:]
    private var pending: [StudioCompanionUpgradePlatform: Task<Offer?, Never>] = [:]
    private var cooldown: [StudioCompanionUpgradePlatform: (checked: Date, until: Date)] = [:]

    private init() {
        // Public X9.63 point from controller/update_trust.py. Never accept a key from the network.
        pin = Data(base64Encoded: "BL8ijYWOq5xfcgKn1Q6VGmpSAkbqAJXtB0oszFgjPdsTnTOxCdEDQhlseCL0NzwdD7hVaX5gCTbTketZbwIvtoM=") ?? Data()
        defaults = .standard
        now = { Date() }
        fetch = { try await Transport.read($0, limit: $1) }
    }

    // Isolated offline checks never access the production rollback record.
    init(pin: Data, now: @escaping @Sendable () -> Date, fetch: @escaping Fetch) {
        self.pin = pin
        self.now = now
        self.fetch = fetch
        defaults = nil
    }

    func isAvailable(for platform: StudioCompanionUpgradePlatform) async -> Bool {
        guard !Task.isCancelled else { return false }
        let time = now()
        if let retry = cooldown[platform], retry.checked <= time, time < retry.until { return false }
        // Only concurrent callers can share a proof. Cancelling any participant
        // invalidates that attempt, even if the transport finishes successfully.
        let task = pending[platform] ?? Task { await self.refresh(platform) }
        pending[platform] = task
        let offer = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled, !task.isCancelled, let offer else { return false }
        return offer.current(at: now())
    }

    private func refresh(_ platform: StudioCompanionUpgradePlatform) async -> Offer? {
        defer { pending[platform] = nil }
        let offer = try? await check(platform)
        let checked = now()
        // A later presentation must recheck the index, link and installer.
        // Briefly deny retries after interruptions instead of caching a success.
        let available = offer?.current(at: checked) == true
        cooldown[platform] = (checked, checked.addingTimeInterval(available || Task.isCancelled ? 10 : 900))
        return available && !Task.isCancelled ? offer : nil
    }

    private func check(_ platform: StudioCompanionUpgradePlatform) async throws -> Offer? {
        let index = URL(string: Self.base + "companion-updates-v1/\(platform.feedName).json")!
        let (_, raw) = try await request(index, limit: Self.indexLimit)
        guard let offer = Offer(raw, platform: platform, pin: pin), offer.current(at: now()) else { return nil }

        // Remember even an interrupted check. An expired, authentic offer can still prevent rollback.
        let key = "StudioCompanionReleaseFloor.v1." + platform.rawValue
        if let prior = highest[platform] ?? defaults?.data(forKey: key) {
            guard let old = Offer(prior, platform: platform, pin: pin),
                  offer.version > old.version || (offer.version == old.version &&
                    offer.digest == old.digest && offer.issued >= old.issued) else { return nil }
        }
        highest[platform] = raw
        if defaults?.data(forKey: key) != raw { defaults?.set(raw, forKey: key) }

        let (page, html) = try await request(StudioCompanionDownload.url, limit: 512 * 1024)
        guard page.mimeType == "text/html", offer.linked(in: html) else { return nil }
        // HEAD stays HEAD across GitHub redirects. Never fetch installer contents.
        let (asset, _) = try await request(offer.installer, limit: 0)
        guard let size = asset.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init),
              (1...Self.archiveLimit).contains(size), platform != .mac || size == offer.size,
              let mime = asset.mimeType, ["application/octet-stream", "application/zip", "application/x-zip-compressed",
                  "application/x-msdownload", "application/x-msdos-program", "application/vnd.microsoft.portable-executable"].contains(mime)
        else { return nil }
        return offer
    }

    private struct Offer {
        let version: (Int, Int)
        let issued, expires: Date
        let digest: String
        let size: Int
        let installer: URL

        func current(at time: Date) -> Bool { issued <= time.addingTimeInterval(300) && time < expires }

        init?(_ raw: Data, platform: StudioCompanionUpgradePlatform, pin: Data) {
            // Verify the exact bytes emitted by scripts/release/companion_update.swift before parsing them.
            guard raw.count <= indexLimit, let envelope = Self.object(raw, fields: 2),
                  let encoded = envelope["manifest"] as? String, let body = Data(base64Encoded: encoded),
                  let proof = envelope["signature"] as? String, let der = Data(base64Encoded: proof),
                  let signature = try? P256.Signing.ECDSASignature(derRepresentation: der),
                  let key = try? P256.Signing.PublicKey(x963Representation: pin), key.isValidSignature(signature, for: body),
                  let m = Self.object(body, fields: 9),
                  m["schema"] as? String == "polyform-slicer-companion-update-v1",
                  m["channel"] as? String == "stable", m["platform"] as? String == platform.feedName,
                  let build = m["build"] as? String, let tag = m["tag"] as? String,
                  Self.matches(tag, #"v[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}-companion\.[1-9][0-9]{0,11}"#),
                  let digest = m["sha256"] as? String, Self.matches(digest, #"[0-9a-f]{64}"#),
                  let size = Self.integer(m["size"]), (1...archiveLimit).contains(size),
                  let issued = Self.integer(m["issued"]), let expires = Self.integer(m["expires"]),
                  issued >= 0, expires > issued, expires - issued <= 30 * 86400 else { return nil }
            let name: String
            switch platform {
            case .mac:
                guard Self.matches(build, #"[1-9][0-9]{0,8}"#), let number = Int(build), number >= 31 else { return nil }
                version = (number, 0)
                name = "Polyform-Slicer-Companion-macOS-arm64-build\(build).zip"
            case .windows:
                guard Self.matches(build, #"[1-9][0-9]{0,5}\.(0|[1-9][0-9]{0,5})"#),
                      tag.hasSuffix("." + build.replacingOccurrences(of: ".", with: "")) else { return nil }
                let parts = build.split(separator: ".").compactMap { Int($0) }
                guard parts.count == 2, (parts[0], parts[1]) >= (124, 76) else { return nil }
                version = (parts[0], parts[1])
                name = "Polyform-Slicer-Companion-Windows-x64-Setup.exe"
            }
            guard let url = URL(string: base + tag + "/" + name) else { return nil }
            installer = url
            self.digest = digest
            self.size = size
            self.issued = Date(timeIntervalSince1970: TimeInterval(issued))
            self.expires = Date(timeIntervalSince1970: TimeInterval(expires))
        }

        private static func object(_ data: Data, fields: Int) -> [String: Any]? {
            // Both schemas are flat ASCII and no legal string contains a colon. Count before
            // decoding as well, since JSONSerialization silently merges duplicate keys.
            guard data.allSatisfy({ $0 > 0 && $0 < 128 }), data.filter({ $0 == 58 }).count == fields,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object.count == fields else { return nil }
            return object
        }

        private static func integer(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(number) else { return nil }
            return Int(number.stringValue)
        }

        private static func matches(_ value: String, _ pattern: String) -> Bool {
            value.range(of: pattern, options: .regularExpression) == value.startIndex..<value.endIndex
        }

        func linked(in data: Data) -> Bool {
            guard let html = String(data: data, encoding: .utf8) else { return false }
            let visible = html.replacingOccurrences(
                of: #"(?is)<!--.*?(?:-->|$)|<(script|style|template)\b[^>]*>.*?(?:</\1\s*>|$)"#,
                with: "", options: .regularExpression)
            // Match a literal href, never a URL in text, data-href, a tracking URL or another repository.
            let pattern = #"(?i:<a)(?=\s)(?:[^"'><]|"[^"]*"|'[^']*')*?\s(?i:href)\s*=\s*(["'])"#
                + NSRegularExpression.escapedPattern(for: installer.absoluteString) + #"\1(?=\s|>)"#
            return visible.range(of: pattern, options: .regularExpression) != nil
        }
    }

    private func request(_ initial: URL, limit: Int) async throws -> (HTTPURLResponse, Data) {
        var url = initial
        for hop in 0...2 {
            try Task.checkCancellation()
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            request.httpMethod = limit == 0 ? "HEAD" : "GET"
            request.setValue("PolyformSlicer", forHTTPHeaderField: "User-Agent")
            request.setValue("*", forHTTPHeaderField: "Accept-Language")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let (http, body) = try await fetch(request, limit)
            try Task.checkCancellation()
            guard http.url == url, body.count <= limit else { break }
            if [301, 302, 303, 307, 308].contains(http.statusCode) {
                guard initial.host == "github.com", hop < 2,
                      let path = http.value(forHTTPHeaderField: "Location"), path.utf8.count <= 8192,
                      path.utf8.allSatisfy({ (33...126).contains($0) }), !path.contains("\\"),
                      path.hasPrefix("https://release-assets.githubusercontent.com/") ||
                        path.hasPrefix("https://objects.githubusercontent.com/"),
                      let target = URL(string: path), target.fragment == nil else { break }
                url = target
                continue
            }
            guard http.statusCode == 200, limit == 0 || !body.isEmpty,
                  (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity" else { break }
            if limit > 0, let length = http.value(forHTTPHeaderField: "Content-Length"), Int(length) != body.count { break }
            return (http, body)
        }
        throw URLError(.badServerResponse)
    }

    private final class Transport: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                              ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }

        static func read(_ request: URLRequest, limit: Int) async throws -> (HTTPURLResponse, Data) {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.waitsForConnectivity = false
            config.timeoutIntervalForResource = 8
            let session = URLSession(configuration: config, delegate: Transport(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard limit > 0, http.statusCode == 200 else { return (http, Data()) }
            guard http.expectedContentLength <= limit else { throw URLError(.dataLengthExceedsMaximum) }
            var body = Data()
            for try await byte in bytes {
                guard body.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
                body.append(byte)
            }
            return (http, body)
        }
    }
}
