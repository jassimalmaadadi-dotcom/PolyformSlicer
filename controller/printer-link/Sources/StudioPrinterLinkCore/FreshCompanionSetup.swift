import Foundation
import Darwin
import SystemConfiguration

/// Local installer client. Only explicit Prepare/Start buttons call it; normal
/// helper protocol startup does not construct this installer or start services.
enum FreshCompanionSetup {
    enum Failure: Error, LocalizedError {
        case existingManagedInstallation
        var errorDescription: String? { "This Mac already has a managed Polyform Slicer Companion. Open that installation’s setup to export its existing pairing. A second installation would lose access to its saved job history." }
    }
    static var root: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Polyform Studio Companion")
    }
    static var context: URL { root.appendingPathComponent("private/Studio Companion Setup.json") }
    static var available: Bool {
        Bundle.main.object(forInfoDictionaryKey: "StudioFreshSetupAvailable") as? Bool == true &&
            Bundle.main.resourceURL.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("FreshRuntime/manifest.json").path) } == true
    }
    /// The Bonjour LocalHostName (only [A-Za-z0-9-]) plus ".local". `Host.current().name`
    /// can return a router's DNS name, which fails the .local rule (U8).
    static func hostname(localHostName: () -> String? = { SCDynamicStoreCopyLocalHostName(nil) as String? }) -> String? {
        guard let name = localHostName()?.lowercased() else { return nil }
        let value = name + ".local"
        return value.range(of: "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.local$", options: .regularExpression) != nil ? value : nil
    }
    struct Reply: Decodable, Sendable {
        let prepared: Bool?
        let activated: Bool?
        let context: String?
        let needs_attention: Bool?
        let error: String?
    }
    static func prepare(name: String, host: String, serial: String, activation: URL) async throws -> Reply {
        guard let hostname = hostname() else { throw CompanionSetupError.invalidContext }
        let request = try JSONSerialization.data(withJSONObject: ["printer": ["name": name, "host": host, "serial": serial],
            "hostname": hostname, "activation_path": activation.path], options: [.sortedKeys])
        return try await run("prepare", request: request)
    }
    static func activate() async throws -> Reply { try await run("activate", request: Data()) }
    private static func run(_ action: String, request: Data) async throws -> Reply {
        let (status, reply) = try await runInstaller(["-m", "controller.fresh_install", "--app", Bundle.main.bundleURL.path, "--action", action], request: request)
        let result = try JSONDecoder().decode(Reply.self, from: reply)
        if result.error == "existing_managed_installation" { throw Failure.existingManagedInstallation }
        guard status == 0 else { throw CompanionSetupError.changedInstallation }
        return result
    }
    /// The bundled Python with exact arguments; one small redacted JSON reply.
    static func runInstaller(_ arguments: [String], request: Data, seconds: TimeInterval? = 180) async throws -> (Int32, Data) {
        guard available, let resources = Bundle.main.resourceURL else { throw CompanionSetupError.invalidContext }
        let runtime = resources.appendingPathComponent("FreshRuntime")
        let raw = try Data(contentsOf: runtime.appendingPathComponent("manifest.json"))
        guard raw.count <= 1_048_576, let manifest = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let python = manifest["python"] as? String, !python.hasPrefix("/"), !python.components(separatedBy: "/").contains("..") else {
            throw CompanionSetupError.invalidContext
        }
        return try await Task.detached(priority: .userInitiated) {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = runtime.appendingPathComponent(python)
            process.arguments = arguments
            process.currentDirectoryURL = runtime.appendingPathComponent("source")
            process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1"]
            process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            if let seconds {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: deadline)
            }
            defer { deadline.cancel(); if process.isRunning { process.terminate() } }
            try input.fileHandleForWriting.write(contentsOf: request); try input.fileHandleForWriting.close()
            // The installer emits one small redacted reply, never source files
            // or credentials. Read bounded blocks even if a child misbehaves.
            var reply = Data()
            while let block = try output.fileHandleForReading.read(upToCount: 4096), !block.isEmpty {
                guard reply.count + block.count <= 16384 else { throw CompanionSetupError.invalidContext }
                reply.append(block)
            }
            process.waitUntilExit()
            return (process.terminationStatus, reply)
        }.value
    }
}

