import Foundation
import Darwin
import PrinterFileTransfer

struct StorageEntryIdentity {
    let path: PrinterStoragePath
    let size: Int
    let modifiedMS: Int?

    static func parse(_ raw: Any?) -> StorageEntryIdentity? {
        guard let value = raw as? [String: Any], Set(value.keys) == ["path_components", "kind", "size", "modified_ms"],
              value["kind"] as? String == "file", let components = value["path_components"] as? [String],
              let path = try? PrinterStoragePath(components: components), !path.isRoot,
              let size = LinkJSON.int(value["size"]), (0...StorageCommand.maximumBytes).contains(size) else { return nil }
        var modified: Int?
        if !(value["modified_ms"] is NSNull) {
            guard let number = LinkJSON.int(value["modified_ms"]), (0...9_007_199_254_740_991).contains(number) else { return nil }
            modified = number
        }
        return StorageEntryIdentity(path: path, size: size, modifiedMS: modified)
    }
}

struct StorageCommand {
    // All FTPS reads/writes already stream; remote HTTP uses MiB chunks.
    static let maximumBytes = 1024 * 1024 * 1024
    static let maximumEntries = 256
    enum Action {
        case list(PrinterStoragePath)
        case store(artifact: String, sha256: String, count: Int)
        case download(StorageEntryIdentity, destination: String)
        case delete(StorageEntryIdentity, sha256: String, count: Int)
    }
    let operationID: String
    let printerSHA256: String
    let action: Action
    var mutates: Bool { switch action { case .store, .delete: return true; default: return false } }

    static func parse(_ value: [String: Any]) -> StorageCommand? {
        let base: Set<String> = ["cmd", "operation_id", "printer_serial_sha256", "kind"]
        guard value["cmd"] as? String == "storage", let id = value["operation_id"] as? String, LinkJSON.isUUID(id),
              let printer = value["printer_serial_sha256"] as? String, LinkJSON.isHex(printer, count: 64),
              let kind = value["kind"] as? String else { return nil }
        let action: Action
        switch kind {
        case "list":
            guard Set(value.keys) == base.union(["path_components"]), let parts = value["path_components"] as? [String],
                  let path = try? PrinterStoragePath(components: parts) else { return nil }
            action = .list(path)
        case "store_file":
            guard Set(value.keys) == base.union(["artifact_path", "artifact_sha256", "artifact_byte_count"]),
                  let path = value["artifact_path"] as? String, path.hasPrefix("/"), path.utf8.count <= 4096,
                  let sha = value["artifact_sha256"] as? String, LinkJSON.isHex(sha, count: 64),
                  let count = LinkJSON.int(value["artifact_byte_count"]), (1...maximumBytes).contains(count) else { return nil }
            action = .store(artifact: path, sha256: sha, count: count)
        case "download":
            guard Set(value.keys) == base.union(["entry", "destination"]), let entry = StorageEntryIdentity.parse(value["entry"]),
                  let path = value["destination"] as? String, path.hasPrefix("/"), path.utf8.count <= 4096 else { return nil }
            action = .download(entry, destination: path)
        case "delete":
            guard Set(value.keys) == base.union(["entry", "expected_sha256", "expected_byte_count"]), let entry = StorageEntryIdentity.parse(value["entry"]),
                  let sha = value["expected_sha256"] as? String, LinkJSON.isHex(sha, count: 64),
                  let count = LinkJSON.int(value["expected_byte_count"]), count == entry.size else { return nil }
            action = .delete(entry, sha256: sha, count: count)
        default: return nil
        }
        return StorageCommand(operationID: id, printerSHA256: printer, action: action)
    }
}

struct StorageConnection {
    let host: String, serial: String, accessCode: String, artifactsRoot: String
    let chain: [Data]
    let session: UUID
}
struct StorageFailure: Error {
    let code: String
    let uncertain: Bool
    init(_ code: String, uncertain: Bool = false) { self.code = code; self.uncertain = uncertain }
}
protocol StorageOperating {
    func perform(_ command: StorageCommand, connection: StorageConnection,
                 completion: @escaping @Sendable (Result<[String: Any], StorageFailure>) -> Void) -> (() -> Void)
}

