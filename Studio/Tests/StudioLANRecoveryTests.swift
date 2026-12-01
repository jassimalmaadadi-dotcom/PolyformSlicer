import Foundation
import Network
import XCTest
@testable import Studio

final class StudioLANRecoveryTests: XCTestCase {
    func testOnlyLocalTLSBeforeAuthenticationEmitsTypedPeerRejection() {
        let event = StudioLANFailureClassifier.event(error: .tls(-9807), localNetworkDenied: false,
            message: "TLS rejected", localBeforeAuthentication: true)
        guard case .peerRejectedBeforeAuthentication = event else { return XCTFail("Expected a typed pre-auth rejection") }
        let denied = StudioLANFailureClassifier.event(error: .tls(-9807), localNetworkDenied: true,
            message: "Denied", localBeforeAuthentication: true)
        guard case .failed(let message) = denied else { return XCTFail("Permission always remains terminal") }
        XCTAssertEqual(message, StudioLANConnectionDeadline.permissionFailure)
        for error in [NWError.posix(.EACCES), .posix(.EPERM)] {
            guard case .failed = StudioLANFailureClassifier.event(error: error, localNetworkDenied: false,
                message: "Denied", localBeforeAuthentication: true) else { return XCTFail("Permission must never be a peer rejection") }
        }
    }

    func testTLSIsTerminalRegardlessOfWhichCallbackReceivesItFirst() {
        let event = StudioLANFailureClassifier.event(error: .tls(-9807), localNetworkDenied: false, message: "Connection closed")
        guard case .failed(let message) = event else { return XCTFail("A TLS failure must not schedule reconnect.") }
        XCTAssertEqual(message, StudioLANConnectionDeadline.certificateFailure)
    }
    /// Hotspot → Wi-Fi, 12 Nov 2026: a handshake that breaks while the network changes is not a
    /// certificate failure. Only a certificate this app itself refused is terminal.
    func testBrokenHandshakeWithoutARefusedCertificateIsRetried() {
        for before in [false, true] {
            let event = StudioLANFailureClassifier.event(error: .tls(-9806), localNetworkDenied: false, message: "Connection closed",
                                                         localBeforeAuthentication: before, certificateRejected: false)
            guard case .interrupted(let message) = event else { return XCTFail("A broken handshake must be retried, not called a trust failure.") }
            XCTAssertEqual(message, StudioLANConnectionDeadline.handshakeInterrupted)
        }
        let denied = StudioLANFailureClassifier.event(error: .tls(-9806), localNetworkDenied: true, message: "Connection closed",
                                                      certificateRejected: false)
        guard case .failed = denied else { return XCTFail("Permission stays terminal.") }
    }
    func testVerdictRecordsOnlyARefusal() {
        let verdict = StudioTrustVerdict()
        XCTAssertFalse(verdict.rejected)
        verdict.reject()
        XCTAssertTrue(verdict.rejected)
    }
    func testDeniedPathIsTerminalEvenForPingTimeoutWithNoErrorObject() {
        let errors: [NWError?] = [nil, .posix(.ECONNRESET)]
        for error in errors {
            let event = StudioLANFailureClassifier.event(error: error, localNetworkDenied: true, message: "Connection closed")
            guard case .failed(let message) = event else { return XCTFail("Permission denial must not schedule reconnect.") }
            XCTAssertEqual(message, StudioLANConnectionDeadline.permissionFailure)
        }
    }
    func testExplicitAccessErrorsAreTerminalWithoutPathMetadata() {
        for error in [NWError.posix(.EACCES), .posix(.EPERM)] {
            let event = StudioLANFailureClassifier.event(error: error, localNetworkDenied: false, message: "Connection closed")
            guard case .failed = event else { return XCTFail("An explicit permission error must be terminal.") }
        }
    }
    func testOrdinaryNetworkLossAndTimeoutCanUseBoundedMonitoringRecovery() {
        let errors: [NWError?] = [nil, .posix(.ECONNRESET), .posix(.ETIMEDOUT), .posix(.ENETDOWN)]
        for error in errors {
            let event = StudioLANFailureClassifier.event(error: error, localNetworkDenied: false, message: "Connection closed")
            guard case .interrupted(let message) = event else { return XCTFail("Ordinary network loss should reach the store's bounded recovery policy.") }
            XCTAssertEqual(message, "Connection closed")
        }
    }

    func testOnlyAProxyStartupFailureRetriesBeforeTheHandshake() {
        guard case .interrupted = StudioLANFailureClassifier.proxyStartup(StudioRemoteAccessError.proxyUnavailable) else {
            return XCTFail("A local listener startup failure must reach the authenticated route retry")
        }
        for error in [StudioRemoteAccessError.unavailable, .invalidPairing, .credentialReadFailed, .differentPrinter] {
            guard case .failed = StudioLANFailureClassifier.proxyStartup(error) else {
                return XCTFail("A rejected or unreadable pairing cannot retry as a proxy startup failure")
            }
        }
    }
}
