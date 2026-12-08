import AVFoundation
import Combine
import CoreMedia
import CryptoKit
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import Studio

/// Every transport in this file is synthetic. URLProtocol intercepts every URL,
/// including unexpected ones; no credentials, live endpoints or printer inputs.
@MainActor final class StudioCameraLifecycleTests: XCTestCase {
    private let controllerID = UUID(), controllerSession = UUID()
    private let printerID = "synthetic-camera-printer"

    private func jpeg() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 32, height: 18)).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.blue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 32, height: 18))
        }
    }
    private func start(_ camera: StudioCameraStore, _ api: CameraLifecycleAPI) {
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID)
    }
    private func waitUntil(_ description: String, timeout: TimeInterval = 3,
                           file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), description, file: file, line: line)
        if !condition() { throw CameraLifecycleTestError.timedOut }
    }

    func testInactiveOverlayKeepsExistingCameraLeaseBackgroundReleasesIt() async throws {
        let api = CameraLifecycleAPI(), camera = StudioCameraStore()
        defer { camera.stop() }
        start(camera, api)
        try await waitUntil("Synthetic camera lease started") { api.frameReads.count == 1 }
        func scene(_ phase: ScenePhase) { if StudioCameraScenePolicy.shouldStop(phase) { camera.stop() } }
        scene(.inactive)
        if camera.phase == .stopping {
            try await waitUntil("Observe completed inactive teardown") { camera.phase == .stopped }
        }
        print("CAMERA_INACTIVE_STARTS=\(api.starts.count) RELEASES=\(api.releases.count)")
        XCTAssertEqual(api.starts.count, 1)
        XCTAssertEqual(api.releases.count, 0, "Inactive overlay must not release the lease")
        XCTAssertNotEqual(camera.phase, .stopping)
        scene(.active)
        XCTAssertEqual(api.starts.count, 1, "Return from inactive must not start a second lease")
        scene(.background)
        try await waitUntil("Background releases the lease") { api.releases.count == 1 && camera.phase == .stopped }
        XCTAssertEqual(api.nonCameraCalls, 0)
    }

    func testStopReleasesExactLeaseOnceFromUncancelledTask() async throws {
        let api = CameraLifecycleAPI(), camera = StudioCameraStore()
        defer { camera.stop() }
        start(camera, api)
        try await waitUntil("Frame read started") { api.frameReads.count == 1 }
        let lease = try XCTUnwrap(api.opened.first)
        camera.stop(); camera.stop()
        try await waitUntil("Stop releases the original lease") { api.releases.count == 1 && camera.phase == .stopped }
        XCTAssertEqual(api.releases.map(\.id), [lease.session_id])
        XCTAssertEqual(api.releases.map(\.cancelled), [false])
        XCTAssertEqual(api.starts.first?.controller, controllerID)
        XCTAssertEqual(api.starts.first?.session, controllerSession)
        XCTAssertEqual(api.starts.first?.printer, printerID)
        XCTAssertEqual(camera.phase, .stopped); XCTAssertNil(camera.image)
        XCTAssertEqual(api.starts.count, 1); XCTAssertEqual(api.nonCameraCalls, 0)
        XCTAssertTrue(camera.stoppedByOwner, "Background/fullscreen cleanup retains manual playback intent")
    }

    func testAwayStillReadsOneFreshFrameAndReleasesTheExactLease() async throws {
        let api = CameraLifecycleAPI(), camera = StudioCameraStore(), picture = jpeg()
        api.frameHandler = { id, _ in
            .init(sessionID: id, printerID: "synthetic-camera-printer", sequence: 1, ageMilliseconds: 0, jpeg: picture)
        }
        defer { camera.stop() }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID,
                     nativeVideo: true, request: .awayStill)
        try await waitUntil("The still request has closed its reader") {
            camera.phase == .stopped && api.releases.count == 1
        }
        XCTAssertNotNil(camera.awayStill)
        XCTAssertNil(camera.image)
        XCTAssertEqual(api.frameReads.count, 1)
        XCTAssertEqual(api.h264Starts.count, 0)
        XCTAssertEqual(api.releases.map(\.id), api.opened.map(\.session_id))
        XCTAssertEqual(api.nonCameraCalls, 0)
        camera.stop()
        XCTAssertNil(camera.awayStill, "Leaving the tile clears its prior source image")
    }

    func testAwayStillDeadlineIncludesAdmissionAndReleasesLateViewer() async throws {
        let api = CameraLifecycleAPI(), clock = CameraLifecycleClock()
        let admission = CameraLifecycleGate<Void>(), tick = CameraLifecycleGate<Void>()
        let camera = StudioCameraStore(uptime: { clock.value }, waitForWatchdogTick: { try await tick.wait() })
        api.startHandler = { try await admission.wait() }
        defer { admission.finish(.success(())); tick.finish(.success(())); camera.stop() }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID,
                     request: .awayStill)
        try await waitUntil("The first-picture deadline is already watching the admission") {
            admission.isWaiting && tick.isWaiting
        }
        clock.value += 16
        tick.finish(.success(()))
        try await waitUntil("Admission consumed the first-picture budget") { camera.phase == .stopping }
        admission.finish(.success(()))
        try await waitUntil("The late viewer is released without reading a frame") {
            camera.phase == .unavailable && api.releases.count == 1
        }
        XCTAssertEqual(api.releases.map(\.id), api.opened.map(\.session_id))
        XCTAssertEqual(api.releases.map(\.cancelled), [false])
        XCTAssertTrue(api.frameReads.isEmpty)
        XCTAssertNil(camera.awayStill)
        XCTAssertEqual(api.nonCameraCalls, 0)
    }

    func testCheckPreparationWaitsForOldCameraLeaseRelease() async throws {
        let api = CameraLifecycleAPI(), camera = StudioCameraStore()
        let release = CameraLifecycleGate<Void>()
        api.releaseHandler = { _, _ in _ = try await release.wait() }
        defer { release.finish(.success(())); camera.stop() }
        start(camera, api)
        try await waitUntil("The old viewer has started") { api.frameReads.count == 1 }
        let oldLease = try XCTUnwrap(api.opened.first)
        var preparationComplete = false
        let preparation = Task {
            await camera.stopAndWait()
            preparationComplete = true
        }
        defer { preparation.cancel() }
        try await waitUntil("Check preparation is waiting for the old release") { release.isWaiting }
        XCTAssertFalse(preparationComplete, "The exclusive check must not start while the old camera lease is being released")
        XCTAssertEqual(camera.phase, .stopping)
        XCTAssertEqual(api.releases.map(\.id), [oldLease.session_id])
        XCTAssertEqual(api.releases.map(\.cancelled), [false])
        start(camera, api)
        XCTAssertEqual(api.starts.count, 1, "A Play during cleanup must not queue another viewer")
        release.finish(.success(()))
        await preparation.value
        XCTAssertTrue(preparationComplete)
        XCTAssertEqual(api.events.last, "released", "Preparation completes only after the server release finishes")
        try await waitUntil("Cleanup finishes in the stopped state") { camera.phase == .stopped }
        XCTAssertEqual(api.starts.count, 1)
        XCTAssertEqual(api.releases.count, 1)
        XCTAssertEqual(api.nonCameraCalls, 0)
    }

    func testRestartWaitsForOldReleaseAndDiscardsLateOldFrame() async throws {
        let api = CameraLifecycleAPI(), camera = StudioCameraStore()
        let oldFrame = CameraLifecycleGate<StudioCameraFrame>(), release = CameraLifecycleGate<Void>()
        let pixels = jpeg()
        api.frameHandler = { _, index in
            if index == 1 { return try await oldFrame.wait() }
            try await Task.sleep(for: .seconds(30)); throw StudioCameraError.unavailable
        }
        api.releaseHandler = { _, index in if index == 1 { _ = try await release.wait() } }
        defer { oldFrame.finish(.failure(CancellationError())); release.finish(.success(())); camera.stop() }
        start(camera, api)
        try await waitUntil("Old frame read is suspended") { oldFrame.isWaiting }
        let first = try XCTUnwrap(api.opened.first)
        camera.stop()
        XCTAssertEqual(camera.phase, .stopping)
        start(camera, api) // A disabled retry must not create a hidden queued start.
        oldFrame.finish(.success(.init(sessionID: first.session_id, printerID: printerID,
                                      sequence: 1, ageMilliseconds: 0, jpeg: pixels)))
        try await waitUntil("Old release is suspended") { release.isWaiting }
        XCTAssertEqual(camera.phase, .stopping)
        XCTAssertEqual(api.starts.count, 1, "Opening another lease must wait for the old DELETE")
        XCTAssertNil(camera.image, "A late valid frame from the retired lease must not repopulate the image")
        release.finish(.success(()))
        try await waitUntil("Play becomes available only after old cleanup") { camera.phase == .stopped }
        XCTAssertEqual(api.starts.count, 1, "Cleanup must not automatically restart playback")
        start(camera, api)
        try await waitUntil("New lease opened after release") { api.starts.count == 2 && api.frameReads.count == 2 }
        XCTAssertNotEqual(api.opened[0].session_id, api.opened[1].session_id)
        XCTAssertEqual(api.events.prefix(4), ["start", "frame", "release", "released"])
        XCTAssertEqual(camera.phase, .connecting); XCTAssertNil(camera.image)
        camera.stop()
        try await waitUntil("Second lease released") { api.releases.count == 2 }
        XCTAssertEqual(api.releases.map(\.id), api.opened.map(\.session_id))
        XCTAssertEqual(api.releases.map(\.cancelled), [false, false]); XCTAssertEqual(api.nonCameraCalls, 0)
    }

    func testLateWaitingResponseCannotRestoreConnectingAfterStop() async throws {
        let api = CameraLifecycleAPI(), camera = StudioCameraStore(), response = CameraLifecycleGate<StudioCameraFrame>()
        api.frameHandler = { _, _ in try await response.wait() }
        defer { response.finish(.failure(CancellationError())); camera.stop() }
        start(camera, api)
        try await waitUntil("Frame read is suspended") { response.isWaiting }
        camera.stop()
        response.finish(.failure(StudioCameraError.waiting))
        try await waitUntil("Late response unwound and released its lease") { api.events.last == "released" && camera.phase == .stopped }
        XCTAssertEqual(camera.phase, .stopped); XCTAssertNil(camera.image); XCTAssertNil(camera.message)
        XCTAssertEqual(api.releases.count, 1); XCTAssertFalse(api.releases[0].cancelled)
        XCTAssertEqual(api.starts.count, 1)
    }

    func testWatchdogClearsLiveImageWhileNextFrameGETIsStalled() async throws {
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI(), pixels = jpeg()
        let ticks = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let camera = StudioCameraStore(uptime: { clock.value }, waitForWatchdogTick: {
            for await _ in ticks.stream { return }
            throw CancellationError()
        })
        let readStarted = expectation(description: "Second frame GET entered the stall")
        api.frameHandler = { id, index in
            if index == 1 {
                return .init(sessionID: id, printerID: "synthetic-camera-printer", sequence: 1, ageMilliseconds: 1500, jpeg: pixels)
            }
            readStarted.fulfill()
            try await Task.sleep(for: .seconds(30)); throw StudioCameraError.unavailable
        }
        defer { camera.stop(); ticks.continuation.finish() }
        start(camera, api)
        await fulfillment(of: [readStarted], timeout: 3)
        XCTAssertEqual(camera.phase, .live)
        XCTAssertEqual(api.frameReads.count, 2)
        XCTAssertNotNil(camera.image)
        let expired = expectation(description: "Watchdog retires the expired picture and completes DELETE")
        let phase = camera.$phase.filter { $0 == .unavailable }.prefix(1).sink { _ in expired.fulfill() }
        defer { phase.cancel() }
        // Age is measured from frame capture, not merely its arrival at the UI.
        clock.value += 1.6
        ticks.continuation.yield(())
        await fulfillment(of: [expired], timeout: 3)
        XCTAssertEqual(camera.phase, .unavailable)
        XCTAssertEqual(api.releases.count, 1)
        XCTAssertEqual(camera.message, "The camera stopped updating.")
        XCTAssertNil(camera.image); XCTAssertEqual(api.starts.count, 1)
        XCTAssertEqual(api.releases.map(\.id), api.opened.map(\.session_id))
        XCTAssertEqual(api.releases.map(\.cancelled), [false]); XCTAssertEqual(api.nonCameraCalls, 0)
    }

    func testFirstFrameTimeoutClearsConnectingWithoutAutomaticRestart() async throws {
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI()
        let camera = StudioCameraStore(uptime: { clock.value })
        defer { camera.stop() }
        start(camera, api)
        try await waitUntil("First GET is suspended") { api.frameReads.count == 1 }
        clock.value += 15.1
        try await waitUntil("First-frame watchdog releases the lease") { camera.phase == .unavailable && api.releases.count == 1 }
        XCTAssertNil(camera.image); XCTAssertEqual(api.starts.count, 1)
        XCTAssertEqual(api.releases.map(\.cancelled), [false])
    }

    func testFailedFeedShowsStoppingUntilReleaseThenAcceptsOneExplicitRetry() async throws {
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI(), release = CameraLifecycleGate<Void>()
        let camera = StudioCameraStore(uptime: { clock.value })
        api.releaseHandler = { _, index in if index == 1 { _ = try await release.wait() } }
        defer { release.finish(.success(())); camera.stop() }
        start(camera, api)
        try await waitUntil("Initial frame GET started") { api.frameReads.count == 1 }
        let oldLease = try XCTUnwrap(api.opened.first)
        clock.value += 15.1
        try await waitUntil("Watchdog is awaiting DELETE") { release.isWaiting }
        XCTAssertEqual(camera.phase, .stopping)
        XCTAssertEqual(camera.message, "The camera stopped updating.")
        XCTAssertNil(camera.image)
        start(camera, api); start(camera, api)
        XCTAssertEqual(api.starts.count, 1)
        XCTAssertEqual(api.releases.map(\.id), [oldLease.session_id])
        XCTAssertEqual(api.releases.map(\.cancelled), [false])
        release.finish(.success(()))
        try await waitUntil("Cleanup exposes a usable retry") { camera.phase == .unavailable }
        XCTAssertEqual(camera.message, "The camera stopped updating.")
        XCTAssertEqual(api.starts.count, 1, "No automatic restart on cleanup completion")
        start(camera, api); start(camera, api)
        try await waitUntil("Exactly one new lease opened") { api.starts.count == 2 && api.frameReads.count == 2 }
        XCTAssertNotEqual(api.opened[1].session_id, oldLease.session_id)
        XCTAssertEqual(camera.phase, .connecting); XCTAssertNil(camera.message)
        camera.stop()
        try await waitUntil("New lease stopped exactly once") { camera.phase == .stopped && api.releases.count == 2 }
        XCTAssertEqual(api.releases.map(\.id), api.opened.map(\.session_id))
        XCTAssertEqual(api.releases.map(\.cancelled), [false, false]); XCTAssertEqual(api.nonCameraCalls, 0)
    }

    func testRepeatedSequenceDoesNotRenewLiveFrameDeadline() async throws {
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI(), pixels = jpeg()
        let camera = StudioCameraStore(uptime: { clock.value })
        api.frameHandler = { id, _ in
            .init(sessionID: id, printerID: "synthetic-camera-printer", sequence: 1, ageMilliseconds: 0, jpeg: pixels)
        }
        defer { camera.stop() }
        start(camera, api)
        try await waitUntil("First frame is live") { camera.phase == .live }
        clock.value += 2
        try await waitUntil("Same sequence arrived again") { api.frameReads.count >= 2 }
        clock.value += 1.1
        try await waitUntil("Duplicate frames do not reset the deadline") { camera.phase == .unavailable }
        XCTAssertNil(camera.image); XCTAssertEqual(api.starts.count, 1)
        try await waitUntil("Expired lease released") { api.releases.count == 1 }
    }

    func testRemoteSnapshotsDoNotPollFasterThanOneSecondOrRestartAfterStop() async throws {
        let api = CameraLifecycleAPI(), pixels = jpeg(), camera = StudioCameraStore()
        var reads: [TimeInterval] = []
        api.frameHandler = { id, _ in
            reads.append(ProcessInfo.processInfo.systemUptime)
            return .init(sessionID: id, printerID: "synthetic-camera-printer", sequence: 1,
                         ageMilliseconds: 0, jpeg: pixels)
        }
        defer { camera.stop() }
        start(camera, api)
        try await waitUntil("Initial and duplicate frame were read") { reads.count >= 2 }
        XCTAssertGreaterThanOrEqual(reads[1] - reads[0], 1,
                                    "Repeated pixels must not consume the relay's two-per-second admission budget")
        camera.stop()
        try await waitUntil("The lease closes") { camera.phase == .stopped && api.releases.count == 1 }
        let count = reads.count
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(reads.count, count)
        XCTAssertEqual(api.starts.count, 1)
        XCTAssertEqual(api.nonCameraCalls, 0)
    }

    private func client(_ fixture: CameraHTTPFixture, timeout: TimeInterval = 2,
                        waitForReadDeadline: @escaping @Sendable (TimeInterval) async throws -> Void = {
                            try await Task.sleep(for: .seconds($0))
                        }) throws -> (StudioControllerClient, String) {
        let id = UUID().uuidString
        CameraHTTPRegistry.shared.add(id, fixture)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CameraLifecycleURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Camera-Test": id]
        let api = try StudioControllerClient(configuration: StudioControllerTestFixture.configuration(),
            token: "synthetic-camera-token", sessionConfiguration: configuration, readTimeout: timeout,
            waitForReadDeadline: waitForReadDeadline)
        return (api, id)
    }
    private func headers(_ session: UUID, age: Int = 0) -> [String: String] {
        ["Content-Type": "image/jpeg", "X-Camera-Session": session.uuidString,
         "X-Camera-Sequence": "7", "X-Camera-Age-Ms": String(age), "X-Camera-Printer": printerID]
    }

    func testClientUsesAuthenticatedExactLeasePathsAndValidatesFrameMetadata() async throws {
        let lease = UUID(), pixels = jpeg(), frameHeaders = headers(lease), printer = printerID
        let fixture = CameraHTTPFixture { request in
            switch request.httpMethod {
            case "POST":
                return .init(status: 201, headers: ["Content-Type": "application/json"], body: try JSONSerialization.data(withJSONObject:
                    ["session_id": lease.uuidString, "printer_id": printer, "state": "awaiting_frame"]))
            case "DELETE": return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"released\":true}".utf8))
            default: return .init(headers: frameHeaders, body: pixels)
            }
        }
        let (api, key) = try client(fixture)
        defer { api.invalidate(); CameraHTTPRegistry.shared.remove(key) }
        let opened = try await api.startCamera(controllerID: controllerID, sessionID: controllerSession, printerID: printerID)
        let frame = try await api.cameraFrame(sessionID: opened.session_id)
        try await api.stopCamera(sessionID: opened.session_id)
        XCTAssertEqual(opened.session_id, lease); XCTAssertEqual(frame.sessionID, lease)
        XCTAssertEqual(frame.printerID, printerID); XCTAssertEqual(frame.sequence, 7); XCTAssertEqual(frame.jpeg, pixels)
        XCTAssertTrue((0...2500).contains(frame.ageMilliseconds))
        let requests = fixture.requests
        XCTAssertEqual(requests.map(\.method), ["POST", "GET", "DELETE"])
        XCTAssertEqual(requests.map(\.path), ["/v1/camera/sessions", "/v1/camera/sessions/\(lease.uuidString.lowercased())/frame", "/v1/camera/sessions/\(lease.uuidString.lowercased())"])
        XCTAssertEqual(requests.map(\.authorization), Array(repeating: "Bearer synthetic-camera-token", count: 3))
        XCTAssertEqual(requests[1].accept, "image/jpeg")
        let intent = try XCTUnwrap(JSONSerialization.jsonObject(with: requests[0].body) as? [String: String])
        XCTAssertEqual(intent, ["controller_id": controllerID.uuidString.lowercased(), "session_id": controllerSession.uuidString.lowercased(), "printer_id": printerID])
        XCTAssertTrue(requests[1].body.isEmpty); XCTAssertTrue(requests[2].body.isEmpty)
    }

    func testClientRejectsWrongFrameOriginSessionHeadersAndBodyBounds() async throws {
        let lease = UUID(), pixels = jpeg(), good = headers(lease)
        var cases: [(String, CameraHTTPResponse)] = []
        for (field, value) in [("X-Camera-Session", UUID().uuidString), ("X-Camera-Sequence", "0"),
                               ("X-Camera-Sequence", "18446744073709551616"), ("X-Camera-Age-Ms", "-1"),
                               ("X-Camera-Age-Ms", "2501"), ("X-Camera-Printer", ""),
                               ("X-Camera-Printer", String(repeating: "p", count: 129)), ("Content-Type", "application/json")] {
            var changed = good; changed[field] = value
            cases.append((field + ":" + value, .init(headers: changed, body: pixels)))
        }
        var missing = good; missing.removeValue(forKey: "X-Camera-Sequence")
        cases.append(("missing sequence", .init(headers: missing, body: pixels)))
        cases.append(("wrong origin", .init(headers: good, body: pixels, responseURL: URL(string: "https://elsewhere.invalid/frame"))))
        cases.append(("incomplete JPEG", .init(headers: good, body: pixels.dropLast())))
        var declaredTooLarge = good; declaredTooLarge["Content-Length"] = "524289"
        cases.append(("oversized declared body", .init(headers: declaredTooLarge, body: pixels)))
        cases.append(("oversized actual body", .init(headers: good, body: Data(repeating: 1, count: 524_289))))
        for (name, response) in cases {
            let fixture = CameraHTTPFixture { _ in response }, (api, key) = try client(fixture)
            defer { api.invalidate(); CameraHTTPRegistry.shared.remove(key) }
            do { _ = try await api.cameraFrame(sessionID: lease); XCTFail("Accepted \(name)") }
            catch { XCTAssertEqual(error as? StudioCameraError, .invalidFrame, name) }
        }
    }

    func testClientMapsWaitingAndSourceChangeWithoutTreatingAuthorizationErrorAsImage() async throws {
        for (status, code, expected) in [(409, "camera_not_ready", StudioCameraError.waiting),
                                         (409, "camera_source_changed", .changedSource),
                                         (409, "camera_session_expired", .unavailable),
                                         (401, "unauthorized", .invalidFrame)] {
            let body = try JSONSerialization.data(withJSONObject: ["error": ["code": code]])
            let fixture = CameraHTTPFixture { _ in .init(status: status, headers: ["Content-Type": "application/json"], body: body) }
            let (api, key) = try client(fixture)
            defer { api.invalidate(); CameraHTTPRegistry.shared.remove(key) }
            do { _ = try await api.cameraFrame(sessionID: UUID()); XCTFail("Accepted \(code)") }
            catch { XCTAssertEqual(error as? StudioCameraError, expected, code) }
        }
    }

    func testClientIncludesTransitTimeAndRejectsCombinedExpiredAge() async throws {
        let lease = UUID(), pixels = jpeg()
        for age in [500, 2400] {
            let frameHeaders = headers(lease, age: age)
            let fixture = CameraHTTPFixture { _ in .init(headers: frameHeaders, body: pixels, delay: 0.2) }
            let (api, key) = try client(fixture)
            defer { api.invalidate(); CameraHTTPRegistry.shared.remove(key) }
            do {
                let frame = try await api.cameraFrame(sessionID: lease)
                XCTAssertEqual(age, 500, "An old frame cannot acquire fresh age by spending time in transit")
                XCTAssertGreaterThanOrEqual(frame.ageMilliseconds, 690)
            } catch {
                XCTAssertEqual(age, 2400, "The bounded, fresh delayed frame should remain usable")
                XCTAssertEqual(error as? StudioCameraError, .staleFrame, "A late valid frame is skipped, not fatal")
            }
        }
    }

    func testClientDeadlineCancelsStalledCameraRead() async throws {
        let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let fixture = CameraHTTPFixture { _ in
            started.continuation.yield(())
            return .init(stalled: true)
        }
        let (api, key) = try client(fixture, timeout: 0.05, waitForReadDeadline: { seconds in
            XCTAssertEqual(seconds, 0.05)
            for await _ in started.stream {
                try Task.checkCancellation()
                fixture.reachedDeadline()
                return
            }
            throw CancellationError()
        })
        var returned = false
        let read = Task {
            defer { returned = true }
            let start = ProcessInfo.processInfo.systemUptime
            do { _ = try await api.cameraFrame(sessionID: UUID()); XCTFail("Stalled camera request did not time out") }
            catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
            XCTAssertFalse(api.hasActiveRequests)
        }
        defer {
            started.continuation.finish()
            read.cancel()
            api.invalidate()
            CameraHTTPRegistry.shared.remove(key)
        }
        try await waitUntil("The active stalled read returned at the injected deadline", timeout: 2) { returned }
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(fixture.deadlines, 1)
        try await waitUntil("URLProtocol was cancelled") { fixture.stops == 1 }
    }
}

