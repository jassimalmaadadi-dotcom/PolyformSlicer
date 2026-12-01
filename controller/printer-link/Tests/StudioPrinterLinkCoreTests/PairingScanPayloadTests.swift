import Foundation
import XCTest
@testable import StudioPrinterLinkCore

final class StudioPairingScanPayloadTests: XCTestCase {
    private let session = String(repeating: "a", count: 32)
    private let digits = String(repeating: "0", count: 6)

    func testRoundTripUsesOnlyTheExactFixedASCIIEnvelope() throws {
        let payload = try XCTUnwrap(StudioPairingScanPayload(sessionID: session, code: digits))
        XCTAssertEqual(payload.encoded.utf8.count, 54)
        XCTAssertEqual(StudioPairingScanPayload(encoded: payload.encoded), payload)
        XCTAssertEqual(String(describing: payload), "<private Studio pairing scan>")
        XCTAssertEqual(String(reflecting: payload), "<private Studio pairing scan>")
    }

    func testDecodeNeverNormalizesOrAcceptsExtraFields() throws {
        let valid = try XCTUnwrap(StudioPairingScanPayload(sessionID: session, code: digits)).encoded
        let invalid = [" " + valid, valid + "\n", valid.uppercased(), valid + ":extra", String(valid.dropLast()),
                       valid.replacingOccurrences(of: ":", with: "/"), valid.replacingOccurrences(of: "0", with: "０"),
                       valid + "\0", "{\"record\":\"" + valid + "\"}", String(repeating: "a", count: 4096)]
        for raw in invalid { XCTAssertNil(StudioPairingScanPayload(encoded: raw), "Invalid envelope must be rejected without echoing its data") }
        XCTAssertNil(StudioPairingScanPayload(sessionID: String(repeating: "A", count: 32), code: digits))
        XCTAssertNil(StudioPairingScanPayload(sessionID: session, code: String(repeating: "١", count: 6)))
    }

    func testOnlyTheSelectedLiveV3SessionCanUseTheScan() throws {
        let raw = try XCTUnwrap(StudioPairingScanPayload(sessionID: session, code: digits)).encoded
        let another = String(repeating: "b", count: 32)
        XCTAssertEqual(StudioPairingScanAdmission.decode(raw, selectedSession: session, liveV3Sessions: [session], ready: true),
                       .success(StudioPairingScanPayload(encoded: raw)!))
        for selected in [nil, another] {
            XCTAssertEqual(StudioPairingScanAdmission.decode(raw, selectedSession: selected, liveV3Sessions: [session, another], ready: true), .failure(.stale))
        }
        for live in [[], [another], [session, session]] {
            XCTAssertEqual(StudioPairingScanAdmission.decode(raw, selectedSession: session, liveV3Sessions: live, ready: true), .failure(.stale))
        }
    }

    func testPrinterRecoveryOrBusyChangesBeforeDismissalRefusePreviouslyDecodedScan() throws {
        let raw = try XCTUnwrap(StudioPairingScanPayload(sessionID: session, code: digits)).encoded
        XCTAssertEqual(StudioPairingScanAdmission.decode(raw, selectedSession: session, liveV3Sessions: [session], ready: false), .failure(.notReady))
        XCTAssertEqual(StudioPairingScanAdmission.decode(raw, selectedSession: session, liveV3Sessions: [], ready: true), .failure(.stale),
                       "Removing/rotating an advert invalidates a decoded scan; the server's expiry is not extended")
    }
}
