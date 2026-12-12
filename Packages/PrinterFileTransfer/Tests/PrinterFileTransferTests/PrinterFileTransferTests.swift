import XCTest
import Foundation
import CryptoKit
import Security
import Darwin
@testable import PrinterFileTransfer
@testable import CameraTrustPolicy

// Only replace the root and its pin inside loopback tests. Use the same verifier
// as the shipping storage and upload clients for admission and revalidation.
func legacyFTPSVerifier(directory: URL, selection: PrinterSelectionLease) throws -> VendorPeerVerifier {
    let source = try Data(contentsOf: directory.appendingPathComponent("control.der"))
    let root = try Data(contentsOf: directory.appendingPathComponent("ca.der"))
    let anchor = try XCTUnwrap(SecCertificateCreateWithData(nil, root as CFData))
    let pin = SHA256.hash(data: root).map { String(format: "%02x", $0) }.joined()
    let policy = try VendorChainCompletionPolicy(sourceDER: [source], selection: selection.selection,
        anchors: [anchor], at: Date(), ftpsV1Issuer: pin)
    XCTAssertThrowsError(try policy.validateCameraPeer(peerDER: [source]))
    return VendorPeerVerifier(policy: policy)
}

private final class FixtureVerifier: PeerVerifier {
    let policy: VendorChainCompletionPolicy
    let expected: Data
    var chain: [Data] = []
    init(directory: URL, selection: PrinterSelectionLease) throws {
        expected = try Data(contentsOf: directory.appendingPathComponent("control.der"))
        let root = try Data(contentsOf: directory.appendingPathComponent("ca.der"))
        let anchor = try XCTUnwrap(SecCertificateCreateWithData(nil, root as CFData))
        policy = try VendorChainCompletionPolicy(sourceDER: [expected, root], selection: selection.selection, anchors: [anchor], at: Date())
    }
    func admit(_ chain: [Data]) throws {
        guard chain.first == expected, self.chain.isEmpty else { throw TransferFailure(.certificateRejected) }
        try policy.validateCameraPeer(peerDER: chain); self.chain = chain
    }
    func revalidate() throws { try policy.validateCameraPeer(peerDER: chain) }
}

private final class Fixture {
    let directory: URL
    let process = Process()
    let output = Pipe()
    let terminated = DispatchSemaphore(value: 0)
    var port: UInt16 = 0
    init(version: String = "1.2", mode: String = "upload") throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("printer-upload-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let resource = try XCTUnwrap(Bundle.module.url(forResource: "transfer_server", withExtension: "py", subdirectory: "Resources"))
        let helper = try XCTUnwrap(Bundle.module.url(forResource: "audited_tls_fixture", withExtension: "py", subdirectory: "Resources"))
        process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FTP_LOOPBACK_PYTHON"] ?? "/usr/bin/python3")
        process.arguments = [resource.path, helper.path, directory.path, version, mode]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        let signal = terminated
        process.terminationHandler = { _ in signal.signal() }
        try process.run()
        try output.fileHandleForWriting.close()
        let ready = try readJSON(seconds: 15)
        port = try XCTUnwrap((ready["port"] as? NSNumber)?.uint16Value)
    }
    deinit {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        _ = terminated.wait(timeout: .now() + 1)
        try? FileManager.default.removeItem(at: directory)
    }
    func readJSON(seconds: Double = 8) throws -> [String: Any] {
        let fd = output.fileHandleForReading.fileDescriptor
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        var bytes = Data()
        while bytes.count < 8192 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw TransferFailure(.timeout) }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, Int32(remaining * 1000)) > 0 else { throw TransferFailure(.timeout) }
            var byte: UInt8 = 0
            guard Darwin.read(fd, &byte, 1) == 1 else { throw TransferFailure(.protocolRejected) }
            if byte == 10 { return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any]) }
            bytes.append(byte)
        }
        throw TransferFailure(.protocolRejected)
    }
    func client(idle: Double = 4) throws -> PrinterFileTransferClient {
        try PrinterFileTransferClient(testPort: port, limits: TransferLimits(wholeOperationSeconds: 12, idleSeconds: idle)) {
            try FixtureVerifier(directory: self.directory, selection: $0)
        }
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [TransferProgress] = []
    func append(_ value: TransferProgress) { lock.lock(); values.append(value); lock.unlock() }
}

