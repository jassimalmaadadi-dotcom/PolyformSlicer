import CryptoKit
import Darwin
import Foundation
import Security
import SystemConfiguration

/// The real Mac: the installed records, this app's own Keychain item, the
/// printer, the two services and the relay. Used only by the normal app entry.
@MainActor final class CompanionLiveEnvironment: CompanionSetupEnvironment {
    let root: URL
    let home: URL
    let installer: any CompanionInstalling
    private var privateDirectory: URL { root.appendingPathComponent("private") }

    init(root: URL = FreshCompanionSetup.root, home: URL = FileManager.default.homeDirectoryForCurrentUser,
         installer: any CompanionInstalling = FreshInstallerClient()) {
        self.root = root; self.home = home; self.installer = installer
    }

    private func privateJSON(_ name: String, maximum: Int = 65536) -> [String: Any]? {
        guard let raw = try? CompanionSetupFiles.read(privateDirectory.appendingPathComponent(name).path, maximum: maximum) else { return nil }
        return try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
    }
    private func exists(_ name: String) -> Bool {
        var info = stat()
        return lstat(privateDirectory.appendingPathComponent(name).path, &info) == 0
    }

    func placeVerdict() -> CompanionAppLocation.Verdict {
        CompanionAppLocation.check(bundle: Bundle.main.bundleURL, home: home, installedApp: privateJSON("installation.json")?["app"] as? String)
    }

    func legacyCompanionPresent() -> Bool {
        // Presence only, as fresh_install.reject_legacy; nothing is opened. It blocks a first install only.
        guard !exists("installation.json") else { return false }
        return [home.appendingPathComponent("Library/Application Support/Polyform Studio Controller"),
                home.appendingPathComponent("Library/LaunchAgents/com.polyform.studio.controller.plist")]
            .contains { var info = stat(); return lstat($0.path, &info) == 0 }
    }

    func installState() -> CompanionInstallState {
        if let journal = privateJSON("update.json", maximum: 1 << 26), let phase = journal["phase"] as? String,
           !["committed", "rolled_back"].contains(phase) { return .updatePending }
        if exists("installation.json") {
            guard let context = privateJSON("Studio Companion Setup.json"), let printer = context["printer"] as? [String: Any],
                  let name = printer["name"] as? String, let host = printer["host"] as? String, let serial = printer["serial"] as? String,
                  let pin = context["certificate_sha256"] as? String, let app = privateJSON("installation.json")?["app"] as? String else { return .updatePending }
            return .installed(.init(printer: .init(name: name, host: host, serial: serial), certificateSHA256: pin, app: app))
        }
        return exists("activation.json") ? .identityOnly : .fresh
    }