struct StorageListingResult {
    let entries: [PrinterStorageEntry]
    let mode: PrinterStorageListingMode
    let skippedLines: Int
}
struct StorageDownloadedResult { let byteCount: Int64; let sha256: String }

/// A narrow injectable adapter around the already-qualified storage client.
/// Fakes can verify operation ordering without ports, roots or network probes.
protocol StorageFileAccess {
    func list(_ path: PrinterStoragePath, selection: PrinterSelectionLease, accessCode: String) async throws -> StorageListingResult
    func download(_ path: PrinterStoragePath, to destination: URL, maximumBytes: Int64,
                  selection: PrinterSelectionLease, accessCode: String) async throws -> StorageDownloadedResult
    func delete(_ confirmation: PrinterStorageDeleteConfirmation, selection: PrinterSelectionLease, accessCode: String) async throws
}
struct PinnedStorageFileAccess: StorageFileAccess {
    let client: PrinterStorageClient
    init(chain: [Data]) throws { client = try PrinterStorageClient(sourceCertificateChainDER: chain,
        limits: TransferLimits(wholeOperationSeconds: 1800, idleSeconds: 30)) }
    func list(_ path: PrinterStoragePath, selection: PrinterSelectionLease, accessCode: String) async throws -> StorageListingResult {
        let result = try await client.list(path, selection: selection, accessCode: accessCode)
        return StorageListingResult(entries: result.entries, mode: result.mode, skippedLines: result.skippedLines)
    }
    func download(_ path: PrinterStoragePath, to destination: URL, maximumBytes: Int64,
                  selection: PrinterSelectionLease, accessCode: String) async throws -> StorageDownloadedResult {
        let result = try await client.download(path, to: destination, maximumBytes: maximumBytes, selection: selection, accessCode: accessCode)
        return StorageDownloadedResult(byteCount: result.byteCount, sha256: result.sha256)
    }
    func delete(_ confirmation: PrinterStorageDeleteConfirmation, selection: PrinterSelectionLease, accessCode: String) async throws {
        _ = try await client.delete(confirmation, selection: selection, accessCode: accessCode)
    }
}

/// Only typed file operations. It has no MQTT publisher or print command API.
/// The upload implementation is exactly the qualified ArtifactUploader.
struct PrinterStorageOperator: StorageOperating {
    let uploader: ArtifactUploading
    let makeStorage: ([Data]) throws -> StorageFileAccess
    init(uploader: ArtifactUploading = PrinterFileUploader(), makeStorage: @escaping ([Data]) throws -> StorageFileAccess = { try PinnedStorageFileAccess(chain: $0) }) {
        self.uploader = uploader; self.makeStorage = makeStorage
    }

