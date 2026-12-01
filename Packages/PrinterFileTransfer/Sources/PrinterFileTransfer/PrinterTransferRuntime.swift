import Foundation
import CameraTrustPolicy
import CPrinterTransferTransport

public struct PrinterTransferRuntimeReport: Sendable {
    public let libraryVersion: String
    public let tlsContextCreated: Bool
    public let sha256KnownVectorPassed: Bool
    public let pinnedVendorAnchorCount: Int
    public let networkConnectionsOpened = 0
    public let printerTransportQualified = false
}

/// Small no-network integration check: binary pairing, SSL context, SHA-256
/// known vector, and the exact bundled trust resource. No credentials/selection
/// input, TLS handshake, socket, FTP command, or printer operation is involved.
public enum PrinterTransferRuntime {
    public static func check() throws -> PrinterTransferRuntimeReport {
        let version = String(cString: ftpo_library_version())
        guard version == "OpenSSL 3.5.9 29 Sep 2026" else { throw TransferFailure(.dependencyRejected) }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard ftpu_runtime_check(&bytes) == 1,
              bytes.map({ String(format: "%02x", $0) }).joined() == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" else {
            throw TransferFailure(.dependencyRejected)
        }
        let count: Int
        do { count = try PrinterTrustResources.validateBundledAnchors() }
        catch { throw TransferFailure(.certificateRejected) }
        return .init(libraryVersion: version, tlsContextCreated: true, sha256KnownVectorPassed: true, pinnedVendorAnchorCount: count)
    }
}
