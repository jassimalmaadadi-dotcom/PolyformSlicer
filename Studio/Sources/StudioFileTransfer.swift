import Foundation
import PrinterFileTransfer
import UIKit

/// A file transfer has no print request, material mapping or printer-command
/// capability. Its record is separate from the print-start ledger.
struct StudioFileTransferRecord: Codable, Equatable, Identifiable {
    enum State: String, Codable { case uploading, completed, failed, uncertain }
    let id: UUID
    let createdAt: Date
    let title: String
    let printerSHA256: String
    let controllerID: UUID?
    let sessionID: UUID
    let archiveSHA256: String
    let byteCount: Int
    var state: State
    var remoteFile: String?
    var reason: String?
    var acknowledged = false
    var printerScope: String? = nil
    var blocks: Bool { state == .uploading || (state == .uncertain && !acknowledged) }
}

struct StudioFileTransferIdentity: Equatable {
    let printerSHA256: String
    let controllerID: UUID?
    let sessionID: UUID
    var printerScope: String? = nil
}

struct StudioFileTransferReceipt: Equatable {
    let file: String
    let byteCount: Int
    let sha256: String

    func matches(_ record: StudioFileTransferRecord) -> Bool {
        guard sha256 == record.archiveSHA256, byteCount == record.byteCount,
              file.hasPrefix("native-"), file.hasSuffix(".gcode.3mf"),
              let uploadID = UUID(uuidString: String(file.dropFirst("native-".count).dropLast(".gcode.3mf".count))) else {
            return false
        }
        return file == "native-\(uploadID.uuidString.lowercased()).gcode.3mf"
    }
}

enum StudioFileTransferError: LocalizedError {
    case unavailable, busy, history, changed, tooLarge, uncertain
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Connect to the printer to send this file."
        case .busy: return "Finish or check the current file transfer first."
        case .history: return "Polyform Slicer couldn't save the file-transfer record. Nothing more was sent."
        case .changed: return "The printer connection or file changed. Open the send sheet again."
        case .tooLarge: return "This file exceeds the connected companion’s transfer limit. Update the companion, use the local network, or export it to Files."
        case .uncertain: return "The file transfer couldn't be confirmed. Check the printer's storage before sending another copy."
        }
    }
}

@MainActor protocol StudioFileSending: AnyObject {
    var identity: StudioFileTransferIdentity { get }
    var maximumBytes: Int { get }
    func isCurrent() -> Bool
    func send(id: UUID, package: StudioPrintPackage, byteCount: Int,
              progress: @escaping @Sendable (Int) -> Void) async throws -> StudioFileTransferReceipt
    func invalidate()
}

extension StudioFileSending {
    var maximumBytes: Int { identity.controllerID == nil ? 1_073_741_824 : StudioRemotePrintPolicy.packageByteLimit }
}

@MainActor enum StudioFileSender {
    static var usesFixture: Bool {
        #if targetEnvironment(simulator)
        return ["print-hotends", "sync-a1-mini", "sync-a1-mini-conflict"].contains(StudioDeviceUIFixture.activeName ?? "") &&
            ProcessInfo.processInfo.environment["STUDIO_UI_TEST_FILE_TRANSFER"] == "1"
        #else
        return false
        #endif
    }
    static func make(device: StudioDeviceStore, controller: StudioControllerStore?) throws -> any StudioFileSending {
        #if targetEnvironment(simulator)
        if usesFixture { return try StudioFixtureFileSender(device: device) }
        #endif
        if !device.connectionUsesRemoteAccess, device.localPrintAccess() != nil {
            guard device.identityChangeBlock == nil else { throw StudioLANCommandError.identityMonitoring }
            return try StudioDirectFileSender(device: device)
        }
        if let controller {
            guard controller.modelIdentityChangeBlock == nil else { throw StudioLANCommandError.identityMonitoring }
            return try StudioRemoteFileSender(controller: controller, device: device)
        }
        throw StudioFileTransferError.unavailable
    }
}

