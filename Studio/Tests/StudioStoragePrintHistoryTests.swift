import XCTest
import PrinterFileTransfer
@testable import Studio

@MainActor final class StudioStoragePrintHistoryTests: XCTestCase {
    private func url() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("stored-print-\(UUID())/history.json")
    }
    private func job() throws -> StudioStoragePrintJob {
        StudioStoragePrintJob(id: UUID(), path: try PrinterStoragePath(relativePath: "two-colours.3mf"),
                              fileName: "two-colours.3mf", plateIndex: 2, state: .sending)
    }
    private var binding: StudioStoragePrintHistory.Binding {
        .init(printerSHA256: String(repeating: "a", count: 64), archiveSHA256: String(repeating: "b", count: 64),
              sessionID: UUID(), controllerID: nil, controllerSessionID: nil)
    }
    func testRelaunchRetainsExactFileAndBlocksReplayUntilExplicitCheck() throws {
        let url = url(), original = try job(), subject = StudioStoragePrintHistory(url: url)
        try subject.begin(original, binding: binding)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Fence exists before the caller may publish")
        let restored = StudioStoragePrintHistory(url: url)
        let uncertain = try XCTUnwrap(restored.restoredJob)
        XCTAssertEqual(uncertain.id, original.id); XCTAssertEqual(uncertain.path, original.path)
        XCTAssertEqual(uncertain.plateIndex, 2); XCTAssertEqual(uncertain.state, .uncertain)
        XCTAssertTrue(uncertain.blocks)
        XCTAssertThrowsError(try restored.begin(job(), binding: binding))
        var checked = uncertain; checked.acknowledged = true
        try restored.update(checked, dismissed: true)
        let reopened = StudioStoragePrintHistory(url: url)
        XCTAssertNil(reopened.restoredJob); XCTAssertEqual(reopened.records.count, 1)
        try reopened.begin(job(), binding: binding)
        XCTAssertEqual(reopened.records.count, 2, "Explicit new action has a new ID; old evidence remains")
    }
    func testUnreadableHistoryIsPreservedAndCannotStartNewPrint() throws {
        let url = url(), bytes = Data("unreadable previous record".utf8)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
        let subject = StudioStoragePrintHistory(url: url)
        XCTAssertNotNil(subject.issue)
        XCTAssertThrowsError(try subject.begin(job(), binding: binding))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
    func testOldObservedPrintDoesNotBecomeAHiddenBlockerAfterLaterStart() throws {
        let url = url(), subject = StudioStoragePrintHistory(url: url)
        var previous = try job()
        try subject.begin(previous, binding: binding)
        previous.state = .printing
        try subject.update(previous)
        let pending = try job()
        try subject.begin(pending, binding: binding)
        let restored = StudioStoragePrintHistory(url: url)
        XCTAssertEqual(restored.records.first?.state, "printing", "Keep positive historical evidence")
        XCTAssertEqual(restored.records.filter { $0.job?.blocks == true }.count, 1)
        var checked = try XCTUnwrap(restored.restoredJob)
        XCTAssertEqual(checked.id, pending.id); XCTAssertEqual(checked.state, .uncertain)
        checked.acknowledged = true; try restored.update(checked)
        try restored.begin(job(), binding: binding)
        XCTAssertEqual(restored.records.count, 3, "Prior records remain without inventing an old unresolved send")
    }
    func testStoredPrintBoundsRejectFoldersButRetainSupportedPlate64() throws {
        let original = try job(), subject = StudioStoragePrintHistory(url: nil)
        let lastPlate = StudioStoragePrintJob(id: UUID(), path: original.path, fileName: original.fileName, plateIndex: 64, state: .sending)
        try subject.begin(lastPlate, binding: binding)
        XCTAssertEqual(subject.restoredJob?.plateIndex, 64)
        for (path, name, plate) in [("models/two-colours.3mf", "two-colours.3mf", 1),
                                    ("two-colours.3mf", "another.3mf", 1), ("two-colours.3mf", "two-colours.3mf", 65)] {
            let invalid = StudioStoragePrintJob(id: UUID(), path: try PrinterStoragePath(relativePath: path), fileName: name,
                                                plateIndex: plate, state: .sending)
            XCTAssertThrowsError(try StudioStoragePrintHistory(url: nil).begin(invalid, binding: binding))
        }
    }

    func testPersistenceFailurePreventsCallerFromPublishing() throws {
        let url = url()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent().deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("parent is a file".utf8).write(to: url.deletingLastPathComponent())
        let subject = StudioStoragePrintHistory(url: url)
        var published = false
        do { try subject.begin(job(), binding: binding); published = true } catch {}
        XCTAssertFalse(published); XCTAssertNotNil(subject.issue)
    }
}
