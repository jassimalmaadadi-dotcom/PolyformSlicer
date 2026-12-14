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
    private var lastFleet: (serial: String, scope: String?, fleet: CompanionServiceStatus.Fleet)?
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

    var updates: CompanionUpdates? {
        guard FreshCompanionSetup.available, placeVerdict() == .ok,
              privateJSON("installation.json")?["app"] as? String == Bundle.main.bundleURL.path,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return nil }
        return CompanionUpdates(build: build) { arguments in
            try await FreshCompanionSetup.runInstaller(arguments, request: Data(), seconds: nil)
        }
    }

    var customerUpdate: CompanionCustomerUpdate? {
        guard FreshCompanionSetup.available, placeVerdict() == .anotherCopy,
              let path = privateJSON("installation.json")?["app"] as? String,
              path.hasPrefix("/") else { return nil }
        let current = URL(fileURLWithPath: path, isDirectory: true)
        guard CompanionAppLocation.check(bundle: current, home: home, installedApp: path) == .ok else { return nil }
        return CompanionCustomerUpdate(installed: current, candidate: Bundle.main.bundleURL) { arguments in
            // Inspection and application validate both packages. The inner
            // copier alone may take 900 s. Never kill an in-progress swap.
            try await FreshCompanionSetup.runInstaller(arguments, request: Data(), seconds: nil)
        }
    }

    func installedPayloadMatches() async -> Bool {
        let app = Bundle.main.bundleURL
        let helper = app.appendingPathComponent("Contents/MacOS/studio-printer-link").path
        guard let record = privateJSON("installation.json"),
              let seal = record["runtime_sha256"] as? String,
              let files = record["files"] as? [String: Any],
              let executable = files[helper] as? [String: Any],
              let digest = executable["sha256"] as? String else { return false }
        return await Task.detached(priority: .userInitiated) {
            CompanionCustomerUpdate.matchesInstallation(app: app, runtimeSeal: seal, executableSeal: digest)
        }.value
    }

    func legacyCompanionPresent() -> Bool {
        // Presence only, as fresh_install.reject_legacy; nothing is opened. It blocks a first install only.
        guard !exists("installation.json") else { return false }
        return [home.appendingPathComponent("Library/Application Support/Polyform Studio Controller"),
                home.appendingPathComponent("Library/LaunchAgents/com.polyform.studio.controller.plist")]
            .contains { var info = stat(); return lstat($0.path, &info) == 0 }
    }

    static func needsRecovery(journal: [String: Any], phase: String, app: URL) -> Bool {
        if phase != "committed" { return phase != "rolled_back" }
        // A committed update may have been interrupted before archiving the old
        // bundle. Only the installed app can finish this journaled operation.
        guard journal["customer_install"] != nil, journal["app"] as? String == app.path else { return false }
        let work = app.deletingLastPathComponent().appendingPathComponent(".studio-companion-update")
        var info = stat()
        return lstat(work.path, &info) == 0
    }

    func installState() -> CompanionInstallState {
        if let journal = privateJSON("update.json", maximum: 1 << 26), let phase = journal["phase"] as? String,
           Self.needsRecovery(journal: journal, phase: phase, app: Bundle.main.bundleURL) { return .updatePending }
        if exists("installation.json") {
            guard let context = privateJSON("Studio Companion Setup.json"), let printer = context["printer"] as? [String: Any],
                  let name = printer["name"] as? String, let host = printer["host"] as? String, let serial = printer["serial"] as? String,
                  let pin = context["certificate_sha256"] as? String, let app = privateJSON("installation.json")?["app"] as? String else { return .updatePending }
            return .installed(.init(printer: .init(name: name, host: host, serial: serial), certificateSHA256: pin, app: app))
        }
        return exists("activation.json") ? .identityOnly : .fresh
    }

    func computerName() -> String { (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Polyform Slicer Companion" }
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
            if Self.relayStatus(privateJSON("connector-health.json", maximum: 8192), now: now()) == .connected { return true }
            if seconds <= 0 { break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        } while Date() < deadline && !Task.isCancelled
        return false
    }

    func serviceStatus() async -> CompanionServiceStatus {
        let before = pairingScope()
        let response = await controllerProbe(path: "/v1/status")
        let scope = pairingScope()
        let responseScope = (response?["printer_fleet"] as? [String: Any])?["pairing_scope"] as? String
        let controller = before == scope && (responseScope == nil || responseScope == scope) ? response : nil
        var connector = privateJSON("connector-health.json", maximum: 8192)
        if let receiptScope = connector?["pairing_scope"] as? String {
            if receiptScope != scope { connector = nil }
        } else if scope != nil, let timestamp = Self.finiteNumber(connector?["updated"]) {
            // A build predating scoped tunnel receipts may have left a fresh
            // heartbeat from before "Sign Out All Devices" rotated the keys.
            let modified = try? privateDirectory.appendingPathComponent("gateway.json")
                .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if modified.map({ timestamp >= $0.timeIntervalSince1970 }) != true { connector = nil }
        }
        var status = Self.serviceStatus(controller: controller, connector: connector, now: now())
        if let scope {
            status.recoveries = recovery(response: controller, scope: scope)?.operations ?? []
            let record = privateJSON("further-printers.json")
            if record?["scope"] as? String == scope, Self.finiteNumber(record?["schema_version"]) == 3 {
                status.pairedDevices.formUnion(Self.deviceClasses(record?["paired_devices"]) ?? [])
            }
            for device in CompanionMobileDevice.allCases {
                let kind = device.rawValue.lowercased()
                let marker = privateJSON("paired-device-" + scope + "-" + kind + ".json", maximum: 1024)
                if Self.finiteNumber(marker?["schema_version"]) == 1, marker?["scope"] as? String == scope,
                   marker?["device_class"] as? String == kind { status.pairedDevices.insert(device) }
            }
            let known = status.pairedDevices.union(CompanionMobileDevice.allCases.filter {
                status.connection(to: $0) == .connected || status.connection(to: $0) == .disconnected
            })
            let history = privateJSON("pairing-history-" + scope + ".json", maximum: 1024)
            if let issued = Self.issuedCount(history, scope: scope) {
                status.pairingHistoryComplete = issued <= known.count
            }

        }
        let setup = privateJSON("Studio Companion Setup.json")?["printer"] as? [String: Any]
        if let fleet = status.fleet, let serial = setup?["serial"] as? String {
            lastFleet = (serial, scope, fleet.withoutLiveStatus)
        } else if controller?["ok"] as? Bool != true, let lastFleet,
                  lastFleet.serial == setup?["serial"] as? String, lastFleet.scope == scope {
            status.fleet = lastFleet.fleet
        } else {
            lastFleet = nil
        }
        return status
    }

    private func recovery(response: [String: Any]?, scope: String) -> CompanionLocalRecovery? {
        guard response?["ok"] as? Bool == true, let session = response?["session_id"] as? String,
              scope == pairingScope() else { return nil }
        return CompanionLocalRecovery.read(directory: privateDirectory, scope: scope, session: session, now: now())
    }

    func permitsPromotion(_ printer: CompanionPrinter) async -> Bool {
        let digest = StudioPairingV3.sha256Hex(Data(printer.serial.utf8))
        let directory = root.appendingPathComponent("state/printer-" + digest)
        var info = stat()
        if lstat(directory.path, &info) != 0 { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFDIR, let scope = pairingScope(),
              let snapshot = recovery(response: await controllerProbe(path: "/v1/status"), scope: scope) else { return false }
        return !snapshot.pending_blocked_printers.contains(digest)
    }

    func acknowledgeDetached(_ item: CompanionLocalRecovery.Item) async -> Bool {
        guard let scope = pairingScope(),
              let before = recovery(response: await controllerProbe(path: "/v1/status"), scope: scope),
              before.operations.contains(item), !Task.isCancelled else { return false }
        do { try before.submitChecked(item, in: privateDirectory) } catch { return false }
        guard let after = recovery(response: await controllerProbe(path: "/v1/status"), scope: scope) else { return false }
        return after.confirms(item, after: before)
    }

    var additionalPrinter: CompanionAdditionalPrinter? {
        CompanionAdditionalPrinter(directory: privateDirectory, pairingScope: { [weak self] in self?.pairingScope() })
    }

    private func pairingScope() -> String? {
        guard let secret = privateJSON("gateway.json")?["secret"] as? String, !secret.isEmpty else { return nil }
        let directKey = SHA256.hash(data: Data(("studio-direct-v1|" + secret).utf8))
        return CompanionSetupContext.digest(Data(directKey))
    }

    private static func issuedCount(_ history: [String: Any]?, scope: String) -> Int? {
        guard let history, Set(history.keys) == ["schema_version", "scope", "issued_count"],
              StudioPairingV3.integer(history["schema_version"]) == 1, history["scope"] as? String == scope,
              let count = StudioPairingV3.integer(history["issued_count"]), (0...2).contains(count) else { return nil }
        return count
    }

    /// V3's authenticated receipt confirms delivery without naming the device class.
    /// Count each release of credentials before it can reach the peer, even when
    /// its return receipt is lost. A legacy scope has no count and stays unknown.
    static func recordCredentialIssue(in directory: URL, scope: String) throws {
        guard CompanionSetupContext.isSHA(scope) else { throw CompanionSetupError.invalidContext }
        let history = directory.appendingPathComponent("pairing-history-" + scope + ".json")
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CompanionSetupError.writeUnavailable }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CompanionSetupError.writeUnavailable }
        defer { flock(fd, LOCK_UN) }
        var info = stat()
        if lstat(history.path, &info) != 0 {
            guard errno == ENOENT else { throw CompanionSetupError.writeUnavailable }
            return
        }
        let old = try CompanionSetupFiles.read(history.path, maximum: 1024)
        let value = try? JSONSerialization.jsonObject(with: old) as? [String: Any]
        // A missing or invalid historic count already makes pairing history unknown.
        guard let issued = issuedCount(value, scope: scope), issued < 2 else { return }
        let bytes = try JSONSerialization.data(withJSONObject: ["schema_version": 1, "scope": scope, "issued_count": issued + 1])
        let temporary = directory.appendingPathComponent(".pairing-issue-" + UUID().uuidString)
        try CompanionSetupFiles.writeNew(bytes, to: temporary)
        defer { _ = unlink(temporary.path) }
        guard rename(temporary.path, history.path) == 0 else { throw CompanionSetupError.writeUnavailable }
    }

    private static func deviceClasses(_ raw: Any?) -> Set<CompanionMobileDevice>? {
        guard let names = raw as? [String], Set(names).count == names.count,
              names.allSatisfy({ ["iphone", "ipad"].contains($0) }) else { return nil }
        return Set(CompanionMobileDevice.allCases.filter { names.contains($0.rawValue.lowercased()) })
    }

    static func serviceStatus(controller: [String: Any]?, connector: [String: Any]?, now: Date) -> CompanionServiceStatus {
        let printer: CompanionServiceStatus.Printer
        if let controller, controller["ok"] as? Bool == true {
            printer = hasCurrentPrinterReport(controller, now: now) ? .receivingUpdates : .waitingForUpdate
        } else {
            printer = .unknown
        }
        let rawFleet = controller?["ok"] as? Bool == true ? controller?["printer_fleet"] as? [String: Any] : nil
        let fleet = printerFleet(rawFleet)
        let paired = fleet == nil ? nil : deviceClasses(rawFleet?["paired_devices"])
        let history = rawFleet?["pairing_history_complete"] as? NSNumber
        let complete = paired != nil && history.map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } == true
        let http = controller?["ok"] as? Bool == true ? controller?["mobile_connections"] : nil
        let tunnel: Any?
        if let updated = finiteNumber(connector?["updated"]),
           (-2...10).contains(now.timeIntervalSince1970 - updated) {
            // A direct tunnel can carry the printer while the public relay is unavailable.
            // The gateway omits this field on shutdown. Stream counts carry no device class.
            tunnel = connector?["mobile_connections"]
        } else {
            tunnel = nil
        }
        func connection(_ device: CompanionMobileDevice) -> CompanionServiceStatus.Mobile {
            if fleet?.devices.contains(where: { $0.kind == device }) == true { return .connected }
            let key = device.rawValue.lowercased()
            let observations = [http, tunnel].compactMap { raw -> CompanionServiceStatus.Mobile? in
                guard let snapshot = raw as? [String: Any],
                      finiteNumber(snapshot["schema_version"]) == 1, finiteNumber(snapshot["expires_after_seconds"]) == 30,
                      let device = snapshot[key] as? [String: Any], let state = device["state"] as? String else { return nil }
                return CompanionServiceStatus.Mobile(rawValue: state)
            }
            if observations.contains(.connected) { return .connected }
            if observations.contains(.disconnected) { return .disconnected }
            return observations.contains(.unreported) ? .unreported : .unavailable
        }
        return CompanionServiceStatus(printer: printer, relay: relayStatus(connector, now: now),
                                      ipad: connection(.ipad), iphone: connection(.iphone), fleet: fleet, pairedDevices: paired ?? [], pairingHistoryComplete: complete)
    }

    private static func printerFleet(_ raw: Any?) -> CompanionServiceStatus.Fleet? {
        typealias Fleet = CompanionServiceStatus.Fleet
        guard let value = raw as? [String: Any], finiteNumber(value["schema_version"]) == 1,
              finiteNumber(value["expires_after_seconds"]) == 30,
              let printers = value["printers"] as? [[String: Any]],
              let devices = value["devices"] as? [[String: Any]] else { return nil }

        var ids = Set<String>()
        var members: [Fleet.Member] = []
        for printer in printers {
            guard let id = printer["id"] as? String, let host = printer["host"] as? String,
                  let name = printer["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  !id.isEmpty, !host.isEmpty, ids.insert(id).inserted else { continue }
            // Require native JSON booleans to advertise additional-printer support.
            let primary = printer["primary"] as? NSNumber
            let enabled = printer["print_files_enabled"] as? NSNumber
            let additional = primary.map { CFGetTypeID($0) == CFBooleanGetTypeID() && !$0.boolValue } == true
            let printFiles = enabled.flatMap { additional && CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil }
            members.append(.init(id: id, name: name, host: host,
                                 state: .init(rawValue: printer["state"] as? String ?? "") ?? .unknown,
                                 printFilesEnabled: printFiles))
        }

        var sessions = Set<UUID>()
        let selections = devices.compactMap { device -> Fleet.Device? in
            guard let kind = CompanionMobileDevice.allCases.first(where: { $0.rawValue.lowercased() == device["device_class"] as? String }),
                  let rawSession = device["session_id"] as? String, let session = UUID(uuidString: rawSession),
                  device["selected_printer_id"] is NSNull || device["selected_printer_id"] is String,
                  sessions.insert(session).inserted else { return nil }
            return .init(kind: kind, sessionID: session, selectedPrinterID: device["selected_printer_id"] as? String)
        }.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        return Fleet(printers: members, devices: selections)
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    private static func relayStatus(_ connector: [String: Any]?, now: Date) -> CompanionServiceStatus.Relay {
        guard let updated = connector?["updated"] as? Double, abs(now.timeIntervalSince1970 - updated) <= 45,
              let ready = connector?["ready"] as? Bool else { return .unknown }
        return ready ? .connected : .disconnected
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
        let scope = pairingScope()
        let exported = try await CompanionSetupPreparation.shared.run {
            let loaded = try CompanionSetupFiles.load(context)
            return try CompanionSetupExporter.data(loaded, read: CompanionSetupFiles.sealed, ownHelper: CompanionSetupFiles.ownHelper,
                credential: { try KeychainCredentialProvider().readAccessCode(service: $0, account: $1) },
                checkCancellation: { try Task.checkCancellation() })
        }
        guard pairingScope() == scope else { throw CompanionSetupError.changedInstallation }
        if let scope { try Self.recordCredentialIssue(in: privateDirectory, scope: scope) }
        return exported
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
