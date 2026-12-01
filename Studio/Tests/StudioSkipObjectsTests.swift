import CryptoKit
import Foundation
import XCTest
@testable import Studio

@MainActor final class StudioSkipObjectsTests: XCTestCase {
    private let instant = Date(timeIntervalSince1970: 1_700_000_100)
    private func context(session: UUID = UUID(), job: String = "71", skipped: Set<Int> = []) -> StudioSkipObjectsContext {
        .init(task: .init(transportSessionID: session, printerSerialSHA256: String(repeating: "a", count: 64),
                         jobID: job, taskID: nil, filename: "opaque-current-job", state: "RUNNING",
                         receivedAt: instant, receivedUptime: 100), plate: 2, skipped: skipped,
              supportsSkip: true, supportsProjectFiles: true, ordinaryFDM: true)
    }
    /// Bambu turns skipping off in every calibration mode (GCode.cpp:2584): a
    /// flow dynamics test print, named by its job, is never an ordinary job.
    func testCalibrationPrintsAreNotOrdinaryJobs() throws {
        let task = StudioPrinterTaskIdentity(transportSessionID: UUID(), printerSerialSHA256: String(repeating: "a", count: 64),
                                             jobID: "71", taskID: nil, filename: "studio-calibration.gcode.3mf", state: "RUNNING",
                                             receivedAt: instant, receivedUptime: 100)
        let receipt = StudioDeviceStore.TransportReceipt(receivedAt: instant, receivedUptime: 100)
        func ordinary(_ name: String) throws -> Bool? {
            let report: [String: Any] = ["print": ["command": "push_status", "plate_idx": 1, "s_obj": [Int](), "fun": "1000000000000000",
                                                   "device": ["type": 1], "print_type": "local", "subtask_name": name]]
            let data = try JSONSerialization.data(withJSONObject: report)
            return StudioSkipObjectsContext.updated(nil, data: data, task: task, receipt: receipt)?.ordinaryFDM
        }
        XCTAssertEqual(try ordinary("Benchy"), true)
        for name in ["auto_pa_line_calib_mode", "pa_line_calib_mode", "pa_pattern_calib_mode", "flow_rate_coarse_calib_mode"] {
            XCTAssertEqual(try ordinary(name), false, name)
        }
    }

