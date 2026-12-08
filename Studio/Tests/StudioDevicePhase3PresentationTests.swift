import XCTest
@testable import Studio

final class StudioDevicePhase3PresentationTests: XCTestCase {
    private func report(_ state: String) throws -> StudioPrinterSnapshot {
        var reducer = StudioPrinterTelemetryReducer()
        var result = try XCTUnwrap(reducer.consume(Data(StudioDeviceUIFixture.monitoring.utf8)))
        result.state = state
        return result
    }

    func testIdleAndFinishedAreDistinctFromFailedUnknownAndStale() throws {
        for state in ["IDLE", "FINISH"] {
            XCTAssertEqual(StudioDevicePresentation.idleHeading(try report(state), isCurrent: true, stopped: false), "Idle")
        }
        XCTAssertEqual(StudioDevicePresentation.idleHeading(try report("FAILED"), isCurrent: true, stopped: false), "Last print failed")
        let unknown = try report("NEW_PROTOCOL_STATE")
        XCTAssertEqual(StudioDevicePresentation.idleHeading(unknown, isCurrent: true, stopped: false), "Printer status")
        XCTAssertNil(StudioDevicePresentation.idleJobText(unknown), "An unknown report cannot establish an idle printer")
        XCTAssertEqual(StudioDevicePresentation.idleHeading(try report("IDLE"), isCurrent: false, stopped: false), "Idle")
        XCTAssertEqual(StudioDevicePresentation.idleHeading(try report("RUNNING"), isCurrent: true, stopped: true), "Stopped")
    }

    func testFullscreenDoesNotMeanWorkspaceExitButRealExitAlwaysStops() {
        XCTAssertFalse(StudioDeviceCameraLifetime.shouldStopOnDisappear(presentingFullScreen: true, workspaceActive: true))
        XCTAssertTrue(StudioDeviceCameraLifetime.shouldStopOnDisappear(presentingFullScreen: true, workspaceActive: false))
        XCTAssertTrue(StudioDeviceCameraLifetime.shouldStopOnDisappear(presentingFullScreen: false, workspaceActive: false))
        XCTAssertTrue(StudioDeviceCameraLifetime.shouldStopOnDisappear(presentingFullScreen: false, workspaceActive: true))
    }
    private let matchingSerial = String(repeating: "a", count: 64)
    private let statusDate = Date(timeIntervalSince1970: 1_793_000_000)
    private func macStatus(state: String = "idle", serial: String? = nil, identity: Bool = true,
                           identitySource: String = "lan_authenticated_mqtt", schema: Int = 1,
                           workerConnected: Bool = true, heartbeat: Double? = 0,
                           observedOffset: TimeInterval = 0, api: Int = 1) -> StudioControllerStatus {
        .init(api_version: api, controller_id: UUID(), session_id: UUID(),
            worker: .init(connected: workerConnected, heartbeat_age_seconds: heartbeat), capabilities: ["print": false],
            printer: .init(id: "selected-test-printer", name: "Same display name", state: state,
                observed_at: statusDate.addingTimeInterval(observedOffset), cloud_connected: nil,
                identity: identity ? .init(schema_version: schema, serial_sha256: serial ?? matchingSerial, source: identitySource) : nil))
    }
    private func presented(_ mac: StudioControllerStatus?, local: StudioPrinterSnapshot? = nil,
                           localFresh: Bool = false, macFresh: Bool = true, savedPrinter: Bool = true) -> StudioDevicePresentation.CurrentPrinterStatus? {
        StudioDevicePresentation.currentPrinterStatus(local: local, localIsFresh: localFresh, controller: mac,
            controllerIsFresh: macFresh, monitoringSerialSHA256: savedPrinter ? matchingSerial : nil, now: statusDate)
    }

    func testPhoneStatusUsesReportedStageAndStateAcrossBothRoutes() throws {
        for (raw, stage, expected) in [("PREPARE", 7, "Heating nozzle"), ("RUNNING", 8, "Calibrating dynamic flow"),
                                      ("RUNNING", 0, "Printing"), ("PAUSE", 7, "Paused"),
                                      ("FINISH", 7, "Finished"), ("IDLE", 7, "Idle"), ("UNKNOWN", 7, "Unknown")] {
            var sample = try report(raw)
            sample.stage = stage
            XCTAssertEqual(StudioPhoneJobStatus.make(current: sample, companion: nil, directPhase: .connected,
                companionPhase: .disconnected, hasRetainedReport: false).title, expected)
        }
        for (state, expected) in [("heating", "Heating"), ("calibrating", "Calibrating"), ("finished", "Finished")] {
            let remote = presented(macStatus(state: state))
            XCTAssertEqual(StudioPhoneJobStatus.make(current: nil, companion: remote, directPhase: .disconnected,
                companionPhase: .connected, hasRetainedReport: true), .init(title: expected, source: .companion))
        }
        XCTAssertEqual(StudioPhoneJobStatus.make(current: nil, companion: nil, directPhase: .stale,
            companionPhase: .disconnected, hasRetainedReport: true).title, "Status out of date")
        XCTAssertEqual(StudioPhoneJobStatus.make(current: nil, companion: nil, directPhase: .disconnected,
            companionPhase: .unavailable, hasRetainedReport: true).title, "Offline")
        XCTAssertEqual(StudioPhoneJobStatus.make(current: nil, companion: nil, directPhase: .disconnected,
            companionPhase: .connected, hasRetainedReport: false).title, "Unknown")
    }

