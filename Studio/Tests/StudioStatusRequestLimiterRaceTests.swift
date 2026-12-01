import XCTest
@testable import Studio

final class StudioStatusRequestFailureRaceTests: XCTestCase {
    func testFailedFirstLegLeavesUnknownReplacementDeferredWithoutSecondPushall() {
        var time: TimeInterval = 0
        let limiter = StudioStatusRequestLimiter(clock: { time })
        var fakePushalls = 0
        func attempt() -> StudioStatusRequestLimiter.Decision {
            let result = limiter.request(serial: "synthetic-printer")
            if result == .sent { fakePushalls += 1 }
            return result
        }
        XCTAssertEqual(attempt(), .sent)
        // The first synthetic route fails before reporting any model/status.
        time = 10
        XCTAssertEqual(attempt(), .deferred(age: 10, delay: 290))
        XCTAssertEqual(fakePushalls, 1, "P1-safe limit survives a failed route, but the replacement must await status")
    }
}
