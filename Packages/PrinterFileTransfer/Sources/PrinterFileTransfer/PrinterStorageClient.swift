import Foundation
import CryptoKit
import Darwin
import CameraTrustPolicy
import CPrinterTransferTransport
import FTPControlProtocol
import FTPListingProtocol

/// Browsing the printer's storage over the same FTPS policy as uploads:
/// implicit TLS on port 990 to the selected IPv4 only, the fixed vendor roots
/// plus the exact serial (the chain the verified MQTT session saw), one fresh
/// control session per operation, a protected data channel that must resume
/// the control session's TLS session with the identical leaf, bounded control
/// replies, bounded data, no cleartext fallback.
///
/// Operations: list one directory (MLSD, else LIST, else NLST), download one
/// file to a caller-created exclusive local file with a byte bound, read the
/// first bytes of one file into memory, and delete one file with a single-use
/// confirmation. Nothing is retried automatically
/// except the read-only listing fallback when a command is not implemented.
/// There is no rename, overwrite, upload, directory removal or recursion.
public final class PrinterStorageClient: @unchecked Sendable {
    public static let defaultDownloadLimit: Int64 = 200 * 1024 * 1024
    public static let maximumDownloadLimit: Int64 = 1 << 30
    public static let maximumListingBytes = 2 * 1024 * 1024
    public static let maximumPrefixBytes = 8 * 1024 * 1024

    private let sourceDER: [Data]
    private let limits: TransferLimits
    private let controlPort: UInt16
    private let testVerifier: ((PrinterSelectionLease) throws -> PeerVerifier)?
    private let worker = DispatchQueue(label: "native.printer-storage", qos: .utility)
    private let operationLock = NSLock()
    private var operationActive = false

    public init(sourceCertificateChainDER: [Data], limits: TransferLimits? = nil) throws {
        guard (1...16).contains(sourceCertificateChainDER.count),
              sourceCertificateChainDER.allSatisfy({ !$0.isEmpty && $0.count <= 65_536 }) else { throw TransferFailure(.invalidInput) }
        sourceDER = sourceCertificateChainDER.map { Data(Array($0)) }
        self.limits = try limits ?? TransferLimits(); controlPort = 990; testVerifier = nil
    }

    // Test-only injection. Public callers cannot select trust roots or ports.
    init(testPort: UInt16, limits: TransferLimits, verifier: @escaping (PrinterSelectionLease) throws -> PeerVerifier) {
        sourceDER = []; self.limits = limits; controlPort = testPort; testVerifier = verifier
    }

    /// Lists one directory. Entries whose names are not a single safe path
    /// component are skipped (counted in `skippedLines`).
    public func list(_ directory: PrinterStoragePath, mode: PrinterStorageListingMode = .automatic,
                     selection: PrinterSelectionLease, accessCode: String) async throws -> PrinterStorageListing {
        guard FTPControlInput.validAccessCode(accessCode) else { throw TransferFailure(.invalidInput) }
        try beginOperation()
        defer { endOperation() }
        let modes: [PrinterStorageListingMode] = mode == .automatic ? [.mlsd, .list, .nlst] : [mode]
        for (index, current) in modes.enumerated() {
            let attempt = try await perform(selection: selection, accessCode: accessCode) { engine in
                try engine.list(directory, mode: current)
            }
            switch attempt {
            case .listed(let listing): return listing
            case .unsupported(let code):
                // Read-only fallback to the next listing command in a new session.
                if index == modes.count - 1 { throw TransferFailure(.remoteRejected, reply: code) }
            }
        }
        throw TransferFailure(.protocolRejected)
    }

    /// Downloads one file into `destination`, which must not exist (it is
    /// created exclusively, mode 0600, without following a final symlink, and
    /// removed again on any failure). SIZE is checked against `maximumBytes`
    /// before RETR when the server answers it; the received byte count must
    /// equal it. Without SIZE, the bound alone limits the transfer.
    public func download(_ file: PrinterStoragePath, to destination: URL,
                         maximumBytes: Int64 = PrinterStorageClient.defaultDownloadLimit,
                         selection: PrinterSelectionLease, accessCode: String,
                         progress: @escaping @Sendable (PrinterStorageProgress) -> Void = { _ in }) async throws -> PrinterStorageDownloadReceipt {
        guard !file.isRoot, (1...Self.maximumDownloadLimit).contains(maximumBytes),
              FTPControlInput.validAccessCode(accessCode) else { throw TransferFailure(.invalidInput) }
        try beginOperation()
        defer { endOperation() }
        let output = try ExclusiveOutputFile(destination)
        do {
            let receipt = try await perform(selection: selection, accessCode: accessCode) { engine in
                try engine.download(file, output: output, maximum: maximumBytes, progress: progress)
            }
            try output.finish()
            return receipt
        } catch {
            output.discard()
            throw error
        }
    }

