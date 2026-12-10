import XCTest
@testable import Studio

final class StudioSupportEmailTests: XCTestCase {
    func testDraftContainsOnlyThePublicAddressAndChosenSubject() throws {
        for (kind, subject) in [(StudioSupportEmail.feedback, "Polyform Slicer feedback"), (.bug, "Polyform Slicer bug report")] {
            let mail = try XCTUnwrap(URLComponents(url: kind.draft, resolvingAgainstBaseURL: false))
            XCTAssertEqual(mail.scheme, "mailto")
            XCTAssertEqual(mail.path, "info@polyform.qa")
            XCTAssertEqual(mail.queryItems, [URLQueryItem(name: "subject", value: subject)])
            XCTAssertNil(mail.fragment)
        }
    }
}
