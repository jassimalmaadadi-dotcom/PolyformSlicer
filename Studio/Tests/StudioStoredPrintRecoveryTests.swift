import Foundation
import PrinterFileTransfer
import XCTest
@testable import Studio

/// Real DeviceStore + StorageStore orchestration, with only memory files,
/// memory credentials and an injected transport that never opens a socket.
@MainActor final class StudioStoredPrintRecoveryTests: XCTestCase {
    #if targetEnvironment(simulator)
    private func until(_ predicate: () -> Bool, _ message: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !predicate() {
            guard ContinuousClock.now < deadline else { XCTFail(message); throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stored-recovery-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testStartPrintPersistsBeforeOnlySendAndDroppedReplyRestoresUncertaintyWithoutReplay() async throws {
        let root = try root(), historyURL = root.appendingPathComponent("history/records.json")
        var transports: [StoredPrintDropTransport] = []
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { let transport = StoredPrintDropTransport(); transports.append(transport); return transport }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        func connect() throws -> StoredPrintDropTransport {
            XCTAssertTrue(device.connect(name: "Offline fixture", host: "192.168.1.10", serial: "31BTEST000001", accessCode: "synthetic-code", remember: false))
            let transport = try XCTUnwrap(transports.last)
            transport.emit(.subscribed)
            transport.emit(.message(Data(StudioFilamentUIFixture.initial.utf8)))
            return transport
        }
        let old = try connect(), usage = StudioPrintUsageSpy()
        try await until({ device.phase == .connected && (try? device.printerSyncInventory(.printer)) != nil }, "Fake full report must establish current H2C identity")
        let stick = StudioStorageMemoryBrowser(requiresConnection: true)
        let store = StudioStorageStore(makeBrowser: { _ in stick }, availability: { _ in true }, ledgerBlock: { nil },
            downloadsRoot: root.appendingPathComponent("downloads-A"), historyURL: historyURL, usage: usage)
        store.refresh(device)
        try await until({ store.listState == .loaded }, "Memory storage list")
        let item = try XCTUnwrap(store.visibleItems().items.first { $0.name == "Benchy.gcode.3mf" })
        store.download(item, device: device)
        try await until({ store.downloads[item.path] != nil }, "Verified generated memory archive")
        let download = try XCTUnwrap(store.downloads[item.path]), plate = try XCTUnwrap(download.info?.plates.first { $0.index == 1 })
        let plan = store.plan(item, plate: plate, device: device, choices: [:])
        XCTAssertTrue(plan.canPrint, plan.problems.joined(separator: " | "))
        old.beforeSend = { data in
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let command = object?["print"] as? [String: Any]
            XCTAssertEqual(command?["command"] as? String, "project_file")
            XCTAssertEqual(command?["file"] as? String, item.name)
            XCTAssertEqual(command?["param"] as? String, "Metadata/plate_1.gcode")
            XCTAssertNil(command?["nozzle_mapping"], "Fixed-left compatibility verification never adds a wire mapping")
            let persisted = (try? Data(contentsOf: historyURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let records = persisted?["records"] as? [[String: Any]]
            XCTAssertEqual(records?.count, 1, "A durable record must exist before the transport callback sees the command")
            XCTAssertEqual(records?.first?["state"] as? String, "sending")
            let binding = records?.first?["binding"] as? [String: Any]
            XCTAssertEqual(binding?["archiveSHA256"] as? String, download.sha256)
        }
        old.dropAfterSend = true
        await store.startPrint(item, plateIndex: 1, choices: [:], device: device)
        XCTAssertEqual(old.commands.count, 1)
        let uncertain = try XCTUnwrap(store.printJob)
        XCTAssertEqual(uncertain.state, .uncertain); XCTAssertTrue(uncertain.blocks)
        XCTAssertNil(store.printHistoryIssue)
        let saved = StudioStoragePrintHistory(url: historyURL)
        XCTAssertEqual(saved.restoredJob?.state, .uncertain); XCTAssertEqual(saved.records.count, 1)
        XCTAssertEqual(saved.records.first?.binding.archiveSHA256, download.sha256)

        let newTransport = try connect()
        try await until({ device.phase == .connected }, "Fresh fake MQTT session")
        let reopened = StudioStorageStore(makeBrowser: { _ in stick }, availability: { _ in true }, ledgerBlock: { nil },
            downloadsRoot: root.appendingPathComponent("downloads-B"), historyURL: historyURL, usage: usage)
        XCTAssertEqual(reopened.printJob?.id, uncertain.id); XCTAssertTrue(reopened.printJob?.blocks == true)
        await reopened.startPrint(item, plateIndex: 1, choices: [:], device: device)
        XCTAssertTrue(newTransport.commands.isEmpty, "Relaunch must not resubmit or upload the retained operation")
        // Old successful reply arrives after reconnection: it cannot settle the
        // new store or replay the old request through the new transport.
        let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: old.commands[0]) as? [String: Any])
        let printFields = try XCTUnwrap(sent["print"] as? [String: Any])
        let late = try JSONSerialization.data(withJSONObject: ["print": ["command": "project_file", "sequence_id": printFields["sequence_id"]!, "result": "success"]])
        old.emit(.message(late))
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(reopened.printJob?.state, .uncertain)
        XCTAssertTrue(newTransport.commands.isEmpty); XCTAssertEqual(old.commands.count, 1)
        XCTAssertEqual(usage.events, [.printUnconfirmed])
        XCTAssertEqual(usage.routes, [.direct])
        XCTAssertEqual(usage.keys, [uncertain.id.uuidString])
    }

    func testLateStartRequiresSameStoredJobAndFreshUninterruptedEvidence() async throws {
        let transport = StoredPrintDropTransport()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        let serial = "31BTEST000001"
        XCTAssertTrue(device.connect(name: "Fixture", host: "192.168.1.10", serial: serial,
                                     accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed)
        transport.emit(.message(Data(StudioFilamentUIFixture.initial.utf8)))
        try await until({ device.statusIsFresh }, "Ready")
        let pause = StudioPausedUsage(), usage = StudioPrintUsageSpy()
        let file = "Benchy.gcode.3mf"
        let hash = StudioRemotePrintPolicy.printerSerialSHA256(serial)
        let session = device.activitySessionID
        func emit(_ state: String, _ path: String, _ job: String, time: TimeInterval = 0) {
            let report = StudioPrinterJobReport(messageKind: .full, presentFields: [.state, .gcodeFile, .jobID],
                values: [.state: state, .gcodeFile: path, .jobID: job])
            device.jobObservations.send(.init(transportSessionID: session, printerSerialSHA256: hash,
                receipt: .init(receivedAt: Date(), receivedUptime: ProcessInfo.processInfo.systemUptime + time), report: report))
        }
        for scenario in ["missingID", "switched", "otherFile", "finished", "stale", "oldSession", "revoked", "same"] {
            let id = UUID(), created = Date()
            let job = scenario == "missingID" ? "0" : "12"
            pause.prepare(device, usage: usage)
            emit("PAUSE", file, job)
            // An unrelated incoming version packet clears the current observation.
            device.jobObservations.send(nil)
            pause.observe(device, usage: usage, id: id, created: created, serialHash: hash,
                          session: scenario == "oldSession" ? UUID() : session, file: file, stored: true)
            if scenario == "finished" { emit("FINISH", file, job) }
            if scenario == "switched" { emit("RUNNING", file, "13") }
            if scenario == "otherFile" { emit("RUNNING", "old-" + file, job) }
            if scenario == "stale" { emit("RUNNING", file, job, time: -60) }
            usage.enabled = scenario != "revoked"
            emit("RUNNING", file, job)
            usage.enabled = true
            emit("RUNNING", file, job)
            XCTAssertEqual(usage.recovered, scenario == "same" ? [id.uuidString] : [], scenario)
        }
        XCTAssertTrue(transport.commands.isEmpty)
    }

    func testStoredPrintUsageRequiresMatchingFileAndAllowsIntentionalReprints() async throws {
        let root = try root(), transport = StoredPrintDropTransport(), usage = StudioPrintUsageSpy()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        XCTAssertTrue(device.connect(name: "Fixture", host: "192.168.1.10", serial: "31BTEST000001",
                                     accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed)
        transport.emit(.message(Data(StudioFilamentUIFixture.initial.utf8)))
        try await until({ device.phase == .connected && (try? device.printerSyncInventory(.printer)) != nil }, "Current inventory")
        let stick = StudioStorageMemoryBrowser(requiresConnection: true)
        let store = StudioStorageStore(makeBrowser: { _ in stick }, availability: { _ in true }, ledgerBlock: { nil },
            downloadsRoot: root.appendingPathComponent("downloads"), historyURL: root.appendingPathComponent("records.json"), usage: usage)
        store.refresh(device)
        try await until({ store.listState == .loaded }, "Storage list")
        let item = try XCTUnwrap(store.visibleItems().items.first { $0.name == "Benchy.gcode.3mf" })
        store.download(item, device: device)
        try await until({ store.downloads[item.path] != nil }, "Verified memory archive")
        transport.beforeSend = { [weak transport] data in
            guard let packet = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let command = packet["print"] as? [String: Any], let sequence = command["sequence_id"],
                  let ack = try? JSONSerialization.data(withJSONObject: ["print": ["command": "project_file",
                    "sequence_id": sequence, "result": "success"]]) else { return XCTFail("Expected project_file") }
            transport?.emit(.message(ack))
        }
        func running(_ file: String) throws {
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(StudioFilamentUIFixture.initial.utf8)) as? [String: Any])
            var body = try XCTUnwrap(object["print"] as? [String: Any])
            body["gcode_state"] = "RUNNING"; body["gcode_file"] = file
            transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": body])))
        }
        for attempt in 0..<2 {
            await store.startPrint(item, plateIndex: 1, choices: [:], device: device)
            XCTAssertEqual(store.printJob?.state, .accepted)
            XCTAssertEqual(usage.events.count, attempt)
            if attempt == 0 {
                try running("other-" + item.name)
                try await Task.sleep(for: .milliseconds(1200))
                XCTAssertTrue(usage.events.isEmpty)
            }
            try running(item.name)
            try await until({ store.printJob?.state == .printing }, "Stored file observed running")
            XCTAssertEqual(usage.keys.last, store.printJob?.id.uuidString)
            transport.emit(.message(Data(StudioFilamentUIFixture.initial.utf8)))
            try await until({ device.snapshot?.state == "IDLE" }, "Printer ready again")
        }
        XCTAssertEqual(usage.events, [.printStarted, .printStarted])
        XCTAssertEqual(usage.routes, [.direct, .direct])
        XCTAssertEqual(usage.milestones, [.printAttempt, .printAccepted, .printAttempt, .printAccepted])
        XCTAssertEqual(Set(usage.keys).count, 2)
        XCTAssertEqual(transport.commands.count, 2)
    }

    func testFixedLeftStoreRejectsWrongFlowHealthAndSpoolChangesDuringVerification() async throws {
        let root = try root(), transport = StoredPrintDropTransport()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        XCTAssertTrue(device.connect(name: "Offline fixture", host: "192.168.1.10", serial: "31BTEST000001", accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed)
        let original = StudioFilamentUIFixture.initial
        transport.emit(.message(Data(original.utf8)))
        try await until({ device.phase == .connected && (try? device.printerSyncInventory(.printer)) != nil }, "Current fake inventory")
        let stick = StudioStorageMemoryBrowser(requiresConnection: true)
        let store = StudioStorageStore(makeBrowser: { _ in stick }, availability: { _ in true }, ledgerBlock: { nil },
            downloadsRoot: root.appendingPathComponent("downloads"), historyURL: root.appendingPathComponent("history/records.json"))
        store.refresh(device)
        try await until({ store.listState == .loaded }, "Memory storage list")
        let item = try XCTUnwrap(store.visibleItems().items.first { $0.name == "Benchy.gcode.3mf" })
        store.download(item, device: device)
        try await until({ store.downloads[item.path] != nil }, "Downloaded left-only archive")
        let plate = try XCTUnwrap(store.downloads[item.path]?.info?.plates.first { $0.index == 1 })
        func plan() -> StudioStoragePrintPlan { store.plan(item, plate: plate, device: device, choices: [:]) }
        XCTAssertTrue(plan().canPrint)
        XCTAssertFalse(plan().needsNozzleMapping)
        XCTAssertNil(StudioStorageCommand.projectFile(plan())["nozzle_mapping"])

        let prefix = #""id":1,"diameter":0.4,"type":"HS00","stat":0"#
        XCTAssertTrue(original.contains(prefix))
        let wrongFlow = original.replacingOccurrences(of: prefix, with: #""id":1,"diameter":0.4,"type":"HH00","stat":0"#)
        transport.emit(.message(Data(wrongFlow.utf8)))
        try await until({ device.snapshot?.nozzles.first(where: { $0.id == 1 })?.type == "HH00" }, "Wrong-flow report")
        XCTAssertFalse(plan().canPrint)
        let unhealthy = original.replacingOccurrences(of: prefix, with: #""id":1,"diameter":0.4,"type":"HS00","stat":1"#)
        transport.emit(.message(Data(unhealthy.utf8)))
        try await until({ device.snapshot?.nozzles.first(where: { $0.id == 1 })?.status == 1 }, "Unhealthy report")
        XCTAssertFalse(plan().canPrint)
        transport.emit(.message(Data(original.utf8)))
        try await until({ plan().canPrint }, "Compatible report restored")

        let start = Task { await store.startPrint(item, plateIndex: 1, choices: [:], device: device) }
        try await until({ store.verifying != nil }, "File verification started before any print command")
        let changedSpool = original.replacingOccurrences(of: "2850E0FF", with: "112233FF")
        XCTAssertNotEqual(changedSpool, original)
        transport.emit(.message(Data(changedSpool.utf8)))
        try await until({ (try? device.printerSyncInventory(.filaments))?.slots.contains(where: {
            $0.amsID == 128 && $0.color.contains("112233")
        }) == true }, "New spool report arrived while checking storage")
        await start.value
        XCTAssertTrue(plan().canPrint, "A compatible new spool still requires a fresh review")
        XCTAssertTrue(transport.commands.isEmpty, "No mapping query or print may follow a changed fixed-left review")
        XCTAssertNil(store.printJob)
        XCTAssertTrue(store.notice?.text.contains("changed") == true)
    }
    #endif
}

private final class StoredPrintDropTransport: StudioLANTransport {
    private var event: (@Sendable (StudioLANEvent) -> Void)?
    var commands: [Data] = []
    var beforeSend: ((Data) -> Void)?
    var dropAfterSend = false
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { self.event = event }
    func disconnect() {} // Retain callback solely to simulate a retired late reply.
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) {
        commands.append(json); beforeSend?(json)
        completion(true) // The bytes may have reached the broker/printer.
        if dropAfterSend { event?(.disconnected) } // No command reply is delivered.
    }
    func emit(_ value: StudioLANEvent) { event?(value) }
}
