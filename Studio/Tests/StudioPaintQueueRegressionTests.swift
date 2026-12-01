import Foundation
import XCTest
@testable import Studio

@MainActor final class StudioPaintQueueRegressionTests: XCTestCase {
    private func sample(_ index: Int, starts: Bool = false, state: Int = 1) -> StudioPaintBatch {
        .init(rays: [(SIMD3(Double(index), 0, 0), SIMD3(0, 0, -1))], starts: starts,
              settings: .init(tool: .circle, radius: 2, state: state, height: 3, angle: 45,
                              overhang: nil, section: nil, camera: SIMD3(0, 0, 100)))
    }
    func testHeldStrokePreserves1200SamplesSettingsAndUndoOrder() async throws {
        let started = expectation(description: "first native stroke entered")
        var gate: CheckedContinuation<Void, Never>?
        var calls = [String](), batches = [StudioPaintBatch]()
        let queue = StudioPaintCommandQueue { _, operation in
            switch operation {
            case .stroke(let batch):
                batches.append(batch); calls.append("stroke")
                if batches.count == 1 {
                    await withCheckedContinuation { continuation in gate = continuation; started.fulfill() }
                }
            case .undo: calls.append("undo")
            default: XCTFail("Unexpected operation")
            }
            return true
        }
        XCTAssertTrue(queue.append(sample(0, starts: true)))
        await fulfillment(of: [started], timeout: 3)
        for index in 1..<1200 { XCTAssertTrue(queue.append(sample(index, starts: index == 800, state: index < 800 ? 1 : 2))) }
        let undo = Task { await queue.submit(.undo) }
        await Task.yield()
        XCTAssertEqual(calls, ["stroke"])
        gate?.resume(); gate = nil
        let accepted = await undo.value; XCTAssertTrue(accepted)
        XCTAssertEqual(batches.flatMap { $0.rays.map { Int($0.0.x) } }, Array(0..<1200))
        XCTAssertTrue(batches.allSatisfy { $0.rays.count <= 512 })
        for batch in batches {
            XCTAssertTrue(batch.rays.allSatisfy { batch.settings.state == (Int($0.0.x) < 800 ? 1 : 2) })
        }
        XCTAssertEqual(batches.filter(\.starts).count, 2)
        XCTAssertEqual(calls.last, "undo"); XCTAssertEqual(queue.count, 0)
    }
    func testLostReplyRetryKeepsOperationIdentityAndPendingFinishOrder() async {
        var attempts = [UUID](), calls = [String]()
        let queue = StudioPaintCommandQueue { id, operation in
            switch operation {
            case .stroke:
                attempts.append(id); calls.append("stroke")
                return attempts.count != 1
            case .finish(let commit): calls.append(commit ? "commit" : "cancel"); return true
            default: return false
            }
        }
        XCTAssertTrue(queue.append(sample(1, starts: true)))
        let initiallyAccepted = await queue.submit(.finish(commit: true))
        XCTAssertFalse(initiallyAccepted); XCTAssertTrue(queue.failed)
        XCTAssertEqual(calls, ["stroke"])
        let retried = await queue.retry(); XCTAssertTrue(retried)
        XCTAssertEqual(attempts.count, 2); XCTAssertEqual(attempts.first, attempts.last)
        XCTAssertEqual(calls, ["stroke", "stroke", "commit"]); XCTAssertEqual(queue.count, 0)
    }
    func testResetIgnoresLateReplyWithoutRemovingNewSessionWork() async {
        let entered = expectation(description: "old native request held")
        var gate: CheckedContinuation<Void, Never>?
        var calls = [Int]()
        let queue = StudioPaintCommandQueue { _, operation in
            if case .stroke(let batch) = operation {
                let index = Int(batch.rays[0].0.x); calls.append(index)
                if index == 1 { await withCheckedContinuation { gate = $0; entered.fulfill() } }
            }
            return true
        }
        XCTAssertTrue(queue.append(sample(1, starts: true)))
        await fulfillment(of: [entered], timeout: 3)
        queue.reset()
        XCTAssertTrue(queue.append(sample(2, starts: true)))
        let completed = await queue.submit(.finish(commit: true)); XCTAssertTrue(completed)
        gate?.resume(); gate = nil
        await Task.yield()
        XCTAssertEqual(calls, [1, 2]); XCTAssertEqual(queue.count, 0); XCTAssertFalse(queue.failed)
    }
}