final class PrinterFileTransferTests: XCTestCase {
    func testPackagedRuntimeSmokeLoadsMatchedLibraryAndPinnedResourceWithoutNetwork() throws {
        let result = try PrinterTransferRuntime.check()
        XCTAssertEqual(result.libraryVersion, "OpenSSL 3.5.9 29 Sep 2026")
        XCTAssertTrue(result.tlsContextCreated); XCTAssertTrue(result.sha256KnownVectorPassed)
        XCTAssertEqual(result.pinnedVendorAnchorCount, 5)
        XCTAssertEqual(result.networkConnectionsOpened, 0); XCTAssertFalse(result.printerTransportQualified)
    }
    func selection() throws -> PrinterSelectionLease {
        try PrinterSelectionLease(serial: "SYNTHETICTEST", ipv4: "127.0.0.1", generation: UUID())
    }
    func package(size: Int = 200_123) throws -> ImmutablePrintPackage {
        try ImmutablePrintPackage(data: Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) }))
    }
    func testTLS12UploadExactBytesAndCompletion() async throws { try await upload(version: "1.2") }
    func testTLS13UploadExactBytesAndCompletion() async throws { try await upload(version: "1.3") }
    func testLegacyV1UploadStillRequiresResumptionAndDoesNotConfirmPrint() async throws {
        let fixture = try Fixture(version: "1.2", mode: "legacy-v1")
        let client = PrinterFileTransferClient(testPort: fixture.port, limits: try TransferLimits()) {
            try legacyFTPSVerifier(directory: fixture.directory, selection: $0)
        }
        let payload = try package()
        let receipt = try await client.upload(payload, to: selection(), accessCode: "TESTONLY")
        XCTAssertEqual(receipt.serverCompletionCode, 226)
        XCTAssertFalse(receipt.printerAccepted)
        let report = try fixture.readJSON()
        XCTAssertEqual(report["data_resumed"] as? Bool, true)
        XCTAssertEqual(report["sha256"] as? String, payload.sha256)
        XCTAssertEqual(report["commands"] as? [String], ["USER", "PASS", "PBSZ", "PROT", "TYPE", "EPSV", "STOR", "QUIT"])
    }
    private func upload(version: String) async throws {
        let fixture = try Fixture(version: version), payload = try package(), log = ProgressLog()
        let receipt = try await fixture.client().upload(payload, to: selection(), accessCode: "TESTONLY", progress: { log.append($0) })
        XCTAssertEqual(receipt.bytesSent, payload.byteCount); XCTAssertEqual(receipt.sha256, payload.sha256)
        XCTAssertEqual(receipt.serverCompletionCode, 226); XCTAssertFalse(receipt.printerAccepted); XCTAssertFalse(receipt.contentVerified)
        let report = try fixture.readJSON()
        XCTAssertEqual(report["data_resumed"] as? Bool, true)
        XCTAssertEqual(report["close_notify"] as? Bool, true)
        XCTAssertEqual(report["sha256"] as? String, payload.sha256)
        XCTAssertEqual(report["bytes"] as? Int, payload.byteCount)
        XCTAssertEqual(report["owned_name"] as? Bool, true)
        XCTAssertEqual(report["commands"] as? [String], ["USER", "PASS", "PBSZ", "PROT", "TYPE", "EPSV", "STOR", "QUIT"])
        let counts = log.values.map(\.confirmedBytes)
        XCTAssertEqual(counts, counts.sorted()); XCTAssertEqual(log.values.last?.phase, .completed)
    }
    func testOptionalReadbackComparesExactOwnedBytes() async throws {
        let fixture = try Fixture(mode: "verify"), payload = try package(), lease = try selection(), client = try fixture.client()
        let upload = try await client.upload(payload, to: lease, accessCode: "TESTONLY")
        _ = try fixture.readJSON()
        let verified = try await client.verifyOwnedUpload(upload, package: payload, selection: lease, accessCode: "TESTONLY")
        XCTAssertEqual(verified.bytesCompared, payload.byteCount); XCTAssertEqual(verified.sha256, payload.sha256)
        XCTAssertFalse(verified.printerAccepted)
        XCTAssertTrue(verified.matches(upload, selection: lease))
        let report = try fixture.readJSON()
        XCTAssertEqual(report["data_resumed"] as? Bool, true)
        XCTAssertEqual(report["commands"] as? [String], ["USER", "PASS", "PBSZ", "PROT", "TYPE", "EPSV", "RETR", "QUIT"])
    }
    func testVerificationReceiptMatchesOnlyItsExactUploadedObjectAndLease() async throws {
        let fixtureA = try Fixture(mode: "verify"), fixtureB = try Fixture()
        let payload = try package(), lease = try selection(), clientA = try fixtureA.client(), clientB = try fixtureB.client()
        let uploadA = try await clientA.upload(payload, to: lease, accessCode: "TESTONLY")
        _ = try fixtureA.readJSON()
        let verifiedA = try await clientA.verifyOwnedUpload(uploadA, package: payload, selection: lease, accessCode: "TESTONLY")
        _ = try fixtureA.readJSON()
        let uploadB = try await clientB.upload(payload, to: lease, accessCode: "TESTONLY")
        _ = try fixtureB.readJSON()
        XCTAssertEqual(uploadA.sha256, uploadB.sha256)
        XCTAssertNotEqual(uploadA.ownedFile, uploadB.ownedFile)
        XCTAssertTrue(verifiedA.matches(uploadA, selection: lease))
        XCTAssertFalse(verifiedA.matches(uploadB, selection: lease))
        XCTAssertFalse(verifiedA.matches(uploadA, selection: try selection()))
        lease.invalidate()
        XCTAssertFalse(verifiedA.matches(uploadA, selection: lease))
    }

    func testOwnedFileAndReadbackReceiptBindTheLoginRootNamePackageAndLeaseOffline() throws {
        let lease = try selection(), payload = try package(size: 5)
        let owned = OwnedRemoteFile(selection: lease, package: payload)
        let path = try PrinterStoragePath(relativePath: owned.filename)
        XCTAssertEqual(path.parent, .root)
        XCTAssertEqual(path.name, owned.filename)
        XCTAssertTrue(owned.filename.hasPrefix("native-"))
        XCTAssertTrue(owned.filename.hasSuffix(".gcode.3mf"))
        XCTAssertNotNil(UUID(uuidString: String(owned.filename.dropFirst("native-".count).dropLast(".gcode.3mf".count))))
        XCTAssertEqual(owned.selectionIdentity, lease.identity)
        XCTAssertEqual(owned.packageSHA256, payload.sha256)
        XCTAssertEqual(owned.byteCount, payload.byteCount)

        let upload = UploadReceipt(ownedFile: owned, bytesSent: payload.byteCount, sha256: payload.sha256)
        let readback = ContentVerificationReceipt(ownedFile: owned, bytesCompared: payload.byteCount, sha256: payload.sha256)
        XCTAssertEqual(upload.serverCompletionCode, 226)
        XCTAssertFalse(upload.contentVerified)
        XCTAssertFalse(upload.printerAccepted)
        XCTAssertFalse(readback.printerAccepted)
        XCTAssertTrue(readback.matches(upload, selection: lease))

        let sameBytesElsewhere = OwnedRemoteFile(selection: lease, package: payload)
        XCTAssertNotEqual(sameBytesElsewhere.filename, owned.filename)
        let otherUpload = UploadReceipt(ownedFile: sameBytesElsewhere, bytesSent: payload.byteCount, sha256: payload.sha256)
        XCTAssertFalse(readback.matches(otherUpload, selection: lease))
        let short = ContentVerificationReceipt(ownedFile: owned, bytesCompared: payload.byteCount - 1, sha256: payload.sha256)
        XCTAssertFalse(short.matches(upload, selection: lease))
        let changed = ContentVerificationReceipt(ownedFile: owned, bytesCompared: payload.byteCount, sha256: String(repeating: "0", count: 64))
        XCTAssertFalse(changed.matches(upload, selection: lease))
        XCTAssertFalse(readback.matches(upload, selection: try selection()))
        lease.invalidate()
        XCTAssertFalse(readback.matches(upload, selection: lease))
    }

    func testReadbackRejectsCorruptPayload() async throws { try await rejectedReadback(mode: "corrupt") }
    func testReadbackRejectsOversizedPayload() async throws { try await rejectedReadback(mode: "oversize") }
    func testReadbackRejectsTruncatedPayload() async throws { try await rejectedReadback(mode: "short") }
    private func rejectedReadback(mode: String) async throws {
        let fixture = try Fixture(mode: mode), payload = try package(), lease = try selection(), client = try fixture.client()
        let receipt = try await client.upload(payload, to: lease, accessCode: "TESTONLY")
        _ = try fixture.readJSON()
        do { _ = try await client.verifyOwnedUpload(receipt, package: payload, selection: lease, accessCode: "TESTONLY"); XCTFail("Corrupt content accepted") }
        catch let failure as TransferFailure { XCTAssertEqual(failure.code, .integrityMismatch); XCTAssertEqual(failure.remoteWriteState, .notAttempted) }
    }
    func testRejectsFreshDataFallbackWithoutSendingPayload() async throws {
        try await rejectedUpload(mode: "no-resumption", code: .sessionNotResumed, state: .uncertain)
    }
    func testAuthenticationRefusalDoesNotRetryOrWrite() async throws {
        try await rejectedUpload(mode: "auth-refuse", code: .remoteRejected, state: .notAttempted)
    }
    func testRejectsOutOfPolicyEPSVBeforeStore() async throws {
        try await rejectedUpload(mode: "bad-epsv", code: .protocolRejected, state: .notAttempted)
    }
    func testStorageFailureAfterBytesIsUncertain() async throws {
        try await rejectedUpload(mode: "negative-final", code: .remoteRejected, state: .uncertain)
    }
    func testMissing226DoesNotClaimCompletion() async throws {
        try await rejectedUpload(mode: "no226", code: .timeout, state: .uncertain, idle: 0.3)
    }
    func testAbruptDataCloseIsUncertain() async throws {
        let fixture = try Fixture(mode: "drop-data"), payload = try package()
        do { _ = try await fixture.client().upload(payload, to: selection(), accessCode: "TESTONLY"); XCTFail("Abrupt close accepted") }
        catch let failure as TransferFailure { XCTAssertEqual(failure.remoteWriteState, .uncertain); XCTAssertNotEqual(failure.remoteWriteState, .completed226) }
    }
    private func rejectedUpload(mode: String, code: TransferFailureCode, state: RemoteWriteState, idle: Double = 4) async throws {
        let fixture = try Fixture(mode: mode), payload = try package()
        do { _ = try await fixture.client(idle: idle).upload(payload, to: selection(), accessCode: "TESTONLY"); XCTFail("Rejected operation completed") }
        catch let failure as TransferFailure { XCTAssertEqual(failure.code, code); XCTAssertEqual(failure.remoteWriteState, state) }
        let report = try fixture.readJSON()
        let commands = report["commands"] as? [String] ?? []
        XCTAssertLessThanOrEqual(commands.filter { $0 == "STOR" }.count, 1)
        XCTAssertLessThanOrEqual(commands.filter { $0 == "PASS" }.count, 1)
        if state == .notAttempted { XCTAssertFalse(commands.contains("STOR")) }
        if mode == "no-resumption" { XCTAssertEqual(report["bytes"] as? Int, 0) }
    }
    func testCancellationInterruptsBlockedReadPromptly() async throws {
        let fixture = try Fixture(mode: "stall-greeting"), payload = try package(), lease = try selection(), client = try fixture.client()
        let task = Task { try await client.upload(payload, to: lease, accessCode: "TESTONLY") }
        try await Task.sleep(nanoseconds: 150_000_000)
        let began = ProcessInfo.processInfo.systemUptime; task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation accepted") }
        catch let failure as TransferFailure { XCTAssertEqual(failure.code, .cancelled); XCTAssertEqual(failure.remoteWriteState, .notAttempted) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.75)
    }
    func testCancellationDuringUploadRetainsUncertainWrite() async throws {
        let fixture = try Fixture(mode: "stall-upload"), payload = try package(size: 16 * 1024 * 1024), lease = try selection(), client = try fixture.client()
        let started = expectation(description: "first payload chunk")
        let task = Task { try await client.upload(payload, to: lease, accessCode: "TESTONLY") { p in
            if p.phase == .uploading && p.confirmedBytes == 65_536 { started.fulfill() }
        } }
        await fulfillment(of: [started], timeout: 5)
        let began = ProcessInfo.processInfo.systemUptime; task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation accepted") }
        catch let failure as TransferFailure { XCTAssertEqual(failure.code, .cancelled); XCTAssertEqual(failure.remoteWriteState, .uncertain) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.75)
    }
    func testInvalidatingSelectionCancelsActiveOperation() async throws {
        let fixture = try Fixture(mode: "stall-greeting"), payload = try package(), lease = try selection(), client = try fixture.client()
        let task = Task { try await client.upload(payload, to: lease, accessCode: "TESTONLY") }
        try await Task.sleep(nanoseconds: 150_000_000); lease.invalidate()
        do { _ = try await task.value; XCTFail("Stale selection accepted") }
        catch let failure as TransferFailure { XCTAssertEqual(failure.code, .staleSelection); XCTAssertEqual(failure.remoteWriteState, .notAttempted) }
    }
    func testConcurrentRequestRejectsImmediatelyWithoutQueueing() async throws {
        let fixture = try Fixture(mode: "stall-greeting"), payload = try package(), lease = try selection(), client = try fixture.client()
        let connected = expectation(description: "first operation owns the worker")
        let first = Task { try await client.upload(payload, to: lease, accessCode: "TESTONLY") { p in
            if p.phase == .connecting { connected.fulfill() }
        } }
        await fulfillment(of: [connected], timeout: 3)
        let began = ProcessInfo.processInfo.systemUptime
        do { _ = try await client.upload(payload, to: lease, accessCode: "TESTONLY"); XCTFail("Concurrent upload queued") }
        catch let failure as TransferFailure { XCTAssertEqual(failure.code, .operationInProgress); XCTAssertEqual(failure.remoteWriteState, .notAttempted) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.25)
        first.cancel()
        do { _ = try await first.value; XCTFail("First operation ignored cancellation") }
        catch let failure as TransferFailure { XCTAssertEqual(failure.code, .cancelled) }
    }
    func testStaleSelectionRejectedBeforeConnecting() async throws {
        let fixture = try Fixture(), lease = try selection(); lease.invalidate()
        do { _ = try await fixture.client().upload(package(), to: lease, accessCode: "TESTONLY"); XCTFail("Stale selection accepted") }
        catch let failure as TransferFailure { XCTAssertEqual(failure.code, .staleSelection) }
    }
    func testSnapshotIsIndependentAndBoundsAreEnforced() throws {
        var source = Data([1, 2, 3]), snapshot = try ImmutablePrintPackage(data: source)
        source[0] = 9
        XCTAssertEqual(try snapshot.chunk(at: 0, maximumCount: 3), [1, 2, 3])
        XCTAssertThrowsError(try ImmutablePrintPackage(data: Data()))
        XCTAssertThrowsError(try ImmutablePrintPackage(data: source, maximumBytes: 2))
        snapshot = try ImmutablePrintPackage(data: source)
        XCTAssertEqual(try snapshot.chunk(at: 0, maximumCount: 3), [9, 2, 3])
    }

    private func makeSource(size: Int) throws -> (directory: URL, file: URL, digest: String) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("transfer-source-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("reviewed.gcode.3mf")
        let descriptor = file.path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600) }
        guard descriptor >= 0 else { throw TransferFailure(.invalidInput) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let buffer = Data((0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        var remaining = size, hash = SHA256()
        while remaining > 0 {
            let chunk = buffer.prefix(min(buffer.count, remaining))
            try handle.write(contentsOf: chunk); hash.update(data: chunk); remaining -= chunk.count
        }
        return (directory, file, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
    private func stagedDirectories() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("native-printer-package-") })
    }
    func testFileSnapshotSurvivesSourceMutationAndClosesAnonymousLease() throws {
        let source = try makeSource(size: 1_048_777)
        defer { try? FileManager.default.removeItem(at: source.directory) }
        let stagesBefore = try stagedDirectories()
        var snapshot: ImmutablePrintPackage? = try ImmutablePrintPackage(file: source.file, expectedSHA256: source.digest, expectedByteCount: 1_048_777)
        let fd = try XCTUnwrap(snapshot?.readOnlyDescriptorForTesting)
        var metadata = stat()
        XCTAssertEqual(fstat(fd, &metadata), 0)
        XCTAssertEqual(metadata.st_nlink, 0); XCTAssertEqual(metadata.st_mode & 0o777, 0o400)
        XCTAssertEqual(fcntl(fd, F_GETFL) & O_ACCMODE, O_RDONLY)
        XCTAssertEqual(snapshot?.residentPayloadBytes, 0)
        XCTAssertEqual(try stagedDirectories(), stagesBefore)
        try Data("the source has changed".utf8).write(to: source.file, options: .atomic)
        var hash = SHA256(), offset = 0
        while offset < snapshot!.byteCount {
            let chunk = try snapshot!.chunk(at: offset, maximumCount: 65_536)
            XCTAssertLessThanOrEqual(chunk.count, 65_536)
            hash.update(data: Data(chunk)); offset += chunk.count
        }
        XCTAssertEqual(hash.finalize().map { String(format: "%02x", $0) }.joined(), source.digest)
        XCTAssertThrowsError(try snapshot!.chunk(at: 0, maximumCount: 65_537))
        snapshot = nil
        XCTAssertEqual(fcntl(fd, F_GETFD), -1); XCTAssertEqual(errno, EBADF)
    }
    func testExpectedArtifactDigestAndLengthRejectBeforeNetworkAndCleanStage() throws {
        let source = try makeSource(size: 131_073)
        defer { try? FileManager.default.removeItem(at: source.directory) }
        let stagesBefore = try stagedDirectories()
        XCTAssertThrowsError(try ImmutablePrintPackage(file: source.file, expectedSHA256: String(repeating: "0", count: 64), expectedByteCount: 131_073)) { error in
            XCTAssertEqual((error as? TransferFailure)?.code, .integrityMismatch)
            XCTAssertEqual((error as? TransferFailure)?.remoteWriteState, .notAttempted)
        }
        XCTAssertThrowsError(try ImmutablePrintPackage(file: source.file, expectedSHA256: source.digest, expectedByteCount: 131_072)) { error in
            XCTAssertEqual((error as? TransferFailure)?.code, .packageChanged)
        }
        XCTAssertEqual(try stagedDirectories(), stagesBefore)
    }
    func testFileInputRejectsSymlinksAndOversizedManifestWithoutReading() throws {
        let source = try makeSource(size: 4)
        defer { try? FileManager.default.removeItem(at: source.directory) }
        let link = source.directory.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source.file)
        XCTAssertThrowsError(try ImmutablePrintPackage(file: link, expectedSHA256: source.digest, expectedByteCount: 4))
        XCTAssertThrowsError(try ImmutablePrintPackage(file: source.file, expectedSHA256: source.digest, expectedByteCount: ImmutablePrintPackage.maximumBytes + 1))
        XCTAssertEqual(ImmutablePrintPackage.maximumBytes, 1_073_741_824)
    }
    func testLargeFileStreamsBoundedUploadAndExactReadbackAfterSourceMutation() async throws {
        let size = 20 * 1024 * 1024 + 123
        let source = try makeSource(size: size)
        defer { try? FileManager.default.removeItem(at: source.directory) }
        let payload = try ImmutablePrintPackage(file: source.file, expectedSHA256: source.digest, expectedByteCount: size)
        XCTAssertEqual(payload.residentPayloadBytes, 0)
        try Data("new unapproved artifact".utf8).write(to: source.file, options: .atomic)
        let fixture = try Fixture(mode: "verify"), lease = try selection(), client = try fixture.client()
        let receipt = try await client.upload(payload, to: lease, accessCode: "TESTONLY")
        let uploadReport = try fixture.readJSON()
        XCTAssertEqual(uploadReport["sha256"] as? String, source.digest)
        XCTAssertEqual(uploadReport["bytes"] as? Int, size)
        let verified = try await client.verifyOwnedUpload(receipt, package: payload, selection: lease, accessCode: "TESTONLY")
        XCTAssertEqual(verified.bytesCompared, size)
        XCTAssertEqual(verified.sha256, source.digest)
        let readReport = try fixture.readJSON()
        XCTAssertEqual(readReport["data_resumed"] as? Bool, true)
        XCTAssertEqual(payload.residentPayloadBytes, 0)
    }
}
