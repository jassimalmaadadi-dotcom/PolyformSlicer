import XCTest
import UIKit

/// Entirely offline Phase 3 journeys. The only camera bytes and storage
/// listings come from the explicitly selected simulator protocol fakes.
@MainActor final class StudioUIRefreshPhase3DeviceUITests: XCTestCase {
    private var app: XCUIApplication!
    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func wait(_ predicate: String, _ value: XCUIElement, timeout: TimeInterval = 20,
                      file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: value)], timeout: timeout),
                       .completed, "\(value.identifier): \(predicate)", file: file, line: line)
    }
    private func fields() -> [String: Any] {
        guard let value = element("controller.presentationFixture").value as? String,
              let data = value.data(using: .utf8), let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return result
    }
    private func waitField(_ name: String, _ expected: Int, timeout: TimeInterval = 20) {
        let predicate = NSPredicate { _, _ in (self.fields()[name] as? Int) == expected }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: timeout), .completed,
                       "Expected \(name)=\(expected); \(fields())")
    }
    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + "-tree"; tree.lifetime = .keepAlways; add(tree)
        if ProcessInfo.processInfo.environment["STUDIO_QA_TOUR"] == "1" {
            try? (name + "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("qa-marker.txt"), atomically: true, encoding: .utf8)
            sleep(3)
        }
    }
    private func reveal(_ value: XCUIElement) {
        let workspace = app.scrollViews["device.workspace"]
        let scroll = workspace.exists ? workspace : app.scrollViews.firstMatch
        for _ in 0..<8 where !value.isHittable { scroll.swipeUp(velocity: .slow) }
        for _ in 0..<8 where !value.isHittable { scroll.swipeDown(velocity: .slow) }
        if !value.isHittable { capture("phase3-unhittable-" + value.identifier) }
        XCTAssertTrue(value.isHittable, value.identifier)
    }
    private func tap(_ id: String) {
        let value = element(id); wait("exists == true AND enabled == true", value); reveal(value); value.tap()
    }
    private func launch(device: String, controller: String? = "phase3-camera-offline", light: Bool = true, large: Bool = false,
                        layout: String = StudioDeviceLayoutChoice.value) throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator-only synthetic camera and storage fixtures")
        #else
        continueAfterFailure = false
        app?.terminate()
        app = XCUIApplication()
        app.launchEnvironment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString,
            "STUDIO_CONTROLLER_TEST_CONFIGURATION": "0", "STUDIO_CONTROLLER_PACKAGE_TEST_METADATA": "0",
            "STUDIO_UI_TEST_KEYBOARD": "disconnected", "STUDIO_UI_TEST_APPEARANCE": light ? "Light" : "Dark",
            "STUDIO_UI_TEST_DEVICE_FIXTURE": device]
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = layout
        if let controller { app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = controller }
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let launched = app!; addTeardownBlock { @MainActor in launched.terminate() }
        wait("exists == true AND enabled == true", app.buttons["workspace.device"], timeout: 120)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.buttons["workspace.device"].tap()
        if controller != nil {
            if controller != "phone-away-camera-h264" { tap("device.connection.open") }
            let connected = NSPredicate { _, _ in self.fields()["store_connected"] as? Bool == true }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: connected, object: nil)], timeout: 20), .completed)
        }
        wait("exists == true", element("device.camera.hero"))
        #endif
    }
    private func assertNoPhysicalWork(file: StaticString = #filePath, line: UInt = #line) {
        let receipt = fields()
        XCTAssertEqual(receipt["network_client_created"] as? Bool, false, file: file, line: line)
        for key in ["physical_submits", "authorization_checks", "metadata_uploads", "preparation_submits", "storage_mutation_requests", "camera_invalid_requests"] {
            XCTAssertEqual(receipt[key] as? Int, 0, key, file: file, line: line)
        }
    }
    private func assertHero(large: Bool) {
        let hero = element("device.camera.hero")
        reveal(hero)
        XCTAssertGreaterThan(hero.frame.width, 200)
        XCTAssertGreaterThan(hero.frame.height, 160)
        XCTAssertGreaterThanOrEqual(hero.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(hero.frame.maxX, app.frame.maxX + 1)
        XCTAssertFalse(element("device.job.skipObjects").exists)
        if !large {
            let controls = element("controls.card")
            XCTAssertTrue(controls.exists)
            XCTAssertGreaterThan(controls.frame.minX, hero.frame.minX, "The controls stay in the right column")
            XCTAssertLessThanOrEqual(hero.frame.maxX, controls.frame.minX)
            let viewport = element("device.workspace").frame.intersection(app.frame)
            for id in ["device.filaments.load", "device.filaments.unload", "device.ams.dry.0"] {
                let action = element(id)
                XCTAssertTrue(action.exists, id)
                XCTAssertGreaterThanOrEqual(action.frame.height, 44, id)
                XCTAssertGreaterThanOrEqual(action.frame.width, 44, id)
                XCTAssertGreaterThanOrEqual(action.frame.minY, viewport.minY, id)
                XCTAssertLessThanOrEqual(action.frame.maxY, viewport.maxY - 16,
                                         "Main filament actions fit with a bottom margin without scrolling: " + id)
            }
            XCTAssertLessThanOrEqual(element("device.filaments").frame.maxY, viewport.maxY - 32,
                                     "The entire filament card content fits without scrolling")
            XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "No print thumbnail reported")).firstMatch.exists,
                           "An unbound thumbnail must not reserve an empty box")
            if element("device.job.details").exists {
                XCTAssertLessThan(element("device.job.details").frame.height, 120,
                                  "Sparse reported job details stay compact")
            }
        }
    }
    private func inspectStates(light: Bool, large: Bool = false) throws {
        let suffix = large ? "largest" : light ? "light" : "dark"
        for state in ["printing", "idle", "no-camera"] {
            try launch(device: state == "idle" ? "phase3-idle" : "phase3-printing",
                       controller: state == "no-camera" ? nil : "phase3-camera-offline", light: light, large: large)
            assertHero(large: large)
            if state == "no-camera" {
                XCTAssertEqual(app.buttons.matching(identifier: "device.camera.setup").count, 1)
                reveal(element("device.camera.setup"))
                XCTAssertFalse(element("device.camera.live").exists)
            } else {
                tap("device.camera.play")
                wait("exists == true", element("device.camera.live"))
                XCTAssertTrue(element("device.camera.image").exists)
                XCTAssertTrue(element("device.connection.status").label.contains("Connected"))
                assertNoPhysicalWork()
            }
            if state == "printing" {
                XCTAssertEqual(app.buttons.matching(identifier: "device.job.pause").count, 1)
                XCTAssertEqual(app.buttons.matching(identifier: "device.job.stop").count, 1)
                reveal(element("device.job.pause")); XCTAssertTrue(element("device.job.pause").isHittable)
                XCTAssertTrue(element("device.job.remaining").exists)
            } else if state == "idle" {
                XCTAssertFalse(element("device.job.progress").exists)
                XCTAssertFalse(element("device.job.remaining").exists)
                XCTAssertFalse(element("device.job.pause").exists)
                XCTAssertFalse(element("device.job.stop").exists)
            }
            capture("phase3-device-" + state + "-" + suffix)
            if state == "printing" {
                reveal(element("device.filaments.slot.A1")); capture("phase3-filaments-" + suffix)
                XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", "Synthetic bracket")).count, 1,
                               "The current job name belongs in the camera summary once")
                if element("device.job.details").exists {
                    reveal(element("device.job.details")); capture("phase3-job-details-" + suffix)
                }
            }
        }
    }

    func testDevicePrintingIdleAndNoCameraInLight() throws { try inspectStates(light: true) }
    func testDevicePrintingIdleAndNoCameraInDark() throws { try inspectStates(light: false) }
    func testDevicePrintingIdleAndNoCameraAtLargestText() throws { try inspectStates(light: true, large: true) }

    func testPausedAndFinishedDoNotInventPrintingOrCountdowns() throws {
        try launch(device: "phase3-paused")
        tap("device.camera.play")
        wait("exists == true", element("device.camera.live"))
        XCTAssertEqual(app.buttons.matching(identifier: "device.job.resume").count, 1)
        XCTAssertFalse(element("device.job.pause").exists)
        XCTAssertTrue(element("device.job.state").label.contains("Paused"))
        XCTAssertFalse(element("device.filaments.inUse").exists, "Loaded is not the same as printing")
        capture("phase3-device-paused")
        try launch(device: "phase3-finished")
        tap("device.camera.play")
        wait("exists == true", element("device.camera.live"))
        XCTAssertFalse(element("device.job.progress").exists)
        XCTAssertFalse(element("device.job.remaining").exists)
        XCTAssertFalse(element("device.job.pause").exists)
        XCTAssertFalse(element("device.job.stop").exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Synthetic bracket")).count > 0)
        capture("phase3-device-finished")
        assertNoPhysicalWork()
    }

    func testAnsweringCompanionWithoutAPrinterReport() throws {
        try launch(device: "phase3-storage-endpoint", controller: "phase3-companion-only")
        XCTAssertEqual(element("device.connection.status").label, "Not connected")
        XCTAssertEqual(element("device.connection.route").label, "Companion reachable")
        app.buttons["app.settings.open"].tap()
        app.buttons["app.settings.connection"].tap()
        tap("printers.connection")
        wait("exists == true", element("connection.headline"))
        XCTAssertEqual(element("connection.headline").label, "Not connected")
        XCTAssertEqual(element("connection.route").label, "Companion is reachable. Waiting for a printer report.")
    }

    func testPrinterConnectionHeaderNamesTheReportingRoute() throws {
        for (fixture, route) in [("phase3-idle", "Direct to printer"), ("phase3-remote-printing", "Printer via Companion")] {
            try launch(device: fixture, controller: nil)
            wait("exists == true AND label == 'Connected'", element("device.connection.status"))
            XCTAssertEqual(element("device.connection.route").label, route)
        }
    }

    func testRemoteRouteAndUnknownSpeed() throws {
        try launch(device: "phase3-remote-printing")
        tap("device.camera.play")
        wait("exists == true", element("device.camera.live"))
        XCTAssertTrue(element("device.connection.status").label.contains("Connected"))
        capture("phase3-device-remote-route")
        tap("controls.tab.fans")
        let speeds = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'controls.speed.'"))
        XCTAssertEqual(speeds.count, 4)
        for index in 0..<speeds.count { XCTAssertFalse(speeds.element(boundBy: index).isSelected, "Unreported speed has no selection") }
        capture("phase3-device-unknown-speed")
        assertNoPhysicalWork()
    }

    func testControllerOnlyStorageListsWithoutPrinterTelemetry() throws {
        try launch(device: "phase3-storage-endpoint", controller: "phase3-storage-offline")
        XCTAssertTrue(element("device.connection.status").label.contains("Connected"))
        wait("exists == true AND label == 'Idle'", element("device.job.state"))
        XCTAssertFalse(element("device.job.waiting").exists, "A fresh Mac idle report is already printer status")
        XCTAssertFalse(element("device.job.progress").exists)
        XCTAssertFalse(element("device.job.pause").exists, "A state summary does not grant job control")
        XCTAssertFalse(element("device.job.resume").exists)
        XCTAssertFalse(element("device.job.stop").exists)
        capture("phase3-mac-only-idle")
        tap("device.tab.storage")
        wait("exists == true", element("storage.item.Synthetic bracket.gcode.3mf"))
        XCTAssertFalse(element("storage.unavailable").exists)
        XCTAssertGreaterThanOrEqual(fields()["storage_list_requests"] as? Int ?? 0, 1)
        capture("phase3-storage-mac-only")
        assertNoPhysicalWork()
    }

    func testControllerOnlyStorageUnsupportedAndMismatchedStayUnavailable() throws {
        for mode in ["phase3-storage-unavailable", "phase3-storage-mismatch"] {
            try launch(device: "phase3-storage-endpoint", controller: mode)
            tap("device.tab.storage")
            let explanation = element("storage.unavailable")
            wait("exists == true", explanation)
            XCTAssertFalse(explanation.label.isEmpty)
            let text = explanation.label.lowercased()
            if mode == "phase3-storage-mismatch" {
                XCTAssertTrue(["match", "differ", "select"].contains(where: { text.contains($0) }), "Explain the printer identity mismatch: " + text)
            } else {
                XCTAssertTrue(text.contains("mac") || text.contains("companion"), "Explain the missing Mac storage capability: " + text)
            }
            XCTAssertFalse(element("storage.item.Synthetic bracket.gcode.3mf").exists)
            XCTAssertEqual(fields()["storage_list_requests"] as? Int, 0)
            XCTAssertEqual(fields()["storage_identity_rejections"] as? Int, 0, "Invalid access is blocked before the API")
            capture("phase3-" + mode)
            assertNoPhysicalWork()
        }
    }

    func testCameraOwnerStopSurvivesTabsAndLeavingWorkspaceReleasesLease() throws {
        try launch(device: "phase3-printing")
        waitField("camera_starts", 0)
        let noAutomaticPlay = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (self.fields()["camera_starts"] as? Int ?? 0) > 0
        }, object: nil)
        noAutomaticPlay.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [noAutomaticPlay], timeout: 2), .completed)
        XCTAssertFalse(element("device.camera.live").exists)
        tap("device.camera.play")
        wait("exists == true", element("device.camera.live")); waitField("camera_starts", 1)
        tap("device.camera.play") // Existing camera toggle: stop the synthetic lease.
        wait("exists == false", element("device.camera.live")); waitField("camera_active_leases", 0)
        waitField("camera_releases", 1)
        capture("phase3-camera-owner-stopped")
        tap("device.tab.storage"); wait("exists == true", element("storage.page"))
        tap("device.tab.status"); wait("exists == true", element("device.camera.hero"))
        // A settled tab return must not restart the stream after an owner stop.
        let noRestart = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in (self.fields()["camera_starts"] as? Int ?? 0) > 1 }, object: nil)
        noRestart.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [noRestart], timeout: 2), .completed)
        XCTAssertFalse(element("device.camera.live").exists)
        tap("device.camera.play")
        wait("exists == true", element("device.camera.live")); waitField("camera_starts", 2)
        app.buttons["workspace.prepare"].tap()
        waitField("camera_active_leases", 0); waitField("camera_releases", 2)
        assertNoPhysicalWork()
        capture("phase3-camera-workspace-release")
    }

    func testCameraSetupReusesConnectionsWithoutStartingAViewer() throws {
        for (light, large) in [(true, false), (false, false), (true, true)] {
            try launch(device: "phase3-printing", controller: "phase3-storage-offline", light: light, large: large)
            waitField("camera_starts", 0)
            tap("device.camera.setup")
            wait("exists == true", element("camera.setup.sheet"))
            XCTAssertTrue(element("camera.setup.readiness").exists)
            let primary = element("camera.setup.primary")
            XCTAssertTrue(primary.exists)
            XCTAssertGreaterThanOrEqual(primary.frame.height, 44)
            XCTAssertGreaterThanOrEqual(primary.frame.width, element("camera.setup.sheet").frame.width - 64,
                                        "The primary camera action fills the sheet footer")
            XCTAssertEqual(app.textFields.count, 0, "Camera setup reuses the saved printer and pairing flow")
            XCTAssertEqual(app.secureTextFields.count, 0)
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "/streaming/live/")).firstMatch.exists)
            XCTAssertFalse(element("camera.check.start").exists, "Opening guidance must not open or run an access check")
            capture("camera-setup-" + (large ? "largest" : light ? "light" : "dark"))
            if large {
                // The pinned action must leave all prerequisite text reachable
                // above it, even when the form needs to scroll.
                element("camera.setup.sheet").swipeUp(velocity: .slow)
                let prerequisites = element("camera.setup.beforeViewing")
                XCTAssertTrue(prerequisites.exists)
                XCTAssertLessThanOrEqual(prerequisites.frame.maxY, primary.frame.minY - 8)
                capture("camera-setup-largest-scrolled")
            }
            tap("camera.setup.done")
            wait("exists == false", element("camera.setup.sheet"))
            waitField("camera_starts", 0); waitField("camera_active_leases", 0)
            assertNoPhysicalWork()
        }
    }

    func testCameraSetupUsesTheConnectionPage() throws {
        try launch(device: "phase3-printing", controller: "phase3-storage-offline")
        tap("device.camera.setup")
        wait("exists == true", element("camera.setup.sheet"))
        tap("camera.setup.primary")
        wait("exists == true", element("connection.page.done"))
        XCTAssertTrue(app.navigationBars["Connection"].exists)
        XCTAssertFalse(element("camera.check.start").exists)
        tap("connection.page.done")
        wait("exists == true", element("camera.setup.sheet"))
        tap("camera.setup.done")
        wait("exists == false", element("camera.setup.sheet"))
        waitField("camera_starts", 0); waitField("camera_active_leases", 0)
        assertNoPhysicalWork()
    }

    /// A decoder heartbeat or a Live badge cannot prove the display layer is visible.
    /// Sample only the middle of the rendered picture, away from the status and controls.
    private func assertCameraPixels(_ picture: XCUIElement, _ step: String,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let colored = NSPredicate { _, _ in
            guard picture.exists, picture.frame.width > 160, picture.frame.height > 90,
                  let image = picture.screenshot().image.cgImage,
                  let context = CGContext(data: nil, width: 12, height: 12, bitsPerComponent: 8,
                                          bytesPerRow: 48, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 12, height: 12))
            guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
            var vivid = 0
            for row in 4...7 {
                for column in 4...7 {
                    let offset = (row * 12 + column) * 4
                    let r = Int(pixels[offset]), g = Int(pixels[offset + 1]), b = Int(pixels[offset + 2])
                    if max(r, g, b) > 100 && max(r, g, b) - min(r, g, b) > 60 { vivid += 1 }
                }
            }
            return vivid >= 4
        }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: colored, object: nil)], timeout: 8)
        capture("ipad-h264-" + step)
        XCTAssertEqual(result, .completed, "Expected visible H.264 color blocks at " + step, file: file, line: line)
        let receipt = fields()
        XCTAssertEqual(receipt["camera_starts"] as? Int, 1, step, file: file, line: line)
        XCTAssertEqual(receipt["camera_active_leases"] as? Int, 1, step, file: file, line: line)
        XCTAssertEqual(receipt["camera_releases"] as? Int, 0, step, file: file, line: line)
    }

    func testCompanionH264PixelsSurviveBoardRefreshAndFullscreen() throws {
        try checkCompanionH264(layout: "2", name: "board")
    }

    func testAwayCompanionH264PixelsSurviveBoardFullscreen() throws {
        try checkCompanionH264(layout: "2", name: "board-away", away: true)
    }

    func testCompanionH264PixelsSurviveStageAndClassicFullscreen() throws {
        try checkCompanionH264(layout: "1", name: "stage")
        try checkCompanionH264(layout: "0", name: "classic")
    }

    private func checkCompanionH264(layout: String, name: String, away: Bool = false) throws {
        let controller = away ? "phone-away-camera-h264" : "phase3-camera-h264"
        try launch(device: "phase3-remote-idle", controller: controller, layout: layout)
        let board = layout == "2", checkRefresh = board && !away
        if board {
            wait("exists == true", element("device.board"))
            wait("exists == true AND label == 'Ready'", element("device.job.state"))
        } else {
            wait("exists == true", element(layout == "1" ? "device.stage.tab.print" : "device.tab.status"))
        }
        wait("exists == true AND label == 'Printer via Companion'", element("device.connection.route"))
        waitField("camera_starts", 0)
        tap(away ? "device.camera.watchLive" : "device.camera.play")
        let live = element("device.camera.live"), inline = element("device.camera.image")
        let full = element("device.camera.fullScreen.image")
        wait("exists == true", live)
        assertCameraPixels(inline, name + "-inline")
        if checkRefresh {
            let receipt = fields()
            let reads = try XCTUnwrap(receipt["status_reads"] as? Int)
            let frames = try XCTUnwrap(receipt["camera_frames"] as? Int)
            let refresh = NSPredicate { _, _ in
                let next = self.fields()
                return (next["status_reads"] as? Int ?? 0) > reads && (next["camera_frames"] as? Int ?? 0) > frames
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: refresh, object: nil)], timeout: 20), .completed)
            assertCameraPixels(inline, name + "-refreshed")
        }
        defer { XCUIDevice.shared.orientation = .landscapeLeft }
        for cycle in 1...(checkRefresh ? 2 : 1) {
            tap("device.camera.fullScreen")
            wait("exists == true", full)
            assertCameraPixels(full, name + "-full-\(cycle)")
            if checkRefresh && cycle == 1 {
                tap("device.camera.fullScreen.zoom")
                wait("exists == true", element("device.camera.fullScreen.scale"))
                XCUIDevice.shared.orientation = .landscapeRight
                assertCameraPixels(full, name + "-rotated-zoom")
                tap("device.camera.fullScreen.fit")
            }
            tap("device.camera.fullScreen.done")
            wait("exists == false", full)
            wait("exists == true", live)
            assertCameraPixels(inline, name + "-return-\(cycle)")
        }
        if away {
            tap("device.camera.play") // Stop the live feed. Only an explicit Watch may reopen it.
            wait("exists == true", element("device.camera.watchLive"))
            XCTAssertFalse(live.exists)
            XCTAssertFalse(inline.exists)
            waitField("camera_active_leases", 0)
        }
        app.buttons["workspace.prepare"].tap()
        waitField("camera_active_leases", 0)
        waitField("camera_releases", 1)
        XCTAssertEqual(fields()["camera_starts"] as? Int, 1)
        assertNoPhysicalWork()
    }

    func testCameraFullscreenReturnsToDeviceAndReleasesEveryLeaseOnExit() throws {
        try launch(device: "phase3-printing")
        waitField("camera_starts", 0)
        XCTAssertFalse(element("device.camera.live").exists)
        tap("device.camera.play")
        wait("exists == true", element("device.camera.live"))
        wait("exists == true AND value == 'Live camera'", element("device.camera.summary"))
        tap("device.camera.fullScreen")
        wait("exists == true", element("device.camera.fullScreen.image"))
        let fullscreenStatusReads = try XCTUnwrap(fields()["status_reads"] as? Int)
        let refreshed = NSPredicate { _, _ in
            (self.fields()["status_reads"] as? Int ?? 0) > fullscreenStatusReads
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: refreshed, object: nil)], timeout: 20), .completed,
                       "The fullscreen lease must survive an observed synthetic controller refresh")
        XCTAssertTrue(element("device.camera.fullScreen.image").exists)
        waitField("camera_active_leases", 1); waitField("camera_starts", 1)
        capture("phase3-camera-fullscreen")
        tap("device.camera.fullScreen.done")
        wait("exists == true", element("device.camera.live"))
        wait("exists == true AND value == 'Live camera'", element("device.camera.summary"))
        waitField("camera_active_leases", 1)
        let starts = try XCTUnwrap(fields()["camera_starts"] as? Int)
        XCTAssertEqual(starts, 1, "Full screen must reuse the same lease without an automatic restart")
        app.buttons["workspace.prepare"].tap()
        waitField("camera_active_leases", 0)
        waitField("camera_releases", starts)
        assertNoPhysicalWork()
    }

    func testStalledCameraLosesLiveBadgeAndReleasesWithoutRestart() throws {
        try launch(device: "phase3-printing", controller: "phase3-camera-stalled")
        waitField("camera_starts", 0)
        tap("device.camera.play")
        wait("exists == true", element("device.camera.live"), timeout: 10)
        capture("phase3-camera-first-frame")
        wait("exists == false", element("device.camera.live"), timeout: 10)
        waitField("camera_releases", 1); waitField("camera_active_leases", 0)
        XCTAssertEqual(fields()["camera_starts"] as? Int, 1)
        capture("phase3-camera-watchdog-expired")
        assertNoPhysicalWork()
    }

    private func checkActivityFooter(light: Bool, large: Bool = false) throws {
        try launch(device: "phase3-idle", controller: nil, light: light, large: large)
        let footer = element("device.printerActivity")
        wait("exists == true", footer)
        XCTAssertTrue(footer.label.contains("Idle"))
        XCTAssertFalse(footer.label.contains("Reported by printer"), "No commentary on where a value came from")
        let bar = element("device.printerBar")
        XCTAssertTrue(bar.exists)
        XCTAssertTrue(bar.frame.contains(footer.frame), "Activity stays in the printer bar")
        XCTAssertLessThanOrEqual(footer.frame.maxY, app.frame.maxY + 1)
        XCTAssertLessThan(footer.frame.height, app.frame.height * 0.4)
        let initial = footer.frame
        app.scrollViews["device.workspace"].swipeUp()
        XCTAssertEqual(footer.frame.minY, initial.minY, accuracy: 1, "Activity remains visible while the controls scroll")
        XCTAssertEqual(footer.frame.maxY, initial.maxY, accuracy: 1)
        capture("activity-" + (light ? "light" : "dark") + (large ? "-largest-text" : ""))
    }
    func testActivityFooterIsFixedInLightAndSharesControlFeedback() throws {
        try checkActivityFooter(light: true)
        tap("controls.tab.motion")
        tap("controls.jog.xPlus10") // Isolated fixture rejects every actuator command; never a real printer.
        let footer = element("device.printerActivity")
        wait("label CONTAINS 'Request needs attention'", footer)
        XCTAssertFalse(app.alerts.firstMatch.exists, "Control feedback stays in the printer bar")
        capture("activity-synthetic-request-refused")
    }
    func testActivityFooterIsFixedInDark() throws { try checkActivityFooter(light: false) }
    func testActivityFooterFitsLargestText() throws { try checkActivityFooter(light: true, large: true) }
    func testSavedPrinterWithoutReportKeepsDeviceShellAndNoAuthority() throws {
        try launch(device: "saved-no-report", controller: nil)
        wait("exists == true", element("device.printerBar"))
        wait("exists == true", element("device.tab.status"))
        wait("exists == true", element("device.tab.storage"))
        wait("exists == true", element("device.firstReport.waiting"))
        XCTAssertFalse(app.staticTexts["Connect your printer"].exists)
        XCTAssertTrue(element("controls.card").exists)
        XCTAssertFalse(app.buttons["controls.tab.motion"].isEnabled)
        XCTAssertFalse(app.buttons["controls.tab.fans"].isEnabled)
        let evidence = element("device.savedNoReport.evidence")
        wait("exists == true", evidence)
        XCTAssertEqual(evidence.value as? String, "snapshot=0;authority=0;commands=0")
        tap("device.tab.storage")
        wait("exists == true", element("device.firstReport.waiting"))
        XCTAssertEqual(evidence.value as? String, "snapshot=0;authority=0;commands=0")
        capture("saved-printer-no-report")
    }

}