    /// Reads at most `maximumBytes` from the start of one file into memory.
    /// A sliced print file carries its plate pictures first, so a caller that
    /// wants only those need not fetch the whole file. When the file is longer
    /// than the bound the session simply ends there, exactly as a cancelled
    /// download does; nothing is written on the printer either way.
    public func readPrefix(_ file: PrinterStoragePath, maximumBytes: Int,
                           selection: PrinterSelectionLease, accessCode: String) async throws -> PrinterStoragePrefix {
        guard !file.isRoot, (1...Self.maximumPrefixBytes).contains(maximumBytes),
              FTPControlInput.validAccessCode(accessCode) else { throw TransferFailure(.invalidInput) }
        try beginOperation()
        defer { endOperation() }
        return try await perform(selection: selection, accessCode: accessCode) { engine in
            try engine.prefix(file, limit: maximumBytes)
        }
    }

    /// Deletes one file (DELE; never RMD). The confirmation is consumed even
    /// when the operation fails, so every attempt needs a fresh one. Failure
    /// after DELE may have reached the server is `remoteWriteState = uncertain`
    /// unless the server explicitly refused it (reply 4xx/5xx).
    public func delete(_ confirmation: PrinterStorageDeleteConfirmation, selection: PrinterSelectionLease,
                       accessCode: String) async throws -> PrinterStorageDeleteReceipt {
        guard FTPControlInput.validAccessCode(accessCode) else { throw TransferFailure(.invalidInput) }
        try beginOperation()
        defer { endOperation() }
        guard confirmation.consume() else { throw TransferFailure(.invalidInput) }
        let path = confirmation.path
        return try await perform(selection: selection, accessCode: accessCode) { engine in try engine.delete(path) }
    }

    private func perform<T: Sendable>(selection: PrinterSelectionLease, accessCode: String,
                                      _ body: @escaping @Sendable (StorageEngine) throws -> T) async throws -> T {
        let cancellation = try Cancellation(), operation = UUID()
        try selection.attach(cancellation, id: operation)
        defer { selection.detach(operation) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                worker.async {
                    do {
                        guard selection.isCurrent else { throw TransferFailure(.staleSelection) }
                        guard !cancellation.cancelled else { throw TransferFailure(.cancelled) }
                        if self.testVerifier != nil && selection.selection.ip != "127.0.0.1" { throw TransferFailure(.invalidInput) }
                        let verifier: PeerVerifier
                        do { verifier = try self.testVerifier?(selection) ?? VendorPeerVerifier(sourceDER: self.sourceDER, selection: selection) }
                        catch { throw TransferFailure(.certificateRejected) }
                        let engine = try StorageEngine(selection: selection, accessCode: accessCode, verifier: verifier,
                                                       cancellation: cancellation, limits: self.limits, controlPort: self.controlPort)
                        continuation.resume(returning: try engine.run { try body(engine) })
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private func beginOperation() throws {
        operationLock.lock(); defer { operationLock.unlock() }
        guard !operationActive else { throw TransferFailure(.operationInProgress) }
        operationActive = true
    }
    private func endOperation() { operationLock.lock(); operationActive = false; operationLock.unlock() }
}

enum ListingAttempt: Sendable {
    case listed(PrinterStorageListing)
    case unsupported(Int)
}

/// The caller's destination, opened exclusively before any network use.
final class ExclusiveOutputFile: @unchecked Sendable {
    let descriptor: Int32
    private let path: String
    private var owned = true

    init(_ url: URL) throws {
        let path = url.path
        guard url.isFileURL, path.hasPrefix("/"), path.utf8.count < 1024, !path.utf8.contains(0),
              url.lastPathComponent != "/", !url.hasDirectoryPath else { throw TransferFailure(.invalidInput) }
        let fd = path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600) }
        guard fd >= 0 else { throw TransferFailure(.invalidInput) }
        descriptor = fd; self.path = path
    }
    deinit { if descriptor >= 0 { close(descriptor) } }

    func write(_ bytes: UnsafeRawBufferPointer) throws {
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw TransferFailure(.dataFailed) }
            offset += count
        }
    }
    func finish() throws {
        guard fsync(descriptor) == 0 else { throw TransferFailure(.dataFailed) }
        owned = false
    }
    /// Removes the partial file this client created (never anything else).
    func discard() {
        guard owned else { return }
        owned = false
        _ = ftruncate(descriptor, 0)
        var created = stat(), current = stat()
        if fstat(descriptor, &created) == 0, lstat(path, &current) == 0,
           created.st_ino == current.st_ino, created.st_dev == current.st_dev { unlink(path) }
    }
}