private enum CameraLifecycleTestError: Error { case timedOut }
@MainActor private final class CameraLifecycleClock { var value: TimeInterval = 100 }

/// Deliberately ignores cancellation to exercise late completion, never a network call.
@MainActor private final class CameraLifecycleGate<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?
    var isWaiting: Bool { continuation != nil }
    func wait() async throws -> Value {
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func finish(_ result: Result<Value, Error>) {
        guard self.result == nil else { return }
        self.result = result
        let pending = continuation; continuation = nil; pending?.resume(with: result)
    }
}

@MainActor private final class CameraLifecycleAPI: StudioControllerAPI {
    struct Start { let controller: UUID; let session: UUID; let printer: String }
    struct Release { let id: UUID; let cancelled: Bool }
    var starts: [Start] = [], opened: [StudioCameraSession] = [], frameReads: [UUID] = [], releases: [Release] = []
    var events: [String] = [], nonCameraCalls = 0
    var startHandler: (() async throws -> Void)?
    var frameHandler: ((UUID, Int) async throws -> StudioCameraFrame)?
    var releaseHandler: ((UUID, Int) async throws -> Void)?
    func startCamera(controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioCameraSession {
        starts.append(.init(controller: controllerID, session: sessionID, printer: printerID)); events.append("start")
        try await startHandler?()
        let result = StudioCameraSession(session_id: UUID(), printer_id: printerID, state: "awaiting_frame")
        opened.append(result); return result
    }
    func cameraFrame(sessionID: UUID) async throws -> StudioCameraFrame {
        frameReads.append(sessionID); events.append("frame")
        if let frameHandler { return try await frameHandler(sessionID, frameReads.count) }
        try await Task.sleep(for: .seconds(30)); throw StudioCameraError.unavailable
    }
    func stopCamera(sessionID: UUID) async throws {
        releases.append(.init(id: sessionID, cancelled: Task.isCancelled)); events.append("release")
        try await releaseHandler?(sessionID, releases.count); events.append("released")
    }
    var h264Starts: [Start] = [], h264Opened: [StudioCameraSession] = [], h264Reads: [UUID] = [], h264Releases: [Release] = []
    var h264Records: [StudioH264CameraRecord] = []
    var h264RepeatingFrames = false
    var h264RecordDelay: Duration?
    var h264BeforeRecords: (() async throws -> Void)?
    var h264AfterRecords: (() throws -> Void)?
    var h264StartStalled = false, h264HeartbeatStalled = false
    var h264HeartbeatCount = 0
    var h264Clock: CameraLifecycleClock?
    func startH264Camera(controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioCameraSession {
        h264Starts.append(.init(controller: controllerID, session: sessionID, printer: printerID))
        if h264StartStalled { try await Task.sleep(for: .seconds(30)); throw StudioCameraError.unavailable }
        let result = StudioCameraSession(session_id: UUID(), printer_id: printerID, state: "awaiting_frame")
        h264Opened.append(result); return result
    }
    func heartbeatH264Camera(sessionID: UUID, nonce: UUID) async throws -> StudioH264Heartbeat {
        h264HeartbeatCount += 1
        if h264HeartbeatStalled { try await Task.sleep(for: .seconds(30)); throw StudioCameraError.unavailable }
        guard let viewer = h264Opened.first(where: { $0.session_id == sessionID }) else { throw StudioCameraError.changedSource }
        return .init(sessionID: sessionID, printerID: viewer.printer_id, nonce: nonce, serverMonotonic: h264Clock?.value ?? 100)
    }
    func streamH264Camera(sessionID: UUID, printerID: String,
        receive: @escaping @MainActor @Sendable (StudioH264CameraRecord) throws -> Void) async throws {
        h264Reads.append(sessionID)
        try await h264BeforeRecords?()
        for record in h264Records {
            if case .picture = record, let delay = h264RecordDelay { try await Task.sleep(for: delay) }
            try receive(record)
        }
        try h264AfterRecords?()
        if h264RepeatingFrames, case .configuration(let format)? = h264Records.first {
            var stamp: UInt32 = 3000
            while !Task.isCancelled {
                h264Clock?.value += 0.02
                try receive(.picture(.init(formatID: format.id, timestamp: stamp, isIDR: false,
                    nals: [Data([0x41, 1, 2, 3])], receivedMonotonic: h264Clock?.value ?? 100)))
                stamp &+= 3000
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await Task.sleep(for: .seconds(30)); throw StudioCameraError.unavailable
    }
    func stopH264Camera(sessionID: UUID) async throws {
        h264Releases.append(.init(id: sessionID, cancelled: Task.isCancelled))
        try await releaseHandler?(sessionID, h264Releases.count)
    }
    private func unexpected() -> StudioControllerError { nonCameraCalls += 1; return .unavailable }
    func health() async throws -> StudioControllerHealth { throw unexpected() }
    func status() async throws -> StudioControllerStatus { throw unexpected() }
    func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact { throw unexpected() }
    func submit(_ request: StudioControllerRequest) async throws -> StudioControllerJob { throw unexpected() }
    func printReviewContract() async throws -> StudioControllerPrintReviewContract { throw unexpected() }
    func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview { throw unexpected() }
    func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference,
                                   clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh { throw unexpected() }
    func authorizePrint(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReview,
                        clientInstanceID: UUID) async throws -> StudioControllerPrintAuthorization { throw unexpected() }
    func confirmPrint(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReview,
                      clientInstanceID: UUID, requestID: UUID, stageRequestID: UUID, confirmedAt: Date) async throws -> StudioControllerPrintAuthorization { throw unexpected() }
    func submitTaskControl(_ request: StudioControllerTaskControlRequest) async throws -> StudioControllerTaskControlJob { throw unexpected() }
    func taskControl(id: UUID) async throws -> StudioControllerTaskControlJob { throw unexpected() }
    func acknowledgeChamberLight(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerLampAcknowledgmentResponse { throw unexpected() }
    func acknowledgePrint(id: UUID, confirmation: StudioControllerPrintAcknowledgment) async throws -> StudioControllerJob { throw unexpected() }
    func printReview(id: UUID) async throws -> StudioControllerPrintReview { throw unexpected() }
    func job(id: UUID) async throws -> StudioControllerJob { throw unexpected() }
    func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob { throw unexpected() }
    func invalidate() { nonCameraCalls += 1 }
}

private struct CameraHTTPResponse: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    var responseURL: URL?
    var delay: TimeInterval = 0
    var stalled = false
}
private final class CameraHTTPFixture: @unchecked Sendable {
    struct Request {
        let method: String; let path: String; let authorization: String; let accept: String; let body: Data
    }
    let handler: @Sendable (URLRequest) throws -> CameraHTTPResponse
    private let lock = NSLock()
    private var recorded: [Request] = [], stopCount = 0, deadlineCount = 0
    init(_ handler: @escaping @Sendable (URLRequest) throws -> CameraHTTPResponse) { self.handler = handler }
    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return recorded }
    var stops: Int { lock.lock(); defer { lock.unlock() }; return stopCount }
    var deadlines: Int { lock.lock(); defer { lock.unlock() }; return deadlineCount }
    func record(_ request: URLRequest) {
        let snapshot = Request(method: request.httpMethod ?? "", path: request.url?.path ?? "",
            authorization: request.value(forHTTPHeaderField: "Authorization") ?? "",
            accept: request.value(forHTTPHeaderField: "Accept") ?? "", body: cameraTestBody(request))
        lock.lock(); recorded.append(snapshot); lock.unlock()
    }
    func stopped() { lock.lock(); stopCount += 1; lock.unlock() }
    func reachedDeadline() { lock.lock(); deadlineCount += 1; lock.unlock() }
}
private final class CameraHTTPRegistry: @unchecked Sendable {
    static let shared = CameraHTTPRegistry()
    private let lock = NSLock()
    private var fixtures: [String: CameraHTTPFixture] = [:]
    func add(_ key: String, _ fixture: CameraHTTPFixture) { lock.lock(); fixtures[key] = fixture; lock.unlock() }
    func remove(_ key: String) { lock.lock(); fixtures.removeValue(forKey: key); lock.unlock() }
    func fixture(_ key: String) -> CameraHTTPFixture? { lock.lock(); defer { lock.unlock() }; return fixtures[key] }
}
private final class CameraLifecycleURLProtocol: URLProtocol, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var stopped = false
    private var fixture: CameraHTTPFixture?
    private var delivery: DispatchWorkItem?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        do {
            guard let key = request.value(forHTTPHeaderField: "X-Camera-Test"),
                  let fixture = CameraHTTPRegistry.shared.fixture(key), let url = request.url else { throw URLError(.resourceUnavailable) }
            self.fixture = fixture; fixture.record(request)
            let result = try fixture.handler(request)
            guard !result.stalled else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock(); defer { self.lock.unlock() }
                guard !self.stopped else { return }
                guard let response = HTTPURLResponse(url: result.responseURL ?? url, statusCode: result.status,
                    httpVersion: "HTTP/1.1", headerFields: result.headers) else {
                    self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
                }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: result.body)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            delivery = work
            DispatchQueue.global().asyncAfter(deadline: .now() + result.delay, execute: work)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true; delivery?.cancel(); fixture?.stopped()
    }
}
private func cameraTestBody(_ request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open(); defer { stream.close() }
    var result = Data(), buffer = [UInt8](repeating: 0, count: 1024)
    while result.count <= 4096 {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }; result.append(contentsOf: buffer.prefix(count))
    }
    return result
}


