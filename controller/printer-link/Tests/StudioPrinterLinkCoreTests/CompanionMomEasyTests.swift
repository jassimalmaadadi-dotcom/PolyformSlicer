import AppKit
import Foundation
import Security
import XCTest
@testable import StudioPrinterLinkCore

/// An in-memory Keychain for the window's own item. Never touches a real Keychain.
final class MemoryKeychain {
    var items: [String: Data] = [:]
    var denied: Set<String> = []
    var failUpdate = false
    var corruptReadBack = false
    var queries: [[String: Any]] = []
    var deletes: [[String: Any]] = []
    var ops: OwnKeychain {
        OwnKeychain(add: { fields in
            self.queries.append(fields)
            let account = fields[kSecAttrAccount as String] as! String
            guard self.items[account] == nil else { return errSecDuplicateItem }
            self.items[account] = fields[kSecValueData as String] as? Data; return errSecSuccess
        }, copy: { query in
            self.queries.append(query)
            let account = query[kSecAttrAccount as String] as! String
            XCTAssertEqual(query[kSecUseAuthenticationUI as String] as? String, kSecUseAuthenticationUIFail as String)
            if self.denied.contains(account) { return (errSecInteractionNotAllowed, nil) }
            guard let value = self.items[account] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, self.corruptReadBack ? Data("other".utf8) : value)
        }, update: { query, attributes in
            self.queries.append(query)
            XCTAssertEqual(Set(attributes.keys), [kSecValueData as String], "Only the code changes")
            let account = query[kSecAttrAccount as String] as! String
            guard !self.failUpdate, self.items[account] != nil, !self.denied.contains(account) else { return errSecAuthFailed }
            self.items[account] = attributes[kSecValueData as String] as? Data; return errSecSuccess
        }, delete: { query in
            self.queries.append(query); self.deletes.append(query)
            let account = query[kSecAttrAccount as String] as! String
            if self.denied.contains(account) { return errSecInteractionNotAllowed }
            return self.items.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess
        })
    }
}

final class CompanionKeychainTests: XCTestCase {
    let serial = "SYNTHETIC12345"
    var legacy: String { LinkConfiguration(printerHost: "", serial: serial, keychainService: LinkConfiguration.keychainServiceBase, artifactsRoot: "").keychainAccount }

    func testCreateUnchangedReplacedInTheLegacyItem() {
        let keychain = MemoryKeychain()
        XCTAssertEqual(CredentialEnrollment.saveOrReplaceOwn(serial: serial, accessCode: Data("first-code".utf8), keychain: keychain.ops), .created)
        XCTAssertEqual(CredentialEnrollment.saveOrReplaceOwn(serial: serial, accessCode: Data("first-code".utf8), keychain: keychain.ops), .unchanged)
        XCTAssertEqual(CredentialEnrollment.saveOrReplaceOwn(serial: serial, accessCode: Data("second-code".utf8), keychain: keychain.ops), .replaced)
        XCTAssertEqual(keychain.items, [legacy: Data("second-code".utf8)])
        for query in keychain.queries {
            XCTAssertEqual(query[kSecAttrService as String] as? String, LinkConfiguration.keychainServiceBase)
            XCTAssertNil(query[kSecMatchLimit as String].flatMap { $0 as? String == (kSecMatchLimitAll as String) ? $0 : nil })
        }
    }

    func testUnreadableLegacyItemIsNeverTouchedAndGenerationTwoIsWritten() {
        let keychain = MemoryKeychain(); keychain.items[legacy] = Data("old-identity".utf8); keychain.denied = [legacy]
        XCTAssertEqual(CredentialEnrollment.saveOrReplaceOwn(serial: serial, accessCode: Data("new-code".utf8), keychain: keychain.ops), .created)
        XCTAssertEqual(keychain.items[legacy], Data("old-identity".utf8))
        XCTAssertEqual(keychain.items[legacy + "#2"], Data("new-code".utf8))
        XCTAssertEqual(CredentialEnrollment.saveOrReplaceOwn(serial: serial, accessCode: Data("newer".utf8), keychain: keychain.ops), .replaced)
        XCTAssertTrue(CredentialEnrollment.ownCodeReadable(serial: serial, keychain: keychain.ops))
        XCTAssertTrue(CredentialEnrollment.ownCodeEquals(serial: serial, code: Data("newer".utf8), keychain: keychain.ops))
    }