/// One control reply. Text stays in memory; it is never put in an error.
struct StorageReply {
    let code: Int
    let lines: [String]
}

enum StorageReplyError: Error { case malformed, limit }

/// Strict FTP control reply parser (RFC 959 4.2). Unlike the upload
/// parser it admits UTF-8 bytes in reply text (servers echo file names), but
/// still rejects NUL, other control characters and DEL, and bounds bytes,
/// lines and replies per session.
struct StorageReplyParser {
    static let maximumBytes = 65_536, maximumLines = 256, maximumReplies = 32, maximumLineBytes = 4096
    private var buffer: [UInt8] = []
    private var multilineCode: Int?
    private var lines: [String] = []
    private var byteCount = 0, lineCount = 0, replyCount = 0
    var hasPartialReply: Bool { !buffer.isEmpty || multilineCode != nil }

    mutating func append<S: Sequence>(_ data: S) throws -> [StorageReply] where S.Element == UInt8 {
        let incoming = Array(data)
        guard incoming.count <= Self.maximumBytes - byteCount else { throw StorageReplyError.limit }
        byteCount += incoming.count; buffer.append(contentsOf: incoming)
        var replies: [StorageReply] = []
        while let lf = buffer.firstIndex(of: 10) {
            guard lf > 0, buffer[lf - 1] == 13, lf - 1 <= Self.maximumLineBytes else { throw StorageReplyError.malformed }
            let bytes = Array(buffer[..<(lf - 1)])
            buffer.removeSubrange(...lf)
            guard bytes.allSatisfy({ $0 == 9 || (32...126).contains($0) || $0 >= 0x80 }) else { throw StorageReplyError.malformed }
            lineCount += 1
            guard lineCount <= Self.maximumLines else { throw StorageReplyError.limit }
            let line = String(decoding: bytes, as: UTF8.self)
            if let code = multilineCode {
                lines.append(line)
                if bytes.count >= 4, Self.code(bytes) == code, bytes[3] == 32 { replies.append(try completed(code)) }
            } else {
                guard bytes.count >= 4, let code = Self.code(bytes), bytes[3] == 32 || bytes[3] == 45 else { throw StorageReplyError.malformed }
                lines = [line]
                if bytes[3] == 45 { multilineCode = code } else { replies.append(try completed(code)) }
            }
        }
        guard buffer.count <= Self.maximumLineBytes + 1 else { throw StorageReplyError.limit }
        for (offset, byte) in buffer.enumerated() {
            guard byte == 9 || (32...126).contains(byte) || byte >= 0x80 || (byte == 13 && offset == buffer.count - 1) else {
                throw StorageReplyError.malformed
            }
        }
        return replies
    }

    private static func code(_ b: [UInt8]) -> Int? {
        guard (49...53).contains(b[0]), (48...53).contains(b[1]), (48...57).contains(b[2]) else { return nil }
        return Int(b[0] - 48) * 100 + Int(b[1] - 48) * 10 + Int(b[2] - 48)
    }

    private mutating func completed(_ code: Int) throws -> StorageReply {
        replyCount += 1
        guard replyCount <= Self.maximumReplies else { throw StorageReplyError.limit }
        let reply = StorageReply(code: code, lines: lines)
        lines = []; multilineCode = nil
        return reply
    }
}

final class StorageEngine {
    let selection: PrinterSelectionLease
    let verifier: VerifierBox, cancellation: Cancellation, limits: TransferLimits, controlPort: UInt16
    let deadline: Double
    let transport: OpaquePointer
    var secret: String?
    var parser = StorageReplyParser()
    var queued: [StorageReply] = []
    var bytes = 0
    var writeState: RemoteWriteState = .notAttempted
    var replyCode: Int?

