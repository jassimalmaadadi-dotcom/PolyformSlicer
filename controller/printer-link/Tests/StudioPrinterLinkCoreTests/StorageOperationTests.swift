import CryptoKit
import Foundation
import XCTest
import PrinterFileTransfer
@testable import StudioPrinterLinkCore

private final class FakeStorageOperator: StorageOperating {
    var commands: [StorageCommand] = []
    var completions: [(Result<[String: Any], StorageFailure>) -> Void] = []
    var cancelled = 0
    func perform(_ command: StorageCommand, connection: StorageConnection,
                 completion: @escaping @Sendable (Result<[String: Any], StorageFailure>) -> Void) -> (() -> Void) {
        commands.append(command); completions.append(completion)
        return { self.cancelled += 1 }
    }
}
private final class FakeStorageFiles: StorageFileAccess {
    var calls: [String] = []
    var listings: [[PrinterStorageEntry]] = []
    var bytes = Data("part".utf8)
    var deleteFailure: StorageFailure?
    func list(_ path: PrinterStoragePath, selection: PrinterSelectionLease, accessCode: String) async throws -> StorageListingResult {
        calls.append("list")
        let values = listings.count > 1 ? listings.removeFirst() : listings.first ?? []
        return StorageListingResult(entries: values, mode: .mlsd, skippedLines: 0)
    }
    func download(_ path: PrinterStoragePath, to destination: URL, maximumBytes: Int64,
                  selection: PrinterSelectionLease, accessCode: String) async throws -> StorageDownloadedResult {
        calls.append("download"); XCTAssertEqual(maximumBytes, Int64(StorageCommand.maximumBytes))
        try bytes.write(to: destination, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        return StorageDownloadedResult(byteCount: Int64(bytes.count), sha256: Self.sha(bytes))
    }
    func delete(_ confirmation: PrinterStorageDeleteConfirmation, selection: PrinterSelectionLease, accessCode: String) async throws {
        calls.append("delete"); XCTAssertFalse(confirmation.isUsed)
        if let deleteFailure { throw deleteFailure }
    }
    static func sha(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
}

final class StorageOperationTests: XCTestCase {
    private func store(_ h: Harness, id: String = Fixture.requestID) -> [String: Any] {
        ["cmd": "storage", "operation_id": id, "kind": "store_file", "printer_serial_sha256": h.engine.configuration.keychainAccount,
         "artifact_path": h.artifact.path, "artifact_sha256": String(repeating: "a", count: 64), "artifact_byte_count": h.artifactBytes.count]
    }
    func testStoreUsesQualifiedUploaderOnceAndNeverIssuesPrintReadyOrStart() throws {
        let h = try Harness(); let command = store(h)
        h.command(command); h.subscribe(); XCTAssertTrue(h.uploader.requests.isEmpty)
        h.idleReport(); XCTAssertEqual(h.uploader.requests.count, 1)
        XCTAssertEqual(h.uploader.requests[0].chain, Fixture.chain)
        h.uploader.finish(.success(Fixture.printerFile))
        let result = try XCTUnwrap(h.events("storage_result").last)
        XCTAssertEqual(result["outcome"] as? String, "completed")
        XCTAssertEqual((result["result"] as? [String: String])?["filename"], Fixture.printerFile)
        XCTAssertTrue(h.events("ready").isEmpty); XCTAssertTrue(h.events("result").isEmpty)
        h.command(command)
        h.command(["cmd": "send", "job_id": Fixture.requestID, "token": Fixture.token])
        XCTAssertEqual(h.uploader.requests.count, 1); XCTAssertEqual(h.channels.count, 1)
        XCTAssertEqual(h.channel.projectFileCount(), 0)
    }
    func testStoreRefusesBusyPrinterAndWrongIdentityBeforeUpload() throws {
        let h = try Harness(); var wrong = store(h)
        wrong["printer_serial_sha256"] = String(repeating: "b", count: 64)
        h.command(wrong)
        XCTAssertTrue(h.channels.isEmpty); XCTAssertTrue(h.credentials.reads.isEmpty)
        h.command(store(h, id: Fixture.otherJobID)); h.subscribe(); h.report(["gcode_state": "RUNNING"])
        XCTAssertTrue(h.uploader.requests.isEmpty)
        XCTAssertEqual(h.events("storage_result").last?["error"] as? String, "printer_busy")
        XCTAssertEqual(h.channel.projectFileCount(), 0)
    }
    func testDroppedUploadBecomesUncertainAndLateReplyCannotReplayOrFinish() throws {
        let h = try Harness(); let command = store(h)
        h.command(command); h.subscribe(); h.idleReport(); h.channel.drop()
        XCTAssertTrue(h.events("storage_result").isEmpty)
        XCTAssertEqual(h.uploader.cancelled, 1)
        h.command(h.startCommand())
        XCTAssertEqual(h.events("not_sent").last?["code"] as? String, "storage_busy")
        h.uploader.finish(.success(Fixture.printerFile))
        XCTAssertEqual(h.events("storage_result").last?["outcome"] as? String, "uncertain")
        h.command(command); h.now += 60; h.engine.tick()
        XCTAssertEqual(h.events("storage_result").count, 1)
        XCTAssertEqual(h.uploader.requests.count, 1); XCTAssertEqual(h.channels.count, 1)
        XCTAssertEqual(h.channel.projectFileCount(), 0)
    }
    func testStorageAndPrintAdmissionAreMutuallyExclusive() throws {
        let h = try Harness(); h.command(store(h)); h.subscribe(); h.idleReport()
        h.command(h.startCommand())
        XCTAssertEqual(h.events("not_sent").last?["code"] as? String, "storage_busy")
        XCTAssertEqual(h.channels.count, 1); XCTAssertEqual(h.channel.projectFileCount(), 0)
        let other = try Harness(); other.command(other.startCommand())
        other.command(store(other))
        XCTAssertEqual(other.events("storage_result").last?["error"] as? String, "storage_busy")
        XCTAssertEqual(other.channels.count, 1)
    }
    func testMalformedDuplicateStorageCannotEndAnActiveWriteAndSecretsStayAbsent() throws {
        let h = try Harness(); h.command(store(h)); h.subscribe(); h.idleReport()
        var malformed = store(h); malformed["project"] = ["command": "project_file"]
        h.command(malformed)
        XCTAssertTrue(h.events("storage_result").isEmpty)
        h.uploader.finish(.failure(UploadFailure(stage: .upload, code: "upload_timeout_partial_file_possible")))
        XCTAssertEqual(h.events("storage_result").last?["outcome"] as? String, "uncertain")
        let output = h.events.map { String(describing: $0) }.joined()
        for privateValue in [Fixture.accessCode, Fixture.serial, h.artifact.path] { XCTAssertFalse(output.contains(privateValue)) }
        XCTAssertEqual(h.channel.projectFileCount(), 0)
    }
    func testStorageParserRefusesTraversalPrintFieldsAndOverLimitPayload() throws {
        let h = try Harness()
        for parts in [[".."], ["/absolute"], ["a/b"], ["line\nname"], ["bad\u{202e}name"]] {
            let object: [String: Any] = ["cmd": "storage", "operation_id": Fixture.requestID, "kind": "list",
                "printer_serial_sha256": h.engine.configuration.keychainAccount, "path_components": parts]
            XCTAssertNil(StorageCommand.parse(object))
        }
        var bad = store(h); bad["artifact_byte_count"] = StorageCommand.maximumBytes + 1; XCTAssertNil(StorageCommand.parse(bad))
        bad = store(h); bad["artifact_byte_count"] = true; XCTAssertNil(StorageCommand.parse(bad))
        bad = store(h); bad["project"] = Harness.defaultProject; XCTAssertNil(StorageCommand.parse(bad))
    }

    private func adapterFixture() throws -> (Harness, StorageEntryIdentity, StorageConnection, FakeStorageFiles) {
        let h = try Harness(), path = try PrinterStoragePath(components: ["part.gcode.3mf"])
        let expected = StorageEntryIdentity(path: path, size: 4, modifiedMS: 1_800_000_000_000)
        let connection = StorageConnection(host: "192.168.1.20", serial: Fixture.serial, accessCode: Fixture.accessCode,
            artifactsRoot: h.root.path, chain: Fixture.chain, session: UUID())
        let files = FakeStorageFiles()
        files.listings = [[PrinterStorageEntry(path: path, kind: .file, size: 4, modified: Date(timeIntervalSince1970: 1_800_000_000))]]
        return (h, expected, connection, files)
    }
    private func run(_ command: StorageCommand, connection: StorageConnection, files: FakeStorageFiles) async -> Result<[String: Any], StorageFailure> {
        await withCheckedContinuation { continuation in
            let adapter = PrinterStorageOperator(uploader: FakeUploader(), makeStorage: { chain in
                XCTAssertEqual(chain, Fixture.chain); return files
            })
            _ = adapter.perform(command, connection: connection) { continuation.resume(returning: $0) }
        }
    }
    func testDeleteVerifiesExactBytesAndMetadataBeforeOneDelete() async throws {
        let (h, expected, connection, files) = try adapterFixture()
        let sha = FakeStorageFiles.sha(files.bytes)
        let command = StorageCommand(operationID: Fixture.requestID, printerSHA256: h.engine.configuration.keychainAccount,
            action: .delete(expected, sha256: sha, count: 4))
        let result = await run(command, connection: connection, files: files)
        let receipt = try result.get()
        XCTAssertEqual(receipt["sha256"] as? String, sha)
        XCTAssertEqual(files.calls, ["list", "download", "list", "delete"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("storage-verify-" + Fixture.requestID + ".bin").path))
        XCTAssertTrue(h.channels.isEmpty); XCTAssertTrue(h.uploader.requests.isEmpty)
    }
    func testChangedContentOrRelistedIdentityNeverReachesDelete() async throws {
        for changeContent in [true, false] {
            let (h, expected, connection, files) = try adapterFixture()
            let originalSHA = FakeStorageFiles.sha(files.bytes)
            if changeContent { files.bytes = Data("evil".utf8) }
            else { files.listings.append([PrinterStorageEntry(path: expected.path, kind: .file, size: 4,
                modified: Date(timeIntervalSince1970: 1_800_000_001))]) }
            let command = StorageCommand(operationID: Fixture.requestID, printerSHA256: h.engine.configuration.keychainAccount,
                action: .delete(expected, sha256: originalSHA, count: 4))
            let result = await run(command, connection: connection, files: files)
            guard case .failure(let error) = result else { return XCTFail("Changed file was deleted") }
            XCTAssertEqual(error.code, "storage_entry_changed"); XCTAssertFalse(error.uncertain)
            XCTAssertFalse(files.calls.contains("delete"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("storage-verify-" + Fixture.requestID + ".bin").path))
        }
    }
    func testDownloadKeepsOnlyCompleteVerifiedPrivateFile() async throws {
        let (h, expected, connection, files) = try adapterFixture()
        let destination = h.root.appendingPathComponent("storage-download-" + Fixture.requestID + ".bin")
        let command = StorageCommand(operationID: Fixture.requestID, printerSHA256: h.engine.configuration.keychainAccount,
            action: .download(expected, destination: destination.path))
        let result = await run(command, connection: connection, files: files)
        XCTAssertEqual(try result.get()["sha256"] as? String, FakeStorageFiles.sha(files.bytes))
        XCTAssertEqual(try Data(contentsOf: destination), files.bytes)
        XCTAssertEqual(files.calls, ["list", "download", "list"])
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }
    func testLostDeleteReplyStaysUncertainWithoutAdapterRetry() async throws {
        let (h, expected, connection, files) = try adapterFixture()
        files.deleteFailure = StorageFailure("storage_delete_reply_lost", uncertain: true)
        let command = StorageCommand(operationID: Fixture.requestID, printerSHA256: h.engine.configuration.keychainAccount,
            action: .delete(expected, sha256: FakeStorageFiles.sha(files.bytes), count: 4))
        let result = await run(command, connection: connection, files: files)
        guard case .failure(let error) = result else { return XCTFail("Lost reply became success") }
        XCTAssertTrue(error.uncertain); XCTAssertEqual(files.calls.filter { $0 == "delete" }.count, 1)
    }
}
