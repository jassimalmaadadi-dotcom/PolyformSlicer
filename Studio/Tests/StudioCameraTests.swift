import XCTest
import UIKit
@testable import Studio

@MainActor final class StudioCameraTests: XCTestCase {
    private let session = StudioCameraSession(session_id: UUID(), printer_id: "synthetic-printer", state: "live")
    private func jpeg() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 32, height: 18)).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.blue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 32, height: 18))
        }
    }
    private func frame(sequence: UInt64 = 1, age: Int = 0, printer: String? = nil, viewer: UUID? = nil) -> StudioCameraFrame {
        StudioCameraFrame(sessionID: viewer ?? session.session_id, printerID: printer ?? session.printer_id,
                          sequence: sequence, ageMilliseconds: age, jpeg: jpeg())
    }
    func testDecodedFrameBecomesVisibleAndStopClearsIt() throws {
        let camera = StudioCameraStore()
        try camera.accept(frame(), session: session)
        XCTAssertEqual(camera.phase, .live); XCTAssertNotNil(camera.image)
        camera.stop()
        XCTAssertNil(camera.image); XCTAssertEqual(camera.phase, .stopped)
    }
    func testWrongSourceExpiredAndReorderedFramesAreRejected() throws {
        let camera = StudioCameraStore()
        for bad in [frame(printer: "different"), frame(viewer: UUID()), frame(age: 2501), frame(age: -1), frame(sequence: 0)] {
            XCTAssertThrowsError(try camera.accept(bad, session: session))
            XCTAssertNil(camera.image)
        }
        try camera.accept(frame(sequence: 5), session: session)
        XCTAssertThrowsError(try camera.accept(frame(sequence: 4), session: session))
        try camera.accept(frame(sequence: 5), session: session)
    }
    func testInvalidImageCannotBecomeLive() {
        let camera = StudioCameraStore()
        for data in [Data(), Data([0xff, 0xd8, 0xff, 0xd9]), Data(repeating: 1, count: 524_289)] {
            let bad = StudioCameraFrame(sessionID: session.session_id, printerID: session.printer_id,
                                       sequence: 1, ageMilliseconds: 0, jpeg: data)
            XCTAssertThrowsError(try camera.accept(bad, session: session)); XCTAssertNil(camera.image)
        }
    }

    // MARK: Device backlog (2026-10-20)

    func testCameraDefaultsToManualPlaybackAndStopClearsIntent() {
        let camera = StudioCameraStore()
        XCTAssertTrue(camera.stoppedByOwner)
        XCTAssertEqual(camera.phase, .stopped)
        camera.stoppedByOwner = false
        camera.stop()
        XCTAssertTrue(camera.stoppedByOwner)
        XCTAssertEqual(camera.phase, .stopped)
    }

    func testCameraRouteUsesSharedCompanionAndFallsBackOnlyToVerifiedLocalAccess() {
        XCTAssertEqual(StudioCameraRoute.select(companionReady: true, localReady: true), .companion)
        XCTAssertEqual(StudioCameraRoute.select(companionReady: true, localReady: false), .companion)
        XCTAssertEqual(StudioCameraRoute.select(companionReady: false, localReady: true), .direct)
        XCTAssertEqual(StudioCameraRoute.select(companionReady: false, localReady: false), .unavailable)
        XCTAssertEqual(StudioCameraRoute.select(companionReady: false, localReady: true, fixture: true), .companion,
                       "Synthetic Device fixtures must never choose a real direct camera")
    }

    // MARK: One connection (2 Nov 2026)

    func testAConnectedPrinterAwayFromHomeNeedsNoCameraSetup() {
        // Away: the printer session runs over the paired relay or direct link and
        // reports its camera, so the direct route exists (cameraAccess, any route).
        let away = StudioCameraRoute.select(companionReady: false, localReady: true)
        XCTAssertEqual(away, .direct)
        for phase in [StudioDeviceStore.Phase.connected, .connecting, .failed, .disconnected] {
            XCTAssertEqual(StudioCameraReadiness.evaluate(route: away, printerPhase: phase, hasSavedPrinter: true), .ready)
            XCTAssertEqual(StudioCameraReadiness.evaluate(route: .companion, printerPhase: phase, hasSavedPrinter: false), .ready)
        }
    }

    func testAPrinterStillConnectingShowsOneStatusLineNotASetupStep() {
        for phase in [StudioDeviceStore.Phase.connecting, .authenticating, .awaitingStatus, .reconnecting, .stale] {
            XCTAssertEqual(StudioCameraReadiness.evaluate(route: .unavailable, printerPhase: phase, hasSavedPrinter: true),
                           .waitingForPrinter, "\(phase)")
            XCTAssertEqual(StudioCameraReadiness.evaluate(route: .unavailable, printerPhase: phase, hasSavedPrinter: false),
                           .needsSetup, "Nothing saved to wait for: \(phase)")
        }
    }

    func testSetupIsOfferedOnlyWhenNothingCanCarryTheCamera() {
        // Connected without a usable camera address (live view off), or no connection at all.
        for phase in [StudioDeviceStore.Phase.connected, .disconnected, .suspended, .failed] {
            XCTAssertEqual(StudioCameraReadiness.evaluate(route: .unavailable, printerPhase: phase, hasSavedPrinter: true),
                           .needsSetup, "\(phase)")
        }
    }

    func testTheOwnersCameraChoiceStartsItOncePerSourceAndVisit() {
        func start(wants: Bool = true, source: String? = "direct|a", started: String? = nil, idle: Bool = true,
                   foreground: Bool = true, checkBusy: Bool = false) -> Bool {
            StudioCameraAutoPlay.shouldStart(wantsLive: wants, source: source, alreadyStarted: started, playersIdle: idle,
                                             foreground: foreground, checkBusy: checkBusy)
        }
        XCTAssertTrue(start(), "The camera was on: it comes back with the printer connection")
        XCTAssertFalse(start(wants: false), "The owner turned it off")
        XCTAssertFalse(start(source: nil), "No connection can carry it yet")
        XCTAssertFalse(start(started: "direct|a"), "One try per source: a failure is not retried by itself")
        XCTAssertTrue(start(source: "direct|b", started: "direct|a"), "A reconnect (new printer session) gets one new try")
        XCTAssertFalse(start(idle: false), "Never over a playing, stopping or failed player")
        XCTAssertFalse(start(foreground: false))
        XCTAssertFalse(start(checkBusy: true), "Never during a camera access check")
    }

    func testTheLightButtonShowsTheCommandedStateFromTheTap() {
        XCTAssertTrue(StudioCameraLightPresentation.state(reported: true, outcome: nil) == (true, false))
        let sending = StudioPrintControlOutcome(id: UUID(), action: .chamberLight(on: true), phase: .sending)
        XCTAssertTrue(StudioCameraLightPresentation.state(reported: false, outcome: sending) == (true, true),
                      "While sending, the bulb already shows what was asked for")
        var answered = StudioPrintControlOutcome(id: UUID(), action: .chamberLight(on: false), phase: .answered(notice: nil, at: Date()))
        XCTAssertTrue(StudioCameraLightPresentation.state(reported: true, outcome: answered) == (false, false))
        answered.reportedAt = Date()
        XCTAssertTrue(StudioCameraLightPresentation.state(reported: true, outcome: answered) == (true, false),
                      "Once a report shows the light, the report wins")
        let failed = StudioPrintControlOutcome(id: UUID(), action: .chamberLight(on: true), phase: .failed("Not sent"))
        XCTAssertTrue(StudioCameraLightPresentation.state(reported: false, outcome: failed) == (false, false))
        let other = StudioPrintControlOutcome(id: UUID(), action: .speed(.sport), phase: .sending)
        XCTAssertTrue(StudioCameraLightPresentation.state(reported: true, outcome: other) == (true, false))
    }
}
