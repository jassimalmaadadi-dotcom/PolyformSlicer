import Foundation
import CryptoKit
import CameraTrustPolicy
import CPrinterTransferTransport
import FTPControlProtocol
import FTPListingProtocol

protocol PeerVerifier: AnyObject {
    func admit(_ chain: [Data]) throws
    func revalidate() throws
}
final class VendorPeerVerifier: PeerVerifier {
    private let policy: VendorChainCompletionPolicy
    private var chain: [Data] = []
    init(sourceDER: [Data], selection: PrinterSelectionLease) throws {
        policy = try VendorChainCompletionPolicy(ftpsSourceDER: sourceDER, selection: selection.selection)
    }
    // Internal synthetic loopback fixtures only. Public clients choose no roots.
    init(policy: VendorChainCompletionPolicy) { self.policy = policy }
    func admit(_ chain: [Data]) throws {
        guard self.chain.isEmpty else { throw TransferFailure(.certificateRejected) }
        try policy.validateTransferPeer(peerDER: chain); self.chain = chain
    }
    func revalidate() throws { try policy.validateTransferPeer(peerDER: chain) }
}
final class VerifierBox {
    let verifier: PeerVerifier
    init(_ verifier: PeerVerifier) { self.verifier = verifier }
}
let verifyCallback: ftpo_verify_callback = { context, certificates, sizes, count in
    guard let context, let certificates, let sizes, (1...16).contains(count) else { return 0 }
    let verifier = Unmanaged<VerifierBox>.fromOpaque(context).takeUnretainedValue().verifier
    var chain: [Data] = []
    for index in 0..<count {
        guard let bytes = certificates[index], (1...65_536).contains(sizes[index]) else { return 0 }
        chain.append(Data(bytes: bytes, count: sizes[index]))
    }
    do { try verifier.admit(chain); return 1 } catch { return 0 }
}

/// Every call opens exactly one fresh control session and at most one data
/// session. No retry, cleartext downgrade, overwrite API, cleanup, or print API.
public final class PrinterFileTransferClient: @unchecked Sendable {
    private let sourceDER: [Data]
    private let limits: TransferLimits
    private let controlPort: UInt16
    private let testVerifier: ((PrinterSelectionLease) throws -> PeerVerifier)?
    private let worker = DispatchQueue(label: "native.printer-file-transfer", qos: .utility)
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

