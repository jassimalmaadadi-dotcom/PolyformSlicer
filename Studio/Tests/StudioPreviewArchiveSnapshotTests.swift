import XCTest
import CryptoKit
@testable import Studio

final class StudioPreviewArchiveSnapshotTests: XCTestCase {
    private func makeOriginal() throws -> (URL, Data, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AcceptedPreview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("source.zip"), bytes = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: url)
        return (url, bytes, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
    }
    func testLeftoverSnapshotFoldersAreRemovedAndOtherEntriesKept() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent("PreviewSources-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: parent) }
        var leftovers: [URL] = []
        for _ in 0..<2 {
            let folder = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let file = folder.appendingPathComponent("source.zip")
            try Data([1, 2, 3]).write(to: file)
            // A finished snapshot's file is read-only.
            try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
            leftovers.append(folder)
        }
        let other = parent.appendingPathComponent("not-a-snapshot", isDirectory: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        StudioPreviewArchiveSnapshot.removeSnapshotFolders(in: parent)
        for folder in leftovers { XCTAssertFalse(fm.fileExists(atPath: folder.path), "A snapshot left by an earlier launch is removed") }
        XCTAssertTrue(fm.fileExists(atPath: other.path), "Only snapshot folders are removed")
        // A missing folder is not an error.
        StudioPreviewArchiveSnapshot.removeSnapshotFolders(in: parent.appendingPathComponent("missing", isDirectory: true))
    }
    func testPrivateCopyIsIndependentReadOnlyAndSurvivesOriginalReplacementAndRemoval() async throws {
        let (original, bytes, hash) = try makeOriginal()
        let snapshot = try await Task.detached { try StudioPreviewArchiveSnapshot.capture(original, expectedSHA: hash) }.value
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        XCTAssertTrue(snapshot.url.standardizedFileURL.path.hasPrefix(caches.standardizedFileURL.path + "/Studio/PreviewSources/"))
        let originalAttributes = try FileManager.default.attributesOfItem(atPath: original.path)
        let copyAttributes = try FileManager.default.attributesOfItem(atPath: snapshot.url.path)
        XCTAssertNotEqual(originalAttributes[.systemFileNumber] as? NSNumber, copyAttributes[.systemFileNumber] as? NSNumber, "Independent inode, never a hard link")
        XCTAssertEqual((copyAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o400)
        let file = try FileHandle(forWritingTo: original)
        try file.write(contentsOf: Data([255, 254, 253])); try file.close()
        XCTAssertEqual(try Data(contentsOf: snapshot.url), bytes, "In-place Documents writes cannot affect the private accepted copy")
        try FileManager.default.removeItem(at: original)
        let verified = try await Task.detached { try snapshot.verified(orCapture: original, expectedSHA: hash) }.value
        XCTAssertTrue(verified === snapshot)
    }
    func testWrongHashAndCancelledCaptureCannotCreateAnAcceptedSnapshot() async throws {
        let (original, bytes, _) = try makeOriginal()
        do {
            _ = try await Task.detached { try StudioPreviewArchiveSnapshot.capture(original, expectedSHA: String(repeating: "0", count: 64)) }.value
            XCTFail("A source that does not match the prepared result must refuse")
        } catch StudioPreviewArchiveSnapshot.Failure.changedSource {} catch { XCTFail("Unexpected error: \(error)") }
        let task = Task.detached { () throws -> StudioPreviewArchiveSnapshot in
            withUnsafeCurrentTask { $0?.cancel() }
            return try StudioPreviewArchiveSnapshot.capture(original, expectedSHA: "unused")
        }
        do { _ = try await task.value; XCTFail("Cancelled snapshot capture must refuse") }
        catch is CancellationError {} catch { XCTFail("Unexpected cancellation result: \(error)") }
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }
    func testReleasedLeaseRemovesOnlyItsPrivateCopy() async throws {
        let (original, bytes, hash) = try makeOriginal()
        let owned = try await Task.detached { () throws -> URL in
            let snapshot = try StudioPreviewArchiveSnapshot.capture(original, expectedSHA: hash)
            return snapshot.url
        }.value
        for _ in 0..<200 {
            if !FileManager.default.fileExists(atPath: owned.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
        XCTAssertEqual(try Data(contentsOf: original), bytes, "Lease cleanup cannot touch the accepted original")
    }
}
