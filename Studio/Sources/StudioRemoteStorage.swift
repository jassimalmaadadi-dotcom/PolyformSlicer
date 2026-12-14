import Foundation
import Darwin
import CryptoKit
import PrinterFileTransfer

struct StudioRemoteStorageStatus: Decodable, Sendable {
    let schema_version: Int
    let enabled: Bool
    let helper: String
    let printer_serial_sha256: String
    let max_store_bytes: Int
    let max_download_bytes: Int
    let max_listing_entries: Int
    let blocking_operation_id: UUID?
    let active: StudioRemoteStorageOperation?
    var usable: Bool {
        schema_version == 1 && enabled && helper == "ready" && StudioControllerReviewValidation.digest(printer_serial_sha256) &&
        [30 * 1_048_576, 1_073_741_824].contains(max_store_bytes) && max_download_bytes == max_store_bytes && max_listing_entries == 256
    }
}

struct StudioRemoteStorageRequest {
    enum Kind: String, Decodable, Sendable { case list, store_file, download, delete }
    let id: UUID
    let identity: StudioFileTransferIdentity
    let kind: Kind
    var directory: UUID? = nil
    var entry: UUID? = nil
    var download: UUID? = nil
    var artifact: StudioControllerArtifact? = nil
    func body() throws -> [String: Any] {
        guard let controller = identity.controllerID, StudioControllerReviewValidation.digest(identity.printerSHA256) else {
            throw StudioControllerError.invalidIntent
        }
        var result: [String: Any] = ["operation_id": id.uuidString.lowercased(), "controller_id": controller.uuidString.lowercased(),
            "session_id": identity.sessionID.uuidString.lowercased(), "printer_serial_sha256": identity.printerSHA256, "kind": kind.rawValue]
        switch kind {
        case .list: result["directory_entry_id"] = directory.map { $0.uuidString.lowercased() as Any } ?? NSNull()
        case .store_file:
            guard let artifact, artifact.byte_count > 0, artifact.byte_count <= 1_073_741_824,
                  StudioControllerReviewValidation.digest(artifact.sha256) else { throw StudioControllerError.invalidIntent }
            result["artifact_id"] = artifact.artifact_id.uuidString.lowercased()
            result["artifact_sha256"] = artifact.sha256; result["artifact_byte_count"] = artifact.byte_count
        case .download, .delete:
            guard let entry else { throw StudioControllerError.invalidIntent }
            result["entry_id"] = entry.uuidString.lowercased()
            if kind == .delete {
                guard let download else { throw StudioControllerError.invalidIntent }
                result["download_operation_id"] = download.uuidString.lowercased()
            }
        }
        return result
    }
}

struct StudioRemoteStorageOperation: Decodable, Sendable {
    enum State: String, Decodable { case running, completed, failed, uncertain, voided }
    struct Entry: Decodable, Sendable {
        let entry_id: UUID
        let name: String
        let kind: String
        let size: Int64?
        let modified_ms: Int64?
    }
    struct File: Codable, Equatable, Sendable {
        let path: String
        let filename: String
        let sha256: String
        let size: Int64
        let deleted: Bool?
        var valid: Bool {
            guard let value = try? PrinterStoragePath(components: path.components(separatedBy: "/")) else { return false }
            return value.relativePath == path && value.name == filename && size > 0 && size <= 1_073_741_824 &&
                StudioControllerReviewValidation.digest(sha256)
        }
    }
    struct Result: Decodable, Sendable {
        let directory: [String]?
        let entries: [Entry]?
        let mode: String?
        let skipped_lines: Int?
        let file: File?
        let deleted: Bool?
    }
    let operation_id: UUID
    let controller_id: UUID
    let session_id: UUID
    let printer_serial_sha256: String
    let kind: StudioRemoteStorageRequest.Kind
    let state: State
    let error: String?
    let created_at: Double
    let updated_at: Double
    let acknowledged: Bool
    let result: Result?

    func matches(id: UUID, identity: StudioFileTransferIdentity, kind: StudioRemoteStorageRequest.Kind,
                 currentSession: Bool = true) -> Bool {
        operation_id == id && controller_id == identity.controllerID &&
        (!currentSession || session_id == identity.sessionID) && printer_serial_sha256 == identity.printerSHA256 &&
        self.kind == kind && created_at.isFinite && updated_at.isFinite && created_at > 0 && updated_at >= created_at &&
        (error == nil || error?.range(of: "^[a-z_]{1,80}$", options: .regularExpression) != nil)
    }
}