    func testAReadableLegacyItemAlsoRefreshesAStaleGenerationTwoCopy() {
        let keychain = MemoryKeychain(); keychain.items[legacy] = Data("old".utf8); keychain.items[legacy + "#2"] = Data("stale".utf8)
        XCTAssertEqual(CredentialEnrollment.saveOrReplaceOwn(serial: serial, accessCode: Data("fresh".utf8), keychain: keychain.ops), .replaced)
        XCTAssertEqual(keychain.items, [legacy: Data("fresh".utf8), legacy + "#2": Data("fresh".utf8)])
    }

    func testFailuresAndReadBackMismatch() {
        let keychain = MemoryKeychain(); keychain.items[legacy] = Data("old".utf8); keychain.failUpdate = true
        XCTAssertEqual(CredentialEnrollment.saveOrReplaceOwn(serial: serial, accessCode: Data("new".utf8), keychain: keychain.ops), .unavailable)
        XCTAssertEqual(keychain.items[legacy], Data("old".utf8))
        let other = MemoryKeychain(); other.corruptReadBack = true
        XCTAssertEqual(CredentialEnrollment.saveOrReplaceOwn(serial: serial, accessCode: Data("new".utf8), keychain: other.ops), .savedButUnreadable)
        let both = MemoryKeychain(); both.denied = [legacy, legacy + "#2"]
        XCTAssertEqual(CredentialEnrollment.saveOrReplaceOwn(serial: serial, accessCode: Data("new".utf8), keychain: both.ops), .unavailable)
        XCTAssertFalse(CredentialEnrollment.ownCodeReadable(serial: serial, keychain: both.ops))
        for (serial, code) in [("bad serial", Data("x".utf8)), (self.serial, Data()), (self.serial, Data("a\nb".utf8))] {
            let untouched = MemoryKeychain()
            XCTAssertEqual(CredentialEnrollment.saveOrReplaceOwn(serial: serial, accessCode: code, keychain: untouched.ops), .invalidInput)
            XCTAssertTrue(untouched.queries.isEmpty)
        }
    }

    func testDeleteOwnUsesExactQueriesForBothGenerations() {
        let keychain = MemoryKeychain(); keychain.items = [legacy: Data("a".utf8), legacy + "#2": Data("b".utf8), "other-account": Data("c".utf8)]
        XCTAssertTrue(CredentialEnrollment.deleteOwn(serial: serial, keychain: keychain.ops))
        XCTAssertEqual(keychain.items, ["other-account": Data("c".utf8)])
        XCTAssertEqual(keychain.deletes.count, 2)
        for query in keychain.deletes {
            // Exact service and account, and never a prompt.
            XCTAssertEqual(Set(query.keys), [kSecClass as String, kSecAttrService as String, kSecAttrAccount as String, kSecUseAuthenticationUI as String])
            XCTAssertEqual(query[kSecUseAuthenticationUI as String] as? String, kSecUseAuthenticationUIFail as String)
            XCTAssertEqual(query[kSecAttrService as String] as? String, LinkConfiguration.keychainServiceBase)
        }
        XCTAssertFalse(CredentialEnrollment.deleteOwn(serial: "bad serial", keychain: keychain.ops))
    }

    func testDeleteOwnNeverTouchesAnItemOfAnotherSigningIdentity() {
        // Review protocol #5: after the Developer ID switch (§5 M6) the legacy item is not this app's.
        let keychain = MemoryKeychain(); keychain.items = [legacy: Data("old-identity".utf8), legacy + "#2": Data("current".utf8)]
        keychain.denied = [legacy]
        XCTAssertFalse(CredentialEnrollment.deleteOwn(serial: serial, keychain: keychain.ops), "An item stays")
        XCTAssertEqual(keychain.items, [legacy: Data("old-identity".utf8)])
        XCTAssertEqual(keychain.deletes.map { $0[kSecAttrAccount as String] as? String }, [legacy + "#2"], "No delete is even tried on it")
        let none = MemoryKeychain()
        XCTAssertTrue(CredentialEnrollment.deleteOwn(serial: serial, keychain: none.ops)); XCTAssertTrue(none.deletes.isEmpty)
    }

