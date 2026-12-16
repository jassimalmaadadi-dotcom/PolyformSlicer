import XCTest
@testable import Studio

/// Print alerts (notifications-live-activity.md §2.1, §4.1): which reports
/// make an alert, once, and what it says.
final class StudioPrintAlertsTests: XCTestCase {
    @MainActor
    func testRemoteDisableStaysPendingWithoutTheMacAndDoesNotClaimSuccess() {
        let suite = "studio-push-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let alerts = StudioPrintAlerts(defaults: defaults, center: nil)
        alerts.setEnabled(true)
        alerts.setRemoteEnabled(true)
        XCTAssertTrue(alerts.remoteEnabled)
        XCTAssertEqual(alerts.remoteStatus, "Remote alerts need Companion setup.")
        alerts.setRemoteEnabled(false)
        XCTAssertFalse(alerts.remoteEnabled)
        XCTAssertTrue(alerts.showsRemoteStatus)
        XCTAssertTrue(alerts.remoteStatus.contains("finish turning remote alerts off"))
        XCTAssertTrue(defaults.bool(forKey: "printAlerts.remoteDisablePending"))
    }
    private func report(_ state: String, job: String? = "Benchy", file: String? = "native-1.gcode.3mf", stage: Int? = nil,
                        error: Int? = nil, hms: [StudioPrinterHMS] = []) -> StudioPrinterSnapshot {
        var snapshot = StudioPrinterSnapshot()
        snapshot.state = state; snapshot.jobName = job; snapshot.gcodeFile = file; snapshot.stage = stage
        snapshot.printError = error; snapshot.hms = hms; snapshot.printerName = "JAJM H2C"
        return snapshot
    }

    func testAPrintSeenRunningIsAnnouncedOnceWhenItFinishes() {
        var detector = StudioPrintEventDetector()
        let running = report("RUNNING"), finished = report("FINISH")
        XCTAssertEqual(detector.consume(nil, running), [])
        XCTAssertEqual(detector.consume(running, running), [], "A repeated report is not an event")
        XCTAssertEqual(detector.consume(running, finished), [.finished])
        XCTAssertEqual(detector.consume(finished, finished), [], "Announced once")
        XCTAssertEqual(detector.consume(nil, finished), [], "Not again after reconnecting")
    }

    func testAnOldResultReadAfterConnectingIsNotAnnounced() {
        var detector = StudioPrintEventDetector()
        XCTAssertEqual(detector.consume(nil, report("FINISH")), [], "Studio never saw this print running")
        XCTAssertEqual(detector.consume(nil, report("FAILED", error: 0x0300_8003)), [])
    }

    func testAPrintSeenBeforeARelaunchIsAnnouncedAfterIt() {
        var first = StudioPrintEventDetector()
        _ = first.consume(nil, report("RUNNING"))
        // Studio relaunches with what it remembered, then reconnects to the result.
        var later = StudioPrintEventDetector(active: first.active, announced: first.announced)
        XCTAssertEqual(later.consume(nil, report("FAILED", error: 0x0300_8003)), [.failed(error: "0300-8003")])
    }

