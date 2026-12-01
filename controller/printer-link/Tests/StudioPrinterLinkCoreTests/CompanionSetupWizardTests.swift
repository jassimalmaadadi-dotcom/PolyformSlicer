import Foundation
import Security
import XCTest
@testable import StudioPrinterLinkCore

@MainActor final class CompanionSetupWizardTests: XCTestCase {
    private let serial = "SYNTHETIC12345"
    func testSavedCodeQueryIsExactMetadataOnlyAndNeverPrompts() {
        var calls = 0
        XCTAssertTrue(CredentialEnrollment.hasOwnItem(serial: serial) { query in
            calls += 1
            XCTAssertEqual(query[kSecAttrService as String] as? String, LinkConfiguration.keychainServiceBase)
            XCTAssertEqual(query[kSecAttrAccount as String] as? String, LinkConfiguration(printerHost: "", serial: self.serial, keychainService: LinkConfiguration.keychainServiceBase, artifactsRoot: "").keychainAccount)
            XCTAssertEqual(query[kSecReturnAttributes as String] as? Bool, true); XCTAssertNil(query[kSecReturnData as String])
            XCTAssertEqual(query[kSecUseAuthenticationUI as String] as? String, kSecUseAuthenticationUIFail as String)
            return errSecSuccess
        })
        XCTAssertFalse(CredentialEnrollment.hasOwnItem(serial: "bad serial") { _ in calls += 1; return errSecSuccess })
        XCTAssertEqual(calls, 1)
    }
}
