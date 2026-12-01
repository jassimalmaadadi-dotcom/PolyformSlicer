import Foundation
import XCTest
@testable import Studio

final class StudioDeferredStatusBootstrapTests: XCTestCase {
    private func reply(_ sequence: String?, product: String = "Bambu Lab H2C") throws -> Data {
        var info: [String: Any] = ["command": "get_version", "module": [["name": "ota", "product_name": product]]]
        if let sequence { info["sequence_id"] = sequence }
        return try JSONSerialization.data(withJSONObject: ["info": info])
    }

    func testOnlyCurrentPendingProbeAcceptsMatchingVersionOnce() throws {
        var bootstrap = StudioDeferredStatusBootstrap(serial: "TEST123", generation: 2)
        XCTAssertTrue(bootstrap.beginProbe(serial: "TEST123", generation: 2, sequence: "23"))
        XCTAssertFalse(bootstrap.acceptVersion(try reply(nil), serial: "TEST123", generation: 2, hasDeferredRequest: true))
        XCTAssertFalse(bootstrap.acceptVersion(try reply("24"), serial: "TEST123", generation: 2, hasDeferredRequest: true))
        XCTAssertFalse(bootstrap.acceptVersion(try reply("23", product: "other"), serial: "TEST123", generation: 2, hasDeferredRequest: true))
        XCTAssertFalse(bootstrap.acceptVersion(try reply("23"), serial: "TEST123", generation: 1, hasDeferredRequest: true))
        XCTAssertFalse(bootstrap.acceptVersion(try reply("23"), serial: "TEST456", generation: 2, hasDeferredRequest: true))
        XCTAssertFalse(bootstrap.acceptVersion(try reply("23"), serial: "TEST123", generation: 2, hasDeferredRequest: false))
        XCTAssertTrue(bootstrap.acceptVersion(try reply("23"), serial: "TEST123", generation: 2, hasDeferredRequest: true))
        XCTAssertFalse(bootstrap.acceptVersion(try reply("23"), serial: "TEST123", generation: 2, hasDeferredRequest: true))
    }

    func testSharedLimiterDefersReplacementAcrossRoutesUntil300Seconds() {
        var now: TimeInterval = 0
        let limiter = StudioStatusRequestLimiter(clock: { now })
        guard case .sent = limiter.request(serial: "TEST123") else { return XCTFail("first route must send") }
        now = 10
        guard case .deferred(let age, let delay) = limiter.request(serial: "TEST123") else { return XCTFail("replacement must defer") }
        XCTAssertEqual(age, 10); XCTAssertEqual(delay, 290)
        now = 299
        guard case .deferred = limiter.request(serial: "TEST123") else { return XCTFail("must remain deferred") }
        now = 300
        guard case .sent = limiter.request(serial: "TEST123") else { return XCTFail("request is due") }
    }
}