enum StudioRemoteStorageError: LocalizedError {
    case unavailable, stale, busy, tooLarge, downloadFirst, operation(String), changed, pendingDownloads, retainedDownload, storageSpace
    var errorDescription: String? {
        switch self {
        case .storageSpace: return "Free more space on this " + StudioDeviceWord.name + " before downloading this file. Saved download progress was kept."
        case .pendingDownloads: return "Resume existing downloads before starting more. Polyform Slicer keeps interrupted copies and their original receipts."
        case .retainedDownload: return "The download is saved. Tap Resume download to check its original receipt and continue. No printer request will be repeated."
        case .unavailable: return "Remote storage needs the updated companion on your computer."
        case .stale: return "The storage session changed. Refresh the file list."
        case .busy: return "Another storage operation is still running or needs checking."
        case .tooLarge: return "This file exceeds the connected companion’s transfer limit. Update the companion or use the local network."
        case .downloadFirst: return "Download this file before deleting it remotely so Polyform Slicer can verify the exact copy."
        case .changed: return "The file changed. Refresh storage and download it again."
        case .operation(let code):
            switch code {
            case "storage_file_too_large": return Self.tooLarge.errorDescription
            case "storage_entry_changed", "storage_content_changed": return Self.changed.errorDescription
            case "storage_entry_expired", "session_changed": return Self.stale.errorDescription
            case "storage_file_size_unknown": return "The printer didn't report this file's size. It can't be downloaded remotely."
            case "printer_busy": return "The printer must be idle for remote storage operations."
            case "storage_helper_unsupported": return Self.unavailable.errorDescription
            default: return "The storage operation couldn't be confirmed. Refresh storage before trying again."
            }
        }
    }
}

@MainActor enum StudioRemoteStorage {
    static func identity(controller: StudioControllerStore?, device: StudioDeviceStore) -> StudioFileTransferIdentity? {
        guard let controller, controller.transportIsFresh, let status = controller.status,
              let storage = status.printer_storage, storage.usable,
              controller.remotePrintAPI != nil else { return nil }
        if let serial = device.endpoint?.serial {
            guard StudioRemotePrintPolicy.printerSerialSHA256(serial) == storage.printer_serial_sha256 else { return nil }
        } else {
            guard controller.statusIsFresh, let printerIdentity = status.printer?.identity,
                  printerIdentity.isValid, printerIdentity.serial_sha256 == storage.printer_serial_sha256 else { return nil }
        }
        guard controller.printerScopeDigest == nil || controller.printerScopeDigest == storage.printer_serial_sha256 else { return nil }
        return .init(printerSHA256: storage.printer_serial_sha256, controllerID: status.controller_id, sessionID: status.session_id,
                     printerScope: controller.printerScopeDigest)
    }
    /// Resolve an existing transfer through the pairing owner, independent
    /// of today's picker. Never fall back to a primary client for a scoped ID.
    static func recoveryTarget(_ record: StudioFileTransferRecord, controller: StudioControllerStore?,
                               device: StudioDeviceStore) -> (StudioControllerStore, StudioFileTransferIdentity)? {
        guard let original = record.controllerID,
              record.printerScope == nil || record.printerScope == record.printerSHA256,
              let target = controller?.recoveryController(for: record.printerScope),
              target.printerScopeDigest == record.printerScope, target.transportIsFresh,
              target.printerIdentityMatchesMonitoring != false, let status = target.status,
              status.controller_id == original, let storage = status.printer_storage, storage.usable,
              storage.printer_serial_sha256 == record.printerSHA256, target.remotePrintAPI != nil else { return nil }
        // With a different printer selected, require independent live evidence
        // of the saved printer. A selected device's report cannot substitute.
        let selected = device.endpoint.map { StudioRemotePrintPolicy.printerSerialSHA256($0.serial) }
        if selected != record.printerSHA256 {
            guard target.statusIsFresh, let printer = status.printer?.identity, printer.isValid,
                  printer.serial_sha256 == record.printerSHA256 else { return nil }
        }
        return (target, .init(printerSHA256: record.printerSHA256, controllerID: original, sessionID: status.session_id,
                              printerScope: record.printerScope))
    }

