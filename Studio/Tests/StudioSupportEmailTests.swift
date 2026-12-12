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

    func testOptInPreviewOnlyContainsApprovedChoicesAndBugDraftMatchesExactly() throws {
        var details = StudioSupportDetails(phone: true)
        details.model = "Workshop printer"
        details.route = "192.0.2.19"
        details.step = "bracket.3mf"
        XCTAssertEqual(details.preview, "iPhone\n" + StudioBuildInfo.label)
        details.model = "Bambu Lab A1 mini"
        details.route = "Direct LAN"
        details.step = "Start print"
        details.code = 0x07FE_8006
        let url = StudioSupportEmail.bug.draft(details: details)
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.last?.value, details.preview)
        XCTAssertTrue(details.preview.contains("A1 mini"))
        XCTAssertTrue(details.preview.contains("Direct LAN"))
        XCTAssertTrue(details.preview.contains("Start print"))
        XCTAssertTrue(details.preview.contains("07FE-8006"))
        XCTAssertEqual(StudioSupportEmail.feedback.draft(details: details), StudioSupportEmail.feedback.draft)
        XCTAssertEqual(StudioSupportEmail.bug.draft(details: nil), StudioSupportEmail.bug.draft)
    }
}