    func testHelperReadsLegacyFirstThenGenerationTwo() throws {
        var asked: [String] = []
        let provider = KeychainCredentialProvider(copy: { query in
            let account = query[kSecAttrAccount as String] as! String; asked.append(account)
            XCTAssertEqual(query[kSecUseAuthenticationUI as String] as? String, kSecUseAuthenticationUIFail as String)
            return account.hasSuffix("#2") ? (errSecSuccess, Data("second".utf8)) : (errSecInteractionNotAllowed, nil)
        })
        XCTAssertEqual(try provider.readAccessCode(service: LinkConfiguration.keychainServiceBase, account: legacy), Data("second".utf8))
        XCTAssertEqual(asked, [legacy, legacy + "#2"])
        let none = KeychainCredentialProvider(copy: { _ in (errSecItemNotFound, nil) })
        XCTAssertThrowsError(try none.readAccessCode(service: LinkConfiguration.keychainServiceBase, account: legacy))
    }
}

/// A scripted relay. Requests and answers stay in memory.
final class FakeRelay: CompanionHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [(Int, [String: String], Data)] = []
    private(set) var requests: [URLRequest] = []
    var offline = false
    func queue(_ status: Int, _ body: Any? = nil, headers: [String: String] = [:]) {
        let data = body.map { try! JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]) } ?? Data()
        lock.lock(); answers.append((status, headers, data)); lock.unlock()
    }
    func send(_ request: URLRequest) async throws -> (status: Int, headers: [String: String], body: Data) {
        try next(request)
    }
    private func next(_ request: URLRequest) throws -> (status: Int, headers: [String: String], body: Data) {
        lock.lock(); defer { lock.unlock() }
        requests.append(request)
        if offline { throw URLError(.notConnectedToInternet) }
        guard !answers.isEmpty else { throw URLError(.timedOut) }
        let answer = answers.removeFirst(); return (answer.0, answer.1, answer.2)
    }
}

final class CompanionRelayEnrollmentTests: XCTestCase {
    var golden: [String: Any] = [:]
    var directory: URL!
    override func setUpWithError() throws {
        golden = try PairingV3GoldenTests.golden("relay-enroll-golden.json")
        directory = studioTestTemporaryDirectory.appendingPathComponent("relay-enroll-" + UUID().uuidString).appendingPathComponent("private")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }

    func testSharedVectorVerifiersRouteAndWork() {
        let challenge = PairingV3GoldenTests.hex(golden["challenge"])
        XCTAssertEqual(CompanionRelayEnrollment.verifier(role: "app", secret: golden["app_secret"] as! String), golden["app_verifier"] as? String)
        XCTAssertEqual(CompanionRelayEnrollment.verifier(role: "host", secret: golden["host_secret"] as! String), golden["host_verifier"] as? String)
        XCTAssertEqual(CompanionRelayEnrollment.route(challenge: challenge), golden["route"] as? String)
        XCTAssertEqual(CompanionRelayEnrollment.fromBase64URL(golden["challenge_b64url"] as! String), challenge)
        let digest = CompanionRelayEnrollment.workDigest(challenge: challenge, work: PairingV3GoldenTests.hex(golden["work"]),
            appVerifier: golden["app_verifier"] as! String, hostVerifier: golden["host_verifier"] as! String)
        XCTAssertEqual(digest, PairingV3GoldenTests.hex(golden["work_digest"]))
        // The solver finds the same first solution as the independent Python one.
        let work = CompanionRelayEnrollment.solve(challenge: challenge, appVerifier: golden["app_verifier"] as! String,
                                                  hostVerifier: golden["host_verifier"] as! String, difficulty: golden["difficulty"] as! Int, cancelled: { false })
        XCTAssertEqual(work, PairingV3GoldenTests.hex(golden["work"]))
    }

