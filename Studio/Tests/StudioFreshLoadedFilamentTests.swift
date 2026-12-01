import XCTest
import Combine
@testable import Studio

@MainActor final class StudioFreshLoadedFilamentTests: XCTestCase {
    private func parse(_ entries: [[String: Any]]) -> [Int: StudioFilamentSlot]? {
        StudioDeviceStore.parseFreshLoadedFilament(PrinterJSON(["info": entries]))
    }

    func testOnlySameReportSensorAndSlotProduceLoadedMarker() {
        XCTAssertEqual(parse([["id": 0, "info": 2, "snow": 0], ["id": 1, "info": 0, "snow": 0x8000]]),
                       [0: StudioFilamentSlot(amsID: 0, slotID: 0)])
        XCTAssertNil(parse([["id": 0, "info": 2]]))
        XCTAssertNil(parse([["id": 0, "snow": 0]]))
        XCTAssertNil(parse([["id": 0, "info": 2, "snow": 0], ["id": 0, "info": 2, "snow": 1]]))
        XCTAssertEqual(parse([["id": 0, "info": 0, "snow": 0]]), [:])
        XCTAssertEqual(parse([["id": 0, "info": 2, "snow": 0xffff]]), [:])
        XCTAssertEqual(parse([["id": 0, "info": "2", "snow": "0"]]), [0: StudioFilamentSlot(amsID: 0, slotID: 0)])
        XCTAssertNil(parse([["id": 0, "info": "0x2", "snow": 0]]), "Existing rawInfo uses decimal UInt64 parsing")
    }
}

