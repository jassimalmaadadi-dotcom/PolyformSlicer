import XCTest
@testable import Studio

final class StudioStatusRequestLimiterTests: XCTestCase {
    func testH2CRefreshAndP1ReconnectsUsePerSerialPolicy() {
        var time: TimeInterval = 0
        let limiter = StudioStatusRequestLimiter(clock: { time })
        XCTAssertEqual(limiter.request(serial: "h2c-fixture"), .sent)
        limiter.observeFullModel("O1C2", serial: "h2c-fixture")
        XCTAssertEqual(limiter.request(serial: "p1-fixture"), .sent)
        limiter.observeFullModel("C12", serial: "p1-fixture")
        time = 10
        XCTAssertEqual(limiter.request(serial: "h2c-fixture"), .sent)
        XCTAssertEqual(limiter.request(serial: "p1-fixture"), .deferred(age: 10, delay: 290))
        for second in stride(from: 20, through: 100, by: 20) {
            time = TimeInterval(second)
            XCTAssertEqual(limiter.request(serial: "p1-fixture"), .deferred(age: time, delay: 300 - time))
        }
        time = 300
        XCTAssertEqual(limiter.request(serial: "p1-fixture"), .sent)
    }

    func testUnknownAndAbsentModelStayConservative() {
        var time: TimeInterval = 0
        let limiter = StudioStatusRequestLimiter(clock: { time })
        XCTAssertEqual(limiter.request(serial: "unknown-fixture"), .sent)
        limiter.observeFullModel(nil, serial: "unknown-fixture")
        time = 10
        XCTAssertEqual(limiter.request(serial: "unknown-fixture"), .deferred(age: 10, delay: 290))
    }
}
