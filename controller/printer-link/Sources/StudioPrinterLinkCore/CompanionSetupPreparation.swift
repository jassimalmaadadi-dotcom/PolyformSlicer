import Foundation

/// A cancelled filesystem/Keychain call may remain blocked in macOS. Keep the
/// process-wide slot until its worker actually exits; retries cannot add workers.
final class CompanionSetupPreparation: @unchecked Sendable {
    enum Failure: Error, LocalizedError {
        case alreadyPreparing
        var errorDescription: String? {
            "Polyform Slicer Companion is still checking the previous setup request. Finish any macOS access prompt, then try again. Your saved connection is kept."
        }
    }
    static let shared = CompanionSetupPreparation()
    private let lock = NSLock()
    private var preparing = false

    private func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !preparing else { return false }
        preparing = true; return true
    }
    private func release() {
        lock.lock(); preparing = false; lock.unlock()
    }
    func run(_ operation: @escaping @Sendable () throws -> Data) async throws -> Data {
        try Task.checkCancellation()
        guard claim() else { throw Failure.alreadyPreparing }
        let worker = Task.detached(priority: .userInitiated) { [self] in
            defer { release() }
            try Task.checkCancellation()
            var payload = try operation()
            do { try Task.checkCancellation() }
            catch { payload.resetBytes(in: 0..<payload.count); throw error }
            return payload
        }
        // Cancellation is cooperative: it does not pretend POSIX open or a
        // Keychain authorization can be interrupted. UI is free while awaiting.
        return try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: { worker.cancel() })
    }
}
