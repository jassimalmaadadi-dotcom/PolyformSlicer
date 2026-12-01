import XCTest
@preconcurrency import AVFoundation
@testable import Studio

private final class FakePairingScanCapture: StudioPairingScanCapturing, @unchecked Sendable {
    let previewSession: AVCaptureSession? = nil
    var starts = 0
    var completions: [@MainActor @Sendable () -> Void] = []
    var receive: StudioPairingScannerModel.Receive?
    func start() { starts += 1 }
    func stop(completion: @escaping @MainActor @Sendable () -> Void) { completions.append(completion) }
    @MainActor func completeStops() {
        let pending = completions; completions = []
        pending.forEach { $0() }
    }
}

@MainActor final class StudioPairingScannerTests: XCTestCase {
    private let session = String(repeating: "a", count: 32)
    private func payload() -> StudioPairingScanPayload { .init(sessionID: session, code: String(repeating: "0", count: 6))! }
    private func admit(_ raw: String) -> Result<StudioPairingScanPayload, StudioPairingScanAdmission.Rejection> {
        StudioPairingScanAdmission.decode(raw, selectedSession: session, liveV3Sessions: [session], ready: true)
    }

    func testNativeStopRequestIsVisibleBeforeQueuedCaptureWorkRuns() async {
        let stopRequest = StudioPairingCameraStopRequest()
        let queue = DispatchQueue(label: "test.pairing-scan.before-start")
        let release = DispatchSemaphore(value: 0)
        let waiting = expectation(description: "capture queue waiting")
        let observed = expectation(description: "queued start observes cancellation")
        queue.async {
            waiting.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            XCTAssertTrue(stopRequest.isRequested)
            observed.fulfill()
        }
        await fulfillment(of: [waiting], timeout: 5)
        stopRequest.request()
        release.signal()
        await fulfillment(of: [observed], timeout: 5)
    }

    func testNativeStopRequestRemainsVisibleAfterConfigurationWasAdmitted() async {
        let stopRequest = StudioPairingCameraStopRequest()
        let queue = DispatchQueue(label: "test.pairing-scan.during-configuration")
        let release = DispatchSemaphore(value: 0)
        let configuring = expectation(description: "configuration admitted")
        let observed = expectation(description: "run boundary observes cancellation")
        queue.async {
            XCTAssertFalse(stopRequest.isRequested)
            configuring.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            XCTAssertTrue(stopRequest.isRequested)
            observed.fulfill()
        }
        await fulfillment(of: [configuring], timeout: 5)
        stopRequest.request()
        release.signal()
        await fulfillment(of: [observed], timeout: 5)
        XCTAssertTrue(stopRequest.isRequested)
    }

    func testAcceptedFrameWaitsForCameraStopAndCompletesOnlyOnce() async {
        let capture = FakePairingScanCapture(); var accepted = 0
        let model = StudioPairingScannerModel(fixture: nil, authorize: { .allowed }, makeCapture: { receive, _ in
            capture.receive = receive; return capture
        }, admit: admit, accepted: { _ in accepted += 1 })
        await model.start(); XCTAssertEqual(capture.starts, 1)
        capture.receive?(payload().encoded)
        XCTAssertEqual(accepted, 0); XCTAssertEqual(capture.completions.count, 1)
        capture.receive?(payload().encoded)
        XCTAssertEqual(capture.completions.count, 1)
        capture.completeStops(); XCTAssertEqual(accepted, 1)
        capture.receive?(payload().encoded); XCTAssertEqual(accepted, 1)
    }

    func testCancelInvalidatesAnAcceptedFrameWhoseStopHasNotCompleted() async {
        let capture = FakePairingScanCapture(); var accepted = 0
        let model = StudioPairingScannerModel(fixture: nil, authorize: { .allowed }, makeCapture: { receive, _ in
            capture.receive = receive; return capture
        }, admit: admit, accepted: { _ in accepted += 1 })
        await model.start(); capture.receive?(payload().encoded)
        model.cancel(); capture.completeStops()
        XCTAssertEqual(accepted, 0)
        capture.receive?(payload().encoded); XCTAssertEqual(accepted, 0)
    }

    func testPermissionCompletionAfterCancelCannotStartTheCamera() async {
        let requested = expectation(description: "permission requested")
        var permission: CheckedContinuation<StudioPairingCameraPermission, Never>?
        var made = 0
        let model = StudioPairingScannerModel(fixture: nil, authorize: {
            await withCheckedContinuation { permission = $0; requested.fulfill() }
        }, makeCapture: { _, _ in made += 1; return FakePairingScanCapture() }, admit: admit, accepted: { _ in XCTFail("No scan after cancel") })
        let task = Task { await model.start() }
        await fulfillment(of: [requested], timeout: 1)
        model.cancel(); permission?.resume(returning: .allowed)
        await task.value
        XCTAssertEqual(made, 0); XCTAssertNil(model.previewSession)
    }

    func testRotationOrReadinessLossBeforeAFrameNeverStopsForAcceptance() async {
        let capture = FakePairingScanCapture(); var ready = true; var selected: String? = session
        let model = StudioPairingScannerModel(fixture: nil, authorize: { .allowed }, makeCapture: { receive, _ in
            capture.receive = receive; return capture
        }, admit: { [session] raw in
            StudioPairingScanAdmission.decode(raw, selectedSession: selected, liveV3Sessions: [session], ready: ready)
        }, accepted: { _ in XCTFail("No acceptance after readiness/selection changed") })
        await model.start(); selected = String(repeating: "b", count: 32)
        capture.receive?(payload().encoded); XCTAssertEqual(model.notice, "Your computer has a new code. Scan again.")
        selected = session; ready = false
        capture.receive?(payload().encoded); XCTAssertEqual(model.notice, "That didn’t work. Scan the code again.")
        XCTAssertTrue(capture.completions.isEmpty)
        model.cancel(); capture.completeStops()
    }

    func testDeniedPermissionKeepsCameraUncreatedAndManualDismissalAvailable() async {
        var made = 0, dismissed = 0
        let model = StudioPairingScannerModel(fixture: nil, authorize: { .denied }, makeCapture: { _, _ in
            made += 1; return FakePairingScanCapture()
        }, admit: admit, accepted: { _ in XCTFail("Denied camera cannot accept") })
        await model.start()
        XCTAssertEqual(model.phase, .denied); XCTAssertEqual(model.notice, "Camera access is off."); XCTAssertEqual(made, 0)
        model.dismiss { dismissed += 1 }; XCTAssertEqual(dismissed, 1)
    }

    func testSimulatorFixtureNeverRequestsPermissionOrCreatesCapture() async {
        let model = StudioPairingScannerModel(fixture: .ready, authorize: { XCTFail("Fixture requested access"); return .denied },
            makeCapture: { _, _ in XCTFail("Fixture created camera"); return FakePairingScanCapture() },
            admit: admit, accepted: { _ in })
        await model.start(); XCTAssertEqual(model.phase, .ready); XCTAssertNil(model.previewSession)
        model.cancel()
    }
}