    init(selection: PrinterSelectionLease, accessCode: String, verifier: PeerVerifier, cancellation: Cancellation,
         limits: TransferLimits, controlPort: UInt16) throws {
        guard String(cString: ftpo_library_version()) == "OpenSSL 3.5.9 29 Sep 2026" else { throw TransferFailure(.dependencyRejected) }
        self.selection = selection; secret = accessCode
        self.verifier = VerifierBox(verifier); self.cancellation = cancellation; self.limits = limits
        self.controlPort = controlPort
        deadline = ftpo_now() + limits.wholeOperationSeconds
        let context = Unmanaged.passUnretained(self.verifier).toOpaque()
        guard let t = ftpo_create(selection.selection.ip, selection.selection.serial, deadline, verifyCallback, context) else {
            throw TransferFailure(.invalidInput)
        }
        transport = t
    }
    deinit { ftpo_destroy(transport) }

    /// Connect, verify, log in once, run the operation, QUIT. The socket is
    /// always closed when the engine is released.
    func run<T>(_ operation: () throws -> T) throws -> T {
        ftpu_enter(cancellation.raw); defer { ftpu_leave(); secret = nil }
        do {
            try check(); try phaseDeadline()
            try success(ftpo_connect_control(transport, controlPort))
            let greeting = try reply()
            if greeting.code == 120 { try expect([220], try reply()) } else { try expect([220], greeting) }
            try send("USER bblp")
            let user = try reply()
            if user.code == 331 {
                guard let secret else { throw failure(.protocolRejected) }
                try send("PASS " + secret); self.secret = nil
                try expect([230], try reply())
            } else { try expect([230], user); secret = nil }
            let value = try operation()
            try? send("QUIT")
            return value
        } catch let e as TransferFailure {
            if !selection.isCurrent { throw failure(.staleSelection) }
            if cancellation.cancelled { throw failure(.cancelled) }
            throw TransferFailure(e.code, state: writeState, bytes: bytes, reply: e.replyCode ?? replyCode)
        } catch {
            if !selection.isCurrent { throw failure(.staleSelection) }
            if cancellation.cancelled { throw failure(.cancelled) }
            throw failure(.protocolRejected)
        }
    }

    // MARK: Operations

    func list(_ directory: PrinterStoragePath, mode: PrinterStorageListingMode) throws -> ListingAttempt {
        let verb: String
        switch mode {
        case .mlsd: verb = "MLSD"
        case .list: verb = "LIST"
        case .nlst: verb = "NLST"
        case .automatic: throw failure(.invalidInput)
        }
        try protectData()
        var data = Data()
        let outcome = try transfer(directory.commandArgument.map { verb + " " + $0 } ?? verb,
                                   unsupported: [500, 501, 502, 504]) { chunk in
            guard chunk.count <= PrinterStorageClient.maximumListingBytes - data.count else { throw failure(.tooLarge) }
            data.append(contentsOf: chunk); bytes = data.count
        }
        switch outcome {
        case .unsupported(let code): return .unsupported(code)
        case .completed(let code):
            let parsed = try PrinterStorageListingParser.parse(data, mode: mode, directory: directory)
            return .listed(PrinterStorageListing(directory: directory, entries: parsed.entries, mode: mode,
                                                 skippedLines: parsed.skipped, serverCompletionCode: code))
        }
    }

    func download(_ file: PrinterStoragePath, output: ExclusiveOutputFile, maximum: Int64,
                  progress: @Sendable (PrinterStorageProgress) -> Void) throws -> PrinterStorageDownloadReceipt {
        guard let argument = file.commandArgument else { throw failure(.invalidInput) }
        try protectData()
        let declared = try size(argument)
        if let declared, declared > maximum { throw failure(.tooLarge) }
        var digest = SHA256(), received: Int64 = 0, reported: Int64 = 0
        var pending: [UInt8] = []
        pending.reserveCapacity(65_536)
        func flush() throws {
            guard !pending.isEmpty else { return }
            try pending.withUnsafeBytes { try output.write($0) }
            pending.removeAll(keepingCapacity: true)
        }
        progress(PrinterStorageProgress(receivedBytes: 0, declaredBytes: declared))
        let outcome = try transfer("RETR " + argument, unsupported: []) { chunk in
            let count = Int64(chunk.count)
            guard count <= maximum - received else { throw failure(.tooLarge) }
            if let declared, count > declared - received { throw failure(.integrityMismatch) }
            digest.update(bufferPointer: chunk)
            pending.append(contentsOf: chunk); received += count; bytes = Int(clamping: received)
            if pending.count >= 65_536 { try flush() }
            if received - reported >= 262_144 {
                reported = received
                progress(PrinterStorageProgress(receivedBytes: received, declaredBytes: declared))
            }
        }
        try flush()
        guard case .completed(let code) = outcome else { throw failure(.protocolRejected) }
        if let declared, received != declared { throw failure(.integrityMismatch) }
        progress(PrinterStorageProgress(receivedBytes: received, declaredBytes: declared))
        return PrinterStorageDownloadReceipt(path: file, byteCount: received, declaredSize: declared,
            sha256: digest.finalize().map { String(format: "%02x", $0) }.joined(), serverCompletionCode: code)
    }