extension StudioCameraLifecycleTests {
    private func nativeRecords(receivedMonotonic: TimeInterval = 100) throws -> [StudioH264CameraRecord] {
        let sps = try XCTUnwrap(Data(base64Encoded: "Z0IACpZTBYmI")), pps = try XCTUnwrap(Data(base64Encoded: "aMljiA=="))
        let description = try XCTUnwrap(StudioH264SampleMaker.makeFormat(sps: sps, pps: pps))
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        let format = StudioH264Configuration(id: StudioH264CameraDecoder.formatID(sps: sps, pps: pps), sps: sps, pps: pps,
            width: Int(dimensions.width), height: Int(dimensions.height))
        return [.configuration(format), .picture(.init(formatID: format.id, timestamp: 0, isIDR: true,
            nals: [Data([0x65, 1, 2, 3])], receivedMonotonic: receivedMonotonic))]
    }

    func testAwayNativeWatchRetriesOneAuthenticatedNoPictureTimeoutAndShowsVideo() async throws {
        let api = CameraLifecycleAPI(), clock = CameraLifecycleClock(), released = CameraLifecycleGate<Void>()
        api.h264Clock = clock
        api.h264Records = Array(try nativeRecords().prefix(1))
        var deliveredFormat = false, samples = 0
        api.h264AfterRecords = { deliveredFormat = true }
        api.releaseHandler = { _, index in if index == 1 { try await released.wait() } }
        let player = StudioH264CameraPlayer(clock: { clock.value }, enqueue: { _ in samples += 1 },
            ready: { true }, failed: { false }, accepting: { true })
        let camera = StudioCameraStore(uptime: { clock.value }, nativePlayer: player)
        defer { released.finish(.success(())); camera.stop() }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID,
                     nativeVideo: true, request: .awayLive, retryFirstPictureWhile: { true })
        try await waitUntil("The first authenticated format has arrived") { deliveredFormat }
        XCTAssertEqual(samples, 0)
        clock.value += 6
        try await waitUntil("The stalled first viewer must close before retrying") { released.isWaiting }
        XCTAssertEqual(api.h264Starts.count, 1)
        XCTAssertEqual(camera.phase, .connecting, "Allow Stop while the stalled viewer closes")
        XCTAssertEqual(api.h264Releases.map(\.id), api.h264Opened.map(\.session_id))
        api.h264Records = try nativeRecords(receivedMonotonic: clock.value)
        released.finish(.success(()))
        try await waitUntil("The second viewer produces a picture") { camera.phase == .live && samples == 1 }
        XCTAssertEqual(api.h264Starts.count, 2)
        XCTAssertEqual(api.h264Starts.map(\.printer), [printerID, printerID])
        XCTAssertEqual(api.h264Starts.map(\.session), [controllerSession, controllerSession])
        XCTAssertEqual(api.h264Releases.count, 1)
        XCTAssertTrue(camera.videoLayer === player.layer)
        await camera.stopAndWait()
        XCTAssertEqual(api.h264Releases.map(\.id), api.h264Opened.map(\.session_id))
        XCTAssertEqual(api.h264Releases.map(\.cancelled), [false, false])
        XCTAssertEqual(api.nonCameraCalls, 0)
    }

    func testAwayNativeRetryStopsWhenWatchOrSourceIsRetired() async throws {
        for ownerStops in [true, false] {
            let api = CameraLifecycleAPI(), clock = CameraLifecycleClock(), released = CameraLifecycleGate<Void>()
            api.h264Clock = clock
            api.h264Records = Array(try nativeRecords().prefix(1))
            var deliveredFormat = false, currentSource = true
            api.h264AfterRecords = { deliveredFormat = true }
            api.releaseHandler = { _, _ in try await released.wait() }
            let player = StudioH264CameraPlayer(clock: { clock.value })
            let camera = StudioCameraStore(uptime: { clock.value }, nativePlayer: player)
            defer { released.finish(.success(())); camera.stop() }
            camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID,
                         nativeVideo: true, request: .awayLive, retryFirstPictureWhile: { currentSource })
            try await waitUntil("Authenticated stream has a format") { deliveredFormat }
            clock.value += 6
            try await waitUntil("The old viewer is being released") { released.isWaiting }
            if ownerStops { camera.stop() }
            else { currentSource = false }
            released.finish(.success(()))
            try await waitUntil("Retired playback has finalized") { camera.phase == (ownerStops ? .stopped : .unavailable) }
            XCTAssertEqual(api.h264Starts.count, 1)
            XCTAssertEqual(api.h264Releases.map(\.id), api.h264Opened.map(\.session_id))
        }
    }

    func testAwayNativeWatchNeverRetriesTerminalErrorsOrExtendsTheFirstPictureBudget() async throws {
        for error in [StudioControllerError.denied as Error, StudioCameraError.invalidFrame] {
            let api = CameraLifecycleAPI(), clock = CameraLifecycleClock()
            api.h264Clock = clock
            api.h264Records = Array(try nativeRecords().prefix(1))
            api.h264AfterRecords = { throw error }
            let player = StudioH264CameraPlayer(clock: { clock.value })
            let camera = StudioCameraStore(uptime: { clock.value }, nativePlayer: player)
            defer { camera.stop() }
            camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID,
                         nativeVideo: true, request: .awayLive, retryFirstPictureWhile: { true })
            try await waitUntil("A terminal stream error closes the original viewer") { camera.phase == .unavailable }
            XCTAssertEqual(api.h264Starts.count, 1)
            XCTAssertEqual(api.h264Releases.map(\.id), api.h264Opened.map(\.session_id))
        }

        let api = CameraLifecycleAPI(), clock = CameraLifecycleClock()
        api.h264Clock = clock
        api.h264Records = Array(try nativeRecords().prefix(1))
        var formats = 0
        api.h264AfterRecords = { formats += 1 }
        let player = StudioH264CameraPlayer(clock: { clock.value })
        let camera = StudioCameraStore(uptime: { clock.value }, nativePlayer: player)
        defer { camera.stop() }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID,
                     nativeVideo: true, request: .awayLive, retryFirstPictureWhile: { true })
        try await waitUntil("The first viewer has reported its format") { formats == 1 }
        clock.value += 6
        try await waitUntil("The retry has reported its format") { formats == 2 }
        clock.value += 9
        try await waitUntil("The original first-picture deadline retires the retry") { camera.phase == .unavailable }
        XCTAssertEqual(api.h264Starts.count, 2)
        XCTAssertEqual(api.h264Releases.map(\.id), api.h264Opened.map(\.session_id))
        XCTAssertEqual(api.h264Releases.map(\.cancelled), [false, false])
    }
    func testNativeVideoUsesOnlyNativeEndpointsAndReleasesExactLeaseOnce() async throws {
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI()
        api.h264Clock = clock
        let player = StudioH264CameraPlayer(clock: { clock.value }, enqueue: { _ in }, ready: { false }, failed: { false }, accepting: { true })
        let camera = StudioCameraStore(uptime: { clock.value }, nativePlayer: player)
        defer { camera.stop() }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
        try await waitUntil("Native stream admitted") { api.h264Reads.count == 1 }
        XCTAssertTrue(camera.videoLayer === player.layer); XCTAssertTrue(camera.usesNativeVideo)
        XCTAssertTrue(api.starts.isEmpty); XCTAssertTrue(api.frameReads.isEmpty)
        let viewer = try XCTUnwrap(api.h264Opened.first)
        await camera.stopAndWait()
        XCTAssertEqual(camera.phase, .stopped); XCTAssertNil(camera.videoLayer)
        XCTAssertEqual(api.h264Releases.map(\.id), [viewer.session_id]); XCTAssertEqual(api.h264Releases.map(\.cancelled), [false])
        XCTAssertEqual(api.h264Starts.count, 1); XCTAssertEqual(api.nonCameraCalls, 0)
    }
    func testImmediateStopAndWaitFinalizesBeforeReturning() async throws {
        let api = CameraLifecycleAPI(), camera = StudioCameraStore()
        defer { camera.stop() }
        start(camera, api)
        try await waitUntil("Frame read started") { api.frameReads.count == 1 }
        let lease = try XCTUnwrap(api.opened.first)
        await camera.stopAndWait()
        XCTAssertEqual(camera.phase, .stopped); XCTAssertNil(camera.image)
        XCTAssertEqual(api.releases.map(\.id), [lease.session_id])
        XCTAssertEqual(api.releases.map(\.cancelled), [false])
        start(camera, api)
        try await waitUntil("Explicit restart opened a new lease") { api.frameReads.count == 2 }
        XCTAssertNotEqual(api.opened[1].session_id, lease.session_id)
    }

    func testConcurrentNativeStopWaitersBothObserveFinalizedState() async throws {
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI(), gate = CameraLifecycleGate<Void>()
        api.h264Clock = clock; api.releaseHandler = { _, index in if index == 1 { try await gate.wait() } }
        let camera = StudioCameraStore(uptime: { clock.value })
        defer { gate.finish(.success(())); camera.stop() }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
        try await waitUntil("Native stream started") { api.h264Reads.count == 1 }
        let lease = try XCTUnwrap(api.h264Opened.first)
        var firstReturned = false, secondEntered = false, secondReturned = false
        let first = Task {
            await camera.stopAndWait()
            XCTAssertEqual(camera.phase, .stopped); XCTAssertNil(camera.videoLayer)
            firstReturned = true
        }
        defer { first.cancel() }
        try await waitUntil("Lease release is gated") { gate.isWaiting }
        let second = Task {
            secondEntered = true
            await camera.stopAndWait()
            XCTAssertEqual(camera.phase, .stopped); XCTAssertNil(camera.videoLayer)
            secondReturned = true
        }
        defer { second.cancel() }
        try await waitUntil("Second waiter entered") { secondEntered }
        XCTAssertFalse(firstReturned); XCTAssertFalse(secondReturned)
        XCTAssertEqual(camera.phase, .stopping)
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
        XCTAssertEqual(api.h264Starts.count, 1)
        gate.finish(.success(()))
        await first.value; await second.value
        XCTAssertTrue(firstReturned); XCTAssertTrue(secondReturned)
        XCTAssertEqual(api.h264Releases.map(\.id), [lease.session_id])
        XCTAssertEqual(api.h264Releases.map(\.cancelled), [false])
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
        try await waitUntil("Explicit restart opens a new lease") { api.h264Reads.count == 2 }
        XCTAssertNotEqual(api.h264Opened[1].session_id, lease.session_id)
        await camera.stopAndWait()
        XCTAssertEqual(camera.phase, .stopped)
        XCTAssertEqual(api.h264Releases.map(\.id), api.h264Opened.map(\.session_id))
        XCTAssertEqual(api.h264Releases.map(\.cancelled), [false, false])
    }

    func testNativeVideoStopWaitBlocksAnotherPlayUntilLeaseCloses() async throws {
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI(), gate = CameraLifecycleGate<Void>()
        api.h264Clock = clock; api.releaseHandler = { _, _ in try await gate.wait() }
        let camera = StudioCameraStore(uptime: { clock.value })
        defer { gate.finish(.success(())); camera.stop() }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
        try await waitUntil("Native stream started") { api.h264Reads.count == 1 }
        let stopped = Task { await camera.stopAndWait() }; defer { stopped.cancel() }
        try await waitUntil("Native lease closing") { gate.isWaiting }
        XCTAssertEqual(camera.phase, .stopping)
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
        XCTAssertEqual(api.h264Starts.count, 1)
        gate.finish(.success(())); await stopped.value
        XCTAssertEqual(camera.phase, .stopped); XCTAssertEqual(api.h264Releases.count, 1)
    }
    func testNativeFirstPictureDeadlineStillExpiresWhenCompressedFramesKeepArriving() async throws {
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI()
        api.h264Clock = clock; api.h264Records = try nativeRecords(); api.h264RepeatingFrames = true
        var samples = 0
        let player = StudioH264CameraPlayer(clock: { clock.value }, enqueue: { _ in samples += 1 }, ready: { false }, failed: { false },
            accepting: { true }, firstPictureSeconds: 0.3)
        let camera = StudioCameraStore(uptime: { clock.value }, nativePlayer: player)
        defer { camera.stop() }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
        try await waitUntil("First-display deadline stops an undisplayed stream") { camera.phase == .unavailable && api.h264Releases.count == 1 }
        XCTAssertGreaterThan(samples, 1); XCTAssertEqual(api.h264Starts.count, 1)
        XCTAssertTrue(api.starts.isEmpty); XCTAssertEqual(api.nonCameraCalls, 0)
    }
    func testNativeStalePictureStopsAndDoesNotAutomaticallyRestart() async throws {
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI()
        api.h264Clock = clock; api.h264Records = try nativeRecords()
        let player = StudioH264CameraPlayer(clock: { clock.value }, enqueue: { _ in }, ready: { true }, failed: { false }, accepting: { true })
        let camera = StudioCameraStore(uptime: { clock.value }, nativePlayer: player)
        defer { camera.stop() }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
        try await waitUntil("Native renderer is live") { camera.phase == .live }
        clock.value += 4
        try await waitUntil("Stale video stops") { camera.phase == .unavailable && api.h264Releases.count == 1 }
        XCTAssertEqual(api.h264Starts.count, 1); XCTAssertEqual(api.h264Releases.map(\.cancelled), [false])
    }
    func testNativeInlineAndFullscreenReuseOneDisplayLayerAndOneViewer() async throws {
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI()
        api.h264Clock = clock
        let player = StudioH264CameraPlayer(clock: { clock.value })
        let camera = StudioCameraStore(uptime: { clock.value }, nativePlayer: player)
        defer { camera.stop() }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
        try await waitUntil("Native viewer started") { api.h264Reads.count == 1 }
        let inline = StudioSampleLayerView.Host(), fullscreen = StudioSampleLayerView.Host()
        inline.attachVideo(player.layer); fullscreen.attachVideo(player.layer, fullScreen: true)
        inline.attachVideo(player.layer)
        XCTAssertTrue(player.layer.superlayer === fullscreen.layer)
        fullscreen.detachVideo(); XCTAssertTrue(player.layer.superlayer === inline.layer)
        XCTAssertTrue(camera.videoLayer === player.layer); XCTAssertEqual(api.h264Starts.count, 1)
        inline.detachVideo(); await camera.stopAndWait(); XCTAssertEqual(api.h264Releases.count, 1)
    }
}