    func enrollment(_ relay: FakeRelay) -> CompanionRelayEnrollment {
        var value = CompanionRelayEnrollment(base: URL(string: "https://relay.example.com")!, http: relay, privateDirectory: directory)
        final class Counter: @unchecked Sendable { let lock = NSLock(); var value = 0
            func next() -> UInt8 { lock.lock(); defer { lock.unlock() }; value += 1; return UInt8(value) } }
        let counter = Counter()
        value.random = { count in Data(repeating: counter.next(), count: count) }
        value.newID = { "00000000-0000-4000-8000-000000000001" }
        return value
    }
    func challenge(_ raw: Data = Data(repeating: 7, count: 48), difficulty: Int = 16) -> [String: Any] {
        ["challenge": CompanionRelayEnrollment.base64URL(raw), "difficulty": difficulty, "expires_in": 600, "kind": "studio_enroll_challenge", "schema_version": 1]
    }
    func route(_ raw: Data = Data(repeating: 7, count: 48)) -> [String: Any] {
        let route = CompanionRelayEnrollment.route(challenge: raw)
        return ["app_username": "sr3a-" + route, "host_username": "sr3h-" + route, "idle_expiry_days": 400, "kind": "studio_relay_route", "route": route, "schema_version": 1]
    }

    func testEnrollSendsOnlyVerifiersAndBuildsTheActivation() async throws {
        let relay = FakeRelay(); relay.queue(200, challenge()); relay.queue(201, route())
        let value = enrollment(relay)
        let activation = try await value.enroll()
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: activation) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["schema_version", "kind", "activation_id", "proxy_host", "app_username", "app_secret", "host_username", "host_secret", "remote_protocol"])
        XCTAssertEqual(object["proxy_host"] as? String, "relay.example.com"); XCTAssertEqual(object["remote_protocol"] as? Int, 3)
        XCTAssertTrue((object["host_username"] as! String).hasPrefix("sr3h-"))
        let post = try XCTUnwrap(relay.requests.last); XCTAssertEqual(post.httpMethod, "POST")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: post.httpBody!) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["app_verifier", "challenge", "client", "host_verifier", "kind", "schema_version", "work"])
        let bodyText = String(decoding: post.httpBody!, as: UTF8.self)
        XCTAssertFalse(bodyText.contains(object["app_secret"] as! String)); XCTAssertFalse(bodyText.contains(object["host_secret"] as! String))
        XCTAssertEqual(body["app_verifier"] as? String, CompanionRelayEnrollment.verifier(role: "app", secret: object["app_secret"] as! String))
        let work = try XCTUnwrap(CompanionRelayEnrollment.fromBase64URL(body["work"] as! String))
        XCTAssertGreaterThanOrEqual(CompanionRelayEnrollment.leadingZeroBits(CompanionRelayEnrollment.workDigest(challenge: Data(repeating: 7, count: 48), work: work,
            appVerifier: body["app_verifier"] as! String, hostVerifier: body["host_verifier"] as! String)), 16)
        // The pending secrets stay until the activation is stored, then go.
        XCTAssertTrue(value.pendingExists); value.finish(); XCTAssertFalse(value.pendingExists)
        let mode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)
    }

    func testAnswerForAnotherRouteIsRefused() async throws {
        let relay = FakeRelay(); relay.queue(200, challenge())
        var wrong = route(); wrong["route"] = String(repeating: "a", count: 26); wrong["host_username"] = "sr3h-" + String(repeating: "a", count: 26)
        relay.queue(201, wrong)
        let value = enrollment(relay)
        do { _ = try await value.enroll(); XCTFail("must refuse") } catch let error as CompanionRelayEnrollment.Failure { XCTAssertEqual(error, .invalidAnswer) }
        XCTAssertFalse(value.pendingExists)
    }

    func testStatusMappingRetryAndNoSecretInErrors() async throws {
        let busy = FakeRelay(); busy.queue(429, headers: ["retry-after": "120"])
        do { _ = try await enrollment(busy).enroll(); XCTFail() } catch { XCTAssertEqual(error as? CompanionRelayEnrollment.Failure, .retryLater(120)) }
        let off = FakeRelay(); off.queue(503)
        do { _ = try await enrollment(off).enroll(); XCTFail() } catch { XCTAssertEqual(error as? CompanionRelayEnrollment.Failure, .retryLater(nil)) }
        let offline = FakeRelay(); offline.offline = true
        do { _ = try await enrollment(offline).enroll(); XCTFail() } catch { XCTAssertEqual(error as? CompanionRelayEnrollment.Failure, .offline) }
        // 409 once: one new challenge; a second final refusal keeps nothing.
        let expired = FakeRelay(); expired.queue(200, challenge()); expired.queue(409); expired.queue(200, challenge(Data(repeating: 9, count: 48))); expired.queue(409)
        let value = enrollment(expired)
        do { _ = try await value.enroll(); XCTFail() } catch {
            XCTAssertEqual(error as? CompanionRelayEnrollment.Failure, .refused)
            XCTAssertFalse(String(describing: error).contains("secret"))
        }
        XCTAssertEqual(expired.requests.count, 4); XCTAssertFalse(value.pendingExists)
    }

    func testRetryAfterACrashReusesThePendingSecretsAndWork() async throws {
        let first = FakeRelay(); first.queue(200, challenge()); first.queue(503)
        let value = enrollment(first)
        do { _ = try await value.enroll() } catch {}
        XCTAssertTrue(value.pendingExists)
        let firstPost = try XCTUnwrap(first.requests.last?.httpBody)
        let second = FakeRelay(); second.queue(200, route())
        var again = enrollment(second); again.random = { _ in XCTFail("no new secrets"); return Data(count: 32) }
        _ = try await again.enroll()
        XCTAssertEqual(second.requests.count, 1, "No new challenge: the same POST again")
        XCTAssertEqual(second.requests[0].httpBody, firstPost)
    }

    func testAPendingFileWrittenBeforeTheWorkStartsOver() async throws {
        // Review relay #5a: the window closed while solving; nothing was sent with these secrets.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stale = try StudioPairingV3.canonical(["schema_version": 1, "challenge": CompanionRelayEnrollment.base64URL(Data(repeating: 3, count: 48)),
            "app_secret": String(repeating: "1", count: 64), "host_secret": String(repeating: "2", count: 64),
            "created": Int(Date().timeIntervalSince1970)] as [String: Any])
        XCTAssertTrue(FileManager.default.createFile(atPath: directory.appendingPathComponent(CompanionRelayEnrollment.pendingName).path,
                                                     contents: stale, attributes: [.posixPermissions: 0o600]))
        let relay = FakeRelay(); relay.queue(200, challenge()); relay.queue(201, route())
        let activation = try await enrollment(relay).enroll()
        XCTAssertEqual(relay.requests.first?.httpMethod, "GET", "A new challenge, not a refusal for 10 minutes")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: activation) as? [String: Any])
        XCTAssertNotEqual(object["app_secret"] as? String, String(repeating: "1", count: 64))
    }

    func testRouteCheck() async {
        let user = "sr3h-" + String(repeating: "b", count: 26), secret = String(repeating: "c", count: 64)
        for (status, expected) in [(204, CompanionRelayEnrollment.RouteStatus.ok), (410, .gone), (401, .unauthorized), (503, .unknown)] {
            let relay = FakeRelay(); relay.queue(status)
            let result = await enrollment(relay).routeStatus(hostUsername: user, hostSecret: secret)
            XCTAssertEqual(result, expected)
            XCTAssertEqual(relay.requests.first?.url?.path, "/studio/v3/route"); XCTAssertEqual(relay.requests.first?.httpMethod, "GET")
        }
        let owner = FakeRelay()
        let result = await enrollment(owner).routeStatus(hostUsername: "studio-host-" + String(repeating: "c", count: 24), hostSecret: secret)
        XCTAssertEqual(result, .unknown); XCTAssertTrue(owner.requests.isEmpty, "The owner's env route is never asked")
    }

    func testRelayAddressIsOneConfigValue() {
        XCTAssertEqual(CompanionRelayAddress.base(info: ["StudioRelayHost": "relay.example.com"], environment: [:])?.absoluteString, "https://relay.example.com")
        XCTAssertNil(CompanionRelayAddress.base(info: ["StudioRelayHost": "https://relay.example.com/x"], environment: [:]))
        XCTAssertNil(CompanionRelayAddress.base(info: [:], environment: [:]))
        let loopback = ["STUDIO_COMPANION_RELAY_OVERRIDE": "http://127.0.0.1:8787"]
        #if DEBUG
        XCTAssertEqual(CompanionRelayAddress.base(info: nil, environment: loopback)?.absoluteString, "http://127.0.0.1:8787")
        #else
        XCTAssertNil(CompanionRelayAddress.base(info: nil, environment: loopback))
        XCTAssertEqual(CompanionRelayAddress.base(info: ["StudioRelayHost": "relay.example.com"], environment: loopback)?.absoluteString,
                       "https://relay.example.com")
        #endif
        XCTAssertNil(CompanionRelayAddress.base(info: nil, environment: ["STUDIO_COMPANION_RELAY_OVERRIDE": "http://evil.example:8787"]))
    }
}

