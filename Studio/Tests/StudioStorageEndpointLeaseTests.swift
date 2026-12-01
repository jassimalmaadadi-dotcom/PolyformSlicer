import Foundation
import PrinterFileTransfer
import XCTest
@testable import Studio

#if targetEnvironment(simulator)
private final class EndpointLeaseTransport: StudioLANTransport {
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    var verifiedCertificateChain: [Data]? { [Data([1])] } // Synthetic identity only; no TLS is performed.
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { callback = event }
    func disconnect() {}
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { completion(false) }
    func report() {
        callback?(.subscribed)
        callback?(.message(Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"C12","gcode_state":"IDLE"}}"#.utf8)))
    }
}

private final class EndpointLeaseBrowser: StudioStorageBrowsing, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: CheckedContinuation<[StudioStorageItem], Error>?
    private var valid = true
    private let endpoint: StudioPrinterEndpoint
    private let session: String
    init(endpoint: StudioPrinterEndpoint, session: String) { self.endpoint = endpoint; self.session = session }
    @MainActor func isCurrent(for device: StudioDeviceStore) -> Bool {
        lock.withLock { valid } && device.endpoint == endpoint && StudioStorageStore.sessionToken(device) == session
    }
    func invalidate() { lock.withLock { valid = false } }
    var started: Bool { lock.withLock { pending != nil } }
    func list(_ directory: PrinterStoragePath) async throws -> [StudioStorageItem] {
        try await withCheckedThrowingContinuation { value in lock.withLock { pending = value } }
    }
    func finish(_ result: Result<[StudioStorageItem], Error>) {
        let continuation = lock.withLock { let value = pending; pending = nil; return value }
        continuation?.resume(with: result)
    }
    func download(_ file: PrinterStoragePath, to destination: URL, maximumBytes: Int64, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Int64 { throw CancellationError() }
    func delete(_ confirmation: PrinterStorageDeleteConfirmation) async throws { throw CancellationError() }
}

@MainActor final class StudioStorageEndpointLeaseTests: XCTestCase {
    private enum Failure: Error { case delayedOldResponse }
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out waiting for synthetic fixture"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private func item(_ name: String) throws -> StudioStorageItem {
        StudioStorageItem(path: try PrinterStoragePath(relativePath: name), kind: .model, size: 1, modified: nil)
    }
    private func checkLateOldResponse(fails: Bool) async throws {
        let first = EndpointLeaseTransport(), second = EndpointLeaseTransport()
        var next = 0
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { defer { next += 1 }; return next == 0 ? first : second }, modelHistory: .fixture(session: UUID()))
        XCTAssertTrue(device.connect(name: "Fixture A", host: "192.168.1.10", serial: "31BTEST000001", accessCode: "synthetic-a", remember: false))
        first.report()
        try await waitUntil { device.phase == .connected && StudioStorageStore.sessionToken(device) != nil }
        let endpointA = try XCTUnwrap(device.endpoint), sessionA = try XCTUnwrap(StudioStorageStore.sessionToken(device))
        var browsers: [EndpointLeaseBrowser] = []
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("storage-endpoint-lease-" + UUID().uuidString)
        let store = StudioStorageStore(makeBrowser: { current in
            guard let endpoint = current.endpoint, let session = StudioStorageStore.sessionToken(current) else { return nil }
            let browser = EndpointLeaseBrowser(endpoint: endpoint, session: session); browsers.append(browser); return browser
        }, availability: { _ in true }, ledgerBlock: { nil }, downloadsRoot: root)
        store.appeared(device)
        try await waitUntil { browsers.first?.started == true }
        let old = try XCTUnwrap(browsers.first), oldTask = try XCTUnwrap(store.listingTaskForTesting)
        device.disconnect()
        XCTAssertTrue(device.connect(name: "Fixture B", host: "192.168.1.11", serial: "31BTEST000002", accessCode: "synthetic-b", remember: false))
        second.report()
        try await waitUntil { device.phase == .connected && StudioStorageStore.sessionToken(device) != nil }
        XCTAssertNotEqual(device.endpoint, endpointA)
        XCTAssertNotEqual(StudioStorageStore.sessionToken(device), sessionA)
        store.sessionMayHaveChanged(device)
        try await waitUntil { browsers.count == 2 && browsers[1].started }
        let new = browsers[1], newTask = try XCTUnwrap(store.listingTaskForTesting)
        old.finish(fails ? .failure(Failure.delayedOldResponse) : .success([try item("old.3mf")]))
        await oldTask.value
        XCTAssertTrue(store.isListing, "Old completion must not clear the current listing")
        XCTAssertEqual(store.listState, .loading)
        XCTAssertTrue(store.visibleItems().items.isEmpty)
        XCTAssertFalse(store.hasRetainedListing(for: device))
        new.finish(.success([try item("new.3mf")]))
        await newTask.value
        XCTAssertFalse(store.isListing)
        XCTAssertEqual(store.listState, .loaded)
        XCTAssertEqual(store.visibleItems().items.map(\.name), ["new.3mf"])
        XCTAssertTrue(store.hasRetainedListing(for: device))
    }
    func testLateSuccessFromPriorPrinterAndSessionCannotPublish() async throws { try await checkLateOldResponse(fails: false) }
    func testLateFailureFromPriorPrinterAndSessionCannotReplaceLoading() async throws { try await checkLateOldResponse(fails: true) }
}
#endif
