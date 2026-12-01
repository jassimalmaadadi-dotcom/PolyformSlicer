import Foundation
import XCTest
@testable import Studio

/// URLProtocol intercepts every URL. All bodies, files and identities are synthetic.
@MainActor final class StudioControllerRequestSessionTests: XCTestCase {
    private func make(_ fixture: AdmissionFixture, gate: AdmissionGate? = nil) throws -> StudioControllerRequestSession {
        let key = UUID().uuidString
        AdmissionRegistry.shared.set(key, fixture)
        addTeardownBlock { AdmissionRegistry.shared.remove(key) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdmissionURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Admission-Fixture": key]
        config.timeoutIntervalForRequest = 2; config.timeoutIntervalForResource = 3
        let delegate = StudioControllerSessionDelegate(configuration: try StudioControllerTestFixture.configuration())
        let hook: (@Sendable () -> Void)?
        if let gate { hook = { gate.wait() } } else { hook = nil }
        return StudioControllerRequestSession(configuration: config, delegate: delegate,
            beforeAdmission: hook)
    }
    private func request(_ path: String = "v1/health", method: String = "GET") throws -> URLRequest {
        let config = try StudioControllerTestFixture.configuration()
        var value = URLRequest(url: config.baseURL.appendingPathComponent(path))
        value.httpMethod = method; value.setValue("Bearer synthetic-admission-token", forHTTPHeaderField: "Authorization")
        return value
    }
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
        if !condition() { throw URLError(.timedOut) }
    }
    private func cancelled<T: Sendable>(_ task: Task<T, Error>, file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await task.value; XCTFail("Expected cancellation", file: file, line: line) }
        catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled, file: file, line: line) }
    }

    func testRetirementBetweenEntryAndTaskCreationNeverStartsURLProtocol() async throws {
        for bytes in [false, true] {
            let gate = AdmissionGate(), fixture = AdmissionFixture(stalled: true)
            let session = try make(fixture, gate: gate), r = try request()
            defer { gate.release(); session.invalidateAndCancel() }
            let read = Task.detached {
                if bytes { _ = try await session.bytes(for: r) }
                else { _ = try await session.data(for: r) }
            }
            try await waitUntil { gate.entered }
            session.invalidateAndCancel(); gate.release()
            await cancelled(read)
            XCTAssertEqual(fixture.starts, 0)
        }
    }

    func testCancellationBeforeTaskInstallationDoesNotLoseCancellation() async throws {
        let gate = AdmissionGate(), fixture = AdmissionFixture(stalled: true)
        let session = try make(fixture, gate: gate), r = try request()
        defer { gate.release(); session.invalidateAndCancel() }
        let read = Task.detached { try await session.data(for: r) }
        try await waitUntil { gate.entered }
        read.cancel(); gate.release(); await cancelled(read)
        XCTAssertEqual(fixture.starts, 0)
    }

    func testOrdinaryRequestCancelsBeforeGatedExactCameraDeleteCompletes() async throws {
        let ordinary = AdmissionFixture(stalled: true), release = AdmissionFixture(body: Data("{\"released\":true}".utf8))
        let gate = AdmissionGate(), control = try make(ordinary), cleanup = try make(release, gate: gate)
        defer { gate.release(); control.invalidateAndCancel(); cleanup.invalidateAndCancel() }
        let get = try request(), id = UUID().uuidString.lowercased()
        let deletion = try request("v1/camera/h264/sessions/" + id, method: "DELETE")
        let read = Task.detached { try await control.data(for: get) }
        try await waitUntil { ordinary.starts == 1 }
        let stop = Task.detached { try await cleanup.data(for: deletion) }
        try await waitUntil { gate.entered }
        control.invalidateAndCancel(); await cancelled(read)
        try await waitUntil { ordinary.stops == 1 }
        XCTAssertEqual(release.starts, 0, "Control cancellation must not wait for camera cleanup")
        gate.release(); let reply = try await stop.value
        XCTAssertEqual(reply.0, release.body)
        XCTAssertEqual(release.starts, 1); XCTAssertEqual(release.methods, ["DELETE"])
        XCTAssertEqual(release.paths, [deletion.url!.path])
    }

    func testNormalHeadersAndChunkBackedBytesPreserveEveryByte() async throws {
        let body = Data((0..<150_000).map { UInt8($0 % 251) })
        let fixture = AdmissionFixture(body: body), session = try make(fixture)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request())
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Synthetic-Response"), "present")
        var received = Data()
        for try await byte in bytes { received.append(byte) }
        XCTAssertEqual(received, body); XCTAssertEqual(fixture.starts, 1)
    }

    func testBufferedDataAcceptsExactOneMiBAndRejectsDeclaredOrActualOverflow() async throws {
        let cap = StudioControllerRequestSession.maximumData
        for (count, declared) in [(cap, cap), (1, cap + 1), (cap + 1, -1)] {
            let fixture = AdmissionFixture(body: Data(repeating: 42, count: count), declared: declared)
            let session = try make(fixture); defer { session.invalidateAndCancel() }
            do {
                let (body, _) = try await session.data(for: request())
                XCTAssertEqual(count, cap); XCTAssertEqual(body.count, cap)
            } catch { XCTAssertNotEqual(count, cap); XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum) }
        }
    }

    func testEarlyMetadataRejectionCancelsHeaderOnlyBodyImmediately() async throws {
        let fixture = AdmissionFixture(bodyStalled: true), session = try make(fixture)
        defer { session.invalidateAndCancel() }
        func reject() async throws {
            let (bytes, response) = try await session.bytes(for: request())
            defer { bytes.task.cancel() }
            guard response.mimeType == "application/json" else { throw URLError(.badServerResponse) }
            XCTFail("Synthetic octet-stream metadata should be rejected")
        }
        do { try await reject(); XCTFail("Expected metadata rejection") }
        catch { XCTAssertEqual((error as? URLError)?.code, .badServerResponse) }
        try await waitUntil { fixture.stops == 1 && !session.hasActiveRequests }
        XCTAssertEqual(fixture.starts, 1)
    }

    func testAViewerThatDoesNotConsumeChunksGetsBoundedQueueFailure() async throws {
        let size = StudioControllerRequestSession.maximumChunk * (StudioControllerRequestSession.maximumQueuedChunks + 3)
        let fixture = AdmissionFixture(body: Data(repeating: 7, count: size))
        let session = try make(fixture); defer { session.invalidateAndCancel() }
        do {
            let (bytes, _) = try await session.bytes(for: request())
            try await waitUntil { !session.hasActiveRequests }
            var count = 0
            for try await _ in bytes { count += 1 }
            XCTFail("Queue overflow unexpectedly delivered \(count) bytes")
        } catch { XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum) }
    }

    func testUploadUsesPooledAdmissionAndRetiredSessionRejectsUploadAndBestEffortCancel() async throws {
        let fixture = AdmissionFixture(body: Data("{\"ok\":true}".utf8)), session = try make(fixture)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("synthetic upload".utf8).write(to: file)
        defer { session.invalidateAndCancel(); try? FileManager.default.removeItem(at: file) }
        let put = try request("v1/artifacts/" + UUID().uuidString.lowercased(), method: "PUT")
        let response = try await session.upload(for: put, fromFile: file)
        XCTAssertEqual(response.0, fixture.body); XCTAssertEqual(fixture.methods, ["PUT"])
        session.invalidateAndCancel()
        do { _ = try await session.upload(for: put, fromFile: file); XCTFail("Retired upload was admitted") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(session.sendBestEffort(try request("v1/artifact-transfers/synthetic/cancel", method: "POST")))
        XCTAssertEqual(fixture.starts, 1)
    }

    func testReceiptBoundTwoMiBStorageBodyCanQueueCompletelyWithFragmentedCallbacks() async throws {
        let body = Data(repeating: 73, count: 2 * 1_048_576 + 17)
        let fixture = AdmissionFixture(body: body, pieceBytes: 12_345), session = try make(fixture)
        defer { session.invalidateAndCancel() }
        let (bytes, _) = try await session.bytes(for: request(), maximumQueuedBytes: Int64(body.count))
        defer { bytes.task.cancel() }
        try await waitUntil { !session.hasActiveRequests }
        var received = Data()
        for try await byte in bytes { received.append(byte) }
        XCTAssertEqual(received, body, "Default queue rejects this size; the exact known-size allowance accepts it")
    }

    func testStorageQueueAllowanceRejectsInvalidBoundsBeforeTaskCreation() async throws {
        let fixture = AdmissionFixture(), session = try make(fixture)
        defer { session.invalidateAndCancel() }
        for limit in [Int64(-1), 0, Int64(StudioControllerRequestSession.maximumStorageQueue) + 1] {
            do { _ = try await session.bytes(for: request(), maximumQueuedBytes: limit); XCTFail("Invalid queue bound admitted") }
            catch { XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum) }
        }
        XCTAssertEqual(fixture.starts, 0)
    }

    func testLiveSessionCanSendBestEffortCancellationFromCancelledTask() async throws {
        let fixture = AdmissionFixture(body: Data("{\"cancelled\":true}".utf8)), session = try make(fixture)
        defer { session.invalidateAndCancel() }
        let r = try request("v1/artifact-transfers/synthetic/cancel", method: "POST")
        let gate = AdmissionGate()
        let send = Task.detached {
            gate.wait()
            return session.sendBestEffort(r)
        }
        defer { gate.release(); send.cancel() }
        try await waitUntil { gate.entered }; send.cancel(); gate.release()
        let accepted = await send.value
        XCTAssertTrue(accepted)
        try await waitUntil { fixture.starts == 1 }
        XCTAssertEqual(fixture.methods, ["POST"])
    }
}

