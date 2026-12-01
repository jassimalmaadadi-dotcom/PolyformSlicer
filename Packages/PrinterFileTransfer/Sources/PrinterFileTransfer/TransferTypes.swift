import Foundation
import CryptoKit
import Darwin
import CameraTrustPolicy
import CPrinterTransferTransport

public enum TransferFailureCode: String, Sendable {
    case invalidInput, packageChanged, staleSelection, cancelled, timeout, operationInProgress
    case certificateRejected, connectionFailed, sessionNotResumed, protocolRejected
    case remoteRejected, dataFailed, integrityMismatch, dependencyRejected
    /// Storage browsing only: a download or listing exceeded its byte/entry bound.
    case tooLarge
}

public enum RemoteWriteState: String, Sendable {
    case notAttempted, uncertain, completed226
}

/// Deliberately contains no server text, address, serial, credential, or path.
public struct TransferFailure: Error, Sendable {
    public let code: TransferFailureCode
    public let remoteWriteState: RemoteWriteState
    public let confirmedPayloadBytes: Int
    public let replyCode: Int?
    init(_ code: TransferFailureCode, state: RemoteWriteState = .notAttempted, bytes: Int = 0, reply: Int? = nil) {
        self.code = code; remoteWriteState = state; confirmedPayloadBytes = bytes; replyCode = reply
    }
}

final class Cancellation: @unchecked Sendable {
    let raw: OpaquePointer
    init() throws { guard let p = ftpu_cancel_create() else { throw TransferFailure(.invalidInput) }; raw = p }
    deinit { ftpu_cancel_destroy(raw) }
    func cancel() { ftpu_cancel(raw) }
    var cancelled: Bool { ftpu_is_cancelled(raw) != 0 }
}

/// App selection changes MUST invalidate the old lease. This cancels its active
/// operation and prevents queued work from authenticating to a stale selection.
public final class PrinterSelectionLease: @unchecked Sendable {
    let selection: CameraSelection
    let identity = UUID()
    private let lock = NSLock()
    private var valid = true
    private var active: [UUID: Cancellation] = [:]
    public init(serial: String, ipv4: String, generation: UUID) throws {
        selection = try CameraSelection(serial: serial, ip: ipv4, generation: generation)
    }
    public func invalidate() {
        lock.lock(); valid = false; let tokens = Array(active.values); lock.unlock()
        tokens.forEach { $0.cancel() }
    }
    var isCurrent: Bool { lock.lock(); defer { lock.unlock() }; return valid }
    /// Read-only cancellation state; does not grant or renew a selection.
    public var isValid: Bool { isCurrent }
    /// Linearize admission only. Never hold this lock across socket I/O;
    /// invalidation cancels attached work without waiting for the write.
    func admitWrite() throws {
        lock.lock(); defer { lock.unlock() }
        guard valid else { throw TransferFailure(.staleSelection) }
    }
    func attach(_ cancellation: Cancellation, id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        guard valid else { throw TransferFailure(.staleSelection) }
        active[id] = cancellation
    }
    func detach(_ id: UUID) { lock.lock(); active[id] = nil; lock.unlock() }
}

/// Relative to the authenticated login directory. No unverified storage folder
/// is guessed. The server's accepted storage namespace remains a live gate.
public struct OwnedRemoteFile: Sendable, Equatable {
    public let filename: String
    let selectionIdentity: UUID
    let packageSHA256: String
    let byteCount: Int
    init(selection: PrinterSelectionLease, package: ImmutablePrintPackage) {
        filename = "native-" + UUID().uuidString.lowercased() + ".gcode.3mf"
        selectionIdentity = selection.identity; packageSHA256 = package.sha256; byteCount = package.byteCount
    }
}

public enum TransferPhase: String, Sendable {
    case connecting, authenticating, protectingData, uploading, awaitingCompletion, completed, verifying
}
public struct TransferProgress: Sendable {
    public let phase: TransferPhase
    public let confirmedBytes: Int
    public let totalBytes: Int
}

public struct UploadReceipt: Sendable {
    public let ownedFile: OwnedRemoteFile
    public let bytesSent: Int
    public let sha256: String
    public let serverCompletionCode = 226
    public let printerAccepted = false
    public let contentVerified = false
}
public struct ContentVerificationReceipt: Sendable {
    public let ownedFile: OwnedRemoteFile
    public let bytesCompared: Int
    public let sha256: String
    public let serverCompletionCode = 226
    public let printerAccepted = false
    public func matches(_ upload: UploadReceipt, selection: PrinterSelectionLease) -> Bool {
        selection.isCurrent && ownedFile.selectionIdentity == selection.identity &&
            ownedFile == upload.ownedFile && sha256 == upload.sha256 && bytesCompared == upload.bytesSent
    }
}

public struct TransferLimits: Sendable {
    public let wholeOperationSeconds: Double
    public let idleSeconds: Double
    public init(wholeOperationSeconds: Double = 300, idleSeconds: Double = 15) throws {
        guard wholeOperationSeconds.isFinite, idleSeconds.isFinite,
              (1...1800).contains(wholeOperationSeconds), (0.1...60).contains(idleSeconds),
              idleSeconds <= wholeOperationSeconds else { throw TransferFailure(.invalidInput) }
        self.wholeOperationSeconds = wholeOperationSeconds; self.idleSeconds = idleSeconds
    }
}
