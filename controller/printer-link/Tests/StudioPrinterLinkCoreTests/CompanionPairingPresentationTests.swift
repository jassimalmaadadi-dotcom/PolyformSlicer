import XCTest
@testable import StudioPrinterLinkCore

final class CompanionPairingPresentationTests: XCTestCase {
    func testSixDigitsKeepLeadingZerosAndReadableGrouping() {
        XCTAssertEqual(CompanionPairingCode.display("000012"), "000 012")
        XCTAssertEqual(CompanionPairingCode.display("381042"), "381 042")
        for invalid in ["12345", "1234567", "12 3456", "１２３４５６", "abcdef"] {
            XCTAssertNil(CompanionPairingCode.display(invalid))
        }
    }
}
