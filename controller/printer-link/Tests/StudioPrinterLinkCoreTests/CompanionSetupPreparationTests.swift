import Foundation
import XCTest
@testable import StudioPrinterLinkCore

private final class PreparationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false, mainThread = false
    private let barrier = DispatchSemaphore(value: 0)
    func blockedPayload() -> Data {
        lock.lock(); entered = true; mainThread = Thread.isMainThread; lock.unlock()
        barrier.wait()
        return Data("synthetic payload; no real credentials".utf8)
    }
    func started() -> Bool { lock.lock(); defer { lock.unlock() }; return entered }
    func ranOnMain() -> Bool { lock.lock(); defer { lock.unlock() }; return mainThread }
    func unblock() { barrier.signal() }
}
final class CompanionSetupPreparationTests: XCTestCase {
    func testCancellationKeepsSingleFlightUntilBlockedWorkerActuallyExits() async throws {
        let preparation = CompanionSetupPreparation(), probe = PreparationProbe()
        let first = Task { try await preparation.run { probe.blockedPayload() } }
        for _ in 0..<200 where !probe.started() { try await Task.sleep(for: .milliseconds(5)) }
        guard probe.started() else { probe.unblock(); first.cancel(); XCTFail("Synthetic worker never started"); return }
        XCTAssertFalse(probe.ranOnMain())
        first.cancel()
        do { _ = try await preparation.run { Data([1]) }; XCTFail("Cancelled blocked worker released its slot early") }
        catch { XCTAssertTrue(error is CompanionSetupPreparation.Failure) }
        probe.unblock()
        do { _ = try await first.value; XCTFail("Cancelled worker returned payload") }
        catch { XCTAssertTrue(error is CancellationError) }
        let next = try await preparation.run { Data([2]) }
        XCTAssertEqual(next,Data([2]))
    }
    func testPrecancelledOperationNeverRunsAndDoesNotClaimSlot() async throws {
        let preparation = CompanionSetupPreparation(), probe = PreparationProbe()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await preparation.run { probe.blockedPayload() }
        }
        do { _ = try await cancelled.value; XCTFail("Precancelled task succeeded") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(probe.started())
        let next = try await preparation.run { Data([3]) }
        XCTAssertEqual(next,Data([3]))
    }
}
