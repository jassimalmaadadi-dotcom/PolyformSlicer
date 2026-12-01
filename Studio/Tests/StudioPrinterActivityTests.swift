import SwiftUI
import UIKit
import XCTest
@testable import Studio

final class StudioPrinterActivityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000)
    private func snapshot(_ fields: String) throws -> StudioPrinterSnapshot {
        let json = #"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2", "# + fields + "}}"
        var reducer = StudioPrinterTelemetryReducer()
        return try XCTUnwrap(try reducer.consume(Data(json.utf8)))
    }
    private func outcome(_ action: StudioPrintControlAction, _ phase: StudioPrintControlOutcome.Phase,
                         before: StudioPrintControlReport? = nil) -> StudioPrintControlOutcome {
        .init(id: UUID(), action: action, phase: phase, before: before)
    }
    private func make(_ snapshot: StudioPrinterSnapshot?, fresh: Bool = true,
                      outcome: StudioPrintControlOutcome? = nil, remote: StudioPrinterActivity.RemoteMotion? = nil,
                      now: Date? = nil) -> StudioPrinterActivity.State {
        StudioPrinterActivity.make(snapshot: snapshot, isFresh: fresh, outcome: outcome,
                                   remoteMotion: remote, now: now ?? self.now)
    }
    func testFansOnlyShowPositiveReportsAndStaleHidesThem() throws {
        let absent = try snapshot(#""gcode_state":"IDLE""#)
        XCTAssertTrue(make(absent).fanBadges.isEmpty)
        let running = try snapshot(#""gcode_state":"IDLE","cooling_fan_speed":"15""#)
        XCTAssertFalse(make(running).fanBadges.isEmpty)
        XCTAssertTrue(make(running, fresh: false).fanBadges.isEmpty)
        // Not connected: the last known state in plain words, no commentary (owner, 12 Nov 2026).
        XCTAssertEqual(make(running, fresh: false).title, "Idle")
        XCTAssertNil(make(running, fresh: false).detail)
        XCTAssertEqual(make(nil, fresh: false).title, "No status yet")
    }
    /// The Device stage leaves the line out when it would only repeat the job
    /// state; a step, a request or a missing report is never left out.
    func testOnlyThePlainJobStateCountsAsARestatement() throws {
        for state in ["IDLE", "RUNNING", "PAUSE", "FAILED", "FINISH"] {
            XCTAssertTrue(make(try snapshot(#""gcode_state":"# + "\"\(state)\"")).restatesJobState, state)
        }
        XCTAssertFalse(make(try snapshot(#""gcode_state":"RUNNING","stg_cur":13"#)).restatesJobState, "A reported step")
        let idle = try snapshot(#""gcode_state":"IDLE""#)
        // Losing the connection must not bring a line in or move the panel: the last state
        // reads the same as a live one, and the header's dot says it is not live.
        XCTAssertTrue(make(idle, fresh: false).restatesJobState, "The last known state, same as live")
        XCTAssertFalse(make(nil).restatesJobState)
        XCTAssertFalse(make(idle, outcome: outcome(.home, .sending)).restatesJobState, "A request on its way")
        XCTAssertFalse(make(idle, outcome: outcome(.home, .failed("No answer"))).restatesJobState, "A request that failed")
    }
    func testStageRequiresFreshActiveJob() throws {
        let active = try snapshot(#""gcode_state":"RUNNING","stg_cur":13"#)
        let idle = try snapshot(#""gcode_state":"IDLE","stg_cur":13"#)
        XCTAssertEqual(make(active).title, "Homing toolhead")
        XCTAssertNotEqual(make(idle).title, "Homing toolhead")
        XCTAssertNotEqual(make(active, fresh: false).title, "Homing toolhead")
        XCTAssertEqual(make(try snapshot(#""gcode_state":"PAUSE","stg_cur":13"#)).title, "Paused")
    }
    func testRequestsDescribeDeliveryNotMotionAndSettle() throws {
        let snap = try snapshot(#""gcode_state":"IDLE""#)
        XCTAssertEqual(make(snap, outcome: outcome(.home, .sending)).title, "Sending home request")
        XCTAssertEqual(make(snap, outcome: outcome(.jog(.z, millimetres: -10), .sending)).title, "Sending bed move request")
        let jog = outcome(.jog(.x, millimetres: 1), .answered(notice: nil, at: now))
        XCTAssertEqual(make(snap, outcome: jog).title, "Move request delivered")
        XCTAssertEqual(make(snap, outcome: jog, now: now.addingTimeInterval(6)).title, "Idle")
    }
    func testReportedHomingIsDifferentFromAnswer() throws {
        let before = StudioPrintControlReport(try snapshot(#""gcode_state":"IDLE","home_flag":1"#))
        let after = try snapshot(#""gcode_state":"IDLE","home_flag":7"#)
        let command = outcome(.home, .answered(notice: nil, at: now), before: before)
        XCTAssertEqual(make(after, outcome: command).title, "All axes homed")
        let already = outcome(.home, .answered(notice: nil, at: now), before: StudioPrintControlReport(after))
        XCTAssertEqual(make(after, outcome: already).title, "Home request answered")
    }
    func testNoticeFailureAndMissingChangeRemainVisible() throws {
        let snap = try snapshot(#""gcode_state":"IDLE","bed_temper":20,"bed_target_temper":0"#)
        let report = StudioPrintControlReport(snap)
        let failure = outcome(.home, .failed("Connection lost; check printer"))
        XCTAssertEqual(make(snap, outcome: failure, now: now.addingTimeInterval(500)).detail, "Connection lost; check printer")
        let notice = outcome(.bedTemperature(60), .answered(notice: "Printer refused target", at: now))
        XCTAssertEqual(make(snap, outcome: notice, now: now.addingTimeInterval(500)).detail, "Printer refused target")
        let waiting = outcome(.bedTemperature(60), .answered(notice: nil, at: now), before: report)
        XCTAssertEqual(make(snap, outcome: waiting, now: now.addingTimeInterval(31)).title, "Change not reported")
    }
    func testRemoteRequestStatesAndAccessibility() throws {
        let snap = try snapshot(#""gcode_state":"IDLE","cooling_fan_speed":"15""#)
        let params: [String: StudioControllerValue] = ["axis": .string("z"), "distance_mm": .integer(-10)]
        let sending = StudioPrinterActivity.RemoteMotion(kind: .jog, parameters: params, state: nil, isSubmitting: true)
        XCTAssertEqual(make(snap, remote: sending).title, "Sending bed move request")
        let delivered = StudioPrinterActivity.RemoteMotion(kind: .jog, parameters: params, state: .delivered)
        let result = make(snap, remote: delivered)
        XCTAssertEqual(result.title, "Move request delivered")
        XCTAssertTrue(result.accessibilitySummary.contains("Physical movement has not been verified"))
        XCTAssertTrue(result.accessibilitySummary.contains("fan"))
        let long = String(repeating: "Please inspect the printer. ", count: 20)
        let uncertain = StudioPrinterActivity.RemoteMotion(kind: .home, parameters: [:], state: .uncertain, message: long)
        XCTAssertEqual(make(snap, remote: uncertain).detail, long)
        XCTAssertTrue(make(snap, remote: uncertain).accessibilitySummary.contains(long))
    }
    func testFailedRemoteRequestDoesNotClaimNothingWasSent() {
        let failed = StudioPrinterActivity.RemoteMotion(kind: .home, parameters: [:], state: .failed)
        XCTAssertEqual(make(nil, fresh: false, remote: failed).title, "Request failed")
    }
    func testUnknownRemoteAdmissionDoesNotRemainSending() {
        let lost = StudioPrinterActivity.RemoteMotion(kind: .home, parameters: [:], state: nil)
        let state = make(nil, fresh: false, remote: lost)
        XCTAssertEqual(state.title, "Movement outcome unknown")
        XCTAssertFalse(state.busy)
    }
    func testUnverifiedHomeNeverBecomesAnIdleCompletionAfterFiveSeconds() throws {
        let homed = try snapshot(#""gcode_state":"IDLE","home_flag":7"#)
        let absent = try snapshot(#""gcode_state":"IDLE""#)
        for snap in [homed, absent] {
            let request = outcome(.home, .answered(notice: nil, at: now), before: StudioPrintControlReport(snap))
            let state = make(snap, outcome: request, now: now.addingTimeInterval(6))
            XCTAssertEqual(state.title, "Home request answered")
            XCTAssertEqual(state.detail, "Completion not verified")
            XCTAssertFalse(state.busy)
            XCTAssertEqual(make(nil, fresh: false, outcome: request, now: now.addingTimeInterval(6)).detail, "Completion not verified")
        }
    }
    func testPreviousJobStageCannotSurviveIdleOrSameFileRestart() throws {
        var reducer = StudioPrinterTelemetryReducer(), tracker = StudioPrinterActivity.StageTracker()
        func accept(_ json: String) throws -> StudioPrinterActivity.State {
            let data = Data(json.utf8)
            var snap = try XCTUnwrap(try reducer.consume(data))
            let patch = try XCTUnwrap(reducer.latestActivityStage)
            tracker.observe(patch, snapshot: snap)
            snap.stage = tracker.stage
            return make(snap)
        }
        XCTAssertEqual(try accept(#"{"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING","task_id":"one","stg_cur":13,"stg":[13]}}"#).title, "Homing toolhead")
        XCTAssertEqual(try accept(#"{"print":{"command":"push_status","msg":1,"gcode_state":"IDLE"}}"#).title, "Idle")
        XCTAssertEqual(try accept(#"{"print":{"command":"push_status","msg":1,"gcode_state":"RUNNING","task_id":"two"}}"#).title, "Printing")
        XCTAssertEqual(try accept(#"{"print":{"command":"push_status","msg":1,"gcode_state":"RUNNING","stg_cur":13}}"#).title, "Homing toolhead")
        XCTAssertEqual(try accept(#"{"print":{"command":"push_status","msg":1,"gcode_state":"RUNNING","task_id":"three"}}"#).title, "Printing")
    }
    @MainActor func testSharedStatusViewDoesNotClearUnverifiedHomeAtFourSeconds() async throws {
        let snap = try snapshot(#""gcode_state":"IDLE","home_flag":7"#)
        let value = outcome(.home, .answered(notice: nil, at: Date()), before: StudioPrintControlReport(snap))
        let box = ActivityOutcomeBox(value)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 600, height: 300)
        window.rootViewController = UIHostingController(rootView: StudioPrintControlStatusView(
            outcome: Binding(get: { box.outcome }, set: { box.outcome = $0 }),
            report: StudioPrintControlReport(snap), preservesUnverifiedHome: true))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .seconds(4.5))
        XCTAssertEqual(box.outcome?.id, value.id)
        XCTAssertEqual(make(snap, outcome: box.outcome, now: Date()).detail, "Completion not verified")
    }
}

@MainActor private final class ActivityOutcomeBox: ObservableObject {
    @Published var outcome: StudioPrintControlOutcome?
    init(_ outcome: StudioPrintControlOutcome) { self.outcome = outcome }
}