    private func xml(objects:[(Int, String)] = [(37, "Clip A"), (99, "Clip B"), (101, "Support sample")], enabled: Bool = true) -> Data {
        Data(("<config><plate><metadata key=\"index\" value=\"2\"/><metadata key=\"label_object_enabled\" value=\"\(enabled)\"/>" +
              objects.map { "<object identify_id=\"\($0.0)\" name=\"\($0.1)\"/>" }.joined() + "</plate></config>").utf8)
    }
    private func frame(sequence: Int = 1, result: Int = 0, reply: [String: Any], payload: Data) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: ["sequence": sequence, "result": result, "reply": reply], options: [.sortedKeys])
        data.append(Data("\n\n".utf8)); data.append(payload); return data
    }
    private func samples(_ bytes: Data, badMD5: Bool = false, sequence: Int = 1) throws -> [Data] {
        let info = try JSONSerialization.data(withJSONObject: ["result": 0, "size": bytes.count])
        let middle = bytes.count / 2
        return [try frame(sequence: sequence, reply: ["mem_dl_param_size": info.count], payload: info),
                try frame(sequence: sequence, result: 1, reply: ["offset": 0, "total": bytes.count, "size": middle], payload: Data(bytes.prefix(middle))),
                try frame(sequence: sequence, reply: ["offset": middle, "total": bytes.count, "size": bytes.count - middle,
                                  "file_md5": badMD5 ? String(repeating: "0", count: 32) : Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()],
                          payload: Data(bytes.suffix(bytes.count - middle)))]
    }
    func testSkipCommandUsesAppRouteAndOptionalQoSOneButNotPrintOnlyHelperRoute() throws {
        var fields = try StudioSkipObjectsCommand.fields([99, 37]); fields["sequence_id"] = "30001"
        let data = try JSONSerialization.data(withJSONObject: ["print": fields])
        let packet = try StudioMQTTCodec.appPrinterCommand(serial: "31BTEST000001", json: data, packetID: 9)
        XCTAssertEqual(packet.first, 0x32)
        XCTAssertTrue(StudioMQTTCodec.acknowledgedRoutes.contains("print.skip_objects"))
        XCTAssertThrowsError(try StudioMQTTCodec.printerCommand(serial: "31BTEST000001", json: data),
                             "The separate print-only Mac helper must not gain actuator routes")
    }

    func testCatalogUsesExactCurrentPlateLabelsAndRejectsAmbiguousIDs() throws {
        let catalog = try StudioSkipObjectsCatalog.read(xml(), plate: 2)
        XCTAssertEqual(catalog.objects.map(\.id), [37, 99, 101]); XCTAssertEqual(catalog.objects[0].name, "Clip A")
        XCTAssertThrowsError(try StudioSkipObjectsCatalog.read(xml(), plate: 1))
        XCTAssertThrowsError(try StudioSkipObjectsCatalog.read(xml(enabled: false), plate: 2)) { XCTAssertEqual($0 as? StudioSkipObjectsError, .labelsDisabled) }
        XCTAssertThrowsError(try StudioSkipObjectsCatalog.read(xml(objects: [(37, "A"), (37, "B")]), plate: 2))
        XCTAssertThrowsError(try StudioSkipObjectsCatalog.read(xml(objects: [(0, "A")]), plate: 2))
        XCTAssertThrowsError(try StudioSkipObjectsCatalog.read(xml(objects: (1...65).map { ($0, "Part \($0)") }), plate: 2)) {
            XCTAssertEqual($0 as? StudioSkipObjectsError, .tooManyObjects)
        }
        XCTAssertThrowsError(try StudioSkipObjectsCatalog.read(Data("<!DOCTYPE config [<!ENTITY x SYSTEM 'file:///never-read'>]><config/>".utf8), plate: 2))
    }
    func testExactReadOnlyCurrentProjectRequestAndVerifiedFragments() throws {
        let request = try StudioCurrentProjectCodec.request(sequence: 1)
        let split = try XCTUnwrap(request.range(of: Data("\n\n".utf8)))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: request[..<split.lowerBound]) as? [String: Any])
        let req = try XCTUnwrap(root["req"] as? [String: Any])
        let parameter = Data(request[split.upperBound...])
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: parameter) as? [String: Any])
        XCTAssertEqual(root["cmdtype"] as? Int, 4); XCTAssertEqual(req["path"] as? String, "mem:/16")
        XCTAssertEqual(req["offset"] as? Int, 0); XCTAssertEqual(req["mem_dl_param_size"] as? Int, parameter.count)
        XCTAssertEqual(fields["command"] as? String, "get_project_file")
        XCTAssertEqual(fields["file_rel_path"] as? String, "Metadata/slice_info.config")
        XCTAssertFalse(String(decoding: request, as: UTF8.self).contains("skip_objects"))
        let download = StudioCurrentProjectCodec.Download(sequence: 1)
        for sample in try samples(xml()) { try download.consume(sample) }
        XCTAssertEqual(try download.finish(), xml())
        XCTAssertThrowsError(try download.consume(samples(xml())[0]), "Completed requests reject replay")
    }
    func testWrongSequenceGapsDuplicatesTruncationAndChecksumAreRejected() throws {
        let bytes = xml(), valid = try samples(bytes)
        let wrong = StudioCurrentProjectCodec.Download(sequence: 2)
        XCTAssertThrowsError(try wrong.consume(valid[0]))
        let duplicate = StudioCurrentProjectCodec.Download(sequence: 1)
        try duplicate.consume(valid[0]); try duplicate.consume(valid[1])
        XCTAssertThrowsError(try duplicate.consume(valid[1]))
        let gap = StudioCurrentProjectCodec.Download(sequence: 1)
        try gap.consume(valid[0]); XCTAssertThrowsError(try gap.consume(valid[2]))
        let truncated = StudioCurrentProjectCodec.Download(sequence: 1)
        try truncated.consume(valid[0]); try truncated.consume(valid[1]); XCTAssertThrowsError(try truncated.finish())
        let bad = StudioCurrentProjectCodec.Download(sequence: 1), invalid = try samples(bytes, badMD5: true)
        try bad.consume(invalid[0]); try bad.consume(invalid[1])
        XCTAssertThrowsError(try bad.consume(invalid[2])) { XCTAssertEqual($0 as? StudioSkipObjectsError, .checksum) }
        let oversized = try JSONSerialization.data(withJSONObject: ["result": 0, "size": (4 << 20) + 1])
        XCTAssertThrowsError(try StudioCurrentProjectCodec.Download(sequence: 1).consume(frame(reply: ["mem_dl_param_size": oversized.count], payload: oversized)))
    }
    func testMetadataProviderIsTaskBoundAndCleansUpOnJobChange() async throws {
        let before = context(), next = context(job: "72")
        var current: StudioSkipObjectsContext? = before
        let transport = FakeCurrentProject(binding: before.binding, samples: try samples(xml()))
        transport.beforeReturn = { current = next }
        let store = StudioSkipObjectsStore()
        await store.load(current: { current }, factory: { _ in transport })
        XCTAssertNil(store.catalog); XCTAssertEqual(transport.requests.count, 1); XCTAssertEqual(transport.cancels, 1)
        XCTAssertEqual(store.message, StudioSkipObjectsError.jobChanged.localizedDescription)
        XCTAssertEqual(transport.timeout, 12); XCTAssertEqual(transport.controlType, 0x3001)
        let missing = StudioSkipObjectsStore()
        await missing.load(current: { before }, factory: nil)
        XCTAssertNil(missing.catalog); XCTAssertEqual(missing.message, StudioSkipObjectsError.unavailableTransport.localizedDescription)
    }
    func testReloadCannotAcceptAnOlderDownloadSequence() async throws {
        let live = context(), store = StudioSkipObjectsStore()
        let old = FakeCurrentProject(binding: live.binding, samples: try samples(xml()))
        await store.load(current: { live }, factory: { _ in old })
        XCTAssertNotNil(store.catalog)
        let replay = FakeCurrentProject(binding: live.binding, samples: try samples(xml()))
        await store.load(current: { live }, factory: { _ in replay })
        XCTAssertNil(store.catalog)
        XCTAssertEqual(store.message, StudioSkipObjectsError.malformedTransfer.localizedDescription)
        XCTAssertEqual(replay.cancels, 1)
    }

    func testSelectionNeverUsesModelIndicesAndNeverConvertsAllToStop() async throws {
        let live = context(skipped: [101]), store = StudioSkipObjectsStore()
        let transport = FakeCurrentProject(binding: live.binding, samples: try samples(xml()))
        await store.load(current: { live }, factory: { _ in transport })
        store.selection = [1]
        XCTAssertThrowsError(try store.review(current: live)) { XCTAssertEqual($0 as? StudioSkipObjectsError, .unknownObject) }
        store.selection = [101]
        XCTAssertThrowsError(try store.review(current: live)) { XCTAssertEqual($0 as? StudioSkipObjectsError, .alreadySkipped) }
        store.selection = [37, 99]
        XCTAssertThrowsError(try store.review(current: live)) { XCTAssertEqual($0 as? StudioSkipObjectsError, .wouldStopPrint) }
        store.selection = [37]
        let review = try store.review(current: live)
        XCTAssertEqual(review.ids, [37]); XCTAssertTrue(review.confirmation.contains("Clip A (37)"))
        let fields = try StudioSkipObjectsCommand.fields(review.ids)
        XCTAssertEqual(fields["command"] as? String, "skip_objects"); XCTAssertEqual(fields["obj_list"] as? [Int], [37])
        XCTAssertEqual(Set(fields.keys), ["command", "obj_list"], "No invented task token or stop command")
        XCTAssertThrowsError(try StudioSkipObjectsCommand.fields([37, 37]))
    }
    func testOneSendUncertaintyAndReconnectDoNotReplay() async throws {
        let live = context(), store = StudioSkipObjectsStore()
        var current: StudioSkipObjectsContext? = live
        let transport = FakeCurrentProject(binding: live.binding, samples: try samples(xml()))
        await store.load(current: { current }, factory: { _ in transport })
        store.selection = [99]; let review = try store.review(current: current)
        var commands: [[String: Any]] = []
        await store.send(review, current: { current }) { fields in commands.append(fields); current = nil; throw SyntheticSkipFailure.dropped }
        XCTAssertEqual(commands.count, 1); XCTAssertTrue(store.message?.contains("unconfirmed") == true)
        await store.send(review, current: { current }) { commands.append($0) }
        XCTAssertEqual(commands.count, 1)
        let reconnected = context(job: "71") // different session, same physical job key
        XCTAssertEqual(reconnected.jobKey, live.jobKey); XCTAssertNotEqual(reconnected.binding, live.binding)
        current = reconnected
        let reload = FakeCurrentProject(binding: reconnected.binding, samples: try samples(xml(), sequence: 2))
        await store.load(current: { current }, factory: { _ in reload })
        store.selection = [37]
        XCTAssertThrowsError(try store.review(current: current)) { XCTAssertEqual($0 as? StudioSkipObjectsError, .unresolved) }
        XCTAssertEqual(commands.count, 1, "Loading and reconnecting never publish a control")
        current = context(session: reconnected.task.transportSessionID, skipped: [99])
        store.reconcile(try XCTUnwrap(current))
        XCTAssertTrue(store.message?.contains("printer reports") == true)
        XCTAssertNoThrow(try store.review(current: current))
    }
    func testChangedJobBetweenReviewAndConfirmationSendsNothing() async throws {
        let live = context(), store = StudioSkipObjectsStore()
        var current: StudioSkipObjectsContext? = live
        await store.load(current: { current }, factory: { _ in FakeCurrentProject(binding: live.binding, samples: try self.samples(self.xml())) })
        store.selection = [37]; let review = try store.review(current: current)
        current = context(job: "different-job")
        var count = 0
        await store.send(review, current: { current }) { _ in count += 1 }
        XCTAssertEqual(count, 0); XCTAssertEqual(store.message, StudioSkipObjectsError.jobChanged.localizedDescription)
    }
    func testUnconfirmedSkipSurvivesRelaunchWithoutReplayAndNeedsReportedIDs() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("skip-history-\(UUID())/requests.json")
        let live = context(), store = StudioSkipObjectsStore(historyURL: url)
        await store.load(current: { live }, factory: { _ in FakeCurrentProject(binding: live.binding, samples: try self.samples(self.xml())) })
        store.selection = [99]; let review = try store.review(current: live)
        var commands = 0
        await store.send(review, current: { live }) { _ in
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Fence must exist before publish")
            commands += 1; throw SyntheticSkipFailure.dropped
        }
        let restored = StudioSkipObjectsStore(historyURL: url), next = context()
        await restored.load(current: { next }, factory: { _ in FakeCurrentProject(binding: next.binding, samples: try self.samples(self.xml())) })
        restored.selection = [37]
        XCTAssertThrowsError(try restored.review(current: next)) { XCTAssertEqual($0 as? StudioSkipObjectsError, .unresolved) }
        let reported = context(session: next.task.transportSessionID, skipped: [99])
        restored.reconcile(reported)
        XCTAssertNoThrow(try restored.review(current: reported))
        XCTAssertEqual(commands, 1)
    }
    func testUnreadableSkipHistoryIsPreservedAndDisablesNewRequests() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bad-skip-\(UUID()).json")
        let bytes = Data("unreadable old record".utf8); try bytes.write(to: url)
        let store = StudioSkipObjectsStore(historyURL: url), live = context()
        var reads = 0
        await store.load(current: { live }, factory: { _ in
            reads += 1; return FakeCurrentProject(binding: live.binding, samples: try self.samples(self.xml()))
        })
        XCTAssertEqual(reads, 0); XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertThrowsError(try store.review(current: live)) { XCTAssertEqual($0 as? StudioSkipObjectsError, .historyUnavailable) }
    }
    func testAcknowledgementIsNotProofThatObjectsWereSkipped() async throws {
        let live = context(), store = StudioSkipObjectsStore()
        await store.load(current: { live }, factory: { _ in FakeCurrentProject(binding: live.binding, samples: try self.samples(self.xml())) })
        store.selection = [37]; let review = try store.review(current: live)
        var count = 0
        await store.send(review, current: { live }) { _ in count += 1 }
        XCTAssertEqual(count, 1); XCTAssertTrue(store.message?.contains("Waiting for the printer") == true)
        store.selection = [99]
        XCTAssertThrowsError(try store.review(current: live)) { XCTAssertEqual($0 as? StudioSkipObjectsError, .unresolved) }
    }
}

@MainActor private final class FakeCurrentProject: StudioCurrentProjectTransport {
    let taskBinding: String
    let samples: [Data]
    var requests: [Data] = [], cancels = 0, timeout: TimeInterval?, controlType: Int?
    var beforeReturn: (() -> Void)?
    init(binding: String, samples: [Data]) { taskBinding = binding; self.samples = samples }
    func read(_ request: Data, controlType: Int, timeout: TimeInterval, maximumSampleBytes: Int,
              sample: @escaping @MainActor (Data) throws -> Void) async throws {
        requests.append(request); self.timeout = timeout; self.controlType = controlType
        for value in samples { XCTAssertLessThanOrEqual(value.count, maximumSampleBytes); try sample(value) }
        beforeReturn?()
    }
    func cancel() { cancels += 1 }
}
private enum SyntheticSkipFailure: Error { case dropped }
