import Foundation
import XCTest
@testable import StudioPrinterLinkCore

/// Keep explicitly supplied test scratch on its chosen volume. Recent Foundation ignores TMPDIR.
var studioTestTemporaryDirectory: URL {
    if let path = ProcessInfo.processInfo.environment["TMPDIR"], path.hasPrefix("/") {
        return URL(fileURLWithPath: path, isDirectory: true)
    }
    return FileManager.default.temporaryDirectory
}

/// Synthetic values only. No Keychain, network, printer or controller.
enum Fixture {
    static let serial = "31BTEST000001"
    static let accessCode = "SECRETCODE12"
    static let jobID = "11111111-2222-4333-8444-555555555555"
    static let otherJobID = "99999999-2222-4333-8444-555555555555"
    static let requestID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    static let printerFile = "native-0f0e0d0c-0b0a-4908-8706-050403020100.gcode.3mf"
    static let token = String(repeating: "ab", count: 32)
    static let chain = [Data([0x30, 0x82, 0x01])]
}

final class FakeChannel: PrinterChannel {
    var onState: ((ChannelState) -> Void)?
    var verifiedChain: [Data]? = Fixture.chain
    var started = false
    var cancelled = false
    var sendSucceeds = true
    private(set) var sent: [Data] = []
    private var pendingReceive: ((Data?, Bool, String?) -> Void)?

    func start() { started = true }
    func receive(_ completion: @escaping (Data?, Bool, String?) -> Void) { pendingReceive = completion }
    func send(_ data: Data, completion: @escaping (Bool) -> Void) { sent.append(data); completion(sendSucceeds) }
    func cancel() { cancelled = true }

    func becomeReady() { onState?(.ready) }
    func deliver(_ bytes: Data) {
        let completion = pendingReceive
        pendingReceive = nil
        completion?(bytes, false, nil)
    }
    func drop() {
        let completion = pendingReceive
        pendingReceive = nil
        completion?(nil, true, nil)
    }

    /// JSON bodies of every PUBLISH this side sent to device/<serial>/request.
    func publishedJSON(serial: String = Fixture.serial) -> [Data] {
        var codec = StudioMQTTCodec()
        var result: [Data] = []
        for chunk in sent {
            guard let packets = try? codec.append(chunk) else { continue }
            for packet in packets where packet.type == 3 {
                let body = packet.body
                let length = Int(body[0]) * 256 + Int(body[1])
                let topic = String(data: body[2..<(2 + length)], encoding: .utf8)
                if topic == "device/\(serial)/request" { result.append(Data(body.dropFirst(2 + length))) }
            }
        }
        return result
    }

    func publishedObjects() -> [[String: Any]] {
        publishedJSON().compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func projectFileCount() -> Int {
        publishedObjects().filter { (($0["print"] as? [String: Any])?["command"] as? String) == "project_file" }.count
    }
}

final class FakeUploader: ArtifactUploading {
    private(set) var requests: [UploadRequest] = []
    private var progress: ((Int) -> Void)?
    private var completion: ((Result<String, UploadFailure>) -> Void)?
    private(set) var cancelled = 0

    func upload(_ request: UploadRequest, progress: @escaping @Sendable (Int) -> Void,
                completion: @escaping @Sendable (Result<String, UploadFailure>) -> Void) -> (() -> Void) {
        requests.append(request)
        self.progress = progress
        self.completion = completion
        return { [weak self] in self?.cancelled += 1 }
    }
    func report(_ bytes: Int) { progress?(bytes) }
    func finish(_ result: Result<String, UploadFailure>) {
        let completion = self.completion
        self.completion = nil
        completion?(result)
    }
}

final class FakeCredentials: CredentialProvider {
    var value: Data? = Data(Fixture.accessCode.utf8)
    private(set) var reads: [(service: String, account: String)] = []
    func readAccessCode(service: String, account: String) throws -> Data {
        reads.append((service, account))
        guard let value else { throw CredentialError.unavailable }
        return value
    }
}

/// Drives the engine synchronously on the test thread with a fake clock.
final class Harness {
    var now = 1_000.0
    let credentials = FakeCredentials()
    let uploader = FakeUploader()
    private(set) var channels: [FakeChannel] = []
    private(set) var lines: [String] = []
    var tokens: [String] = [Fixture.token]
    let root: URL
    let artifact: URL
    let artifactBytes: Data
    var engine: PrintLinkEngine!

