import Foundation
import XCTest
@testable import Studio

final class StudioPrinterSyncModelTests: XCTestCase {
    /// Local owner regression fixture, kept outside shipping resources. Other
    /// machines still run the portable synthetic inventory/routing tests.
    @MainActor func testOwnerA1MiniProjectOneTapSyncAndOperationTimings() async throws {
        guard let path = ProcessInfo.processInfo.environment["STUDIO_TEST_A1_SYNC_3MF"],
              !path.isEmpty, FileManager.default.fileExists(atPath: path) else { throw XCTSkip("Owner's private imported-project fixture is not available.") }
        let file = URL(fileURLWithPath: path)
        var commands: [String: Int] = [:]
        var phase = "start", phaseStarted = ProcessInfo.processInfo.systemUptime
        var commandReceipts: [[String: Any]] = []
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("owner-A1"), responseInterceptor: { request, response in
            if let command = request["command"] as? String {
                commands[command, default: 0] += 1
                commandReceipts.append(["phase": phase, "command": command,
                    "response_after_seconds": ProcessInfo.processInfo.systemUptime - phaseStarted])
            }
            return response
        })
        await model.start(); XCTAssertNil(model.error)
        let opened = ProcessInfo.processInfo.systemUptime
        phase = "open"; phaseStarted = opened
        await model.open(url: file); XCTAssertNil(model.error)
        let openSeconds = ProcessInfo.processInfo.systemUptime - opened
        XCTAssertEqual(model.selection.printer, "Bambu Lab A1 mini 0.4 nozzle")
        XCTAssertEqual(model.selection.filaments.count, 2)
        _ = await model.updateSettings(["wall_loops": "4", "layer_height": "0.24"])
        XCTAssertNil(model.error)
        let original = model.selection, settings = model.effectiveSettings
        let ids = model.objects.map(\.id), names = model.objects.map(\.name)
        let plates = model.plateLayout.plates.count

