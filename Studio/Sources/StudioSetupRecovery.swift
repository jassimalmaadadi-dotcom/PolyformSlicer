import Darwin
import Foundation

/// Public target identity only. No access code, bearer token, relay secret,
/// certificate body or command/history contents are placed in this marker.
struct StudioSetupRecoveryTarget: Codable, Equatable, Sendable {
    let printerHost: String
    let printerSerialSHA256: String
    let controllerAddress: String
    let controllerCertificateSHA256: String
    let proxyHost: String
    let proxyPort: UInt16
    let proxyUsernameSHA256: String

    init(_ setup: StudioSetupBundle) {
        printerHost = setup.printer.host
        printerSerialSHA256 = StudioControllerConfiguration.sha256(Data(setup.printer.serial.utf8))
        controllerAddress = setup.controller.configuration.baseURL.absoluteString
        controllerCertificateSHA256 = setup.controller.configuration.certificateSHA256
        proxyHost = setup.remote.proxyHost; proxyPort = setup.remote.proxyPort
        proxyUsernameSHA256 = StudioControllerConfiguration.sha256(Data(setup.remote.username.utf8))
    }
    var isValid: Bool {
        [printerSerialSHA256, controllerCertificateSHA256, proxyUsernameSHA256].allSatisfy {
            $0.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
        } && [printerHost, controllerAddress, proxyHost].allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 2048 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        } && [443, 8443, 10000].contains(proxyPort)
    }
}
struct StudioSetupRecoveryMarker: Codable, Equatable, Sendable {
    let version: Int
    let transactionID: UUID
    let target: StudioSetupRecoveryTarget
    init(target: StudioSetupRecoveryTarget) { version = 1; transactionID = UUID(); self.target = target }
    var isValid: Bool { version == 1 && target.isValid }
}

@MainActor protocol StudioSetupRecoveryPersistence: AnyObject {
    func read() throws -> StudioSetupRecoveryMarker?
    func begin(_ target: StudioSetupRecoveryTarget) throws
    func clear() throws
}
@MainActor final class StudioSetupMemoryRecovery: StudioSetupRecoveryPersistence {
    var marker: StudioSetupRecoveryMarker?
    func read() throws -> StudioSetupRecoveryMarker? { marker }
    func begin(_ target: StudioSetupRecoveryTarget) throws {
        guard marker == nil || marker?.target == target else { throw StudioSetupError.differentRecoveryTarget }
        if marker == nil { marker = .init(target: target) }
    }
    func clear() throws { marker = nil }
}

/// One application-owned marker, shared by both production stores. Absence is
/// the legacy state: construction/read never creates or migrates any files.
@MainActor final class StudioSetupFileRecovery: StudioSetupRecoveryPersistence {
    static let shared = StudioSetupFileRecovery(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("StudioSetup", isDirectory: true).appendingPathComponent("incomplete.json"))
    let url: URL
    init(url: URL) { self.url = url }