extension StudioCameraLifecycleTests {
    func testDroppingNativeOwnerReleasesLeaseWhileMediaReadIsStalled() async throws {
        let api = CameraLifecycleAPI(), gate = CameraLifecycleGate<Void>()
        api.h264BeforeRecords = { try await gate.wait() }
        defer { gate.finish(.success(())) }
        var owner: StudioCameraStore? = StudioCameraStore()
        weak let released = owner
        owner?.start(api: api, controllerID: controllerID, controllerSession: controllerSession,
                     printerID: printerID, nativeVideo: true)
        try await waitUntil("The native reader is waiting for data") { gate.isWaiting }
        owner = nil
        try await waitUntil("Closing the viewer can release a stalled read") { api.h264Releases.count == 1 }
        XCTAssertNil(released)
        XCTAssertEqual(api.h264Releases.map(\.id), api.h264Opened.map(\.session_id))
        XCTAssertFalse(api.h264Releases[0].cancelled)
        gate.finish(.success(()))
    }

    func testNativeOwnerDeallocationCancelsViewerAndReleasesLease() async throws {
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI()
        api.h264Clock = clock
        let viewerStarted = expectation(description: "Native reader entered")
        let viewerReleased = expectation(description: "Deallocated owner released the native viewer")
        viewerStarted.assertForOverFulfill = true
        viewerReleased.assertForOverFulfill = true
        api.h264BeforeRecords = { viewerStarted.fulfill() }
        api.releaseHandler = { _, _ in viewerReleased.fulfill() }

        var camera: StudioCameraStore? = StudioCameraStore(uptime: { clock.value })
        defer { camera?.stop() }
        camera?.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
        await fulfillment(of: [viewerStarted], timeout: 3)
        let viewer = try XCTUnwrap(api.h264Opened.first)
        XCTAssertEqual(api.h264Reads, [viewer.session_id])
        XCTAssertTrue(api.h264Releases.isEmpty)

        // Check owner lifetime before waiting for the independent release task.
        weak let releasedOwner = camera
        camera = nil
        XCTAssertNil(releasedOwner)
        await fulfillment(of: [viewerReleased], timeout: 3)
        XCTAssertEqual(api.h264Starts.count, 1)
        XCTAssertEqual(api.h264Releases.map(\.id), [viewer.session_id])
        XCTAssertEqual(api.h264Releases.map(\.cancelled), [false])
        XCTAssertEqual(api.nonCameraCalls, 0)
    }
}


