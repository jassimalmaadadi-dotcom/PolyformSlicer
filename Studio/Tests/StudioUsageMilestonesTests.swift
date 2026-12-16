import Foundation
import XCTest
@testable import Studio

@MainActor final class StudioUsageMilestonesTests: XCTestCase {
    func testLegacyConsentIsErasedWithoutGrantOrBackfill() async throws {
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        let legacy = root.appendingPathComponent("UsageMilestones/window.json")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        defaults.set(true, forKey: "studio.usageMilestones.consent")
        try Data(#"{"summary":{"schema":2,"printStarted":true,"sliceAttempt":true}}"#.utf8).write(to: legacy)
        let prefs = StudioUsagePreferences(defaults: defaults, legacyFile: legacy)
        let sink = UsageTestSink()
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:18082/api/slicer/usage"))
        let dir = root.appendingPathComponent("UsageSharingV1")
        func launch() -> StudioUsageSharing {
            StudioUsageSharing(directory: dir, endpoint: endpoint, platform: .iPad, version: "1.1.4",
                               preferences: prefs, send: { _, data in await sink.accept(data) })
        }
        var app = launch()
        XCTAssertFalse(app.enabled)
        XCTAssertFalse(app.answered)
        XCTAssertNil(defaults.object(forKey: "studio.usageMilestones.consent"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        app = launch()
        XCTAssertFalse(app.legacyRemovalPending)
        app.foreground()
        app.record(.sliceAttempt, startedAt: Date())
        await app.flush()
        let before = await sink.reports
        XCTAssertTrue(before.isEmpty)
        let beforeConsent = Date().addingTimeInterval(-1)
        app.setEnabled(true)
        app.record(.sliceSuccess, startedAt: beforeConsent)
        app.printOutcome(.printStarted, route: .relay, jobKey: "old", startedAt: beforeConsent)
        await app.flush()
        let reports = await sink.reports
        XCTAssertEqual(reports.count, 1)
        let day = try JSONDecoder().decode(StudioUsageSharing.Snapshot.self, from: XCTUnwrap(reports.first))
        XCTAssertTrue(day.counts.isEmpty)
        XCTAssertTrue(day.routes.isEmpty)
        app.setEnabled(false)
    }

    func testLegacyCleanupRetriesWithoutSharingConfiguration() throws {
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("window.json")
        // A directory in place of the record must never be recursively removed.
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        defaults.set(true, forKey: "studio.usageMilestones.consent")
        let prefs = StudioUsagePreferences(defaults: defaults, legacyFile: file)
        let app = StudioUsageSharing(directory: root.appendingPathComponent("Sharing"), endpoint: nil,
                                     platform: .iPhone, version: "1.1.4", preferences: prefs)
        XCTAssertTrue(app.legacyRemovalPending)
        XCTAssertNil(defaults.object(forKey: "studio.usageMilestones.consent"))
        try FileManager.default.removeItem(at: file)
        try Data("unreadable legacy data".utf8).write(to: file)
        app.eraseLegacyUsage()
        XCTAssertFalse(app.legacyRemovalPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(app.enabled)
        XCTAssertFalse(app.available)
    }
}

private actor UsageDeliveryGate {
    private var reply: CheckedContinuation<Int, Never>?
    func hold() async -> Int {
        await withCheckedContinuation { reply = $0 }
    }
    func waitForRequest() async throws {
        for _ in 0..<100 where reply == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(reply)
    }
    func release() { reply?.resume(returning: 204) }
}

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

    func testPrintStagesReasonsAndRetriesSendOnlyDailyCounts() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sink = UsageTestSink()
        let time = Date()
        let app = StudioUsageSharing(directory: dir, endpoint: URL(string: "https://example.invalid"),
            platform: .iPhone, version: "1.1.5", now: { time }, send: { _, data in await sink.accept(data) })
        app.setEnabled(true)
        defer { app.setEnabled(false) }
        let key = "private-file.3mf"
        let failures: [StudioUsageSharing.PrintMetric] = [.printPreflightFailed, .printTransferFailed,
                                                          .printCommandFailed, .printPrinterFailed]
        let uncertain: [StudioUsageSharing.PrintMetric] = [.printPaused, .printConnectionLost, .printTimeout]
        for _ in 0..<2 {
            for metric in [StudioUsageSharing.PrintMetric.printAttempt, .printUploaded, .printAccepted] {
                app.printMilestone(metric, jobKey: key, startedAt: time)
            }
            for reason in failures + uncertain {
                let event: StudioUsageSharing.Event = failures.contains(reason) ? .printFailed : .printUnconfirmed
                app.printOutcome(event, route: .relay, jobKey: reason.rawValue, startedAt: time, reason: reason)
                app.printOutcome(.printStarted, route: .direct, jobKey: reason.rawValue, startedAt: time)
                app.printMilestone(reason, jobKey: "invalid", startedAt: time)
            }
        }
        app.printMilestone(.printAttempt, jobKey: "second", startedAt: time)
        app.printMilestone(.printAttempt, jobKey: "", startedAt: time)
        app.printMilestone(.printAttempt, jobKey: "future", startedAt: time.addingTimeInterval(1))
        app.printMilestone(.printRecovered, jobKey: key, startedAt: time)
        app.printOutcome(.printStarted, route: .local, jobKey: key, startedAt: time, reason: .printRecovered)
        app.printOutcome(.printFailed, route: .local, jobKey: "f", startedAt: time, reason: .printTimeout)
        app.printOutcome(.printUnconfirmed, route: .direct, jobKey: "u", startedAt: time, reason: .printTransferFailed)
        for job in [key, "f", "second", "missing"] { app.recoverPrintStart(jobKey: job, startedAt: time) }
        await app.flush()
        XCTAssertEqual(app.queuedDays, 1)
        XCTAssertNotNil(app.issue)
        await app.flush()
        XCTAssertEqual(app.queuedDays, 0)
        let sent = await sink.reports
        let data = try XCTUnwrap(sent.first)
        let report = try JSONDecoder().decode(StudioUsageSharing.Snapshot.self, from: data)
        XCTAssertEqual(report.schema, 2)
        XCTAssertEqual(report.counts, ["printAttempt": 2, "printUploaded": 1, "printAccepted": 1,
            "printStarted": 1, "printFailed": 5, "printUnconfirmed": 4,
            "printPreflightFailed": 1, "printTransferFailed": 1, "printCommandFailed": 1, "printPrinterFailed": 1,
            "printPaused": 1, "printConnectionLost": 1, "printTimeout": 1])
        XCTAssertEqual(report.routes, ["local": 1])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(key))
        XCTAssertEqual(Set(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys),
                       ["schema", "installation", "platform", "version", "day", "counts", "routes"])
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(report, try JSONDecoder().decode(StudioUsageSharing.Snapshot.self, from: XCTUnwrap(sent.last)))
    }

    func testLateConfirmationUsesOriginalReportAcrossRestartsAndRotation() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sink = UsageTestSink()
        let key = "private-job-id"
        var time = Date(timeIntervalSince1970: 21_000 * 86_400)
        func launch(_ version: String) -> StudioUsageSharing {
            StudioUsageSharing(directory: dir, endpoint: URL(string: "https://example.invalid"),
                platform: .iPad, version: version, now: { time }, send: { _, data in await sink.accept(data) })
        }
        func waitForSave(_ count: String) async throws {
            for _ in 0..<100 {
                if let data = try? Data(contentsOf: dir.appendingPathComponent("counts.json")),
                   let saved = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                   (saved["pending"] as? [Int])?.isEmpty == true, String(decoding: data, as: UTF8.self).contains(count) {
                    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(key))
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Usage writer did not finish saving " + count)
        }
        var app = launch("1.1.5")
        app.setEnabled(true)
        defer { app.setEnabled(false) }
        time.addTimeInterval(28 * 86_400)
        let start = time
        app.printMilestone(.printAttempt, jobKey: key, startedAt: start)
        time.addTimeInterval(86_400)
        app.printOutcome(.printUnconfirmed, route: .relay, jobKey: key, startedAt: start)
        await app.flush() // First report fails once.
        await app.flush()
        await app.flush()
        try await waitForSave("printUnconfirmed")
        let original = await sink.reports
        let decoder = JSONDecoder()
        let old = try decoder.decode(StudioUsageSharing.Snapshot.self, from: XCTUnwrap(original.last))
        XCTAssertEqual(old.schema, 1)
        XCTAssertEqual(old.day, 21_029)
        XCTAssertEqual(old.counts, ["printUnconfirmed": 1])
        time.addTimeInterval(86_400)
        app = launch("1.1.6")
        app.foreground()
        app.printMilestone(.printAttempt, jobKey: key, startedAt: start)
        app.printOutcome(.printStarted, route: .direct, jobKey: key, startedAt: start)
        for _ in 0..<2 { app.recoverPrintStart(jobKey: key, startedAt: start) }
        XCTAssertEqual(app.queuedDays, 2)
        await app.flush()
        await app.flush()
        try await waitForSave("printRecovered")
        let sent = await sink.reports
        let corrected = try decoder.decode(StudioUsageSharing.Snapshot.self, from: XCTUnwrap(sent.dropLast().last))
        XCTAssertEqual(corrected.schema, 2)
        XCTAssertEqual(corrected.day, old.day)
        XCTAssertEqual(corrected.installation, old.installation)
        XCTAssertEqual(corrected.version, old.version)
        XCTAssertEqual(corrected.counts, ["printUnconfirmed": 1, "printStarted": 1, "printRecovered": 1])
        XCTAssertEqual(corrected.routes, ["relay": 1])
        let today = try decoder.decode(StudioUsageSharing.Snapshot.self, from: XCTUnwrap(sent.last))
        XCTAssertNotEqual(today.installation, old.installation)
        XCTAssertEqual(today.schema, 1)
        XCTAssertTrue(today.counts.isEmpty)
        app = launch("1.1.6")
        XCTAssertTrue(app.enabled)
        app.recoverPrintStart(jobKey: key, startedAt: start)
        app.printOutcome(.printFailed, route: .local, jobKey: key, startedAt: start)
        XCTAssertEqual(app.queuedDays, 0)
    }

    func testOlderAcknowledgementCannotClearRecoveryAndExpiredOrRevokedJobsStayOut() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sink = UsageTestSink()
        let gate = UsageDeliveryGate()
        let start = Date(timeIntervalSince1970: 21_000 * 86_400)
        var time = start
        let app = StudioUsageSharing(directory: dir, endpoint: URL(string: "https://example.invalid"),
            platform: .iPhone, version: "1.1.5", now: { time }, send: { _, data in
                if await sink.accept(data) == 503 { return await gate.hold() }
                return 204
            })
        app.setEnabled(true)
        defer { app.setEnabled(false) }
        for key in ["recover", "expire"] {
            app.printOutcome(.printUnconfirmed, route: .direct, jobKey: key, startedAt: start, reason: .printTimeout)
        }
        let delivery = Task { await app.flush() }
        try await gate.waitForRequest()
        time.addTimeInterval(6 * 86_400)
        app.recoverPrintStart(jobKey: "recover", startedAt: start)
        await gate.release()
        await delivery.value
        XCTAssertEqual(app.queuedDays, 1)
        await app.flush()
        let reports = await sink.reports
        let report = try JSONDecoder().decode(StudioUsageSharing.Snapshot.self, from: XCTUnwrap(reports.last))
        XCTAssertEqual(report.counts, ["printUnconfirmed": 2, "printTimeout": 2, "printStarted": 1, "printRecovered": 1])
        XCTAssertEqual(report.routes, ["direct": 1])
        time.addTimeInterval(86_400)
        app.recoverPrintStart(jobKey: "expire", startedAt: start)
        app.printOutcome(.printStarted, route: .direct, jobKey: "expire", startedAt: start)
        XCTAssertEqual(app.queuedDays, 0)
        let old = time
        app.printOutcome(.printUnconfirmed, route: .direct, jobKey: "revoked", startedAt: old)
        app.setEnabled(false)
        time.addTimeInterval(1)
        app.setEnabled(true)
        app.recoverPrintStart(jobKey: "revoked", startedAt: old)
        app.printMilestone(.printAccepted, jobKey: "revoked", startedAt: old)
        app.printOutcome(.printFailed, route: .local, jobKey: "revoked", startedAt: old, reason: .printCommandFailed)
        await app.flush()
        let fresh = await sink.reports
        XCTAssertTrue(try JSONDecoder().decode(StudioUsageSharing.Snapshot.self, from: XCTUnwrap(fresh.last)).counts.isEmpty)
    }

