import Foundation
import XCTest
@testable import Studio

final class StudioTrailingSyncedOriginTests: XCTestCase {
    func testPureOriginKeepsMappedSlotWhenProjectHasExtraRows() throws {
        let project = UUID(), session = UUID()
        let binding = StudioH2CObservationBinding(deviceKey: String(repeating: "a", count: 64),
            transportSessionID: session, selectionGeneration: 1, connectionGeneration: 1)
        let receipt = StudioH2CObservationReceipt(receivedAt: Date(timeIntervalSince1970: 100), receivedUptime: 100)
        let observation = StudioPrinterSyncObservation(binding: binding, generation: 1,
            identityReceipt: receipt, nozzleReceipt: receipt, amsReceipt: receipt)
        var inventory = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C")
        inventory.slots = [.init(amsID: 0, trayID: 0, physicalExtruderID: 0, filamentID: "id", presetID: "id", material: "PLA", color: "#FF0000FF")]
        var selection = ProfileSelection(); selection.filaments = ["red", "extra"]
        let colors = ["#FF0000", "#0000FF"]
        let origin = try XCTUnwrap(StudioSyncedFilamentOrigin(project: project, revision: 1, selection: selection,
            colors: colors, inventory: inventory, observation: observation, selected: ["0:0": "red"]))
        func slot(_ index: Int) -> StudioPrinterSyncSlot? {
            origin.slot(at: index, project: project, revision: 1, selection: selection, colors: colors,
                        current: inventory, observation: observation)
        }
        XCTAssertEqual(slot(0)?.id, "0:0")
        XCTAssertNil(slot(1)); XCTAssertNil(slot(-1)); XCTAssertEqual(slot(0)?.id, "0:0")
    }

    @MainActor func testActualExplicitSyncKeepsMappedRowAfterQueryingExtraAndRetiresOnDisconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TrailingSync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); XCTAssertNil(model.error)
        var setup = ProfileSelection()
        setup.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        setup.filamentMap = [1, 2]; setup.filamentVolumeMap = [0, 0]
        let configured = await model.selectProfiles(setup)
        XCTAssertTrue(configured, model.error ?? "")
        let transport = TrailingOriginTransport()
        let epoch = Date(timeIntervalSince1970: 1_800_000_000)
        let store = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { 100 }, date: { epoch },
            receiptClock: { .init(receivedAt: epoch, receivedUptime: 100) }, modelHistory: .fixture(session: UUID()))
        defer { store.disconnect() }
        XCTAssertTrue(store.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "synthetic", remember: false))
        transport.emit(.subscribed); transport.emit(.message(Data(StudioDeviceUIFixture.sync.utf8)))
        for _ in 0..<20 { await Task.yield() }
        let outcome = await StudioPrinterSyncAction.run(model: model, device: store, nozzles: false)
        switch outcome { case .synced, .unchanged: break; default: return XCTFail("Expected explicit Sync: \(outcome)") }
        XCTAssertEqual(model.selection.filaments.count, 2)
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: store)?.id, "0:0")
        XCTAssertNil(model.currentSyncedFilamentSlot(1, device: store))
        XCTAssertNil(model.currentSyncedFilamentSlot(-1, device: store))
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: store)?.id, "0:0", "Rendering an unmapped project row must not retire mapped rows")
        store.disconnect()
        XCTAssertNil(model.currentSyncedFilamentSlot(1, device: store), "Even an unmapped-row query validates the current session")
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: store))
        XCTAssertTrue(store.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "synthetic", remember: false))
        transport.emit(.subscribed); transport.emit(.message(Data(StudioDeviceUIFixture.sync.utf8)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: store), "A replacement session needs a new explicit Sync")
        XCTAssertTrue(transport.commands.isEmpty)
    }
}

private final class TrailingOriginTransport: StudioLANTransport {
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    var commands: [Data] = []
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { callback = event }
    func disconnect() {}
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { commands.append(json); completion(false) }
    func emit(_ event: StudioLANEvent) { callback?(event) }
}
