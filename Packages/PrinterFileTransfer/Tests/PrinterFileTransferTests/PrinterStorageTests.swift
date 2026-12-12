import XCTest
import Foundation
import CryptoKit
import Security
import Darwin
@testable import PrinterFileTransfer
@testable import CameraTrustPolicy

private final class StorageFixtureVerifier: PeerVerifier {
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

/// Loopback-only storage server (storage_server.py): synthetic CA, the
/// literal synthetic credential TESTONLY, 127.0.0.1 only. Never a printer.
private final class StorageFixture {
    let directory: URL
    let process = Process()
    let output = Pipe()
    let terminated = DispatchSemaphore(value: 0)
    var port: UInt16 = 0
    init(mode: String, sessions: Int = 1, version: String = "1.3") throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("printer-storage-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let resource = try XCTUnwrap(Bundle.module.url(forResource: "storage_server", withExtension: "py", subdirectory: "Resources"))
        let helper = try XCTUnwrap(Bundle.module.url(forResource: "audited_tls_fixture", withExtension: "py", subdirectory: "Resources"))
        process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FTP_LOOPBACK_PYTHON"] ?? "/usr/bin/python3")
        process.arguments = [resource.path, helper.path, directory.path, version, mode, String(sessions)]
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
        while bytes.count < 65_536 {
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
    func client(idle: Double = 4) throws -> PrinterStorageClient {
        try PrinterStorageClient(testPort: port, limits: TransferLimits(wholeOperationSeconds: 20, idleSeconds: idle)) {
            try StorageFixtureVerifier(directory: self.directory, selection: $0)
        }
    }
}

private final class StorageProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [PrinterStorageProgress] = []
    func append(_ value: PrinterStorageProgress) { lock.lock(); values.append(value); lock.unlock() }
}

final class PrinterStorageTests: XCTestCase {
    private let fileBytes = Data((0..<300_123).map { UInt8(($0 * 31 + 7) % 251) })
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("printer-storage-out-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func lease() throws -> PrinterSelectionLease {
        try PrinterSelectionLease(serial: "SYNTHETICTEST", ipv4: "127.0.0.1", generation: UUID())
    }
    private func utc(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0, _ s: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: s))!
    }
    private func path(_ text: String) throws -> PrinterStoragePath { try PrinterStoragePath(relativePath: text) }
    private func failure(_ error: Error) -> TransferFailure? { error as? TransferFailure }

    // MARK: Paths (no network)

    func testPathComponentsRejectTraversalSeparatorsAndControlCharacters() throws {
        for good in ["Benchy.gcode.3mf", "notes with spaces.txt", "ü-file.3mf", "-rf", "a.b", "..."] {
            XCTAssertTrue(PrinterStoragePath.isValidComponent(good), good)
        }
        for bad in ["", ".", "..", "a/b", "a\\b", "bad\u{0}name", "bad\u{1}name", "line\nbreak", "del\u{7f}",
                    "c1\u{85}", "spoof\u{202e}gpj.3mf", "zero\u{200b}width", "   ", String(repeating: "x", count: 256)] {
            XCTAssertFalse(PrinterStoragePath.isValidComponent(bad), bad.debugDescription)
        }
        for bad in ["/abs", "a//b", "a/../b", "a/./b", "a/"] {
            XCTAssertThrowsError(try PrinterStoragePath(relativePath: bad), bad)
        }
        XCTAssertThrowsError(try PrinterStoragePath(components: Array(repeating: "a", count: 17)))
        let nested = try path("timelapse/video 1.mp4")
        XCTAssertEqual(nested.components, ["timelapse", "video 1.mp4"])
        XCTAssertEqual(nested.relativePath, "timelapse/video 1.mp4")
        XCTAssertEqual(nested.parent, try path("timelapse"))
        XCTAssertEqual(nested.name, "video 1.mp4")
        XCTAssertEqual(try path(""), .root)
        XCTAssertNil(PrinterStoragePath.root.commandArgument)
        XCTAssertEqual(try path("-rf").commandArgument, "./-rf")
        XCTAssertEqual(try path("~/a.3mf").commandArgument, "./~/a.3mf")
        XCTAssertEqual(nested.commandArgument, "./timelapse/video 1.mp4")
        XCTAssertThrowsError(try nested.appending(".."))
        XCTAssertThrowsError(try PrinterStorageDeleteConfirmation(file: .root))
    }

    // MARK: Listing parsers (no network)

