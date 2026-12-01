import Foundation
import XCTest
@testable import Studio

/// Shared, baseline-compatible test source. Before-only shim forwards the real
/// old policy and ignores new metadata; after uses the production context seam.
final class StudioDirectContextWaitTests: XCTestCase {
    private func wait(_ evidence: StudioDirectWaitEvidence, route: UUID, failures: Int = 0, directOnly: Bool = false) -> TimeInterval {
        StudioDirectLink.streamWait(directOnly ? 14 : 3, failures: failures, directOnly: directOnly,
                                    networkPreviouslyTrusted: evidence.hasProof(route: route))
    }
    func testUnknownProcessEpochTakesRelayWithoutHeadStart() {
        let evidence = StudioDirectWaitEvidence(), route = UUID()
        XCTAssertEqual(wait(evidence, route: route), 0)
        XCTAssertEqual(wait(evidence, route: route, failures: 2), 0)
        XCTAssertEqual(wait(evidence, route: route, directOnly: true), 14)
    }
    func testAuthenticatedCurrentRouteAndEpochPreservePriorReadyHeadStart() {
        var evidence = StudioDirectWaitEvidence(); let route = UUID(), captured = evidence.epoch
        evidence.observedGatewayResponse(granted: true, route: route, capturedEpoch: captured)
        XCTAssertEqual(wait(evidence, route: route), 3)
        XCTAssertEqual(wait(evidence, route: route, failures: 1), 0, "Existing failed-attempt backoff remains relay-immediate")
        XCTAssertEqual(wait(evidence, route: UUID()), 0, "A replacement pairing/route cannot borrow old proof")
    }
    func testRefusedAndLatePreviousNetworkResponsesCannotQualifyNewEpoch() {
        var evidence = StudioDirectWaitEvidence(); let route = UUID(), old = evidence.epoch
        evidence.observedGatewayResponse(granted: false, route: route, capturedEpoch: old)
        XCTAssertEqual(wait(evidence, route: route), 0)
        evidence.observedGatewayResponse(granted: true, route: route, capturedEpoch: old)
        XCTAssertEqual(wait(evidence, route: route), 3)
        evidence.networkChanged()
        evidence.observedGatewayResponse(granted: true, route: route, capturedEpoch: old)
        XCTAssertEqual(wait(evidence, route: route), 0)
        evidence.observedGatewayResponse(granted: true, route: route, capturedEpoch: evidence.epoch)
        XCTAssertEqual(wait(evidence, route: route), 3)
    }
    func testRouteReplacementAndProcessRestartAreUnproven() {
        var evidence = StudioDirectWaitEvidence(); let previousRoute = UUID(), replacementRoute = UUID()
        let captured = evidence.epoch
        evidence.observedGatewayResponse(granted: true, route: previousRoute, capturedEpoch: captured)
        XCTAssertEqual(wait(evidence, route: replacementRoute), 0)
        let restarted = StudioDirectWaitEvidence()
        XCTAssertEqual(wait(restarted, route: previousRoute), 0)
        XCTAssertEqual(wait(restarted, route: replacementRoute, directOnly: true), 14)
    }
}
