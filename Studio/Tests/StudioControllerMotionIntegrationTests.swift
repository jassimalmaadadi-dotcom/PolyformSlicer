import XCTest
import Combine
@testable import Studio

/// Entirely in-memory Store/API integration. The production Device view reads
/// this same projection; no UI fixture, live configuration or transport is used.
@MainActor final class StudioControllerMotionIntegrationTests: XCTestCase {
    private typealias M = StudioDeviceControlModels

    func testBambuLinkStatusDecodesOptionallyAndNeverBreaksStatus() throws {
        func status(_ bambu: String?) throws -> StudioControllerStatus {
            let extra = bambu.map { ",\"bambu_status\":" + $0 } ?? ""
            let json = "{\"api_version\":1,\"controller_id\":\"\(UUID().uuidString)\",\"session_id\":\"\(UUID().uuidString)\"," +
                "\"worker\":{\"connected\":true,\"heartbeat_age_seconds\":1},\"capabilities\":{}" + extra + "}"
            return try JSONDecoder().decode(StudioControllerStatus.self, from: Data(json.utf8))
        }
        XCTAssertNil(try status(nil).bambu_status)
        XCTAssertNil(try status("\"garbage\"").bambu_status, "A malformed bridge section must not break status")
        let good = try XCTUnwrap(try status("""
            {"schema_version":1,"source":"bambu_network_library","running":true,"signed_in":true,"server_connected":true,
             "plugin_version":"02.08.02.60","status_age_seconds":1.6,"summary":{"job_state":"IDLE","bed_temp":27.0},
             "last_error":null,"control_commands":false}
            """).bambu_status)
        XCTAssertEqual(good.linkDescription, "Bambu link: connected · printer report 2 s ago")
        XCTAssertEqual(good.summary?.job_state, "IDLE")
        func link(running: Bool = true, signedIn: Bool? = true, connected: Bool = true, age: Double? = nil) -> String {
            StudioControllerBambuStatus(schema_version: 1, running: running, signed_in: signedIn, server_connected: connected,
                plugin_version: nil, status_age_seconds: age, summary: nil, last_error: nil, control_commands: false).linkDescription
        }
        XCTAssertEqual(link(running: false), "Bambu link: starting on the computer")
        XCTAssertEqual(link(signedIn: false), "Bambu link: not signed in to Bambu")
        XCTAssertEqual(link(connected: false), "Bambu link: connecting to Bambu Cloud")
        XCTAssertEqual(link(), "Bambu link: connected, waiting for printer")
        XCTAssertEqual(link(age: 95), "Bambu link: connected · no printer report for 95 s")
    }
    func testFailedMovementJobsNameTheirNotSentReason() {
        func job(_ kind: StudioControllerCommand, _ state: StudioControllerJob.State, _ code: String?) -> StudioControllerJob {
            StudioControllerJob(id: UUID(), kind: kind, printer_id: "fixture", state: state, artifact_id: nil, parameters: nil,
                created_at: Date(), expires_at: Date().addingTimeInterval(60), result: nil,
                error: code.map { .object(["code": .string($0)]) })
        }
        XCTAssertTrue(job(.home, .failed, "motion_studio_home_dialog_open").outcomeTitle.contains("Auto homing confirmation open"))
        XCTAssertTrue(job(.jog, .failed, "motion_studio_window_obstructed").outcomeTitle.hasPrefix("Not sent. Another Bambu Studio window"))
        XCTAssertTrue(job(.home, .failed, "motion_context_stale").outcomeTitle.contains("status was too old"))
        for code in ["motion_worker_rejected", "motion_preparation_unavailable", "unexpected_future_code", nil] as [String?] {
            XCTAssertTrue(job(.home, .failed, code).outcomeTitle.hasSuffix("No movement input was issued."), code ?? "nil")
        }
        // Uncertain and non-motion failures keep their existing meaning.
        XCTAssertEqual(job(.home, .uncertain, "motion_outcome_unknown").outcomeTitle, "Outcome unknown — check printer")
        XCTAssertEqual(job(.preparePrint, .failed, "motion_studio_home_dialog_open").outcomeTitle, "Preparation failed")
    }
    func testMissingOrMalformedOptionalMotionDoesNotBreakExistingStatus() throws {
        let f = try Fixture()
        let invalidMotion: [Any] = [NSNull(), ["schema_version": 1], "invalid", ["unknown": true]]
        for value in invalidMotion {
            var fields = f.statusFields(); fields["motion_control"] = value
            let decoded = try StudioControllerCoding.decoder().decode(StudioControllerStatus.self, from: JSONSerialization.data(withJSONObject: fields))
            XCTAssertNil(decoded.motion_control); XCTAssertEqual(decoded.printer?.id, "synthetic-printer")
            XCTAssertTrue(decoded.capabilities["home"] == true)
        }
        var oldStatus = f.statusFields(); oldStatus.removeValue(forKey: "motion_control")
        XCTAssertNil(try StudioControllerCoding.decoder().decode(StudioControllerStatus.self,
            from: JSONSerialization.data(withJSONObject: oldStatus)).motion_control)
        var invalidPrinter = f.statusFields(); invalidPrinter["printer"] = ["id": "synthetic-printer"]
        XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerStatus.self,
            from: JSONSerialization.data(withJSONObject: invalidPrinter)))
    }
    func testAbsentBackendNeverEnablesMovementOrCreatesRequests() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: nil); await f.connect()
        XCTAssertNil(f.store.currentMotionSnapshot); XCTAssertEqual(f.store.motionControlReadiness, .unavailable)
        XCTAssertEqual(f.store.motionControlUnavailableReason, "Movement is not available from this connection.")
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertEqual(f.api.statusReads, 1)
    }
    func testConnectedMotionUsesRealCapabilitiesAndExactDirectionSubset() async throws {
        let f = try Fixture(knownModel: true); let motion = try f.motion(actions: ["xPlus1": true, "home": true])
        f.api.report = f.report(motion: motion); await f.connect()
        let snapshot = try XCTUnwrap(f.store.currentMotionSnapshot)
        XCTAssertEqual(f.store.motionControlReadiness, .ready)
        XCTAssertEqual(snapshot.qualifiedJogActions, ["xPlus1"])
        XCTAssertNil(StudioDeviceControlPresentation.motionIssue(.jog(axis: .x, millimeters: 1), snapshot: snapshot, readiness: f.store.motionControlReadiness, now: f.clock.uptime))
        XCTAssertNotNil(StudioDeviceControlPresentation.motionIssue(.jog(axis: .x, millimeters: -1), snapshot: snapshot, readiness: f.store.motionControlReadiness, now: f.clock.uptime))
        f.api.report = f.report(motion: motion, capabilities: ["home": false, "jog": false]); await f.store.refresh()
        XCTAssertEqual(f.store.motionControlReadiness, .unavailable)
        XCTAssertFalse(try XCTUnwrap(f.store.currentMotionSnapshot).jogAvailable)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testRepeatedStatusGETKeepsOriginalReceiptAndCannotRenewMotionExpiry() async throws {
        let f = try Fixture(); let motion = try f.motion(); f.api.report = f.report(motion: motion); await f.connect()
        let original = try XCTUnwrap(f.store.currentMotionSnapshot).observation.capturedUptime
        f.advance(12); f.api.report = f.report(motion: motion); await f.store.refresh()
        XCTAssertEqual(f.store.currentMotionSnapshot?.observation.capturedUptime, original)
        f.advance(4); f.api.report = f.report(motion: motion); await f.store.refresh()
        XCTAssertTrue(f.store.statusIsFresh); XCTAssertNil(f.store.currentMotionSnapshot)
        XCTAssertEqual(f.store.motionControlReadiness, .unavailable); XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testMissingMetadataClearsAvailabilityWithoutCreatingAFreshReceiptOnReturn() async throws {
        let f = try Fixture(); let motion = try f.motion(); f.api.report = f.report(motion: motion); await f.connect()
        let initial = try XCTUnwrap(f.store.currentMotionSnapshot).observation.capturedUptime
        f.advance(5); f.api.report = f.report(motion: nil); await f.store.refresh()
        XCTAssertNil(f.store.currentMotionSnapshot)
        f.advance(8); f.api.report = f.report(motion: motion); await f.store.refresh()
        XCTAssertEqual(f.store.currentMotionSnapshot?.observation.capturedUptime, initial)
        f.advance(3); f.api.report = f.report(motion: motion); await f.store.refresh()
        XCTAssertNil(f.store.currentMotionSnapshot)
    }
    func testChangedFieldsUnderReusedSnapshotRemainRejectedUntilNewObservation() async throws {
        let f = try Fixture(); let original = try f.motion(); f.api.report = f.report(motion: original); await f.connect()
        let reused = try f.motion(home: 3)
        f.api.report = f.report(motion: reused); await f.store.refresh(); XCTAssertNil(f.store.currentMotionSnapshot)
        f.api.report = f.report(motion: original); await f.store.refresh(); XCTAssertNil(f.store.currentMotionSnapshot)
        let newer = try f.motion(snapshotID: UUID(), revision: 2)
        f.api.report = f.report(motion: newer); await f.store.refresh(); XCTAssertNotNil(f.store.currentMotionSnapshot)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testRegressedNewSnapshotRevisionCannotReauthorizePreviousReceipt() async throws {
        let f = try Fixture(); let original = try f.motion(revision: 10); f.api.report = f.report(motion: original); await f.connect()
        f.api.report = f.report(motion: try f.motion(snapshotID: UUID(), revision: 9)); await f.store.refresh()
        XCTAssertNil(f.store.currentMotionSnapshot)
        f.api.report = f.report(motion: original); await f.store.refresh(); XCTAssertNil(f.store.currentMotionSnapshot)
        f.api.report = f.report(motion: try f.motion(snapshotID: UUID(), revision: 11)); await f.store.refresh()
        XCTAssertNotNil(f.store.currentMotionSnapshot)
    }
    func testMonitorMismatchMissingIdentityAndReconnectRetireCurrentSnapshot() async throws {
        let f = try Fixture(knownModel: true); let motion = try f.motion(); f.api.report = f.report(motion: motion); await f.connect()
        let review = try f.review()
        f.store.bindPrinterMonitoring(serial: "OTHER-SYNTHETIC-PRINTER")
        XCTAssertNil(f.store.currentMotionSnapshot); XCTAssertEqual(f.store.motionControlReadiness, .unavailable)
        f.store.bindPrinterMonitoring(serial: nil)
        f.api.report = f.report(motion: motion, identity: false); await f.store.refresh()
        XCTAssertNil(f.store.currentMotionSnapshot)
        f.store.disconnect(); XCTAssertNil(f.store.currentMotionSnapshot)
        f.api.report = f.report(motion: motion); await f.connect()
        XCTAssertNotNil(f.store.currentMotionSnapshot)
        await f.store.sendMotionControl(review)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testUnconfirmedPrinterIdentityIsNotPresentedAsAKnownMismatch() async throws {
        let f = try Fixture(knownModel: true); let motion = try f.motion()
        f.api.report = f.report(motion: motion); await f.connect()
        let previousReview = try f.review()
        f.api.report = f.report(motion: motion, identity: false); await f.store.refresh()
        f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
        XCTAssertNil(f.store.printerIdentityMatchesMonitoring)
        XCTAssertEqual(f.store.motionControlUnavailableReason,
                       "Movement is unavailable until the print connection confirms the selected printer.")
        XCTAssertEqual(f.store.motionControlReadiness, .unavailable)
        await f.store.sendMotionControl(previousReview)
        XCTAssertTrue(f.api.submissions.isEmpty)

        f.api.report = f.report(motion: motion); await f.store.refresh()
        XCTAssertEqual(f.store.printerIdentityMatchesMonitoring, false)
        XCTAssertEqual(f.store.motionControlUnavailableReason,
                       "The printer selections differ. Check connection settings before moving.")
        XCTAssertEqual(f.store.motionControlReadiness, .unavailable)
        await f.store.sendMotionControl(previousReview)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testFreshMotionCannotOverrideKnownBusyOrConflictingPrinterState() async throws {
        let f = try Fixture(knownModel: true); let motion = try f.motion(); f.api.report = f.report(motion: motion); await f.connect()
        let review = try f.review()
        for state in ["printing", "paused", "preparing", "busy", "finished", "failed"] {
            f.api.report = f.report(motion: motion, state: state, cloud: nil); await f.store.refresh()
            XCTAssertEqual(f.store.motionControlReadiness, .unavailable)
            await f.store.sendMotionControl(review); XCTAssertTrue(f.api.submissions.isEmpty)
        }
    }
    func testSourceProviderOrAdapterReplacementDuringRefreshPreventsSubmission() async throws {
        for replaceProvider in [true, false] {
            let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
            let review = try f.review()
            f.api.report = f.report(motion: try f.motion(provider: replaceProvider ? UUID() : nil, adapter: replaceProvider ? nil : UUID()))
            await f.store.sendMotionControl(review)
            XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertNil(f.store.attempt)
        }
    }
    func testOneExplicitJogUsesExistingDurableAttemptAndUnknownNeverRepeats() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        let review = try f.review(); f.api.submitError = URLError(.networkConnectionLost)
        await f.store.sendMotionControl(review)
        XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertEqual(f.persistence.state.attempt?.request.id, f.api.submissions.first?.id)
        XCTAssertEqual(f.persistence.state.attempt?.request.parameters, ["axis": .string("x"), "distance_mm": .integer(1)])
        XCTAssertEqual(f.store.motionControlReadiness, .unresolvedRequest)
        await f.store.sendMotionControl(review); await f.store.refresh()
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertNotNil(f.store.attempt)
    }
    func testMotionActivitySeparatesInFlightPostFromLostReplyAndDoesNotResubmit() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        let review = try f.review()
        var reply: CheckedContinuation<StudioControllerJob, Error>?
        f.api.submitHandler = { _ in try await withCheckedThrowingContinuation { reply = $0 } }
        let send = Task { await f.store.sendMotionControl(review) }
        for _ in 0..<1000 where reply == nil { await Task.yield() }
        guard let reply else { send.cancel(); XCTFail("Synthetic motion POST did not start"); return }
        let pending = f.store.currentMotionActivity
        XCTAssertEqual(pending?.isSubmitting, true); XCTAssertNil(pending?.attempt.job)
        XCTAssertEqual(pending?.attempt.request.id, f.api.submissions.first?.id)
        f.advance(1); reply.resume(throwing: URLError(.networkConnectionLost)); await send.value
        let unknown = try XCTUnwrap(f.store.currentMotionActivity)
        XCTAssertFalse(unknown.isSubmitting); XCTAssertNil(unknown.attempt.job)
        XCTAssertEqual(unknown.observedUptime, f.clock.uptime)
        XCTAssertEqual(unknown.message, "Movement outcome unknown. Check this request; it will not be sent again.")
        f.advance(6); await f.store.refresh()
        XCTAssertEqual(f.store.currentMotionActivity, unknown, "A status message cannot relabel the bound lost reply")
        await f.store.sendMotionControl(review)
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertNotNil(f.persistence.state.attempt)
    }
    func testMotionActivityRetainsAcceptedTerminalAfterAttemptClearsAndExpiresOnlyRoutineFeedback() async throws {
        for state in [StudioControllerJob.State.delivered, .succeeded, .failed] {
            let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
            await f.store.sendMotionControl(try f.review())
            let request = try XCTUnwrap(f.api.submissions.first)
            XCTAssertEqual(f.store.currentMotionActivity?.attempt.job?.state, .accepted)
            XCTAssertEqual(f.store.currentMotionActivity?.isSubmitting, false)
            if state == .delivered { f.api.jobReply = f.delivery(request) }
            else { f.api.jobReply = f.job(request, state: state,
                result: state == .succeeded ? .object(["evidence": .string("ui_action_confirmed")]) : nil,
                error: state == .failed ? .object(["code": .string("motion_context_stale")]) : nil) }
            await f.store.reconcile()
            let terminal = try XCTUnwrap(f.store.currentMotionActivity, "\(state)")
            XCTAssertNil(f.store.attempt); XCTAssertNil(f.persistence.state.attempt)
            XCTAssertEqual(terminal.attempt.job?.state, state); XCTAssertFalse(terminal.isSubmitting)
            XCTAssertEqual(terminal.message, f.api.jobReply?.outcomeTitle)
            f.advance(4.999); await f.store.refresh(); await f.store.reconcile()
            XCTAssertEqual(f.store.currentMotionActivity, terminal, "Re-reading status must not restart the display clock")
            f.clock.uptime = terminal.observedUptime + 5
            if state == .failed {
                XCTAssertEqual(f.store.currentMotionActivity, terminal)
                f.advance(60); f.api.report = f.report(motion: try f.motion(snapshotID: UUID(), revision: 2))
                await f.store.refresh(); XCTAssertEqual(f.store.currentMotionActivity, terminal)
            } else { XCTAssertNil(f.store.currentMotionActivity, "Routine terminal feedback expires at five seconds") }
            XCTAssertEqual(f.api.submissions.count, 1)
        }
    }
    func testNewSubmittedMotionReplacesPriorBoundFailureWithoutGlobalMessageAttribution() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        f.api.submitReply = { f.job($0, state: .failed, result: nil, error: .object(["code": .string("motion_context_stale")])) }
        await f.store.sendMotionControl(try f.review())
        let failed = try XCTUnwrap(f.store.currentMotionActivity)
        await f.store.refresh()
        XCTAssertNil(f.store.message); XCTAssertEqual(f.store.currentMotionActivity?.message, failed.message)
        f.api.submitReply = nil; await f.store.sendMotionControl(try f.review())
        let newer = try XCTUnwrap(f.store.currentMotionActivity)
        XCTAssertNotEqual(newer.attempt.request.id, failed.attempt.request.id)
        XCTAssertEqual(newer.attempt.job?.state, .accepted); XCTAssertFalse(newer.isSubmitting)
        XCTAssertEqual(f.api.submissions.count, 2)
    }
    func testMotionActivityHidesStaleStatusWithoutRefreshingItsOriginalClock() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        f.api.submitError = URLError(.networkConnectionLost); await f.store.sendMotionControl(try f.review())
        let original = try XCTUnwrap(f.store.currentMotionActivity)
        f.advance(16); XCTAssertNil(f.store.currentMotionActivity)
        f.api.report = f.report(motion: try f.motion(snapshotID: UUID(), revision: 2)); await f.store.refresh()
        XCTAssertEqual(f.store.currentMotionActivity, original)
        f.api.report = f.report(motion: nil); await f.store.refresh()
        XCTAssertEqual(f.store.currentMotionActivity, original, "Missing optional motion metadata cannot erase bound uncertainty")
        XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testExplicitMotionNonacceptanceDoesNotLeaveSubmittingOrUnknownActivity() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        f.api.submitError = StudioControllerError.rejected
        let review = try f.review(); await f.store.sendMotionControl(review)
        XCTAssertNil(f.store.currentMotionActivity); XCTAssertNil(f.store.attempt); XCTAssertNil(f.persistence.state.attempt)
        await f.store.sendMotionControl(review); XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testMotionActivityRetiresOnConnectionSessionPrinterAndSourceReplacement() async throws {
        for replacement in ["disconnect", "background", "configuration", "session", "printer", "serial", "monitor", "provider", "adapter", "selection", "hardware"] {
            let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
            f.api.submitReply = { f.job($0, state: .failed, result: nil, error: .object(["code": .string("motion_context_stale")])) }
            await f.store.sendMotionControl(try f.review())
            XCTAssertNotNil(f.store.currentMotionActivity, replacement)
            switch replacement {
            case "disconnect": f.store.disconnect(); await f.connect()
            case "background": f.store.enteredBackground(); await f.connect()
            case "configuration":
                let changed = try StudioControllerConfiguration(address: "https://other-synthetic-controller.invalid:9443",
                    certificate: f.configuration.certificateDER, fingerprint: f.configuration.certificateSHA256)
                await f.store.connect(configuration: changed, token: "synthetic-motion-token", remember: false)
            case "session": f.api.report = f.report(motion: try f.motion(), sessionID: UUID()); await f.store.refresh()
            case "printer": f.api.report = f.report(motion: try f.motion(), printerID: "other-synthetic-printer"); await f.store.refresh()
            case "serial": f.api.report = f.report(motion: try f.motion(), serial: String(repeating: "b", count: 64)); await f.store.refresh()
            case "monitor": f.store.bindPrinterMonitoring(serial: "other-synthetic-serial"); f.store.bindPrinterMonitoring(serial: nil)
            default:
                f.api.report = f.report(motion: try f.motion(snapshotID: UUID(), revision: 2,
                    provider: replacement == "provider" ? UUID() : nil, adapter: replacement == "adapter" ? UUID() : nil,
                    selectionGeneration: replacement == "selection" ? 2 : 1, hardwareGeneration: replacement == "hardware" ? 2 : 1))
                await f.store.refresh()
            }
            XCTAssertNil(f.store.currentMotionActivity, replacement)
            f.api.report = f.report(motion: try f.motion()); await f.store.refresh()
            XCTAssertNil(f.store.currentMotionActivity, "Old feedback must not reappear after \(replacement)")
            XCTAssertEqual(f.api.submissions.count, 1, replacement)
        }
    }
    func testRoutineStatusReadKeepsMovementReadyAndHeldTapSendsOnceAfterIt() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        let review = try f.review(); var reply: CheckedContinuation<StudioControllerStatus, Error>?
        f.api.statusHandler = { try await withCheckedThrowingContinuation { reply = $0 } }
        let poll = Task { await f.store.refresh() }
        for _ in 0..<1000 where reply == nil { await Task.yield() }
        let held = try XCTUnwrap(reply)
        // Only a read-only GET is running: controls stay available (no flicker).
        XCTAssertEqual(f.store.motionControlReadiness, .ready)
        let tap = Task { await f.store.sendMotionControl(review) }
        for _ in 0..<1000 where f.store.motionControlReadiness != .busy { await Task.yield() }
        XCTAssertEqual(f.store.motionControlReadiness, .busy, "The held tap pauses new reads and other actions")
        await f.store.refresh() // A further read cannot start while the tap is held.
        XCTAssertTrue(f.api.submissions.isEmpty)
        f.api.statusHandler = nil; held.resume(returning: f.api.report)
        await poll.value; await tap.value
        XCTAssertEqual(f.api.submissions.count, 1, "The tap is neither dropped silently nor duplicated")
        await f.store.sendMotionControl(review)
        XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testHeldTapGivesUpVisiblyWhenTheReadNeverFinishes() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        let review = try f.review(); var reply: CheckedContinuation<StudioControllerStatus, Error>?
        f.api.statusHandler = { try await withCheckedThrowingContinuation { reply = $0 } }
        let poll = Task { await f.store.refresh() }
        for _ in 0..<1000 where reply == nil { await Task.yield() }
        let held = try XCTUnwrap(reply)
        await f.store.sendMotionControl(review)
        XCTAssertTrue(f.api.submissions.isEmpty)
        XCTAssertEqual(f.store.message, "The connection could not finish checking in time. Nothing was sent. Review the action again.")
        f.api.statusHandler = nil; held.resume(returning: f.api.report); await poll.value
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertNil(f.store.attempt)
    }
    func testBackgroundDuringHeldRefreshPreventsPostAndClearsMotion() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        let review = try f.review(); var reply: CheckedContinuation<StudioControllerStatus, Error>?
        f.api.statusHandler = { try await withCheckedThrowingContinuation { reply = $0 } }
        let task = Task { await f.store.sendMotionControl(review) }
        for _ in 0..<100 where reply == nil { await Task.yield() }
        guard let reply else { task.cancel(); XCTFail("Synthetic status read did not begin"); return }
        f.store.enteredBackground(); reply.resume(returning: f.api.report); await task.value
        XCTAssertNil(f.store.currentMotionSnapshot); XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertNil(f.store.attempt)
    }

    func testSubmittedReferenceUsesReviewedSnapshotNotTheNewerFinalGET() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        let review = try f.review(), reference = try XCTUnwrap(review.motionReview)
        XCTAssertEqual(reference.snapshot_id, f.snapshotID)
        XCTAssertNotEqual(reference.snapshot_id, review.reviewID)
        let newerSnapshot = UUID(); f.advance(1)
        f.api.report = f.report(motion: try f.motion(snapshotID: newerSnapshot, revision: 2))
        await f.store.sendMotionControl(review)
        let submitted = try XCTUnwrap(f.api.submissions.first)
        XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertEqual(submitted.motion_review, reference)
        XCTAssertNotEqual(submitted.motion_review?.snapshot_id, newerSnapshot)
        XCTAssertEqual(f.store.currentMotionSnapshot?.sourceSnapshotID, newerSnapshot)
        XCTAssertEqual(f.persistence.state.attempt?.request.motion_review, reference)
    }

    func testMotionReferenceWireHasOnlySixCanonicalSourceFields() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        let review = try f.review(); await f.store.sendMotionControl(review)
        let request = try XCTUnwrap(f.api.submissions.first)
        let data = try StudioControllerCoding.encoder().encode(request)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let reference = try XCTUnwrap(fields["motion_review"] as? [String: Any])
        XCTAssertEqual(Set(reference.keys), ["schema_version", "provider_id", "adapter_session_id", "selection_generation", "hardware_generation", "snapshot_id"])
        XCTAssertEqual(reference["schema_version"] as? Int, 1)
        XCTAssertEqual(reference["provider_id"] as? String, f.provider.uuidString.lowercased())
        XCTAssertEqual(reference["adapter_session_id"] as? String, f.adapter.uuidString.lowercased())
        XCTAssertEqual(reference["snapshot_id"] as? String, f.snapshotID.uuidString.lowercased())
        XCTAssertEqual(reference["selection_generation"] as? UInt64, 1)
        XCTAssertEqual(reference["hardware_generation"] as? UInt64, 1)
        XCTAssertEqual(try StudioControllerCoding.decoder().decode(StudioControllerRequest.self, from: data), request)
    }

    func testMotionReferencePersistsThroughColdRestoreWithoutReplay() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        let review = try f.review(); f.api.submitError = URLError(.networkConnectionLost)
        await f.store.sendMotionControl(review)
        let saved = try StudioControllerCoding.encoder().encode(f.persistence.state)
        let restoredPersistence = StudioControllerMemoryPersistence()
        restoredPersistence.state = try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self, from: saved)
        let restored = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: restoredPersistence,
            modelHistory: f.modelHistory, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertEqual(restored.attempt?.request.motion_review, review.motionReview)
        XCTAssertEqual(restored.attempt?.request.id, f.api.submissions.first?.id)
        XCTAssertEqual(restored.motionControlReadiness, .unresolvedRequest)
        XCTAssertNil(restored.currentMotionActivity, "Cold state has no fresh printer binding")
        await restored.sendMotionControl(review)
        XCTAssertEqual(f.api.submissions.count, 1)
        await restored.connect(configuration: f.configuration, token: "synthetic-motion-token", remember: false)
        let activity = try XCTUnwrap(restored.currentMotionActivity)
        XCTAssertFalse(activity.isSubmitting); XCTAssertNil(activity.attempt.job)
        XCTAssertEqual(activity.attempt.request.id, f.api.submissions.first?.id)
        XCTAssertEqual(activity.message, "Movement outcome unknown. Check this request; it will not be sent again.")
        XCTAssertEqual(f.api.submissions.count, 1)
    }

    func testColdRestoredUncertainMotionActivityRequiresOriginalSessionSerialAndSource() async throws {
        for home in [false, true] {
            for context in ["same", "session", "serial", "provider"] {
                let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
                let snapshot = try XCTUnwrap(f.store.currentMotionSnapshot)
                var editor = M.MotionEditor(binding: snapshot.observation.binding)
                try editor.select(home ? .home : .jog(axis: .x, millimeters: 1))
                try editor.review(latest: snapshot, readiness: .ready, now: f.clock.uptime)
                let review = try editor.consume(latest: snapshot, readiness: .ready, now: f.clock.uptime, confirmed: true)
                f.api.submitReply = { f.job($0, state: .uncertain, result: nil, error: .string("motion_outcome_unknown")) }
                await f.store.sendMotionControl(review)
                let persistence = StudioControllerMemoryPersistence()
                persistence.state = try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self,
                    from: StudioControllerCoding.encoder().encode(f.persistence.state))
                let restored = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: persistence,
                    modelHistory: f.modelHistory, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
                XCTAssertNil(restored.currentMotionActivity)
                f.api.report = f.report(motion: try f.motion(provider: context == "provider" ? UUID() : nil),
                    sessionID: context == "session" ? UUID() : nil,
                    serial: context == "serial" ? String(repeating: "b", count: 64) : nil)
                await restored.connect(configuration: f.configuration, token: "synthetic-motion-token", remember: false)
                if context == "same" {
                    let activity = try XCTUnwrap(restored.currentMotionActivity)
                    XCTAssertEqual(activity.attempt.job?.state, .uncertain); XCTAssertFalse(activity.isSubmitting)
                    XCTAssertEqual(activity.message, activity.attempt.job?.outcomeTitle)
                } else { XCTAssertNil(restored.currentMotionActivity, context) }
                XCTAssertEqual(f.api.submissions.count, 1); XCTAssertNotNil(restored.attempt)
                if context != "same" {
                    f.api.report = f.report(motion: try f.motion()); await restored.refresh()
                    XCTAssertNil(restored.currentMotionActivity, "Restoring the old selection must not resurrect \(context) feedback")
                }
            }
        }
    }

    func testLegacyRequestsOmitMotionReferenceAndDecodeWithoutNewKey() throws {
        let f = try Fixture()
        for kind in StudioControllerCommand.allCases {
            let request = StudioControllerRequest(id: UUID(), kind: kind, controller_id: f.api.controllerID,
                session_id: f.api.sessionID, printer_id: "synthetic-printer", parameters: [:], artifact_id: nil)
            let data = try StudioControllerCoding.encoder().encode(request)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(fields["motion_review"])
            XCTAssertNil(try StudioControllerCoding.decoder().decode(StudioControllerRequest.self, from: data).motion_review)
        }
    }

    func testMalformedOrNonMotionReferencesCannotEncodeOrRestore() throws {
        let f = try Fixture()
        let reference = StudioControllerMotionReviewReference(providerID: f.provider, adapterSessionID: f.adapter,
            selectionGeneration: 1, hardwareGeneration: 2, snapshotID: f.snapshotID)
        let valid = StudioControllerRequest(id: UUID(), kind: .home, controller_id: f.api.controllerID,
            session_id: f.api.sessionID, printer_id: "synthetic-printer", parameters: [:], artifact_id: nil, motion_review: reference)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: StudioControllerCoding.encoder().encode(valid)) as? [String: Any])
        let original = try XCTUnwrap(fields["motion_review"] as? [String: Any])
        for kind in [StudioControllerCommand.print, .preparePrint, .amsDryStart, .amsDryStop, .setChamberLight, .refreshStatus] {
            let bad = StudioControllerRequest(id: valid.id, kind: kind, controller_id: valid.controller_id,
                session_id: valid.session_id, printer_id: valid.printer_id, parameters: [:], artifact_id: nil, motion_review: reference)
            XCTAssertThrowsError(try StudioControllerCoding.encoder().encode(bad))
            var wire = fields; wire["kind"] = kind.rawValue
            XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerRequest.self,
                from: JSONSerialization.data(withJSONObject: wire)))
        }
        let changes: [(String, Any)] = [("schema_version", 2), ("provider_id", "invalid"),
            ("selection_generation", -1), ("hardware_generation", true), ("observed_at", "client-authored"), ("approved", true)]
        for (key, value) in changes {
            var changed = original; changed[key] = value
            var wire = fields; wire["motion_review"] = changed
            XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerRequest.self,
                from: JSONSerialization.data(withJSONObject: wire)))
        }
        var null = fields; null["motion_review"] = NSNull()
        XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerRequest.self,
            from: JSONSerialization.data(withJSONObject: null)))
    }

    func testMotionReferenceRejectsExactJSONSafeGenerationBoundary() throws {
        let f = try Fixture(), limit: UInt64 = 1 << 53
        for value in [UInt64(0), limit - 1, limit, limit + 1, UInt64.max] {
            for selection in [true, false] {
                let reference = StudioControllerMotionReviewReference(providerID: f.provider, adapterSessionID: f.adapter,
                    selectionGeneration: selection ? value : 1, hardwareGeneration: selection ? 1 : value, snapshotID: f.snapshotID)
                XCTAssertEqual(reference.isValid, value < limit)
                let fields: [String: Any] = ["schema_version": 1, "provider_id": f.provider.uuidString,
                    "adapter_session_id": f.adapter.uuidString, "snapshot_id": f.snapshotID.uuidString,
                    "selection_generation": NSNumber(value: reference.selection_generation),
                    "hardware_generation": NSNumber(value: reference.hardware_generation)]
                let data = try JSONSerialization.data(withJSONObject: fields)
                if value < limit {
                    XCTAssertEqual(try StudioControllerCoding.decoder().decode(StudioControllerMotionReviewReference.self, from: data), reference)
                    XCTAssertNoThrow(try StudioControllerCoding.encoder().encode(reference))
                } else {
                    XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerMotionReviewReference.self, from: data))
                    XCTAssertThrowsError(try StudioControllerCoding.encoder().encode(reference))
                }
            }
        }
    }

    func testProductionMotionAdmissionRejectsJSONUnsafeGenerationWithoutRoundingDTO() async throws {
        let limit: UInt64 = 1 << 53
        for value in [limit - 1, limit, limit + 1, UInt64.max] {
            for selection in [true, false] {
                let f = try Fixture()
                let motion = try f.motion(selectionGeneration: selection ? value : 1, hardwareGeneration: selection ? 1 : value)
                XCTAssertEqual(selection ? motion.selection_generation : motion.hardware_generation, value)
                f.api.report = f.report(motion: motion); await f.connect()
                let snapshot = try XCTUnwrap(f.store.currentMotionSnapshot)
                var editor = M.MotionEditor(binding: snapshot.observation.binding); try editor.select(.home)
                if value < limit {
                    try editor.review(latest: snapshot, readiness: .ready, now: f.clock.uptime)
                    XCTAssertTrue(try XCTUnwrap(editor.review?.motionReview).isValid)
                } else {
                    XCTAssertThrowsError(try editor.review(latest: snapshot, readiness: .ready, now: f.clock.uptime)) {
                        XCTAssertEqual($0 as? M.Issue, .missingEvidence)
                    }
                    XCTAssertNil(editor.review)
                }
                XCTAssertTrue(f.api.submissions.isEmpty)
            }
        }
    }

    func testMissingSourceSnapshotCannotSilentlyFallBackToLegacyReference() async throws {
        let f = try Fixture(); f.api.report = f.report(motion: try f.motion()); await f.connect()
        var snapshot = try XCTUnwrap(f.store.currentMotionSnapshot)
        XCTAssertEqual(snapshot.sourceSnapshotID, f.snapshotID)
        snapshot.sourceSnapshotID = nil
        var editor = M.MotionEditor(binding: snapshot.observation.binding); try editor.select(.home)
        XCTAssertThrowsError(try editor.review(latest: snapshot, readiness: .ready, now: f.clock.uptime)) {
            XCTAssertEqual($0 as? M.Issue, .missingEvidence)
        }
        snapshot.sourceIdentity = nil // Existing legacy fixtures have neither.
        try editor.review(latest: snapshot, readiness: .ready, now: f.clock.uptime)
        XCTAssertNil(editor.review?.motionReview)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testReviewedMotionUsesBoundReportWithoutInventingCloudReadiness() async throws {
        for cloud in [Optional<Bool>.none, Optional(false)] {
            let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion(), state: "unknown", cloud: cloud)
            await f.connect()
            XCTAssertEqual(f.store.motionControlReadiness, .ready)
            XCTAssertEqual(f.store.status?.printer?.state, "unknown")
            XCTAssertEqual(f.store.status?.printer?.cloud_connected, cloud)
            XCTAssertFalse(f.store.canSend(.home)); XCTAssertFalse(f.store.canSend(.jog))
            await f.store.send(.home) // Legacy controls still use their cloud gate.
            XCTAssertTrue(f.api.submissions.isEmpty)
            let review = try f.review(); await f.store.sendMotionControl(review)
            XCTAssertEqual(f.api.submissions.count, 1)
            XCTAssertEqual(f.api.submissions.first?.motion_review, review.motionReview)
            XCTAssertEqual(f.persistence.state.attempt?.motionSerialSHA256, f.serial)
        }
    }

    func testMotionSpecificReadinessStillRequiresFreshBoundIdentityAndQualifiedAction() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion(), state: "unknown", cloud: nil); await f.connect()
        let review = try f.review()
        f.api.report = f.report(motion: try f.motion(), capabilities: ["home": true, "jog": false], state: "unknown", cloud: nil)
        await f.store.sendMotionControl(review)
        XCTAssertTrue(f.api.submissions.isEmpty)
        f.api.report = f.report(motion: nil, state: "unknown", cloud: nil); await f.store.refresh()
        XCTAssertEqual(f.store.motionControlReadiness, .unavailable)
        f.api.report = f.report(motion: try f.motion(), state: "unknown", cloud: nil, identity: false); await f.store.refresh()
        XCTAssertEqual(f.store.motionControlReadiness, .unavailable)
        f.api.report = f.report(motion: try f.motion(), state: "unknown", cloud: nil); await f.store.refresh()
        f.advance(16)
        XCTAssertEqual(f.store.motionControlReadiness, .unavailable)
        await f.store.sendMotionControl(review); XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testValidatedMotionDeliveryClearsOnlyItsAttemptAndDoesNotReplayReview() async throws {
        for home in [false, true] {
            let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion(), state: "unknown", cloud: nil); await f.connect()
            let snapshot = try XCTUnwrap(f.store.currentMotionSnapshot)
            var editor = M.MotionEditor(binding: snapshot.observation.binding)
            try editor.select(home ? .home : .jog(axis: .x, millimeters: 1))
            try editor.review(latest: snapshot, readiness: .ready, now: f.clock.uptime)
            let review = try editor.consume(latest: snapshot, readiness: .ready, now: f.clock.uptime, confirmed: true)
            f.api.submitReply = { f.delivery($0) }
            await f.store.sendMotionControl(review)
            XCTAssertEqual(f.api.submissions.count, 1); XCTAssertNil(f.store.attempt)
            XCTAssertNil(f.persistence.state.attempt); XCTAssertEqual(f.store.lastJob?.state, .delivered)
            XCTAssertEqual(f.store.lastJob?.state.title, "Movement request delivered")
            XCTAssertEqual(f.store.motionControlOutcome, "Movement request delivered. Physical movement has not been verified.")
            XCTAssertFalse(try XCTUnwrap(f.store.lastJob).hasValidSuccessEvidence(for: try XCTUnwrap(f.api.submissions.first)))
            await f.store.sendMotionControl(review); XCTAssertEqual(f.api.submissions.count, 1)
        }
    }

    func testLostReplyRecoversDeliveredSameUUIDAfterColdRestoreWithOriginalSerial() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion(), state: "unknown", cloud: nil); await f.connect()
        f.api.submitError = URLError(.networkConnectionLost); await f.store.sendMotionControl(try f.review())
        let request = try XCTUnwrap(f.api.submissions.first)
        let restoredPersistence = StudioControllerMemoryPersistence()
        restoredPersistence.state = try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self,
            from: StudioControllerCoding.encoder().encode(f.persistence.state))
        XCTAssertEqual(restoredPersistence.state.attempt?.motionSerialSHA256, f.serial)
        let restored = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: restoredPersistence,
            modelHistory: f.modelHistory, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        await restored.connect(configuration: f.configuration, token: "synthetic-motion-token", remember: false)
        f.api.jobReply = f.delivery(request); await restored.reconcile()
        XCTAssertEqual(f.api.jobReads, [request.id]); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertNil(restored.attempt); XCTAssertEqual(restored.lastJob?.state, .delivered)
    }

    func testMissingOrWrongPersistedSerialCannotResolveDeliveredAfterRestore() async throws {
        for serial in [Optional<String>.none, Optional("invalid"), Optional(String(repeating: "b", count: 64))] {
            let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
            f.api.submitError = URLError(.networkConnectionLost); await f.store.sendMotionControl(try f.review())
            let original = try XCTUnwrap(f.persistence.state.attempt)
            f.persistence.state.attempt = .init(configuration: original.configuration, request: original.request, job: nil, motionSerialSHA256: serial)
            let restoredPersistence = StudioControllerMemoryPersistence()
            restoredPersistence.state = try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self,
                from: StudioControllerCoding.encoder().encode(f.persistence.state))
            let restored = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: restoredPersistence,
                modelHistory: f.modelHistory, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
            await restored.connect(configuration: f.configuration, token: "synthetic-motion-token", remember: false)
            f.api.jobReply = f.delivery(original.request); await restored.reconcile()
            XCTAssertEqual(restored.attempt?.request.id, original.request.id)
            XCTAssertEqual(restored.motionControlReadiness, .unresolvedRequest)
            XCTAssertEqual(f.api.submissions.count, 1)
        }
    }

    func testDeliveredCannotReplaceKnownUncertainOrMismatchedFrozenContext() async throws {
        for knownUnknown in [false, true] {
            let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
            if knownUnknown {
                f.api.submitReply = { request in f.job(request, state: .uncertain, result: nil, error: .string("motion_outcome_unknown")) }
            } else { f.api.submitError = URLError(.networkConnectionLost) }
            await f.store.sendMotionControl(try f.review())
            let request = try XCTUnwrap(f.api.submissions.first)
            if knownUnknown { f.api.jobReply = f.delivery(request) }
            else {
                var result = f.deliveryFields(request)
                guard case .object(var details)? = result["details"], case .object(var context)? = details["context"] else { return XCTFail("Synthetic receipt missing context") }
                context["snapshotID"] = .string(UUID().uuidString); details["context"] = .object(context); result["details"] = .object(details)
                f.api.jobReply = f.job(request, state: .delivered, result: .object(result))
            }
            await f.store.reconcile()
            XCTAssertEqual(f.store.attempt?.request.id, request.id)
            XCTAssertEqual(f.store.motionControlReadiness, .unresolvedRequest)
            XCTAssertEqual(f.api.submissions.count, 1)
        }
    }

    func testDeliveredWireRequiresCompleteMotionOnlyEvidence() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        f.api.submitError = URLError(.networkConnectionLost); await f.store.sendMotionControl(try f.review())
        let request = try XCTUnwrap(f.api.submissions.first), valid = f.delivery(request)
        let bytes = try StudioControllerCoding.encoder().encode(valid)
        XCTAssertEqual(try StudioControllerCoding.decoder().decode(StudioControllerJob.self, from: bytes), valid)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        for command in StudioControllerCommand.allCases where command != .home && command != .jog {
            var changed = wire; changed["kind"] = command.rawValue
            XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerJob.self,
                from: JSONSerialization.data(withJSONObject: changed)))
        }
        for (key, value) in [("outcome", "unknown" as Any), ("physicalOutcome", "confirmed" as Any),
                             ("selectedSerialSHA256", NSNull()), ("inputAttempts", 0), ("afterSnapshotID", NSNull()),
                             ("requestID", UUID().uuidString), ("observedAt", "bad-date")] {
            var changed = wire, result = try XCTUnwrap(wire["result"] as? [String: Any])
            var details = try XCTUnwrap(result["details"] as? [String: Any])
            details[key] = value; result["details"] = details; changed["result"] = result
            XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerJob.self,
                from: JSONSerialization.data(withJSONObject: changed)), key)
        }
        var changed = wire; changed["error"] = "motion_outcome_unknown"
        XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerJob.self,
            from: JSONSerialization.data(withJSONObject: changed)))
    }

    func testMalformedDeliveredReplyKeepsDurableAttemptUnresolved() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        f.api.submitReply = { request in
            var result = f.deliveryFields(request)
            guard case .object(var details)? = result["details"] else { return f.job(request, state: .uncertain, result: nil) }
            details.removeValue(forKey: "afterSnapshotID"); result["details"] = .object(details)
            return f.job(request, state: .delivered, result: .object(result))
        }
        let review = try f.review(); await f.store.sendMotionControl(review)
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertNotNil(f.store.attempt)
        XCTAssertNil(f.store.attempt?.job); XCTAssertEqual(f.store.motionControlReadiness, .unresolvedRequest)
        await f.store.sendMotionControl(review); XCTAssertEqual(f.api.submissions.count, 1)
    }

    func testColdRestoreRejectsUnboundDeliveredRecordWithoutDiscardingAttempt() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        f.api.submitError = URLError(.networkConnectionLost); await f.store.sendMotionControl(try f.review())
        let original = try XCTUnwrap(f.persistence.state.attempt)
        f.persistence.state.attempt = .init(configuration: original.configuration, request: original.request,
                                            job: f.delivery(original.request))
        let restoredPersistence = StudioControllerMemoryPersistence()
        restoredPersistence.state = try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self,
            from: StudioControllerCoding.encoder().encode(f.persistence.state))
        let restored = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: restoredPersistence,
            modelHistory: f.modelHistory, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertEqual(restored.attempt?.request.id, original.request.id)
        XCTAssertNil(restored.lastJob); XCTAssertFalse(restored.canSend(.home))
        XCTAssertEqual(restored.message, "Your computer's saved state could not be read. Commands are blocked so an unfinished attempt is not lost.")
        XCTAssertEqual(f.api.submissions.count, 1)
    }

    func testLegacyAttemptOmitsOptionalMotionSerialAndRetainsExactRequest() throws {
        let f = try Fixture()
        for kind in StudioControllerCommand.allCases {
            let request = StudioControllerRequest(id: UUID(), kind: kind, controller_id: f.api.controllerID,
                session_id: f.api.sessionID, printer_id: "synthetic-printer", parameters: [:], artifact_id: nil)
            let attempt = StudioControllerAttempt(configuration: f.configuration, request: request, job: nil)
            let encoded = try StudioControllerCoding.encoder().encode(attempt)
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertNil(wire["motionSerialSHA256"])
            let restored = try StudioControllerCoding.decoder().decode(StudioControllerAttempt.self, from: encoded)
            XCTAssertEqual(restored.request, request); XCTAssertNil(restored.motionSerialSHA256)
        }
    }

    private func resolutionFields(_ job: StudioControllerJob, serial: String, at: Date) -> [String: Any] {
        let format = ISO8601DateFormatter(); format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ["schema_version": 1, "kind": "verified_no_input", "job_id": job.id.uuidString.lowercased(),
            "printer_id": job.printer_id, "serial_sha256": serial, "resolved_at": format.string(from: at),
            "original_error": "motion_worker_result_invalid", "evidence_sha256": String(repeating: "c", count: 64)]
    }
    private func resolved(_ original: StudioControllerJob, fields: [String: Any]) throws -> StudioControllerJob {
        let receipt = try StudioControllerCoding.decoder().decode(StudioControllerMotionResolution.self,
            from: JSONSerialization.data(withJSONObject: fields))
        return .init(id: original.id, kind: original.kind, printer_id: original.printer_id, state: original.state,
            artifact_id: original.artifact_id, parameters: original.parameters, created_at: original.created_at,
            expires_at: original.expires_at, result: original.result, error: original.error, motion_resolution: receipt)
    }
    private func prepareUncertain(_ f: Fixture, home: Bool = false) async throws -> StudioControllerJob {
        f.api.report = f.report(motion: try f.motion()); await f.connect()
        f.api.submitReply = { f.job($0, state: .uncertain, result: nil,
            error: .object(["code": .string("motion_worker_result_invalid")])) }
        let snapshot = try XCTUnwrap(f.store.currentMotionSnapshot)
        var editor = M.MotionEditor(binding: snapshot.observation.binding)
        try editor.select(home ? .home : .jog(axis: .x, millimeters: 1))
        try editor.review(latest: snapshot, readiness: .ready, now: f.clock.uptime)
        let review = try editor.consume(latest: snapshot, readiness: .ready, now: f.clock.uptime, confirmed: true)
        await f.store.sendMotionControl(review)
        return try XCTUnwrap(f.store.attempt?.job)
    }
    func testVerifiedNoInputAddsReceiptPreservesUnknownJobAndRequiresLaterReport() async throws {
        for home in [false, true] {
            let f = try Fixture(knownModel: true), original = try await prepareUncertain(f, home: home)
            let oldRequest = try XCTUnwrap(f.store.attempt?.request)
            f.advance(1)
            let job = try resolved(original, fields: resolutionFields(original, serial: f.serial, at: f.clock.date))
            f.api.jobReply = job; await f.store.reconcile()
            XCTAssertNil(f.store.attempt); XCTAssertNil(f.persistence.state.attempt)
            XCTAssertEqual(f.store.lastJob?.state, .uncertain); XCTAssertEqual(f.store.lastJob?.error, original.error)
            XCTAssertNil(f.store.lastJob?.result); XCTAssertEqual(f.store.lastJob?.withoutMotionResolution, original)
            XCTAssertEqual(f.store.resolvedMotionHistory.map(\.request.id), [oldRequest.id])
            XCTAssertEqual(f.store.motionControlOutcome, "Not sent. No movement input was issued.")
            await f.store.refresh() // Repeated old report must not become newer evidence.
            XCTAssertNil(f.store.currentMotionSnapshot); XCTAssertEqual(f.api.submissions.count, 1)
            f.advance(1); f.api.report = f.report(motion: try f.motion(snapshotID: UUID(), revision: 2)); await f.store.refresh()
            XCTAssertEqual(f.store.motionControlReadiness, .ready)
            f.api.submitReply = nil; await f.store.sendMotionControl(try f.review())
            XCTAssertEqual(f.api.submissions.count, 2); XCTAssertNotEqual(f.api.submissions.last?.id, oldRequest.id)
        }
    }
    func testMotionResolutionStrictWireRejectsUntypedExtraWrongKindAndMalformedFields() async throws {
        let f = try Fixture(knownModel: true), original = try await prepareUncertain(f)
        let fields = resolutionFields(original, serial: f.serial, at: f.clock.date)
        let valid = try resolved(original, fields: fields)
        XCTAssertEqual(try StudioControllerCoding.decoder().decode(StudioControllerJob.self,
            from: StudioControllerCoding.encoder().encode(valid)), valid)
        for (key, value) in [("schema_version", true as Any), ("kind", "operator_acknowledged"),
                             ("original_error", "motion_outcome_unknown"), ("job_id", "bad"),
                             ("serial_sha256", String(repeating: "A", count: 64)), ("resolved_at", "yesterday"),
                             ("evidence_sha256", ""), ("success", true)] {
            var changed = fields; changed[key] = value
            XCTAssertThrowsError(try resolved(original, fields: changed), key)
        }
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: StudioControllerCoding.encoder().encode(original)) as? [String: Any])
        wire["motion_resolution"] = NSNull()
        XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerJob.self, from: JSONSerialization.data(withJSONObject: wire)))
    }
    func testResolutionWrongTargetFutureTimeAndAlteredOriginalKeepAttemptBlocked() async throws {
        for change in ["job", "printer", "serial", "future", "before", "parameters", "result", "error", "state", "created", "expires"] {
            let f = try Fixture(knownModel: true), original = try await prepareUncertain(f)
            var fields = resolutionFields(original, serial: f.serial, at: f.clock.date)
            if change == "job" { fields["job_id"] = UUID().uuidString.lowercased() }
            if change == "printer" { fields["printer_id"] = "other-printer" }
            if change == "serial" { fields["serial_sha256"] = String(repeating: "b", count: 64) }
            if change == "future" { fields = resolutionFields(original, serial: f.serial, at: f.clock.date.addingTimeInterval(1)) }
            if change == "before" { fields = resolutionFields(original, serial: f.serial, at: f.clock.date.addingTimeInterval(-1)) }
            let modified = StudioControllerJob(id: original.id, kind: original.kind, printer_id: original.printer_id,
                state: change == "state" ? .failed : original.state, artifact_id: nil,
                parameters: change == "parameters" ? ["axis": .string("x"), "distance_mm": .integer(10)] : original.parameters,
                created_at: original.created_at.addingTimeInterval(change == "created" ? 1 : 0),
                expires_at: original.expires_at.addingTimeInterval(change == "expires" ? 1 : 0),
                result: change == "result" ? .object(["evidence": .string("motion_requested")]) : nil,
                error: change == "error" ? .object(["code": .string("motion_outcome_unknown")]) : original.error)
            f.api.jobReply = try resolved(modified, fields: fields); await f.store.reconcile()
            XCTAssertEqual(f.store.attempt?.job, original, change); XCTAssertTrue(f.store.resolvedMotionHistory.isEmpty, change)
            XCTAssertEqual(f.api.submissions.count, 1, change)
        }
    }
    func testResolutionPersistsBoundedHistoryAndExactMillisecondsAcrossRestart() async throws {
        let f = try Fixture(knownModel: true); f.advance(0.375)
        let original = try await prepareUncertain(f); f.advance(1)
        let job = try resolved(original, fields: resolutionFields(original, serial: f.serial, at: f.clock.date))
        f.api.jobReply = job; await f.store.reconcile()
        let persistence = StudioControllerMemoryPersistence()
        persistence.state = try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self,
            from: StudioControllerCoding.encoder().encode(f.persistence.state))
        let restored = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: persistence,
            modelHistory: f.modelHistory, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertNil(restored.attempt); XCTAssertEqual(restored.resolvedMotionHistory.count, 1)
        XCTAssertEqual(restored.lastJob?.created_at, original.created_at); XCTAssertEqual(restored.lastJob?.expires_at, original.expires_at)
        XCTAssertEqual(restored.lastJob?.state, .uncertain); XCTAssertEqual(restored.motionControlOutcome, job.outcomeTitle)
        XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testUnconsumedReviewFromBeforeResolutionCannotUseLaterFreshReport() async throws {
        let f = try Fixture(knownModel: true); f.api.report = f.report(motion: try f.motion()); await f.connect()
        let staleReview = try f.review(), sentReview = try f.review()
        f.api.submitReply = { f.job($0, state: .uncertain, result: nil,
            error: .object(["code": .string("motion_worker_result_invalid")])) }
        await f.store.sendMotionControl(sentReview)
        let original = try XCTUnwrap(f.store.attempt?.job); f.advance(1)
        f.api.jobReply = try resolved(original, fields: resolutionFields(original, serial: f.serial, at: f.clock.date))
        await f.store.reconcile(); f.advance(1)
        f.api.report = f.report(motion: try f.motion(snapshotID: UUID(), revision: 2)); await f.store.refresh()
        XCTAssertEqual(f.store.motionControlReadiness, .ready)
        await f.store.sendMotionControl(staleReview)
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertNil(f.store.attempt)
    }
    func testFailedResolutionPersistenceRestoresBlockerAndTamperedHistoryFailsClosed() async throws {
        let f = try Fixture(knownModel: true), original = try await prepareUncertain(f)
        let persistence = ResolutionPersistence(); persistence.state = f.persistence.state
        let store = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: persistence,
            modelHistory: f.modelHistory, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        await store.connect(configuration: f.configuration, token: "synthetic-motion-token", remember: false)
        f.advance(1); let job = try resolved(original, fields: resolutionFields(original, serial: f.serial, at: f.clock.date))
        f.api.jobReply = job; persistence.fail = true; await store.reconcile()
        XCTAssertEqual(store.attempt?.job, original); XCTAssertTrue(store.resolvedMotionHistory.isEmpty)
        XCTAssertEqual(f.api.submissions.count, 1)
        let archived = StudioControllerAttempt(configuration: f.configuration, request: try XCTUnwrap(store.attempt?.request),
            job: job, motionSerialSHA256: String(repeating: "b", count: 64))
        for history in [[archived], [archived, archived]] {
            let tampered = StudioControllerMemoryPersistence(); tampered.state = f.persistence.state
            tampered.state.attempt = nil; tampered.state.resolvedMotionHistory = history
            let restored = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: tampered,
                modelHistory: f.modelHistory, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
            XCTAssertEqual(restored.message, "Your computer's saved state could not be read. Commands are blocked so an unfinished attempt is not lost.")
            await restored.connect(configuration: f.configuration, token: "synthetic-motion-token", remember: false)
            XCTAssertNil(restored.currentMotionSnapshot); XCTAssertEqual(f.api.submissions.count, 1)
        }
    }
    func testLegacyMotionFractionsRestoreOnlyWithExactReceiptAndMatchingWholeSeconds() async throws {
        for change in ["valid", "createdSecond", "expirySecond", "order", "absent", "ordinary", "serial", "request"] {
            let f = try Fixture(knownModel: true); f.advance(0.375); let original = try await prepareUncertain(f)
            let attempt = try XCTUnwrap(f.persistence.state.attempt)
            let whole = StudioControllerJob(id: original.id, kind: original.kind, printer_id: original.printer_id, state: .uncertain,
                artifact_id: nil, parameters: original.parameters,
                created_at: Date(timeIntervalSince1970: floor(original.created_at.timeIntervalSince1970)),
                expires_at: Date(timeIntervalSince1970: floor(original.expires_at.timeIntervalSince1970)), result: nil, error: original.error)
            let persistence = StudioControllerMemoryPersistence(); persistence.state = f.persistence.state
            var request = attempt.request
            if change == "request" { request = .init(id: UUID(), kind: request.kind, controller_id: request.controller_id, session_id: request.session_id,
                printer_id: request.printer_id, parameters: request.parameters, artifact_id: nil, motion_review: request.motion_review) }
            persistence.state.attempt = .init(configuration: attempt.configuration, request: request, job: whole, motionSerialSHA256: attempt.motionSerialSHA256)
            persistence.state.motionJobDatesPreserveMilliseconds = nil
            let restored = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: persistence,
                modelHistory: f.modelHistory, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
            await restored.connect(configuration: f.configuration, token: "synthetic-motion-token", remember: false)
            f.advance(1)
            let base = StudioControllerJob(id: original.id, kind: original.kind, printer_id: original.printer_id, state: .uncertain,
                artifact_id: nil, parameters: original.parameters, created_at: original.created_at.addingTimeInterval(change == "createdSecond" ? -1 : 0),
                expires_at: change == "order" ? original.created_at.addingTimeInterval(-1) : original.expires_at.addingTimeInterval(change == "expirySecond" ? 1 : 0),
                result: nil, error: original.error)
            let fields = resolutionFields(base, serial: change == "serial" ? String(repeating: "b", count: 64) : f.serial, at: f.clock.date)
            f.api.jobReply = ["absent", "ordinary"].contains(change) ? base : try resolved(base, fields: fields)
            await restored.reconcile()
            if change == "valid" {
                XCTAssertNil(restored.attempt); XCTAssertEqual(restored.lastJob?.created_at, original.created_at)
                XCTAssertEqual(persistence.state.motionJobDatesPreserveMilliseconds, true)
            } else { XCTAssertNotNil(restored.attempt, change); XCTAssertTrue(restored.resolvedMotionHistory.isEmpty, change) }
            XCTAssertEqual(f.api.submissions.count, 1, change)
        }
    }

    @MainActor private final class Clock {
        var date = Date(timeIntervalSince1970: 1_792_144_800)
        var uptime: TimeInterval = 100
    }
    @MainActor private final class ResolutionPersistence: StudioControllerPersistence {
        var state = StudioControllerSavedState(), fail = false
        func read() throws -> StudioControllerSavedState { state }
        func save(_ value: StudioControllerSavedState) throws {
            if fail { throw CocoaError(.fileWriteUnknown) }; state = value
        }
    }
    @MainActor private final class Fixture {
        let clock = Clock(), persistence = StudioControllerMemoryPersistence(), api = API()
        let configuration: StudioControllerConfiguration
        let provider = UUID(), adapter = UUID(), snapshotID = UUID()
        let serial = String(repeating: "a", count: 64)
        let modelHistory = StudioModelRestrictionHistory.fixture(session: UUID())
        let modelSubscription = UUID()
        let modelObservedAt: Date
        let knownModel: Bool
        var store: StudioControllerStore!
        init(knownModel: Bool = false) throws {
            self.knownModel = knownModel
            modelObservedAt = clock.date
            configuration = try StudioControllerTestFixture.configuration()
            store = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: persistence,
                modelHistory: modelHistory, makeClient: { [api] _, _ in api }, now: { [clock] in clock.date }, uptime: { [clock] in clock.uptime })
            api.report = report(motion: nil)
        }
        func connect() async {
            if knownModel {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    var observation: AnyCancellable?
                    observation = modelHistory.$revision.dropFirst().sink { [modelHistory, serial] _ in
                        guard modelHistory.state(for: serial) != .loading else { return }
                        observation?.cancel(); observation = nil; continuation.resume()
                    }
                    if modelHistory.state(for: serial) != .loading {
                        observation?.cancel(); observation = nil; continuation.resume()
                    }
                }
            }
            await store.connect(configuration: configuration, token: "synthetic-motion-token", remember: false)
        }
        func advance(_ seconds: TimeInterval) { clock.date.addTimeInterval(seconds); clock.uptime += seconds }
        func motion(snapshotID: UUID? = nil, revision: UInt64 = 1, provider: UUID? = nil, adapter: UUID? = nil,
                    home: Int = 7, actions: [String: Bool] = ["home": true, "xPlus1": true],
                    selectionGeneration: UInt64 = 1, hardwareGeneration: UInt64 = 1) throws -> StudioControllerMotionStatus {
            let format = ISO8601DateFormatter(); format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let fields: [String: Any] = ["schema_version": 1, "printer_id": "synthetic-printer", "serial_sha256": serial,
                "adapter_session_id": (adapter ?? self.adapter).uuidString, "provider_id": (provider ?? self.provider).uuidString,
                "selection_generation": NSNumber(value: selectionGeneration), "hardware_generation": NSNumber(value: hardwareGeneration), "revision": NSNumber(value: revision),
                "snapshot_id": (snapshotID ?? self.snapshotID).uuidString, "observed_at": format.string(from: clock.date),
                "home_flags": home, "idle": true, "upgrading": false, "actions": actions]
            return try StudioControllerCoding.decoder().decode(StudioControllerMotionStatus.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        func report(motion: StudioControllerMotionStatus?, capabilities: [String: Bool] = ["home": true, "jog": true],
                    state: String = "idle", cloud: Bool? = true, identity: Bool = true,
                    sessionID: UUID? = nil, printerID: String = "synthetic-printer", serial: String? = nil) -> StudioControllerStatus {
            var result = StudioControllerStatus(api_version: 1, controller_id: api.controllerID, session_id: sessionID ?? api.sessionID,
                  worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: capabilities,
                  printer: .init(id: printerID, name: "Synthetic printer", state: state, observed_at: clock.date,
                    cloud_connected: cloud, identity: identity ? .init(schema_version: 1, serial_sha256: serial ?? self.serial, source: "connect_selected_device_ui") : nil),
                  motion_control: motion)
            if knownModel, identity, (serial ?? self.serial) == self.serial,
               (sessionID ?? api.sessionID) == api.sessionID, printerID == "synthetic-printer" {
                result.printer_model_subscription = .init(session_id: modelSubscription, printer_serial_sha256: self.serial,
                    subscribed_at: modelObservedAt.addingTimeInterval(-1), unqualified_observed: false)
                result.printer_model_evidence = .init(session_id: modelSubscription, printer_serial_sha256: self.serial,
                    printer_type: "O1C2", product_name: nil, observed_at: modelObservedAt)
            }
            return result
        }
        func statusFields() -> [String: Any] {
            let format = ISO8601DateFormatter()
            return ["api_version": 1, "controller_id": api.controllerID.uuidString, "session_id": api.sessionID.uuidString,
                "worker": ["connected": true, "heartbeat_age_seconds": 0], "capabilities": ["home": true, "jog": true],
                "printer": ["id": "synthetic-printer", "name": "Synthetic", "state": "idle", "observed_at": format.string(from: clock.date),
                    "cloud_connected": true, "identity": ["schema_version": 1, "serial_sha256": serial, "source": "connect_selected_device_ui"]]]
        }
        func job(_ request: StudioControllerRequest, state: StudioControllerJob.State, result: StudioControllerValue?, error: StudioControllerValue? = nil) -> StudioControllerJob {
            .init(id: request.id, kind: request.kind, printer_id: request.printer_id, state: state, artifact_id: request.artifact_id,
                  parameters: request.parameters, created_at: clock.date, expires_at: clock.date.addingTimeInterval(300), result: result, error: error)
        }
        func delivery(_ request: StudioControllerRequest) -> StudioControllerJob {
            job(request, state: .delivered, result: .object(deliveryFields(request)))
        }
        func deliveryFields(_ request: StudioControllerRequest) -> [String: StudioControllerValue] {
            let reference = request.motion_review!
            let date = ISO8601DateFormatter().string(from: clock.date)
            var intent: [String: StudioControllerValue] = ["command": .string(request.kind.rawValue)]
            if request.kind == .jog { intent["axis"] = request.parameters["axis"]; intent["distanceMM"] = request.parameters["distance_mm"] }
            return ["evidence": .string("motion_requested"), "details": .object([
                "schemaVersion": .integer(1), "requestID": .string(request.id.uuidString), "printerID": .string(request.printer_id),
                "selectedSerialSHA256": .string(serial), "qualificationID": .string(UUID().uuidString),
                "beforeSnapshotID": .string(UUID().uuidString), "afterSnapshotID": .string(UUID().uuidString),
                "observedAt": .string(date), "inputAttempts": .integer(request.kind == .home ? 2 : 1),
                "outcome": .string("requested"), "physicalOutcome": .string("unobserved"), "intent": .object(intent),
                "context": .object(["printerID": .string(request.printer_id), "sessionID": .string(reference.adapter_session_id.uuidString),
                    "snapshotID": .string(reference.snapshot_id.uuidString), "observedAt": .string(date),
                    "selectionGeneration": .integer(Int64(reference.selection_generation)), "hardwareGeneration": .integer(Int64(reference.hardware_generation)),
                    "homeFlag": .integer(7), "idle": .bool(true), "upgrading": .bool(false)]),
                "identity": .object(["processID": .integer(10), "processStartedAt": .integer(Int64(clock.date.timeIntervalSince1970 - 600)),
                    "windowID": .integer(20), "windowFrame": .array([.array([.integer(0), .integer(0)]), .array([.integer(1598), .integer(965)])]),
                    "applicationVersion": .string("02.08.02.61")])])]
        }
        func review() throws -> M.ReviewedAction {
            let snapshot = try XCTUnwrap(store.currentMotionSnapshot)
            var interaction = StudioDeviceControlPresentation.MotionInteraction()
            return try interaction.jog(axis: .x, millimeters: 1, displayed: snapshot, latest: snapshot, readiness: store.motionControlReadiness, now: clock.uptime)
        }
    }
    @MainActor private final class API: StudioControllerAPI {
        let controllerID = UUID(), sessionID = UUID()
        var report: StudioControllerStatus!
        var statusReads = 0
        var submissions: [StudioControllerRequest] = []
        var submitError: Error?
        var submitReply: ((StudioControllerRequest) -> StudioControllerJob)?
        var submitHandler: ((StudioControllerRequest) async throws -> StudioControllerJob)?
        var jobReply: StudioControllerJob?
        var jobReads: [UUID] = []
        var statusHandler: (() async throws -> StudioControllerStatus)?
        func health() async throws -> StudioControllerHealth { .init(api_version: 1, controller_id: controllerID, ok: true) }
        func status() async throws -> StudioControllerStatus {
            statusReads += 1
            if let statusHandler { return try await statusHandler() }; return report
        }
        func submit(_ request: StudioControllerRequest) async throws -> StudioControllerJob {
            submissions.append(request)
            if let submitHandler { return try await submitHandler(request) }
            if let submitError { throw submitError }
            if let submitReply { return submitReply(request) }
            return .init(id: request.id, kind: request.kind, printer_id: request.printer_id, state: .accepted,
                artifact_id: request.artifact_id, parameters: request.parameters, created_at: report.printer!.observed_at,
                expires_at: report.printer!.observed_at.addingTimeInterval(300), result: nil, error: nil)
        }
        func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact { throw StudioControllerError.unavailable }
        func printReviewContract() async throws -> StudioControllerPrintReviewContract { throw StudioControllerError.unavailable }
        func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview { throw StudioControllerError.unavailable }
        func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference,
                                        clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh { throw StudioControllerError.unavailable }
        func printReview(id: UUID) async throws -> StudioControllerPrintReview { throw StudioControllerError.unavailable }
        func job(id: UUID) async throws -> StudioControllerJob {
            jobReads.append(id)
            guard let jobReply, jobReply.id == id else { throw StudioControllerError.unavailable }
            return jobReply
        }
        func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
        func invalidate() {}
    }
}
