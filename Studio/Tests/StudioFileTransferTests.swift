import XCTest
import CryptoKit
@testable import Studio

@MainActor final class StudioFileTransferTests: XCTestCase {
    private let background = StudioBackgroundActivity(begin: { _, _ in .invalid }, end: { _ in })
    private func fixture() throws -> (URL, StudioPrintPackage) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("file-transfer-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("slice.gcode.3mf"), data = Data("offline package".utf8)
        try data.write(to: url)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let source = String(repeating: "a", count: 40)
        let receipt: [String: Any] = ["schema_version": 1, "structurally_verified": true, "physical_print_qualified": false,
            "revision": 1, "source_sha": source, "archive_sha256": hash, "gcode_sha256": hash, "path": url.path]
        return (root, try StudioPrintPackage(path: url.path, receipt: receipt, expectedRevision: 1, sourceCommit: source))
    }
    private func store(_ root: URL) -> StudioFileTransferStore {
        StudioFileTransferStore(storageRoot: root, background: background, activity: StudioPrintSendActivity())
    }

    func testUploadOnlyPersistsBeforeTransportAndRestoresWithoutReplay() async throws {
        let (root, package) = try fixture(), sender = FakeFileSender()
        let subject = store(root)
        sender.before = { id in
            let data = try Data(contentsOf: root.appendingPathComponent("StudioFileTransfers/records.json"))
            let record = try XCTUnwrap(JSONDecoder().decode([StudioFileTransferRecord].self, from: data).last)
            XCTAssertEqual(record.id, id); XCTAssertEqual(record.state, .uploading)
            XCTAssertEqual(record.archiveSHA256, package.archiveSHA256)
        }
        try await subject.send(package: package, title: "Two colours", using: sender)
        XCTAssertEqual(sender.calls, 1); XCTAssertTrue(sender.invalidated)
        XCTAssertEqual(subject.latest?.state, .completed); XCTAssertNil(subject.blockingRecord)
        XCTAssertEqual(subject.latest?.remoteFile, sender.receiptFilename)
        let reopened = store(root)
        XCTAssertEqual(reopened.records, subject.records); XCTAssertFalse(reopened.isSending)
        XCTAssertEqual(sender.calls, 1, "Loading history cannot resend a file or create a print command")
    }

    func testLostReplyAndMismatchedReceiptStayUncertainUntilExplicitCheck() async throws {
        for wrongReceipt in [false, true] {
            let (root, package) = try fixture(), sender = FakeFileSender()
            sender.wrongReceipt = wrongReceipt; sender.fail = !wrongReceipt
            let subject = store(root)
            try await subject.send(package: package, title: "Job", using: sender)
            XCTAssertEqual(subject.latest?.state, .uncertain); XCTAssertNotNil(subject.blockingRecord)
            XCTAssertEqual(sender.calls, 1)
            let reopened = store(root)
            XCTAssertNotNil(reopened.blockingRecord); XCTAssertEqual(sender.calls, 1)
            reopened.acknowledge(try XCTUnwrap(reopened.latest?.id))
            XCTAssertNil(reopened.blockingRecord)
            XCTAssertEqual(reopened.latest?.state, .uncertain, "Checking storage must not invent a successful upload")
        }
    }

    func testStaleSessionAndOtherTransferBlockBeforeSend() async throws {
        let (root, package) = try fixture(), sender = FakeFileSender()
        let subject = store(root); sender.current = false
        do { try await subject.send(package: package, title: "Job", using: sender); XCTFail("stale sender accepted") } catch {}
        sender.current = true
        do { try await subject.send(package: package, title: "Job", using: sender, blocked: { "Another upload" }); XCTFail("busy accepted") } catch {}
        XCTAssertEqual(sender.calls, 0); XCTAssertTrue(subject.records.isEmpty)
    }

    func testNoncanonicalStorageBasenameCannotCompleteAFileTransfer() async throws {
        let (root, package) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let sender = FakeFileSender()
        sender.receiptFilename = "native-invalid.gcode.3mf"
        let subject = store(root)
        try await subject.send(package: package, title: "Job", using: sender)
        XCTAssertEqual(subject.latest?.state, .uncertain)
        XCTAssertNil(subject.latest?.remoteFile)
        XCTAssertNotNil(store(root).blockingRecord)
        XCTAssertEqual(sender.calls, 1)
    }

    func testUnreadableHistoryIsPreservedAndCannotSend() async throws {
        let (root, package) = try fixture(), sender = FakeFileSender()
        let directory = root.appendingPathComponent("StudioFileTransfers")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("records.json"), bytes = Data("previous unreadable history".utf8)
        try bytes.write(to: file)
        let subject = store(root); XCTAssertNotNil(subject.issue)
        do { try await subject.send(package: package, title: "Job", using: sender); XCTFail("corrupt ledger accepted") } catch {}
        XCTAssertEqual(sender.calls, 0); XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testRelaunchConvertsInFlightToUncertainWithoutClaimingFailureOrCompletion() async throws {
        let (root, package) = try fixture(), sender = FakeFileSender()
        let subject = store(root)
        sender.before = { _ in
            let recovered = self.store(root)
            XCTAssertEqual(recovered.latest?.state, .uncertain)
            XCTAssertNotNil(recovered.blockingRecord)
        }
        try await subject.send(package: package, title: "Job", using: sender)
        XCTAssertEqual(subject.latest?.state, .completed); XCTAssertEqual(sender.calls, 1)
    }
}

@MainActor private final class FakeFileSender: StudioFileSending {
    let identity = StudioFileTransferIdentity(printerSHA256: String(repeating: "b", count: 64), controllerID: nil, sessionID: UUID())
    var current = true, invalidated = false, fail = false, wrongReceipt = false
    var receiptFilename = "native-97c0d61f-de3d-4a5a-a441-d0d49081755b.gcode.3mf"
    var calls = 0
    var before: ((UUID) throws -> Void)?
    func isCurrent() -> Bool { current }
    func invalidate() { invalidated = true }
    func send(id: UUID, package: StudioPrintPackage, byteCount: Int,
              progress: @escaping @Sendable (Int) -> Void) async throws -> StudioFileTransferReceipt {
        calls += 1; try before?(id)
        if fail { throw StudioFileTransferError.uncertain }
        progress(byteCount)
        return StudioFileTransferReceipt(file: receiptFilename, byteCount: byteCount,
                                          sha256: wrongReceipt ? String(repeating: "0", count: 64) : package.archiveSHA256)
    }
}