    private struct PrefixFilled: Error {}

    func prefix(_ file: PrinterStoragePath, limit: Int) throws -> PrinterStoragePrefix {
        guard let argument = file.commandArgument, limit > 0 else { throw failure(.invalidInput) }
        try protectData()
        let declared = try size(argument)
        var collected: [UInt8] = []
        collected.reserveCapacity(Int(min(Int64(limit), declared ?? Int64(limit))))
        do {
            let outcome = try transfer("RETR " + argument, unsupported: []) { chunk in
                if let declared, Int64(collected.count) + Int64(chunk.count) > declared { throw failure(.integrityMismatch) }
                collected.append(contentsOf: chunk.prefix(limit - collected.count)); bytes = collected.count
                // Enough: leave the rest unread. The engine's release closes
                // both channels, which is how a cancelled download ends too.
                if collected.count >= limit { throw PrefixFilled() }
            }
            guard case .completed = outcome else { throw failure(.protocolRejected) }
            if let declared, Int64(collected.count) != declared { throw failure(.integrityMismatch) }
            return PrinterStoragePrefix(path: file, data: Data(collected), declaredSize: declared, isWholeFile: true)
        } catch is PrefixFilled {
            // Exactly `limit` bytes of a file that is at least that long.
            return PrinterStoragePrefix(path: file, data: Data(collected), declaredSize: declared,
                                        isWholeFile: declared.map { $0 == Int64(collected.count) } ?? false)
        }
    }

    func delete(_ file: PrinterStoragePath) throws -> PrinterStorageDeleteReceipt {
        guard let argument = file.commandArgument else { throw failure(.invalidInput) }
        // From here the server may act on it, so a lost answer is uncertain.
        try send("DELE " + argument)
        let answer = try reply()
        if answer.code >= 400 { writeState = .notAttempted; throw failure(.remoteRejected) }
        try expect([250], answer)
        return PrinterStorageDeleteReceipt(path: file, serverCompletionCode: answer.code)
    }

    // MARK: Protocol steps

    private func protectData() throws {
        for command in ["PBSZ 0", "PROT P", "TYPE I"] { try send(command); try expect([200], try reply()) }
    }

