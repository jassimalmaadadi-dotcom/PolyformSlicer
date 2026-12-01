import XCTest
@testable import Studio

final class StudioApplicationHostTests: XCTestCase {
    @MainActor
    func testHostedTestsUseTheInertApplicationRoot() {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "org.polyform.Studio",
                       "This must exercise the real hosted application, not a standalone test runner.")
        XCTAssertTrue(StudioApp.isHostedUnitTest,
                      "Hosted XCTest must not start an unowned workspace alongside test-owned models.")
    }
}