extension StudioCameraLifecycleTests {
    func testNativeFirstPictureDeadlineIncludesStalledStartAndInitialHeartbeat() async throws {
        for heartbeat in [false, true] {
            let clock = CameraLifecycleClock(), api = CameraLifecycleAPI()
            api.h264Clock = clock; api.h264StartStalled = !heartbeat; api.h264HeartbeatStalled = heartbeat
            let player = StudioH264CameraPlayer(clock: { clock.value }, firstPictureSeconds: 0.15)
            let camera = StudioCameraStore(uptime: { clock.value }, nativePlayer: player)
            defer { camera.stop() }
            camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
            try await waitUntil("Setup request reached the injected stall") { heartbeat ? api.h264HeartbeatCount == 1 : api.h264Starts.count == 1 }
            clock.value += 0.2
            try await waitUntil("Setup is covered by first-picture deadline") { camera.phase == .unavailable }
            XCTAssertEqual(api.h264Starts.count, 1); XCTAssertTrue(api.h264Reads.isEmpty)
            XCTAssertEqual(api.h264Releases.count, heartbeat ? 1 : 0)
            XCTAssertTrue(api.h264Releases.allSatisfy { !$0.cancelled })
        }
    }
    func testNativeRejectedAdmissionStillClosesTheDecodedExactViewer() async throws {
        for state in ["awaiting_frame", "unknown"] {
            let lease = UUID(), printer = state == "unknown" ? printerID : "different-printer"
            let fixture = CameraHTTPFixture { request in
                if request.httpMethod == "POST" {
                    return .init(status: 201, headers: ["Content-Type": "application/json"], body: try JSONSerialization.data(withJSONObject:
                        ["session_id": lease.uuidString, "printer_id": printer, "state": state]))
                }
                return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"released\":true}".utf8))
            }
            let (api, key) = try client(fixture)
            let camera = StudioCameraStore()
            defer { camera.stop(); api.invalidate(); CameraHTTPRegistry.shared.remove(key) }
            camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession, printerID: printerID, nativeVideo: true)
            try await waitUntil("Rejected native viewer was explicitly released") { camera.phase == .unavailable }
            XCTAssertEqual(fixture.requests.map(\.method), ["POST", "DELETE"])
            XCTAssertEqual(fixture.requests.last?.path, "/v1/camera/h264/sessions/" + lease.uuidString.lowercased())
        }
    }
    func testRetiredClientCancelsNormalRequestsButAllowsOnlyCameraDeleteToFinish() async throws {
        let lease = UUID()
        let fixture = CameraHTTPFixture { _ in
            .init(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"released\":true}".utf8))
        }
        let (api, key) = try client(fixture)
        let gate = CameraLifecycleGate<Void>()
        defer { gate.finish(.success(())); api.invalidate(); CameraHTTPRegistry.shared.remove(key) }
        let cleanup = Task<Void, Never> { try? await gate.wait(); try? await api.stopH264Camera(sessionID: lease) }
        api.invalidate(afterCamera: cleanup)
        do { _ = try await api.health(); XCTFail("A retired generation cannot issue ordinary requests") } catch {}
        XCTAssertTrue(fixture.requests.isEmpty)
        gate.finish(.success(())); await cleanup.value
        XCTAssertEqual(fixture.requests.map(\.method), ["DELETE"])
        XCTAssertEqual(fixture.requests.first?.path, "/v1/camera/h264/sessions/" + lease.uuidString.lowercased())
        XCTAssertEqual(fixture.requests.first?.authorization, "Bearer synthetic-camera-token")
    }
}