    func computerName() -> String { (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Studio Mac" }
    func hostname() -> String? { FreshCompanionSetup.hostname() }

    private func enrollment() throws -> CompanionRelayEnrollment {
        guard let base = CompanionRelayAddress.base(info: Bundle.main.infoDictionary, environment: ProcessInfo.processInfo.environment) else {
            throw CompanionRelayEnrollment.Failure.retryLater(nil)
        }
        return CompanionRelayEnrollment(base: base, http: CompanionURLSessionHTTP(), privateDirectory: privateDirectory)
    }
    func enroll() async throws -> Data { try await enrollment().enroll() }
    func enrollFinished() { (try? enrollment())?.finish() }
    func discardStaleEnrollment() { try? (try? enrollment())?.removeStalePending() }

    func routeStatus() async -> CompanionRelayEnrollment.RouteStatus {
        let credential: (String, String)?
        if let host = privateJSON("host.json"), let user = host["username"] as? String, let secret = host["secret"] as? String { credential = (user, secret) }
        else if let activation = privateJSON("activation.json", maximum: 8192), let user = activation["host_username"] as? String,
                let secret = activation["host_secret"] as? String { credential = (user, secret) }
        else { credential = nil }
        guard let credential, let enrollment = try? enrollment() else { return .unknown }
        return await enrollment.routeStatus(hostUsername: credential.0, hostSecret: credential.1)
    }

    func connectorReportsRouteGone() -> Bool { privateJSON("connector-health.json", maximum: 8192)?["route_gone"] as? Bool == true }

    func saveCode(serial: String, code: Data) -> SaveOutcome { CredentialEnrollment.saveOrReplaceOwn(serial: serial, accessCode: code) }
    func codeReadable(serial: String) -> Bool { CredentialEnrollment.ownCodeReadable(serial: serial) }
    func codeEquals(serial: String, code: Data) -> Bool { CredentialEnrollment.ownCodeEquals(serial: serial, code: code) }
    func deleteCode(serial: String) { CredentialEnrollment.deleteOwn(serial: serial) }

    func checkPrinter(host: String, serial: String, code: Data) async -> CompanionPrinterCheck.Result {
        await CompanionPrinterCheck.run(host: host, serial: serial, accessCode: code)
    }

    func kickstartController() async {
        // The report thread stops for good on a wrong code; a restart picks up the new one (§3.3).
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["kickstart", "-k", "gui/\(getuid())/org.polyform.Studio.Companion.native"]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try? process.run()
        await Task.detached { process.waitUntilExit() }.value
    }

    private func controllerProbe(path: String) async -> [String: Any]? {
        guard let manifest = privateJSON("installation.json"), let pin = manifest["certificate_pin"] as? String,
              let port = manifest["port"] as? Int, let config = privateJSON("controller.json", maximum: 4096),
              let token = config["bearer_token"] as? String, let url = URL(string: "https://127.0.0.1:\(port)\(path)") else { return nil }
        return await CompanionPinnedProbe.get(url, pin: pin, token: token)
    }

    func controllerHealthy(within seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if let value = await controllerProbe(path: "/v1/health"), value["ok"] as? Bool == true { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        } while Date() < deadline && !Task.isCancelled
        return false
    }

    func connectorReady(within seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if let value = privateJSON("connector-health.json", maximum: 8192), value["ready"] as? Bool == true,
               let updated = value["updated"] as? Double, abs(Date().timeIntervalSince1970 - updated) <= 45 { return true }
            if seconds <= 0 { break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        } while Date() < deadline && !Task.isCancelled
        return false
    }

    func serviceStatus() async -> CompanionServiceStatus {
        guard let status = await controllerProbe(path: "/v1/status"), status["ok"] as? Bool == true else {
            return .serviceUnavailable
        }
        guard Self.hasCurrentPrinterReport(status, now: now()) else { return .printerUnreachable }
        return await connectorReady(within: 0) ? .working : .awayOff
    }

    static func hasCurrentPrinterReport(_ status: [String: Any], now: Date) -> Bool {
        guard let worker = status["worker"] as? [String: Any], worker["connected"] as? Bool == true,
              let printer = status["printer"] as? [String: Any], let timestamp = printer["observed_at"] as? String,
              let observed = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(timestamp))
                          ?? (try? Date.ISO8601FormatStyle().parse(timestamp)) else { return false }
        // Match the controller's freshness window for printer reports.
        return (-5...30).contains(now.timeIntervalSince(observed))
    }

    func exportSetup() async throws -> Data {
        let context = privateDirectory.appendingPathComponent("Studio Companion Setup.json")
        return try await CompanionSetupPreparation.shared.run {
            let loaded = try CompanionSetupFiles.load(context)
            return try CompanionSetupExporter.data(loaded, read: CompanionSetupFiles.sealed, ownHelper: CompanionSetupFiles.ownHelper,
                credential: { try KeychainCredentialProvider().readAccessCode(service: $0, account: $1) },
                checkCancellation: { try Task.checkCancellation() })
        }
    }

    func makeServer() -> any CompanionPairingServing { StudioPairingServerV3() }

    var keepAwake: Bool {
        get { CompanionPowerPolicy.enabled(stored: UserDefaults.standard.object(forKey: CompanionPowerPolicy.defaultsKey)) }
        set { UserDefaults.standard.set(newValue, forKey: CompanionPowerPolicy.defaultsKey) }
    }
    func now() -> Date { Date() }
    func sleep(_ seconds: TimeInterval) async { try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) }
}

/// One HTTPS GET to this Mac's own controller, pinned to its certificate's exact bytes.
enum CompanionPinnedProbe {
    private final class Pin: NSObject, URLSessionDelegate {
        let pin: String
        init(pin: String) { self.pin = pin }
        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let trust = challenge.protectionSpace.serverTrust,
                  let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
                  CompanionSetupContext.digest(SecCertificateCopyData(leaf) as Data) == pin else {
                completionHandler(.cancelAuthenticationChallenge, nil); return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }
    }
    static func get(_ url: URL, pin: String, token: String) async -> [String: Any]? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5; configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration, delegate: Pin(pin: pin), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url); request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 1 << 20 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
