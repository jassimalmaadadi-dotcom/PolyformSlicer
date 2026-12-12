import Foundation
import XCTest
@testable import Studio

@MainActor final class StudioUsageMilestonesTests: XCTestCase {
    func testOptInOnlyMilestonesAndCohortWindows() throws {
        let identifier = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(identifier, isDirectory: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: identifier))
        defer {
            defaults.removePersistentDomain(forName: identifier)
            try? FileManager.default.removeItem(at: root)
        }
        let epoch = Date(timeIntervalSince1970: 2_000_000_000)
        var date = epoch
        func makeStore() -> StudioUsageMilestones {
            StudioUsageMilestones(directory: root, defaults: defaults, now: { date }, platform: { .iPad })
        }
        let store = makeStore()
        store.recordActivity()
        store.record(.slice)
        XCTAssertNil(store.report)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        store.setEnabled(true)
        let receipt = try XCTUnwrap(store.report?.receipt)
        store.record(.printStarted, startedAt: epoch.addingTimeInterval(-1))
        XCTAssertEqual(store.report?.printStarted, false)
        XCTAssertEqual(store.report?.slice, false)
        store.record(.slice)
        store.record(.localConnection)
        store.record(.localConnection)
        store.record(.companionConnection)
        store.record(.printStarted, startedAt: epoch)
        XCTAssertEqual(store.report?.slice, true)
        XCTAssertEqual(store.report?.localConnection, true)
        XCTAssertEqual(store.report?.companionConnection, true)
        XCTAssertEqual(store.report?.printStarted, true)
        store.recordActivity()
        XCTAssertEqual(store.report?.repeatUse, false)
        date = epoch.addingTimeInterval(7 * 86_400)
        store.recordActivity()
        XCTAssertEqual(store.report?.active7, true)
        XCTAssertEqual(store.report?.active30, false)
        date = epoch.addingTimeInterval(30 * 86_400)
        store.recordActivity()
        XCTAssertEqual(store.report?.active30, true)
        XCTAssertEqual(makeStore().report, store.report)
        store.setEnabled(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("window.json").path))
        store.record(.slice)
        XCTAssertNil(makeStore().report)
        store.setEnabled(true)
        XCTAssertNotEqual(store.report?.receipt, receipt)
        XCTAssertEqual(store.report?.slice, false)
        XCTAssertEqual(store.report?.repeatUse, false)
        date = date.addingTimeInterval(90 * 86_400)
        store.recordActivity()
        XCTAssertNil(store.report)
        XCTAssertFalse(store.enabled)
    }

    func testWireSummaryOmitsLocalTimestampAndIPadOnlySliceFromIPhone() throws {
        let now = Date()
        var phone = StudioUsageWindow(platform: .iPhone, at: now)
        phone.record(.slice, at: now)
        let blob = try JSONEncoder().encode(phone.summary)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: blob) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["schema", "receipt", "platform", "cohortDay", "slice", "sliceAttempt", "computerConnection", "printAttempt", "localConnection",
                                        "companionConnection", "printStarted", "repeatUse", "active7", "active30"])
        XCTAssertEqual(fields["platform"] as? String, "iphone")
        XCTAssertEqual(fields["slice"] as? Bool, false)
    }
}

#if targetEnvironment(simulator)
extension StudioUsageMilestonesTests {
    func testSeparateTrialDoesNotReplayAndWaitsForDeleteAcknowledgement() throws {
        let t = Date(timeIntervalSince1970: 2_000_000_000)
        var trial = StudioUsageSharingTrial()
        XCTAssertNil(try trial.payload(now: t))
        trial.optIn(platform: .iPad, now: t)
        trial.record(.slice, startedAt: t.addingTimeInterval(-1), now: t)
        trial.record(.computerConnection, startedAt: t, now: t)
        trial.record(.printAttempt, startedAt: t, now: t)
        let first = try JSONDecoder().decode(StudioUsageWindow.Summary.self, from: XCTUnwrap(trial.payload(now: t)))
        XCTAssertEqual(first.schema, 3)
        XCTAssertEqual(first.sliceAttempt, false)
        XCTAssertEqual(first.computerConnection, true)
        XCTAssertFalse(first.companionConnection)
        XCTAssertEqual(first.printAttempt, true)
        XCTAssertFalse(first.printStarted)
        XCTAssertNil(try trial.payload(now: t.addingTimeInterval(90 * 86400)))
        trial.optOut()
        XCTAssertNil(try trial.payload(now: t))
        XCTAssertEqual(trial.deleteRequest, ["receipt": first.receipt.uuidString])
        trial.deleted(receipt: UUID())
        trial.optIn(platform: .iPad, now: t)
        XCTAssertNil(try trial.payload(now: t))
        trial.deleted(receipt: first.receipt)
        trial.optIn(platform: .iPad, now: t)
        let second = try JSONDecoder().decode(StudioUsageWindow.Summary.self, from: XCTUnwrap(trial.payload(now: t)))
        XCTAssertNotEqual(first.receipt, second.receipt)
        XCTAssertEqual(second.printAttempt, false)
    }
}
#endif