#if targetEnvironment(simulator)
/// Explicit isolated UI fixture. It cannot create a network client or publish
/// a printer command; a normal launch cannot select it.
@MainActor private final class StudioFixtureFileSender: StudioFileSending {
    let identity: StudioFileTransferIdentity
    private weak var device: StudioDeviceStore?
    private var valid = true
    init(device: StudioDeviceStore) throws {
        guard StudioFileSender.usesFixture, let serial = device.endpoint?.serial else { throw StudioFileTransferError.unavailable }
        self.device = device
        identity = .init(printerSHA256: StudioRemotePrintPolicy.printerSerialSHA256(serial), controllerID: nil, sessionID: device.activitySessionID)
    }
    func isCurrent() -> Bool {
        guard valid, StudioFileSender.usesFixture, let device, device.statusIsFresh,
              device.activitySessionID == identity.sessionID, let serial = device.endpoint?.serial,
              device.observedPrinterSyncInventory?.modelConflict != true else { return false }
        return StudioRemotePrintPolicy.printerSerialSHA256(serial) == identity.printerSHA256
    }
    func invalidate() { valid = false }
    func send(id: UUID, package: StudioPrintPackage, byteCount: Int,
              progress: @escaping @Sendable (Int) -> Void) async throws -> StudioFileTransferReceipt {
        let checked = try await Task.detached {
            try ImmutablePrintPackage(file: package.url, expectedSHA256: package.archiveSHA256, expectedByteCount: byteCount)
        }.value
        guard isCurrent() else { throw StudioFileTransferError.changed }
        progress(byteCount / 2); try await Task.sleep(for: .milliseconds(250))
        guard isCurrent() else { throw StudioFileTransferError.changed }
        progress(byteCount)
        return .init(file: "native-\(id.uuidString.lowercased()).gcode.3mf", byteCount: checked.byteCount, sha256: checked.sha256)
    }
}
#endif

/// The only direct operation this adapter owns is FTPS upload. Selection
/// changes revoke its lease; a disconnected old session is never reused.
@MainActor final class StudioDirectFileSender: StudioFileSending {
    let identity: StudioFileTransferIdentity
    private weak var device: StudioDeviceStore?
    private let lease: PrinterSelectionLease
    private let client: PrinterFileTransferClient
    private let accessCode: String
    private let model: String

    init(device: StudioDeviceStore) throws {
        guard !device.connectionUsesRemoteAccess, device.observedPrinterSyncInventory?.modelConflict != true,
              device.identityChangeBlock == nil, let model = device.reportedSetupModel,
              let access = device.localPrintAccess() else {
            throw StudioFileTransferError.unavailable
        }
        self.device = device
        identity = StudioFileTransferIdentity(printerSHA256: StudioRemotePrintPolicy.printerSerialSHA256(access.serial),
                                              controllerID: nil, sessionID: access.session)
        lease = try PrinterSelectionLease(serial: access.serial, ipv4: access.host, generation: access.session)
        client = try PrinterFileTransferClient(sourceCertificateChainDER: access.chain)
        accessCode = access.accessCode
        self.model = model
    }
    func isCurrent() -> Bool {
        guard let device, !device.connectionUsesRemoteAccess, device.observedPrinterSyncInventory?.modelConflict != true,
              device.identityChangeBlock == nil, device.reportedSetupModel == model,
              let access = device.localPrintAccess() else { return false }
        return access.session == identity.sessionID &&
            StudioRemotePrintPolicy.printerSerialSHA256(access.serial) == identity.printerSHA256
    }
    func send(id: UUID, package: StudioPrintPackage, byteCount: Int,
              progress: @escaping @Sendable (Int) -> Void) async throws -> StudioFileTransferReceipt {
        guard isCurrent() else { throw StudioFileTransferError.changed }
        let immutable = try await Task.detached(priority: .userInitiated) {
            try ImmutablePrintPackage(file: package.url, expectedSHA256: package.archiveSHA256, expectedByteCount: byteCount)
        }.value
        try Task.checkCancellation()
        guard isCurrent() else { throw StudioFileTransferError.changed }
        let result = try await client.upload(immutable, to: lease, accessCode: accessCode) { progress($0.confirmedBytes) }
        guard isCurrent() else { throw StudioFileTransferError.uncertain }
        return StudioFileTransferReceipt(file: result.ownedFile.filename, byteCount: result.bytesSent, sha256: result.sha256)
    }
    func invalidate() { lease.invalidate() }
}