    init(serial: String = Fixture.serial, file: StaticString = #filePath, line: UInt = #line) throws {
        root = studioTestTemporaryDirectory.appendingPathComponent("printer-link-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        artifactBytes = Data((0..<4096).map { UInt8($0 % 251) })
        artifact = root.appendingPathComponent(String(repeating: "a", count: 64) + "-" + Fixture.jobID + ".3mf")
        try artifactBytes.write(to: artifact)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: artifact.path)
        guard let resolved = LinkConfiguration.trustedDirectory(root.path) else {
            throw XCTSkip("temporary directory is not a trusted directory")
        }
        let configuration = LinkConfiguration(printerHost: "192.168.1.20", serial: serial,
            keychainService: LinkConfiguration.keychainServiceBase, artifactsRoot: resolved)
        engine = PrintLinkEngine(configuration: configuration, credentials: credentials,
            makeChannel: { [unowned self] in
                let channel = FakeChannel()
                self.channels.append(channel)
                return channel
            },
            uploader: uploader, clock: { [unowned self] in self.now }, post: { $0() },
            emit: { [unowned self] event in
                self.lines.append(String(decoding: event.line(), as: UTF8.self))
            },
            makeToken: { [unowned self] in self.tokens.isEmpty ? nil : self.tokens.removeFirst() })
    }

    deinit {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: artifact.path)
        try? FileManager.default.removeItem(at: root)
    }

    var channel: FakeChannel { channels.last! }

    var events: [[String: Any]] {
        lines.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
    func events(_ kind: String) -> [[String: Any]] { events.filter { $0["event"] as? String == kind } }
    var lastEvent: [String: Any]? { events.last }

    func command(_ object: [String: Any]) {
        engine.handle(try! JSONSerialization.data(withJSONObject: object))
    }

    func advance(_ seconds: Double) { now += seconds; engine.tick() }

    // MARK: protocol helpers

    static let defaultProject: [String: Any] = [
        "task_name": "Benchy",
        "options": ["bed_leveling": 2, "flow_calibration": 0, "nozzle_offset_calibration": 2,
                    "timelapse": false, "use_ams": true],
        "mapping": ["ams_mapping": [0, -1],
                    "ams_mapping2": [["ams_id": 0, "slot_id": 0], ["ams_id": 255, "slot_id": 255]],
                    "nozzle_mapping": [16]]
    ]

    func startCommand(jobID: String = Fixture.jobID, project: [String: Any] = Harness.defaultProject,
                      path: String? = nil, byteCount: Int? = nil) -> [String: Any] {
        ["cmd": "start", "job_id": jobID, "artifact_path": path ?? artifact.path,
         "artifact_sha256": String(repeating: "a", count: 64), "artifact_byte_count": byteCount ?? artifactBytes.count,
         "plate_index": 2, "project": project]
    }

    /// TLS ready, CONNACK accepted, SUBACK accepted.
    func subscribe(_ channel: FakeChannel? = nil) {
        let channel = channel ?? self.channel
        channel.becomeReady()
        channel.deliver(Data([0x20, 0x02, 0x00, 0x00]))
        channel.deliver(Data([0x90, 0x03, 0x00, 0x01, 0x00]))
    }

    static func publish(_ object: [String: Any], serial: String = Fixture.serial) -> Data {
        let topic = Data("device/\(serial)/report".utf8)
        var body = Data([UInt8(topic.count >> 8), UInt8(topic.count & 0xff)])
        body.append(topic)
        body.append(try! JSONSerialization.data(withJSONObject: object))
        return try! StudioMQTTCodec.frame(header: 0x30, body: body)
    }

    static let loadedAMS: [String: Any] = ["ams": [["id": "0", "tray": [["id": "0", "tray_type": "PLA"],
                                                                         ["id": "1", "tray_type": ""]]]]]

    func report(_ fields: [String: Any], channel: FakeChannel? = nil) {
        var print: [String: Any] = ["command": "push_status", "msg": 0]
        for (key, value) in fields { print[key] = value }
        (channel ?? self.channel).deliver(Self.publish(["print": print]))
    }

    func idleReport(_ extra: [String: Any] = [:]) {
        var fields: [String: Any] = ["gcode_state": "IDLE", "gcode_file": "old.gcode.3mf", "print_error": 0,
                                     "ams": Self.loadedAMS, "subtask_name": "Earlier"]
        for (key, value) in extra { fields[key] = value }
        report(fields)
    }

    func reply(_ fields: [String: Any], sequence: String) {
        var print: [String: Any] = ["command": "project_file", "sequence_id": sequence]
        for (key, value) in fields { print[key] = value }
        channel.deliver(Self.publish(["print": print]))
    }

    var lastProjectFileSequence: String? {
        channel.publishedObjects().compactMap { $0["print"] as? [String: Any] }
            .last { $0["command"] as? String == "project_file" }?["sequence_id"] as? String
    }

    /// start -> subscribed -> fresh idle report -> upload complete -> fresh
    /// idle report -> ready. Returns the ready event.
    @discardableResult
    func runToReady() -> [String: Any]? {
        command(startCommand())
        subscribe()
        idleReport()
        uploader.report(artifactBytes.count / 2)
        now += 1
        uploader.report(artifactBytes.count)
        uploader.finish(.success(Fixture.printerFile))
        idleReport()
        return events("ready").last
    }

    func go(token: String = Fixture.token, jobID: String = Fixture.jobID) {
        command(["cmd": "send", "job_id": jobID, "token": token])
    }
}