// Verification-only fixture stays outside app resources and never ships.
private struct NativeRendererProofFixture: Decodable {
    let schema_version: Int, kind: String, width: Int, height: Int, fps: Int
    let sps_base64: String, pps_base64: String
    let frames: [Frame]
    struct Frame: Decodable { let rtp_timestamp: UInt32, is_idr: Bool; let avcc_base64: String }
}

@MainActor private final class NativeInlineCameraProofPresentation: ObservableObject {
    @Published var fullScreen = false
}

private struct NativeInlineCameraProofSurface: View {
    @ObservedObject var camera: StudioCameraStore
    @ObservedObject var direct: StudioLANCameraPlayer
    @ObservedObject var presentation: NativeInlineCameraProofPresentation

    var body: some View {
        ScrollView {
            StudioDeviceCameraPhase(companion: camera, direct: direct) { showsVideo in
                StudioDeviceCameraHero(showsVideo: showsVideo, camera: {
                    StudioCameraView(camera: camera, available: true, play: {},
                        onFullScreen: { presentation.fullScreen = true }, stopsOnDisappear: false,
                        onSurface: true, hero: true)
                }, summary: {
                    VStack(alignment: .leading) {
                        Text("Synthetic printer").font(.headline)
                        Text("Offline native camera rendering proof")
                    }.frame(maxWidth: .infinity, alignment: .leading)
                })
            }
            .frame(width: 760)
            .padding(24)
        }
        .environment(\.dynamicTypeSize, .large)
        .fullScreenCover(isPresented: $presentation.fullScreen) {
            StudioCameraFullScreen(camera: camera, available: true, play: {},
                                   close: { presentation.fullScreen = false }, framing: .constant(StudioCameraFraming()))
        }
    }
}

