import Synchronization
import Foundation
import CryptoKit
import Darwin
import PrinterFileTransfer
import XCTest
@testable import Studio

/// URLProtocol and temporary private files only. No socket, helper or printer.
@MainActor final class StudioLargeRemoteTransferTests: XCTestCase {
    private func root() throws -> URL {
        let value = FileManager.default.temporaryDirectory.appendingPathComponent("large-transfer-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: value) }
        return value.resolvingSymlinksInPath()
    }
    private func client(_ handler: @escaping LargeTransferProtocol.Handler) throws -> StudioControllerClient {
        let id = UUID().uuidString; LargeTransferProtocol.set(id, handler)
        addTeardownBlock { LargeTransferProtocol.remove(id) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LargeTransferProtocol.self]; configuration.httpAdditionalHeaders = ["X-Large-Test": id]
        return try StudioControllerClient(configuration: StudioControllerTestFixture.configuration(), token: "synthetic-offline-token",
                                          sessionConfiguration: configuration)
    }
    func testJournalKeepsOriginalIdentityBeforeSubmissionAndRejectsOverwrite() throws {
        let journal = StudioRemoteDownloadJournal(root: try root()), controller = UUID(), printer = String(repeating: "a", count: 64)
        let folder = try journal.folder(controller: controller, printer: printer, path: "timelapse/a.mp4")
        let record = StudioRemoteDownloadJournal.Record(version: 1, operation: UUID(), controller: controller, printer: printer,
            session: UUID(), path: "timelapse/a.mp4", size: 100, modified: 9, created: 1000, file: nil)
        try journal.save(record, folder: folder, initial: true)
        let reopened = StudioRemoteDownloadJournal(root: journal.root)
        XCTAssertEqual(try reopened.folder(controller: controller, printer: printer, path: record.path), folder)
        // Simulate a crash after exclusive link publication, before temp cleanup.
        let published = folder.appendingPathComponent("receipt.json")
        let alias = folder.appendingPathComponent(".receipt-" + UUID().uuidString)
        XCTAssertEqual(link(published.path, alias.path), 0)
        XCTAssertEqual(try reopened.load(folder), record)
        XCTAssertFalse(FileManager.default.fileExists(atPath: alias.path))
        XCTAssertFalse(record.matches(controller: UUID(), printer: printer, path: record.path))
        XCTAssertFalse(record.matches(controller: controller, printer: String(repeating: "b", count: 64), path: record.path))
        XCTAssertFalse(record.matches(controller: controller, printer: printer, path: "other.mp4"))
        XCTAssertThrowsError(try journal.save(record, folder: folder, initial: true))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("receipt.json").path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let lease = try journal.lease(folder); defer { Darwin.close(lease) }
        XCTAssertThrowsError(try reopened.lease(folder))
    }
    func testJournalRejectsSymlinkAndCorruptReceiptWithoutReplacingEither() throws {
        let base = try root(), journal = StudioRemoteDownloadJournal(root: try root())
        let folder = try journal.folder(controller: UUID(), printer: String(repeating: "c", count: 64), path: "a.3mf")
        let unrelated = base.appendingPathComponent("keep.json"), record = folder.appendingPathComponent("receipt.json")
        try Data("keep".utf8).write(to: unrelated)
        try FileManager.default.createSymbolicLink(at: record, withDestinationURL: unrelated)
        XCTAssertThrowsError(try journal.load(folder)); XCTAssertEqual(try Data(contentsOf: unrelated), Data("keep".utf8))
        try FileManager.default.removeItem(at: record)
        try Data("incomplete journal".utf8).write(to: record); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
        XCTAssertThrowsError(try journal.load(folder)); XCTAssertEqual(try Data(contentsOf: record), Data("incomplete journal".utf8))
    }
    func testLargeUploadReconcilesLostChunkReplyAndNeverPostsPrinterOperation() async throws {
        let directory = try root(), file = directory.appendingPathComponent("synthetic.gcode.3mf")
        FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let output = try FileHandle(forWritingTo: file); try output.truncate(atOffset: UInt64(LargeTransferWire.size)); try output.close()
        let wire = LargeTransferWire(), api = try client { try wire.upload($0) }
        defer { api.invalidate() }
        let progress = LargeTransferProgress()
        let result = try await api.uploadForStorage(file: file, id: wire.operation, sha256: wire.sha, byteCount: Int64(LargeTransferWire.size)) { progress.add($0) }
        XCTAssertEqual(result.byte_count, Int64(LargeTransferWire.size)); XCTAssertEqual(result.sha256, wire.sha)
        XCTAssertEqual(wire.firstChunkPuts, 1, "A lost PUT reply is first resolved by GET; committed bytes aren't replayed")
        XCTAssertTrue(wire.lookups > 0); XCTAssertEqual(wire.printOperations, 0)
        XCTAssertEqual(progress.values.last, Int64(LargeTransferWire.size)); XCTAssertTrue(progress.values.contains(1_048_576))
    }
    func testCancelledUploadRequestsOnlyItsByteSessionCancellation() async throws {
        let directory = try root(), file = directory.appendingPathComponent("synthetic.gcode.3mf")
        FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let output = try FileHandle(forWritingTo: file); try output.truncate(atOffset: UInt64(LargeTransferWire.size)); try output.close()
        let wire = LargeTransferWire(), api = try client { try wire.upload($0) }; defer { api.invalidate() }
        let cancel = LargeTransferCancel()
        let work = Task {
            _ = try await api.uploadForStorage(file: file, id: wire.operation, sha256: wire.sha, byteCount: Int64(LargeTransferWire.size)) { sent in
                if sent >= 1_048_576 { cancel.cancel() }
            }
        }
        cancel.set(work)
        do { try await work.value; XCTFail("Cancelled upload completed") } catch {}
        for _ in 0..<1000 where wire.cancellations == 0 { await Task.yield() }
        XCTAssertEqual(wire.cancellations, 1); XCTAssertEqual(wire.printOperations, 0)
    }
    func testInterruptedRangeResumesOnlyCommittedBytesFromOriginalReceipt() async throws {
        let directory = try root(), cache = directory.appendingPathComponent("cache", isDirectory: true), saved = directory.appendingPathComponent("movie.mp4")
        let wire = LargeTransferWire(), api = try client { try wire.content($0) }
        defer { api.invalidate() }
        do { try await api.storageContentResuming(id: wire.operation, expected: wire.file, to: saved, resumeDirectory: cache) { _, _ in }; XCTFail("synthetic loss expected") } catch {}
        let journal = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: cache.appendingPathComponent("resume.json"))) as? [String: Any])
        XCTAssertEqual((journal["committed"] as? NSNumber)?.intValue, 1_048_576)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        wire.resume()
        let second = try client { try wire.content($0) }; defer { second.invalidate() }
        try await second.storageContentResuming(id: wire.operation, expected: wire.file, to: saved, resumeDirectory: cache) { _, _ in }
        XCTAssertEqual(wire.offsets.filter { $0 == 0 }.count, 1)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: saved.path)[.size] as? NSNumber)?.intValue, LargeTransferWire.size)
        XCTAssertEqual(wire.printOperations, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.appendingPathComponent("bytes.part").path))
    }
    func testChangedCommittedPrefixRefusesResumeBeforeAnotherRequest() async throws {
        let directory = try root(), cache = directory.appendingPathComponent("cache", isDirectory: true), saved = directory.appendingPathComponent("movie.mp4")
        let wire = LargeTransferWire(), api = try client { try wire.content($0) }; defer { api.invalidate() }
        do { try await api.storageContentResuming(id: wire.operation, expected: wire.file, to: saved, resumeDirectory: cache) { _, _ in } } catch {}
        let part = try FileHandle(forWritingTo: cache.appendingPathComponent("bytes.part")); try part.write(contentsOf: Data([7])); try part.close()
        let count = wire.offsets.count; wire.resume()
        do { try await api.storageContentResuming(id: wire.operation, expected: wire.file, to: saved, resumeDirectory: cache) { _, _ in }; XCTFail("tampered prefix accepted") } catch {}
        XCTAssertEqual(wire.offsets.count, count); XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
    }
    func testCancelledDownloadRetainsCommittedProgressAndDoesNotPublish() async throws {
        let directory = try root(), cache = directory.appendingPathComponent("cache", isDirectory: true), saved = directory.appendingPathComponent("movie.mp4")
        let wire = LargeTransferWire(); wire.resume()
        let api = try client { try wire.content($0) }; defer { api.invalidate() }
        let cancel = LargeTransferCancel()
        let work = Task {
            try await api.storageContentResuming(id: wire.operation, expected: wire.file, to: saved, resumeDirectory: cache) { received, _ in
                if received >= 1_048_576 { cancel.cancel() }
            }
        }
        cancel.set(work)
        do { try await work.value; XCTFail("cancelled download completed") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        let journal = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: cache.appendingPathComponent("resume.json"))) as? [String: Any])
        let committed = try XCTUnwrap((journal["committed"] as? NSNumber)?.intValue)
        XCTAssertGreaterThanOrEqual(committed, 1_048_576); XCTAssertLessThan(committed, LargeTransferWire.size)
        XCTAssertEqual(wire.printOperations, 0)
    }
    func testBrowserLostPostReopensOriginalReceiptWithoutSecondSubmission() async throws {
        let directory = try root(), wire = BrowserRecoveryWire(), api = try client { try wire.response($0) }
        let endpoint = StudioPrinterMemoryEndpoint()
        try endpoint.save(.init(name: "Synthetic printer", host: "192.168.1.8", serial: BrowserRecoveryWire.serial))
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoint,
            makeTransport: { fatalError("No printer transport may be made") }, modelHistory: .fixture(session: UUID()))
        let controller = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: StudioControllerMemoryPersistence(), makeClient: { _, _ in api })
        defer { controller.disconnect() }
        let configuration = try StudioControllerTestFixture.configuration()
        await controller.connect(configuration: configuration, token: "synthetic-offline-token", remember: false)
        let first = try StudioRemoteStorageBrowser(controller: controller, device: device, resumeRoot: directory)
        let listed = try await first.list(.root)
        let item = try XCTUnwrap(listed.first)
        do { _ = try await first.download(item.path, to: directory.appendingPathComponent("first.3mf"), maximumBytes: 1000) { _, _ in }; XCTFail("lost reply expected") } catch {}
        XCTAssertTrue(first.hasRetainedDownload(item.path)); XCTAssertEqual(wire.submits, 1)
        first.invalidate(); controller.disconnect(); wire.changeSession()
        // A relaunch performs a new authenticated handshake; refreshing an old
        // session must not silently admit a new session's printer authority.
        let reopenedAPI = try client { try wire.response($0) }
        let reopenedController = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: StudioControllerMemoryPersistence(), makeClient: { _, _ in reopenedAPI })
        defer { reopenedController.disconnect() }
        await reopenedController.connect(configuration: configuration, token: "synthetic-offline-token", remember: false)
        let second = try StudioRemoteStorageBrowser(controller: reopenedController, device: device, resumeRoot: directory)
        // No new listing/entry ID is required to resume the retained receipt.
        let destination = directory.appendingPathComponent("recovered.3mf")
        let size = try await second.download(item.path, to: destination, maximumBytes: 1000) { _, _ in }
        XCTAssertEqual(size, 4); XCTAssertEqual(try Data(contentsOf: destination), Data("part".utf8))
        XCTAssertEqual(wire.submits, 1); XCTAssertEqual(wire.gets, 1)
    }
    func testLargePrintAdmissionRequiresExplicitCapacityAndOldCompanionsStayBounded() throws {
        func status(_ maximum: Any?) throws -> StudioControllerLanPrintStatus {
            var raw: [String: Any] = ["enabled": true, "helper": "ready", "blocking_job_id": NSNull()]
            if let maximum { raw["max_package_bytes"] = maximum }
            return try JSONDecoder().decode(StudioControllerLanPrintStatus.self, from: JSONSerialization.data(withJSONObject: raw))
        }
        XCTAssertEqual(try status(nil).maximumPackageBytes, 30 * 1_048_576)
        XCTAssertEqual(try status(512 * 1_048_576).maximumPackageBytes, 512 * 1_048_576)
        XCTAssertEqual(try status(1_073_741_824).maximumPackageBytes, 30 * 1_048_576)
        var gate = StudioPrintRouteGate(canSendLocal: false, mac: .ready(controllerID: UUID(), sessionID: UUID()), ledgerBlocking: false,
            watching: false, controllerAttemptUnresolved: false, macPrintBlocks: false, bridgePrintBlocks: false, packageBytes: 31 * 1_048_576)
        XCTAssertTrue(gate.packageTooLargeForMac)
        gate.maximumMacPackageBytes = try status(512 * 1_048_576).maximumPackageBytes
        XCTAssertFalse(gate.packageTooLargeForMac); gate.packageBytes = 512 * 1_048_576 + 1
        XCTAssertTrue(gate.packageTooLargeForMac)
    }
}