final class CompanionPrinterCheckTests: XCTestCase {
    func connack(_ code: UInt8) -> Data { Data([0x20, 0x02, 0x00, code]) }
    func suback(_ id: UInt16 = 1) -> Data { Data([0x90, 0x03, UInt8(id >> 8), UInt8(id & 0xff), 0x00]) }

    func run(_ script: @escaping (FakeChannel) -> Void, timeout: TimeInterval = 2) async -> CompanionPrinterCheck.Result {
        await CompanionPrinterCheck.run(host: "192.168.1.22", serial: Fixture.serial, accessCode: Data(Fixture.accessCode.utf8), timeout: timeout) { _, _, queue in
            let channel = FakeChannel()
            queue.asyncAfter(deadline: .now() + 0.05) { script(channel) }
            return channel
        }
    }

    func testAcceptedRefusedAndUnreachable() async {
        let accepted = await run { channel in
            channel.becomeReady(); channel.deliver(self.connack(0))
            // Answer the subscription with the id the session chose.
            var codec = StudioMQTTCodec(); var id: UInt16 = 1
            for chunk in channel.sent { for packet in (try? codec.append(chunk)) ?? [] where packet.type == 8 { id = UInt16(packet.body[0]) << 8 | UInt16(packet.body[1]) } }
            channel.deliver(self.suback(id))
        }
        XCTAssertEqual(accepted, .accepted)
        let refused = await run { channel in channel.becomeReady(); channel.deliver(self.connack(5)) }
        XCTAssertEqual(refused, .refused)
        let unreachable = await run { channel in channel.onState?(.failed("printer_unreachable")) }
        XCTAssertEqual(unreachable, .unreachable)
        let silent = await run({ _ in }, timeout: 0.3)
        XCTAssertEqual(silent, .unreachable)
    }

