import Synchronization
import Foundation
import CryptoKit
import XCTest
@testable import Studio

@MainActor final class StudioRemoteStorageTests: XCTestCase {
    func testActualPythonStorageResponsesDecodeIncludingTopLevelDeleteReceipt() throws {
        guard let url = Bundle(for: Self.self).url(forResource: "remote-storage-wire", withExtension: "json", subdirectory: "RoutingFixtures") else {
            throw XCTSkip("The retained wire/archive fixture is available in the internal audit checkout.")
        }
        struct Fixture: Decodable {
            let actual_server_output: Bool
            let status: StudioRemoteStorageStatus
            let operations: [StudioRemoteStorageOperation]
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        XCTAssertTrue(fixture.actual_server_output); XCTAssertTrue(fixture.status.usable)
        XCTAssertEqual(fixture.operations.map(\.kind), [.list, .download, .delete, .store_file])
        XCTAssertTrue(fixture.operations.allSatisfy { $0.state == .completed })
        let deleted = fixture.operations[2]
        XCTAssertEqual(deleted.result?.deleted, true)
        XCTAssertEqual(deleted.result?.file, fixture.operations[1].result?.file)
        XCTAssertTrue(deleted.result?.file?.valid == true)
        XCTAssertEqual(fixture.operations[3].result?.file?.path, fixture.operations[3].result?.file?.filename)
    }
    private func client(_ handler: @escaping StorageProtocol.Handler) throws -> StudioControllerClient {
        let key = UUID().uuidString; StorageProtocol.set(key, handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StorageProtocol.self]; config.httpAdditionalHeaders = ["X-Storage-Test": key]
        return try StudioControllerClient(configuration: StudioControllerTestFixture.configuration(), token: "synthetic-storage-token", sessionConfiguration: config)
    }
    private func identity() -> StudioFileTransferIdentity {
        .init(printerSHA256: String(repeating: "b", count: 64), controllerID: UUID(), sessionID: UUID())
    }
    private func wire(_ request: StudioRemoteStorageRequest) -> [String: Any] {
        ["operation_id": request.id.uuidString.lowercased(), "controller_id": request.identity.controllerID!.uuidString.lowercased(),
         "session_id": request.identity.sessionID.uuidString.lowercased(), "printer_serial_sha256": request.identity.printerSHA256,
         "kind": request.kind.rawValue, "state": "running", "error": NSNull(), "created_at": 1000, "updated_at": 1000,
         "acknowledged": false, "result": NSNull()]
    }
    func testStoreOnlyBodyCannotCarryPrintOptionsAndWrongBindingIsRejected() async throws {
        let request = StudioRemoteStorageRequest(id: UUID(), identity: identity(), kind: .store_file,
            artifact: .init(artifact_id: UUID(), sha256: String(repeating: "c", count: 64), byte_count: 123))
        let fields = try request.body()
        XCTAssertEqual(Set(fields.keys), ["operation_id", "controller_id", "session_id", "printer_serial_sha256", "kind",
                                         "artifact_id", "artifact_sha256", "artifact_byte_count"])
        for wrong in [false, true] {
            var operation = wire(request)
            if wrong { operation["printer_serial_sha256"] = String(repeating: "0", count: 64) }
            let data = try JSONSerialization.data(withJSONObject: ["operation": operation])
            let api = try client { value in
                XCTAssertEqual(value.url?.path, "/v1/printer-storage/operations"); XCTAssertEqual(value.httpMethod, "POST")
                return (201, ["Content-Type": "application/json"], data)
            }
            defer { api.invalidate() }
            do {
                let result = try await api.submitStorageOperation(request)
                XCTAssertFalse(wrong); XCTAssertEqual(result.operation_id, request.id)
            } catch { XCTAssertTrue(wrong) }
        }
    }
    func testLostSubmitReplyIsOnePostWithNoRetryOrPrintFallback() async throws {
        let request = StudioRemoteStorageRequest(id: UUID(), identity: identity(), kind: .list)
        let counter = StorageCounter()
        let api = try client { value in
            counter.increment(); XCTAssertEqual(value.url?.path, "/v1/printer-storage/operations")
            throw URLError(.networkConnectionLost)
        }
        defer { api.invalidate() }
        do { _ = try await api.submitStorageOperation(request); XCTFail("lost answer accepted") } catch {}
        XCTAssertEqual(counter.value, 1)
    }
    func testOldSessionReceiptKeepsOriginalBindingForRecovery() throws {
        let request = StudioRemoteStorageRequest(id: UUID(), identity: identity(), kind: .download, entry: UUID())
        let operation = try JSONDecoder().decode(StudioRemoteStorageOperation.self, from: JSONSerialization.data(withJSONObject: wire(request)))
        let new = StudioFileTransferIdentity(printerSHA256: request.identity.printerSHA256, controllerID: request.identity.controllerID, sessionID: UUID())
        XCTAssertFalse(operation.matches(id: request.id, identity: new, kind: .download))
        XCTAssertTrue(operation.matches(id: request.id, identity: request.identity, kind: .download))
        XCTAssertFalse(operation.matches(id: UUID(), identity: request.identity, kind: .download))
    }
    func testContentStreamsToNewFileAndRejectsChangedBytesWithoutReplacingPriorFile() async throws {
        let bytes = Data((0..<140_000).map { UInt8($0 % 251) })
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let file = StudioRemoteStorageOperation.File(path: "models/two.3mf", filename: "two.3mf", sha256: sha, size: Int64(bytes.count), deleted: nil)
        XCTAssertTrue(file.valid)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-storage-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let saved = root.appendingPathComponent("saved.3mf")
        for corrupt in [false, true] {
            var payload = bytes; if corrupt { payload[0] ^= 1 }
            let fixedPayload = payload, operation = UUID()
            let api = try client { request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/v1/printer-storage/operations/\(operation.uuidString.lowercased())/content")
                return (200, ["Content-Type": "application/octet-stream", "Content-Length": String(bytes.count), "X-Artifact-SHA256": sha], fixedPayload)
            }
            defer { api.invalidate() }
            let destination = corrupt ? root.appendingPathComponent("corrupt.3mf") : saved
            do {
                try await api.storageContent(id: operation, expected: file, to: destination) { _, _ in }
                XCTAssertFalse(corrupt)
            } catch { XCTAssertTrue(corrupt) }
            XCTAssertEqual(FileManager.default.fileExists(atPath: destination.path), !corrupt)
            XCTAssertEqual(try Data(contentsOf: saved), bytes)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["saved.3mf"])
    }
    func testContentWrongDigestHeaderAndOversizeCannotPublish() async throws {
        let file = StudioRemoteStorageOperation.File(path: "f.3mf", filename: "f.3mf", sha256: String(repeating: "a", count: 64), size: 3, deleted: nil)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("rejected-\(UUID()).3mf")
        let api = try client { _ in (200, ["Content-Type": "application/octet-stream", "Content-Length": "31457281",
                                             "X-Artifact-SHA256": String(repeating: "b", count: 64)], Data("bad".utf8)) }
        defer { api.invalidate() }
        do { try await api.storageContent(id: UUID(), expected: file, to: destination) { _, _ in }; XCTFail("bad content accepted") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }
}

private final class StorageCounter: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
private final class StorageProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, [String: String], Data)
    private static let handlers = Mutex([String: Handler]())
    static func set(_ key: String, _ handler: @escaping Handler) { handlers.withLock { $0[key] = handler } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let key = request.value(forHTTPHeaderField: "X-Storage-Test"), let handler = Self.handlers.withLock({ $0[key] }), let url = request.url else { throw URLError(.badURL) }
            let (code, headers, data) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