    private func directory(create: Bool) throws -> Int32? {
        let parent = url.deletingLastPathComponent()
        if create {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT, !create { return nil }
        guard fd >= 0 else { throw StudioSetupError.recoveryUnreadable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
            close(fd); throw StudioSetupError.recoveryUnreadable
        }
        return fd
    }
    func read() throws -> StudioSetupRecoveryMarker? {
        guard let dir = try directory(create: false) else { return nil }; defer { close(dir) }
        let fd = openat(dir, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw StudioSetupError.recoveryUnreadable }; defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o600, info.st_size > 0, info.st_size <= 8192 else { throw StudioSetupError.recoveryUnreadable }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8193)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0, errno == EINTR { continue }
            guard count > 0, data.count + count <= 8192 else { throw StudioSetupError.recoveryUnreadable }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["version", "transactionID", "target"],
              let target = object["target"] as? [String: Any],
              Set(target.keys) == ["printerHost", "printerSerialSHA256", "controllerAddress", "controllerCertificateSHA256", "proxyHost", "proxyPort", "proxyUsernameSHA256"],
              let value = try? JSONDecoder().decode(StudioSetupRecoveryMarker.self, from: data), value.isValid else {
            throw StudioSetupError.recoveryUnreadable
        }
        return value
    }
    func begin(_ target: StudioSetupRecoveryTarget) throws {
        guard target.isValid else { throw StudioSetupError.invalidFile }
        if let existing = try read() {
            guard existing.target == target else { throw StudioSetupError.differentRecoveryTarget }
            return
        }
        guard let dir = try directory(create: true) else { throw StudioSetupError.recoveryRequired }; defer { close(dir) }
        let temporary = ".setup-" + UUID().uuidString.lowercased()
        let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StudioSetupError.recoveryRequired }
        defer { close(fd); unlinkat(dir, temporary, 0) }
        guard fchmod(fd, 0o600) == 0 else { throw StudioSetupError.recoveryRequired }
        let data = try JSONEncoder().encode(StudioSetupRecoveryMarker(target: target))
        guard data.count <= 8192 else { throw StudioSetupError.invalidFile }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw StudioSetupError.recoveryRequired }
                offset += count
            }
        }
        // Publish a complete, synced marker exclusively. Settings writes may
        // begin only after both file and directory synchronization succeed.
        guard fsync(fd) == 0,
              linkat(dir, temporary, dir, url.lastPathComponent, 0) == 0,
              fsync(dir) == 0 else { throw StudioSetupError.recoveryRequired }
    }
    func clear() throws {
        guard try read() != nil, let dir = try directory(create: false) else { return }; defer { close(dir) }
        guard unlinkat(dir, url.lastPathComponent, 0) == 0, fsync(dir) == 0 else { throw StudioSetupError.recoveryRequired }
    }
}

@MainActor protocol StudioSetupRoutePersistence {
    func read() throws -> StudioRemoteAccess?
    func save(_ route: StudioRemoteAccess) throws
    func remove() throws
}
@MainActor struct StudioSetupKeychainRoutePersistence: StudioSetupRoutePersistence {
    func read() throws -> StudioRemoteAccess? { try StudioRemoteAccessKeychain.read() }
    func save(_ route: StudioRemoteAccess) throws { try StudioRemoteAccessKeychain.save(route) }
    func remove() throws { try StudioRemoteAccessKeychain.remove() }
}

/// Settings actions must not turn an earlier Disconnect back into an intent.
/// Generation leases ensure a newer Disconnect also wins after the UI yields.
@MainActor enum StudioConnectionSettingsActions {
    struct ResumeIntent { let device: UUID?; let controller: UUID? }
    static func check(device: StudioDeviceStore, controller: StudioControllerStore,
                      userInitiated: Bool = true) async throws -> StudioPrinterConnectionAction.Outcome {
        // Saved reconnect can recover lost transports so pending operations can be checked.
        // The reconnect action protects an existing session with work still in flight.
        guard !device.setupRecoveryRequired, !controller.setupRecoveryRequired else {
            throw device.setupRecoveryNeedsSupport || controller.setupRecoveryNeedsSupport ? StudioSetupError.recoveryUnreadable : .recoveryRequired
        }
        return await StudioPrinterConnectionAction.reconnect(device: device, controller: controller,
            recordUsage: userInitiated ? StudioUsageSharing.recordActivityEvent : nil)
    }
    static func changeRoute(device: StudioDeviceStore, controller: StudioControllerStore,
                            write: () throws -> Void) throws -> ResumeIntent {
        guard StudioSetupTransaction.isIdle(device: device, controller: controller) else { throw StudioSetupError.busy }
        guard !device.setupRecoveryRequired, !controller.setupRecoveryRequired else {
            throw device.setupRecoveryNeedsSupport || controller.setupRecoveryNeedsSupport ? StudioSetupError.recoveryUnreadable : .recoveryRequired
        }
        try write()
        return .init(device: device.suspendForSetupRouteChange(), controller: controller.suspendForSetupRouteChange())
    }
    static func resume(_ intent: ResumeIntent, device: StudioDeviceStore, controller: StudioControllerStore) async {
        if let generation = intent.device { device.resumeSetupRouteChange(generation: generation) }
        if let generation = intent.controller { await controller.resumeSetupRouteChange(generation: generation) }
    }
}

