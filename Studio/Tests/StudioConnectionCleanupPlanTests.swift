import XCTest
@testable import Studio

@MainActor final class StudioConnectionCleanupPlanTests: XCTestCase {
    final class Fake: StudioConnectionCleanupAccess {
        enum Failure: Error { case injected }
        var items: [StudioConnectionCleanupPlan.Step: String] = [:]
        var removed: [StudioConnectionCleanupPlan.Step] = []
        var failOnce: StudioConnectionCleanupPlan.Step?
        func fingerprint(for step: StudioConnectionCleanupPlan.Step) throws -> String? { items[step] }
        func remove(_ step: StudioConnectionCleanupPlan.Step) throws {
            if failOnce == step { failOnce = nil; throw Failure.injected }
            removed.append(step); items.removeValue(forKey: step)
        }
    }
    func testPartialFailureResumesOnlyRemainingExactAccounts() throws {
        let printer = StudioConnectionCleanupPlan.Step.printer("fixture-printer")
        let computer = StudioConnectionCleanupPlan.Step.computer("fixture-computer")
        let fake = Fake(); fake.items = [printer: "old-printer", computer: "old-computer", .route: "old-route"]
        let plan = StudioConnectionCleanupPlan(items: [.init(step: printer, fingerprint: "old-printer"),
            .init(step: computer, fingerprint: "old-computer"), .init(step: .route, fingerprint: "old-route")])
        fake.failOnce = computer
        XCTAssertThrowsError(try plan.execute(using: fake))
        XCTAssertEqual(fake.removed, [printer]); XCTAssertEqual(plan.remaining.map(\.step), [computer, .route])
        // The flow requires another explicit confirmation before invoking this retry.
        try plan.execute(using: fake)
        XCTAssertEqual(fake.removed, [printer, computer, .route]); XCTAssertTrue(plan.remaining.isEmpty)
        XCTAssertTrue(fake.items.isEmpty)
    }
    func testReplacementAfterPartialFailureIsPreserved() throws {
        let printer = StudioConnectionCleanupPlan.Step.printer("fixture-printer")
        let computer = StudioConnectionCleanupPlan.Step.computer("fixture-computer")
        let fake = Fake(); fake.items = [printer: "old-printer", computer: "old-computer"]
        let plan = StudioConnectionCleanupPlan(items: [.init(step: printer, fingerprint: "old-printer"), .init(step: computer, fingerprint: "old-computer")])
        fake.failOnce = computer; XCTAssertThrowsError(try plan.execute(using: fake))
        fake.items[computer] = "replacement"
        XCTAssertThrowsError(try plan.execute(using: fake))
        XCTAssertEqual(fake.items[computer], "replacement"); XCTAssertEqual(fake.removed, [printer])
        XCTAssertEqual(plan.remaining.map(\.step), [computer])
    }
}