private actor UsageTestSink {
    var reports: [Data] = []
    func accept(_ data: Data) -> Int {
        reports.append(data)
        return reports.count == 1 ? 503 : 204
    }
}

@MainActor final class StudioUsageSharingTests: XCTestCase {
    private func temporary() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    func testIndependentConsentRetryDedupeRevocationAndRotation() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sink = UsageTestSink()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:18082/api/slicer/usage"))
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let store = StudioUsageSharing(directory: dir, endpoint: url, platform: .iPad, version: "1.1.2",
            now: { time }, send: { _,data in await sink.accept(data) })
        let legacy = StudioUsageMilestones(directory: dir.appendingPathComponent("legacy"),
                                          defaults: UserDefaults(suiteName: UUID().uuidString)!)
        legacy.setEnabled(true)
        legacy.record(.sliceAttempt)
        XCTAssertFalse(store.enabled)
        store.record(.sliceSuccess, startedAt: time)
        await store.flush()
        let before = await sink.reports
        XCTAssertTrue(before.isEmpty)
        store.setEnabled(true)
        store.record(.sliceSuccess, startedAt: time.addingTimeInterval(-1))
        store.record(.sliceAttempt, startedAt: time, key: "a")
        store.record(.sliceAttempt, startedAt: time, key: "a")
        for route in [StudioUsageSharing.Route.direct, .local, .relay, .unknown] {
            let key = "never-send-this.3mf:" + route.rawValue
            store.printOutcome(.printStarted, route: route, jobKey: key, startedAt: time)
            store.printOutcome(.printFailed, route: route, jobKey: key, startedAt: time)
        }
        store.record(.printStarted, startedAt: time)
        await store.flush()
        XCTAssertEqual(store.queuedDays, 1)
        await store.flush()
        XCTAssertEqual(store.queuedDays, 0)
        let retry = await sink.reports
        XCTAssertEqual(retry.count, 2)
        let decoder = JSONDecoder()
        let day = try decoder.decode(StudioUsageSharing.Snapshot.self, from: retry[0])
        XCTAssertEqual(try decoder.decode(StudioUsageSharing.Snapshot.self, from: retry[1]), day)
        XCTAssertEqual(day.counts, ["sliceAttempt":1,"printStarted":4])
        XCTAssertEqual(day.routes, ["direct":1,"relay":1,"unknown":1,"local":1])
        XCTAssertFalse(String(decoding: retry[0], as: UTF8.self).contains("never-send"))
        XCTAssertEqual(Set(try XCTUnwrap(JSONSerialization.jsonObject(with: retry[0]) as? [String:Any]).keys),
                       ["schema","installation","platform","version","day","counts","routes"])
        for _ in 1...37 { time.addTimeInterval(86_400); store.foreground() }
        XCTAssertEqual(store.queuedDays, 7)
        await store.flush()
        let rotated = await sink.reports
        XCTAssertNotEqual(try decoder.decode(StudioUsageSharing.Snapshot.self, from: rotated[2]).installation, day.installation)
        store.setEnabled(false)
        XCTAssertTrue(legacy.enabled)
        XCTAssertEqual(store.queuedDays, 0)
        await store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("counts.json").path))
        let reset = StudioUsageSharing(directory: dir, endpoint: url, platform: .iPad, version: "1.1.2")
        XCTAssertFalse(reset.enabled)
        store.setEnabled(true)
        await store.flush()
        let fresh = await sink.reports
        XCTAssertEqual(fresh.count, 4)
        let reconsent = try decoder.decode(StudioUsageSharing.Snapshot.self, from: fresh[3])
        XCTAssertNotEqual(reconsent.installation, day.installation)
        XCTAssertTrue(reconsent.counts.isEmpty)
        store.setEnabled(false)
        legacy.setEnabled(false)
    }

    func testReleaseChoicesAndOfflineCountsSurviveUpdate() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sink = UsageTestSink()
        let url = try XCTUnwrap(URL(string:"http://127.0.0.1:18082/api/slicer/usage"))
        func install(_ version: String, _ build: String) -> StudioUsageSharing {
            StudioUsageSharing(directory: dir, endpoint: url, platform: .iPhone,
                               version: version, build: build, send: { _,data in await sink.accept(data) })
        }
        var app = install("1.1.2", "100")
        XCTAssertFalse(app.answered)
        app.decline()
        XCTAssertTrue(install("1.1.2","100").answered)
        app = install("1.1.2","101")
        XCTAssertFalse(app.answered)
        XCTAssertFalse(app.enabled)
        app.decline()
        app = install("1.1.3","101")
        XCTAssertFalse(app.answered)
        app.setEnabled(true)
        app.record(.pairAttempt,startedAt:Date())
        app.record(.sliceAttempt,startedAt:Date()) // The phone cannot slice.
        await app.flush()
        XCTAssertEqual(app.queuedDays,1)
        // Give the serial writer a chance to persist the latest activity.
        let path = dir.appendingPathComponent("counts.json")
        for _ in 0..<100 {
            if (try? String(contentsOf:path,encoding:.utf8))?.contains("pairAttempt") == true { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        app = install("1.1.4","102")
        XCTAssertTrue(app.answered)
        XCTAssertTrue(app.enabled)
        XCTAssertEqual(app.queuedDays,1)
        await app.flush()
        let sent = await sink.reports
        XCTAssertEqual(sent.count, 2)
        let first = try JSONDecoder().decode(StudioUsageSharing.Snapshot.self,from:sent[0])
        XCTAssertEqual(first.counts,["pairAttempt":1])
        XCTAssertEqual(first,try JSONDecoder().decode(StudioUsageSharing.Snapshot.self,from:sent[1]))
        app.setEnabled(false)
        app = install("1.1.5","103")
        XCTAssertTrue(app.answered)
        XCTAssertFalse(app.enabled)
        XCTAssertEqual(app.queuedDays,0)
    }

    func testSharingNeverActivatesWithoutBuildConfiguration() {
        let store = StudioUsageSharing(directory: temporary(), endpoint: nil, platform: .iPhone, version: "1.1.2")
        store.setEnabled(true)
        XCTAssertFalse(store.enabled)
        XCTAssertEqual(store.queuedDays, 0)
    }

    #if targetEnvironment(simulator)
    func testRealLoopbackUsageTransport() async throws {
        guard let port = ProcessInfo.processInfo.environment["STUDIO_USAGE_TEST_PORT"].flatMap(UInt16.init), port > 1023 else {
            throw XCTSkip("Requires the local site emulator.")
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/slicer/usage"))
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = StudioUsageSharing(directory: directory, endpoint: url, platform: .iPad, version: "1.1.2")
        client.foreground()
        client.record(.sliceAttempt, startedAt: Date())
        await client.flush()
        XCTAssertFalse(client.hasSent)
        client.setEnabled(true)
        let start = Date()
        for e in [StudioUsageSharing.Event.sliceAttempt,.sliceSuccess,.sliceAttempt,.usbExport,.pairAttempt,.pairSuccess,
                  .reconnectAttempt,.reconnectFailure] { client.record(e, startedAt: start) }
        for route in [StudioUsageSharing.Route.direct,.local,.relay,.unknown] {
            for _ in 0..<2 { client.printOutcome(.printStarted,route:route,jobKey:route.rawValue,startedAt:start) }
        }
        client.printOutcome(.printUnconfirmed, route:.local,jobKey:"timeout",startedAt:start)
        client.printOutcome(.printFailed, route:.direct,jobKey:"declined",startedAt:start)
        await client.flush()
        XCTAssertTrue(client.hasSent)
        XCTAssertEqual(client.queuedDays, 0)
        client.record(.usbExport,startedAt:start)
        client.setEnabled(false)
        await client.flush()
        XCTAssertEqual(client.queuedDays, 0)
    }
    #endif
}

/// Optional bridge between the normal offline workflow fixtures and an isolated
/// site test. Never forwards to the app singleton or a configured service.
@MainActor enum StudioUsageFlowTest {
    static func begin() -> StudioUsageSharing? {
        #if targetEnvironment(simulator)
        if let port = ProcessInfo.processInfo.environment["STUDIO_USAGE_FLOW_PORT"].flatMap(UInt16.init), port > 1023,
           let url = URL(string: "http://127.0.0.1:\(port)/api/slicer/usage") {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let client = StudioUsageSharing(directory: directory, endpoint: url, platform: .iPad, version: "1.1.2")
            client.setEnabled(true)
            return client
        }
        #endif
        return nil
    }

    static func finish(_ client: StudioUsageSharing?) async {
        guard let client else { return }
        await client.flush()
        XCTAssertTrue(client.hasSent)
        XCTAssertEqual(client.queuedDays, 0)
        client.setEnabled(false)
    }
}
