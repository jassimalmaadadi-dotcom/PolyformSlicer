import Foundation
import PrinterFileTransfer

struct UploadRequest {
    let jobID: String
    let artifact: URL
    let sha256: String
    let byteCount: Int
    let host: String
    let serial: String
    /// Leaf-first chain the MQTT session's pinned policy accepted.
    let chain: [Data]
    /// The MQTT session this upload is bound to (the selection lease generation).
    let session: UUID
    let accessCode: String
}

struct UploadFailure: Error, Equatable {
    let stage: LinkStage
    let code: String
}

/// Re-hash plus FTPS upload. Callbacks may arrive on any thread.
protocol ArtifactUploading {
    func upload(_ request: UploadRequest, progress: @escaping @Sendable (Int) -> Void,
                completion: @escaping @Sendable (Result<String, UploadFailure>) -> Void) -> (() -> Void)
}

/// Production upload: the iPad's sequence (StudioLANPrint.swift:147-166).
/// The staged 0400 artifact is re-hashed into a private immutable snapshot
/// against the controller's recorded SHA-256 and size, then sent with implicit
/// FTPS to the USB stick under a generated native-<uuid>.gcode.3mf name, bound
/// to the certificate chain this helper's own MQTT session verified.
struct PrinterFileUploader: ArtifactUploading {
    func upload(_ request: UploadRequest, progress: @escaping @Sendable (Int) -> Void,
                completion: @escaping @Sendable (Result<String, UploadFailure>) -> Void) -> (() -> Void) {
        let artifact = request.artifact, sha = request.sha256, count = request.byteCount
        let serial = request.serial, host = request.host, chain = request.chain
        let session = request.session, code = request.accessCode
        let task = Task.detached(priority: .userInitiated) {
            let package: ImmutablePrintPackage
            do {
                package = try ImmutablePrintPackage(file: artifact, expectedSHA256: sha, expectedByteCount: count)
            } catch {
                completion(.failure(UploadFailure(stage: .preflight, code: Self.packageCode(error))))
                return
            }
            do {
                let lease = try PrinterSelectionLease(serial: serial, ipv4: host, generation: session)
                let client = try PrinterFileTransferClient(sourceCertificateChainDER: chain)
                let receipt = try await client.upload(package, to: lease, accessCode: code) { value in
                    progress(value.confirmedBytes)
                }
                completion(.success(receipt.ownedFile.filename))
            } catch {
                completion(.failure(UploadFailure(stage: .upload, code: Self.uploadCode(error))))
            }
        }
        return { task.cancel() }
    }

    static func packageCode(_ error: Error) -> String {
        switch (error as? TransferFailure)?.code {
        case .packageChanged?, .integrityMismatch?: return "artifact_changed"
        default: return "artifact_unreadable"
        }
    }

    /// Fixed codes only; TransferFailure carries no server text, path or secret.
    /// "_partial_file_possible" marks a write that may have reached the stick.
    static func uploadCode(_ error: Error) -> String {
        guard let failure = error as? TransferFailure else { return "upload_failed" }
        let names: [TransferFailureCode: String] = [
            .invalidInput: "invalid_input", .packageChanged: "package_changed", .staleSelection: "cancelled",
            .cancelled: "cancelled", .timeout: "timeout", .operationInProgress: "busy",
            .certificateRejected: "certificate_rejected", .connectionFailed: "connection_failed",
            .sessionNotResumed: "session_not_resumed", .protocolRejected: "protocol_rejected",
            .remoteRejected: "remote_rejected", .dataFailed: "data_failed",
            .integrityMismatch: "integrity_mismatch", .dependencyRejected: "dependency_rejected"
        ]
        let base = "upload_" + (names[failure.code] ?? "failed")
        return failure.remoteWriteState == .notAttempted ? base : base + "_partial_file_possible"
    }
}