@MainActor final class StudioFreshLoadedFilamentStoreTests: XCTestCase {
    func testAcceptedReportsExpireAndRetiredSessionCannotShowLoaded() async throws {
        let transport = LoadedFixtureTransport(), clock = LoadedFixtureClock()
        let store = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { clock.value }, date: { clock.date },
            receiptClock: { .init(receivedAt: clock.date, receivedUptime: clock.value) }, modelHistory: .fixture(session: UUID()))
        defer { store.disconnect() }
        XCTAssertTrue(store.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "synthetic", remember: false))
        transport.emit(.subscribed)
        let loaded = StudioDeviceUIFixture.sync.replacingOccurrences(of: #"{"id":0},{"id":1}"#,
            with: #"{"id":0,"snow":0,"info":2},{"id":1,"snow":65535,"info":0}"#)
        XCTAssertNotEqual(loaded, StudioDeviceUIFixture.sync)
        transport.emit(.message(Data(loaded.utf8)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(store.freshLoadedFilamentSlots[0], StudioFilamentSlot(amsID: 0, slotID: 0))
        clock.advance(20)
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":1,"bed_temper":31}}"#.utf8)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(store.freshLoadedFilamentSlots[0], StudioFilamentSlot(amsID: 0, slotID: 0))
        clock.advance(11)
        XCTAssertNil(store.freshLoadedFilamentSlots[0], "An unrelated status cannot renew old sensor evidence")
        transport.emit(.message(Data(loaded.utf8)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNotNil(store.freshLoadedFilamentSlots[0])
        store.disconnect()
        XCTAssertTrue(store.freshLoadedFilamentSlots.isEmpty)
        XCTAssertTrue(store.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "synthetic", remember: false))
        transport.emit(.subscribed)
        transport.emit(.message(Data(StudioDeviceUIFixture.sync.utf8)))
        transport.emitRetired(.message(Data(loaded.utf8)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(store.freshLoadedFilamentSlots.isEmpty, "A replacement session cannot borrow the retired sensor report")
        XCTAssertTrue(transport.commands.isEmpty)
    }
}

private final class LoadedFixtureTransport: StudioLANTransport {
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    private var retired: (@Sendable (StudioLANEvent) -> Void)?
    var commands: [Data] = []
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { retired = callback; callback = event }
    func disconnect() {}
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { commands.append(json); completion(false) }
    func emit(_ event: StudioLANEvent) { callback?(event) }
    func emitRetired(_ event: StudioLANEvent) { retired?(event) }
}
private final class LoadedFixtureClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval = 100
    var value: TimeInterval { lock.withLock { now } }
    var date: Date { Date(timeIntervalSince1970: 1_800_000_000 + value) }
    private var overrideReceipt: TimeInterval?
    var receipt: StudioDeviceStore.TransportReceipt {
        lock.withLock { .init(receivedAt: Date(timeIntervalSince1970: 1_800_000_000 + now), receivedUptime: overrideReceipt ?? now) }
    }
    func setReceiptOverride(_ value: TimeInterval?) { lock.withLock { overrideReceipt = value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { now += seconds } }
}

@MainActor final class StudioSyncedRoutingPresentationTests: XCTestCase {
    func testSupportedModelLabelsFollowVerifiedLogicalMapping() {
        let leftRight = ["Left Extruder", "Right Extruder"], mainAux = ["Main Extruder", "Auxiliary Extruder"]
        let cases: [(String, [Int], [String], Int, Int?, String)] = [
            ("Bambu Lab H2C", [1, 0], leftRight, 0, nil, "Right"),
            ("Bambu Lab H2D", [1, 0], leftRight, 1, 1, "Left"),
            ("Bambu Lab H2D Pro", [1, 0], leftRight, 0, 2, "Right"),
            ("Bambu Lab X2D", [0, 1], mainAux, 0, 1, "Main"),
            ("Bambu Lab X2D", [0, 1], mainAux, 1, 2, "Auxiliary"),
            ("Bambu Lab P1S", [0], [], 0, 1, "Nozzle")]
        for (model, map, titles, physical, logical, expected) in cases {
            let origin = StudioPrinterSyncSlot(amsID: 0, trayID: 0, physicalExtruderID: physical,
                filamentID: "synthetic", presetID: "synthetic", material: "PLA", color: "#218959FF", logicalExtruderID: logical)
            let shown = StudioSyncedRoutingPresentation(origin: origin, model: model, topology: map, titles: titles,
                sensors: [physical: StudioFilamentSlot(amsID: 0, slotID: 0)])
            XCTAssertEqual(shown.slot, "A1"); XCTAssertEqual(shown.nozzle, expected, model); XCTAssertTrue(shown.loaded)
            XCTAssertFalse(StudioSyncedRoutingPresentation(origin: origin, model: model, topology: map, titles: titles, sensors: [:]).loaded)
        }
        let singles = ["Bambu Lab X1 Carbon", "Bambu Lab X1", "Bambu Lab P1P", "Bambu Lab P1S", "Bambu Lab X1E", "Bambu Lab A1 mini", "Bambu Lab A1", "Bambu Lab P2S", "Bambu Lab N8", "Bambu Lab A2L", "Bambu Lab H2S"]
        for model in singles {
            let origin = StudioPrinterSyncSlot(amsID: 0, trayID: 0, physicalExtruderID: 0,
                filamentID: "synthetic", presetID: "synthetic", material: "PLA", color: "#218959FF", logicalExtruderID: 1)
            XCTAssertEqual(StudioSyncedRoutingPresentation(origin: origin, model: model, topology: [0], titles: [], sensors: [:]).nozzle, "Nozzle", model)
        }
        let mismatch = StudioPrinterSyncSlot(amsID: 0, trayID: 0, physicalExtruderID: 0,
            filamentID: "synthetic", presetID: "synthetic", material: "PLA", color: "#218959FF", logicalExtruderID: 1)
        XCTAssertNil(StudioSyncedRoutingPresentation(origin: mismatch, model: "Bambu Lab H2D", topology: [1, 0], titles: leftRight, sensors: [:]).nozzle)
        XCTAssertNil(StudioSyncedRoutingPresentation(origin: mismatch, model: "Bambu Lab H3C", topology: [0], titles: [], sensors: [:]).nozzle)
        XCTAssertNil(StudioSyncedRoutingPresentation(origin: mismatch, model: "Bambu Lab X2D", topology: [0, 1], titles: [], sensors: [:]).nozzle)
        XCTAssertFalse(StudioSyncedRoutingPresentation(origin: nil, model: "Bambu Lab H2C", topology: [1, 0], titles: leftRight,
            sensors: [0: StudioFilamentSlot(amsID: 0, slotID: 0)]).loaded)
    }
}

@MainActor final class StudioLoadedFilamentPublicationTests: XCTestCase {
    func testUnchangedReportsDoNotPublishAndVisibleTransitionsPublishOnce() async throws {
        let transport = LoadedFixtureTransport(), clock = LoadedFixtureClock()
        let store = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { clock.value }, date: { clock.date },
            receiptClock: { .init(receivedAt: clock.date, receivedUptime: clock.value) }, modelHistory: .fixture(session: UUID()))
        defer { store.disconnect() }
        var publications = 0
        let watch = store.$loadedFilamentSlots.dropFirst().sink { _ in publications += 1 }
        defer { watch.cancel() }
        XCTAssertTrue(store.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "synthetic", remember: false))
        transport.emit(.subscribed)
        let first = StudioDeviceUIFixture.sync.replacingOccurrences(of: #"{"id":0},{"id":1}"#,
            with: #"{"id":0,"snow":0,"info":2},{"id":1,"snow":65535,"info":0}"#)
        XCTAssertNotEqual(first, StudioDeviceUIFixture.sync)
        transport.emit(.message(Data(first.utf8)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(publications, 1)
        clock.advance(1)
        for _ in 0..<5 { transport.emit(.message(Data(first.utf8))) }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(publications, 1, "Identical accepted reports refresh receipt without publication")
        clock.advance(1)
        let changed = first.replacingOccurrences(of: #""snow":0,"info":2"#, with: #""snow":1,"info":2"#)
        XCTAssertNotEqual(changed, first)
        transport.emit(.message(Data(changed.utf8)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(publications, 2, "One changed slot publishes once")
        XCTAssertEqual(store.freshLoadedFilamentSlots[0], StudioFilamentSlot(amsID: 0, slotID: 1))
        clock.advance(31)
        store.checkFreshness()
        XCTAssertEqual(publications, 3, "Expiry publishes once")
        store.checkFreshness()
        XCTAssertEqual(publications, 3)
        transport.emit(.message(Data(changed.utf8)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(publications, 4, "A new matching sensor report republishes recovery once")
        clock.advance(1)
        transport.emit(.message(Data(changed.utf8)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(publications, 4)
    }
}

@MainActor final class StudioLoadedFilamentReceiptTests: XCTestCase {
    func testBadReceiptCannotRegrantInSameSessionAndEqualReceiptStillAccepted() async throws {
        let transport = LoadedFixtureTransport(), clock = LoadedFixtureClock()
        let store = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { clock.value }, date: { clock.date },
            receiptClock: { clock.receipt }, modelHistory: .fixture(session: UUID()))
        defer { store.disconnect() }
        XCTAssertTrue(store.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "synthetic", remember: false))
        let loaded = StudioDeviceUIFixture.sync.replacingOccurrences(of: #"{"id":0},{"id":1}"#,
            with: #"{"id":0,"snow":0,"info":2},{"id":1,"snow":65535,"info":0}"#)
        XCTAssertNotEqual(loaded, StudioDeviceUIFixture.sync)
        transport.emit(.subscribed); transport.emit(.message(Data(loaded.utf8)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(store.freshLoadedFilamentSlots[0], StudioFilamentSlot(amsID: 0, slotID: 0))
        for invalid in [99.0, Double.nan] {
            clock.setReceiptOverride(invalid)
            transport.emit(.message(Data(loaded.utf8)))
            clock.setReceiptOverride(nil)
            for _ in 0..<20 { await Task.yield() }
            XCTAssertTrue(store.freshLoadedFilamentSlots.isEmpty, "A rejected same-session receipt must retire and not regrant sensor evidence")
            XCTAssertTrue(store.loadedFilamentSlots.isEmpty)
            transport.emit(.message(Data(loaded.utf8)))
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(store.freshLoadedFilamentSlots[0], StudioFilamentSlot(amsID: 0, slotID: 0), "A valid equal-clock receipt remains accepted")
        }
        XCTAssertTrue(transport.commands.isEmpty)
    }
}

@MainActor final class StudioGenericSyncedRoutingStoreTests: XCTestCase {
    func testActualP1SExplicitSyncProvenanceUsesSingleNozzleAndRetiresOnSessionChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GenericSyncedRouting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); XCTAssertNil(model.error)
        await model.addShape(.cube, size: 3); XCTAssertNil(model.error)
        XCTAssertTrue(model.hasObjects, "Header preservation requires an existing design")
        let transport = LoadedFixtureTransport(), clock = LoadedFixtureClock()
        let store = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { clock.value }, date: { clock.date },
            receiptClock: { clock.receipt }, modelHistory: .fixture(session: UUID()))
        defer { store.disconnect() }
        XCTAssertTrue(store.connect(name: "Offline P1S", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "synthetic", remember: false))
        let report = Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"C12","gcode_state":"IDLE","nozzle_diameter":"0.4","nozzle_type":"hardened_steel","ams":{"ams_exist_bits":"1","tray_exist_bits":"1","ams":[{"id":"0","tray":[{"id":"0","tray_info_idx":"GFA00","tray_type":"PLA","tray_color":"FFFFFFFF"}]}]}}}"#.utf8)
        transport.emit(.subscribed); transport.emit(.message(report))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: store))
        let printerSync = await StudioPrinterSyncAction.run(model: model, device: store, nozzles: true)
        switch printerSync { case .synced, .unchanged: break; default: return XCTFail("Expected P1S printer Sync: \(printerSync)") }
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: store), "Header Sync cannot invent explicit filament provenance")
        let outcome = await StudioPrinterSyncAction.run(model: model, device: store, nozzles: false)
        switch outcome { case .synced, .unchanged: break; default: return XCTFail("Expected explicit filament Sync: \(outcome)") }
        let inventory = try store.printerSyncInventory(.filaments, catalog: model.catalog)
        XCTAssertEqual(inventory.model, "Bambu Lab P1S")
        let origin = try XCTUnwrap(model.currentSyncedFilamentSlot(0, device: store))
        XCTAssertEqual(origin.logicalExtruderID, 1)
        let topology = StudioSyncedRoutingPresentation.topology(model: inventory.model, catalog: model.catalog)
        let row = StudioSyncedRoutingPresentation(origin: origin, model: inventory.model, topology: topology, titles: [], sensors: store.freshLoadedFilamentSlots)
        XCTAssertEqual(row.slot, "A1"); XCTAssertEqual(row.nozzle, "Nozzle")
        XCTAssertFalse(row.loaded, "A legacy AMS report without a same-report sensor cannot assert Loaded")
        store.disconnect()
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: store))
        XCTAssertTrue(transport.commands.isEmpty)
    }
}


extension StudioGenericSyncedRoutingStoreTests {
    func testEmptyP1SHeaderSyncRecordsOnlyTheActuallyCopiedSlots() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("EmptyHeaderRouting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); XCTAssertNil(model.error); XCTAssertFalse(model.hasObjects)
        let transport = LoadedFixtureTransport(), clock = LoadedFixtureClock()
        let store = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { clock.value }, date: { clock.date },
            receiptClock: { clock.receipt }, modelHistory: .fixture(session: UUID()))
        defer { store.disconnect() }
        XCTAssertTrue(store.connect(name: "Offline P1S", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "synthetic", remember: false))
        let report = Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"C12","gcode_state":"IDLE","nozzle_diameter":"0.4","nozzle_type":"hardened_steel","ams":{"ams_exist_bits":"1","tray_exist_bits":"1","ams":[{"id":"0","tray":[{"id":"0","tray_info_idx":"GFA00","tray_type":"PLA","tray_color":"FFFFFFFF"}]}]}}}"#.utf8)
        transport.emit(.subscribed); transport.emit(.message(report))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: store), "A report alone cannot assign a project row")
        let result = await StudioPrinterSyncAction.run(model: model, device: store, nozzles: true)
        switch result { case .synced, .unchanged: break; default: return XCTFail("Expected empty-project header Sync: \(result)") }
        let origin = try XCTUnwrap(model.currentSyncedFilamentSlot(0, device: store))
        XCTAssertEqual(origin.id, "0:0")
        XCTAssertEqual(model.selection.filaments.count, 1)
        XCTAssertFalse(model.hasObjects)
        XCTAssertTrue(transport.commands.isEmpty)
    }
}