/// The printer the iPad handed over, without its access code.
struct CompanionPrinter: Equatable, Sendable, CustomStringConvertible {
    let name: String
    let host: String
    let serial: String
    var description: String { "<Studio printer>" }
    var json: [String: Any] { ["name": name, "host": host, "serial": serial] }
}

/// The installer calls of §3.2-§3.5, one at a time (CompanionSetupPreparation's slot).
protocol CompanionInstalling: Sendable {
    /// Identity and relay route; returns the controller certificate pin.
    func prepareIdentity(hostname: String, activation: Data?) async throws -> String
    func resetActivation(_ activation: Data) async throws
    func preparePrinter(_ printer: CompanionPrinter) async throws
    func activate() async throws -> Bool
    func retarget(_ printer: CompanionPrinter, rotate: Bool) async throws
    func reroute(_ activation: Data) async throws
    func recoverUpdate() async throws
}

struct CompanionInstallerFailure: Error, Equatable {
    /// A code from fresh_install's REPORTED_ERRORS (no path, value or secret), or "setup_incomplete".
    let code: String
}

/// The bundled `controller.fresh_install` / `controller.fresh_update`. Python never sees the access code.
struct FreshInstallerClient: CompanionInstalling {
    var app: URL = Bundle.main.bundleURL

    private func call(_ action: String, _ request: [String: Any]?, seconds: TimeInterval = 180) async throws -> [String: Any] {
        let body = try request.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) } ?? Data()
        defer { _ = body }
        let (status, raw) = try await FreshCompanionSetup.runInstaller(["-m", "controller.fresh_install", "--app", app.path, "--action", action],
                                                                       request: body, seconds: seconds)
        guard let reply = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { throw CompanionInstallerFailure(code: "setup_incomplete") }
        guard status == 0 else { throw CompanionInstallerFailure(code: reply["error"] as? String ?? "setup_incomplete") }
        return reply
    }
    private static func activationObject(_ data: Data) throws -> Any {
        guard data.count <= 8192, let value = try? JSONSerialization.jsonObject(with: data) else { throw CompanionInstallerFailure(code: "activation_invalid") }
        return value
    }

    func prepareIdentity(hostname: String, activation: Data?) async throws -> String {
        var request: [String: Any] = ["hostname": hostname]
        if let activation { request["activation"] = try Self.activationObject(activation) }
        let reply = try await call("prepare-identity", request, seconds: 60)
        guard reply["identity"] as? Bool == true, let pin = reply["certificate_sha256"] as? String, StudioPairingV3.isSHA256(pin) else {
            throw CompanionInstallerFailure(code: "setup_incomplete")
        }
        return pin
    }
    func resetActivation(_ activation: Data) async throws {
        _ = try await call("reset-activation", ["activation": try Self.activationObject(activation)])
    }
    func preparePrinter(_ printer: CompanionPrinter) async throws {
        let reply = try await call("prepare-printer", ["printer": printer.json])
        guard reply["prepared"] as? Bool == true else { throw CompanionInstallerFailure(code: "setup_incomplete") }
    }
    func activate() async throws -> Bool {
        let reply = try await call("activate", nil)
        return reply["activated"] as? Bool == true
    }
    func retarget(_ printer: CompanionPrinter, rotate: Bool) async throws {
        let reply = try await call("retarget", ["printer": printer.json, "rotate": rotate])
        guard reply["retargeted"] as? Bool == true else { throw CompanionInstallerFailure(code: "setup_incomplete") }
    }
    func reroute(_ activation: Data) async throws {
        let reply = try await call("reroute", ["activation": try Self.activationObject(activation)])
        guard reply["rerouted"] as? Bool == true else { throw CompanionInstallerFailure(code: "setup_incomplete") }
    }
    func recoverUpdate() async throws {
        let (status, _) = try await FreshCompanionSetup.runInstaller(["-m", "controller.fresh_update", "recover"], request: Data())
        guard status == 0 else { throw CompanionInstallerFailure(code: "recovery_required") }
    }
}