    func testMLSDParserKeepsOnlySafeNamesAndParsesFacts() throws {
        let text = "type=cdir;modify=20261018101500; .\r\ntype=pdir; ..\r\ntype=dir;modify=20261017080000; timelapse\r\n" +
            "Type=File;Size=1234567;Modify=20261018093000.123; Benchy.gcode.3mf\r\n" +
            "type=file;size=42; notes with spaces.txt\r\ntype=file;size=10; ../escape.3mf\r\ntype=file;size=10; ..\r\n" +
            "type=OS.unix=slink:/etc; link\r\ntype=file;size=5; ü-file.3mf\r\ntype=file;size=5; bad\u{1}name.3mf\r\n" +
            "type=file;size=5; spoof\u{202e}gpj.3mf\r\ngarbage\r\ntype=file;size=-3; negative.3mf\r\n" +
            "type=file;size=7; Benchy.gcode.3mf\r\n"
        let parsed = try PrinterStorageListingParser.parse(Data(text.utf8), mode: .mlsd, directory: .root)
        XCTAssertEqual(parsed.entries.map(\.name), ["timelapse", "Benchy.gcode.3mf", "notes with spaces.txt", "ü-file.3mf"])
        XCTAssertEqual(parsed.skipped, 8)
        XCTAssertEqual(parsed.entries[0].kind, .directory); XCTAssertNil(parsed.entries[0].size)
        XCTAssertEqual(parsed.entries[0].modified, utc(2026, 10, 17, 8))
        XCTAssertEqual(parsed.entries[1].kind, .file); XCTAssertEqual(parsed.entries[1].size, 1_234_567)
        XCTAssertEqual(parsed.entries[1].modified, utc(2026, 10, 18, 9, 30))
        XCTAssertNil(parsed.entries[2].modified)
        let sub = try PrinterStorageListingParser.parse(Data("type=file;size=1; a.mp4\n".utf8), mode: .mlsd, directory: try path("timelapse"))
        XCTAssertEqual(sub.entries.first?.path, try path("timelapse/a.mp4"))
        XCTAssertThrowsError(try PrinterStorageListingParser.parse(Data(), mode: .automatic, directory: .root))
    }

    func testUnixListParserInfersYearAndKeepsSpaces() throws {
        let now = utc(2026, 10, 18, 12)
        let text = "total 12\r\n" +
            "drwxr-xr-x    2 0        0            4096 Oct 17 08:00 timelapse\r\n" +
            "-rw-r--r--    1 0        0         1234567 Oct 18 09:30 Benchy.gcode.3mf\r\n" +
            "-rw-r--r--    1 0        0              42 Jan  2  2025 notes with spaces.txt\r\n" +
            "-rw-r--r--    1 ftp ftp                 9 Dec 31 10:00 last year.3mf\r\n" +
            "-rw-r--r--    1 0 9 Oct 18 09:30 compact.3mf\r\n" +
            "lrwxrwxrwx    1 0        0               4 Oct 16 12:00 usb -> /mnt\r\n" +
            "-rw-r--r--    1 0        0              10 Oct 16 12:00 ../escape.3mf\r\n" +
            "drwxr-xr-x    2 0        0            4096 Oct 17 08:00 ..\r\n" +
            "this is not a listing line\r\n"
        let parsed = try PrinterStorageListingParser.parse(Data(text.utf8), mode: .list, directory: .root, now: now)
        XCTAssertEqual(parsed.entries.map(\.name), ["timelapse", "Benchy.gcode.3mf", "notes with spaces.txt", "last year.3mf", "compact.3mf", "usb"])
        XCTAssertEqual(parsed.entries.map(\.kind), [.directory, .file, .file, .file, .file, .unknown])
        XCTAssertEqual(parsed.entries[1].size, 1_234_567)
        XCTAssertEqual(parsed.entries[1].modified, utc(2026, 10, 18, 9, 30))
        XCTAssertEqual(parsed.entries[2].modified, utc(2025, 1, 2))
        XCTAssertEqual(parsed.entries[3].modified, utc(2025, 12, 31, 10))
        XCTAssertNil(parsed.entries[5].size)
        XCTAssertEqual(parsed.skipped, 2)
    }