extension StudioCameraLifecycleTests {
    func testNativeInlineHeroFullScreenReturnKeepsRealPictureAndOneLease() async throws {
        #if targetEnvironment(simulator)
        let fixturePath = (ProcessInfo.processInfo.environment["STUDIO_TEST_CAMERA_HERO_H264"] ?? "")
        guard !fixturePath.isEmpty, FileManager.default.fileExists(atPath: fixturePath) else { throw XCTSkip("Use the explicit offline SSD fixture") }
        let raw = try Data(contentsOf: URL(fileURLWithPath: fixturePath))
        XCTAssertEqual(SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined(),
                       "84d2caff1260d55a35efde7cd459ccc70fee77cd0f9a3c7c49cda35686ad8d8c")
        let fixture = try JSONDecoder().decode(NativeRendererProofFixture.self, from: raw)
        XCTAssertEqual(fixture.width, 1680); XCTAssertEqual(fixture.height, 1080)
        XCTAssertEqual(fixture.fps, 30); XCTAssertEqual(fixture.frames.count, 30)
        let sps = try XCTUnwrap(Data(base64Encoded: fixture.sps_base64))
        let pps = try XCTUnwrap(Data(base64Encoded: fixture.pps_base64))
        let format = StudioH264Configuration(id: StudioH264CameraDecoder.formatID(sps: sps, pps: pps),
                                            sps: sps, pps: pps, width: 1680, height: 1080)
        let clock = CameraLifecycleClock(), api = CameraLifecycleAPI(), gate = CameraLifecycleGate<Void>()
        clock.value = ProcessInfo.processInfo.systemUptime; api.h264Clock = clock
        api.h264RecordDelay = .nanoseconds(33_333_333)
        api.h264BeforeRecords = { try await gate.wait() }
        // Production renderer/readiness/acceptance are used without overrides.
        let player = StudioH264CameraPlayer(), camera = StudioCameraStore(nativePlayer: player)
        let presentation = NativeInlineCameraProofPresentation()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive }))
        let previousKey = scene.windows.first(where: { $0.isKeyWindow })
        let window = UIWindow(windowScene: scene)
        window.frame = scene.effectiveGeometry.coordinateSpace.bounds; window.windowLevel = .normal + 1
        window.overrideUserInterfaceStyle = .dark
        let controller = UIHostingController(rootView: NativeInlineCameraProofSurface(camera: camera,
            direct: StudioLANCameraPlayer(), presentation: presentation))
        window.rootViewController = controller; window.makeKeyAndVisible(); controller.view.layoutIfNeeded()
        let clockTask = Task {
            while !Task.isCancelled {
                clock.value = ProcessInfo.processInfo.systemUptime
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
            }
        }
        var cameraClosed = false, presentationRestored = false
        func restorePresentation() {
            guard !presentationRestored else { return }
            presentationRestored = true; presentation.fullScreen = false
            player.layer.removeFromSuperlayer(); window.isHidden = true
            window.rootViewController = nil; previousKey?.makeKeyAndVisible()
        }
        defer {
            gate.finish(.failure(CancellationError())); clockTask.cancel()
            if !cameraClosed { camera.stop() }
            restorePresentation()
        }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession,
                     printerID: printerID, nativeVideo: true)
        try await waitUntil("The actual inline SwiftUI card attaches a nonzero layer while connecting") {
            guard let host = player.layer.superlayer?.delegate as? StudioSampleLayerView.Host else { return false }
            return camera.phase == .connecting && host.window === window && !host.fullScreen &&
                host.bounds.width > 0 && host.bounds.height > 0 && player.layer.frame.width > 0 && player.layer.frame.height > 0
        }
        try await waitUntil("One native viewer is admitted and its stream is waiting for fixture frames") {
            api.h264Starts.count == 1 && api.h264Reads.count == 1 && gate.isWaiting
        }
        XCTAssertFalse(presentation.fullScreen); XCTAssertEqual(api.h264Starts.count, 1)
        let base = ProcessInfo.processInfo.systemUptime
        api.h264Records = [.configuration(format)]
        // Repeat the synthetic second with increasing timestamps so UIKit
        // transitions and screenshot capture cannot exhaust frame freshness.
        for cycle in 0..<4 {
            for (index, frame) in fixture.frames.enumerated() {
                let avcc = try XCTUnwrap(Data(base64Encoded: frame.avcc_base64))
                var offset = 0, nals: [Data] = []
                while offset < avcc.count {
                    guard offset + 4 <= avcc.count else { throw StudioCameraError.invalidFrame }
                    let count = avcc[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }; offset += 4
                    guard count > 0, count <= avcc.count - offset, nals.count < 256 else { throw StudioCameraError.invalidFrame }
                    nals.append(avcc.subdata(in: offset..<(offset + count))); offset += count
                }
                let ordinal = cycle * 30 + index
                api.h264Records.append(.picture(.init(formatID: format.id, timestamp: UInt32(ordinal * 3000),
                    isIDR: frame.is_idr, nals: nals, receivedMonotonic: base + Double(ordinal) / 30)))
            }
        }
        gate.finish(.success(()))
        try await waitUntil("Real H264 renders INLINE before any fullscreen presentation") {
            camera.phase == .live && player.layer.isReadyForDisplay && player.layer.sampleBufferRenderer.status == .rendering
        }
        let viewer = try XCTUnwrap(api.h264Opened.first)
        let inlineHost = try XCTUnwrap(player.layer.superlayer?.delegate as? StudioSampleLayerView.Host)
        XCTAssertTrue(inlineHost.window === window); XCTAssertFalse(inlineHost.fullScreen)
        XCTAssertGreaterThan(player.layer.frame.width, 0); XCTAssertGreaterThan(player.layer.frame.height, 0)
        presentation.fullScreen = true
        try await waitUntil("Actual SwiftUI fullscreen cover owns the existing video layer") {
            guard let host = player.layer.superlayer?.delegate as? StudioSampleLayerView.Host else { return false }
            return host.fullScreen && host.window != nil && player.layer.frame.width > 0 && player.layer.frame.height > 0
        }
        XCTAssertEqual(camera.phase, .live); XCTAssertEqual(api.h264Starts.count, 1)
        XCTAssertTrue(api.h264Releases.isEmpty)
        presentation.fullScreen = false
        try await waitUntil("Dismissal restores a real visible inline host without another viewer") {
            guard let host = player.layer.superlayer?.delegate as? StudioSampleLayerView.Host else { return false }
            return !host.fullScreen && host.window === window && host.bounds.width > 0 && host.bounds.height > 0 &&
                player.layer.frame.width > 0 && player.layer.frame.height > 0 && camera.phase == .live &&
                player.layer.isReadyForDisplay && player.layer.sampleBufferRenderer.status == .rendering
        }
        XCTAssertTrue(camera.videoLayer === player.layer)
        XCTAssertEqual(api.h264Reads, [viewer.session_id]); XCTAssertEqual(api.h264Starts.count, 1)
        XCTAssertTrue(api.h264Releases.isEmpty)
        let marker = "native-h264-real-inline-return-1680x1080-30fps"
        try (marker + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                  atomically: true, encoding: .utf8)
        let attachment = XCTAttachment(string: "actual_inline=true\nfullscreen_roundtrip=true\nready_for_display=true\nrenderer_status=rendering\nviewer_count=1\n")
        attachment.name = marker; attachment.lifetime = .keepAlways; add(attachment)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(camera.phase, .live); XCTAssertTrue(player.layer.isReadyForDisplay)
        XCTAssertEqual(player.layer.sampleBufferRenderer.status, .rendering)
        await camera.stopAndWait(); cameraClosed = true
        clockTask.cancel(); await clockTask.value
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            CATransaction.begin(); CATransaction.setCompletionBlock { continuation.resume() }
            restorePresentation(); CATransaction.commit()
        }
        XCTAssertEqual(api.h264Releases.map(\.id), [viewer.session_id])
        XCTAssertEqual(api.h264Releases.map(\.cancelled), [false])
        XCTAssertEqual(api.h264Starts.count, 1); XCTAssertEqual(api.nonCameraCalls, 0)
        XCTAssertTrue(api.starts.isEmpty); XCTAssertTrue(api.frameReads.isEmpty)
        #else
        throw XCTSkip("Actual SwiftUI camera roundtrip proof runs only in the isolated simulator")
        #endif
    }
}

