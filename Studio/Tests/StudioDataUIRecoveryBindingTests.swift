#if targetEnvironment(simulator)
import XCTest
@testable import Studio

@MainActor final class StudioDataUIRecoveryBindingTests: XCTestCase {
    func testRepeatedBindingKeepsAdapterAndDifferentStoresFailClosed() throws {
        let fixture = try XCTUnwrap(StudioDataUIProductionRecovery(environment: [
            "STUDIO_UI_TEST_DATA_RECOVERY": "1", "STUDIO_UI_TEST_SESSION": UUID().uuidString
        ]))
        let device = fixture.device(), controller = fixture.controller()
        fixture.bind(device: device, controller: controller)
        let first = try XCTUnwrap(fixture.adapter)
        fixture.bind(device: device, controller: controller)
        XCTAssertTrue(fixture.adapter === first)
        fixture.bind(device: fixture.device(), controller: controller)
        XCTAssertNil(fixture.adapter)
        fixture.bind(device: device, controller: controller)
        XCTAssertNil(fixture.adapter)
    }
}
#endif