    func testDOSListAndNLSTParsers() throws {
        let dos = "10-17-26  08:00AM       <DIR>          timelapse\r\n10-18-2026  09:30PM            1234567 Benchy.gcode.3mf\r\n" +
            "10-18-26  12:00PM                  5 two  spaces.3mf\r\n10-18-26  12:00AM     <DIR>   ..\r\n"
        let parsedDOS = try PrinterStorageListingParser.parse(Data(dos.utf8), mode: .list, directory: .root)
        XCTAssertEqual(parsedDOS.entries.map(\.name), ["timelapse", "Benchy.gcode.3mf", "two  spaces.3mf"])
        XCTAssertEqual(parsedDOS.entries[1].modified, utc(2026, 10, 18, 21, 30))
        XCTAssertEqual(parsedDOS.entries[2].modified, utc(2026, 10, 18, 12, 0))
        XCTAssertEqual(parsedDOS.entries[0].kind, .directory)
        let nlst = "timelapse\r\nBenchy.gcode.3mf\nsub/inner.3mf\r\n..\r\nfolder/\r\n\u{1}bad\r\n"
        let parsedNLST = try PrinterStorageListingParser.parse(Data(nlst.utf8), mode: .nlst, directory: .root)
        XCTAssertEqual(parsedNLST.entries.map(\.name), ["timelapse", "Benchy.gcode.3mf", "inner.3mf", "folder"])
        XCTAssertEqual(parsedNLST.entries.map(\.kind), [.unknown, .unknown, .unknown, .directory])
        XCTAssertEqual(parsedNLST.skipped, 1)
        let invalidUTF8 = Data([0x61, 0xff, 0x62, 13, 10])
        XCTAssertEqual(try PrinterStorageListingParser.parse(invalidUTF8, mode: .nlst, directory: .root).skipped, 1)
    }

    func testListingEntryBound() throws {
        let lines = (0...PrinterStorageListingParser.maximumEntries).map { "f\($0).3mf" }.joined(separator: "\r\n")
        XCTAssertThrowsError(try PrinterStorageListingParser.parse(Data(lines.utf8), mode: .nlst, directory: .root)) {
            XCTAssertEqual(self.failure($0)?.code, .tooLarge)
        }
    }

    func testReplyParserAcceptsUTF8TextButRejectsControlBytes() throws {
        var parser = StorageReplyParser()
        let replies = try parser.append(Array("150 Opening data for ü.3mf\r\n226-Done\r\n line\r\n226 End\r\n".utf8))
        XCTAssertEqual(replies.map(\.code), [150, 226])
        XCTAssertEqual(replies[1].lines.count, 3)
        var bad = StorageReplyParser()
        XCTAssertThrowsError(try bad.append(Array("200 ok\u{1}\r\n".utf8)))
        var bare = StorageReplyParser()
        XCTAssertThrowsError(try bare.append(Array("200 ok\n".utf8)))
    }

    // MARK: File-service trust (same synthetic signed fixtures as MQTT and Windows)

    func testLegacyV1PinMatchesExactlyOneBundledRoot() throws {
        let anchors = try CameraBootstrapCandidate.vendorAnchors(PrinterTrustResources.bundledData())
        let pins = anchors.map { root in
            SHA256.hash(data: SecCertificateCopyData(root) as Data).map { String(format: "%02x", $0) }.joined()
        }
        XCTAssertEqual(pins.filter { $0 == VendorChainCompletionPolicy.ftpsV1IssuerSHA256 }.count, 1)
    }

    func testLegacyV1DirectIssuerAndIdenticalLiveLeafOnly() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Studio/Tests/TrustFixtures").standardizedFileURL
        func der(_ name: String) throws -> Data {
            try Data(contentsOf: fixtures.appendingPathComponent("scoped-\(name).der"))
        }
        let root = try der("allowed"), other = try der("other-trusted")
        let anchors = try [root, other].map { try XCTUnwrap(SecCertificateCreateWithData(nil, $0 as CFData)) }
        let pin = SHA256.hash(data: root).map { String(format: "%02x", $0) }.joined()
        let date = utc(2026, 12, 7, 10, 26, 39)
        let serial = "TESTH2C123456789"
        let selection = try CameraSelection(serial: serial, ip: "127.0.0.1", generation: UUID())
        let mismatched = try CameraSelection(serial: serial.lowercased(), ip: "127.0.0.1", generation: UUID())
        let leaf = try der("v1-direct"), alternate = try der("v1-other-direct")
        let normal = try der("v3-normal-other")
        let expired = date.addingTimeInterval(90 * 86400)
        func policy(_ chain: [Data], for printer: CameraSelection? = nil, at time: Date? = nil) throws -> VendorChainCompletionPolicy {
            try VendorChainCompletionPolicy(sourceDER: chain, selection: printer ?? selection,
                anchors: anchors, at: time ?? date, ftpsV1Issuer: pin)
        }