private final class LargeTransferProgress: @unchecked Sendable {
    private let lock = NSLock(); private var saved: [Int64] = []
    func add(_ value: Int64) { lock.withLock { saved.append(value) } }
    var values: [Int64] { lock.withLock { saved } }
}
private final class LargeTransferCancel: @unchecked Sendable {
    private let lock = NSLock(); private var task: Task<Void, Error>?; private var pending = false
    func set(_ task: Task<Void, Error>) { lock.withLock { self.task = task; if pending { task.cancel() } } }
    func cancel() { lock.withLock { pending = true; task?.cancel() } }
}
private final class LargeTransferWire: @unchecked Sendable {
    static let size = 30 * 1_048_576 + 17
    let controller = UUID(), operation = UUID(), sha: String
    private let lock = NSLock(); private var offset = 0; private var completed = false; private var lost = false; private var resumeContent = false
    private var savedOffsets: [Int] = []; private var firstPuts = 0; private var savedLookups = 0; private var invalidPaths = 0; private var cancelCount = 0
    init() {
        var hash = SHA256(), remaining = Self.size
        while remaining > 0 { let count = min(1_048_576, remaining); hash.update(data: Data(repeating: 0, count: count)); remaining -= count }
        sha = hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    var cancellations: Int { lock.withLock { cancelCount } }
    var firstChunkPuts: Int { lock.withLock { firstPuts } }
    var lookups: Int { lock.withLock { savedLookups } }
    var printOperations: Int { lock.withLock { invalidPaths } }
    var offsets: [Int] { lock.withLock { savedOffsets } }
    var file: StudioRemoteStorageOperation.File { .init(path: "timelapse/movie.mp4", filename: "movie.mp4", sha256: sha, size: Int64(Self.size), deleted: nil) }
    func resume() { lock.withLock { resumeContent = true } }
    func upload(_ request: URLRequest) throws -> (Int, [String: String], Data) {
        try lock.withLock {
            let path = request.url!.path, base = "/v1/artifact-transfers/" + operation.uuidString.lowercased()
            func json(_ value: [String: Any]) throws -> (Int, [String: String], Data) { (200, ["Content-Type": "application/json"], try JSONSerialization.data(withJSONObject: value)) }
            if path == "/v1/health" { return try json(["api_version": 1, "controller_id": controller.uuidString, "ok": true]) }
            guard path.hasPrefix(base) else { invalidPaths += 1; throw URLError(.badURL) }
            if request.httpMethod == "POST", path == base + "/cancel" { cancelCount += 1 }
            if request.httpMethod == "GET" { savedLookups += 1 }
            if request.httpMethod == "PUT" {
                let start = Int(path.components(separatedBy: "/").last!)!
                XCTAssertEqual(start, offset)
                let data = request.httpBody ?? Data()
                XCTAssertLessThanOrEqual(data.count, 1_048_576); XCTAssertFalse(data.isEmpty)
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Chunk-SHA256"), SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
                if start == 0 { firstPuts += 1 }
                offset += data.count
                if !lost { lost = true; throw URLError(.networkConnectionLost) }
            }
            if path.hasSuffix("/complete") { XCTAssertEqual(offset, Self.size); completed = true }
            return try json(["schema_version": 1, "controller_id": controller.uuidString, "artifact_id": operation.uuidString,
                "sha256": sha, "byte_count": Self.size, "committed_bytes": offset, "chunk_bytes": 1_048_576,
                "state": completed ? "completed" : "uploading", "artifact": completed ? ["artifact_id": operation.uuidString, "sha256": sha, "byte_count": Self.size] : NSNull()])
        }
    }
    func content(_ request: URLRequest) throws -> (Int, [String: String], Data) {
        try lock.withLock {
            guard request.httpMethod == "GET", request.url?.path == "/v1/printer-storage/operations/\(operation.uuidString.lowercased())/content",
                  let range = request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes=") else { invalidPaths += 1; throw URLError(.badURL) }
            let ends = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }; guard ends.count == 2 else { throw URLError(.badURL) }
            let start = ends[0], end = ends[1]; savedOffsets.append(start)
            XCTAssertLessThanOrEqual(end - start + 1, 1_048_576)
            if start >= 1_048_576 && !resumeContent { throw URLError(.networkConnectionLost) }
            return (206, ["Content-Type": "application/octet-stream", "Content-Length": String(end - start + 1),
                "Content-Range": "bytes \(start)-\(end)/\(Self.size)", "X-Artifact-SHA256": sha,
                "X-Storage-Operation-ID": operation.uuidString.lowercased()], Data(repeating: 0, count: end - start + 1))
        }
    }
}

