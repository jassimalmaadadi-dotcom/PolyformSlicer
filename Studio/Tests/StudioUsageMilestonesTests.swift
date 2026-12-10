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
        XCTAssertEqual(Set(fields.keys), ["schema", "receipt", "platform", "cohortDay", "slice", "localConnection",
                                        "companionConnection", "printStarted", "repeatUse", "active7", "active30"])
        XCTAssertEqual(fields["platform"] as? String, "iphone")
        XCTAssertEqual(fields["slice"] as? Bool, false)
    }
}
