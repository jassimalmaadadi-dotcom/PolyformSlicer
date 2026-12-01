import Foundation
import PrinterFileTransfer
import XCTest
@testable import Studio

#if targetEnvironment(simulator)
private final class DelayedStorageBrowser: StudioStorageBrowsing, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: CheckedContinuation<[StudioStorageItem], Error>?
    private var current = true
    @MainActor func isCurrent(for device: StudioDeviceStore) -> Bool { lock.withLock { current } }
    func invalidate() { lock.withLock { current = false } }
    var started: Bool { lock.withLock { pending != nil } }
    func list(_ directory: PrinterStoragePath) async throws -> [StudioStorageItem] {
        try await withCheckedThrowingContinuation { continuation in lock.withLock { pending = continuation } }
    }
    func finish(_ name: String) throws {
        let item = StudioStorageItem(path: try PrinterStoragePath(relativePath: name), kind: .model, size: 1, modified: nil)
        let continuation = lock.withLock { let value = pending; pending = nil; return value }
        continuation?.resume(returning: [item])
    }
    func download(_ file: PrinterStoragePath, to destination: URL, maximumBytes: Int64, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Int64 { throw CancellationError() }
    func delete(_ confirmation: PrinterStorageDeleteConfirmation) async throws { throw CancellationError() }
}

@MainActor final class StudioStorageLeaseTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out waiting for listing"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testLateCancelledListingCannotReplaceNewBrowserResults() async throws {
        let old = DelayedStorageBrowser(), new = DelayedStorageBrowser()
        var useNew = false
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), modelHistory: .fixture(session: UUID()))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("storage-lease-" + UUID().uuidString)
        let store = StudioStorageStore(makeBrowser: { _ in useNew ? new : old }, availability: { _ in true }, ledgerBlock: { nil }, downloadsRoot: root)
        store.appeared(device)
        try await waitUntil { old.started }
        let oldTask = try XCTUnwrap(store.listingTaskForTesting)
        store.disappeared()
        old.invalidate()
        useNew = true
        store.appeared(device)
        try await waitUntil { new.started }
        let newTask = try XCTUnwrap(store.listingTaskForTesting)
        try old.finish("old.3mf")
        await oldTask.value
        XCTAssertTrue(store.isListing, "late old completion must not clear the new task")
        XCTAssertTrue(store.visibleItems().items.isEmpty)
        try new.finish("new.3mf")
        await newTask.value
        XCTAssertFalse(store.isListing)
        XCTAssertEqual(store.visibleItems().items.map(\.name), ["new.3mf"])
    }
}
#endif