extension StudioCameraLifecycleTests {
    func testNativeRendererActuallyDisplaysSynthetic1680By1080H264At30FPS() async throws {
        #if targetEnvironment(simulator)
        let fixturePath = (ProcessInfo.processInfo.environment["STUDIO_TEST_CAMERA_1680_H264"] ?? "")
        let fixtureURL = URL(fileURLWithPath: fixturePath)
        guard !fixturePath.isEmpty, FileManager.default.fileExists(atPath: fixturePath) else { throw XCTSkip("Run with the explicit offline SSD renderer fixture") }
        let raw = try Data(contentsOf: fixtureURL)
        XCTAssertLessThanOrEqual(raw.count, 1_048_576)
        let fixtureSHA = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(fixtureSHA, "84d2caff1260d55a35efde7cd459ccc70fee77cd0f9a3c7c49cda35686ad8d8c")
        let fixture = try JSONDecoder().decode(NativeRendererProofFixture.self, from: raw)
        XCTAssertEqual(fixture.schema_version, 1); XCTAssertEqual(fixture.kind, "synthetic_colour_bars_h264")
        XCTAssertEqual(fixture.width, 1680); XCTAssertEqual(fixture.height, 1080)
        XCTAssertEqual(fixture.fps, 30); XCTAssertEqual(fixture.frames.count, 30)
        let sps = try XCTUnwrap(Data(base64Encoded: fixture.sps_base64))
        let pps = try XCTUnwrap(Data(base64Encoded: fixture.pps_base64))
        let description = try XCTUnwrap(StudioH264SampleMaker.makeFormat(sps: sps, pps: pps))
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        XCTAssertEqual(dimensions.width, 1680); XCTAssertEqual(dimensions.height, 1080)
        let format = StudioH264Configuration(id: StudioH264CameraDecoder.formatID(sps: sps, pps: pps),
            sps: sps, pps: pps, width: 1680, height: 1080)
        let api = CameraLifecycleAPI(), clock = CameraLifecycleClock()
        let base = ProcessInfo.processInfo.systemUptime
        clock.value = base; api.h264Clock = clock; api.h264RecordDelay = .nanoseconds(33_333_333)
        api.h264Records = [.configuration(format)]
        for (index, frame) in fixture.frames.enumerated() {
            XCTAssertEqual(frame.rtp_timestamp, UInt32(index * 3000))
            if index == 0 { XCTAssertTrue(frame.is_idr) }
            let avcc = try XCTUnwrap(Data(base64Encoded: frame.avcc_base64))
            var offset = 0, nals: [Data] = []
            while offset < avcc.count {
                guard offset + 4 <= avcc.count else { throw StudioCameraError.invalidFrame }
                let count = avcc[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }; offset += 4
                guard count > 0, count <= avcc.count - offset, nals.count < 256 else { throw StudioCameraError.invalidFrame }
                nals.append(avcc.subdata(in: offset..<(offset + count))); offset += count
            }
            api.h264Records.append(.picture(.init(formatID: format.id, timestamp: frame.rtp_timestamp,
                isIDR: frame.is_idr, nals: nals, receivedMonotonic: base + Double(index) / 30)))
        }
        // No enqueue/ready/accepting/failed injection: this is the real renderer.
        let player = StudioH264CameraPlayer(), camera = StudioCameraStore(nativePlayer: player)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive }))
        let previousKey = scene.windows.first(where: { $0.isKeyWindow })
        let window = UIWindow(windowScene: scene), controller = UIViewController()
        window.frame = scene.effectiveGeometry.coordinateSpace.bounds; window.windowLevel = .normal + 1
        controller.view.backgroundColor = .black; window.rootViewController = controller
        window.makeKeyAndVisible(); controller.view.layoutIfNeeded()
        player.layer.frame = controller.view.bounds.insetBy(dx: 24, dy: 56)
        controller.view.layer.addSublayer(player.layer)
        let label = UILabel(frame: CGRect(x: 24, y: 8, width: 900, height: 40))
        label.text = "Synthetic H264 | 1680 × 1080 | 30 fps | native renderer"
        label.textColor = .white; controller.view.addSubview(label)
        let clockTask = Task {
            while !Task.isCancelled {
                clock.value = ProcessInfo.processInfo.systemUptime
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
            }
        }
        var cameraClosed = false, presentationRestored = false
        func restorePresentation() {
            guard !presentationRestored else { return }
            presentationRestored = true
            player.layer.removeFromSuperlayer()
            window.isHidden = true; window.rootViewController = nil; previousKey?.makeKeyAndVisible()
        }
        defer {
            clockTask.cancel()
            if !cameraClosed { camera.stop() }
            restorePresentation()
        }
        camera.start(api: api, controllerID: controllerID, controllerSession: controllerSession,
                     printerID: printerID, nativeVideo: true)
        try await waitUntil("Actual native sample-buffer renderer displayed a decoded picture") {
            camera.phase == .live && player.layer.isReadyForDisplay && player.layer.sampleBufferRenderer.status == .rendering
        }
        XCTAssertTrue(player.layer.superlayer === controller.view.layer)
        XCTAssertFalse(window.isHidden); XCTAssertTrue(window.isKeyWindow)
        let viewer = try XCTUnwrap(api.h264Opened.first)
        let marker = "native-h264-real-renderer-1680x1080-30fps"
        try (marker + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"),
                                  atomically: true, encoding: .utf8)
        let attachment = XCTAttachment(string: "fixture_sha256=\(fixtureSHA)\nready_for_display=true\nrenderer_status=rendering\nsource=synthetic_colour_bars\n")
        attachment.name = marker; attachment.lifetime = .keepAlways; add(attachment)
        // External simulator capture watches qa-marker.txt; never fake a layer screenshot.
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(camera.phase, .live)
        XCTAssertTrue(player.layer.isReadyForDisplay)
        XCTAssertEqual(player.layer.sampleBufferRenderer.status, .rendering)
        await camera.stopAndWait()
        cameraClosed = true
        clockTask.cancel(); await clockTask.value
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            CATransaction.begin()
            CATransaction.setCompletionBlock { continuation.resume() }
            restorePresentation()
            CATransaction.commit()
        }
        XCTAssertEqual(api.h264Starts.count, 1); XCTAssertEqual(api.h264Reads, [viewer.session_id])
        XCTAssertEqual(api.h264Releases.map(\.id), [viewer.session_id])
        XCTAssertEqual(api.h264Releases.map(\.cancelled), [false])
        XCTAssertTrue(api.starts.isEmpty); XCTAssertTrue(api.frameReads.isEmpty)
        XCTAssertEqual(api.nonCameraCalls, 0); XCTAssertEqual(camera.phase, .stopped)
        #else
        throw XCTSkip("Synthetic native-renderer proof runs in the isolated simulator only")
        #endif
    }
}
