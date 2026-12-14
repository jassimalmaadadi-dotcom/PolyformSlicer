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
    func testImportedFilamentOverridesRequireCompleteNativeRowsAndExcludeHistoricalDefaults() throws {
        let key = "nozzle_temperature"
        let definition = StudioSettingDefinition(key: key, type: "ints", label: "Temperature",
            category: "Filament", description: "", unit: "°C", minimum: nil, maximum: nil, mode: "simple",
            enumChoices: [], readonly: false, nullable: false, multiline: false, aliases: [],
            presetScopes: ["filament"], perMaterial: true)
        let first = StudioPresetEdits.Edit(key: key, title: "Temperature", filament: 0, yours: "223", preset: "200")
        let second = StudioPresetEdits.Edit(key: key, title: "Temperature", filament: 1, yours: "244", preset: "215")
        func check(_ rows: [StudioPresetEdits.Edit], current: String = "223,244",
                   merged: String? = "223,244") throws -> StudioPresetEdits {
            var comparison = StudioPresetEdits()
            comparison.edits = rows
            comparison.keep[key] = merged
            return try comparison.checkedImport(authored: [[], [key], [], []],
                source: ["A", "B"], target: ["C", "D"], values: [key: current], definitions: [definition])
        }
        let checked = try check([first, second])
        XCTAssertEqual(checked.edits, [first])
        XCTAssertEqual(checked.keep[key], "223,215", "Only the first row was authored. The second must take its target default.")
        XCTAssertThrowsError(try check([], current: "223,230,244,250", merged: nil))
        XCTAssertThrowsError(try check([first, second], current: "223,230,244,250"))
        XCTAssertThrowsError(try check([second]), "An absent tuned row is never evidence that nothing would be lost")
        XCTAssertThrowsError(try check([first]), "The other row needs a proven destination value")
        XCTAssertThrowsError(try check([first, second], merged: "223"))
        XCTAssertThrowsError(try check([first, first]))
        XCTAssertThrowsError(try check([first, second], merged: "230,244"))
    }

    @MainActor func testOriginalP2SLampAutomaticallyAdoptsMixedH2CAndUndoesAllPlates() async throws {
        #if targetEnvironment(simulator)
        guard let fixture = ProcessInfo.processInfo.environment["STUDIO_TEST_P2S_PROJECT"] else {
            throw XCTSkip("The import regression runner supplies the original P2S lamp.")
        }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("lamp-automatic"))
        await model.start()
        let h2c = model.effectiveSettings
        XCTAssertEqual(model.selection.printer, "Bambu Lab H2C 0.4 nozzle")
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let device = await syncDevice(transport, clock: clock, report: StudioDeviceUIFixture.syncMixedNozzles)
        defer { device.disconnect() }
        model.bindGroupingDevice(device)
        model.printerSync.bind(model: model, device: device, fleet: nil)
        let opened = await model.open(url: URL(fileURLWithPath: fixture))
        XCTAssertTrue(opened.didOpen, model.error ?? "")
        let original = model.selection
        XCTAssertTrue(original.printer.contains("P2S"))
        let colors = model.effectiveSettings["filament_colour"], paint = model.colourPaintToken
        let ids = model.objects.map(\.id), plates = model.plateLayout.plates.map(\.members)
        let objectSettings = model.objects.map(\.ownSettings)
        let overrides = model.presetDifference
        // These are the owner's changes in the original archive's process
        // group. Other source/stock differences belong to historical defaults.
        let process = ["sparse_infill_density", "skeleton_infill_density", "skin_infill_density"]
        let saved = model.effectiveSettings.filter { process.contains($0.key) }
        XCTAssertEqual(saved.count, process.count)
        let machineCommands = overrides.printer.keys.filter { $0.contains("gcode") }
        XCTAssertTrue(machineCommands.contains("machine_start_gcode"))
        let originalStart = try XCTUnwrap(model.effectiveSettings["machine_start_gcode"])
        XCTAssertTrue(originalStart != h2c["machine_start_gcode"])
        let mode = String(describing: original.filamentMapMode)
        let usage = await model.printerSyncPartFilaments()
        let inputs = try StudioPrinterSyncAction.automaticInventory(model: model, device: device)
        XCTAssertEqual(inputs.hardware.model, "Bambu Lab H2C")
        XCTAssertGreaterThan(StudioPrinterSyncAction.sizes(inputs.hardware).count, 1)
        for _ in 0..<600 {
            if case .synced = model.printerSync.state { break }
            if case .blocked = model.printerSync.state { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .synced = model.printerSync.state, model.selection.printer == "Bambu Lab H2C 0.4 nozzle" else {
            let diagnostic = "state=\(model.printerSync.state), eligible=\(model.canAutomaticallySyncPrinter), " +
                "plates=\(plates.count), materials=\(original.filaments.count), used=\(usage?.sorted() ?? []), mode=\(mode), " +
                "printerOverrides=\(overrides.printer.keys), processOverrides=\(process), " +
                "filamentOverrides=\(overrides.filaments.map(\.keys)), repair=\(model.routingState.globalRequiresRepair)"
            return XCTFail("Automatic H2C conversion did not finish. " + diagnostic)
        }
        XCTAssertEqual(model.objects.map(\.id), ids)
        XCTAssertEqual(model.plateLayout.plates.map(\.members), plates)
        XCTAssertEqual(model.colourPaintToken, paint)
        XCTAssertEqual(model.objects.map(\.ownSettings), objectSettings)
        for (key, value) in saved { XCTAssertEqual(model.effectiveSettings[key], value, "Override lost: " + key) }
        for key in machineCommands {
            XCTAssertTrue(model.effectiveSettings[key] == h2c[key], "Expected the H2C stock setting for " + key)
        }
        await model.undo()
        XCTAssertTrue(model.effectiveSettings["machine_start_gcode"] == originalStart)
        XCTAssertEqual(model.selection, original)
        XCTAssertEqual(model.effectiveSettings["filament_colour"], colors)
        XCTAssertEqual(model.plateLayout.plates.map(\.members), plates)
        clock.advance(1)
        transport.emit(.message(StudioDeviceUIFixture.syncMixedNozzles))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(model.selection, original)
        XCTAssertTrue(transport.commands.isEmpty)
        #else
        throw XCTSkip("The mixed-nozzle import fixture is simulator-only.")
        #endif
    }

    @MainActor func testOriginalP2SLampLaterPrinterTuningAndUndoRetireImportedDefaults() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["STUDIO_TEST_P2S_PROJECT"] else {
            throw XCTSkip("The import regression runner supplies the original P2S lamp.")
        }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("lamp-tuned"))
        await model.start()
        let target = model.selection
        let opened = await model.open(url: URL(fileURLWithPath: fixture))
        XCTAssertTrue(opened.didOpen)
        XCTAssertTrue(model.selection.printer.contains("P2S"))
        let original = try XCTUnwrap(model.effectiveSettings["retraction_length"])
        let edited = original.split(separator: ",").map { _ in "1.13" }.joined(separator: ",")
        let applied = await model.updateSettings(["retraction_length": edited])
        if case .notApplied(let message) = applied { return XCTFail(message) }
        XCTAssertEqual(model.effectiveSettings["retraction_length"], edited)
        func expectRefusal() async {
            do {
                _ = try await model.checkedPrinterPresetEdits(for: target)
                XCTFail("A historical import must never authorize a later edit or its undo")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("custom printer settings"), error.localizedDescription)
            }
        }
        await expectRefusal()
        await model.undo()
        XCTAssertEqual(model.effectiveSettings["retraction_length"], original)
        await expectRefusal()
        XCTAssertTrue(model.selection.printer.contains("P2S"))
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

    @MainActor private func waitForSync(_ model: StudioModel, file: StaticString = #filePath, line: UInt = #line,
                                        until ready: () -> Bool) async {
        for _ in 0..<240 {
            if ready() { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Sync did not settle: \(model.printerSync.state), \(model.error ?? "no model error")", file: file, line: line)
    }

    private func a1Report(ams: Bool = true) -> Data {
        // Deliberately report tray 1 first. A fresh plate seeds by physical slot.
        let spools = ams ? """
        ,"ams":{"ams_exist_bits":"1","tray_exist_bits":"3","ams":[{"id":"0","tray":[
        {"id":"1","tray_info_idx":"GFA00","tray_type":"PLA","tray_color":"D90022FF"},
        {"id":"0","tray_info_idx":"GFA00","tray_type":"PLA","tray_color":"218959FF"}]}]}
        """ : ""
        return Data("""
        {"print":{"command":"push_status","msg":0,"printer_type":"N1","gcode_state":"IDLE",
        "nozzle_diameter":"0.4","nozzle_type":"hardened_steel"\(spools)}}
        """.utf8)
    }

    @MainActor private func syncDevice(_ transport: ImportedProjectSyncTransport, clock: SyncOriginClock,
                                       report: Data, index: Int = 1) async -> StudioDeviceStore {
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { transport }, uptime: { clock.value }, date: { clock.date },
            receiptClock: { .init(receivedAt: clock.date, receivedUptime: clock.value) }, modelHistory: .fixture(session: UUID()))
        XCTAssertTrue(device.connect(name: "Offline printer", host: "192.168.1.2\(index)", serial: "STUDIOTEST000\(index)",
                                     accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed)
        transport.emit(.message(report))
        for _ in 0..<20 { await Task.yield() }
        return device
    }

    /// Same process, material and routing transition as the preset browser.
    @MainActor private func chooseVirtualA1(_ model: StudioModel) async throws {
        let previous = model.catalog, current = model.selection
        let name = "Bambu Lab A1 0.4 nozzle"
        let first = await model.choices(printer: name, process: current.process)
        let process = StudioProfileChoice.process(for: name, current: current.process, previous: previous,
                                                  choices: try XCTUnwrap(first))
        let refreshed = await model.choices(printer: name, process: process)
        let choices = try XCTUnwrap(refreshed)
        let printer = try XCTUnwrap(choices.printers.first { $0.name == name })
        var draft = current
        draft.printer = name
        draft.process = process
        draft.filaments = StudioProfileChoice.materials(current.filaments, previous: previous, choices: choices)
        draft.nozzleConfiguration = StudioProfileChoice.defaultNozzles(for: printer)
        draft.nozzleVolumeTypes = StudioProfileChoice.defaultNozzleModes(for: printer)
        draft = StudioProfileChoice.adaptingRoutes(draft, previousPrinter: previous.printers.first { $0.name == current.printer },
                                                   printer: printer, choices: choices)
        let changed = await model.selectProfiles(draft, expectedRevision: model.profileRevision)
        XCTAssertTrue(changed, model.error ?? "")
        await waitForSync(model) { if case .paused = model.printerSync.state { return model.printerSync.canSyncNow }; return false }
        XCTAssertEqual(model.selection.printer, name)
    }

    @MainActor func testSyncNowRestoresH2CFromVirtualA1AndUndoStaysPaused() async throws {
        var edits = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("restore-h2c"),
                                responseInterceptor: { request, result in
            if request["command"] as? String == "profiles" { edits += 1 }
            return result
        })
        await model.start()
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let report = Data(StudioDeviceUIFixture.sync.utf8)
        let device = await syncDevice(transport, clock: clock, report: report)
        defer { device.disconnect() }
        let fleet = StudioPrinterFleet(first: device, roster: StudioPrinterRosterMemory()) { _, _ in device }
        let picked = fleet.pickedID
        model.bindGroupingDevice(device)
        model.printerSync.bind(model: model, device: device, fleet: fleet)
        await waitForSync(model) { model.currentSyncedFilamentSlot(0, device: device) != nil }
        let original = model.selection
        await model.addShape(.cube, size: 5)
        try await chooseVirtualA1(model)
        let virtual = model.selection
        XCTAssertNil(model.currentSyncedFilamentSlot(0, device: device))
        clock.advance(1)
        transport.emit(.message(report))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(model.selection, virtual)
        XCTAssertEqual(model.printerSync.restoreTarget(for: device), "Bambu Lab H2C")
        let prepared = await model.prepareControllerPackage()
        let package = try XCTUnwrap(prepared, model.error ?? "")
        XCTAssertTrue(model.hasCurrentPrintPackage && model.canExportGcode)
        XCTAssertNotNil(model.completedRouting)
        let before = edits
        XCTAssertTrue(model.printerSync.syncNow(for: device))
        XCTAssertFalse(model.printerSync.syncNow(for: device))
        await waitForSync(model) { if case .synced = model.printerSync.state { return true }; return false }
        XCTAssertFalse(model.printerSync.syncNow(for: device))
        XCTAssertEqual(edits, before + 1)
        XCTAssertEqual(fleet.pickedID, picked)
        XCTAssertEqual(model.selection.printer, "Bambu Lab H2C 0.4 nozzle")
        XCTAssertEqual(model.selection.nozzleConfiguration, [[.init(volumeType: 0, count: 1)], [.init(volumeType: 0, count: 2)]])
        XCTAssertEqual(model.selection.nozzleVolumeTypes, [0, 0])
        XCTAssertEqual(model.selection.filaments, original.filaments)
        XCTAssertEqual(model.selection.filamentMap, [2])
        XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode), ["#218959"])
        let slot = try XCTUnwrap(model.currentSyncedFilamentSlot(0, device: device))
        XCTAssertEqual(slot.id, "0:0")
        XCTAssertEqual(slot.physicalExtruderID, 0)
        XCTAssertEqual(slot.filamentID, "GFA00")
        XCTAssertFalse(model.hasCurrentPrintPackage || model.canExportGcode)
        XCTAssertNil(model.completedRouting)
        XCTAssertNil(model.verifiedPackageRouting(package, plate: 0))
        XCTAssertNotNil(model.printPreparationProblem(package, plate: 0))
        await model.undo()
        clock.advance(1)
        transport.emit(.message(report))
        await waitForSync(model) { model.printerSync.restoreTarget(for: device) != nil }
        XCTAssertEqual(model.selection, virtual)
        XCTAssertEqual(edits, before + 1)
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testSyncNowKeepsCustomColorThroughUndoAndSecondRestore() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("restore-custom-color"))
        await model.start()
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let device = await syncDevice(transport, clock: clock, report: Data(StudioDeviceUIFixture.sync.utf8))
        defer { device.disconnect() }
        let sync = model.printerSync
        model.bindGroupingDevice(device)
        sync.bind(model: model, device: device, fleet: nil)
        await waitForSync(model) { model.automaticPrinterOrigin?.slots.count == 1 }
        try await chooseVirtualA1(model)
        let virtual = model.selection
        let customized = await model.selectProfiles(virtual, materialColors: ["#123456"])
        XCTAssertTrue(customized, model.error ?? "")
        for attempt in 1...3 {
            await waitForSync(model) { sync.canSyncNow && sync.restoreTarget(for: device) != nil }
            XCTAssertEqual(model.selection, virtual)
            XCTAssertTrue(sync.syncNow(for: device))
            await waitForSync(model) { if case .synced = sync.state { return true }; return false }
            XCTAssertEqual(model.selection.printer, "Bambu Lab H2C 0.4 nozzle")
            XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode),
                           [attempt == 3 ? "#654321" : "#123456"])
            XCTAssertNil(model.currentSyncedFilamentSlot(0, device: device))
            if attempt < 3 {
                await model.undo()
                XCTAssertNil(model.automaticPrinterOrigin)
                XCTAssertNil(model.currentSyncedFilamentSlot(0, device: device))
                if attempt == 2 {
                    let edited = await model.selectProfiles(virtual, materialColors: ["#654321"], editedFilamentColorIndex: 0)
                    XCTAssertTrue(edited, model.error ?? "")
                }
            }
        }
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testSyncNowProtectsLocalBedOnChangedReportAndAutomaticSyncResumesWhenCleared() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("restore-bed"))
        await model.start()
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let device = await syncDevice(transport, clock: clock, report: Data(StudioDeviceUIFixture.sync.utf8))
        defer { device.disconnect() }
        let sync = model.printerSync
        model.bindGroupingDevice(device)
        sync.bind(model: model, device: device, fleet: nil)
        await waitForSync(model) { model.automaticPrinterOrigin?.slots.count == 1 }
        try await chooseVirtualA1(model)
        var local = StudioPlateSettings()
        local.bedType = "Cool Plate"
        await model.applyPlateSettings(0, local)
        let revision = model.profileRevision
        XCTAssertTrue(sync.syncNow(for: device))
        await waitForSync(model) { if case .blocked = sync.state { return true }; return false }
        clock.advance(1)
        transport.emit(.message(Data(StudioDeviceUIFixture.sync.replacingOccurrences(of: "218959FF", with: "ABCDEFFF").utf8)))
        await waitForSync(model) {
            let inputs = try? StudioPrinterSyncAction.automaticInventory(model: model, device: device)
            return inputs?.spools?.slots.first?.color.uppercased().contains("ABCDEF") == true
        }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(model.profileRevision, revision)
        XCTAssertEqual(model.activePlate.settings.bedType, "Cool Plate")
        XCTAssertEqual(model.selection.printer, "Bambu Lab A1 0.4 nozzle")
        await model.applyPlateSettings(0, StudioPlateSettings())
        await waitForSync(model) { if case .synced = sync.state { return true }; return false }
        XCTAssertNil(model.activePlate.settings.bedType)
        XCTAssertEqual(model.selection.printer, "Bambu Lab H2C 0.4 nozzle")
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testSyncNowRejectsLocalPlateAndSavedFilamentWithoutAutomaticRetry() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("restore-conflicts"))
        await model.start()
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let report = Data(StudioDeviceUIFixture.sync.utf8)
        let device = await syncDevice(transport, clock: clock, report: report)
        defer { device.disconnect() }
        let sync = model.printerSync
        model.bindGroupingDevice(device)
        sync.bind(model: model, device: device, fleet: nil)
        await waitForSync(model) { model.automaticPrinterOrigin?.slots.count == 1 }
        try await chooseVirtualA1(model)
        var local = StudioPlateSettings()
        local.bedType = "Cool Plate"
        let applied = await model.applyPlateSettings(0, local)
        XCTAssertNotNil(applied, model.error ?? "")
        let revision = model.profileRevision
        XCTAssertTrue(sync.syncNow(for: device))
        await waitForSync(model) { if case .blocked = sync.state { return true }; return false }
        guard case .blocked(let notice) = sync.state else { return XCTFail("Missing plate conflict") }
        XCTAssertTrue(notice.contains("Cool Plate") && notice.contains("Plate 1"), notice)
        XCTAssertEqual(model.profileRevision, revision)
        XCTAssertEqual(model.activePlate.settings.bedType, local.bedType)
        await model.applyPlateSettings(0, StudioPlateSettings())
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(model.selection.printer, "Bambu Lab A1 0.4 nozzle")
        let name = "Custom A1 PLA"
        let saved = await model.savePreset(.init(scope: .filament, filament: 0), name: name, replace: false)
        XCTAssertTrue(saved, model.error ?? "")
        await waitForSync(model) { if case .paused = sync.state { return sync.canSyncNow }; return false }
        XCTAssertTrue(sync.syncNow(for: device))
        await waitForSync(model) { if case .blocked = sync.state { return true }; return false }
        guard case .blocked(let reason) = sync.state else { return XCTFail("Missing material conflict") }
        XCTAssertTrue(reason.contains("saved filament"), reason)
        await model.addShape(.cube, size: 5)
        clock.advance(1)
        transport.emit(.message(report))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(model.selection.printer, "Bambu Lab A1 0.4 nozzle")
        XCTAssertEqual(model.selection.filaments, [name])
        XCTAssertEqual(sync.state, .blocked(reason))
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testSyncNowRejectsInvalidRequestsAndContextChanges() async throws {
        var duringLookup: (() -> Void)?
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("restore-fences"),
                                responseInterceptor: { request, result in
            if request["command"] as? String == "catalog", (request["printer"] as? String)?.contains("H2C") == true {
                let action = duringLookup
                duringLookup = nil
                action?()
            }
            return result
        })
        await model.start()
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let report = Data(StudioDeviceUIFixture.sync.utf8)
        let device = await syncDevice(transport, clock: clock, report: report)
        let next = ImportedProjectSyncTransport()
        let other = await syncDevice(next, clock: clock, report: a1Report(), index: 2)
        defer { device.disconnect(); other.disconnect(); duringLookup = nil }
        let fleet = StudioPrinterFleet(first: device, roster: StudioPrinterRosterMemory()) { _, _ in other }
        let second = try XCTUnwrap(fleet.add())
        fleet.pick(StudioPrinterFleet.firstID)
        let sync = model.printerSync
        model.bindGroupingDevice(device)
        sync.bind(model: model, device: device, fleet: fleet)
        await waitForSync(model) { model.automaticPrinterOrigin?.slots.count == 1 }
        try await chooseVirtualA1(model)
        let virtual = model.selection
        XCTAssertFalse(sync.syncNow(for: other))
        XCTAssertTrue(sync.syncNow(for: device))
        sync.setReviewBlocked(true)
        XCTAssertFalse(sync.syncNow(for: device))
        sync.setReviewBlocked(false)
        await waitForSync(model) { sync.restoreTarget(for: device) != nil && sync.canSyncNow }
        XCTAssertEqual(model.selection, virtual, "No delayed tap after a print review")
        clock.advance(35)
        XCTAssertFalse(sync.canSyncNow, "Connection alone cannot enable a restore after the inventory expires")
        XCTAssertFalse(sync.syncNow(for: device))
        transport.emit(.message(report))
        await waitForSync(model) { sync.restoreTarget(for: device) != nil && sync.canSyncNow }
        XCTAssertNotNil(try StudioPrinterSyncAction.automaticInventory(model: model, device: device).spools)
        duringLookup = { fleet.pick(second.id); fleet.pick(StudioPrinterFleet.firstID) }
        XCTAssertTrue(sync.syncNow(for: device))
        await waitForSync(model) { duringLookup == nil && sync.canSyncNow && sync.restoreTarget(for: device) != nil }
        XCTAssertEqual(model.selection, virtual, "Even returning to the same printer cancels the old lookup")
        XCTAssertTrue(sync.syncNow(for: device))
        let edited = await model.selectProfiles(virtual, materialColors: ["#ABCDEF"])
        XCTAssertTrue(edited, model.error ?? "")
        await waitForSync(model) { sync.canSyncNow && sync.restoreTarget(for: device) != nil }
        XCTAssertEqual(model.selection, virtual)
        XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode), ["#ABCDEF"])
        let project = model.historyProjectID
        XCTAssertTrue(sync.syncNow(for: device))
        sync.setReviewBlocked(true)
        await model.newProject()
        XCTAssertNotEqual(model.historyProjectID, project)
        XCTAssertNil(sync.restoreTarget(for: device))
        let customized = await model.selectProfiles(virtual, materialColors: ["#112233"])
        XCTAssertTrue(customized, model.error ?? "")
        sync.setReviewBlocked(false)
        await waitForSync(model) { sync.canSyncNow && sync.restoreTarget(for: device) != nil }
        XCTAssertEqual(model.selection, virtual, "A new project's explicit choice supersedes the previous project's tap")
        XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode), ["#112233"])
        XCTAssertTrue(sync.syncNow(for: device))
        device.disconnect()
        XCTAssertFalse(sync.syncNow(for: device))
        await waitForSync(model) { sync.state == .waiting }
        XCTAssertEqual(model.selection, virtual)
        XCTAssertTrue(transport.commands.isEmpty && next.commands.isEmpty)
    }

    @MainActor func testAutomaticSyncDefersPrintReviewThenSeedsLateAMSWithoutDirtyingEmptyPlate() async throws {
        var edits = 0
        let model = StudioModel(storageRoot: try storage("auto-seed"), responseInterceptor: { request, result in
            if request["command"] as? String == "profiles" { edits += 1 }
            return result
        })
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let device = await syncDevice(transport, clock: clock, report: a1Report(ams: false))
        defer { device.disconnect() }
        // The iPad workspace can bind on appearance before start finishes.
        model.printerSync.setReviewBlocked(true)
        model.bindGroupingDevice(device)
        model.printerSync.bind(model: model, device: device, fleet: nil)
        await model.start()
        XCTAssertTrue(model.isUntouchedPrinterProject)
        XCTAssertFalse(model.changedSinceExport || model.dirty)
        let initial = model.profileRevision, count = edits
        await waitForSync(model) { if case .paused = model.printerSync.state { return true }; return false }
        XCTAssertEqual(model.profileRevision, initial)
        XCTAssertEqual(edits, count)
        model.printerSync.setReviewBlocked(false)
        await waitForSync(model) { if case .synced = model.printerSync.state { return true }; return false }
        XCTAssertEqual(model.selection.printer, "Bambu Lab A1 mini 0.4 nozzle")
        XCTAssertTrue(model.isUntouchedPrinterProject)
        XCTAssertFalse(model.changedSinceExport || model.dirty)

        clock.advance(1)
        transport.emit(.message(a1Report()))
        await waitForSync(model) { model.automaticPrinterOrigin?.slots.count == 2 }
        XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode),
                       ["#218959", "#D90022"])
        XCTAssertEqual(edits, count + 2, "One hardware edit, one later AMS edit")
        XCTAssertTrue(model.isUntouchedPrinterProject)
        XCTAssertFalse(model.changedSinceExport || model.dirty)
        let automatic = model.profileRevision
        clock.advance(1)
        for _ in 0..<4 { transport.emit(.message(a1Report())) }
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(model.profileRevision, automatic)
        XCTAssertEqual(edits, count + 2)

        let edited = await model.selectProfiles(model.selection, expectedRevision: automatic,
                                                materialColors: ["#123456", "#D90022"])
        XCTAssertTrue(edited, model.error ?? "")
        XCTAssertTrue(model.changedSinceExport)
        XCTAssertFalse(model.isUntouchedPrinterProject)
        clock.advance(1)
        transport.emit(.message(a1Report()))
        await waitForSync(model) { if case .paused = model.printerSync.state { return true }; return false }
        XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode),
                       ["#123456", "#D90022"])
        XCTAssertEqual(edits, count + 3)
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testAutomaticSyncReplacesFourSeededSlotsWithOneOnPristinePlate() async throws {
        let model = StudioModel(storageRoot: try storage("auto-shorter"))
        await model.start()
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        func report(_ colors: [String]) throws -> Data {
            let rows = colors.enumerated().map { index, color in
                ["id": String(index), "tray_type": "PLA", "tray_info_idx": "GFA00", "tray_color": color]
            }
            let ams: [String: Any] = ["ams_exist_bits": "1", "tray_exist_bits": colors.count == 1 ? "1" : "f",
                                      "ams": [["id": "0", "tray": rows]]]
            let print: [String: Any] = ["command": "push_status", "msg": 0, "printer_type": "N1", "gcode_state": "IDLE",
                                         "nozzle_diameter": "0.4", "nozzle_type": "hardened_steel", "ams": ams]
            return try JSONSerialization.data(withJSONObject: ["print": print])
        }
        let four = ["218959FF", "D90022FF", "0000FFFF", "FFC080FF"]
        let device = await syncDevice(transport, clock: clock, report: try report(four))
        defer { device.disconnect() }
        model.bindGroupingDevice(device)
        model.printerSync.bind(model: model, device: device, fleet: nil)
        await waitForSync(model) { model.automaticPrinterOrigin?.slots.count == 4 }
        XCTAssertEqual(model.selection.filaments.count, 4)
        XCTAssertTrue(model.isUntouchedPrinterProject)
        clock.advance(1)
        transport.emit(.message(try report(["113355FF"])))
        await waitForSync(model) { model.automaticPrinterOrigin?.slots.count == 1 }
        XCTAssertEqual(model.selection.filaments.count, 1)
        XCTAssertEqual(model.selection.filamentMap.count, 1)
        XCTAssertEqual(model.selection.filamentVolumeMap.count, 1)
        XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode), ["#113355"])
        XCTAssertFalse(model.changedSinceExport || model.dirty)
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testPrinterSyncReadsOnlyActuallyAssignedProjectRows() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("active-filament"))
        await model.start()
        var setup = ProfileSelection()
        setup.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        setup.filamentMap = [1, 2]
        setup.filamentVolumeMap = [0, 0]
        let configured = await model.selectProfiles(setup)
        XCTAssertTrue(configured, model.error ?? "")
        await model.addShape(.cube, size: 4)
        let object = try XCTUnwrap(model.objects.first)
        await model.setFilament(2, for: object)
        XCTAssertNil(model.error)
        let used = await model.printerSyncPartFilaments()
        XCTAssertEqual(used, Set([2]), "Unused palette row one cannot claim a tray before the printed material")
    }

    @MainActor func testAutomaticSyncRetainsCustomRetractionWhenPrinterWouldChange() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("auto-retraction"))
        await model.start()
        let selected = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(selected, model.error ?? "")
        let original = try XCTUnwrap(model.effectiveSettings["retraction_length"])
        let edited = original.split(separator: ",").map { _ in "1.13" }.joined(separator: ",")
        let result = await model.updateSettings(["retraction_length": edited])
        if case .notApplied(let message) = result { return XCTFail(message) }
        XCTAssertTrue(model.presetDifference.printer.contains("retraction_length"))
        let revision = model.profileRevision, setup = model.selection
        let transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let device = await syncDevice(transport, clock: clock, report: a1Report())
        defer { device.disconnect() }
        model.bindGroupingDevice(device)
        model.printerSync.bind(model: model, device: device, fleet: nil)
        await waitForSync(model) { if case .blocked = model.printerSync.state { return true }; return false }
        guard case .blocked(let reason) = model.printerSync.state else { return XCTFail("Expected an override conflict") }
        XCTAssertTrue(reason.contains("custom printer settings"), reason)
        XCTAssertEqual(model.profileRevision, revision)
        XCTAssertEqual(model.selection, setup)
        XCTAssertEqual(model.effectiveSettings["retraction_length"], edited)
        // Resolving the custom override must recover without any new report.
        let reset = await model.updateSettings(["retraction_length": original])
        if case .notApplied(let message) = reset { return XCTFail(message) }
        await waitForSync(model) { if case .synced = model.printerSync.state { return true }; return false }
        XCTAssertTrue(model.selection.printer.contains("A1 mini"))
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testAutomaticSyncIgnoresRepeatedReportsAfterUndoAndRechecksSuccessfulAppend() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("auto-undo"))
        await model.start()
        await model.addShape(.cube, size: 4)
        let selection = model.selection, transport = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        await model.addShape(.cube, size: 3)
        XCTAssertEqual(model.objects.count, 2)
        let device = await syncDevice(transport, clock: clock, report: a1Report())
        defer { device.disconnect() }
        // Undo a geometry change before the first automatic reconciliation.
        // There is no prior printer decision to suppress.
        model.printerSync.setReviewBlocked(true)
        model.bindGroupingDevice(device)
        model.printerSync.bind(model: model, device: device, fleet: nil)
        await model.undo()
        XCTAssertEqual(model.objects.count, 1)
        model.printerSync.setReviewBlocked(false)
        await waitForSync(model) { if case .synced = model.printerSync.state { return true }; return false }
        XCTAssertTrue(model.selection.printer.contains("A1 mini"))

        // Refresh just the nozzle, leaving the AMS report past its 30s limit.
        clock.advance(31)
        let nozzle = String(decoding: a1Report(ams: false), as: UTF8.self)
            .replacingOccurrences(of: #""msg":0"#, with: #""msg":1"#)
        transport.emit(.message(Data(nozzle.utf8)))
        await waitForSync(model) { model.printerSync.state == .waiting }
        XCTAssertNil(try StudioPrinterSyncAction.automaticInventory(model: model, device: device).spools)
        await model.undo()
        XCTAssertEqual(model.selection, selection)
        let undone = model.profileRevision
        clock.advance(1)
        transport.emit(.message(a1Report()))
        await waitForSync(model) { if case .paused = model.printerSync.state { return true }; return false }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(model.profileRevision, undone)
        XCTAssertEqual(model.selection, selection)
        let project = model.historyProjectID
        let outcome = await model.open(url: StudioModel.sampleFixture, append: true)
        XCTAssertTrue(outcome.didOpen, model.error ?? "")
        XCTAssertEqual(model.historyProjectID, project)
        await waitForSync(model) { if case .synced = model.printerSync.state { return true }; return false }
        XCTAssertTrue(model.selection.printer.contains("A1 mini"))
        XCTAssertTrue(transport.commands.isEmpty)
    }

    @MainActor func testAutomaticSyncRejectsOldPrinterWhenFleetSwitchesDuringCatalogLookup() async throws {
        var switchPrinter: (() -> Void)?
        var profiles: [String] = []
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("auto-fleet"),
                                responseInterceptor: { request, response in
            if request["command"] as? String == "catalog", (request["printer"] as? String)?.contains("A1 mini") == true {
                let action = switchPrinter
                switchPrinter = nil
                action?()
            }
            if request["command"] as? String == "profiles", let selection = request["selection"] as? [String: Any],
               let printer = selection["printer"] as? String { profiles.append(printer) }
            return response
        })
        await model.start()
        let first = ImportedProjectSyncTransport(), next = ImportedProjectSyncTransport(), clock = SyncOriginClock()
        let a = await syncDevice(first, clock: clock, report: a1Report())
        let b = await syncDevice(next, clock: clock, report: Data(StudioDeviceUIFixture.sync.utf8), index: 2)
        defer { a.disconnect(); b.disconnect(); switchPrinter = nil }
        let fleet = StudioPrinterFleet(first: a, roster: StudioPrinterRosterMemory()) { _, _ in b }
        let second = try XCTUnwrap(fleet.add())
        fleet.pick(StudioPrinterFleet.firstID)
        switchPrinter = { fleet.pick(second.id) }
        model.bindGroupingDevice(a)
        model.printerSync.bind(model: model, device: a, fleet: fleet)
        await waitForSync(model) { fleet.picked === b }
        // Match StudioView's later binding, after the fleet has already
        // invalidated the first owner's right to commit.
        model.bindGroupingDevice(b)
        model.printerSync.bind(model: model, device: b, fleet: fleet)
        await waitForSync(model) { if case .synced = model.printerSync.state { return true }; return false }
        XCTAssertFalse(profiles.contains { $0.contains("A1 mini") }, "The old lookup cannot edit the plate")
        XCTAssertTrue(model.selection.printer.contains("H2C"))
        XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode), ["#218959"])
        XCTAssertTrue(first.commands.isEmpty && next.commands.isEmpty)
    }

    @MainActor func testPrinterReviewWaitsForSameModelConvenienceSwitchWithoutReapplying() async throws {
        var pushes = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("switch-grouping"),
                                responseInterceptor: { request, response in
            if request["command"] as? String == "machine_filaments" { pushes += 1 }
            return response
        })
        await model.start()
        var setup = ProfileSelection()
        setup.filamentMapMode = .convenience
        let configured = await model.selectProfiles(setup)
        XCTAssertTrue(configured, model.error ?? "")
        let first = ImportedProjectSyncTransport(), second = ImportedProjectSyncTransport()
        let clock = SyncOriginClock()
        let a = await syncDevice(first, clock: clock, report: Data(StudioDeviceUIFixture.sync.utf8))
        let red = StudioDeviceUIFixture.sync.replacingOccurrences(of: "218959FF", with: "FF2211FF")
        let b = await syncDevice(second, clock: clock, report: Data(red.utf8), index: 2)
        XCTAssertFalse(try a.printerSyncInventory(.filaments, catalog: model.catalog).slots.isEmpty)
        XCTAssertFalse(try b.printerSyncInventory(.filaments, catalog: model.catalog).slots.isEmpty)
        defer { a.disconnect(); b.disconnect() }
        model.bindGroupingDevice(a)
        let readyA = await model.waitForPrinterGrouping(device: a)
        XCTAssertTrue(readyA)
        let oldRevision = model.profileRevision, oldPushes = pushes
        let colors = model.effectiveSettings["filament_colour"]
        // The destination can appear before the workspace's onChange runs.
        let switchPrinter = Task { @MainActor in model.bindGroupingDevice(b) }
        let readyB = await model.waitForPrinterGrouping(device: b)
        await switchPrinter.value
        XCTAssertTrue(readyB)
        XCTAssertTrue(model.groupingReconciliationIsCurrent)
        XCTAssertEqual(model.profileRevision, oldRevision + 1)
        XCTAssertEqual(pushes, oldPushes + 1)
        let review = StudioPrinterSyncAction.Review(model: model, device: b,
            hardware: try b.printerSyncInventory(.printer, catalog: model.catalog))
        let reopened = await model.waitForPrinterGrouping(device: b)
        XCTAssertTrue(reopened)
        XCTAssertNoThrow(try review.validate(model: model, device: b))
        XCTAssertEqual(pushes, oldPushes + 1, "Opening review must not push another grouping change")
        XCTAssertEqual(model.effectiveSettings["filament_colour"], colors)
        XCTAssertEqual(model.selection.filamentMapMode, .convenience)

        // A real edit before the next binding must not be mistaken for the
        // revision created by that printer's automatic spool reconciliation.
        let edit = Task { @MainActor in
            _ = await model.updateSettings(["layer_height": "0.24"])
            model.bindGroupingDevice(a)
        }
        let stale = await model.waitForPrinterGrouping(device: a)
        await edit.value
        XCTAssertFalse(stale)
        XCTAssertThrowsError(try review.validate(model: model, device: b))
        let settled = await model.waitForPrinterGrouping(device: a)
        XCTAssertTrue(settled)
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.24")
        XCTAssertTrue(first.commands.isEmpty && second.commands.isEmpty)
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
