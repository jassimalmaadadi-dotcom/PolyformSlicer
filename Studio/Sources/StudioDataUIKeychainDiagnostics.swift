#if targetEnvironment(simulator)
import Foundation
import Security

@MainActor enum StudioDataUIKeychainDiagnostics {
    private(set) static var firstFailure: String?
    static func capture(_ status: OSStatus, operation: String, ordinal: Int, allowNotFound: Bool = true) {
        guard firstFailure == nil, status != errSecSuccess, !(allowNotFound && status == errSecItemNotFound) else { return }
        firstFailure = "\(operation)|\(ordinal)|\(status)"
        StudioDataUIFixture.shared.recordKeychainFailure(firstFailure!)
    }
}
#endif