    func testBadInputNeverOpensAChannel() async {
        var opened = false
        let result = await CompanionPrinterCheck.run(host: "8.8.8.8", serial: Fixture.serial, accessCode: Data("x".utf8)) { _, _, _ in opened = true; return FakeChannel() }
        XCTAssertEqual(result, .refused); XCTAssertFalse(opened)
    }
}

final class CompanionNightEntryTests: XCTestCase {
    func testNightEntryIsExactAndNeverSelectsAStagedInterpreter() {
        let manifest = "/tmp/synthetic-user/Library/Application Support/Polyform Studio Companion/private/installation.json"
        XCTAssertEqual(CompanionUpdateEntry.request(["--companion-update", "--manifest", manifest]), manifest)
        for arguments in [["--companion-update"], ["--companion-update", "--manifest", "relative/private/installation.json"],
                          ["--companion-update", "--manifest", "/tmp/other.json"], ["--companion-update", "--manifest", manifest, "extra"],
                          ["--companion-service", "relay", "--manifest", manifest]] {
            XCTAssertNil(CompanionUpdateEntry.request(arguments), "\(arguments)")
        }
        XCTAssertEqual(CompanionUpdateEntry.nightArguments, ["-m", "controller.mac_update", "night"])
    }

    func testHostnameUsesTheBonjourLocalName() {
        XCTAssertEqual(FreshCompanionSetup.hostname(localHostName: { "Workshop-Mac" }), "workshop-mac.local")
        XCTAssertNil(FreshCompanionSetup.hostname(localHostName: { "router.example.net" }))
        XCTAssertNil(FreshCompanionSetup.hostname(localHostName: { nil }))
    }
}