    func testCurrentLocalStatusWinsOverMatchingMacIdle() throws {
        let current = try report("RUNNING")
        let selected = try XCTUnwrap(presented(macStatus(), local: current, localFresh: true))
        XCTAssertEqual(selected.source, .local); XCTAssertEqual(selected.heading, "Printing"); XCTAssertNil(selected.jobText)
    }

    func testFreshMacIdleSupersedesStaleLocalPrintWithoutImportingItsName() throws {
        let stale = try report("RUNNING")
        let mac = macStatus()
        let selected = try XCTUnwrap(presented(mac, local: stale))
        XCTAssertEqual(selected.source, .mac); XCTAssertEqual(selected.heading, "Idle")
        XCTAssertEqual(selected.jobText, "No active print")
        XCTAssertEqual(stale.state, "RUNNING"); XCTAssertEqual(mac.printer?.state, "idle")
        XCTAssertEqual(mac.capabilities["print"], false, "Display does not grant print authority")
    }

    func testUnknownMacStateCannotTurnRetainedTelemetryIntoCurrentIdle() throws {
        for state in ["unknown", "", "future_state", "offline"] {
            XCTAssertNil(presented(macStatus(state: state), local: try report("RUNNING")), state)
        }
        XCTAssertNil(presented(nil, local: try report("RUNNING")))
    }

    func testMismatchedOrMissingIdentityCannotSupplyCurrentMacStatus() throws {
        let stale = try report("RUNNING")
        XCTAssertNil(presented(macStatus(serial: String(repeating: "b", count: 64)), local: stale))
        XCTAssertNil(presented(macStatus(identity: false), local: stale))
        XCTAssertNil(presented(macStatus(identitySource: "saved_selection"), local: stale))
        XCTAssertNil(presented(macStatus(schema: 2), local: stale))
        // A separate Mac mismatch does not erase the current local printer's own report.
        XCTAssertEqual(presented(macStatus(serial: String(repeating: "b", count: 64)), local: stale, localFresh: true)?.source, .local)
    }

    func testStaleStoreProofAndWorkerCannotSupplyCurrentMacStatus() throws {
        let stale = try report("RUNNING")
        XCTAssertNil(presented(macStatus(), local: stale, macFresh: false))
        XCTAssertNil(presented(macStatus(workerConnected: false), local: stale))
        for age in [nil, -1, 16, Double.nan] as [Double?] {
            XCTAssertNil(presented(macStatus(heartbeat: age), local: stale))
        }
    }

    func testExpiredFutureAndUnsupportedReportsRemainUnqualified() {
        XCTAssertNil(presented(macStatus(observedOffset: -31)))
        XCTAssertNil(presented(macStatus(observedOffset: 6)))
        XCTAssertNil(presented(macStatus(api: 2)))
    }

    func testKnownMacPrintStateDoesNotInventJobDetailsFromOldLocalJob() throws {
        let stale = try report("FINISH")
        for (state, heading) in [("running", "Printing"), ("printing", "Printing"), ("paused", "Paused"),
                                 ("preparing", "Preparing"), ("slicing", "Slicing"), ("finished", "Completed"), ("failed", "Print failed")] {
            let selected = try XCTUnwrap(presented(macStatus(state: state), local: stale))
            XCTAssertEqual(selected.source, .mac); XCTAssertEqual(selected.heading, heading); XCTAssertNil(selected.jobText)
        }
    }

    func testMacWithoutSavedLANEndpointStillRequiresSelectedStoreProofAndIdentity() {
        XCTAssertEqual(presented(macStatus(), savedPrinter: false)?.heading, "Idle")
        XCTAssertNil(presented(macStatus(), macFresh: false, savedPrinter: false))
        XCTAssertNil(presented(macStatus(identity: false), savedPrinter: false))
    }

    func testFreshLocalCompletionRetainsOnlyItsReportedLastJobSummary() throws {
        let completed = try report("FINISH")
        let selected = try XCTUnwrap(presented(macStatus(state: "printing"), local: completed, localFresh: true))
        XCTAssertEqual(selected.source, .local); XCTAssertEqual(selected.heading, "Completed")
        XCTAssertEqual(selected.jobText, StudioDevicePresentation.idleJobText(completed))
        XCTAssertTrue(selected.jobText?.contains("Bracket sample") == true)
    }

}