    static func wait(_ initial: StudioRemoteStorageOperation, api: any StudioControllerAPI,
                     request: StudioRemoteStorageRequest, isCurrent: () -> Bool) async throws -> StudioRemoteStorageOperation {
        var operation = initial
        let deadline = ContinuousClock.now.advanced(by: .seconds(60 * 60))
        while true {
            try Task.checkCancellation()
            guard isCurrent(), operation.matches(id: request.id, identity: request.identity, kind: request.kind) else {
                throw StudioRemoteStorageError.stale
            }
            if operation.state == .completed { return operation }
            guard operation.state == .running else { throw StudioRemoteStorageError.operation(operation.error ?? "storage_failed") }
            guard ContinuousClock.now < deadline else { throw StudioFileTransferError.uncertain }
            try await Task.sleep(for: .seconds(1))
            operation = try await api.storageOperation(id: request.id)
        }
    }
}

@MainActor final class StudioRemoteFileSender: StudioFileSending {
    let identity: StudioFileTransferIdentity
    private weak var controller: StudioControllerStore?
    private weak var device: StudioDeviceStore?
    private var invalidated = false
    private let printerSubscription: UUID
    private let printerSerialSHA256: String
    private let printerModel: String
    private let controllerGeneration: UUID
    init(controller: StudioControllerStore, device: StudioDeviceStore) throws {
        guard controller.modelIdentityChangeBlock == nil, device.observedPrinterSyncInventory?.modelConflict != true,
              let model = StudioControllerRemotePrintLink(controller).remotePrintModelProof?.exactModel,
              let subscription = controller.status?.printer_model_subscription,
              let serial = controller.status?.printer?.identity?.serial_sha256,
              serial == subscription.printer_serial_sha256,
              let identity = StudioRemoteStorage.identity(controller: controller, device: device),
              identity.printerSHA256 == serial,
              controller.status?.printer_storage?.blocking_operation_id == nil,
              controller.status?.printer_storage?.active?.state != .running else { throw StudioRemoteStorageError.unavailable }
        self.identity = identity; self.controller = controller; self.device = device
        self.printerSubscription = subscription.session_id; self.printerSerialSHA256 = serial
        self.printerModel = model
        self.controllerGeneration = controller.recoveryConnectionGeneration
    }
    var maximumBytes: Int { controller?.status?.printer_storage?.max_store_bytes ?? 0 }
    func isCurrent() -> Bool {
        guard !invalidated, let device, let controller, controller.modelIdentityChangeBlock == nil,
              device.observedPrinterSyncInventory?.modelConflict != true,
              StudioControllerRemotePrintLink(controller).remotePrintModelProof?.exactModel == printerModel,
              controller.recoveryConnectionGeneration == controllerGeneration,
              controller.status?.printer?.identity?.serial_sha256 == printerSerialSHA256,
              controller.status?.printer_model_subscription?.printer_serial_sha256 == printerSerialSHA256,
              controller.status?.printer_model_subscription?.session_id == printerSubscription else { return false }
        return StudioRemoteStorage.identity(controller: controller, device: device) == identity
    }
    func invalidate() { invalidated = true }
    func send(id: UUID, package: StudioPrintPackage, byteCount: Int,
              progress: @escaping @Sendable (Int) -> Void) async throws -> StudioFileTransferReceipt {
        guard isCurrent(), let api = controller?.remotePrintAPI else { throw StudioRemoteStorageError.stale }
        guard byteCount <= (controller?.status?.printer_storage?.max_store_bytes ?? 0) else { throw StudioFileTransferError.tooLarge }
        let artifact = try await api.uploadForStorage(file: package.url, id: id, sha256: package.archiveSHA256, byteCount: Int64(byteCount)) { sent in progress(Int(sent)) }
        try Task.checkCancellation()
        guard isCurrent(), artifact.sha256 == package.archiveSHA256, artifact.byte_count == byteCount else { throw StudioRemoteStorageError.changed }
        let request = StudioRemoteStorageRequest(id: id, identity: identity, kind: .store_file, artifact: artifact)
        // Exactly one POST. Lost replies are reconciled by GET, never resubmit.
        let posted = try await api.submitStorageOperation(request)
        let completed = try await StudioRemoteStorage.wait(posted, api: api, request: request, isCurrent: isCurrent)
        guard let file = completed.result?.file, file.valid, file.path == file.filename,
              file.sha256 == package.archiveSHA256, file.size == byteCount else { throw StudioRemoteStorageError.changed }
        progress(byteCount)
        return .init(file: file.filename, byteCount: byteCount, sha256: file.sha256)
    }
}