@MainActor final class StudioFileTransferStore: ObservableObject {
    @Published private(set) var records: [StudioFileTransferRecord] = []
    @Published private(set) var issue: String?
    @Published private(set) var sentBytes = 0
    @Published private(set) var activeID: UUID?
    @Published private(set) var checkingID: UUID?
    private let recordURL: URL?
    private let background: StudioBackgroundActivity
    private let activity: StudioPrintSendActivity
    private var sender: (any StudioFileSending)?
    private var work: Task<StudioFileTransferReceipt, Error>?
    private var watcher: Task<Void, Never>?
    private var progressAt: ContinuousClock.Instant?
    var blockingRecord: StudioFileTransferRecord? { records.last(where: \.blocks) }
    var latest: StudioFileTransferRecord? { records.last }
    var isSending: Bool { activeID != nil }

    init(storageRoot: URL?, background: StudioBackgroundActivity = .application,
         activity: StudioPrintSendActivity? = nil) {
        self.background = background; self.activity = activity ?? .shared
        recordURL = storageRoot?.appendingPathComponent("StudioFileTransfers", isDirectory: true).appendingPathComponent("records.json")
        guard let recordURL else { issue = StudioFileTransferError.history.localizedDescription; return }
        do {
            records = try JSONDecoder().decode([StudioFileTransferRecord].self, from: Data(contentsOf: recordURL))
            guard Set(records.map(\.id)).count == records.count else { throw StudioFileTransferError.history }
            for index in records.indices where records[index].state == .uploading {
                records[index].state = .uncertain
                records[index].reason = "Polyform Slicer closed before the transfer finished. Check storage for a complete or partial copy. No print command was sent."
            }
            try persist()
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            // New ledger. Other read errors preserve the existing bytes.
        } catch { issue = StudioFileTransferError.history.localizedDescription }
    }

