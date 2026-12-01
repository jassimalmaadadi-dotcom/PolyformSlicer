import Foundation
import Darwin
import Security

/// `studio-printer-link --companion-service controller|relay --manifest <installation.json>`.
///
/// The companion's two services are Python programs inside this app. Started by
/// launchd directly, macOS counts their local-network use as belonging to
/// "python3": an identity with no permission entry and no prompt, so the printer
/// could not be reached (seen on the first real install, 12 Nov 2026). Started
/// from here, this app is the responsible process, and the one "Studio
/// Companion" local-network permission covers the services and their helpers.
///
/// This process starts the service, passes a stop request on to it and returns
/// its exit status. It reads no configuration, credential or printer data.
enum CompanionService {
    static func request(_ arguments: [String]) -> (role: String, manifest: String)? {
        guard arguments.count == 4, arguments[0] == "--companion-service", ["controller", "relay"].contains(arguments[1]),
              arguments[2] == "--manifest", arguments[3].hasPrefix("/"), !arguments[3].utf8.contains(0) else { return nil }
        return (arguments[1], arguments[3])
    }
    static func serviceArguments(role: String, manifest: String) -> [String] {
        ["-m", "controller.server.native_server", "--manifest", manifest] + (role == "relay" ? ["--role", "relay"] : [])
    }
    /// The bundled interpreter named by the sealed runtime manifest, relative to the runtime folder.
    static func interpreter(manifest raw: Data) -> String? {
        guard raw.count <= 1_048_576, let value = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let python = value["python"] as? String, !python.isEmpty, !python.hasPrefix("/"),
              !python.components(separatedBy: "/").contains("..") else { return nil }
        return python
    }
    static func run(role: String, manifest: String) -> Int32 {
        guard LinkInstallation.signedIdentityIsValid(), let resources = Bundle.main.resourceURL else { return 65 }
        let runtime = resources.appendingPathComponent("FreshRuntime")
        guard let raw = try? Data(contentsOf: runtime.appendingPathComponent("manifest.json")),
              let python = interpreter(manifest: raw) else { return 65 }
        let process = Process()
        process.executableURL = runtime.appendingPathComponent(python)
        process.arguments = serviceArguments(role: role, manifest: manifest)
        process.currentDirectoryURL = runtime.appendingPathComponent("source")
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "PYTHONDONTWRITEBYTECODE": "1",
                               "PYTHONNOUSERSITE": "1", "PYTHONUNBUFFERED": "1"]
        // launchd's stop request arrives here; the service must receive it too.
        signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
        let queue = DispatchQueue(label: "org.polyform.Studio.companion-service")
        let sources = [SIGTERM, SIGINT].map { number -> DispatchSourceSignal in
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { if process.isRunning { process.terminate() } }
            source.resume()
            return source
        }
        defer { sources.forEach { $0.cancel() } }
        // The relay keeps the Mac awake on AC power while it runs (§3.8, Q5). Never on battery.
        let keepAwake = role == "relay" ? CompanionKeepAwake() : nil
        keepAwake?.start()
        defer { keepAwake?.stop() }
        do { try process.run() } catch { return 65 }
        process.waitUntilExit()
        return process.terminationReason == .exit ? process.terminationStatus : 1
    }
}

/// `studio-printer-link --companion-update --manifest <installation.json>`: the night
/// update agent (owner decision Q9). It runs the staged candidate's own
/// `fresh_update night` only after macOS confirms the candidate carries this
/// app's identifier and team. Nothing staged means nothing to do.
enum CompanionUpdateEntry {
    static let candidateFolder = "updates/ready/Studio Companion.app"

    static func request(_ arguments: [String]) -> String? {
        guard arguments.count == 3, arguments[0] == "--companion-update", arguments[1] == "--manifest",
              arguments[2].hasPrefix("/"), arguments[2].hasSuffix("/private/installation.json"), !arguments[2].utf8.contains(0) else { return nil }
        return arguments[2]
    }

    /// <root>/private/installation.json → <root>/updates/ready/Studio Companion.app
    static func candidate(manifest: String) -> URL {
        URL(fileURLWithPath: manifest).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(candidateFolder)
    }

    static func nightArguments(candidate: URL) -> [String] { ["-m", "controller.fresh_update", "night", "--candidate", candidate.path] }

    static func ownTeam() -> String? {
        var code: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code, SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode, SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else { return nil }
        return team
    }

    static func candidateIsOurs(_ app: URL, team: String) -> Bool {
        var staticCode: SecStaticCode?, requirement: SecRequirement?
        let expression = "anchor apple generic and identifier \"\(LinkInstallation.identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode) == errSecSuccess, let staticCode,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures).union(.noNetworkAccess)
        return SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess
    }

    static func run(manifest: String) -> Int32 {
        guard LinkInstallation.signedIdentityIsValid() else { return 65 }
        let candidate = candidate(manifest: manifest)
        var info = stat()
        guard lstat(candidate.path, &info) == 0 else { return 0 }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), let team = ownTeam(), candidateIsOurs(candidate, team: team) else { return 65 }
        let runtime = candidate.appendingPathComponent("Contents/Resources/FreshRuntime")
        guard let raw = try? Data(contentsOf: runtime.appendingPathComponent("manifest.json")), let python = CompanionService.interpreter(manifest: raw) else { return 65 }
        let process = Process()
        process.executableURL = runtime.appendingPathComponent(python)
        process.arguments = nightArguments(candidate: candidate)
        process.currentDirectoryURL = runtime.appendingPathComponent("source")
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "PYTHONDONTWRITEBYTECODE": "1", "PYTHONNOUSERSITE": "1", "LC_ALL": "C"]
        do { try process.run() } catch { return 65 }
        process.waitUntilExit()
        return process.terminationReason == .exit ? process.terminationStatus : 1
    }
}