    func testPausesRunoutAndNewNoticesFireOnTheChange() {
        var detector = StudioPrintEventDetector()
        let running = report("RUNNING"), paused = report("PAUSE", stage: 16)
        _ = detector.consume(nil, running)
        XCTAssertEqual(detector.consume(running, paused), [.paused(reason: "Paused by the user")])
        XCTAssertEqual(detector.consume(paused, paused), [])
        let resumed = report("RUNNING")
        XCTAssertEqual(detector.consume(paused, resumed), [])
        let runout = report("PAUSE", stage: 6)
        XCTAssertEqual(detector.consume(resumed, runout), [.runout], "Runout, not a plain pause")
        XCTAssertEqual(detector.consume(runout, runout), [])

        let serious = StudioPrinterHMS(attr: 0x0300_0100, code: 0x0002_0007), info = StudioPrinterHMS(attr: 0x0300_0100, code: 0x0004_0001)
        let muted = StudioPrinterHMS(attr: 0x0500_0200, code: 0x0003_000A)
        let other = StudioPrinterHMS(attr: 0x0500_0200, code: 0x0003_000B)
        XCTAssertEqual(detector.consume(nil, report("RUNNING", hms: [serious])), [], "The first report after connecting sets the baseline")
        XCTAssertEqual(detector.consume(report("RUNNING"), report("RUNNING", hms: [serious, info])), [.attention(serious)],
                       "New serious notices alert; info notices don't")
        XCTAssertEqual(detector.consume(report("RUNNING", hms: [serious]), report("RUNNING", hms: [serious])), [])
        XCTAssertEqual(detector.consume(report("RUNNING"), report("RUNNING", hms: [muted, other])), [.attention(other)])
    }

    func testOnlyVerifiedH2CCancellationAndInternalNoticesChangeLocalNotifications() {
        let cancelled = report("FAILED", error: 0x0300_400C)
        let result = StudioPrintEvent.failed(error: "0300-400C")
        XCTAssertEqual(StudioPrintAlertContent.visible(result, snapshot: cancelled, job: nil, dictionary: .bundled),
                       .init(title: "Print cancelled", body: "Your print was cancelled."))
        XCTAssertEqual(StudioPrintAlertContent.visible(result, snapshot: cancelled, job: nil, dictionary: .unavailable)?.title, "Print failed")
        for code: UInt32 in [0x0002_0005, 0x0002_0006] {
            let internalNotice = StudioPrintEvent.attention(.init(attr: 0x0500_0600, code: code))
            XCTAssertNil(StudioPrintAlertContent.visible(internalNotice, snapshot: cancelled, job: nil, dictionary: .bundled))
            XCTAssertNotNil(StudioPrintAlertContent.visible(internalNotice, snapshot: cancelled, job: nil, dictionary: .unavailable))
        }
        for notice in [StudioPrinterHMS(attr: 0x0700_F400, code: 0x0002_0001), .init(attr: 0x0500_0600, code: 0x0002_FFFF)] {
            XCTAssertNotNil(StudioPrintAlertContent.visible(.attention(notice), snapshot: cancelled, job: nil, dictionary: .bundled))
        }
    }

    func testAlertWordsNameThePrintOnlyWhenAllowedAndNeverClaimAnUnseenFinish() {
        let finished = StudioPrintAlertContent.make(.finished, job: "Benchy", printer: "JAJM H2C")
        XCTAssertEqual(finished, .init(title: "Print finished", body: "Benchy finished on JAJM H2C."))
        XCTAssertEqual(StudioPrintAlertContent.make(.failed(error: "0300-8003"), job: nil, printer: nil).body,
                       "Your print stopped with error 0300-8003. Open Polyform Slicer for details.")
        XCTAssertEqual(StudioPrintAlertContent.make(.runout, job: "Benchy", printer: nil).title, "Filament ran out")
        let notice = StudioPrintAlertContent.make(.attention(StudioPrinterHMS(attr: 0x0300_0100, code: 0x0002_0007)), job: nil, printer: nil,
                                                  notice: "The nozzle is clogged.")
        XCTAssertEqual(notice.body, "The nozzle is clogged. Open Polyform Slicer for details.")
        let reminder = StudioPrintAlertContent.reminder(job: "Benchy")
        XCTAssertTrue(reminder.body.contains("expected to finish"))
        XCTAssertFalse(reminder.title.contains("finished"), "A reminder is an estimate, not a result")
    }