    /// SIZE in bytes, or nil when the server doesn't implement it.
    private func size(_ argument: String) throws -> Int64? {
        try send("SIZE " + argument)
        let answer = try reply()
        if [500, 501, 502, 504].contains(answer.code) { return nil }
        try expect([213], answer)
        guard answer.lines.count == 1, let line = answer.lines.first, line.utf8.count > 4 else { throw failure(.protocolRejected) }
        let digits = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
        guard (1...19).contains(digits.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int64(digits) else { throw failure(.protocolRejected) }
        return value
    }

    enum TransferOutcome { case completed(Int), unsupported(Int) }

    /// EPSV, connect the data channel to the selected address, send the
    /// command, require 125/150, resume the control TLS session with the same
    /// leaf, read until the peer's close_notify, close, then require 226/250.
    private func transfer(_ command: String, unsupported: Set<Int>,
                          sink: (UnsafeRawBufferPointer) throws -> Void) throws -> TransferOutcome {
        try send("EPSV")
        let passive = try reply()
        try expect([229], passive)
        let port = try passivePort(passive)
        try trust(); try phaseDeadline(); try success(ftpo_prepare_data(transport, port))
        try check()
        try send(command)
        let preliminary = try reply()
        if unsupported.contains(preliminary.code) { return .unsupported(preliminary.code) }
        try expect([125, 150], preliminary)
        try phaseDeadline(); try success(ftpo_handshake_data(transport)); try trust()
        guard ftpo_flag(transport, FTPO_DATA_RESUMED) == 1,
              ftpo_flag(transport, FTPO_CACHED_LEAF_MATCHED) == 1 else { throw failure(.sessionNotResumed) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            try check(); try phaseDeadline()
            let count = ftpo_data_read(transport, &buffer, buffer.count)
            if count == FTPO_WANT_IO { try success(ftpo_wait_ready(transport, 0, 1)); continue }
            if count == FTPO_EOF { try success(ftpo_close_data_write(transport)); break }
            try success(count)
            try buffer.withUnsafeBytes { try sink(UnsafeRawBufferPointer(rebasing: $0[0..<Int(count)])) }
        }
        let final = try reply()
        try expect([226, 250], final)
        try trust(); try check()
        return .completed(final.code)
    }

    /// The audited EPSV rule (ports 50000-50100, no host), applied to the
    /// single reply line through the upload path's own parser.
    private func passivePort(_ reply: StorageReply) throws -> UInt16 {
        guard reply.lines.count == 1, let line = reply.lines.first, line.utf8.allSatisfy({ (32...126).contains($0) }) else {
            throw failure(.protocolRejected)
        }
        var audited = FTPListingReplyParser()
        do {
            let parsed = try audited.append(Data((line + "\r\n").utf8))
            guard parsed.count == 1 else { throw failure(.protocolRejected) }
            return try parsed[0].extendedPassivePort()
        } catch { throw failure(.protocolRejected) }
    }

    private func reply() throws -> StorageReply {
        try check(); try phaseDeadline()
        if !queued.isEmpty { let next = queued.removeFirst(); replyCode = next.code; return next }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            try check()
            let count = ftpo_control_read(transport, &buffer, buffer.count)
            if count == FTPO_WANT_IO { try success(ftpo_wait_ready(transport, 1, 0)); continue }
            try success(count)
            let replies = try parser.append(buffer.prefix(Int(count)))
            guard let first = replies.first else { continue }
            queued.append(contentsOf: replies.dropFirst())
            replyCode = first.code
            return first
        }
    }

    /// No pipelining: a command is sent only when every reply so far has been
    /// consumed, so an unsolicited reply can never be read as an answer.
    private func send(_ command: String) throws {
        try check(); try trust(); try phaseDeadline()
        guard queued.isEmpty, !parser.hasPartialReply else { throw failure(.protocolRejected) }
        guard command.utf8.count < 4094, !command.utf8.contains(10), !command.utf8.contains(13), !command.utf8.contains(0) else {
            throw failure(.invalidInput)
        }
        var wire = Array((command + "\r\n").utf8)
        defer { _ = wire.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        if command.hasPrefix("DELE ") {
            try selection.admitWrite()
            guard !cancellation.cancelled, ftpo_now() < deadline else { throw failure(.cancelled) }
            // The write is admitted: a concurrent invalidation cancels it, but
            // bytes already queued cannot be recalled and remain uncertain.
            writeState = .uncertain
        }
        try success(wire.withUnsafeBufferPointer { ftpo_control_send(transport, $0.baseAddress, $0.count) })
    }

    private func expect(_ codes: [Int], _ reply: StorageReply) throws {
        guard codes.contains(reply.code) else { throw failure(reply.code >= 400 ? .remoteRejected : .protocolRejected) }
    }
    private func trust() throws {
        try check()
        do { try verifier.verifier.revalidate() } catch { throw failure(.certificateRejected) }
    }
    private func phaseDeadline() throws {
        try check(); try success(ftpu_set_deadline(transport, min(deadline, ftpo_now() + limits.idleSeconds)))
    }
    private func check() throws {
        guard selection.isCurrent else { throw failure(.staleSelection) }
        guard !cancellation.cancelled else { throw failure(.cancelled) }
        guard ftpo_now() < deadline else { throw failure(.timeout) }
    }
    private func success(_ result: Int32) throws {
        guard result > 0 else {
            try check()
            let code: TransferFailureCode
            switch ftpo_error(transport) {
            case FTPO_ERR_TIMEOUT: code = .timeout
            case FTPO_ERR_CERTIFICATE, FTPO_ERR_IDENTITY: code = .certificateRejected
            case FTPO_ERR_NOT_RESUMED, FTPO_ERR_NO_SESSION: code = .sessionNotResumed
            case FTPO_ERR_CONNECT, FTPO_ERR_CONTROL_TLS: code = .connectionFailed
            default: code = .dataFailed
            }
            throw failure(code)
        }
    }
    private func failure(_ code: TransferFailureCode) -> TransferFailure {
        TransferFailure(code, state: writeState, bytes: bytes, reply: replyCode)
    }
}