private final class AdmissionGate: @unchecked Sendable {
    private let lock = NSLock(), ready = DispatchSemaphore(value: 0)
    private var hit = false, open = false
    var entered: Bool { lock.lock(); defer { lock.unlock() }; return hit }
    func wait() { lock.lock(); hit = true; let pass = open; lock.unlock(); if !pass { ready.wait() } }
    func release() { lock.lock(); let signal = !open; open = true; lock.unlock(); if signal { ready.signal() } }
}
private final class AdmissionFixture: @unchecked Sendable {
    let body: Data, stalled: Bool, bodyStalled: Bool, declared: Int, pieceBytes: Int
    private let lock = NSLock()
    private var requestMethods: [String] = [], requestPaths: [String] = [], stopped = 0, sent = false
    init(body: Data = Data(), stalled: Bool = false, bodyStalled: Bool = false, declared: Int = -1, pieceBytes: Int = Int.max) {
        self.body = body; self.stalled = stalled; self.bodyStalled = bodyStalled; self.declared = declared; self.pieceBytes = pieceBytes
    }
    var starts: Int { lock.lock(); defer { lock.unlock() }; return requestMethods.count }
    var stops: Int { lock.lock(); defer { lock.unlock() }; return stopped }
    var methods: [String] { lock.lock(); defer { lock.unlock() }; return requestMethods }
    var paths: [String] { lock.lock(); defer { lock.unlock() }; return requestPaths }
    var delivered: Bool { lock.lock(); defer { lock.unlock() }; return sent }
    func start(_ request: URLRequest) { lock.lock(); requestMethods.append(request.httpMethod ?? "GET"); requestPaths.append(request.url!.path); lock.unlock() }
    func stop() { lock.lock(); stopped += 1; lock.unlock() }
    func deliver() { lock.lock(); sent = true; lock.unlock() }
}
private final class AdmissionRegistry: @unchecked Sendable {
    static let shared = AdmissionRegistry()
    private let lock = NSLock()
    private var fixtures: [String: AdmissionFixture] = [:]
    func set(_ key: String, _ fixture: AdmissionFixture) { lock.lock(); fixtures[key] = fixture; lock.unlock() }
    func remove(_ key: String) { lock.lock(); fixtures.removeValue(forKey: key); lock.unlock() }
    func get(_ key: String) -> AdmissionFixture? { lock.lock(); defer { lock.unlock() }; return fixtures[key] }
}
private final class AdmissionURLProtocol: URLProtocol, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var stopped = false, fixture: AdmissionFixture?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, let key = request.value(forHTTPHeaderField: "X-Admission-Fixture"),
              let fixture = AdmissionRegistry.shared.get(key), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        self.fixture = fixture; fixture.start(request)
        guard !fixture.stalled else { return }
        var headers = ["Content-Type": "application/octet-stream", "X-Synthetic-Response": "present"]
        if fixture.declared >= 0 { headers["Content-Length"] = String(fixture.declared) }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        guard !fixture.bodyStalled else { return }
        var offset = 0
        while offset < fixture.body.count {
            let end = offset + min(fixture.pieceBytes, fixture.body.count - offset)
            client?.urlProtocol(self, didLoad: fixture.body.subdata(in: offset..<end)); offset = end
        }
        client?.urlProtocolDidFinishLoading(self); fixture.deliver()
    }
    override func stopLoading() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }; stopped = true; fixture?.stop()
    }
}