/// Reset connection (owner, 12 Nov 2026: "a way to reset connection in case wifi changes or
/// printer loc changes"): this iPad forgets the printer, the Mac and the saved way in from
/// elsewhere, and a paused setup is lifted, so setup starts again from nothing. Projects, print
/// history and the Mac itself are untouched; nothing is sent to the printer or the Mac.
/// Every step can be repeated, so a reset that stops half-way (a locked iPad) is finished by
/// tapping Reset again.
@MainActor enum StudioConnectionReset {
    enum Failure: String, LocalizedError {
        case computer = "Couldn’t remove the saved computer pairing."
        case route = "Couldn’t remove the saved non-local connection."
        case record = "Couldn’t remove the saved pairing record."
        case printer = "Couldn’t remove the saved printer."
        case recovery = "Couldn’t clear the setup recovery record."
        case changed = "The selected connection changed. Review it and tap Reset connection again."
        var errorDescription: String? { rawValue }
    }

    enum Work {
        case print, files, operation

        var resetMessage: String {
            switch self {
            case .print: return "The app is handling a print request. Try Reset connection again when it finishes."
            case .files: return "Check the earlier transfer in printer storage before resetting."
            case .operation: return "Wait for the current operation to finish before resetting."
            }
        }
    }

    static func busyMessage(device: StudioDeviceStore, controller: StudioControllerStore) -> String {
        if let work = device.connectionResetWork() { return work.resetMessage }
        if device.isBusy || controller.phase == .connecting {
            return "The app is connecting. Tap Disconnect, then try resetting again."
        }
        return "A printer request is still pending. Try Reset connection again when it finishes."
    }

    static func performAfterClosingCamera(device: StudioDeviceStore, controller: StudioControllerStore,
                                          routes: (any StudioSetupRoutePersistence)? = nil,
                                          records: (any StudioConnectionRecoveryPersistence)? = nil) async throws {
        if !device.setupRecoveryNeedsSupport && !controller.setupRecoveryNeedsSupport &&
            device.connectionResetWork() == nil && controller.camera.phase != .stopped && controller.camera.phase != .unavailable {
            let endpoint = device.endpoint
            let mac = controller.configuration
            // Stop only the viewer. A disconnect could retire outstanding commands.
            await controller.camera.stopAndWait()
            try Task.checkCancellation()
            guard device.endpoint == endpoint, controller.configuration == mac else { throw Failure.changed }
        }
        try perform(device: device, controller: controller, routes: routes, records: records)
    }

    static func isOffered(device: StudioDeviceStore, controller: StudioControllerStore) -> Bool {
        device.endpoint != nil || controller.configuration != nil || device.setupRecoveryRequired || controller.setupRecoveryRequired
    }

    static func perform(device: StudioDeviceStore, controller: StudioControllerStore,
                        routes: (any StudioSetupRoutePersistence)? = nil,
                        records: (any StudioConnectionRecoveryPersistence)? = nil) throws {
        // A recovery record that cannot be read is not thrown away unseen.
        guard !device.setupRecoveryNeedsSupport, !controller.setupRecoveryNeedsSupport else { throw StudioSetupError.recoveryUnreadable }
        guard StudioSetupTransaction.isIdle(device: device, controller: controller) || controller.canPairWithPendingPrintReview(device) else {
            throw StudioSetupError.busy
        }
        guard device.setupRecovery === controller.setupRecovery else { throw StudioSetupError.saveFailed }
        do { try controller.forgetPairing() }
        catch StudioSetupError.busy { throw StudioSetupError.busy }
        catch { throw Failure.computer }
        do { try (routes ?? StudioSetupKeychainRoutePersistence()).remove() }
        catch { throw Failure.route }
        do { try (records ?? StudioConnectionRecoveryKeychain()).remove() }
        catch { throw Failure.record }
        do { try device.forgetForReset() }
        catch { throw Failure.printer }
        do { try device.setupRecovery.clear() }
        catch { throw Failure.recovery }
        device.setupRecoveryWasReset(); controller.setupRecoveryWasReset()
        StudioPairAgain.shared.paired()
    }
}