    @MainActor
    func testAlertsStayOffUntilTurnedOnAndRememberPrints() {
        let defaults = UserDefaults(suiteName: "StudioPrintAlertsTests-" + UUID().uuidString)!
        let alerts = StudioPrintAlerts(defaults: defaults, center: nil)
        XCTAssertFalse(alerts.enabled, "Off until the owner turns them on")
        alerts.receive(report("RUNNING"))
        XCTAssertEqual(defaults.stringArray(forKey: "printAlerts.active"), ["native-1.gcode.3mf|Benchy"],
                       "Seen prints are remembered across launches")
        alerts.setEnabled(true)
        XCTAssertTrue(alerts.enabled)
        // No print running: the connection closes at once, as before.
        final class Count { var value = 0 }
        let closed = Count()
        alerts.leaveScreen { closed.value += 1 }
        XCTAssertEqual(closed.value, 1)
        alerts.returnToScreen()
        XCTAssertEqual(closed.value, 1, "Coming back never closes it again")
        alerts.setEnabled(false)
        XCTAssertFalse(alerts.enabled)
    }

    @MainActor
    func testChangingTelemetryPersistsOnlyChangedAlertMemory() {
        let suite = "StudioPrintAlertsPersistenceTests-" + UUID().uuidString
        let defaults = PrintAlertRecordingDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let activeKey = "printAlerts.active", announcedKey = "printAlerts.announced"
        let identity = "native-1.gcode.3mf|Benchy"
        let alerts = StudioPrintAlerts(defaults: defaults, center: nil)

        // First-use initialization still creates the two empty memories.
        alerts.receive(report("IDLE", job: nil, file: nil))
        XCTAssertEqual(defaults.writtenKeys, [activeKey, announcedKey])
        defaults.writtenKeys.removeAll()
        alerts.receive(report("RUNNING"))
        XCTAssertEqual(defaults.writtenKeys, [activeKey])
        XCTAssertEqual(defaults.stringArray(forKey: activeKey), [identity])
        defaults.writtenKeys.removeAll()

        // These are distinct snapshots, so the upstream snapshot deduplicator
        // cannot hide the alert store's persistence behavior.
        for index in 0..<20 {
            var snapshot = report("RUNNING")
            snapshot.progress = Double(index)
            snapshot.bedTemperature = 50 + Double(index % 2)
            alerts.receive(snapshot)
        }
        alerts.receive(nil)
        alerts.receive(report("RUNNING"))
        XCTAssertTrue(defaults.writtenKeys.isEmpty,
                      "Telemetry and reconnect baselines must not rewrite unchanged job memory")

        // A real terminal transition still persists exactly the changed key.
        alerts.receive(report("FINISH"))
        XCTAssertEqual(defaults.writtenKeys, [announcedKey])
        XCTAssertEqual(defaults.stringArray(forKey: announcedKey), [identity])
        defaults.writtenKeys.removeAll()
        alerts.receive(report("FINISH"))
        XCTAssertTrue(defaults.writtenKeys.isEmpty)

        // Restored identities suppress repeated writes, but do not prevent a
        // later job from being remembered and its result from being persisted.
        let relaunched = StudioPrintAlerts(defaults: defaults, center: nil)
        relaunched.receive(report("FINISH"))
        XCTAssertTrue(defaults.writtenKeys.isEmpty)
        relaunched.receive(report("RUNNING", job: "Bracket", file: "native-2.gcode.3mf"))
        XCTAssertEqual(defaults.writtenKeys, [activeKey])
        defaults.writtenKeys.removeAll()
        relaunched.receive(report("FAILED", job: "Bracket", file: "native-2.gcode.3mf"))
        XCTAssertEqual(defaults.writtenKeys, [announcedKey])
        XCTAssertEqual(defaults.stringArray(forKey: announcedKey),
                       [identity, "native-2.gcode.3mf|Bracket"])
    }

}


/// Counts actual persistence calls, independent of OS defaults-notification
/// coalescing. Used only by the main-actor test with an isolated suite.
private final class PrintAlertRecordingDefaults: UserDefaults, @unchecked Sendable {
    var writtenKeys: [String] = []
    override func set(_ value: Any?, forKey defaultName: String) {
        writtenKeys.append(defaultName)
        super.set(value, forKey: defaultName)
    }
}
