import Foundation

/// Shared by explicit native report startup only. This does not grant access
/// to the older report-reader service or to any caller-selected service name.
enum ReportCredentialBridge {
    static func read(account: String,
                     provider: (String, String) throws -> Data = { try KeychainCredentialProvider().readAccessCode(service: $0, account: $1) }) throws -> Data {
        guard LinkJSON.isHex(account, count: 64) else { throw LinkConfigurationError.invalid }
        var bytes = try provider(LinkConfiguration.keychainServiceBase, account)
        do { _ = try AccessCode.validated(bytes); return bytes }
        catch { bytes.resetBytes(in: 0..<bytes.count); throw error }
    }
}
