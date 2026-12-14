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

    func testPrintReadCooldownsAreIndependentAndDoNotSpeedUpMonitoring() {
        var now: TimeInterval = 100
        let limiter = StudioStatusRequestLimiter(clock: { now })
        for serial in ["P1S", "P2S"] {
            XCTAssertEqual(limiter.request(serial: serial), .sent)
        }
        now += 31
        for serial in ["P1S", "P2S"] {
            XCTAssertEqual(limiter.request(serial: serial), .deferred(age: 31, delay: 269))
            XCTAssertEqual(limiter.requestForPrint(.review, serial: serial), .sent)
            XCTAssertEqual(limiter.requestForPrint(.afterUpload, serial: serial), .sent)
            for _ in 0..<20 {
                XCTAssertEqual(limiter.requestForPrint(.review, serial: serial), .deferred(age: 0, delay: 10))
                XCTAssertEqual(limiter.requestForPrint(.afterUpload, serial: serial), .deferred(age: 0, delay: 3))
            }
        }
        now += 3
        XCTAssertEqual(limiter.requestForPrint(.afterUpload, serial: "P1S"), .sent)
        XCTAssertEqual(limiter.requestForPrint(.review, serial: "P1S"), .deferred(age: 3, delay: 7))
        now += 7
        XCTAssertEqual(limiter.requestForPrint(.review, serial: "P1S"), .sent)
        XCTAssertEqual(limiter.request(serial: "P1S"), .deferred(age: 0, delay: 300))
        XCTAssertEqual(limiter.request(serial: "P2S"), .deferred(age: 10, delay: 290))
    }
}
