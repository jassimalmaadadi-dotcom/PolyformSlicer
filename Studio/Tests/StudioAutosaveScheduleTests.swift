import XCTest
@testable import Studio

final class StudioAutosaveScheduleTests: XCTestCase {
    private func owner() -> StudioAutosaveSchedule.Owner { .init(projectID: UUID(), generation: 1) }

    func testProductionPolicyCoalescesAndCapsDeadline() throws {
        var schedule = StudioAutosaveSchedule()
        let project = owner()
        XCTAssertEqual(schedule.policy.idle, 10); XCTAssertEqual(schedule.policy.maximum, 120)
        XCTAssertEqual(try XCTUnwrap(schedule.record(owner: project, revision: 1, at: 100)).deadline, 110)
        XCTAssertEqual(try XCTUnwrap(schedule.record(owner: project, revision: 2, at: 109)).deadline, 119)
        XCTAssertEqual(try XCTUnwrap(schedule.record(owner: project, revision: 3, at: 217)).deadline, 220)
        XCTAssertEqual(try XCTUnwrap(schedule.record(owner: project, revision: 4, at: 221)).deadline, 220)
    }

    func testOlderCompletionAndResetCannotClearNewEdits() throws {
        var schedule = StudioAutosaveSchedule(policy: .init(idle: 2, maximum: 8))
        let project = owner()
        let first = try XCTUnwrap(schedule.record(owner: project, revision: 1, at: 3))
        let second = try XCTUnwrap(schedule.record(owner: project, revision: 2, at: 4))
        XCTAssertFalse(schedule.complete(first)); XCTAssertEqual(schedule.pending, second)
        XCTAssertTrue(schedule.complete(second)); XCTAssertNil(schedule.pending)
        let third = try XCTUnwrap(schedule.record(owner: project, revision: 3, at: 5))
        schedule.reset()
        let afterReset = try XCTUnwrap(schedule.record(owner: project, revision: 3, at: 6))
        XCTAssertFalse(schedule.complete(third)); XCTAssertEqual(schedule.pending, afterReset)
    }

    func testProjectAndGenerationReplacementStartNewWindow() throws {
        var schedule = StudioAutosaveSchedule()
        let firstOwner = owner()
        let first = try XCTUnwrap(schedule.record(owner: firstOwner, revision: 1, at: 10))
        let replaced = StudioAutosaveSchedule.Owner(projectID: firstOwner.projectID, generation: 2)
        let second = try XCTUnwrap(schedule.record(owner: replaced, revision: 1, at: 25))
        XCTAssertEqual(second.deadline, 35); XCTAssertFalse(schedule.complete(first))
        let third = try XCTUnwrap(schedule.record(owner: owner(), revision: 1, at: 30))
        XCTAssertEqual(third.deadline, 40); XCTAssertFalse(schedule.complete(second))
        XCTAssertTrue(schedule.complete(third))
    }

    func testInvalidAndBackwardsTimesDoNotMutatePending() throws {
        var schedule = StudioAutosaveSchedule()
        let project = owner()
        let valid = try XCTUnwrap(schedule.record(owner: project, revision: 1, at: 10))
        for time in [-1, Double.nan, Double.infinity, -Double.infinity, 9] {
            XCTAssertNil(schedule.record(owner: project, revision: 2, at: time))
            XCTAssertEqual(schedule.pending, valid)
        }
        var overflow = StudioAutosaveSchedule(policy: .init(idle: .greatestFiniteMagnitude, maximum: 120))
        XCTAssertNil(overflow.record(owner: project, revision: 1, at: .greatestFiniteMagnitude))
        XCTAssertNil(overflow.pending)
    }
}