    func send(package: StudioPrintPackage, title: String, using sender: any StudioFileSending,
              blocked: () -> String? = { nil }) async throws {
        guard issue == nil else { throw StudioFileTransferError.history }
        guard activeID == nil, blockingRecord == nil else { throw StudioFileTransferError.busy }
        guard blocked() == nil else { throw StudioFileTransferError.busy }
        guard sender.isCurrent(), StudioControllerReviewValidation.digest(sender.identity.printerSHA256),
              let size = (try FileManager.default.attributesOfItem(atPath: package.url.path)[.size] as? NSNumber)?.intValue,
              size > 0 else { throw StudioFileTransferError.changed }
        if size > sender.maximumBytes { throw StudioFileTransferError.tooLarge }
        let id = UUID(), identity = sender.identity
        let record = StudioFileTransferRecord(id: id, createdAt: Date(), title: title,
            printerSHA256: identity.printerSHA256, controllerID: identity.controllerID, sessionID: identity.sessionID,
            archiveSHA256: package.archiveSHA256, byteCount: size, state: .uploading, printerScope: identity.printerScope)
        records.append(record)
        do { try persist() } catch { records.removeLast(); issue = StudioFileTransferError.history.localizedDescription; throw error }
        activeID = id; sentBytes = 0; progressAt = nil; self.sender = sender
        activity.began(id)
        let backgroundID = background.begin("Sending file") { [weak self] in self?.cancel() }
        defer {
            watcher?.cancel(); watcher = nil; sender.invalidate(); self.sender = nil; work = nil; activeID = nil
            if backgroundID != .invalid { background.end(backgroundID) }
            activity.ended(id)
        }
        // Main-actor identity checks stop a stale lease even if the UI is hidden.
        watcher = Task { [weak self, weak sender] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, let sender, self.activeID == id else { return }
                if !sender.isCurrent() { self.cancel(); return }
            }
        }
        let onProgress: @Sendable (Int) -> Void = { [weak self] bytes in
            guard let self else { return }
            Task { @MainActor [weak self] in self?.progress(id, bytes: bytes, total: size) }
        }
        let upload = Task {
            try await sender.send(id: id, package: package, byteCount: size, progress: onProgress)
        }
        work = upload
        do {
            let result = try await upload.value
            guard result.matches(record) else { throw StudioFileTransferError.uncertain }
            update(id) { $0.state = .completed; $0.remoteFile = result.file; $0.reason = "Saved to printer storage. It has not been started." }
            sentBytes = size
        } catch {
            let notAttempted = (error as? TransferFailure)?.remoteWriteState == .notAttempted
            update(id) {
                $0.state = notAttempted ? .failed : .uncertain
                $0.reason = notAttempted ? "The file wasn't transferred. No print command was sent." :
                    (identity.controllerID == nil ? "The transfer couldn't be confirmed. A complete or partial copy may be in storage. No print command was sent." :
                     "Your computer may still finish saving this file. Check with the computer before sending another copy. No print command was sent.")
            }
        }
    }

    func cancel() { sender?.invalidate(); work?.cancel() }
    func acknowledge(_ id: UUID) {
        guard activeID != id, records.first(where: { $0.id == id })?.controllerID == nil else { return }
        update(id) { if $0.state == .uncertain { $0.acknowledged = true } }
    }
    func checkWithMac(controller: StudioControllerStore?, device: StudioDeviceStore, acknowledge: Bool = false,
                      expectedID: UUID? = nil) async {
        guard activeID == nil, checkingID == nil, let record = blockingRecord,
              record.state == .uncertain, record.controllerID != nil, expectedID == nil || expectedID == record.id else { return }
        guard let (target, identity) = StudioRemoteStorage.recoveryTarget(record, controller: controller, device: device),
              let api = target.remotePrintAPI else {
            update(record.id) { $0.reason = "Select the original printer and reconnect to its Companion, then check the transfer again. No file was resent." }
            return
        }
        let generation = target.recoveryConnectionGeneration
        func stillCurrent() -> Bool {
            guard blockingRecord?.id == record.id, generation == target.recoveryConnectionGeneration,
                  let (current, refreshed) = StudioRemoteStorage.recoveryTarget(record, controller: controller, device: device)
            else { return false }
            return current === target && refreshed == identity && current.remotePrintAPI === api
        }
        checkingID = record.id
        defer { checkingID = nil }
        do {
            let result: StudioRemoteStorageOperation?
            if acknowledge {
                result = try await api.settleStorageOperation(id: record.id, identity: identity, acknowledge: true)
            } else {
                do { result = try await api.storageOperation(id: record.id) }
                catch StudioControllerError.notFound {
                    // Tombstone the unknown ID before allowing a new copy; a
                    // delayed original POST cannot start an unseen transfer.
                    guard stillCurrent() else { throw StudioRemoteStorageError.stale }
                    result = try await api.settleStorageOperation(id: record.id, identity: identity, acknowledge: false)
                }
            }
            guard stillCurrent() else { throw StudioRemoteStorageError.stale }
            guard let operation = result else {
                guard !acknowledge else { throw StudioControllerError.invalidResponse }
                update(record.id) { $0.state = .failed; $0.reason = "Your computer did not start this transfer. No print command was sent." }
                return
            }
            let original = StudioFileTransferIdentity(printerSHA256: record.printerSHA256, controllerID: record.controllerID, sessionID: record.sessionID)
            guard operation.matches(id: record.id, identity: original, kind: .store_file) else { throw StudioControllerError.invalidResponse }
            if operation.state == .completed {
                guard let file = operation.result?.file, file.valid, file.path == file.filename,
                      let byteCount = Int(exactly: file.size),
                      StudioFileTransferReceipt(file: file.filename, byteCount: byteCount, sha256: file.sha256).matches(record) else {
                    throw StudioRemoteStorageError.changed
                }
                update(record.id) { $0.state = .completed; $0.remoteFile = file.filename; $0.reason = "Saved to printer storage. It has not been started." }
            } else if operation.state == .failed || operation.state == .voided {
                update(record.id) { $0.state = .failed; $0.reason = "The file transfer did not complete. No print command was sent." }
            } else {
                update(record.id) {
                    $0.acknowledged = operation.state == .uncertain && operation.acknowledged
                    $0.reason = operation.state == .running ? "Your computer is still saving this file. Check again shortly." :
                        "Your computer couldn't confirm the file transfer. Check the printer's storage before allowing another copy."
                }
            }
        } catch {
            update(record.id) { $0.reason = (error as? LocalizedError)?.errorDescription ?? "Your computer couldn't confirm this transfer. Check again when it reconnects." }
        }
    }
    private func progress(_ id: UUID, bytes: Int, total: Int) {
        guard activeID == id else { return }
        let now = ContinuousClock.now
        if bytes == total || progressAt.map({ now - $0 >= .milliseconds(200) }) ?? true {
            sentBytes = min(total, max(sentBytes, bytes)); progressAt = now
        }
    }
    private func update(_ id: UUID, _ change: (inout StudioFileTransferRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        change(&records[index])
        do { try persist() } catch { issue = StudioFileTransferError.history.localizedDescription }
    }
    private func persist() throws {
        guard issue == nil, let recordURL else { throw StudioFileTransferError.history }
        try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: recordURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