        // Reproduce the original v3-only rejection even with a valid native
        // path. Camera bootstrap and the real production pin remain strict.
        XCTAssertThrowsError(try VendorChainCompletionPolicy(sourceDER: [leaf], selection: selection, anchors: anchors, at: date))
        XCTAssertThrowsError(try CameraBootstrapCandidate.makeCandidate(sourceDER: [leaf], selection: selection,
            anchors: anchors, at: .init(wall: date)))
        XCTAssertThrowsError(try VendorChainCompletionPolicy(sourceDER: [leaf], selection: selection,
            anchors: anchors, at: date, ftpsV1Issuer: VendorChainCompletionPolicy.ftpsV1IssuerSHA256))
        let legacy = try policy([leaf])
        try legacy.validateTransferPeer(peerDER: [leaf], at: date)
        try legacy.validateTransferPeer(peerDER: [leaf, root], at: date)
        XCTAssertThrowsError(try legacy.validateCameraPeer(peerDER: [leaf], at: date))
        XCTAssertThrowsError(try legacy.validateTransferPeer(peerDER: [], at: date))
        XCTAssertThrowsError(try legacy.validateTransferPeer(peerDER: [alternate], at: date))
        XCTAssertThrowsError(try legacy.validateTransferPeer(peerDER: [normal], at: date))
        XCTAssertThrowsError(try legacy.validateTransferPeer(peerDER: [leaf], at: expired))
        let modern = try policy([normal])
        try modern.validateTransferPeer(peerDER: [normal], at: date)
        XCTAssertThrowsError(try modern.validateTransferPeer(peerDER: [leaf], at: date))

