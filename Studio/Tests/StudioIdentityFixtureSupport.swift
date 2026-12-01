import Combine
import CryptoKit
import Foundation
@testable import Studio

/// Synchronize only the synthetic history lookup. This never supplies model
/// evidence and does not alter the original status, command, or timeout checks.
@MainActor func settleDeviceIdentityFixture(_ device: StudioDeviceStore) async {
    guard let serial = device.endpoint?.serial else { return }
    let hash = SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02x", $0) }.joined()
    let history = device.modelHistory
    func pending() -> Bool {
        switch history.state(for: hash) {
        case .loading, .recording: return true
        case .clear, .observedH3C, .unavailable: return false
        }
    }
    guard pending() else { return }
    for await _ in history.$revision.values {
        if !pending() { return }
    }
}