    func testDailyLimitKeepsReasonsRoutesAndRecoveryAtomic() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sink = UsageTestSink()
        let now = Date()
        let app = StudioUsageSharing(directory: dir, endpoint: URL(string: "https://example.invalid"),
            platform: .iPad, version: "1.1.5", now: { now }, send: { _, data in await sink.accept(data) })
        app.setEnabled(true)
        defer { app.setEnabled(false) }
        app.printOutcome(.printUnconfirmed, route: .relay, jobKey: "pending", startedAt: now)
        for i in 0..<500 {
            app.printOutcome(.printStarted, route: .local, jobKey: "start-\(i)", startedAt: now)
            app.printOutcome(.printFailed, route: .local, jobKey: "fail-\(i)", startedAt: now, reason: .printPreflightFailed)
        }
        app.printOutcome(.printFailed, route: .local, jobKey: "extra", startedAt: now, reason: .printTransferFailed)
        app.recoverPrintStart(jobKey: "pending", startedAt: now)
        XCTAssertNotNil(app.issue)
        // Fill the remaining fingerprint slots. Existing jobs can still
        // progress, and overflow cannot evict the oldest job or bypass dedup.
        for i in 0..<23 { app.printMilestone(.printAttempt, jobKey: "attempt-\(i)", startedAt: now) }
        for _ in 0..<2 {
            app.printMilestone(.printAttempt, jobKey: "overflow", startedAt: now)
            app.record(.sliceAttempt, startedAt: now, key: "overflow")
            app.printMilestone(.printUploaded, jobKey: "attempt-0", startedAt: now)
            app.printOutcome(.printUnconfirmed, route: .relay, jobKey: "pending", startedAt: now)
        }
        await app.flush()
        let sent = await sink.reports
        let report = try JSONDecoder().decode(StudioUsageSharing.Snapshot.self, from: XCTUnwrap(sent.first))
        XCTAssertEqual(report.counts, ["printStarted": 500, "printFailed": 500, "printPreflightFailed": 500,
                                      "printUnconfirmed": 1, "printAttempt": 23, "printUploaded": 1])
        XCTAssertEqual(report.routes, ["local": 500])
    }

    func testIndependentConsentRetryDedupeRevocationAndRotation() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sink = UsageTestSink()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:18082/api/slicer/usage"))
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let store = StudioUsageSharing(directory: dir, endpoint: url, platform: .iPad, version: "1.1.2",
            now: { time }, send: { _,data in await sink.accept(data) })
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
        app.decline() // Opening and cancelling the Settings confirmation preserves explicit Off.
        app = install("1.1.5","103")
        XCTAssertTrue(app.answered)
        XCTAssertFalse(app.enabled)
        XCTAssertEqual(app.queuedDays,0)
    }

    func testFailedAcceptanceSuppressesReopeningAndAllowsRetry() async throws {
        let path = temporary()
        defer { try? FileManager.default.removeItem(at: path) }
        // A regular file blocks both queue cleanup and decision persistence.
        try Data([0]).write(to: path)
        let sink = UsageTestSink()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:18082/api/slicer/usage"))
        let app = StudioUsageSharing(directory: path, endpoint: url, platform: .iPad, version: "1.1.4",
                                     send: { _, data in await sink.accept(data) })
        XCTAssertFalse(app.answered)
        app.setEnabled(true)
        XCTAssertTrue(app.answered)
        XCTAssertFalse(app.enabled)
        XCTAssertTrue(app.removalPending)
        XCTAssertNotNil(app.issue)
        app.foreground()
        await app.flush()
        let before = await sink.reports
        XCTAssertTrue(before.isEmpty)
        try FileManager.default.removeItem(at: path)
        app.setEnabled(false)
        XCTAssertFalse(app.enabled)
        XCTAssertFalse(app.removalPending)
        XCTAssertTrue(app.answered)
        app.setEnabled(true)
        XCTAssertTrue(app.enabled)
        XCTAssertNil(app.issue)
        app.setEnabled(false)
    }

    func testPendingRevocationBlocksRestoredFilesAndRetriesDeletion() async throws {
        let root = temporary()
        let files = FileManager.default
        let prefs = StudioUsagePreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent)),
                                           legacyFile: root.appendingPathComponent("window.json"))
        defer {
            prefs.defaults.removePersistentDomain(forName: root.lastPathComponent)
            try? files.removeItem(at: root)
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:18082/api/slicer/usage"))
        let dir = root.appendingPathComponent("sharing")
        let saved = root.appendingPathComponent("saved")
        func launch() -> StudioUsageSharing {
            StudioUsageSharing(directory: dir, endpoint: url, platform: .iPad, version: "1.1.4", preferences: prefs,
                               send: { _, _ in XCTFail("Revoked data must never be sent"); return 204 })
        }
        var app = launch()
        app.setEnabled(true)
        XCTAssertTrue(app.enabled)
        // Simulate storage becoming inaccessible, then reappearing on restart.
        try files.moveItem(at: dir, to: saved)
        try Data([0]).write(to: dir)
        app.setEnabled(false)
        XCTAssertFalse(app.enabled)
        XCTAssertTrue(app.removalPending)
        XCTAssertTrue(prefs.revocationPending)
        XCTAssertEqual(app.queuedDays, 0)
        try files.removeItem(at: dir)
        try files.moveItem(at: saved, to: dir)
        app = launch()
        app.foreground()
        await app.flush()
        XCTAssertTrue(app.answered)
        XCTAssertFalse(app.enabled)
        XCTAssertFalse(app.removalPending)
        XCTAssertFalse(prefs.revocationPending)
        XCTAssertFalse(files.fileExists(atPath: dir.appendingPathComponent("sharing-enabled-v1").path))
        XCTAssertFalse(files.fileExists(atPath: dir.appendingPathComponent("counts.json").path))
    }

    func testInvalidOrIncompleteConsentNeverSends() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:18082/api/slicer/usage"))
        let sink = UsageTestSink()
        func launch() -> StudioUsageSharing {
            StudioUsageSharing(directory: dir, endpoint: url, platform: .iPad, version: "1.1.4",
                               send: { _, data in await sink.accept(data) })
        }
        let app = launch()
        app.setEnabled(true)
        let valid = try Data(contentsOf: dir.appendingPathComponent("counts.json"))
        app.setEnabled(false)
        try valid.write(to: dir.appendingPathComponent("counts.json"))
        let marker = dir.appendingPathComponent("sharing-enabled-v1")
        for missing in ["marker", "decision", "counts"] {
            if missing == "decision" {
                try Data([1]).write(to: marker)
                try Data("later:1.1.4/0".utf8).write(to: dir.appendingPathComponent("invitation-answered-v1"))
            } else if missing == "counts" {
                try Data("chosen".utf8).write(to: dir.appendingPathComponent("invitation-answered-v1"))
                try Data("broken".utf8).write(to: dir.appendingPathComponent("counts.json"))
            }
            let reopened = launch()
            XCTAssertFalse(reopened.enabled, missing)
            reopened.foreground()
            await reopened.flush()
            XCTAssertEqual(reopened.queuedDays, 0)
        }
        let reports = await sink.reports
        XCTAssertTrue(reports.isEmpty)
    }

    func testLateResponseCannotAcknowledgeNewConsent() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:18082/api/slicer/usage"))
        let gate = UsageDeliveryGate()
        let app = StudioUsageSharing(directory: dir, endpoint: url, platform: .iPad, version: "1.1.4",
                                     send: { _, _ in await gate.hold() })
        app.setEnabled(true)
        let delivery = Task { await app.flush() }
        try await gate.waitForRequest()
        app.setEnabled(false)
        app.setEnabled(true)
        await gate.release()
        await delivery.value
        XCTAssertFalse(app.hasSent)
        XCTAssertEqual(app.queuedDays, 1)
        app.setEnabled(false)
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