    func perform(_ command: StorageCommand, connection: StorageConnection,
                 completion: @escaping @Sendable (Result<[String: Any], StorageFailure>) -> Void) -> (() -> Void) {
        if case .store(let artifact, let sha, let count) = command.action {
            return uploader.upload(UploadRequest(jobID: command.operationID, artifact: URL(fileURLWithPath: artifact), sha256: sha, byteCount: count,
                host: connection.host, serial: connection.serial, chain: connection.chain, session: connection.session, accessCode: connection.accessCode),
                progress: { _ in }, completion: { result in
                    switch result {
                    case .success(let filename): completion(.success(["filename": filename]))
                    case .failure(let error): completion(.failure(StorageFailure(error.code, uncertain: error.code.hasSuffix("_partial_file_possible"))))
                    }
                })
        }
        let task = Task.detached(priority: .utility) {
            do {
                let lease = try PrinterSelectionLease(serial: connection.serial, ipv4: connection.host, generation: connection.session)
                let client = try makeStorage(connection.chain)
                let result: [String: Any]
                switch command.action {
                case .store: throw StorageFailure("storage_invalid_request") // handled above
                case .list(let path):
                    let listing = try await client.list(path, selection: lease, accessCode: connection.accessCode)
                    guard listing.entries.count <= StorageCommand.maximumEntries else { throw StorageFailure("storage_listing_too_large") }
                    let entries: [[String: Any]] = listing.entries.map { entry in
                        ["name": entry.name, "kind": entry.kind.rawValue, "size": entry.size.map { $0 as Any } ?? NSNull(),
                         "modified_ms": Self.modified(entry.modified).map { $0 as Any } ?? NSNull()]
                    }
                    result = ["directory": path.components, "entries": entries, "mode": listing.mode.rawValue, "skipped_lines": listing.skippedLines]
                case .download(let expected, let destination):
                    try await Self.check(expected, client: client, lease: lease, code: connection.accessCode)
                    try Task.checkCancellation()
                    let receipt = try await client.download(expected.path, to: URL(fileURLWithPath: destination), maximumBytes: Int64(StorageCommand.maximumBytes),
                                                            selection: lease, accessCode: connection.accessCode)
                    let owned = try OwnedStorageDownload(path: destination)
                    do {
                        guard receipt.byteCount == expected.size else { throw StorageFailure("storage_entry_changed") }
                        try await Self.check(expected, client: client, lease: lease, code: connection.accessCode)
                        try Task.checkCancellation()
                        result = ["sha256": receipt.sha256, "size": receipt.byteCount]
                        owned.retain()
                    } catch { throw error } // owned deletes only its unchanged inode
                case .delete(let expected, let sha, let count):
                    try await Self.check(expected, client: client, lease: lease, code: connection.accessCode)
                    let temporary = URL(fileURLWithPath: connection.artifactsRoot).appendingPathComponent("storage-verify-" + command.operationID + ".bin")
                    let receipt = try await client.download(expected.path, to: temporary, maximumBytes: Int64(StorageCommand.maximumBytes),
                                                            selection: lease, accessCode: connection.accessCode)
                    let owned = try OwnedStorageDownload(path: temporary.path)
                    defer { withExtendedLifetime(owned) {} }
                    guard receipt.byteCount == count && receipt.sha256 == sha else { throw StorageFailure("storage_entry_changed") }
                    try await Self.check(expected, client: client, lease: lease, code: connection.accessCode)
                    try Task.checkCancellation()
                    // FTP has no atomic hash-conditional DELE. This is a fresh
                    // byte/metadata comparison followed by one confirmed DELE,
                    // never represented as stronger cross-client atomicity.
                    _ = try await client.delete(PrinterStorageDeleteConfirmation(file: expected.path), selection: lease, accessCode: connection.accessCode)
                    result = ["sha256": sha, "size": count]
                }
                completion(.success(result))
            } catch let error as StorageFailure { completion(.failure(error)) }
              catch let error as TransferFailure {
                let code = error.code == .tooLarge ? "storage_file_too_large" : "storage_" + error.code.rawValue.lowercased()
                completion(.failure(StorageFailure(code, uncertain: error.remoteWriteState != .notAttempted)))
              } catch is CancellationError { completion(.failure(StorageFailure("storage_cancelled"))) }
              catch { completion(.failure(StorageFailure("storage_failed"))) }
        }
        return { task.cancel() }
    }

    static func modified(_ date: Date?) -> Int? {
        guard let seconds = date?.timeIntervalSince1970, seconds.isFinite, seconds >= 0, seconds * 1000 <= 9_007_199_254_740_991 else { return nil }
        return Int((seconds * 1000).rounded())
    }
    private static func check(_ expected: StorageEntryIdentity, client: StorageFileAccess, lease: PrinterSelectionLease, code: String) async throws {
        guard let parent = expected.path.parent else { throw StorageFailure("storage_entry_changed") }
        let listing = try await client.list(parent, selection: lease, accessCode: code)
        let matches = listing.entries.filter { $0.path == expected.path }
        guard matches.count == 1, let actual = matches.first, actual.kind == .file,
              actual.size == Int64(expected.size), modified(actual.modified) == expected.modifiedMS else { throw StorageFailure("storage_entry_changed") }
    }
}

/// Removes only a new owned download's same inode on failure/verification use.
private final class OwnedStorageDownload {
    let path: String
    let device: dev_t, inode: ino_t
    private var kept = false
    init(path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o600, info.st_nlink == 1 else { throw StorageFailure("storage_download_invalid") }
        self.path = path; device = info.st_dev; inode = info.st_ino
    }
    func retain() { kept = true }
    deinit {
        var info = stat()
        if !kept, lstat(path, &info) == 0, info.st_dev == device, info.st_ino == inode { unlink(path) }
    }
}