/// Opaque entry references replace arbitrary remote FTP paths. Invalidation is
/// immediate even when called from a background cancellation handler.
final class StudioRemoteStorageBrowser: StudioStorageBrowsing, @unchecked Sendable {
    private let identity: StudioFileTransferIdentity
    private let journal: StudioRemoteDownloadJournal
    private let lock = NSLock()
    private var invalidated = false
    @MainActor private weak var controller: StudioControllerStore?
    @MainActor private weak var device: StudioDeviceStore?
    @MainActor private var entries: [PrinterStoragePath: StudioRemoteStorageOperation.Entry] = [:]
    @MainActor private var downloads: [PrinterStoragePath: (UUID, StudioRemoteStorageOperation.File)] = [:]
    @MainActor private var usedConfirmations: [ObjectIdentifier: PrinterStorageDeleteConfirmation] = [:]
    private let mutationGeneration: UUID
    private let mutationSubscription: UUID?
    private let mutationSerial: String?
    @MainActor init(controller: StudioControllerStore, device: StudioDeviceStore, resumeRoot: URL? = nil) throws {
        guard let identity = StudioRemoteStorage.identity(controller: controller, device: device) else { throw StudioRemoteStorageError.unavailable }
        self.identity = identity; self.controller = controller; self.device = device
        mutationGeneration = controller.recoveryConnectionGeneration
        mutationSubscription = controller.status?.printer_model_subscription?.session_id
        mutationSerial = controller.status?.printer?.identity?.serial_sha256
        journal = StudioRemoteDownloadJournal(root: resumeRoot ?? FileManager.default.temporaryDirectory.appendingPathComponent("StudioRemoteDownloads-" + UUID().uuidString).resolvingSymlinksInPath())
    }
    @MainActor func isCurrent(for device: StudioDeviceStore) -> Bool {
        !lock.withLock({ invalidated }) && StudioRemoteStorage.identity(controller: controller, device: device) == identity
    }
    @MainActor private func api() throws -> any StudioControllerAPI {
        guard let device, isCurrent(for: device), let api = controller?.remotePrintAPI else { throw StudioRemoteStorageError.stale }
        return api
    }
    @MainActor func mutationIsCurrent() -> Bool {
        guard let controller, let device, isCurrent(for: device),
              controller.modelIdentityChangeBlock == nil,
              controller.recoveryConnectionGeneration == mutationGeneration,
              let serial = mutationSerial, serial == identity.printerSHA256,
              let subscription = mutationSubscription,
              controller.status?.printer?.identity?.serial_sha256 == serial,
              controller.status?.printer_model_subscription?.printer_serial_sha256 == serial,
              controller.status?.printer_model_subscription?.session_id == subscription else { return false }
        return true
    }
    @MainActor private func perform(_ request: StudioRemoteStorageRequest) async throws -> StudioRemoteStorageOperation {
        let client = try api()
        if request.kind == .delete, !mutationIsCurrent() { throw StudioRemoteStorageError.stale }
        let submitted = try await client.submitStorageOperation(request)
        return try await StudioRemoteStorage.wait(submitted, api: client, request: request) {
            guard let device = self.device, self.isCurrent(for: device) else { return false }
            return request.kind != .delete || self.mutationIsCurrent()
        }
    }
    func invalidate() { lock.withLock { invalidated = true } }
    func list(_ directory: PrinterStoragePath) async throws -> [StudioStorageItem] { try await listBound(directory) }
    @MainActor private func listBound(_ directory: PrinterStoragePath) async throws -> [StudioStorageItem] {
        let entry = entries[directory]
        guard directory == .root || entry?.kind == "directory" else { throw StudioRemoteStorageError.stale }
        let request = StudioRemoteStorageRequest(id: UUID(), identity: identity, kind: .list, directory: entry?.entry_id)
        let operation = try await perform(request)
        guard let result = operation.result, result.directory == directory.components,
              let list = result.entries, list.count <= 256, Set(list.map(\.entry_id)).count == list.count,
              Set(list.map(\.name)).count == list.count else { throw StudioControllerError.invalidResponse }
        var next: [PrinterStoragePath: StudioRemoteStorageOperation.Entry] = [:], items: [StudioStorageItem] = []
        for row in list {
            guard ["file", "directory", "unknown"].contains(row.kind), row.size.map({ $0 >= 0 }) ?? true else { throw StudioControllerError.invalidResponse }
            let path = try PrinterStoragePath(components: directory.components + [row.name])
            guard path.parent == directory else { throw StudioControllerError.invalidResponse }
            next[path] = row
            let kind: PrinterStorageEntryKind = row.kind == "file" ? .file : row.kind == "directory" ? .directory : .unknown
            items.append(.init(path: path, kind: StudioStorageItem.kind(name: row.name, entry: kind), size: row.size,
                modified: row.modified_ms.map { Date(timeIntervalSince1970: Double($0) / 1000) }))
        }
        entries = entries.filter { $0.key.parent != directory }.merging(next) { _, new in new }
        return items
    }
    func download(_ file: PrinterStoragePath, to destination: URL, maximumBytes: Int64,
                  progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Int64 {
        try await downloadBound(file, to: destination, maximumBytes: maximumBytes, progress: progress)
    }
    @MainActor func hasRetainedDownload(_ path: PrinterStoragePath) -> Bool {
        guard let controller = identity.controllerID,
              let folder = try? journal.folder(controller: controller, printer: identity.printerSHA256, path: path.relativePath, create: false),
              let record = try? journal.load(folder) else { return false }
        return record.printerScope == identity.printerScope &&
            record.matches(controller: controller, printer: identity.printerSHA256, path: path.relativePath)
    }
    @MainActor private func downloadBound(_ path: PrinterStoragePath, to destination: URL, maximumBytes: Int64,
                  progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Int64 {
        let client = try api()
        guard let controllerID = identity.controllerID else { throw StudioRemoteStorageError.stale }
        let folder = try journal.folder(controller: controllerID, printer: identity.printerSHA256, path: path.relativePath)
        let lease = try journal.lease(folder); defer { Darwin.close(lease) }
        var record: StudioRemoteDownloadJournal.Record
        var operation: StudioRemoteStorageOperation
        if let retained = try journal.load(folder) {
            guard retained.printerScope == identity.printerScope,
                  retained.matches(controller: controllerID, printer: identity.printerSHA256, path: path.relativePath),
                  retained.size <= maximumBytes else { throw StudioRemoteStorageError.changed }
            record = retained
            // An earlier submission may have succeeded without returning. GET
            // only, including after relaunch/session change. Never repost it.
            do { operation = try await client.storageOperation(id: record.operation) }
            catch is CancellationError { throw CancellationError() }
            catch { throw StudioRemoteStorageError.retainedDownload }
        } else {
            guard let entry = entries[path], entry.kind == "file", let size = entry.size, size > 0 else { throw StudioRemoteStorageError.stale }
            guard size <= min(maximumBytes, Int64(controller?.status?.printer_storage?.max_download_bytes ?? 0)) else { throw StudioRemoteStorageError.tooLarge }
            record = .init(version: 1, operation: UUID(), controller: controllerID, printer: identity.printerSHA256,
                session: identity.sessionID, path: path.relativePath, size: size, modified: entry.modified_ms,
                created: Date().timeIntervalSince1970, file: nil, printerScope: identity.printerScope)
            try journal.save(record, folder: folder, initial: true)
            let request = StudioRemoteStorageRequest(id: record.operation, identity: identity, kind: .download, entry: entry.entry_id)
            do { operation = try await client.submitStorageOperation(request) }
            catch is CancellationError { throw CancellationError() }
            catch { throw StudioRemoteStorageError.retainedDownload }
        }
        let originalIdentity = StudioFileTransferIdentity(printerSHA256: record.printer, controllerID: record.controller, sessionID: record.session)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3600))
        while true {
            try Task.checkCancellation(); _ = try api()
            guard operation.matches(id: record.operation, identity: originalIdentity, kind: .download),
                  operation.created_at.isFinite else { throw StudioRemoteStorageError.changed }
            if operation.state == .completed { break }
            guard operation.state == .running else { throw StudioRemoteStorageError.operation(operation.error ?? "storage_failed") }
            guard ContinuousClock.now < deadline else { throw StudioRemoteStorageError.retainedDownload }
            try await Task.sleep(for: .seconds(1)); operation = try await client.storageOperation(id: record.operation)
        }
        guard let file = operation.result?.file, file.valid, file.path == record.path, file.size == record.size,
              record.file == nil || record.file == file else { throw StudioRemoteStorageError.changed }
        record.file = file; try journal.save(record, folder: folder)
        let copy = folder.appendingPathComponent("verified.copy")
        if !FileManager.default.fileExists(atPath: copy.path) {
            try await client.storageContentResuming(id: record.operation, expected: file, to: copy, resumeDirectory: folder, progress: progress)
        }
        // The receipt survives a lost UI delivery too. Recheck the complete
        // cached copy on a detached worker before copying into this page's URL.
        let delivery = Task.detached(priority: .utility) {
            let fd = open(copy.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw StudioControllerError.changedArtifact }
            defer { Darwin.close(fd) }; var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_mode & 0o7777 == 0o600, (1...2).contains(info.st_nlink), info.st_size == file.size else { throw StudioControllerError.changedArtifact }
            if info.st_nlink == 2 {
                var part = stat()
                guard lstat(folder.appendingPathComponent("bytes.part").path, &part) == 0,
                      part.st_dev == info.st_dev, part.st_ino == info.st_ino else { throw StudioControllerError.changedArtifact }
            }
            let free = try FileManager.default.attributesOfFileSystem(forPath: destination.deletingLastPathComponent().path)[.systemFreeSize] as? NSNumber
            guard let free, free.int64Value > file.size + 64 * 1_048_576 else { throw StudioRemoteStorageError.storageSpace }
            let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw StudioControllerError.changedArtifact }
            var published = false
            defer { Darwin.close(output); if !published { unlink(destination.path) } }
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: false), target = FileHandle(fileDescriptor: output, closeOnDealloc: false)
            var digest = SHA256(), received: Int64 = 0
            while let block = try input.read(upToCount: 65536), !block.isEmpty {
                try Task.checkCancellation(); received += Int64(block.count)
                guard received <= file.size else { throw StudioControllerError.changedArtifact }
                digest.update(data: block); try target.write(contentsOf: block)
            }
            var final = stat()
            guard received == file.size, digest.finalize().map({ String(format: "%02x", $0) }).joined() == file.sha256,
                  fstat(fd, &final) == 0, final.st_size == info.st_size, final.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                  final.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec, final.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
                  final.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { throw StudioControllerError.changedArtifact }
            try target.synchronize(); published = true
        }
        try await withTaskCancellationHandler { try await delivery.value } onCancel: { delivery.cancel() }
        _ = try api(); downloads[path] = (record.operation, file)
        try journal.finish(folder)
        progress(file.size, file.size)
        return file.size
    }
    func delete(_ confirmation: PrinterStorageDeleteConfirmation) async throws { try await deleteBound(confirmation) }
    @MainActor private func deleteBound(_ confirmation: PrinterStorageDeleteConfirmation) async throws {
        guard mutationIsCurrent() else { throw StudioRemoteStorageError.stale }
        let path = confirmation.path
        let key = ObjectIdentifier(confirmation)
        guard usedConfirmations[key] == nil else { throw StudioRemoteStorageError.changed }
        usedConfirmations[key] = confirmation
        guard let entry = entries[path], let checked = downloads[path] else { throw StudioRemoteStorageError.downloadFirst }
        let request = StudioRemoteStorageRequest(id: UUID(), identity: identity, kind: .delete, entry: entry.entry_id, download: checked.0)
        let operation = try await perform(request)
        guard let file = operation.result?.file, file.valid, operation.result?.deleted == true,
              file.path == checked.1.path, file.size == checked.1.size, file.sha256 == checked.1.sha256 else { throw StudioRemoteStorageError.changed }
        downloads[path] = nil; entries[path] = nil
    }
}
