import CryptoKit
import Foundation
import Security
import XCTest
#if STUDIO_TRUST_STANDALONE
@testable import StudioLANProbe
#else
@testable import Studio
#endif

final class StudioPrinterTrustTests: XCTestCase {
    private let serial = "TESTH2C123456789"
    private let validDate = ISO8601DateFormatter().date(from: "2026-10-12T00:00:00Z")!

    func testPinnedVendorResourceIncludesAllFiveCertificates() throws {
        #if STUDIO_TRUST_STANDALONE
        let url = try XCTUnwrap(Bundle.module.url(forResource: "printer", withExtension: "cer"))
        XCTAssertEqual(try StudioPrinterTrust.loadVendorAnchors(at: url).count, 5)
        #else
        XCTAssertEqual(try StudioPrinterTrust.bundledAnchors().count, 5)
        #endif
    }

    func testPEMParsesMultipleCertificatesAndRejectsPartialOrMalformedBundle() throws {
        let root = try pem("root")
        let certificates = try StudioPrinterTrust.decodePEMCertificates(Data((root + "\n" + pem("other")).utf8))
        XCTAssertEqual(certificates.count, 2)
        XCTAssertEqual(SecCertificateCopySubjectSummary(certificates[0]) as String?, "Studio SYNTHETIC Test Root")
        XCTAssertEqual(SecCertificateCopySubjectSummary(certificates[1]) as String?, "Studio UNRELATED SYNTHETIC Root")
        for bad in ["", "not a PEM", "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----",
                    "-----BEGIN CERTIFICATE-----\n!invalid!\n-----END CERTIFICATE-----",
                    "-----BEGIN CERTIFICATE-----\nAAAA", "-----END CERTIFICATE-----", root + "\ntrailing content",
                    root + "\n-----BEGIN CERTIFICATE-----"] {
            XCTAssertThrowsError(try StudioPrinterTrust.decodePEMCertificates(Data(bad.utf8)))
        }
    }