@MainActor final class CompanionUpdateSettingsTests: XCTestCase {
    func testUpdateControlsCheckAndPersistWithoutInvokingInstallation() async throws {
        _ = NSApplication.shared
        var commands: [[String]] = []
        var enabled = true
        let updates = CompanionUpdates(build: "31") { args in
            commands.append(args)
            if args.last == "disable" { enabled = false }
            if args.last == "enable" { enabled = true }
            let result: [String: Any] = ["status": args.last == "check" ? "ready" : "settings", "build": "31",
                                         "offered": "32", "automatic": enabled, "printer_actions": 0]
            return (0, try JSONSerialization.data(withJSONObject: result))
        }
        let sheet = CompanionUpdatesSheet(updates)
        func settled() async {
            for _ in 0..<100 where !sheet.check.isEnabled { await Task.yield() }
            XCTAssertTrue(sheet.check.isEnabled)
        }
        XCTAssertTrue(sheet.alert.messageText.contains("Build 31"))
        XCTAssertEqual(sheet.check.title, "Check for Updates")
        XCTAssertEqual(sheet.automatic.accessibilityIdentifier(), "companion.automaticUpdates")
        XCTAssertEqual(sheet.check.accessibilityIdentifier(), "companion.checkForUpdates")
        XCTAssertGreaterThanOrEqual(sheet.check.frame.width, sheet.check.intrinsicContentSize.width)
        sheet.submit(.settings)
        await settled()
        XCTAssertEqual(sheet.automatic.state, .on)
        sheet.automatic.performClick(nil)
        await settled()
        XCTAssertEqual(sheet.automatic.state, .off)
        sheet.check.performClick(nil)
        await settled()
        XCTAssertTrue(sheet.status.stringValue.contains("Build 32"))
        XCTAssertTrue(sheet.status.stringValue.contains("off"))
        XCTAssertEqual(sheet.automatic.state, .off)
        sheet.automatic.performClick(nil)
        await settled()
        XCTAssertTrue(enabled)
        XCTAssertEqual(commands, ["settings", "disable", "check", "enable"].map { ["-m", "controller.mac_update", $0] })
    }

    func testUnavailablePostponedAndIncompleteResultsHaveDistinctNextSteps() async throws {
        for (outcome, advice) in [("unavailable", "Try again later"), ("busy", "prints"), ("window_open", "Quit"),
                                  ("recovery", "reopen"), ("rolled_back", "restored")] {
            let reply = CompanionUpdates.Reply(status: outcome, automatic: true, build: "31", offered: nil, printer_actions: 0)
            XCTAssertTrue(reply.message.contains(advice))
            XCTAssertFalse(reply.message.contains("internet"))
        }
    }

    func testMalformedOrStaleRepliesCannotIndicateSuccess() async throws {
        for bad in [["offered": "30"], ["build": "30"], ["status": "installed_unverified"],
                    ["printer_actions": 1], ["automatic": "yes"]] as [[String: Any]] {
            let updates = CompanionUpdates(build: "31") { _ in
                var reply: [String: Any] = ["status": "ready", "automatic": true, "printer_actions": 0,
                                            "build": "31", "offered": "32"]
                reply.merge(bad) { _, new in new }
                return (0, try JSONSerialization.data(withJSONObject: reply))
            }
            do { _ = try await updates.perform(.check); XCTFail("Unexpected update success") }
            catch { XCTAssertTrue(error is CompanionSetupError) }
        }
    }

    func testConnectionScreenOpensUpdatesWithoutPairing() throws {
        _ = NSApplication.shared
        var opened = 0
        var actions = CompanionScreenActions()
        actions.updates = { opened += 1 }
        let model = CompanionReadyScreen(status: .init(printer: .receivingUpdates, relay: .connected),
                                         printerName: "Test", serialSuffix: "1234", keepAwake: true)
        let view = CompanionScreenView.make(.ready(model), actions: actions)
        defer { CompanionScreenView.release(view) }
        view.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(view.descendant("companion.updates") as? NSButton)
        XCTAssertTrue(view.bounds.contains(button.convert(button.bounds, to: view)))
        button.performClick(nil)
        XCTAssertEqual(opened, 1)
    }
}
