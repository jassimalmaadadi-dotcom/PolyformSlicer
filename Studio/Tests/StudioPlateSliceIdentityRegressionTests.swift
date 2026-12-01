import Foundation
import XCTest
@testable import Studio

final class StudioPlateSliceIdentityRegressionTests: XCTestCase {
    private var miss: [String: Any] {
        ["success": true, "reused": false, "canceled": false, "stale": false,
         "revision": NSNumber(value: UInt64(19)), "plate": 2, "error": ""]
    }
    func testOnlyExplicitSuccessfulCurrentCacheMissAllowsFreshSlice() {
        XCTAssertTrue(StudioPlateSliceIdentity.safeCacheMiss(miss, expectedRevision: 19, plate: 2))
        let changes: [(String, Any)] = [("success", false), ("canceled", true), ("stale", true),
                                          ("error", "Retained artifact changed"), ("revision", 18), ("plate", 1), ("reused", true)]
        for (key, value) in changes {
            var reply = miss; reply[key] = value
            XCTAssertFalse(StudioPlateSliceIdentity.safeCacheMiss(reply, expectedRevision: 19, plate: 2), key)
        }
    }
    func testMissingAndIncorrectlyTypedFieldsCannotSilentlyStartSlicing() {
        for key in miss.keys {
            var reply = miss; reply.removeValue(forKey: key)
            XCTAssertFalse(StudioPlateSliceIdentity.safeCacheMiss(reply, expectedRevision: 19, plate: 2), key)
        }
        let wrongTypes: [(String, Any)] = [("success", 1), ("reused", 0), ("revision", "19"), ("revision", 19.5), ("plate", true)]
        for (key, value) in wrongTypes {
            var reply = miss; reply[key] = value
            XCTAssertFalse(StudioPlateSliceIdentity.safeCacheMiss(reply, expectedRevision: 19, plate: 2), key)
        }
    }
}