private final class BrowserRecoveryWire: @unchecked Sendable {
    static let serial = "SYNTHETIC12345"
    let controller = UUID(), originalSession = UUID(), entry = UUID()
    private let lock = NSLock(); private var currentSession = UUID(); private var request: [String: Any]?; private var postCount = 0; private var getCount = 0
    init() { currentSession = originalSession }
    var submits: Int { lock.withLock { postCount } }; var gets: Int { lock.withLock { getCount } }
    func changeSession() { lock.withLock { currentSession = UUID() } }
    func response(_ value: URLRequest) throws -> (Int, [String: String], Data) {
        try lock.withLock {
            let printer = SHA256.hash(data: Data(Self.serial.utf8)).map { String(format: "%02x", $0) }.joined()
            let sha = SHA256.hash(data: Data("part".utf8)).map { String(format: "%02x", $0) }.joined()
            let path = value.url!.path
            func json(_ raw: [String: Any]) throws -> (Int, [String: String], Data) { (200, ["Content-Type": "application/json"], try JSONSerialization.data(withJSONObject: raw)) }
            func operation(_ input: [String: Any], result: [String: Any]) -> [String: Any] {
                ["operation": ["operation_id": input["operation_id"]!, "controller_id": controller.uuidString,
                    "session_id": input["session_id"]!, "printer_serial_sha256": printer, "kind": input["kind"]!,
                    "state": "completed", "error": NSNull(), "created_at": 1000, "updated_at": 1000, "acknowledged": false, "result": result]]
            }
            if path == "/v1/health" { return try json(["api_version": 1, "controller_id": controller.uuidString, "ok": true]) }
            if path == "/v1/status" { return try json(["api_version": 1, "controller_id": controller.uuidString, "session_id": currentSession.uuidString,
                "worker": ["connected": true, "heartbeat_age_seconds": 0], "capabilities": [:], "printer": NSNull(),
                "printer_storage": ["schema_version": 1, "enabled": true, "helper": "ready", "printer_serial_sha256": printer,
                    "max_store_bytes": 1_073_741_824, "max_download_bytes": 1_073_741_824, "max_listing_entries": 256]]) }
            if path == "/v1/printer-storage/operations", value.httpMethod == "POST" {
                let input = try JSONSerialization.jsonObject(with: value.httpBody ?? Data()) as! [String: Any]
                if input["kind"] as? String == "list" {
                    return try json(operation(input, result: ["directory": [], "entries": [["entry_id": entry.uuidString, "name": "part.3mf", "kind": "file", "size": 4]], "mode": "mlsd", "skipped_lines": 0]))
                }
                XCTAssertEqual(input["kind"] as? String, "download"); request = input; postCount += 1
                throw URLError(.networkConnectionLost)
            }
            guard let request, let id = request["operation_id"] as? String else { throw URLError(.badURL) }
            if path == "/v1/printer-storage/operations/" + id {
                XCTAssertEqual(value.httpMethod, "GET"); getCount += 1
                return try json(operation(request, result: ["file": ["path": "part.3mf", "filename": "part.3mf", "sha256": sha, "size": 4]]))
            }
            if path == "/v1/printer-storage/operations/" + id + "/content" {
                return (200, ["Content-Type": "application/octet-stream", "Content-Length": "4", "X-Artifact-SHA256": sha], Data("part".utf8))
            }
            XCTFail("Unexpected route: \(path)"); throw URLError(.badURL)
        }
    }
}
private final class LargeTransferProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, [String: String], Data)
    private static let handlers = Mutex([String: Handler]())
    static func set(_ key: String, _ handler: @escaping Handler) { handlers.withLock { $0[key] = handler } }
    static func remove(_ key: String) { handlers.withLock { _ = $0.removeValue(forKey: key) } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let key = request.value(forHTTPHeaderField: "X-Large-Test"), let handler = Self.handlers.withLock({ $0[key] }), let url = request.url else { throw URLError(.badURL) }
            var forwarded = request
            if forwarded.httpBody == nil, let stream = forwarded.httpBodyStream {
                stream.open(); defer { stream.close() }
                var bytes = Data(), buffer = [UInt8](repeating: 0, count: 8192)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count >= 0, bytes.count + count <= 1_048_576 else { throw URLError(.dataLengthExceedsMaximum) }
                    if count == 0 { break }; bytes.append(contentsOf: buffer.prefix(count))
                }
                forwarded.httpBody = bytes
            }
            let (code, headers, data) = try handler(forwarded)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