        let transport = ImportedProjectSyncTransport()
        let epoch = Date(timeIntervalSince1970: 1_800_000_000)
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { 100 }, date: { epoch },
            receiptClock: { .init(receivedAt: epoch, receivedUptime: 100) }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        XCTAssertTrue(device.connect(name: "Offline H2C fixture", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "synthetic-code", remember: false), device.message ?? "")
        transport.emit(.subscribed)
        var report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(StudioDeviceUIFixture.sync.utf8)) as? [String: Any])
        var printReport = try XCTUnwrap(report["print"] as? [String: Any])
        var hardware = try XCTUnwrap(printReport["device"] as? [String: Any])
        hardware["nozzle"] = ["info": [
            ["id": 0, "diameter": 0.4, "type": "HS01", "stat": 0],
            ["id": 1, "diameter": 0.4, "type": "HS01", "stat": 0],
            ["id": 16, "diameter": 0.2, "type": "HS01", "stat": 0],
            ["id": 17, "diameter": 0.6, "type": "HS01", "stat": 0]]]
        printReport["device"] = hardware; report["print"] = printReport
        transport.emit(.message(try JSONSerialization.data(withJSONObject: report)))
        for _ in 0..<20 { await Task.yield() }
        _ = try device.printerSyncInventory(.printer)
        let syncStarted = ProcessInfo.processInfo.systemUptime
        phase = "sync"; phaseStarted = syncStarted
        let outcome = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true)
        guard case .synced = outcome else { return XCTFail("One tap must adapt this import: \(outcome); \(model.error ?? "")") }
        let syncSeconds = ProcessInfo.processInfo.systemUptime - syncStarted
        XCTAssertEqual(model.selection.printer, "Bambu Lab H2C 0.4 nozzle")
        XCTAssertEqual(model.selection.filaments.count, 2)
        XCTAssertEqual(model.effectiveSettings["filament_colour"], settings["filament_colour"], "Adapting a design keeps its colours, rather than replacing them with AMS slot order.")
        XCTAssertTrue(model.selection.filaments.allSatisfy { $0.contains("PLA Matte") })
        XCTAssertEqual(model.effectiveSettings["wall_loops"], "4")
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.24")
        XCTAssertEqual(model.objects.map(\.id), ids); XCTAssertEqual(model.objects.map(\.name), names)
        XCTAssertEqual(model.plateLayout.plates.count, plates)
        XCTAssertTrue(transport.commands.isEmpty, "Sync must never send a printer control or print command.")
        let synced = model.selection
        let syncedRevision = model.profileRevision, syncedSettings = model.effectiveSettings
        let repeated = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true)
        guard case .unchanged = repeated else { return XCTFail("Repeated header Sync must preserve this design: \(repeated)") }
        XCTAssertEqual(model.profileRevision, syncedRevision)
        XCTAssertEqual(model.effectiveSettings, syncedSettings)
        XCTAssertEqual(model.selection, synced)
        await model.undo(); XCTAssertNil(model.error)
        XCTAssertEqual(model.selection, original); XCTAssertEqual(model.effectiveSettings, settings)
        await model.redo(); XCTAssertNil(model.error); XCTAssertEqual(model.selection, synced)

        let moveStarted = ProcessInfo.processInfo.systemUptime
        phase = "move"; phaseStarted = moveStarted
        let object = try XCTUnwrap(model.objects.first)
        let instance = try XCTUnwrap(object.instances.first)
        var offset = instance.offset; offset[0] += 1
        await model.transform(object, offset: offset, rotation: instance.rotation, scale: instance.scale)
        XCTAssertNil(model.error)
        let moveSeconds = ProcessInfo.processInfo.systemUptime - moveStarted
        let arrangeStarted = ProcessInfo.processInfo.systemUptime
        phase = "arrange"; phaseStarted = arrangeStarted
        await model.arrangeAll(); XCTAssertNil(model.error)
        let arrangeSeconds = ProcessInfo.processInfo.systemUptime - arrangeStarted
        print("IMPORT_SYNC_TIMING " + String(data: try JSONSerialization.data(withJSONObject: ["open_seconds": openSeconds, "sync_seconds": syncSeconds, "move_seconds": moveSeconds, "arrange_seconds": arrangeSeconds, "commands": commands, "response_receipts": commandReceipts], options: [.sortedKeys]), encoding: .utf8)!)
        XCTAssertTrue(transport.commands.isEmpty)
    }
    @MainActor func testHeaderSyncUsesActualCatalogForActiveA1AndP1SWhileKeepingDesign() async throws {
        for (code, targetModel) in [("N1", "Bambu Lab A1 mini"), ("C12", "Bambu Lab P1S")] {
            let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage(code))
            await model.start(); await model.openSampleFixture(); XCTAssertNil(model.error)
            let original = model.selection, settings = model.effectiveSettings
            let ids = model.objects.map(\.id)
            let transport = ImportedProjectSyncTransport()
            let epoch = Date(timeIntervalSince1970: 1_800_000_000)
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                makeTransport: { transport }, uptime: { 100 }, date: { epoch },
                receiptClock: { .init(receivedAt: epoch, receivedUptime: 100) }, modelHistory: .fixture(session: UUID()))
            XCTAssertTrue(device.connect(name: "Offline active printer", host: "192.168.1.20", serial: "STUDIOTEST0001",
                accessCode: "synthetic-code", remember: false))
            transport.emit(.subscribed)
            let data = Data("""
            {"print":{"command":"push_status","msg":0,"printer_type":"\(code)","gcode_state":"IDLE",
            "nozzle_diameter":"0.4","nozzle_type":"hardened_steel","ams":{"ams_exist_bits":"1","tray_exist_bits":"1",
            "ams":[{"id":"0","tray":[{"id":"0","tray_info_idx":"GFA00","tray_type":"PLA","tray_color":"FFFFFFFF"}]}]}}}
            """.utf8)
            transport.emit(.message(data))
            for _ in 0..<12 { await Task.yield() }
            let result = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true)
            guard case .synced = result else { device.disconnect(); return XCTFail("\(targetModel): \(result)") }
            let printer = try XCTUnwrap(model.catalog.printers.first { $0.name == model.selection.printer })
            XCTAssertEqual(printer.printerModel, targetModel)
            XCTAssertEqual(printer.nozzleCount, 1); XCTAssertEqual(printer.nozzleDiameters, [0.4])
            XCTAssertEqual(model.selection.filaments.count, original.filaments.count)
            XCTAssertEqual(model.objects.map(\.id), ids)
            XCTAssertEqual(model.effectiveSettings["filament_colour"], settings["filament_colour"])
            XCTAssertTrue(transport.commands.isEmpty)
            await model.undo(); XCTAssertNil(model.error)
            XCTAssertEqual(model.selection, original); XCTAssertEqual(model.effectiveSettings, settings)
            device.disconnect()
        }
    }
    @MainActor func testP2SProjectAdoptsH2CWithFreshNozzlesAndStaleAMS() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("printer-sync-stale-ams"))
        await model.start()
        guard let fixture = ProcessInfo.processInfo.environment["STUDIO_TEST_P2S_PROJECT"] else {
            throw XCTSkip("Original P2S lamp fixture is supplied by the import regression runner.")
        }
        await model.open(url: URL(fileURLWithPath: fixture))
        XCTAssertNil(model.error)
        XCTAssertTrue(model.selection.printer.contains("P2S"), model.selection.printer)
        let original = model.selection
        let colors = model.effectiveSettings["filament_colour"]
        let ids = model.objects.map(\.id)
        let plateCount = model.plateLayout.plates.count
        let transport = ImportedProjectSyncTransport()
        let clock = SyncOriginClock()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { clock.value }, date: { clock.date },
            receiptClock: { .init(receivedAt: clock.date, receivedUptime: clock.value) }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        XCTAssertTrue(device.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001",
                                     accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed)
        transport.emit(.message(Data(StudioDeviceUIFixture.sync.utf8)))
        for _ in 0..<20 { await Task.yield() }
        clock.advance(31)
        var message = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(StudioDeviceUIFixture.sync.utf8)) as? [String: Any])
        var status = try XCTUnwrap(message["print"] as? [String: Any])
        status.removeValue(forKey: "ams")
        status["msg"] = 1
        message["print"] = status
        transport.emit(.message(try JSONSerialization.data(withJSONObject: message)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(try device.printerSyncInventory(.printer, catalog: model.catalog).model, "Bambu Lab H2C")
        XCTAssertThrowsError(try device.printerSyncInventory(.filaments, catalog: model.catalog)) { error in
            guard case StudioPrinterSyncError.stale = error else { return XCTFail("Expected stale AMS evidence") }
        }
        let outcome = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true)
        guard case .synced(let notice) = outcome else { return XCTFail("Printer profile conversion failed: \(outcome)") }
        XCTAssertTrue(notice.contains("H2C"))
        XCTAssertEqual(model.selection.printer, "Bambu Lab H2C 0.4 nozzle")
        XCTAssertEqual(model.selection.filaments.count, original.filaments.count)
        XCTAssertEqual(model.effectiveSettings["filament_colour"], colors)
        XCTAssertEqual(model.objects.map(\.id), ids)
        XCTAssertEqual(model.plateLayout.plates.count, plateCount)
        await model.undo()
        XCTAssertEqual(model.selection, original)
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testPendingNozzleChoiceRequiresTheSameReportAndProject() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("pending-nozzle-choice"))
        await model.start()
        let initial = model.selection
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { clock.value }, date: { clock.date },
            receiptClock: { .init(receivedAt: clock.date, receivedUptime: clock.value) }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        XCTAssertTrue(device.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001",
                                     accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed)
        func report(rackSize: Double) async throws {
            var message = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(StudioDeviceUIFixture.sync.utf8)) as? [String: Any])
            var status = try XCTUnwrap(message["print"] as? [String: Any])
            var hardware = try XCTUnwrap(status["device"] as? [String: Any])
            hardware["nozzle"] = ["info": [
                ["id": 0, "diameter": 0.6, "type": "HS01", "stat": 0],
                ["id": 1, "diameter": 0.2, "type": "HS01", "stat": 0],
                ["id": 16, "diameter": rackSize, "type": "HS01", "stat": 0]
            ]]
            status["device"] = hardware; message["print"] = status
            transport.emit(.message(try JSONSerialization.data(withJSONObject: message)))
            for _ in 0..<20 { await Task.yield() }
        }
        try await report(rackSize: 0.6)
        let outcome = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true)
        guard case .chooseNozzle(let first) = outcome else { return XCTFail("Expected two supported choices: \(outcome)") }
        XCTAssertEqual(first.sizes, [0.2, 0.6])
        XCTAssertEqual(model.selection, initial, "Displaying or dismissing a size choice cannot edit the project")
        let withoutReview = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true, diameter: 0.2)
        guard case .failed = withoutReview else { return XCTFail("A size from a dismissed review must not apply") }

        clock.advance(1)
        try await report(rackSize: 0.8)
        XCTAssertTrue(StudioPrinterSyncAction.sizes(try device.printerSyncInventory(.printer, catalog: model.catalog)).contains(0.2))
        let stale = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true, diameter: 0.2, reviewed: first.review)
        XCTAssertEqual(stale, .failed(StudioPrinterSyncError.changed.localizedDescription))
        XCTAssertEqual(model.selection, initial)

        let refreshed = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true)
        guard case .chooseNozzle(let second) = refreshed else { return XCTFail("Expected a new review: \(refreshed)") }
        await model.newProject()
        let newProjectSelection = model.selection
        let replaced = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true, diameter: 0.2, reviewed: second.review)
        XCTAssertEqual(replaced, .failed("The project changed. Review the printer setup again."))
        XCTAssertEqual(model.selection, newProjectSelection)
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testUseModelActionRejectsAReplacedSessionWithTheSameModelAndNozzle() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("use-model-session"))
        await model.start()
        let initial = model.selection
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { clock.value }, date: { clock.date },
            receiptClock: { .init(receivedAt: clock.date, receivedUptime: clock.value) }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        func connect() async {
            XCTAssertTrue(device.connect(name: "Offline P2S", host: "192.168.1.20", serial: "STUDIOTEST0001",
                                         accessCode: "synthetic-code", remember: false))
            transport.emit(.subscribed)
            transport.emit(.message(Data("""
            {"print":{"command":"push_status","msg":0,"printer_type":"N7","gcode_state":"IDLE",
            "nozzle_diameter":"0.4","nozzle_type":"hardened_steel","ams":{"ams_exist_bits":"0","tray_exist_bits":"0","ams":[]}}}
            """.utf8)))
            for _ in 0..<20 { await Task.yield() }
        }
        await connect()
        let review = StudioPrinterSyncAction.Review(model: model, device: device,
            hardware: try? device.printerSyncInventory(.printer, catalog: model.catalog))
        XCTAssertEqual(review.printerModel, "Bambu Lab P2S")
        device.disconnect()
        clock.advance(1)
        await connect()
        XCTAssertEqual(device.reportedSetupModel, review.printerModel)
        let outcome = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true, reviewed: review)
        XCTAssertEqual(outcome, .failed(StudioPrinterSyncError.changed.localizedDescription))
        XCTAssertEqual(model.selection, initial)
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testReviewedSpoolColourKeepsMetadataCoherentAndUndoRestores() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("spool-metadata"))
        await model.start(); await model.addShape(.cube, size: 3); XCTAssertNil(model.error)
        let target = try XCTUnwrap(StudioFilamentColorTarget(model: model, index: 0))
        let seeded = await target.apply("#123456", to: model)
        XCTAssertTrue(seeded, model.error ?? "")
        XCTAssertEqual(StudioSettingStringVectorCodec.decode(try XCTUnwrap(model.effectiveSettings["filament_multi_colour"])), ["#123456"])
        let before = model.effectiveSettings, selected = model.selection, revision = model.profileRevision
        let applied = await model.selectProfiles(selected, expectedRevision: revision, materialColors: ["#ABCDEF"],
            syncedFilamentColorIndices: [0])
        XCTAssertTrue(applied, model.error ?? "")
        XCTAssertEqual(StudioSettingStringVectorCodec.decode(try XCTUnwrap(model.effectiveSettings["filament_colour"])), ["#ABCDEF"])
        XCTAssertEqual(StudioSettingStringVectorCodec.decode(try XCTUnwrap(model.effectiveSettings["filament_multi_colour"])), ["#ABCDEF"])
        await model.undo()
        for key in ["filament_colour", "filament_multi_colour", "filament_colour_type"] { XCTAssertEqual(model.effectiveSettings[key], before[key], key) }
    }

    @MainActor func testHeaderSyncDoesNotCallLoadedSpoolsEmptyWhenNozzleIsUnusable() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("unusable-nozzle"))
        await model.start(); await model.addShape(.cube, size: 3); XCTAssertNil(model.error)
        let before = model.selection, colours = model.effectiveSettings["filament_colour"]
        let transport = ImportedProjectSyncTransport(), epoch = Date(timeIntervalSince1970: 1_800_000_000)
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { 100 }, date: { epoch }, receiptClock: { .init(receivedAt: epoch, receivedUptime: 100) }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        XCTAssertTrue(device.connect(name: "Offline", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed)
        var message = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(StudioDeviceUIFixture.sync.utf8)) as? [String: Any])
        var report = try XCTUnwrap(message["print"] as? [String: Any]), hardware = try XCTUnwrap(report["device"] as? [String: Any])
        hardware["nozzle"] = ["info": [["id": 0, "diameter": 0.4, "type": "HS01", "stat": 2], ["id": 1, "diameter": 0.4, "type": "HS01", "stat": 2]]]
        report["device"] = hardware; message["print"] = report
        transport.emit(.message(try JSONSerialization.data(withJSONObject: message)))
        for _ in 0..<12 { await Task.yield() }
        XCTAssertFalse(try device.printerSyncInventory(.filaments, catalog: model.catalog).slots.isEmpty)
        guard case .failed(let text) = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true) else { return XCTFail("Expected actionable nozzle failure") }
        XCTAssertTrue(text.contains("nozzle")); XCTAssertFalse(text.contains("No filaments"))
        XCTAssertEqual(model.selection, before); XCTAssertEqual(model.effectiveSettings["filament_colour"], colours)
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testClosestColourSyncKeepsAutomaticGroupingAndDesignColour() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("closest-colour-slice"))
        await model.start(); await model.addShape(.cube, size: 3); XCTAssertNil(model.error)
        let originalColour = "#225544"
        let coloured = await model.selectProfiles(model.selection, expectedRevision: model.profileRevision,
            materialColors: [originalColour])
        XCTAssertTrue(coloured, model.error ?? "")
        let original = model.selection
        XCTAssertEqual(original.filamentMapMode, .automatic)
        let transport = ImportedProjectSyncTransport()
        let epoch = Date(timeIntervalSince1970: 1_800_000_000)
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { 100 }, date: { epoch },
            receiptClock: { .init(receivedAt: epoch, receivedUptime: 100) }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        XCTAssertTrue(device.connect(name: "Offline H2C fixture", host: "192.168.1.20", serial: "STUDIOTEST0001",
            accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed); transport.emit(.message(Data(StudioDeviceUIFixture.sync.utf8)))
        for _ in 0..<12 { await Task.yield() }
        let result = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true)
        let notice: String
        switch result {
        case .synced(let value), .unchanged(let value): notice = value
        default: return XCTFail("Closest colour Sync: \(result)")
        }
        XCTAssertTrue(notice.contains("The AMS has a different color for filament 1."), notice)
        XCTAssertEqual(model.selection.filamentMapMode, original.filamentMapMode)
        XCTAssertEqual(model.selection.filamentMap, original.filamentMap)
        XCTAssertEqual(model.selection.filamentVolumeMap, original.filamentVolumeMap)
        XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode), [originalColour])
        XCTAssertTrue(transport.commands.isEmpty, "Sync changes only the project; no hardware command is authorized.")
    }
    @MainActor func testExplicitFilamentSyncOriginIsTransientAndUndoRetiresIt() async throws {
        let root = try storage("sync-origin")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); XCTAssertNil(model.error)
        let colorSet = await model.selectProfiles(model.selection, expectedRevision: model.profileRevision,
                                                   materialColors: ["#225544"])
        XCTAssertTrue(colorSet, model.error ?? "")
        let previous = model.selection
        let transport = ImportedProjectSyncTransport()
        let clock = SyncOriginClock()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { clock.value }, date: { clock.date },
            receiptClock: { .init(receivedAt: clock.date, receivedUptime: clock.value) }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        XCTAssertTrue(device.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001",
                                     accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed); transport.emit(.message(Data(StudioDeviceUIFixture.sync.utf8)))
        for _ in 0..<12 { await Task.yield() }
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: device), "A report alone is not explicit Sync provenance")
        guard case .synced = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: false) else {
            return XCTFail("Expected a filament Sync edit")
        }
        let slot = try XCTUnwrap(model.currentSyncedFilamentSlot(0, device: device))
        XCTAssertEqual(slot.amsID, 0); XCTAssertEqual(slot.trayID, 0)
        XCTAssertEqual(slot.physicalExtruderID, 0)
        XCTAssertTrue(transport.commands.isEmpty)
        await model.addShape(.cube, size: 3); XCTAssertNil(model.error)
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: device)?.id, "0:0")
        let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
        var offset = instance.offset; offset[0] += 1
        await model.transform(object, offset: offset, rotation: instance.rotation, scale: instance.scale)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: device)?.id, "0:0", "Object movement does not change reported routing")
        await model.undo(); XCTAssertNil(model.error)
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: device)?.id, "0:0", "Undoing geometry does not change reported routing")
        await model.undo(); XCTAssertNil(model.error)
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: device)?.id, "0:0", "Undoing shape creation does not change reported routing")
        await model.undo(); XCTAssertNil(model.error); XCTAssertEqual(model.selection, previous)
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: device))
        await model.redo(); XCTAssertNil(model.error)
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: device), "Redo cannot recreate transient printer provenance")
        let repeated = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: false)
        guard case .unchanged = repeated else { return XCTFail("Expected unchanged explicit Sync") }
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: device)?.id, "0:0")
        clock.advance(1)
        let changedBinding = StudioDeviceUIFixture.sync.replacingOccurrences(of: "40800023", with: "40800123")
        XCTAssertNotEqual(changedBinding, StudioDeviceUIFixture.sync)
        transport.emit(.message(Data(changedBinding.utf8)))
        for _ in 0..<12 { await Task.yield() }
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: device), "Changed physical binding retires the association")
        clock.advance(1)
        transport.emit(.message(Data(StudioDeviceUIFixture.sync.utf8)))
        for _ in 0..<12 { await Task.yield() }
        guard case .unchanged = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: false) else {
            return XCTFail("Expected explicit Sync after binding restored")
        }
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: device)?.id, "0:0")
        clock.advance(1)
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":1,"bed_temper":31}}"#.utf8)))
        for _ in 0..<12 { await Task.yield() }
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: device)?.id, "0:0", "Unrelated telemetry must not retire current routing")
        clock.advance(31)
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: device), "Stale original inventory cannot label routing")
        transport.emit(.message(Data(StudioDeviceUIFixture.sync.utf8)))
        for _ in 0..<12 { await Task.yield() }
        guard case .unchanged = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: false) else {
            return XCTFail("Expected explicit Sync after refreshed inventory")
        }
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: device)?.id, "0:0")
        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await recovered.start(); XCTAssertNil(recovered.error)
        XCTAssertNil(recovered.currentSyncedFilamentSlot(0, device: device), "Recovery cannot invent transient provenance")
        device.disconnect()
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: device), "Retired printer session cannot report a route")
        XCTAssertTrue(device.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001",
                                     accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed); transport.emit(.message(Data(StudioDeviceUIFixture.sync.utf8)))
        for _ in 0..<12 { await Task.yield() }
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: device), "A replacement session needs a new Sync")
    }

    @MainActor func testChosenSpoolSurvivesAnUnrelatedTraySwapAndRetiresWhenItsOwnTrayChanges() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("sparse-origin-live"))
        await model.start()
        let color = try XCTUnwrap(StudioFilamentColorTarget(model: model, index: 0))
        let colored = await color.apply("#218959", to: model)
        XCTAssertTrue(colored, model.error ?? "")
        let colors = try XCTUnwrap(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode))
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { clock.value }, date: { clock.date },
            receiptClock: { .init(receivedAt: clock.date, receivedUptime: clock.value) }, modelHistory: .fixture(session: UUID()))
        defer { device.disconnect() }
        XCTAssertTrue(device.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001",
                                     accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed)
        func report(chosenColor: String, otherColor: String) async throws -> StudioPrinterSyncInventory {
            var message = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(StudioDeviceUIFixture.sync.utf8)) as? [String: Any])
            var status = try XCTUnwrap(message["print"] as? [String: Any])
            var ams = try XCTUnwrap(status["ams"] as? [String: Any])
            var units = try XCTUnwrap(ams["ams"] as? [[String: Any]])
            var trays = try XCTUnwrap(units[0]["tray"] as? [[String: Any]])
            trays[0]["tray_color"] = chosenColor
            var other = trays[0]
            other["id"] = "1"; other["tray_color"] = otherColor
            trays.append(other)
            units[0]["tray"] = trays
            ams["ams"] = units; ams["tray_exist_bits"] = "3"
            status["ams"] = ams; message["print"] = status
            transport.emit(.message(try JSONSerialization.data(withJSONObject: message)))
            for _ in 0..<20 { await Task.yield() }
            return try device.printerSyncInventory(.filaments, catalog: model.catalog)
        }
        let initial = try await report(chosenColor: "218959FF", otherColor: "F6B542FF")
        XCTAssertEqual(initial.slots.count, 2)
        let chosen = try XCTUnwrap(initial.slots.first { $0.trayID == 0 })
        model.recordChosenFilamentSlots(project: model.historyProjectID, selection: model.selection, colors: colors,
            inventory: initial, slots: [0: chosen], chosenIndex: 0, device: device)
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: device), chosen)

        clock.advance(1)
        let otherChanged = try await report(chosenColor: "218959FF", otherColor: "F05345FF")
        XCTAssertNotEqual(initial, otherChanged)
        XCTAssertTrue(model.currentSyncedFilamentSlots(in: initial, device: device).isEmpty, "Do not seed a held report")
        XCTAssertEqual(model.currentSyncedFilamentSlots(in: otherChanged, device: device), [0: chosen])
        XCTAssertEqual(model.currentSyncedFilamentSlot(0, device: device), chosen)

        clock.advance(1)
        let chosenChanged = try await report(chosenColor: "F05345FF", otherColor: "218959FF")
        XCTAssertTrue(model.currentSyncedFilamentSlots(in: chosenChanged, device: device).isEmpty)
        clock.advance(1)
        let restored = try await report(chosenColor: "218959FF", otherColor: "F6B542FF")
        XCTAssertTrue(model.currentSyncedFilamentSlots(in: restored, device: device).isEmpty,
                      "Restored telemetry cannot revive the user's retired choice")
        XCTAssertTrue(transport.commands.isEmpty)
    }

    private func storage(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PrinterSync-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @MainActor func testReviewedColorsAndPresetsApplyTogetherPreserveGeometryAndUndoAsOneEdit() async throws {
        let root = try storage("atomic")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); XCTAssertNil(model.error)
        await model.openSampleFixture(); XCTAssertNil(model.error)
        var setup = ProfileSelection()
        setup.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        setup.filamentMap = [1, 2]; setup.filamentVolumeMap = [0, 0]
        let configured = await model.selectProfiles(setup)
        XCTAssertTrue(configured, model.error ?? "")
        _ = await model.updateSettings(["layer_height": "0.24"])
        XCTAssertNil(model.error)
        let original = model.effectiveSettings
        let revision = model.profileRevision
        let objectIDs = model.objects.map(\.id)
        let objectNames = model.objects.map(\.name)
        let colors = ["#218959FF", "#F6B542FF"]
        let applied = await model.selectProfiles(model.selection, expectedRevision: revision, materialColors: colors)
        XCTAssertTrue(applied, model.error ?? "")
        XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode), colors,
                       "Same-preset retention must not replace explicitly reviewed AMS colors.")
        XCTAssertEqual(model.effectiveSettings["layer_height"], original["layer_height"])
        XCTAssertEqual(model.effectiveSettings["filament_map"], original["filament_map"])
        XCTAssertEqual(model.objects.map(\.id), objectIDs)
        XCTAssertEqual(model.objects.map(\.name), objectNames)
        let synced = model.effectiveSettings
        await model.undo(); XCTAssertNil(model.error)
        XCTAssertEqual(model.effectiveSettings, original, "One undo restores the whole setup, including custom settings and colors.")
        await model.redo(); XCTAssertNil(model.error)
        XCTAssertEqual(model.effectiveSettings, synced)
        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await recovered.start(); XCTAssertNil(recovered.error)
        XCTAssertEqual(recovered.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode), colors)
        XCTAssertEqual(recovered.selection, model.selection)
    }

    @MainActor func testStaleRevisionChangedPrinterAndMalformedColorsRefuseBeforeEngineMutation() async throws {
        var profileCommands = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("refusal"), responseInterceptor: { request, response in
            if request["command"] as? String == "profiles" { profileCommands += 1 }
            return response
        })
        await model.start(); XCTAssertNil(model.error)
        let before = model.effectiveSettings, revision = model.profileRevision, initialCommands = profileCommands
        let colors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) ?? []
        let stale = await model.selectProfiles(model.selection, expectedRevision: revision + 1, materialColors: colors)
        XCTAssertFalse(stale)
        let changed = await model.selectProfiles(model.selection, expectedRevision: revision, materialColors: colors,
                                                 validateContext: { throw StudioPrinterSyncError.changed })
        XCTAssertFalse(changed)
        let malformed = await model.selectProfiles(model.selection, expectedRevision: revision, materialColors: ["not a color"])
        XCTAssertFalse(malformed)
        XCTAssertEqual(model.effectiveSettings, before)
        XCTAssertEqual(model.profileRevision, revision)
        XCTAssertEqual(profileCommands, initialCommands)
    }
}

private final class ImportedProjectSyncTransport: StudioLANTransport {
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    var commands: [Data] = []
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { callback = event }
    func disconnect() {}
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { commands.append(json); completion(false) }
    func emit(_ event: StudioLANEvent) { callback?(event) }
}

private final class SyncOriginClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval = 100
    var value: TimeInterval { lock.withLock { now } }
    var date: Date { Date(timeIntervalSince1970: 1_800_000_000 + value) }
    func advance(_ seconds: TimeInterval) { lock.withLock { now += seconds } }
}