    func testMissingAndSubstitutedVendorResourceFailClosed() throws {
        XCTAssertThrowsError(try StudioPrinterTrust.loadVendorAnchors(at: nil))
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".cer")
        defer { try? FileManager.default.removeItem(at: path) }
        XCTAssertThrowsError(try StudioPrinterTrust.loadVendorAnchors(at: path))
        try Data(pem("root").utf8).write(to: path)
        XCTAssertThrowsError(try StudioPrinterTrust.loadVendorAnchors(at: path), "A test CA cannot replace the pinned vendor bundle.")
    }

    func testScopedLegacyIssuerAndDirectSignedPath() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-07T10:26:39Z"))
        let allowed = try certificate("scoped-allowed")
        let other = try certificate("scoped-other-trusted")
        let fixturePin = SHA256.hash(data: SecCertificateCopyData(allowed) as Data).map { String(format: "%02x", $0) }.joined()

        func accepted(_ leaf: String, _ through: [String] = [], serial expected: String? = nil,
                      anchors: [SecCertificate]? = nil, offset: TimeInterval = 0) throws -> Bool {
            let trust = try makeTrust("scoped-" + leaf, intermediates: through.map { "scoped-" + $0 })
            let moment = date.addingTimeInterval(offset)
            // Production trust never gives synthetic issuers the legacy exception. Apply its
            // unchanged native validation first, then exercise the profile with the fixture issuer.
            _ = StudioPrinterTrust.evaluate(trust, serial: expected ?? serial, anchors: anchors ?? [allowed, other],
                                            verificationDate: moment)
            guard SecTrustEvaluateWithError(trust, nil),
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] else { return false }
            return StudioPrinterCertificatePolicy.accepts(chain, expectedSerial: expected ?? serial, at: moment,
                                                         legacyIssuer: fixturePin)
        }

        XCTAssertFalse(try evaluate("scoped-v1-direct"))
        XCTAssertFalse(StudioPrinterTrust.evaluate(try makeTrust("scoped-v1-direct"), serial: serial,
                                                  anchors: [allowed], verificationDate: date))
        XCTAssertTrue(try accepted("v1-direct"))
        XCTAssertFalse(try accepted("v1-other-direct"))
        XCTAssertFalse(try accepted("v1-via-intermediate", ["intermediate"]))
        XCTAssertFalse(try accepted("v1-via-v1-intermediate", ["v1-intermediate"]))
        XCTAssertFalse(try accepted("v3-missing-basic-allowed"))
        XCTAssertTrue(try accepted("v3-normal-other"))
        XCTAssertFalse(try accepted("v1-direct", serial: "OTHERTEST123"))
        XCTAssertFalse(try accepted("v1-direct", offset: 90 * 86400))
        XCTAssertFalse(try accepted("v1-direct", offset: -10 * 86400))
        XCTAssertFalse(try accepted("v1-direct", anchors: [other]))
        XCTAssertFalse(try accepted("v1-direct", anchors: [try certificate("scoped-v1-direct")]))
    }

    func testLegacyTenYearCNOnlyLeafPassesExplicitVendorPolicy() throws {
        // The synthetic 2025–2035 leaf has no SAN or EKU. This is not an expired
        // certificate exception: its time validity and chain remain mandatory.
        XCTAssertTrue(try evaluate("legacy-ten-year"))
        XCTAssertTrue(try evaluate("san-server"))
        XCTAssertTrue(try evaluate("missing-ku"), "Absent KU is RFC 5280 unconstrained, not a malformed-extension fallback.")
    }

    func testLegacyTenYearPolicyIsExplicitRatherThanSSLFailureFallback() throws {
        let trust = try makeTrust("legacy-ten-year")
        let anchors = [try certificate("root")]
        XCTAssertEqual(SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serial as CFString)), errSecSuccess)
        XCTAssertEqual(SecTrustSetAnchorCertificates(trust, anchors as CFArray), errSecSuccess)
        XCTAssertEqual(SecTrustSetAnchorCertificatesOnly(trust, true), errSecSuccess)
        XCTAssertEqual(SecTrustSetNetworkFetchAllowed(trust, false), errSecSuccess)
        XCTAssertEqual(SecTrustSetVerifyDate(trust, validDate as CFDate), errSecSuccess)
        XCTAssertFalse(SecTrustEvaluateWithError(trust, nil), "The fixture reproduces the stricter WebPKI constraints.")
        // A fresh trust invocation is evaluated under one explicit vendor policy.
        XCTAssertTrue(try evaluate("legacy-ten-year"))
    }

    func testWrongSerialAndUnrelatedOrMissingAnchorFail() throws {
        XCTAssertFalse(try evaluate("legacy-ten-year", expected: "DIFFERENT1234567"))
        XCTAssertFalse(try evaluate("san-server", expected: "DIFFERENT1234567"))
        let trust = try makeTrust("legacy-ten-year")
        let anchors = [try certificate("root")]
        XCTAssertTrue(StudioPrinterTrust.evaluate(trust, serial: serial, anchors: anchors, verificationDate: validDate))
        XCTAssertFalse(StudioPrinterTrust.evaluate(trust, serial: serial, anchors: [try certificate("other")], verificationDate: validDate))
        XCTAssertFalse(StudioPrinterTrust.evaluate(trust, serial: serial, anchors: [], verificationDate: validDate))
    }

    func testExpiredAndFutureCertificatesFailAtNativeAndExplicitTimeBoundary() throws {
        for date in ["2024-10-12T00:00:00Z", "2036-10-12T00:00:00Z"] {
            XCTAssertFalse(try evaluate("legacy-ten-year", at: date))
        }
        XCTAssertFalse(try evaluate("anchor-expiry-leaf", at: "2055-10-12T00:00:00Z"),
                       "A currently valid leaf must not bypass an expired selected anchor.")
        let trust = try makeTrust("legacy-ten-year")
        XCTAssertTrue(StudioPrinterTrust.evaluate(trust, serial: serial, anchors: [try certificate("root")], verificationDate: validDate))
        XCTAssertFalse(StudioPrinterTrust.evaluate(trust, serial: serial, anchors: [try certificate("root")],
                                                   verificationDate: ISO8601DateFormatter().date(from: "2036-10-12T00:00:00Z")!))
    }

    func testLeafPurposeAndBasicConstraintsAreMandatoryWhenConstrained() throws {
        for fixture in ["ca-leaf", "missing-basic", "client-only", "any-eku-only", "bad-key-usage", "encipher-only"] {
            XCTAssertFalse(try evaluate(fixture), fixture)
        }
    }

    func testEvaluatedChainRetainsIssuerPurposeAndStrengthRestrictions() throws {
        XCTAssertTrue(try evaluate("via-issuer", intermediates: ["issuer"]))
        XCTAssertFalse(try evaluate("via-client-issuer", intermediates: ["client-issuer"]))
        XCTAssertFalse(try evaluate("via-weak-issuer", intermediates: ["weak-issuer"]))
        XCTAssertFalse(try evaluate("via-sha1-issuer", intermediates: ["sha1-issuer"]))
        let trust = try makeTrust("via-issuer", intermediates: ["issuer"])
        XCTAssertTrue(StudioPrinterTrust.evaluate(trust, serial: serial, anchors: [try certificate("root")], verificationDate: validDate))
        var fetchAllowed = DarwinBoolean(true)
        XCTAssertEqual(SecTrustGetNetworkFetchAllowed(trust, &fetchAllowed), errSecSuccess)
        XCTAssertFalse(fetchAllowed.boolValue, "Network fetching is disabled; local trustd caches are a separate concern.")
    }

    func testWeakLeafKeysAndSignaturesReject() throws {
        XCTAssertFalse(try evaluate("weak-leaf"))
        XCTAssertFalse(try evaluate("sha1-leaf"))
        XCTAssertFalse(try evaluate("tampered-signature"))
    }

    func testSANIsAuthoritativeAndAmbiguousOrWildcardIdentitiesReject() throws {
        for fixture in ["san-mismatch", "san-ambiguous", "san-wildcard", "cn-wildcard", "cn-duplicate", "cn-conflicts-with-san"] {
            XCTAssertFalse(try evaluate(fixture), fixture)
        }
    }

    func testMalformedExtensionsAreNeverTreatedAsAbsent() throws {
        for fixture in ["malformed-san", "malformed-eku", "unknown-critical"] {
            XCTAssertFalse(try evaluate(fixture), fixture)
        }
    }

    func testCertificateIdentityUsesExactASCIIBytesNotSwiftCanonicalEquivalence() throws {
        XCTAssertEqual("TESTK123456789", "TESTK123456789", "This is the canonical-equivalence pitfall being guarded.")
        XCTAssertFalse(try evaluate("cn-kelvin", expected: "TESTK123456789"))
        XCTAssertFalse(try evaluate("cn-lowercase"))
        XCTAssertFalse(try evaluate("cn-padded"))
        for invalid in ["TESTK123456789", "TESTK123456789\0", " TESTK123456789", "TESTK123456789 ", "testk123456789", "TESTK123456789\n", "*"] {
            XCTAssertFalse(StudioPrinterCertificatePolicy.exactIdentity(invalid, serial: "TESTK123456789"))
        }
        XCTAssertTrue(StudioPrinterCertificatePolicy.exactIdentity("TESTK123456789", serial: "TESTK123456789"))
    }

    func testSerialCannotBeIPWildcardWhitespaceUnicodeOrOversize() {
        for value in ["", "*", "*.printer", "127.0.0.1", " serial", "serial\n", "TESTK123", String(repeating: "A", count: 64)] {
            XCTAssertThrowsError(try StudioPrinterTrust.makeTLSOptions(serial: value))
        }
    }

    private func evaluate(_ name: String, expected: String? = nil, intermediates: [String] = [], at date: String? = nil) throws -> Bool {
        let trust = try makeTrust(name, intermediates: intermediates)
        let date = date.flatMap { ISO8601DateFormatter().date(from: $0) } ?? validDate
        return StudioPrinterTrust.evaluate(trust, serial: expected ?? serial, anchors: [try certificate("root")], verificationDate: date)
    }

    private func makeTrust(_ name: String, intermediates: [String] = []) throws -> SecTrust {
        let certificates = try ([name] + intermediates).map(certificate)
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
        return try XCTUnwrap(trust)
    }

    private func certificate(_ name: String) throws -> SecCertificate {
        try XCTUnwrap(SecCertificateCreateWithData(nil, fixtureData(name) as CFData))
    }

    private func fixtureData(_ name: String) throws -> Data {
        #if STUDIO_TRUST_STANDALONE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: StudioPrinterTrustTests.self)
        #endif
        let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "der", subdirectory: "TrustFixtures"))
        return try Data(contentsOf: url)
    }

    private func pem(_ name: String) throws -> String {
        let body = try fixtureData(name).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN CERTIFICATE-----\n" + body + "\n-----END CERTIFICATE-----"
    }
}