        var tampered = leaf
        tampered[tampered.count - 1] ^= 1
        XCTAssertThrowsError(try policy([tampered]))
        XCTAssertThrowsError(try policy([leaf], for: mismatched))
        XCTAssertThrowsError(try policy([leaf], at: expired))
        XCTAssertThrowsError(try policy([leaf], at: date.addingTimeInterval(-10 * 86400)))
        XCTAssertThrowsError(try policy([alternate]))
        let noConstraints = try der("v3-missing-basic-allowed")
        let throughCA = try [der("v1-via-intermediate"), der("intermediate")]
        let throughV1 = try [der("v1-via-v1-intermediate"), der("v1-intermediate")]
        XCTAssertThrowsError(try policy([noConstraints]))
        XCTAssertThrowsError(try policy(throughCA))
        XCTAssertThrowsError(try policy(throughV1))
    }

    // MARK: Listing over protected, resumed sessions

    func testLegacyV1StorageListsModelsWithSameVerifiedLeaf() async throws {
        let fixture = try StorageFixture(mode: "legacy-v1", version: "1.3")
        let client = PrinterStorageClient(testPort: fixture.port, limits: try TransferLimits()) {
            try legacyFTPSVerifier(directory: fixture.directory, selection: $0)
        }
        let listing = try await client.list(.root, selection: lease(), accessCode: "TESTONLY")
        XCTAssertEqual(listing.serverCompletionCode, 226)
        XCTAssertTrue(listing.entries.contains { $0.name == "Benchy.gcode.3mf" })
        let report = try fixture.readJSON()
        XCTAssertEqual(report["commands"] as? [String], ["USER", "PASS", "PBSZ", "PROT", "TYPE", "EPSV", "MLSD", "QUIT"])
        XCTAssertEqual(report["data_resumed"] as? Bool, true)
    }

    func testLegacyV1ReplacementWithSameIssuerAndSerialFailsBeforeLogin() async throws {
        let fixture = try StorageFixture(mode: "legacy-v1-replaced", version: "1.2")
        let client = PrinterStorageClient(testPort: fixture.port, limits: try TransferLimits()) {
            try legacyFTPSVerifier(directory: fixture.directory, selection: $0)
        }
        do {
            _ = try await client.list(.root, selection: lease(), accessCode: "TESTONLY")
            XCTFail("Accepted a different v1 file service leaf")
        } catch {
            XCTAssertEqual(failure(error)?.code, .certificateRejected)
            XCTAssertEqual(failure(error)?.remoteWriteState, .notAttempted)
        }
        let report = try fixture.readJSON()
        XCTAssertEqual(report["commands"] as? [String], [])
        XCTAssertEqual(report["data_resumed"] as? Bool, false)
    }

    func testListRootWithMLSD() async throws {
        let fixture = try StorageFixture(mode: "mlsd")
        let listing = try await fixture.client().list(.root, selection: lease(), accessCode: "TESTONLY")
        XCTAssertEqual(listing.mode, .mlsd)
        XCTAssertEqual(listing.serverCompletionCode, 226)
        XCTAssertEqual(listing.entries.map(\.name), ["timelapse", "Benchy.gcode.3mf", "notes with spaces.txt", "ü-file.3mf"])
        XCTAssertEqual(listing.skippedLines, 7)
        let report = try fixture.readJSON()
        XCTAssertEqual(report["commands"] as? [String], ["USER", "PASS", "PBSZ", "PROT", "TYPE", "EPSV", "MLSD", "QUIT"])
        XCTAssertEqual((report["arguments"] as? [String])?[6], "")
        XCTAssertEqual(report["data_resumed"] as? Bool, true)
    }

    func testListSubdirectorySendsOnlyTheValidatedRelativePath() async throws {
        let fixture = try StorageFixture(mode: "mlsd-sub", version: "1.2")
        let listing = try await fixture.client().list(try path("timelapse"), mode: .mlsd, selection: lease(), accessCode: "TESTONLY")
        XCTAssertEqual(listing.entries.map(\.path), [try path("timelapse/video_1.mp4")])
        let report = try fixture.readJSON()
        XCTAssertEqual((report["arguments"] as? [String])?[6], "./timelapse")
    }

    func testAutomaticListingFallsBackToLISTInAFreshSession() async throws {
        let fixture = try StorageFixture(mode: "list-unix", sessions: 2)
        let listing = try await fixture.client().list(.root, selection: lease(), accessCode: "TESTONLY")
        XCTAssertEqual(listing.mode, .list)
        XCTAssertEqual(Set(listing.entries.map(\.name)), ["timelapse", "Benchy.gcode.3mf", "notes with spaces.txt", "usb"])
        let first = try fixture.readJSON(), second = try fixture.readJSON()
        XCTAssertEqual(first["commands"] as? [String], ["USER", "PASS", "PBSZ", "PROT", "TYPE", "EPSV", "MLSD", "QUIT"])
        XCTAssertEqual(second["commands"] as? [String], ["USER", "PASS", "PBSZ", "PROT", "TYPE", "EPSV", "LIST", "QUIT"])
    }

    func testAutomaticListingFallsBackToNLSTAndDOSFormatParses() async throws {
        let nlst = try StorageFixture(mode: "nlst", sessions: 3)
        let names = try await nlst.client().list(.root, selection: lease(), accessCode: "TESTONLY")
        XCTAssertEqual(names.mode, .nlst)
        XCTAssertEqual(names.entries.map(\.name), ["timelapse", "Benchy.gcode.3mf", "inner.3mf"])
        let dos = try StorageFixture(mode: "list-dos", sessions: 2)
        let listing = try await dos.client().list(.root, selection: lease(), accessCode: "TESTONLY")
        XCTAssertEqual(listing.entries.map(\.name), ["timelapse", "Benchy.gcode.3mf", "two  spaces.3mf"])
    }

    func testNoListingCommandAndMissingDirectoryAreRemoteRefusals() async throws {
        let none = try StorageFixture(mode: "none", sessions: 3)
        do { _ = try await none.client().list(.root, selection: lease(), accessCode: "TESTONLY"); XCTFail("Listing accepted") }
        catch { XCTAssertEqual(failure(error)?.code, .remoteRejected); XCTAssertEqual(failure(error)?.replyCode, 500) }
        let missing = try StorageFixture(mode: "missing")
        do { _ = try await missing.client().list(try path("timelapse"), selection: lease(), accessCode: "TESTONLY"); XCTFail("Listing accepted") }
        catch { XCTAssertEqual(failure(error)?.code, .remoteRejected); XCTAssertEqual(failure(error)?.replyCode, 550) }
        // A 550 is an answer about the directory, not an unsupported command: no fallback session.
        let report = try missing.readJSON()
        XCTAssertEqual((report["commands"] as? [String])?.filter { $0 == "LIST" || $0 == "NLST" }, [])
    }

    func testCoalescedPreliminaryAndFinalRepliesAndEmptyListing() async throws {
        let coalesced = try StorageFixture(mode: "mlsd-coalesced")
        let listing = try await coalesced.client().list(.root, mode: .mlsd, selection: lease(), accessCode: "TESTONLY")
        XCTAssertEqual(listing.entries.count, 4)
        let empty = try StorageFixture(mode: "mlsd-empty")
        let none = try await empty.client().list(.root, mode: .mlsd, selection: lease(), accessCode: "TESTONLY")
        XCTAssertTrue(none.entries.isEmpty)
    }

    func testListingByteBound() async throws {
        let fixture = try StorageFixture(mode: "mlsd-large")
        do { _ = try await fixture.client().list(.root, mode: .mlsd, selection: lease(), accessCode: "TESTONLY"); XCTFail("Unbounded listing") }
        catch { XCTAssertEqual(failure(error)?.code, .tooLarge) }
    }

    func testDataChannelWithoutResumptionIsRefused() async throws {
        let fixture = try StorageFixture(mode: "no-resumption")
        do { _ = try await fixture.client().list(.root, mode: .mlsd, selection: lease(), accessCode: "TESTONLY"); XCTFail("Fresh data session accepted") }
        catch { XCTAssertEqual(failure(error)?.code, .sessionNotResumed) }
    }

    func testAuthenticationRefusalSendsNothingElse() async throws {
        let fixture = try StorageFixture(mode: "mlsd")
        do { _ = try await fixture.client().list(.root, selection: lease(), accessCode: "WRONGCODE"); XCTFail("Refused login accepted") }
        catch { XCTAssertEqual(failure(error)?.code, .remoteRejected); XCTAssertEqual(failure(error)?.replyCode, 530) }
        let report = try fixture.readJSON()
        XCTAssertEqual(report["commands"] as? [String], ["USER", "PASS"])
    }

    // MARK: Download

    func testDownloadWritesExactBytesToAnExclusivePrivateFile() async throws {
        let fixture = try StorageFixture(mode: "download"), log = StorageProgressLog()
        let destination = scratch.appendingPathComponent("download.part")
        let receipt = try await fixture.client().download(try path("Benchy.gcode.3mf"), to: destination, selection: lease(),
                                                          accessCode: "TESTONLY") { log.append($0) }
        XCTAssertEqual(receipt.byteCount, Int64(fileBytes.count)); XCTAssertEqual(receipt.declaredSize, Int64(fileBytes.count))
        XCTAssertEqual(receipt.serverCompletionCode, 226)
        XCTAssertEqual(try Data(contentsOf: destination), fileBytes)
        XCTAssertEqual(receipt.sha256, SHA256.hash(data: fileBytes).map { String(format: "%02x", $0) }.joined())
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(log.values.last?.receivedBytes, Int64(fileBytes.count))
        XCTAssertEqual(log.values.map(\.receivedBytes), log.values.map(\.receivedBytes).sorted())
        let report = try fixture.readJSON()
        XCTAssertEqual(report["commands"] as? [String], ["USER", "PASS", "PBSZ", "PROT", "TYPE", "SIZE", "EPSV", "RETR", "QUIT"])
        XCTAssertEqual((report["arguments"] as? [String])?[5], "./Benchy.gcode.3mf", "SIZE")
        XCTAssertEqual((report["arguments"] as? [String])?[7], "./Benchy.gcode.3mf", "RETR")
        XCTAssertEqual(report["data_resumed"] as? Bool, true)
    }

    func testDownloadWithoutSizeIsBoundedOnly() async throws {
        let fixture = try StorageFixture(mode: "download-nosize")
        let destination = scratch.appendingPathComponent("nosize.part")
        let receipt = try await fixture.client().download(try path("timelapse/video_1.mp4"), to: destination,
                                                          selection: lease(), accessCode: "TESTONLY")
        XCTAssertNil(receipt.declaredSize)
        XCTAssertEqual(try Data(contentsOf: destination), fileBytes)
    }

    func testDownloadRejectsOversizeBeforeRETRAndRemovesTheFile() async throws {
        let fixture = try StorageFixture(mode: "download-oversize")
        let destination = scratch.appendingPathComponent("big.part")
        do { _ = try await fixture.client().download(try path("big.3mf"), to: destination, selection: lease(), accessCode: "TESTONLY"); XCTFail("Oversize accepted") }
        catch { XCTAssertEqual(failure(error)?.code, .tooLarge) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let report = try fixture.readJSON()
        XCTAssertFalse((report["commands"] as? [String] ?? []).contains("RETR"))
    }

    func testDownloadStopsAtTheCallerBoundWhenSizeIsUnknown() async throws {
        let fixture = try StorageFixture(mode: "download-unbounded")
        let destination = scratch.appendingPathComponent("unbounded.part")
        do {
            _ = try await fixture.client().download(try path("a.mp4"), to: destination, maximumBytes: 400_000,
                                                    selection: lease(), accessCode: "TESTONLY")
            XCTFail("Unbounded download accepted")
        } catch { XCTAssertEqual(failure(error)?.code, .tooLarge) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: Prefix (the plate picture sits at the start of a print file)

    func testPrefixOfALongerFileReturnsExactlyTheBoundAndStopsThere() async throws {
        let fixture = try StorageFixture(mode: "download")
        let prefix = try await fixture.client().readPrefix(try path("cache/Benchy.gcode.3mf"), maximumBytes: 70_000,
                                                           selection: lease(), accessCode: "TESTONLY")
        XCTAssertEqual(prefix.data, fileBytes.prefix(70_000)); XCTAssertEqual(prefix.declaredSize, Int64(fileBytes.count))
        XCTAssertFalse(prefix.isWholeFile)
        let report = try fixture.readJSON()
        let commands = report["commands"] as? [String] ?? []
        XCTAssertEqual(Array(commands.prefix(8)), ["USER", "PASS", "PBSZ", "PROT", "TYPE", "SIZE", "EPSV", "RETR"])
        XCTAssertFalse(commands.contains("DELE") || commands.contains("STOR"), "Reading a prefix writes nothing")
        XCTAssertEqual((report["arguments"] as? [String])?[7], "./cache/Benchy.gcode.3mf", "RETR")
        XCTAssertEqual(report["data_resumed"] as? Bool, true)
    }

    func testPrefixOfAShorterFileIsTheWholeFile() async throws {
        let fixture = try StorageFixture(mode: "download")
        let prefix = try await fixture.client().readPrefix(try path("Benchy.gcode.3mf"), maximumBytes: 1_000_000,
                                                           selection: lease(), accessCode: "TESTONLY")
        XCTAssertEqual(prefix.data, fileBytes); XCTAssertTrue(prefix.isWholeFile)
        let report = try fixture.readJSON()
        XCTAssertEqual(report["commands"] as? [String], ["USER", "PASS", "PBSZ", "PROT", "TYPE", "SIZE", "EPSV", "RETR", "QUIT"])
    }

    func testPrefixWorksWithoutSizeAndNeverReturnsMoreThanTheBound() async throws {
        let fixture = try StorageFixture(mode: "download-unbounded")
        let prefix = try await fixture.client().readPrefix(try path("a.mp4"), maximumBytes: 400_000,
                                                           selection: lease(), accessCode: "TESTONLY")
        XCTAssertNil(prefix.declaredSize); XCTAssertFalse(prefix.isWholeFile)
        XCTAssertEqual(prefix.data, (fileBytes + fileBytes).prefix(400_000))
    }

    func testPrefixRefusesAShortFileAMissingFileAndBadBounds() async throws {
        do { _ = try await StorageFixture(mode: "download-short").client().readPrefix(try path("a.3mf"), maximumBytes: 1_000_000, selection: lease(), accessCode: "TESTONLY"); XCTFail("Short file accepted") }
        catch { XCTAssertEqual(failure(error)?.code, .integrityMismatch) }
        do { _ = try await StorageFixture(mode: "retr-refused").client().readPrefix(try path("gone.3mf"), maximumBytes: 1000, selection: lease(), accessCode: "TESTONLY"); XCTFail("Missing file accepted") }
        catch { XCTAssertEqual(failure(error)?.code, .remoteRejected) }
        let fixture = try StorageFixture(mode: "download")
        for bound in [0, PrinterStorageClient.maximumPrefixBytes + 1] {
            do { _ = try await fixture.client().readPrefix(try path("a.3mf"), maximumBytes: bound, selection: lease(), accessCode: "TESTONLY"); XCTFail("Bound accepted") }
            catch { XCTAssertEqual(failure(error)?.code, .invalidInput) }
        }
    }

    func testShortDownloadIsAnIntegrityFailure() async throws {
        let fixture = try StorageFixture(mode: "download-short")
        let destination = scratch.appendingPathComponent("short.part")
        do { _ = try await fixture.client().download(try path("a.3mf"), to: destination, selection: lease(), accessCode: "TESTONLY"); XCTFail("Short download accepted") }
        catch { XCTAssertEqual(failure(error)?.code, .integrityMismatch) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testMissingFileIsRefusedAndExistingDestinationIsNeverTouched() async throws {
        let missing = try StorageFixture(mode: "retr-refused")
        let destination = scratch.appendingPathComponent("missing.part")
        do { _ = try await missing.client().download(try path("gone.3mf"), to: destination, selection: lease(), accessCode: "TESTONLY"); XCTFail("Missing file accepted") }
        catch { XCTAssertEqual(failure(error)?.code, .remoteRejected); XCTAssertEqual(failure(error)?.replyCode, 550) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        let unused = try StorageFixture(mode: "download", sessions: 0)
        let existing = scratch.appendingPathComponent("existing")
        try Data("keep".utf8).write(to: existing)
        do { _ = try await unused.client().download(try path("a.3mf"), to: existing, selection: lease(), accessCode: "TESTONLY"); XCTFail("Overwrite accepted") }
        catch { XCTAssertEqual(failure(error)?.code, .invalidInput) }
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        let link = scratch.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: scratch.appendingPathComponent("target"))
        do { _ = try await unused.client().download(try path("a.3mf"), to: link, selection: lease(), accessCode: "TESTONLY"); XCTFail("Symlink followed") }
        catch { XCTAssertEqual(failure(error)?.code, .invalidInput) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("target").path))
    }

    func testTildeAndDashPathsAreShieldedSoTheServerCannotExpandThem() async throws {
        let tilde = try path("~/a.3mf")
        let download = try StorageFixture(mode: "download")
        _ = try await download.client().download(tilde, to: scratch.appendingPathComponent("tilde.part"), selection: lease(), accessCode: "TESTONLY")
        let retrieved = try download.readJSON()
        XCTAssertEqual((retrieved["arguments"] as? [String])?[5], "./~/a.3mf", "SIZE")
        XCTAssertEqual((retrieved["arguments"] as? [String])?[7], "./~/a.3mf", "RETR")
        let delete = try StorageFixture(mode: "delete")
        _ = try await delete.client().delete(try PrinterStorageDeleteConfirmation(file: tilde), selection: lease(), accessCode: "TESTONLY")
        let deleted = try delete.readJSON()
        XCTAssertEqual(deleted["commands"] as? [String], ["USER", "PASS", "DELE", "QUIT"])
        XCTAssertEqual((deleted["arguments"] as? [String])?[2], "./~/a.3mf", "DELE")
        let listing = try StorageFixture(mode: "mlsd-sub")
        _ = try await listing.client().list(try path("~"), mode: .mlsd, selection: lease(), accessCode: "TESTONLY")
        XCTAssertEqual((try listing.readJSON()["arguments"] as? [String])?[6], "./~", "MLSD")
    }

    // MARK: Delete

    func testDeleteSendsOneDELEWithASingleUseConfirmation() async throws {
        let fixture = try StorageFixture(mode: "delete")
        let client = try fixture.client(), confirmation = try PrinterStorageDeleteConfirmation(file: try path("-old.3mf"))
        let receipt = try await client.delete(confirmation, selection: lease(), accessCode: "TESTONLY")
        XCTAssertEqual(receipt.serverCompletionCode, 250)
        XCTAssertTrue(confirmation.isUsed)
        let report = try fixture.readJSON()
        XCTAssertEqual(report["commands"] as? [String], ["USER", "PASS", "DELE", "QUIT"])
        XCTAssertEqual((report["arguments"] as? [String])?[2], "./-old.3mf")
        do { _ = try await client.delete(confirmation, selection: lease(), accessCode: "TESTONLY"); XCTFail("Confirmation reused") }
        catch { XCTAssertEqual(failure(error)?.code, .invalidInput) }
    }

    func testRefusedDeleteIsNotUncertainButASilentOneIs() async throws {
        let refused = try StorageFixture(mode: "delete-refused")
        do {
            _ = try await refused.client().delete(try PrinterStorageDeleteConfirmation(file: try path("a.3mf")), selection: lease(), accessCode: "TESTONLY")
            XCTFail("Refused delete accepted")
        } catch {
            XCTAssertEqual(failure(error)?.code, .remoteRejected); XCTAssertEqual(failure(error)?.replyCode, 550)
            XCTAssertEqual(failure(error)?.remoteWriteState, .notAttempted)
        }
        let silent = try StorageFixture(mode: "delete-silent")
        do {
            _ = try await silent.client(idle: 0.3).delete(try PrinterStorageDeleteConfirmation(file: try path("a.3mf")), selection: lease(), accessCode: "TESTONLY")
            XCTFail("Unanswered delete accepted")
        } catch {
            XCTAssertEqual(failure(error)?.code, .timeout)
            XCTAssertEqual(failure(error)?.remoteWriteState, .uncertain)
        }
    }

    func testStaleSelectionIsRejectedBeforeConnecting() async throws {
        let fixture = try StorageFixture(mode: "mlsd", sessions: 0), stale = try lease()
        stale.invalidate()
        do { _ = try await fixture.client().list(.root, selection: stale, accessCode: "TESTONLY"); XCTFail("Stale selection accepted") }
        catch { XCTAssertEqual(failure(error)?.code, .staleSelection) }
    }
}