    public func upload(_ package: ImmutablePrintPackage, to selection: PrinterSelectionLease, accessCode: String,
                       progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> UploadReceipt {
        let owned = OwnedRemoteFile(selection: selection, package: package)
        let engine = try await execute(package, owned: owned, selection: selection, accessCode: accessCode, download: false, progress: progress)
        return UploadReceipt(ownedFile: owned, bytesSent: engine, sha256: package.sha256)
    }

    /// Optional separate read operation, requiring the exact successful upload
    /// receipt and immutable package. SIZE is deliberately not a digest check.
    public func verifyOwnedUpload(_ receipt: UploadReceipt, package: ImmutablePrintPackage,
                                  selection: PrinterSelectionLease, accessCode: String,
                                  progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> ContentVerificationReceipt {
        guard receipt.ownedFile.selectionIdentity == selection.identity,
              receipt.ownedFile.packageSHA256 == package.sha256,
              receipt.ownedFile.byteCount == package.byteCount else { throw TransferFailure(.invalidInput) }
        let count = try await execute(package, owned: receipt.ownedFile, selection: selection, accessCode: accessCode, download: true, progress: progress)
        return ContentVerificationReceipt(ownedFile: receipt.ownedFile, bytesCompared: count, sha256: package.sha256)
    }

    private func execute(_ package: ImmutablePrintPackage, owned: OwnedRemoteFile, selection: PrinterSelectionLease,
                         accessCode: String, download: Bool, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> Int {
        guard FTPControlInput.validAccessCode(accessCode) else { throw TransferFailure(.invalidInput) }
        try beginOperation()
        defer { endOperation() }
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
                        let engine = try TransferEngine(package: package, owned: owned, selection: selection,
                            accessCode: accessCode, verifier: verifier, cancellation: cancellation,
                            limits: self.limits, controlPort: self.controlPort, download: download, progress: progress)
                        continuation.resume(returning: try engine.run())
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

private final class TransferEngine {
    let package: ImmutablePrintPackage, owned: OwnedRemoteFile, selection: PrinterSelectionLease
    let verifier: VerifierBox, cancellation: Cancellation, limits: TransferLimits, controlPort: UInt16, download: Bool
    let progress: @Sendable (TransferProgress) -> Void
    let deadline: Double
    let transport: OpaquePointer
    var secret: String?
    var parser = FTPListingReplyParser()
    var pendingGreeting: FTPListingReply?
    var bytes = 0
    var writeState: RemoteWriteState = .notAttempted
    var replyCode: Int?

    init(package: ImmutablePrintPackage, owned: OwnedRemoteFile, selection: PrinterSelectionLease,
         accessCode: String, verifier: PeerVerifier, cancellation: Cancellation, limits: TransferLimits,
         controlPort: UInt16, download: Bool, progress: @escaping @Sendable (TransferProgress) -> Void) throws {
        guard String(cString: ftpo_library_version()) == "OpenSSL 3.5.9 29 Sep 2026" else { throw TransferFailure(.dependencyRejected) }
        self.package = package; self.owned = owned; self.selection = selection; secret = accessCode
        self.verifier = VerifierBox(verifier); self.cancellation = cancellation; self.limits = limits
        self.controlPort = controlPort; self.download = download; self.progress = progress
        deadline = ftpo_now() + limits.wholeOperationSeconds
        let context = Unmanaged.passUnretained(self.verifier).toOpaque()
        guard let t = ftpo_create(selection.selection.ip, selection.selection.serial, deadline, verifyCallback, context) else {
            throw TransferFailure(.invalidInput)
        }
        transport = t
    }
    deinit { ftpo_destroy(transport) }

    func run() throws -> Int {
        ftpu_enter(cancellation.raw); defer { ftpu_leave(); secret = nil }
        do {
            try check(); report(.connecting); try phaseDeadline()
            try success(ftpo_connect_control(transport, controlPort))
            let greeting = try reply(allowGreeting: true)
            if greeting.code == 120 { try expect([220], try reply()) } else { try expect([220], greeting) }
            report(.authenticating)
            try send("USER bblp")
            let user = try reply()
            if user.code == 331 {
                guard let secret else { throw failure(.protocolRejected) }
                try send("PASS " + secret); self.secret = nil
                try expect([230], try reply())
            } else { try expect([230], user); secret = nil }
            report(.protectingData)
            for command in ["PBSZ 0", "PROT P", "TYPE I"] { try send(command); try expect([200], try reply()) }
            try send("EPSV")
            let passive = try reply(); try expect([229], passive)
            let port: UInt16
            do { port = try passive.extendedPassivePort() } catch { throw failure(.protocolRejected) }
            try trust(); try phaseDeadline(); try success(ftpo_prepare_data(transport, port))
            try check()
            // Once STOR might reach the server, failures are conservatively
            // uncertain even if no payload chunk was confirmed locally.
            try send((download ? "RETR " : "STOR ") + owned.filename)
            try expect([125, 150], try reply())
            try phaseDeadline(); try success(ftpo_handshake_data(transport)); try trust()
            guard ftpo_flag(transport, FTPO_DATA_RESUMED) == 1,
                  ftpo_flag(transport, FTPO_CACHED_LEAF_MATCHED) == 1 else { throw failure(.sessionNotResumed) }
            if download { try receivePayload() } else { try sendPayload() }
            report(.awaitingCompletion)
            try expect([226], try reply())
            if !download { writeState = .completed226 }
            try trust(); try check()
            // QUIT housekeeping cannot turn a confirmed transfer into an
            // uncertain write or trigger a retry. The socket is always closed.
            try? send("QUIT")
            report(.completed)
            return bytes
        } catch let e as TransferFailure {
            // Cancellation/stale selection outrank the transport's sanitized
            // socket error and retain write uncertainty/completion evidence.
            if !selection.isCurrent { throw failure(.staleSelection) }
            if cancellation.cancelled { throw failure(.cancelled) }
            throw TransferFailure(e.code, state: writeState, bytes: bytes, reply: e.replyCode ?? replyCode)
        } catch {
            if !selection.isCurrent { throw failure(.staleSelection) }
            if cancellation.cancelled { throw failure(.cancelled) }
            throw failure(.protocolRejected)
        }
    }
    func sendPayload() throws {
        report(.uploading)
        var digest = SHA256()
        while bytes < package.byteCount {
            try check(); try phaseDeadline()
            let chunk = try package.chunk(at: bytes, maximumCount: ImmutablePrintPackage.chunkBytes)
            let count = chunk.count
            chunk.withUnsafeBytes { digest.update(bufferPointer: $0) }
            let sent = chunk.withUnsafeBufferPointer { ftpu_data_send(transport, $0.baseAddress, count) }
            try success(sent); bytes += count; report(.uploading)
        }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == package.sha256 else { throw failure(.integrityMismatch) }
        try check(); try phaseDeadline(); try success(ftpu_finish_upload(transport))
    }
    func receivePayload() throws {
        report(.verifying)
        while true {
            try check(); try phaseDeadline()
            var buffer = [UInt8](repeating: 0, count: min(4096, package.byteCount - bytes + 1))
            let count = ftpo_data_read(transport, &buffer, buffer.count)
            if count == FTPO_WANT_IO { try success(ftpo_wait_ready(transport, 0, 1)); continue }
            if count == FTPO_EOF {
                guard bytes == package.byteCount else { throw failure(.integrityMismatch) }
                try success(ftpo_close_data_write(transport)); return
            }
            try success(count)
            let n = Int(count)
            guard n <= package.byteCount - bytes else { throw failure(.integrityMismatch) }
            let expected = try package.chunk(at: bytes, maximumCount: n)
            guard buffer.prefix(n).elementsEqual(expected) else { throw failure(.integrityMismatch) }
            bytes += n; report(.verifying)
        }
    }
    func reply(allowGreeting: Bool = false) throws -> FTPListingReply {
        try check(); try phaseDeadline()
        if let pendingGreeting { self.pendingGreeting = nil; replyCode = pendingGreeting.code; return pendingGreeting }
        while true {
            try check()
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = ftpo_control_read(transport, &buffer, buffer.count)
            if count == FTPO_WANT_IO { try success(ftpo_wait_ready(transport, 1, 0)); continue }
            try success(count)
            let replies = try parser.append(Data(buffer.prefix(Int(count))))
            if replies.isEmpty { continue }
            if allowGreeting, replies.count == 2, replies[0].code == 120, replies[1].code == 220, !parser.hasPartialReply {
                pendingGreeting = replies[1]; replyCode = replies[0].code; return replies[0]
            }
            guard replies.count == 1,
                  !parser.hasPartialReply || (allowGreeting && replies[0].code == 120) else { throw failure(.protocolRejected) }
            replyCode = replies[0].code; return replies[0]
        }
    }
    func send(_ command: String) throws {
        try check(); try trust(); try phaseDeadline()
        guard command.utf8.count < 4094, !command.utf8.contains(10), !command.utf8.contains(13), !command.utf8.contains(0) else { throw failure(.invalidInput) }
        var wire = Array((command + "\r\n").utf8)
        defer { _ = wire.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        if command.hasPrefix("STOR ") {
            try selection.admitWrite()
            guard !cancellation.cancelled, ftpo_now() < deadline else { throw failure(.cancelled) }
            // The write is admitted: a concurrent invalidation cancels it, but
            // bytes already queued cannot be recalled and remain uncertain.
            writeState = .uncertain
        }
        try success(wire.withUnsafeBufferPointer { ftpo_control_send(transport, $0.baseAddress, $0.count) })
    }
    func expect(_ codes: [Int], _ reply: FTPListingReply) throws {
        guard codes.contains(reply.code) else { throw failure(reply.code >= 400 ? .remoteRejected : .protocolRejected) }
    }
    func trust() throws {
        try check()
        do { try verifier.verifier.revalidate() } catch { throw failure(.certificateRejected) }
    }
    func phaseDeadline() throws {
        try check(); try success(ftpu_set_deadline(transport, min(deadline, ftpo_now() + limits.idleSeconds)))
    }
    func check() throws {
        guard selection.isCurrent else { throw failure(.staleSelection) }
        guard !cancellation.cancelled else { throw failure(.cancelled) }
        guard ftpo_now() < deadline else { throw failure(.timeout) }
    }
    func success(_ result: Int32) throws {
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
    func failure(_ code: TransferFailureCode) -> TransferFailure { TransferFailure(code, state: writeState, bytes: bytes, reply: replyCode) }
    func report(_ phase: TransferPhase) { progress(.init(phase: phase, confirmedBytes: bytes, totalBytes: package.byteCount)) }
}
